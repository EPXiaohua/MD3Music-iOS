// MV 播放页「点击切换控件显隐」取证测试（chewie 1.17.4 行为）。
//
// 结论（详见各用例断言）：
// 1. 视频非中央区域的点击可以正常切换控件显隐；
// 2. 视频正中央存在 chewie 隐形中央圆钮（replay_10/播放暂停/forward_10），
//    showPlayButton:false 也只是 opacity 0、不豁免命中测试 —— 点中即变成
//    暂停/播放循环，控件永不隐藏，只能等自动隐藏计时器。这正是真机上
//    「点一下显示控件，再点不隐藏」的根因（用户习惯性点画面中央）。
//    修复：页面用中央命中板接管该区域（mv_player_page.dart
//    _onCenterPlateTap），播放/暂停移到右上角按钮组。
import 'dart:async';

import 'package:chewie/chewie.dart';
// 刻意引用内部路径：与 mv_player_page.dart 的桥接同口径。
// ignore: implementation_imports
import 'package:chewie/src/notifiers/player_notifier.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:provider/provider.dart';
import 'package:video_player/video_player.dart';
import 'package:video_player_platform_interface/video_player_platform_interface.dart';

/// 最小化内存版 VideoPlayerPlatform（对齐 chewie 仓库自带的测试桩）。
class _FakeVideoPlayerPlatform extends VideoPlayerPlatform {
  final Map<int, StreamController<VideoEvent>> _events = {};
  final Map<int, bool> _playing = {};
  final Map<int, double> _volumes = {};
  int _nextPlayerId = 1;

  @override
  Future<void> init() async {}

  @override
  Future<int?> createWithOptions(VideoCreationOptions options) async {
    final playerId = _nextPlayerId++;
    // ignore: close_sinks
    _events[playerId] = StreamController<VideoEvent>.broadcast();
    return playerId;
  }

  @override
  Future<void> dispose(int playerId) async {
    await _events.remove(playerId)?.close();
  }

  @override
  Stream<VideoEvent> videoEventsFor(int playerId) {
    scheduleMicrotask(() {
      _events[playerId]?.add(
        VideoEvent(
          eventType: VideoEventType.initialized,
          duration: const Duration(minutes: 5),
          size: const Size(1920, 1080),
        ),
      );
    });
    return _events[playerId]!.stream;
  }

  @override
  Future<void> setLooping(int playerId, bool looping) async {}

  @override
  Future<void> play(int playerId) async {
    _playing[playerId] = true;
  }

  @override
  Future<void> pause(int playerId) async {
    _playing[playerId] = false;
  }

  @override
  Future<void> setVolume(int playerId, double volume) async {
    _volumes[playerId] = volume;
  }

  @override
  Future<void> setPlaybackSpeed(int playerId, double speed) async {}

  @override
  Future<void> seekTo(int playerId, Duration position) async {}

  @override
  Future<Duration> getPosition(int playerId) async => Duration.zero;

  @override
  Future<void> setMixWithOthers(bool mixWithOthers) async {}

  @override
  Future<void> setWebOptions(int playerId, VideoPlayerWebOptions options) async {}

  @override
  Future<void> setPreventsDisplaySleepDuringVideoPlayback(
    int playerId,
    bool preventsDisplaySleep,
  ) async {}

  @override
  Widget buildView(int playerId) => const SizedBox.expand();

  @override
  Widget buildViewWithOptions(VideoViewOptions options) =>
      const SizedBox.expand();
}

