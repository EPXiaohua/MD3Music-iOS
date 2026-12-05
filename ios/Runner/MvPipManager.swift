import AVFoundation
import AVKit
import Flutter
import UIKit

/// iOS MV 画中画：复用 video_player（AVFoundation 实现）正在播放的 AVPlayer，
/// 用 AVPictureInPictureController（AVPlayerLayer 内容源）进入系统画中画。
///
/// 与 Android 的 `com.md3music.md3music/pip` channel 同名同协议（见 Dart 侧
/// `lib/core/services/pip_service.dart`）：
/// - `isPipSupported`：设备是否支持画中画（决定 MV 页是否显示画中画按钮）；
/// - `enterPip`：MV 页画中画按钮手动进入；
/// - `setVideoActive`：Dart 按「播放 MV 时自动画中画」开关 + 播放状态同步 ——
///   true 时打开 `canStartPictureInPictureAutomaticallyFromInline`，MV 页退后台
///   由系统原生完成「全屏 → 画中画」过渡动画；
/// - `onPipModeChanged` 回调：进入/退出画中画通知 Dart 切纯视频布局。
///
/// 说明：Flutter 的 MV 视频帧走纹理渲染，iOS 系统画中画只接受 AVPlayer 内容，
/// 无法像 Android 那样把整个 Flutter 界面缩放进画中画窗口。因此这里让系统
/// PiP 直接接管 video_player 的 AVPlayer（原生解码器），PiP 窗口由系统渲染。
final class MvPipManager: NSObject, AVPictureInPictureControllerDelegate {
  static let shared = MvPipManager()

  private var channel: FlutterMethodChannel?

  /// 1×1 透明载体视图：PiP 启动要求 AVPlayerLayer 处于视图层级内。
  private var hostView: UIView?
  private var playerLayer: AVPlayerLayer?
  private var pipController: AVPictureInPictureController?

  /// 当前绑定的 AVPlayer（video_player 每次 create 都新建实例）。
  private weak var boundPlayer: AVPlayer?

  /// 「自动画中画」标记（Dart setVideoActive(active:true) 置位）。
  private var autoPipArmed = false

  /// 退后台前 MV 是否在播（willResignActive 时快照）。
  /// iOS 系统会在场景退后台时自动暂停视频（AVKit 文档行为），随后才启动
  /// 自动 PiP —— 表现为 PiP 窗口出现即暂停。PiP 启动后按快照恢复播放。
  private var wasPlayingBeforeBackground = false
  private var resignActiveObserver: NSObjectProtocol?

  /// 退后台过渡窗：系统暂停可能发生在 PiP 已激活之后（实测 12:00:47 PiP
  /// 启动、数秒后视频被暂停 → 无音频 → 进程挂起 → PiP 被终止）。该窗口内
  /// 即使 PiP 已激活，rate→0 也视为系统暂停并自动恢复；窗口结束后交还
  /// 给用户（PiP 窗口里的主动暂停必须尊重）。
  /// 触发点两处：退后台（didEnterBackground）与手动/自动 PiP 启动
  /// （startPip / willStart——前台启动也会遇到系统暂停，实测存在）。
  private var backgroundTransitionUntil: Date?
  private static let backgroundTransitionGrace: TimeInterval = 4.0
  private var backgroundEnterObserver: NSObjectProtocol?

  /// 播放速率观察：系统在退后台瞬间自动暂停视频（rate→0），此时 PiP 尚未
  /// 启动（isPictureInPictureActive == false）。armed 状态下立即恢复播放，
  /// 让「退后台 → PiP」交接无停顿（等 PiP 启动回调再恢复会有可感知的
  /// 暂停一下又自动播放）。PiP 已激活后不再干预——那是用户在 PiP 窗口里
  /// 主动暂停，必须尊重。
  private var rateObserver: NSKeyValueObservation?

  /// 原生链路诊断：NSLog + 回传 Dart 侧 DiagnosticLogger（诊断导出包只含
  /// 应用日志，原生 NSLog 用户抓不到，经通道写入可随诊断一起导出）。
  private func diagLog(_ message: String) {
    NSLog("[MD3Music] \(message)")
    DispatchQueue.main.async { [weak self] in
      self?.channel?.invokeMethod("debugLog", arguments: message)
    }
  }

  private override init() {
    super.init()
  }

