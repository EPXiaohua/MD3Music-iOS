//
//  WidgetSync.swift
//  Runner
//
//  iOS 桌面小组件数据同步：接收 Dart 侧 HomeWidgetService 推送的播放状态
//  （channel 与 Android 同名：com.md3music.md3music/home_widget），写入
//  App Group 共享容器，并触发 MD3Widget extension 刷新时间线。
//
//  数据协议（App Group UserDefaults key "widget_state"）：
//  {
//    "title": String, "artist": String,
//    "isPlaying": Bool, "position": Int(ms), "duration": Int(ms),
//    "updatedAt": Double(时间戳，widget 侧按墙钟推进进度),
//    "colors": { "panelBg": Int(ARGB), ... }   // 可缺省，缺省用系统语义色
//  }
//  封面：固定写入共享容器 widget_cover.png，每次切歌覆盖。
//
//  交互：widget 上的播放/暂停、下一首按钮（iOS 17 AppIntent）把命令写入
//  App Group（key "widget_command"）并打开 app；app 回前台时这里把命令
//  转发给 Dart（invokeMethod "widgetCommand"），由 Dart 执行实际播放控制。
//

import Flutter
import UIKit
import WidgetKit

final class WidgetSync {
  static let shared = WidgetSync()

  static let appGroupId = "group.com.md3music.md3music"
  private static let stateKey = "widget_state"
  private static let commandKey = "widget_command"
  private static let coverFileName = "widget_cover.png"
  /// UI 使用的颜色角色 key（与 Android MusicWidgetProvider 协议一致）
  static let colorKeys = [
    "panelBg", "primary", "onPrimary", "surfaceHigh",
    "onSurface", "onSurfaceVariant", "outlineVariant",
  ]

  private var channel: FlutterMethodChannel?
  private var themeColors: [String: Int] = [:]
  /// 最近一次推送的播放状态（内存缓存）。初始化时从 App Group 读回上一次
  /// 进程写入的值：updateMusicWidgetTheme 会用 lastState 全量覆写状态，
  /// 若从空 dict 起步（冷启动后主题推送先于播放状态推送），widget_state
  /// 会被写成只剩 colors 的空状态 → 小组件显示「未在播放」。
  private var lastState: [String: Any] = {
    // 与 groupDefaults 同源：免费签名场景 App Group id 可能被改写，
    // 读回时也要用 resolved id，否则读不到上次写入的状态。
    guard
      let defaults = UserDefaults(suiteName: WidgetSync.resolvedAppGroupId),
      let data = defaults.data(forKey: "widget_state"),
      let dict = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
    else { return [:] }
    return dict
  }()

  private init() {}

  // MARK: - App Group 自动发现
  //
  // 免费签名工具（isideload 等）会自动创建 `group.<bundle>.<TEAM_ID>` 格式的
  // App Group 并用它签发 entitlements，与工程里声明的 appGroupId 不同。
  // 这里通过私有 API SecTaskCopyValueForEntitlement 读取自身签名中的
  // application-groups，逐个验证容器可访问后使用（不上架无审核顾虑），
  // 全部失败再回退声明 id（正式签名 / TrollStore 场景）。

  private static var _resolvedGroupId: String?

  static var resolvedAppGroupId: String {
    if let r = _resolvedGroupId { return r }
    let resolved = findUsableAppGroup() ?? appGroupId
    _resolvedGroupId = resolved
    return resolved
  }

  /// 从签名 entitlements 列出的 group 中找第一个容器可访问的。
  private static func findUsableAppGroup() -> String? {
    var candidates = signedAppGroups() ?? []
    if !candidates.contains(appGroupId) { candidates.append(appGroupId) }
    for g in candidates
    where FileManager.default.containerURL(
      forSecurityApplicationGroupIdentifier: g) != nil
    {
      return g
    }
    return nil
  }

  /// 读自身签名 entitlements 的 com.apple.security.application-groups。
  private static func signedAppGroups() -> [String]? {
    guard
      let security = dlopen(
        "/System/Library/Frameworks/Security.framework/Security", RTLD_LAZY),
      let createSym = dlsym(security, "SecTaskCreateFromSelf"),
      let copySym = dlsym(security, "SecTaskCopyValueForEntitlement")
    else { return nil }
    typealias CreateFn = @convention(c) (CFAllocator?) -> OpaquePointer?
    typealias CopyFn =
      @convention(c) (OpaquePointer?, CFString, UnsafeMutableRawPointer?) ->
      CFTypeRef?
    guard
      let task = unsafeBitCast(createSym, to: CreateFn.self)(nil)
    else { return nil }
    guard
      let value = unsafeBitCast(copySym, to: CopyFn.self)(
        task, "com.apple.security.application-groups" as CFString, nil)
    else { return nil }
    let list = (value as? [Any])?.compactMap { $0 as? String }
    return (list?.isEmpty ?? true) ? nil : list
  }