void main() {
  setUp(() {
    VideoPlayerPlatform.instance = _FakeVideoPlayerPlatform();
  });

  // 与 mv_player_page.dart 的 ChewieController 配置逐项一致：
  // allowDoubleTapSeek: false / allowMuting: false / showOptions: false /
  // allowFullScreen: false。[showPlayButton] 可覆盖，用于取证 opacity 0
  // 的中央按钮是否仍拦截点击。
  Future<(VideoPlayerController, PlayerNotifier, ChewieController)>
  pumpMvLikeChewie(
    WidgetTester tester, {
    bool showPlayButton = true,
    // 非空时以页面结构 Stack[Chewie, child] 泵出（验证中央命中板用）。
    // child 里的回调只能延迟到点击时再读 notifier（构建期尚未捕获）。
    Positioned? stackChild,
  }) async {
    final controller = VideoPlayerController.networkUrl(
      Uri.parse('https://example.com/fake.mp4'),
    );
    await controller.initialize();
    await controller.setVolume(1.0);
    await controller.play();

    PlayerNotifier? capturedNotifier;
    final chewieController = ChewieController(
      videoPlayerController: controller,
      autoPlay: true,
      looping: false,
      showControls: true,
      allowDoubleTapSeek: false,
      allowMuting: false,
      showPlayButton: showPlayButton,
      showOptions: false,
      allowFullScreen: false,
      overlay: Builder(
        builder: (context) {
          // overlay 在 Chewie 子树内，能读到页面桥接用的 PlayerNotifier。
          capturedNotifier = Provider.of<PlayerNotifier>(context, listen: false);
          return const SizedBox.shrink();
        },
      ),
    );

    final Widget player = stackChild != null
        ? Stack(
            fit: StackFit.expand,
            children: [
              Chewie(controller: chewieController),
              stackChild,
            ],
          )
        : Chewie(controller: chewieController);

    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: Center(
            child: AspectRatio(
              aspectRatio: 16 / 9,
              child: player,
            ),
          ),
        ),
      ),
    );
    // showControlsOnInitialize 的 200ms 计时器 + 事件微任务。
    await tester.pump(const Duration(milliseconds: 300));

    final notifier = capturedNotifier;
    expect(notifier, isNotNull, reason: 'overlay 未捕获到 PlayerNotifier');
    return (controller, notifier!, chewieController);
  }

  /// 收尾：暂停 cancels 播放中的周期 position timer，并把剩余计时器走完，
  /// 避免 teardown 报 timersPending。
  Future<void> teardown(
    WidgetTester tester,
    VideoPlayerController controller,
  ) async {
    await controller.pause();
    await tester.pump(const Duration(seconds: 4));
  }

  testWidgets('视频非中央区域：点击可正常切换显隐（对照组）', (tester) async {
    final (controller, notifier, chewieController) = await pumpMvLikeChewie(tester);
    expect(controller.value.isPlaying, isTrue, reason: '前置：视频应处于播放中');
    expect(notifier.hideStuff, isFalse, reason: '初始（200ms 后）控件应可见');

    final videoCenter = tester.getCenter(find.byType(Chewie));
    final videoSize = tester.getSize(find.byType(Chewie));
    // 点在左侧 1/4 处：避开中央播放/快进退三个按钮（中心横带）。
    final tapPoint = Offset(videoSize.width * 0.25, videoCenter.dy);

    // 第 1 次点击：当前可见 → _displayTapped=false → 走 _cancelAndRestartTimer（仍显示）。
    await tester.tapAt(tapPoint);
    await tester.pump(const Duration(milliseconds: 100));
    debugPrint('[tap1] hideStuff=${notifier.hideStuff}');

    // 第 2 次点击：用户期望「隐藏」。
    await tester.tapAt(tapPoint);
    await tester.pump(const Duration(milliseconds: 100));
    debugPrint('[tap2] hideStuff=${notifier.hideStuff}');
    expect(notifier.hideStuff, isTrue,
        reason: '第 2 次点击（可见态、播放中、_displayTapped=true）应隐藏控件');

    // 第 3 次点击：隐藏态下点击应重新显示。
    await tester.tapAt(tapPoint);
    await tester.pump(const Duration(milliseconds: 100));
    debugPrint('[tap3] hideStuff=${notifier.hideStuff}');
    expect(notifier.hideStuff, isFalse, reason: '隐藏态点击应重新显示控件');

    await teardown(tester, controller);
  });

  testWidgets('自动隐藏后（3s）：点击显示 → 再点击应隐藏', (tester) async {
    final (controller, notifier, chewieController) = await pumpMvLikeChewie(tester);

    // 等 3s 自动隐藏计时器走完。
    await tester.pump(const Duration(seconds: 4));
    expect(notifier.hideStuff, isTrue, reason: '3s 后控件应自动隐藏');

    final videoSize = tester.getSize(find.byType(Chewie));
    final videoCenter = tester.getCenter(find.byType(Chewie));
    final tapPoint = Offset(videoSize.width * 0.25, videoCenter.dy);

    // 隐藏态点击 → 显示（此时点击穿过 AbsorbPointer 落到外层 GestureDetector）。
    await tester.tapAt(tapPoint);
    await tester.pump(const Duration(milliseconds: 100));
    debugPrint('[hidden→tap1] hideStuff=${notifier.hideStuff}');
    expect(notifier.hideStuff, isFalse, reason: '隐藏态点击应显示控件');

    // 再点击 → 用户期望隐藏（真机症状：这里不隐藏）。
    await tester.tapAt(tapPoint);
    await tester.pump(const Duration(milliseconds: 100));
    debugPrint('[hidden→tap2] hideStuff=${notifier.hideStuff}');
    expect(notifier.hideStuff, isTrue, reason: '显示态再点击应隐藏控件');

    await teardown(tester, controller);
  });

  testWidgets('取证：正中央圆钮点击 → 暂停/播放循环，控件永不隐藏（真机根因）', (tester) async {
    final (controller, notifier, chewieController) = await pumpMvLikeChewie(tester);

    final videoCenter = tester.getCenter(find.byType(Chewie));
    // 第 1 次：播放中点正中央 → _playPause：暂停 + 显示控件 + 取消隐藏计时器。
    await tester.tapAt(videoCenter);
    await tester.pump(const Duration(milliseconds: 100));
    debugPrint('[center-tap1] isPlaying=${controller.value.isPlaying} '
        'hideStuff=${notifier.hideStuff}');
    expect(controller.value.isPlaying, isFalse,
        reason: '正中央点击被中央播放圆钮拦截 → 视频被暂停（而非切换显隐）');
    expect(notifier.hideStuff, isFalse, reason: '控件显示且计时器被取消，不会自动隐藏');

    // 第 2 次：已暂停点正中央 → 恢复播放 + 显示 + 重启计时器（仍不隐藏）。
    await tester.tapAt(videoCenter);
    await tester.pump(const Duration(milliseconds: 100));
    debugPrint('[center-tap2] isPlaying=${controller.value.isPlaying} '
        'hideStuff=${notifier.hideStuff}');
    expect(controller.value.isPlaying, isTrue, reason: '第 2 次点击恢复播放');
    expect(notifier.hideStuff, isFalse, reason: '控件依旧显示（只是重启了 3s 计时器）');

    // 第 3 次：又暂停 + 显示。连点中央永远在暂停/播放间循环 —— 控件只能
    // 等计时器隐藏，无法通过点击隐藏（真机症状）。
    await tester.tapAt(videoCenter);
    await tester.pump(const Duration(milliseconds: 100));
    expect(controller.value.isPlaying, isFalse, reason: '第 3 次点击再次暂停');

    await teardown(tester, controller);
  });

  testWidgets('取证：中央横带区域(非圆钮)的点击走显隐切换', (tester) async {
    final (controller, notifier, chewieController) = await pumpMvLikeChewie(tester);

    final videoSize = tester.getSize(find.byType(Chewie));
    final videoCenter = tester.getCenter(find.byType(Chewie));

    // 中央 X、上方 1/4 高度：命中 CenterPlayButton 的全高 opaque 条带，
    // 但不在 56pt 圆钮本身上。
    final bandPoint = Offset(videoCenter.dx, videoSize.height * 0.2);
    await tester.tapAt(bandPoint);
    await tester.pump(const Duration(milliseconds: 100));
    debugPrint('[band-tap1] hideStuff=${notifier.hideStuff} '
        'isPlaying=${controller.value.isPlaying}');

    await tester.tapAt(bandPoint);
    await tester.pump(const Duration(milliseconds: 100));
    debugPrint('[band-tap2] hideStuff=${notifier.hideStuff} '
        'isPlaying=${controller.value.isPlaying}');
    expect(notifier.hideStuff, isTrue,
        reason: '中央条带(非圆钮)点击也应隐藏控件');

    await teardown(tester, controller);
  });

  testWidgets('取证：showPlayButton=false 时 opacity0 圆钮仍拦截中央点击', (tester) async {
    final (controller, notifier, chewieController) = await pumpMvLikeChewie(
      tester,
      showPlayButton: false,
    );

    final videoCenter = tester.getCenter(find.byType(Chewie));
    // 第 1 次：播放中点正中央 —— 圆钮虽不可见但仍拦截 → 暂停。
    await tester.tapAt(videoCenter);
    await tester.pump(const Duration(milliseconds: 100));
    debugPrint('[spf-false-tap1] isPlaying=${controller.value.isPlaying} '
        'hideStuff=${notifier.hideStuff}');
    expect(controller.value.isPlaying, isFalse,
        reason: 'opacity 0 不豁免命中测试：隐形圆钮仍把点击拦截成暂停（死区证据）');
    expect(notifier.hideStuff, isFalse, reason: '控件显示且计时器被取消');

    // 第 2 次：恢复播放，控件依旧不隐藏 —— 连点只会在暂停/播放间循环。
    await tester.tapAt(videoCenter);
    await tester.pump(const Duration(milliseconds: 100));
    debugPrint('[spf-false-tap2] isPlaying=${controller.value.isPlaying} '
        'hideStuff=${notifier.hideStuff}');
    expect(controller.value.isPlaying, isTrue, reason: '第 2 次点击恢复播放');
    expect(notifier.hideStuff, isFalse, reason: '控件永不隐藏 —— 真机症状复现');

    await teardown(tester, controller);
  });

  testWidgets('修复方案验证：点击板接管后，播放/暂停态点击都只切换显隐', (tester) async {
    // 页面侧结构与 mv_player_page.dart _buildVideoStack 一致：
    // Stack[Chewie, 全区域点击板]，点击逻辑与 _toggleOverlayControls 同口径
    // （与播放状态无关，绝不顺带恢复播放）。
    PlayerNotifier? plateNotifier;
    Timer? pageHideTimer;
    void showOverlay(PlayerNotifier n) {
      pageHideTimer?.cancel();
      n.hideStuff = false;
      pageHideTimer = Timer(const Duration(seconds: 3), () {
        if (!n.hideStuff) n.hideStuff = true;
      });
    }

    void onPlateTap() {
      final n = plateNotifier;
      if (n == null) return;
      if (n.hideStuff) {
        showOverlay(n);
      } else {
        pageHideTimer?.cancel();
        n.hideStuff = true;
      }
    }

    final (controller, notifier, chewieController) = await pumpMvLikeChewie(
      tester,
      showPlayButton: false,
      stackChild: Positioned.fill(
        child: GestureDetector(
          behavior: HitTestBehavior.opaque,
          onTap: onPlateTap,
        ),
      ),
    );
    plateNotifier = notifier;
    await tester.pump(const Duration(milliseconds: 300));

    final videoCenter = tester.getCenter(find.byType(Chewie));
    // 播放中、控件可见：点击 → 隐藏（不被隐形圆钮拦截成暂停）。
    await tester.tapAt(videoCenter);
    await tester.pump(const Duration(milliseconds: 100));
    expect(controller.value.isPlaying, isTrue, reason: '不应被拦截成暂停');
    expect(notifier.hideStuff, isTrue, reason: '点击应隐藏控件');

    // 隐藏态：点击 → 唤出控件。
    await tester.tapAt(videoCenter);
    await tester.pump(const Duration(milliseconds: 100));
    expect(notifier.hideStuff, isFalse, reason: '隐藏态点击应唤出控件');

    // 唤出后 3s 自动隐藏（页面计时器口径）。
    await tester.pump(const Duration(seconds: 4));
    expect(notifier.hideStuff, isTrue, reason: '唤出后 3s 应自动隐藏');

    // 暂停态：先暂停，再点击 → 只隐藏控件，绝不恢复播放（用户核心诉求）。
    await tester.tapAt(videoCenter);
    await tester.pump(const Duration(milliseconds: 100));
    expect(notifier.hideStuff, isFalse, reason: '隐藏态点击应唤出控件');
    controller.pause();
    await tester.pump(const Duration(milliseconds: 100));
    expect(controller.value.isPlaying, isFalse, reason: '前置：已暂停');

    await tester.tapAt(videoCenter);
    await tester.pump(const Duration(milliseconds: 100));
    expect(controller.value.isPlaying, isFalse,
        reason: '暂停态点击只隐藏控件，不得恢复播放');
    expect(notifier.hideStuff, isTrue, reason: '暂停态点击应隐藏控件');

    pageHideTimer?.cancel();
    await teardown(tester, controller);
  });
}