  /// 通过 connectedScenes 找 keyWindow 的根 FlutterViewController
  /// （与 AppDelegate.findFlutterViewController 同逻辑；场景化生命周期下
  /// AppDelegate.window 为 nil，必须走 connectedScenes）。
  private static func findFlutterViewController() -> FlutterViewController? {
    let windows = UIApplication.shared.connectedScenes
      .compactMap { $0 as? UIWindowScene }
      .flatMap { $0.windows }
    for window in windows {
      guard let root = window.rootViewController else { continue }
      if let vc = root as? FlutterViewController {
        return vc
      }
      for child in root.children {
        if let vc = child as? FlutterViewController {
          return vc
        }
      }
    }
    return nil
  }

  func attach(messenger: FlutterBinaryMessenger) {
    guard channel == nil else { return }
    let ch = FlutterMethodChannel(
      name: "com.md3music.md3music/pip", binaryMessenger: messenger)
    ch.setMethodCallHandler { [weak self] call, result in
      self?.handle(call: call, result: result)
    }
    channel = ch
    NSLog("[MD3Music] pip channel registered")
  }

  private func handle(call: FlutterMethodCall, result: @escaping FlutterResult) {
    switch call.method {
    case "isPipSupported":
      result(AVPictureInPictureController.isPictureInPictureSupported())
    case "enterPip":
      startPip()
      result(nil)
    case "setVideoActive":
      let args = call.arguments as? [String: Any]
      setVideoActive((args?["active"] as? Bool) ?? false)
      result(nil)
    default:
      result(FlutterMethodNotImplemented)
    }
  }

  // MARK: - 状态

  private func setVideoActive(_ active: Bool) {
    autoPipArmed = active
    guard active else {
      // PiP 激活期间不动 canStart：Dart 在每次视频状态变化（含位置更新）
      // 都会同步 active=false，若此刻撤销 canStart 可能连带终止进行中的 PiP
      if pipController?.isPictureInPictureActive != true {
        pipController?.canStartPictureInPictureAutomaticallyFromInline = false
      }
      return
    }
    // 懒准备：MV 起播（Dart _syncPipActive）时绑定 player 并武装自动 PiP。
    // 绑定失败（插件反射失败/无活动播放器）静默 —— 手动按钮 enterPip 时再试。
    if prepareIfNeeded() {
      pipController?.canStartPictureInPictureAutomaticallyFromInline = true
    }
  }

  private func startPip() {
    guard prepareIfNeeded(), let pip = pipController else {
      diagLog("mv pip: startPip failed — player/controller not ready")
      return
    }
    if pip.isPictureInPicturePossible {
      diagLog("mv pip: startPip (possible=true)")
      // 前台手动 PiP 也有过渡窗：实测 PiP 激活后数秒内系统仍可能暂停视频
      // （被暂停→无音频→进程挂起→PiP 被终止），窗口内的 rate→0 一律恢复
      backgroundTransitionUntil = Date().addingTimeInterval(
        Self.backgroundTransitionGrace
      )
      pip.startPictureInPicture()
    } else {
      diagLog("mv pip: startPip skipped — not possible yet")
    }
  }

  // MARK: - 绑定 video_player 的 AVPlayer

  /// 从已发布的 video_player_avfoundation 插件实例中取出 MV 的 AVPlayer。
  ///
  /// `VideoPlayerPlugin.playersByIdentifier` 是插件 internal 存储，跨模块
  /// 不可直接访问 —— 用运行时反射（Mirror）提取。video_player 每次 create
  /// 都新建 player（identifier 递增），取最大 key 即最近创建的那个（MV 是
  /// app 内唯一 video_player 消费方）。反射失败静默返回 nil，上层降级为
  /// 「不支持画中画」，不影响播放。
  private func resolveActiveVideoPlayer() -> AVPlayer? {
    guard let vc = Self.findFlutterViewController() else {
      diagLog("mv pip: flutter vc not found")
      return nil
    }
    // FlutterViewController 实现了 FlutterPluginRegistry（代理到引擎注册表），
    // 与 GeneratedPluginRegistrant 用同一存储。valuePublishedByPlugin: 定义在
    // FlutterPluginRegistry 协议上（FlutterPlugin.h），误调到 registrar 会
    // unrecognized selector 闪退。
    let registry = vc as? FlutterPluginRegistry
    guard let published = registry?.valuePublished(byPlugin: "VideoPlayerPlugin") else {
      diagLog("mv pip: VideoPlayerPlugin instance not published")
      return nil
    }
    var best: (id: Int64, player: AVPlayer)?
    for child in Mirror(reflecting: published).children {
      guard child.label == "playersByIdentifier" else { continue }
      for entry in Mirror(reflecting: child.value).children {
        // entry.value 是元组 (key: Int64, value: FVPVideoPlayer)
        var id: Int64?
        var player: AVPlayer?
        for kv in Mirror(reflecting: entry.value).children {
          switch kv.label {
          case "key": id = kv.value as? Int64
          case "value":
            // 取 AVPlayer 兼容两代插件实现：
            // - avfoundation ≥2.12：VideoPlayer 是 Swift 类，Mirror 可反射
            //   （但 player 存于基类 VideoPlayer，须沿 superclassMirror 链找）；
            // - 旧版本：纯 ObjC 类 Mirror 反射不出属性，走 KVC 读公开的
            //   @property player（responds 先探，避免 NSUnknownKeyException）。
            if let obj = kv.value as? NSObject {
              player = Self.findAVPlayer(in: Mirror(reflecting: obj))
              if player == nil, obj.responds(to: Selector(("player"))) {
                player = obj.value(forKey: "player") as? AVPlayer
              }
            }
          default: break
          }
        }
        if let i = id, let p = player, best == nil || i > best!.id {
          best = (i, p)
        }
      }
      break
    }
    if best == nil {
      diagLog("mv pip: no video player in plugin registry (dict missing or player nil)")
    } else {
      diagLog("mv pip: player resolved (id=\(best!.id))")
    }
    return best?.player
  }