  private var groupDefaults: UserDefaults? {
    UserDefaults(suiteName: Self.resolvedAppGroupId)
  }

  private var groupContainer: URL? {
    FileManager.default.containerURL(
      forSecurityApplicationGroupIdentifier: Self.resolvedAppGroupId)
  }

  /// 注册 home_widget channel（幂等）。由 AppDelegate.configureChannelsIfPossible 调用。
  func attach(messenger: FlutterBinaryMessenger) {
    guard channel == nil else { return }
    let ch = FlutterMethodChannel(
      name: "com.md3music.md3music/home_widget", binaryMessenger: messenger)
    ch.setMethodCallHandler { [weak self] call, result in
      self?.handle(call: call, result: result)
    }
    channel = ch
    // app 回前台：检查 widget 按钮写入的命令并转发给 Dart
    NotificationCenter.default.addObserver(
      self, selector: #selector(onSceneDidActivate),
      name: UIScene.didActivateNotification, object: nil)
    // 进程内命令通知：widget intent 的 perform 在主 app 进程执行时
    // （AudioPlaybackIntent / foreground immediate），写入命令后立即转发，
    // 无需等回前台；extension 进程中此通知无监听者，无副作用。
    NotificationCenter.default.addObserver(
      self, selector: #selector(onSceneDidActivate),
      name: Notification.Name("com.md3music.widget.command"), object: nil)
  }

  private func handle(call: FlutterMethodCall, result: @escaping FlutterResult) {
    switch call.method {
    case "updateWidget":
      guard let args = call.arguments as? [String: Any] else {
        result(nil)
        return
      }
      applyState(
        title: args["title"] as? String ?? "",
        artist: args["artist"] as? String ?? "",
        isPlaying: args["isPlaying"] as? Bool ?? false,
        positionMs: (args["position"] as? NSNumber)?.intValue ?? 0,
        durationMs: (args["duration"] as? NSNumber)?.intValue ?? 0)
      result(nil)
    case "updateMusicWidgetTheme":
      guard let colors = call.arguments as? [String: Int] else {
        result(nil)
        return
      }
      themeColors = colors
      applyState(lastState: lastState)
      result(nil)
    case "updateFmWidget":
      // 私人FM卡（iOS 中号小组件）：全量快照写 App Group，封面由这里
      // 按 URL 下载到共享容器（对齐 Android PersonalFmWidgetProvider 的
      // 封面缓存 + 失败冷却范式）
      guard let snapshot = call.arguments as? [String: Any] else {
        result(nil)
        return
      }
      applyFmState(snapshot)
      result(nil)
    case "retryPendingCommand":
      // Dart 侧 widgetCommand handler 就绪后主动请求重试：冷启动（AppIntent
      // 后台拉起 app）时命令可能早于 handler 注册而转发失败并留在 App
      // Group，此时补一次转发，避免必须打开 app 才能触发播放。
      forwardPendingCommand()
      result(nil)
    default:
      result(FlutterMethodNotImplemented)
    }
  }

  /// 写入播放状态并刷新小组件时间线。
  private func applyState(
    title: String, artist: String, isPlaying: Bool,
    positionMs: Int, durationMs: Int
  ) {
    var state = lastState
    state["title"] = title
    state["artist"] = artist
    state["isPlaying"] = isPlaying
    state["position"] = positionMs
    state["duration"] = durationMs
    applyState(lastState: state)
  }

