import AVFoundation
import AVKit
import CoreMedia
import Flutter
import UIKit

/// iOS MV 画中画：sample-buffer 方案。
///
/// video_player 的 MV 视频走纹理渲染，系统 PiP 无法直接接管 Flutter 界面；
/// 而 AVPlayerLayer 内容源的 PiP 在实测中会被系统自作主张（启动约 2 秒后
/// 无故暂停/终止会话，diag7-diag8 多次复现且载体层完好、视频一直在播）。
///
/// 因此这里与「参考实现」采用同一机制（不照抄其 mpv 栈）：
/// 1. 运行时反射取出 video_player 正在播放的 AVPlayer（原生解码器复用）；
/// 2. 在同一 AVPlayerItem 上挂一个自建的 AVPlayerItemVideoOutput，
///    CADisplayLink 循环拉 CVPixelBuffer 喂给自建的 AVSampleBufferDisplayLayer；
/// 3. AVPictureInPictureController 用 ContentSource(sampleBufferDisplayLayer:,
///    playbackDelegate:) 构造，播放控制完全由本类的 delegate 映射到 AVPlayer
///    ——系统对播放没有任何「好意」，暂停/终止行为全部消失。
///
/// 与 Android 的 `com.md3music.md3music/pip` channel 同名同协议（见 Dart 侧
/// `lib/core/services/pip_service.dart`）：
/// - `isPipSupported`：设备是否支持画中画（决定 MV 页是否显示画中画按钮）；
/// - `enterPip`：MV 页画中画按钮手动进入；
/// - `setVideoActive`：Dart 按「播放 MV 时自动画中画」开关 + 播放状态同步 ——
///   true 时打开 `canStartPictureInPictureAutomaticallyFromInline`，MV 页退
///   后台由系统原生完成「全屏 → 画中画」过渡；
/// - `onPipModeChanged` 回调：进入/退出画中画通知 Dart。
///
/// iOS 语义说明（对齐 Android 行为）：手动点画中画按钮 → 浮窗接管视频，
/// 随后把应用送回桌面；上划退后台时若「播放 MV 时自动画中画」开启，
/// 视频自动过渡为桌面浮窗；回前台浮窗关闭、视频还原到应用内。
final class MvPipManager: NSObject,
  AVPictureInPictureControllerDelegate,
  AVPictureInPictureSampleBufferPlaybackDelegate {
  static let shared = MvPipManager()

  private var channel: FlutterMethodChannel?

  /// 1×1 载体视图：承载 sample buffer display layer（部分系统版本要求内容
  /// 层处于视图层级内才置 isPictureInPicturePossible）。
  private var hostView: UIView?
  private var displayLayer: AVSampleBufferDisplayLayer?
  private var pipController: AVPictureInPictureController?

  /// 自建的视频输出：与 video_player 的纹理输出并存于同一 AVPlayerItem
  ///（AVPlayerItem 支持挂多个 output）。
  private var videoOutput: AVPlayerItemVideoOutput?

  /// 当前绑定的 AVPlayer（video_player 每次 create 都新建实例）。
  private weak var boundPlayer: AVPlayer?

  /// CADisplayLink：PiP 激活期间持续拉帧喂层。
  private var displayLink: CADisplayLink?

  /// 最近一次入队的 PTS：seek 回退时 flush 层（层拒绝 PTS 回退的帧）。
  private var lastEnqueuePTS: Double?

  /// 「自动画中画」标记（Dart setVideoActive(active:true) 置位）。
  private var autoPipArmed = false

  /// 退后台前 MV 是否在播（willResignActive 时快照）。
  private var wasPlayingBeforeBackground = false
  private var resignActiveObserver: NSObjectProtocol?

  /// 退后台过渡窗：PiP 启动/退后台后数秒内的 rate→0 视为系统暂停并恢复
  ///（窗口结束后交还用户——PiP 窗口里的主动暂停必须尊重）。
  private var backgroundTransitionUntil: Date?
  private static let backgroundTransitionGrace: TimeInterval = 4.0
  private var backgroundEnterObserver: NSObjectProtocol?

  /// 过渡窗内是否需要自动恢复播放：startPip 时快照（请求时在播，或
  /// 退前在播）。手动与自动路径都需要恢复，与自动画中画开关无关。
  private var resumeAfterTransition = false
  /// 浮窗播放控制里的用户暂停：过渡窗内不得恢复它。
  private var userPauseRequested = false

  /// 场景激活观察：真实退过后台再回前台时关闭浮窗还原应用内播放。
  private var foregroundEnterObserver: NSObjectProtocol?

  /// 播放速率观察：armed 期间记录速率变化 + 过渡窗内自动恢复。
  private var rateObserver: NSKeyValueObservation?

  // —— 对齐参考实现的启动/状态机制 ——

  /// 启动请求挂起中：possible/首帧未就绪时记录意图，KVO 置位后由
  /// startIfPending 补发；2 秒未就绪放弃（防陈旧请求意外触发）。
  private var pendingStart = false
  private var startGiveUpWork: DispatchWorkItem?

  /// 手动进入 PiP 后是否随启动把应用送后台（点按钮 → 浮窗接管视频 +
  /// 应用回桌面，与 Android「点击画中画就缩到桌面」对齐）。
  private var backgroundOnStart = false

  /// 层已有帧（PiP 显示黑窗的防线 + 自动过渡标志的启用条件）。
  private var hasFrame = false

  /// isPictureInPicturePossible KVO：置位时补发挂起的启动请求。
  private var possibleObservation: NSKeyValueObservation?

  /// 是否真实经历过退后台（防前台短暂失活——如系统弹窗——误关 PiP）。
  private var enteredBackground = false

  /// PiP 激活期间节流刷新播放状态（时长/进度/暂停态显示）。
  private var lastPlaybackStateInvalidate: Double = 0

  /// 原生链路诊断：NSLog + 回传 Dart 侧 DiagnosticLogger。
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

  /// 与 home 手势等效地把应用送后台：iOS 无公开 API，走 UIApplication
  /// 私有 suspend（参考实现同款做法）。
  private static func moveToBackground() {
    UIControl().sendAction(
      #selector(URLSessionTask.suspend), to: UIApplication.shared, for: nil)
  }

  /// 宿主窗口：根为 FlutterViewController 的窗口，兜底 keyWindow。
  private static func hostWindow() -> UIWindow? {
    let windows = UIApplication.shared.connectedScenes
      .compactMap { $0 as? UIWindowScene }
      .flatMap { $0.windows }
    return windows.first { $0.rootViewController is FlutterViewController }
      ?? windows.first { $0.isKeyWindow }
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
      // 手动路径：PiP 启动成功后把应用送后台（参考实现同款行为，
      // 与 Android「点击画中画就缩到桌面」对齐）。
      startPip(backgroundOnStart: true)
      result(nil)
    case "setVideoActive":
      let args = call.arguments as? [String: Any]
      setVideoActive((args?["active"] as? Bool) ?? false)
      result(nil)
    case "videoDisposed":
      // MV 页销毁：立即拆除整套 PiP 会话。系统在「PiP 停止-还原后再次退
      // 后台」时会无视自动过渡标志恢复 PiP，仅靠退后台时 teardown 会与
      // 系统恢复赛跑（用户看到残影闪烁）——播放器死亡即刻拆除则无可恢复
      teardown()
      diagLog("mv pip: video disposed → teardown")
      result(nil)
    default:
      result(FlutterMethodNotImplemented)
    }
  }

  // MARK: - 状态

  private func setVideoActive(_ active: Bool) {
    autoPipArmed = active
    guard active else {
      // 无条件关掉自动过渡标志：PiP 激活期间也不能豁免——旧 MV 页销毁时
      // 播放器随之释放，残留 armed 标志会让系统弹出冻结的「直播样式」浮窗
      //（标志只影响下次退后台的自动过渡，不影响正在进行的会话）
      pipController?.canStartPictureInPictureAutomaticallyFromInline = false
      diagLog(
        "mv pip: setVideoActive(false) playerAlive=\(boundPlayer?.currentItem != nil)"
      )
      return
    }
    if prepareIfNeeded() {
      updateAutoEnterFlag()
      // 退后台自动 PiP 不经过 startPip：层空时系统同样 -1003 拒绝，
      // 这里补拉首帧（已有帧则跳过）。
      primeFirstFrame()
    }
  }

  /// 自动过渡标志仅在层已有帧且播放器健在时启用（参考实现同款：无帧时
  /// 系统既可能 -1003 拒绝，也可能显示黑窗；播放器已释放的旧绑定会让
  /// 系统弹出冻结的「直播样式」浮窗）。
  private func updateAutoEnterFlag() {
    pipController?.canStartPictureInPictureAutomaticallyFromInline =
      autoPipArmed && hasFrame && boundPlayer?.currentItem != nil
  }

  private func startPip(backgroundOnStart: Bool = false) {
    guard prepareIfNeeded(), let pip = pipController else {
      diagLog("mv pip: startPip failed — player/controller not ready")
      return
    }
    guard !pip.isPictureInPictureActive else { return }
    self.backgroundOnStart = backgroundOnStart
    // 快照：PiP 请求时在播（或退前在播）才在过渡窗内自动恢复——
    // 用户主动暂停后进入 PiP 的场景保持暂停。
    self.resumeAfterTransition =
      (boundPlayer?.rate ?? 0 > 0) || wasPlayingBeforeBackground
    backgroundTransitionUntil = Date().addingTimeInterval(
      Self.backgroundTransitionGrace)
    startDisplayLink()
    primeFirstFrame()
    if pip.isPictureInPicturePossible, hasFrame {
      let dur = boundPlayer?.currentItem?.duration
      diagLog(
        "mv pip: startPip (possible=true, duration=\(dur?.seconds ?? -1), numeric=\(dur?.isNumeric ?? false), frame=\(String(describing: displayLayer?.frame ?? .zero)))"
      )
      pendingStart = false
      cancelStartGiveUp()
      pip.startPictureInPicture()
    } else {
      // possible/首帧未就绪：挂起请求，KVO 置位或帧泵出帧后补发，
      // 2 秒未就绪放弃（防陈旧请求在意外时机触发 PiP）。
      diagLog(
        "mv pip: startPip pending (possible=\(pip.isPictureInPicturePossible), hasFrame=\(hasFrame))"
      )
      pendingStart = true
      scheduleStartGiveUp()
    }
  }

  /// possible 置位/首帧就绪后补发挂起的启动请求（KVO 与帧泵两处触发）。
  private func startIfPending() {
    guard pendingStart, hasFrame, let pip = pipController,
      pip.isPictureInPicturePossible, !pip.isPictureInPictureActive
    else { return }
    pendingStart = false
    cancelStartGiveUp()
    diagLog("mv pip: startIfPending → startPictureInPicture")
    pip.startPictureInPicture()
  }

  private func scheduleStartGiveUp() {
    cancelStartGiveUp()
    let work = DispatchWorkItem { [weak self] in
      guard let self, self.pendingStart else { return }
      self.pendingStart = false
      self.backgroundOnStart = false
      self.diagLog("mv pip: start gave up — not possible in 2s")
    }
    startGiveUpWork = work
    DispatchQueue.main.asyncAfter(deadline: .now() + 2, execute: work)
  }

  private func cancelStartGiveUp() {
    startGiveUpWork?.cancel()
    startGiveUpWork = nil
  }

  /// 立即拉一帧入队（不等 vsync）：PiP 启动瞬间层内必须有内容，否则系统
  /// PegasusErrorDomain -1003 拒绝启动。hasNewPixelBuffer 守卫使重复调用
  /// 无副作用（无新帧时直接返回）。
  private func primeFirstFrame() {
    if lastEnqueuePTS == nil {
      displayLinkTick()
    }
  }

  /// 退后台瞬间防御性激活音频会话：会话不活跃时系统会在后台暂停视频
  /// 播放（音乐播放器暂停时可能把共享会话去激活）。失败仅记日志。
  private func reactivateAudioSession(_ stage: String) {
    do {
      let session = AVAudioSession.sharedInstance()
      if session.category != .playback {
        try session.setCategory(.playback, mode: .moviePlayback)
      }
      try session.setActive(true)
    } catch {
      diagLog(
        "mv pip: session re-activate (\(stage)) failed: \(error.localizedDescription)"
      )
    }
  }

  // MARK: - 绑定 video_player 的 AVPlayer

  /// 从已发布的 video_player_avfoundation 插件实例中取出 MV 的 AVPlayer。
  private func resolveActiveVideoPlayer() -> AVPlayer? {
    guard let vc = Self.findFlutterViewController() else {
      diagLog("mv pip: flutter vc not found")
      return nil
    }
    let registry = vc as? FlutterPluginRegistry
    guard
      let published = registry?.valuePublished(byPlugin: "VideoPlayerPlugin")
    else {
      diagLog("mv pip: VideoPlayerPlugin instance not published")
      return nil
    }
    var best: (id: Int64, player: AVPlayer)?
    for child in Mirror(reflecting: published).children {
      guard child.label == "playersByIdentifier" else { continue }
      for entry in Mirror(reflecting: child.value).children {
        var id: Int64?
        var player: AVPlayer?
        for kv in Mirror(reflecting: entry.value).children {
          switch kv.label {
          case "key": id = kv.value as? Int64
          case "value":
            // 兼容两代插件实现：Swift 类沿 superclassMirror 链反射；
            // ObjC 类走 KVC 读公开的 @property player。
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
      diagLog(
        "mv pip: no video player in plugin registry (dict missing or player nil)")
    } else {
      diagLog("mv pip: player resolved (id=\(best!.id))")
    }
    return best?.player
  }

  /// 沿 Mirror 链（含父类）找第一个 AVPlayer 存储属性。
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

  /// 系统同一进程同时只允许一个活跃 PiP 会话：歌词/识曲悬浮窗的控制器
  /// 建后常驻不拆，会让本 PiP 的 startPictureInPicture 被 Pegasus 以
  /// -1003 拒绝。MV PiP 准备/启动前先挂起并拆除它们的全部基础设施
  ///（闲置时由各自的 buildInfrastructureIfNeeded 懒重建）。
  private func suspendOtherPips() {
    LyricsPipManager.shared.suspendForExternalPip()
    SongRecognitionPipManager.shared.suspendForExternalPip()
  }

  /// 绑定当前 AVPlayer 并构建 sample-buffer PiP（幂等；player 换了会重建）。
  @discardableResult
  private func prepareIfNeeded() -> Bool {
    guard AVPictureInPictureController.isPictureInPictureSupported() else {
      return false
    }
    suspendOtherPips()
    if pipController != nil, boundPlayer?.currentItem != nil,
      videoOutput != nil, displayLayer != nil {
      return true
    }
    guard let player = resolveActiveVideoPlayer(),
      let item = player.currentItem
    else { return false }
    teardown()

    let output = AVPlayerItemVideoOutput(
      pixelBufferAttributes: [
        kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
        kCVPixelBufferOpenGLCompatibilityKey as String: true,
      ])
    item.add(output)
    videoOutput = output
    boundPlayer = player

    // sample-buffer PiP 的启动资格：进程必须持有**活跃**的播放会话。
    // MV 打开时背景音乐被暂停，若会话已被去激活，系统 Pegasus 后端以
    // -1003 拒绝启动（即便 possible 已置位）。这里激活 .playback 会话。
    do {
      let session = AVAudioSession.sharedInstance()
      if session.category != .playback {
        try session.setCategory(.playback, mode: .moviePlayback)
      }
      try session.setActive(true)
    } catch {
      diagLog("mv pip: audio session activate failed: \(error.localizedDescription)")
    }

    let layer = AVSampleBufferDisplayLayer()
    layer.backgroundColor = UIColor.black.cgColor
    layer.videoGravity = .resizeAspect
    // 对齐参考实现：源层放在窗口底层（Flutter 视图之下）的视频区域——
    // 系统的启动/停止动画与「内联层」识别（自动过渡）都以它为基准，
    // 离屏/零尺寸层会让自动过渡失效、动画错位。
    let host = UIView(frame: CGRect(x: 0, y: 0, width: 320, height: 180))
    host.backgroundColor = .clear
    host.isUserInteractionEnabled = false
    host.layer.addSublayer(layer)
    layer.frame = host.bounds
    if let window = Self.hostWindow() {
      let pres = item.presentationSize
      let aspect: CGFloat =
        pres.width > 0 && pres.height > 0
        ? CGFloat(pres.width / pres.height) : 16.0 / 9.0
      let bounds = window.bounds
      var size = CGSize(width: bounds.width, height: bounds.width / aspect)
      if size.height > bounds.height {
        size = CGSize(width: bounds.height * aspect, height: bounds.height)
      }
      let y =
        bounds.height > bounds.width
        ? window.safeAreaInsets.top : (bounds.height - size.height) / 2
      host.frame = CGRect(
        x: (bounds.width - size.width) / 2, y: y,
        width: size.width, height: size.height)
      layer.frame = host.bounds
      // Flutter 视图之下：在窗口层级里但不被看见
      window.insertSubview(host, at: 0)
    }
    hostView = host
    displayLayer = layer

    // PiP 窗口的进度条/时长显示读取层的 controlTimebase（Apple 官方
    // sample-buffer PiP 配方）：源时钟取宿主时钟，时间对齐播放进度、
    // 速率对齐播放速率。tick 里只在漂移超阈值时校正，不逐帧重置
    //（逐帧跳变的时间基会干扰系统启动校验，曾触发 -1003）。
    var timebase: CMTimebase?
    CMTimebaseCreateWithSourceClock(
      allocator: nil, sourceClock: CMClock.hostTimeClock,
      timebaseOut: &timebase)
    if let tb = timebase {
      CMTimebaseSetTime(tb, time: player.currentTime())
      CMTimebaseSetRate(tb, rate: Float64(player.rate))
    }
    layer.controlTimebase = timebase

    pipController = AVPictureInPictureController(
      contentSource: AVPictureInPictureController.ContentSource(
        sampleBufferDisplayLayer: layer, playbackDelegate: self))
    pipController?.delegate = self

    // possible 置位观察：挂起的启动请求（首帧/possible 未就绪时）由此补发
    possibleObservation?.invalidate()
    possibleObservation = pipController?.observe(
      \.isPictureInPicturePossible
    ) { [weak self] _, _ in
      DispatchQueue.main.async { self?.startIfPending() }
    }

    if resignActiveObserver == nil {
      resignActiveObserver = NotificationCenter.default.addObserver(
        forName: UIApplication.willResignActiveNotification,
        object: nil, queue: .main
      ) { [weak self] _ in
        guard let self else { return }
        guard let player = self.boundPlayer, player.currentItem != nil else {
          // 播放器已释放（旧 MV 页销毁）：整体拆除会话。仅关自动过渡标志
          // 不够——PiP 停止-还原后系统再次退后台会无视标志自动恢复 PiP
          //（iOS 记住用户意图），残留的旧内容源会弹出冻结的「直播样式」
          // 浮窗；没有控制器就没有可恢复的源
          self.teardown()
          self.diagLog("mv pip: resign active → player dead, teardown")
          return
        }
        self.wasPlayingBeforeBackground = player.rate > 0
        self.reactivateAudioSession("resign active")
        // 退后台自动画中画：sample-buffer 内容源没有系统托管的内联
        // 呈现层，canStartPictureInPictureAutomaticallyFromInline 的
        // 自动过渡不会触发；须在 willResignActive 宽限窗内显式启动，
        // 视频随浮窗转到桌面（与 Android 行为对齐）。
        if self.autoPipArmed, player.rate > 0,
          self.pipController?.isPictureInPictureActive != true {
          self.diagLog("mv pip: auto start on resign active")
          self.startPip()
        }
      }
    }
    if backgroundEnterObserver == nil {
      backgroundEnterObserver = NotificationCenter.default.addObserver(
        forName: UIApplication.didEnterBackgroundNotification,
        object: nil, queue: .main
      ) { [weak self] _ in
        guard let self else { return }
        self.backgroundTransitionUntil = Date().addingTimeInterval(
          Self.backgroundTransitionGrace)
        self.reactivateAudioSession("did enter background")
        // 真实退后台才记标记（通知在 PiP 停止时也可能发出）
        if UIApplication.shared.applicationState == .background {
          self.enteredBackground = true
        }
        // 兜底：resign active 时 possible 尚未置位（帧泵刚建）则再试一次
        if self.autoPipArmed, self.wasPlayingBeforeBackground,
          self.pipController?.isPictureInPictureActive != true {
          self.startPip()
        }
      }
    }
    // 回前台还原：仅在真实退过后台再回来时关闭浮窗（参考实现同款，
    // 用 enteredBackground 标记防止前台短暂失活——如系统弹窗——误关）。
    if foregroundEnterObserver == nil {
      foregroundEnterObserver = NotificationCenter.default.addObserver(
        forName: UIScene.didActivateNotification,
        object: nil, queue: .main
      ) { [weak self] _ in
        guard let self, self.enteredBackground else { return }
        self.enteredBackground = false
        if self.pipController?.isPictureInPictureActive == true {
          self.diagLog("mv pip: foreground → stop pip (restore in-app)")
          self.pipController?.stopPictureInPicture()
        }
        // 回前台后若绑定播放器已释放（旧 MV 页销毁），拆除整套陈旧基础设施
        if self.boundPlayer?.currentItem == nil {
          self.teardown()
        }
      }
    }
    rateObserver?.invalidate()
    rateObserver = player.observe(\.rate, options: [.new]) { [weak self] p, _ in
      DispatchQueue.main.async {
        guard let self else { return }
        let pipActive = self.pipController?.isPictureInPictureActive == true
        if self.autoPipArmed || pipActive || self.pendingStart {
          self.diagLog("mv pip rate=\(p.rate) (pipActive=\(pipActive))")
        }
        let inTransitionWindow = self.backgroundTransitionUntil.map {
          Date() < $0
        } ?? false
        // 过渡窗内的暂停一律视为系统/插件行为并恢复（PiP 激活或启动在途）；
        // 浮窗里的用户主动暂停由 userPauseRequested 排除。不再依赖
        // autoPipArmed：暂停会经 Dart 同步把开关标记清掉，门控在它上面
        // 恢复永远不会执行（diag18 实锤）。
        guard self.resumeAfterTransition,
          pipActive || self.pendingStart,
          inTransitionWindow,
          p.rate == 0,
          !self.userPauseRequested
        else { return }
        self.diagLog(
          "mv pip: system pause during transition → resume (pipActive=\(pipActive))"
        )
        p.play()
      }
    }
    diagLog("mv pip bound to video player (sample buffer)")
    // 绑定后即启动帧泵持续喂层：层常备内容 → readyForDisplay/possible 置位
    //（退后台自动 PiP 与手动按钮都依赖），否则 possible 恒 false。
    startDisplayLink()
    primeFirstFrame()
    return true
  }

  // MARK: - 帧泵

  private func startDisplayLink() {
    guard displayLink == nil else { return }
    let link = CADisplayLink(target: self, selector: #selector(displayLinkTick))
    // PiP 未激活时 30fps 足够维持层内容（省电）；PiP 激活后全速。
    link.preferredFramesPerSecond = pipController?.isPictureInPictureActive == true
      ? 60 : 30
    link.add(to: .main, forMode: .common)
    displayLink = link
  }

  private func stopDisplayLink() {
    displayLink?.invalidate()
    displayLink = nil
  }

  /// 后台帧泵后备：PiP 激活期间并行跑一个 Timer——退后台（音频后台模式）
  /// 时 CADisplayLink 随屏幕刷新停摆，Timer 仍持续出帧（歌词/识曲悬浮窗
  /// 同款方案）。前台两者并行，displayLink 无新帧时 copy 返回 nil，无害。
  private var backgroundFrameTimer: Timer?

  private func startBackgroundFrameTimer() {
    stopBackgroundFrameTimer()
    let timer = Timer(timeInterval: 1.0 / 30.0, repeats: true) { [weak self] _ in
      self?.displayLinkTick()
    }
    RunLoop.main.add(timer, forMode: .common)
    backgroundFrameTimer = timer
  }

  private func stopBackgroundFrameTimer() {
    backgroundFrameTimer?.invalidate()
    backgroundFrameTimer = nil
  }

  @objc private func displayLinkTick() {
    guard let player = boundPlayer, let item = player.currentItem,
      let output = videoOutput, let layer = displayLayer
    else { return }
    // PTS 用 host 时钟（对齐歌词/识曲悬浮窗配方）：帧带 DisplayImmediately
    // 到达即显示，单調递增不触发层的 PTS 回退拒绝；帧内容仍按 itemTime
    // 从 video output 精确拷贝。
    let hostTime = CMClockGetTime(CMClockGetHostTimeClock())
    let itemTime = output.itemTime(forHostTime: hostTime.seconds)
    // 同步时间基（进度条/时长显示依赖）：速率即时跟随；时间只在漂移
    // 超 0.25s（seek/卡顿）时校正，平时随宿主时钟按播放速率自走。
    if let tb = layer.controlTimebase {
      let rate = Float64(player.rate)
      if abs(CMTimebaseGetRate(tb) - rate) > 0.01 {
        CMTimebaseSetRate(tb, rate: rate)
      }
      let tbTime = CMTimebaseGetTime(tb).seconds
      if !tbTime.isFinite || abs(tbTime - itemTime.seconds) > 0.25 {
        CMTimebaseSetTime(tb, time: itemTime)
      }
    }
    guard
      let pb = output.copyPixelBuffer(
        forItemTime: itemTime, itemTimeForDisplay: nil)
    else { return }
    // 帧 PTS 取时间基时间（参考实现同款：与进度条显示同一时间轴）
    let pts = layer.controlTimebase.map { CMTimebaseGetTime($0) } ?? hostTime
    enqueue(pb, itemTime: pts)
    // PiP 激活期间节流刷新播放状态（时长/进度/暂停态显示）
    if pipController?.isPictureInPictureActive == true,
      hostTime.seconds - lastPlaybackStateInvalidate > 0.5 {
      lastPlaybackStateInvalidate = hostTime.seconds
      pipController?.invalidatePlaybackState()
    }
  }

  /// CVPixelBuffer → CMSampleBuffer → displayLayer。
  private func enqueue(_ pb: CVPixelBuffer, itemTime: CMTime) {
    guard let layer = displayLayer else { return }
    // seek 回退：层拒绝 PTS 回退的帧，先 flush。
    if let last = lastEnqueuePTS, itemTime.seconds < last - 0.5 {
      layer.flush()
      lastEnqueuePTS = nil
    }
    if layer.status == .failed {
      layer.flush()
      lastEnqueuePTS = nil
    }
    var format: CMFormatDescription?
    CMVideoFormatDescriptionCreateForImageBuffer(
      allocator: nil, imageBuffer: pb, formatDescriptionOut: &format)
    guard let format else { return }
    var timing = CMSampleTimingInfo(
      duration: CMTime.invalid,
      presentationTimeStamp: itemTime,
      decodeTimeStamp: CMTime.invalid)
    var sample: CMSampleBuffer?
    CMSampleBufferCreateForImageBuffer(
      allocator: nil, imageBuffer: pb, dataReady: true,
      makeDataReadyCallback: nil, refcon: nil,
      formatDescription: format, sampleTiming: &timing, sampleBufferOut: &sample)
    guard let sample else { return }
    CMSetAttachment(
      sample, key: kCMSampleAttachmentKey_DisplayImmediately as CFString,
      value: kCFBooleanTrue, attachmentMode: kCMAttachmentMode_ShouldPropagate)
    layer.enqueue(sample)
    lastEnqueuePTS = itemTime.seconds
    if !hasFrame {
      hasFrame = true
      // 首帧就绪：启用自动过渡标志 + 补发挂起的启动请求
      updateAutoEnterFlag()
      startIfPending()
    }
  }

  private func teardown() {
    pipController?.delegate = nil
    pipController = nil
    possibleObservation?.invalidate()
    possibleObservation = nil
    pendingStart = false
    cancelStartGiveUp()
    backgroundOnStart = false
    hasFrame = false
    enteredBackground = false
    stopDisplayLink()
    stopBackgroundFrameTimer()
    if let item = boundPlayer?.currentItem, let output = videoOutput {
      item.remove(output)
    }
    videoOutput = nil
    displayLayer?.removeFromSuperlayer()
    displayLayer = nil
    hostView?.removeFromSuperview()
    hostView = nil
    boundPlayer = nil
    lastEnqueuePTS = nil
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
    if let observer = foregroundEnterObserver {
      NotificationCenter.default.removeObserver(observer)
      foregroundEnterObserver = nil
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
    startDisplayLink()
    startBackgroundFrameTimer()
    // PiP 全速拉帧（绑定后待机时 30fps）
    displayLink?.preferredFramesPerSecond = 60
    backgroundTransitionUntil = Date().addingTimeInterval(
      Self.backgroundTransitionGrace)
    // 自动过渡路径不经过 startPip（失活瞬间的显式启动常被系统拒绝，随后
    // 由自动过渡完成启动），恢复标记在此兜底置位：willStart 时在播或
    // 退前在播才恢复；用户暂停的 PiP 不受影响。
    resumeAfterTransition =
      resumeAfterTransition || (boundPlayer?.rate ?? 0 > 0)
      || wasPlayingBeforeBackground
    diagLog(
      "mv pip will start (active=\(pictureInPictureController.isPictureInPictureActive), rate=\(boundPlayer?.rate ?? -1))"
    )
    notifyPipMode(true)
  }

  func pictureInPictureControllerDidStartPictureInPicture(
    _ pictureInPictureController: AVPictureInPictureController
  ) {
    // 手动路径：PiP 已接管视频，把应用送回桌面（参考实现同款——
    // 与 Android「点击画中画就缩到桌面」对齐）。
    if backgroundOnStart {
      backgroundOnStart = false
      Self.moveToBackground()
    }
  }

  func pictureInPictureControllerDidStopPictureInPicture(
    _ pictureInPictureController: AVPictureInPictureController
  ) {
    wasPlayingBeforeBackground = false
    backgroundTransitionUntil = nil
    resumeAfterTransition = false
    userPauseRequested = false
    stopDisplayLink()
    stopBackgroundFrameTimer()
    // 会话结束按当前条件重算自动过渡标志：播放器健在且开关仍开则重新
    // armed（还原 MV 页后上划仍能自动 PiP）；播放器已释放则保持关闭
    updateAutoEnterFlag()
    notifyPipMode(false)
    diagLog("mv pip stopped")
  }

  func pictureInPictureController(
    _ pictureInPictureController: AVPictureInPictureController,
    failedToStartPictureInPictureWithError error: Error
  ) {
    wasPlayingBeforeBackground = false
    backgroundTransitionUntil = nil
    pendingStart = false
    backgroundOnStart = false
    resumeAfterTransition = false
    stopDisplayLink()
    stopBackgroundFrameTimer()
    notifyPipMode(false)
    diagLog("mv pip start failed: \(error.localizedDescription)")
  }

  func pictureInPictureController(
    _ pictureInPictureController: AVPictureInPictureController,
    restoreUserInterfaceForPictureInPictureStopWithCompletionHandler
    completionHandler: @escaping (Bool) -> Void
  ) {
    // 应用保持全屏显示 MV 页，无需恢复界面操作。
    completionHandler(true)
  }

  // MARK: - AVPictureInPictureSampleBufferPlaybackDelegate
  // PiP 窗口的播放控制全部映射到 AVPlayer——系统不再自作主张。

  func pictureInPictureController(
    _ pictureInPictureController: AVPictureInPictureController,
    setPlaying playing: Bool
  ) {
    // 浮窗播放控制的用户意图：暂停在过渡窗内也不得被自动恢复覆盖
    userPauseRequested = !playing
    if playing { boundPlayer?.play() } else { boundPlayer?.pause() }
    pictureInPictureController.invalidatePlaybackState()
  }

  func pictureInPictureControllerIsPlaybackPaused(
    _ pictureInPictureController: AVPictureInPictureController
  ) -> Bool {
    boundPlayer?.rate == 0
  }

  func pictureInPictureControllerTimeRangeForPlayback(
    _ pictureInPictureController: AVPictureInPictureController
  ) -> CMTimeRange {
    let duration = boundPlayer?.currentItem?.duration ?? .zero
    // duration 尚未加载/无限流时给系统合法区间（非法区间会被 Pegasus
    // 以 -1003 拒绝启动）
    if duration.isNumeric, duration.seconds.isFinite, duration.seconds > 0 {
      return CMTimeRange(start: .zero, duration: duration)
    }
    return CMTimeRange(start: .zero, duration: .positiveInfinity)
  }

  func pictureInPictureController(
    _ pictureInPictureController: AVPictureInPictureController,
    skipByInterval skipInterval: CMTime,
    completion completionHandler: @escaping () -> Void
  ) {
    guard let player = boundPlayer else {
      completionHandler()
      return
    }
    var target = player.currentTime() + skipInterval
    let dur = player.currentItem?.duration ?? .zero
    if dur.isNumeric, dur.seconds.isFinite {
      if target.seconds < 0 { target = .zero }
      if target.seconds > dur.seconds { target = dur }
    }
    player.seek(to: target) { _ in completionHandler() }
  }

  func pictureInPictureController(
    _ pictureInPictureController: AVPictureInPictureController,
    didTransitionToRenderSize newSize: CMVideoDimensions
  ) {
    // 层随窗口尺寸自适应（videoGravity 已处理），无需操作。
  }
}