  /// 沿 Mirror 链（含父类）找第一个 AVPlayer 存储属性。
  /// Swift 类的 Mirror children 只含本类自有属性，继承属性在 superclassMirror。
  private static func findAVPlayer(in mirror: Mirror) -> AVPlayer? {
    var current: Mirror? = mirror
    var depth = 0
    while let m = current, depth < 4 {
      for child in m.children {
        if let p = child.value as? AVPlayer { return p }
      }
      current = m.superclassMirror
      depth += 1
    }
    return nil
  }

  /// 绑定当前 AVPlayer 并构建 PiP 控制器（幂等；player 换了会重建）。
  /// 返回是否成功绑定。
  ///
  /// 快路径在前：boundPlayer 是 weak 引用，非 nil 即播放器仍存活（Dart 每次
  /// 位置更新都会触发 setVideoActive，若每次都重新反射会以 100ms 频率刷屏）。
  /// 旧 player 被 video_player dispose 后 weak 自动置 nil → 下次调用重新解析。
  @discardableResult
  private func prepareIfNeeded() -> Bool {
    guard AVPictureInPictureController.isPictureInPictureSupported() else {
      return false
    }
    if pipController != nil, boundPlayer != nil, playerLayer != nil {
      return true
    }
    guard let player = resolveActiveVideoPlayer() else { return false }
    teardown()

    let layer = AVPlayerLayer(player: player)
    layer.frame = CGRect(x: 0, y: 0, width: 1, height: 1)
    // 1×1 透明视图挂进 Flutter 根视图：PiP 要求 playerLayer 在视图层级内
    let host = UIView(frame: CGRect(x: 0, y: 0, width: 1, height: 1))
    host.backgroundColor = .clear
    host.isUserInteractionEnabled = false
    host.layer.addSublayer(layer)
    hostView = host
    playerLayer = layer
    boundPlayer = player

    // iOS 15+ 用 ContentSource 构造：deprecated init(playerLayer:) 在实测中
    // 表现为「PiP 启动 ~2 秒后被系统终止」（diag8 复现 3 次：启动→暂停→恢复→
    // stopped，且 hostLayerAttached=true、视频一直在播）。
    pipController = AVPictureInPictureController(
      contentSource: AVPictureInPictureController.ContentSource(playerLayer: layer)
    )
    pipController?.delegate = self

    if let root = Self.findFlutterViewController()?.view {
      // PiP 要求 playerLayer 处于（未隐藏的）视图层级内。1×1 透明视图
      // 置于最上层：肉眼不可见，但层级判定不会被 Flutter 内容遮住。
      root.addSubview(host)
    }
    // 订阅退后台通知：快照播放状态（系统暂停发生在 didEnterBackground，
    // resignActive 时 rate 还是真实值），供 PiP 启动后恢复。
    if resignActiveObserver == nil {
      resignActiveObserver = NotificationCenter.default.addObserver(
        forName: UIApplication.willResignActiveNotification,
        object: nil, queue: .main
      ) { [weak self] _ in
        guard let self, let player = self.boundPlayer else { return }
        self.wasPlayingBeforeBackground = player.rate > 0
      }
    }
    if backgroundEnterObserver == nil {
      backgroundEnterObserver = NotificationCenter.default.addObserver(
        forName: UIApplication.didEnterBackgroundNotification,
        object: nil, queue: .main
      ) { [weak self] _ in
        self?.backgroundTransitionUntil = Date().addingTimeInterval(
          Self.backgroundTransitionGrace
        )
      }
    }
    // 订阅播放速率：退后台瞬间系统自动暂停 → 立即恢复（过渡窗内含 PiP
    // 已激活的情况，见 backgroundTransitionUntil 注释）。
    rateObserver?.invalidate()
    rateObserver = player.observe(\.rate, options: [.new]) { [weak self] p, _ in
      DispatchQueue.main.async {
        guard let self else { return }
        // armed 期间记录所有速率变化：定位「谁在暂停视频」（rate KVO 只在
        // 变化时触发，不刷屏）
        if self.autoPipArmed {
          self.diagLog(
            "mv pip rate=\(p.rate) (pipActive=\(self.pipController?.isPictureInPictureActive == true))"
          )
        }
        let pipActive = self.pipController?.isPictureInPictureActive == true
        let inTransitionWindow = self.backgroundTransitionUntil.map {
          Date() < $0
        } ?? false
        // 过渡窗内（PiP 启动/退后台后 4 秒）的 rate→0 一律视为系统暂停并
        // 恢复——实测前台手动 PiP 启动后也会被系统暂停，故不区分前后台。
        // 窗口结束后的暂停交还用户（PiP 窗口里的主动暂停必须尊重）。
        guard self.autoPipArmed,
          inTransitionWindow,
          p.rate == 0
        else { return }
        self.diagLog("mv pip: system pause during transition → resume (pipActive=\(pipActive))")
        p.play()
      }
    }
    diagLog("mv pip bound to video player")
    return true
  }