  private func applyState(lastState newState: [String: Any]) {
    lastState = newState
    guard let defaults = groupDefaults else { return }
    var state = newState
    state["updatedAt"] = Date().timeIntervalSince1970
    if !themeColors.isEmpty { state["colors"] = themeColors }
    if let data = try? JSONSerialization.data(withJSONObject: state) {
      defaults.set(data, forKey: Self.stateKey)
    }
    writeCoverIfNeeded()
    if #available(iOS 14.0, *) {
      WidgetCenter.shared.reloadAllTimelines()
    }
  }

  /// 把 NowPlayingManager 缓存的当前封面写入共享容器（切歌时内容变化）。
  private func writeCoverIfNeeded() {
    guard let container = groupContainer,
      let image = NowPlayingManager.shared.lastArtworkImage
    else { return }
    let url = container.appendingPathComponent(Self.coverFileName)
    guard let data = image.jpegData(compressionQuality: 0.9) else { return }
    try? data.write(to: url, options: .atomic)
  }

  // MARK: - 私人FM卡（中号小组件）

  /// FM 快照 key：Dart FmWidgetSync 推的 payload 全量透传（含 colors 12 色）
  private static let fmStateKey = "widget_fm_state"
  /// 快照槽位 key → 共享容器封面文件名
  private static let fmCoverFiles = [
    "coverUrl": "fm_cover.png",
    "nextCover1": "fm_next_1.png",
    "nextCover2": "fm_next_2.png",
    "nextCover3": "fm_next_3.png",
  ]
  /// 槽位已成功写入的 URL（URL 没变就跳过下载）
  private var fmWritten: [String: String] = [:]
  /// 槽位在途下载的 URL
  private var fmInFlight: [String: String] = [:]
  /// 下载失败冷却：60s 内同 URL 不再重试（对齐 Android coverFailedUntil）
  private var fmFailedUntil: [String: Date] = [:]

  /// 写 FM 快照并按需下载封面。快照先落盘（占位图立即可见），封面就绪后
  /// 再刷一次时间线（对应 Android 的 ACTION_FM_COVER_READY 重绘）。
  private func applyFmState(_ snapshot: [String: Any]) {
    guard let defaults = groupDefaults else { return }
    var state = snapshot
    state["updatedAt"] = Date().timeIntervalSince1970
    if let data = try? JSONSerialization.data(withJSONObject: state) {
      defaults.set(data, forKey: Self.fmStateKey)
    }
    for (key, file) in Self.fmCoverFiles {
      let url = snapshot[key] as? String ?? ""
      guard !url.isEmpty else { continue }
      if fmWritten[file] == url || fmInFlight[file] == url { continue }
      if let until = fmFailedUntil[url], until > Date() { continue }
      fmInFlight[file] = url
      downloadFmCover(url, file: file)
    }
    if #available(iOS 14.0, *) {
      WidgetCenter.shared.reloadAllTimelines()
    }
  }

  private func downloadFmCover(_ urlString: String, file: String) {
    guard let url = URL(string: urlString) else {
      fmInFlight.removeValue(forKey: file)
      return
    }
    var request = URLRequest(url: url)
    request.timeoutInterval = 8
    request.setValue("Mozilla/5.0", forHTTPHeaderField: "User-Agent")
    URLSession.shared.dataTask(with: request) { [weak self] data, response, _ in
      DispatchQueue.main.async {
        guard let self else { return }
        self.fmInFlight.removeValue(forKey: file)
        let code = (response as? HTTPURLResponse)?.statusCode
        let ok = code.map { (200..<300).contains($0) } ?? false
        if ok, let data, let image = UIImage(data: data),
          let jpeg = image.jpegData(compressionQuality: 0.9),
          let container = self.groupContainer
        {
          try? jpeg.write(
            to: container.appendingPathComponent(file), options: .atomic)
          self.fmWritten[file] = urlString
          if #available(iOS 14.0, *) {
            WidgetCenter.shared.reloadAllTimelines()
          }
        } else {
          self.fmFailedUntil[urlString] = Date().addingTimeInterval(60)
        }
      }
    }.resume()
  }

  // MARK: - Widget 按钮命令（iOS 17 AppIntent 写入，app 回前台转发）

  /// 由 MD3Widget 的 AppIntent 调用：记录命令（下一步由 app 回前台转发 Dart）。
  static func writeCommand(_ action: String) {
    UserDefaults(suiteName: resolvedAppGroupId)?.set(
      action, forKey: commandKey)
  }

  @objc private func onSceneDidActivate() {
    forwardPendingCommand()
  }

  /// 把待处理命令转发给 Dart 执行（播放/暂停、下一首）。
  ///
  /// 冷启动竞态：scene didActivate 早于 Dart 侧 PlayerProvider 注册
  /// widgetCommand handler，此时 invoke 会收到 MethodNotImplemented——
  /// 只有 Dart 成功消费后才删命令，失败（含未实现）留给下次回前台重试。
  /// （旧实现先删后发，冷启动第一跳必丢命令，小组件点播放没反应。）
  private func forwardPendingCommand() {
    guard channel != nil, let defaults = groupDefaults,
      let action = defaults.string(forKey: Self.commandKey)
    else { return }
    channel?.invokeMethod("widgetCommand", arguments: ["action": action]) {
      reply in
      // reply 为 nil = Dart 成功消费（handler 返回 null）才删命令；
      // 未注册 handler（NotImplemented）或通道异常都留在 App Group，
      // 由下次回前台（scene didActivate）重试。
      if reply == nil {
        defaults.removeObject(forKey: Self.commandKey)
      }
    }
  }

  // MARK: - 小组件 URL scheme（iOS 15/16 无 AppIntent 的按钮路径）

  /// 处理小组件按钮经 `md3music://widget/<action>` 打开 app 的命令。
  /// 命令落 App Group 后走与 AppIntent 相同的转发链路：channel 就绪立即
  /// 转发，否则由 scene didActivate（Flutter 引擎就绪后）补发。
  func handleWidgetURL(_ url: URL) {
    guard url.scheme == "md3music", url.host == "widget" else { return }
    let action = url.path.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
    let allowed = [
      "play_pause", "next", "previous",
      // 私人FM卡（中号）按钮
      "fm_play_pause", "fm_toggle_favorite", "fm_select_station",
      "fm_open_track_1", "fm_open_track_2", "fm_open_track_3",
      "fm_open_player", "fm_open_login",
    ]
    guard allowed.contains(action) else { return }
    Self.writeCommand(action)
    forwardPendingCommand()
  }
}