  private func teardown() {
    pipController?.delegate = nil
    pipController = nil
    playerLayer?.removeFromSuperlayer()
    playerLayer = nil
    hostView?.removeFromSuperview()
    hostView = nil
    boundPlayer = nil
    rateObserver?.invalidate()
    rateObserver = nil
    if let observer = resignActiveObserver {
      NotificationCenter.default.removeObserver(observer)
      resignActiveObserver = nil
    }
    if let observer = backgroundEnterObserver {
      NotificationCenter.default.removeObserver(observer)
      backgroundEnterObserver = nil
    }
  }

  // MARK: - AVPictureInPictureControllerDelegate

  /// 回调线程不作保证：FlutterMethodChannel 必须在主线程调用，统一 dispatch。
  private func notifyPipMode(_ active: Bool) {
    DispatchQueue.main.async { [weak self] in
      self?.channel?.invokeMethod("onPipModeChanged", arguments: active)
    }
  }

  func pictureInPictureControllerWillStartPictureInPicture(
    _ pictureInPictureController: AVPictureInPictureController
  ) {
    // 兜底：若系统暂停发生在 rate 观察盲区（观察未挂上/时序交错），
    // PiP 启动时按退后台快照恢复。rate KVO 已覆盖主路径（见其注释）。
    if wasPlayingBeforeBackground, let player = boundPlayer, player.rate == 0,
      !pictureInPictureController.isPictureInPictureActive {
      diagLog("mv pip: willStart fallback resume (rate=0)")
      player.play()
    }
    // 自动 PiP 路径同样开启过渡窗（与 startPip 对齐）
    backgroundTransitionUntil = Date().addingTimeInterval(
      Self.backgroundTransitionGrace
    )
    diagLog(
      "mv pip will start (active=\(pictureInPictureController.isPictureInPictureActive), rate=\(boundPlayer?.rate ?? -1))"
    )
    notifyPipMode(true)
  }

  func pictureInPictureControllerDidStopPictureInPicture(
    _ pictureInPictureController: AVPictureInPictureController
  ) {
    wasPlayingBeforeBackground = false
    backgroundTransitionUntil = nil
    notifyPipMode(false)
    // 诊断：PiP 停止时检查载体层归属——若 playerLayer 已脱离视图层级
    //（superlayer 为 nil），即「层被移除导致 PiP 终止」的直接证据。
    let attached = playerLayer?.superlayer != nil
    diagLog("mv pip stopped (hostLayerAttached=\(attached))")
  }

  func pictureInPictureController(
    _ pictureInPictureController: AVPictureInPictureController,
    failedToStartPictureInPictureWithError error: Error
  ) {
    wasPlayingBeforeBackground = false
    backgroundTransitionUntil = nil
    notifyPipMode(false)
    diagLog("mv pip start failed: \(error.localizedDescription)")
  }
}
