import 'dart:async' show StreamSubscription, Timer, unawaited;
import 'dart:convert' show ascii, utf8;
import 'dart:io' show Platform;
import 'dart:math' show max, min;
import 'dart:ui' as ui;

import 'package:PiliPlus/common/assets.dart';
import 'package:PiliPlus/http/browser_ua.dart';
import 'package:PiliPlus/http/constants.dart';
import 'package:PiliPlus/http/loading_state.dart';
import 'package:PiliPlus/http/video.dart';
import 'package:PiliPlus/models/common/account_type.dart';
import 'package:PiliPlus/models/common/audio_normalization.dart';
import 'package:PiliPlus/models/common/super_resolution_type.dart';
import 'package:PiliPlus/models/common/video/video_type.dart';
import 'package:PiliPlus/models/user/danmaku_rule.dart';
import 'package:PiliPlus/models/video/play/url.dart';
import 'package:PiliPlus/models_new/video/video_shot/data.dart';
import 'package:PiliPlus/pages/danmaku/danmaku_model.dart';
import 'package:PiliPlus/pages/sponsor_block/block_mixin.dart';
import 'package:PiliPlus/plugin/pl_player/models/data_source.dart';
import 'package:PiliPlus/plugin/pl_player/models/data_status.dart';
import 'package:PiliPlus/plugin/pl_player/models/double_tap_type.dart';
import 'package:PiliPlus/plugin/pl_player/models/duration.dart';
import 'package:PiliPlus/plugin/pl_player/models/fullscreen_mode.dart';
import 'package:PiliPlus/plugin/pl_player/models/heart_beat_type.dart';
import 'package:PiliPlus/plugin/pl_player/models/play_repeat.dart';
import 'package:PiliPlus/plugin/pl_player/models/play_status.dart';
import 'package:PiliPlus/plugin/pl_player/models/video_fit_type.dart';
import 'package:PiliPlus/plugin/pl_player/utils/background_playback.dart';
import 'package:PiliPlus/plugin/pl_player/utils/danmaku_options.dart';
import 'package:PiliPlus/plugin/pl_player/utils/prefetch/edl_rewriter.dart';
import 'package:PiliPlus/plugin/pl_player/utils/prefetch/prefetch_proxy.dart';
import 'package:PiliPlus/plugin/pl_player/utils/prefetch/prefetch_session.dart';
import 'package:PiliPlus/plugin/pl_player/utils/fullscreen.dart';
import 'package:PiliPlus/plugin/pl_player/widgets/screenshot_layout.dart';
import 'package:PiliPlus/services/service_locator.dart';
import 'package:PiliPlus/utils/accounts.dart';
import 'package:PiliPlus/utils/android/android_helper.dart';
import 'package:PiliPlus/utils/android/bindings.g.dart';
import 'package:PiliPlus/utils/asset_utils.dart';
import 'package:PiliPlus/utils/desktop/window_controller.dart';
import 'package:PiliPlus/utils/device_utils.dart';
import 'package:PiliPlus/utils/duration_utils.dart';
import 'package:PiliPlus/utils/extension/box_ext.dart';
import 'package:PiliPlus/utils/extension/native_geometry_ext.dart';
import 'package:PiliPlus/utils/feed_back.dart';
import 'package:PiliPlus/utils/global_data.dart';
import 'package:PiliPlus/utils/image_utils.dart';
import 'package:PiliPlus/utils/ios/pip_helper.dart';
import 'package:PiliPlus/utils/page_utils.dart';
import 'package:PiliPlus/utils/path_utils.dart';
import 'package:PiliPlus/utils/platform_utils.dart';
import 'package:PiliPlus/utils/storage.dart';
import 'package:PiliPlus/utils/storage_key.dart';
import 'package:PiliPlus/utils/storage_pref.dart';
import 'package:PiliPlus/utils/utils.dart';
import 'package:archive/archive.dart' show getCrc32;
import 'package:canvas_danmaku/canvas_danmaku.dart';
import 'package:easy_debounce/easy_throttle.dart';
import 'package:flutter/foundation.dart' show kDebugMode;
import 'package:flutter/services.dart'
    show DeviceOrientation, HapticFeedback, KeyDownEvent;
import 'package:flutter_smart_dialog/flutter_smart_dialog.dart';
import 'package:flutter_volume_controller/flutter_volume_controller.dart';
import 'package:get/get.dart';
import 'package:hive_ce/hive.dart';
import 'package:material_ui/material_ui.dart';
import 'package:media_kit/media_kit.dart';
import 'package:media_kit_video/media_kit_video.dart';
import 'package:native_device_orientation/native_device_orientation.dart';
import 'package:nativeapi/nativeapi.dart' as nativeapi show Size, Rectangle;
import 'package:path/path.dart' as path;
import 'package:screen_brightness_platform_interface/screen_brightness_platform_interface.dart';
import 'package:wakelock_plus/wakelock_plus.dart';
import 'package:window_manager/window_manager.dart';

typedef PlayCallback = Future<void>? Function();
typedef PlayOwner = ({String tag, Type? type});

/// 重开后开播前最多垫这么久的缓冲。重开时缓存是空的，直接开播会撞到末尾；
/// 上限压到 100ms，正常网络下几乎不增加首帧延迟。
const Duration kReopenBufferWait = Duration(milliseconds: 100);

class PlPlayerController with BlockConfigMixin, AudioNormalizationMixin {
  Player? _videoPlayerController;
  VideoController? _videoController;

  static PlPlayerController? _instance;

  PlayerStatus playerStatus = .paused;

  final Rx<DataStatus> dataStatus = Rx(.none);

  Duration? seekToPos;
  bool hasToasted = false;
  final RxBool isSeeking = false.obs;

  final RxInt position = RxInt(0);
  final RxInt seekPosition = RxInt(0);
  int get progress =>
      isSeeking.value && hoverDx == null ? seekPosition.value : position.value;

  int get positionInMilliseconds =>
      videoPlayerController?.state.position.inMilliseconds ?? 0;

  final RxInt buffered = RxInt(0);

  final RxInt duration = RxInt(0);

  int durationInMilliseconds = 0;

  void updateDuration(Duration value) {
    duration.value = value.inSeconds;
    durationInMilliseconds = value.inMilliseconds;
  }

  int _playerCount = 0;

  late double lastPlaybackSpeed = 1.0;
  final RxDouble _playbackSpeed = Pref.playSpeedDefault.obs;
  late final RxDouble _longPressSpeed = Pref.longPressSpeedDefault.obs;

  final RxDouble volume = RxDouble(
    PlatformUtils.isDesktop ? Pref.desktopVolume : 1.0,
  );
  final setSystemBrightness = Pref.setSystemBrightness;

  final RxDouble brightness = (-1.0).obs;

  final RxBool showControls = false.obs;

  final RxBool showBrightnessStatus = false.obs;

  final RxBool longPressStatus = false.obs;

  final RxBool controlsLock = false.obs;

  final RxBool isFullScreen = false.obs;
  bool isLive = false;

  bool _isVertical = false;

  final Rx<VideoFitType> videoFit = Rx(.contain);

  late final RxBool continuePlayInBackground =
      Pref.continuePlayInBackground.obs;

  bool _playRequested = false;
  bool? _openingAutoplay;
  bool _resetOpening = false;
  bool get openingSource => _openingAutoplay != null;
  bool get playbackRequested =>
      _openingAutoplay ??
      (_videoPlayerController?.state.playing == true ||
          playerStatus.isPlaying ||
          (_playRequested && (isBuffering.value || _endedEarly)));

  // 记录历史记录
  int? _aid;
  String? _bvid;
  int? cid;
  int? _epid;
  int? _seasonId;
  int? _pgcType;
  VideoType _videoType = VideoType.ugc;
  int _heartDuration = 0;
  int? width;
  int? height;

  late final tryLook = !Accounts.get(AccountType.video).isLogin && Pref.p1080;

  late DataSource dataSource;

  Timer? _timer;

  Box setting = GStorage.setting;

  // final Durations durations;

  String get bvid => _bvid!;

  /// 视频播放速度
  double get playbackSpeed => _playbackSpeed.value;

  // 长按倍速
  double get longPressSpeed => _longPressSpeed.value;

  /// [videoPlayerController] instance of Player
  Player? get videoPlayerController => _videoPlayerController;

  /// [videoController] instance of Player
  VideoController? get videoController => _videoController;

  bool isMuted = false;

  /// 听视频
  late final RxBool onlyPlayAudio = false.obs;

  /// 镜像
  late final RxBool flipX = false.obs;

  late final RxBool flipY = false.obs;

  final RxBool isBuffering = true.obs;

  /// 全屏方向
  // ignore: unnecessary_getters_setters
  bool get isVertical => _isVertical;

  set isVertical(bool value) {
    _isVertical = value;
  }

  /// 弹幕开关
  late final RxBool enableShowDanmaku = Pref.enableShowDanmaku.obs;
  late final RxBool enableShowLiveDanmaku = Pref.enableShowLiveDanmaku.obs;
  RxBool get enableShowDanmakuAdaptive =>
      isLive ? enableShowLiveDanmaku : enableShowDanmaku;

  late final bool autoPiP = Pref.autoPiP;
  bool get isPipMode =>
      (Platform.isAndroid && AndroidHelper.isPipMode) ||
      (PlatformUtils.isDesktop && isDesktopPip);
  late bool isDesktopPip = false;
  late nativeapi.Rectangle _lastWindowBounds;
  static nativeapi.Rectangle? _lastPipBounds;

  nativeapi.Rectangle _adjustPipBounds(
    nativeapi.Rectangle lastRect,
    nativeapi.Size size,
    double aspectRatio,
  ) {
    final lastSize = lastRect.size;
    final lastOrientation = lastSize.orientation;
    final orientation = size.orientation;

    if (lastOrientation != orientation) {
      final double width, height;
      switch (orientation) {
        case .portrait:
          if (lastSize.width > size.height) {
            height = min(lastSize.width, _lastWindowBounds.size.height);
            width = height * aspectRatio;
          } else {
            height = size.height;
            width = size.width;
          }
        case .landscape:
          if (lastSize.height > size.width) {
            width = lastSize.height;
            height = width / aspectRatio;
          } else {
            height = size.height;
            width = size.width;
          }
      }

      return _lastPipBounds = nativeapi.Rectangle(
        x: lastRect.x,
        y: lastRect.y,
        width: width,
        height: height,
      );
    }
    return _lastPipBounds = nativeapi.Rectangle(
      x: lastRect.x,
      y: lastRect.y,
      width: lastSize.width,
      height: lastSize.width / aspectRatio,
    );
  }

  bool updatePipBounds(Window window) {
    if (isDesktopPip) {
      _lastPipBounds = window.bounds;
      return true;
    }
    return false;
  }

  late final showWindowTitleBar = Pref.showWindowTitleBar;
  late final RxBool isAlwaysOnTop = false.obs;
  void setAlwaysOnTop(bool value, {Window? window}) {
    window ??= WindowController.instance.window;
    if (window == null) return;

    isAlwaysOnTop.value = value;
    window.isAlwaysOnTop = value;
  }

  void exitDesktopPip() {
    final window = WindowController.instance.window;
    if (window == null) return;

    isDesktopPip = false;
    isFullScreen.value = false;
    if (showWindowTitleBar) window.titleBarStyle = .normal;
    window
      ..minimumSize = DeviceUtils.desktopMinSize
      ..bounds = _lastWindowBounds
      ..aspectRatio = 0;
    setAlwaysOnTop(false, window: window);
  }

  void enterDesktopPip() {
    final window = WindowController.instance.window;
    if (window == null) return;

    if (isFullScreen.value) return;

    isDesktopPip = true;
    isFullScreen.value = true;

    _lastWindowBounds = window.bounds;

    if (showWindowTitleBar) window.titleBarStyle = .hidden;

    const shortSide = 280.0;
    const minShortSide = 160.0;
    final nativeapi.Size size;
    final nativeapi.Size minimumSize;
    final state = videoPlayerController!.state;
    int width = state.width;
    int height = state.height;
    if (width == 0) width = this.width ?? 16;
    if (height == 0) height = this.height ?? 9;
    final aspectRatio = width / height;
    if (height > width) {
      size = nativeapi.Size(width: shortSide, height: shortSide / aspectRatio);
      minimumSize = nativeapi.Size(
        width: minShortSide,
        height: minShortSide / aspectRatio,
      );
    } else {
      size = nativeapi.Size(width: shortSide * aspectRatio, height: shortSide);
      minimumSize = nativeapi.Size(
        width: minShortSide * aspectRatio,
        height: minShortSide,
      );
    }

    window.minimumSize = minimumSize;
    setAlwaysOnTop(true, window: window);
    if (_lastPipBounds != null) {
      window.bounds = _adjustPipBounds(_lastPipBounds!, size, aspectRatio);
    } else {
      window.contentSize = size;
    }
    window.aspectRatio = aspectRatio;
  }

  void toggleDesktopPip() {
    if (isDesktopPip) {
      exitDesktopPip();
    } else {
      enterDesktopPip();
    }
  }

  late bool _isAutoEnterPip = false;
  bool get isAutoEnterPip => _isAutoEnterPip;

  static bool get _isCurrVideoPage {
    final routing = Get.routing;
    if (routing.route is! GetPageRoute) {
      return false;
    }
    return _isVideoPage(routing.current);
  }

  static bool _isVideoPage(String routeName) {
    return routeName == '/videoV' || routeName == '/liveRoom';
  }

  void enterPip({bool autoEnter = false}) {
    if (videoPlayerController case NativePlayer(:final state)) {
      if (Platform.isIOS) {
        if (videoController?.id.value case final textureId?) {
          IOSPipHelper.enter(
            textureId,
            width: state.width == 0 ? width : state.width,
            height: state.height == 0 ? height : state.height,
            autoEnter: autoEnter,
            state: _iosPipState(state),
          );
        }
        return;
      }
      PageUtils.enterPip(
        autoEnter: autoEnter,
        width: state.width == 0 ? width : state.width,
        height: state.height == 0 ? height : state.height,
        isLive: isLive,
        isPlaying: playerStatus.isPlaying,
      );
    }
  }

  void _disableAutoEnterPip() {
    if (_isAutoEnterPip) {
      if (Platform.isIOS) {
        IOSPipHelper.disableAutoEnter();
      } else {
        PiliAndroidHelper.disableAutoEnterPip();
      }
    }
  }

  Map<String, Object> _iosPipState(PlayerState state, [Duration? position]) {
    return {
      'isPlaying': playerStatus.isPlaying,
      'isBuffering': isBuffering.value,
      'isLive': isLive,
      'position': (position ?? state.position).inMilliseconds,
      'duration': durationInMilliseconds,
      'speed': state.rate,
    };
  }

  void _updateIOSPip([Duration? position]) {
    if (Platform.isIOS && IOSPipHelper.needsUpdate) {
      if (_videoPlayerController case final player?) {
        IOSPipHelper.update(_iosPipState(player.state, position));
      }
    }
  }

  // 弹幕相关配置
  late final enableTapDm = PlatformUtils.isMobile && Pref.enableTapDm;
  late final enableTwoFingerDoubleTapDm =
      PlatformUtils.isMobile && Pref.enableTwoFingerDoubleTapDm;
  late RuleFilter filters = Pref.danmakuFilterRule;
  // 关联弹幕控制器
  DanmakuController<DanmakuExtra>? danmakuController;
  bool showDanmaku = true;
  Set<int> dmState = <int>{};
  late final mergeDanmaku = Pref.mergeDanmaku;
  late final String midHash = getCrc32(
    ascii.encode(Accounts.main.mid.toString()),
    0,
  ).toRadixString(16);
  late final RxDouble danmakuOpacity = Pref.danmakuOpacity.obs;

  late List<double> speedList = Pref.speedList;
  late bool enableAutoLongPressSpeed = Pref.enableAutoLongPressSpeed;
  late final showControlDuration = Pref.enableLongShowControl
      ? const Duration(seconds: 30)
      : const Duration(seconds: 3);
  // 字幕
  late double subtitleFontScale = Pref.subtitleFontScale;
  late double subtitleFontScaleFS = Pref.subtitleFontScaleFS;
  late int subtitlePaddingH = Pref.subtitlePaddingH;
  int? tmpSubtitlePaddingB;
  late int subtitlePaddingB = Pref.subtitlePaddingB;
  late double subtitleBgOpacity = Pref.subtitleBgOpacity;
  final bool showVipDanmaku = Pref.showVipDanmaku; // loop unswitching
  late double subtitleStrokeWidth = Pref.subtitleStrokeWidth;
  late int subtitleFontWeight = Pref.subtitleFontWeight;

  // settings
  late final showFSActionItem = Pref.showFSActionItem;
  late final enableShrinkVideoSize = Pref.enableShrinkVideoSize;
  late final darkVideoPage = Pref.darkVideoPage;
  late final enableSlideVolumeBrightness = Pref.enableSlideVolumeBrightness;
  late final enableSlideFS = Pref.enableSlideFS;
  late final enableScrollVolume = Pref.enableScrollVolume;
  late final enableDragSubtitle = Pref.enableDragSubtitle;
  late final fastForBackwardInSeconds = Pref.fastForBackwardDuration;
  late final fastForBackwardDuration = Duration(
    seconds: fastForBackwardInSeconds,
  );

  late final horizontalSeasonPanel = Pref.horizontalSeasonPanel;
  late final preInitPlayer = Pref.preInitPlayer;
  late final showRelatedVideo = Pref.showRelatedVideo;
  late final showVideoReply = Pref.showVideoReply;
  late final showBangumiReply = Pref.showBangumiReply;
  late final reverseFromFirst = Pref.reverseFromFirst;
  late final horizontalPreview = Pref.horizontalPreview;
  late final showDmChart = Pref.showDmChart;
  late final showViewPoints = Pref.showViewPoints;
  late final showFsScreenshotBtn = Pref.showFsScreenshotBtn;
  late final showFsLockBtn = Pref.showFsLockBtn;
  late final keyboardControl = Pref.keyboardControl;
  late final uiScale = Pref.uiScale;

  late final bool autoEnterFullScreen = Pref.autoEnterFullScreen;
  late final bool autoExitFullscreen = Pref.autoExitFullscreen;
  late final bool autoPlayEnable = Pref.autoPlayEnable;
  late final bool enableVerticalExpand = Pref.enableVerticalExpand;
  late final bool pipNoDanmaku = Pref.pipNoDanmaku;

  late final bool tempPlayerConf = Pref.tempPlayerConf;

  late int? cacheVideoQa = PlatformUtils.isMobile || Platform.isLinux
      ? null
      : Pref.defaultVideoQa;
  late int cacheAudioQa = Pref.defaultAudioQa;
  bool get enableHeart => Accounts.heartbeat.isLogin && !Pref.historyPause;
  late final String? hwdec = Pref.enableHA ? Pref.hardwareDecoding : null;

  late final progressType = Pref.btmProgressBehavior;
  late final enableQuickDouble = Pref.enableQuickDouble;
  late final fullScreenGestureReverse = Pref.fullScreenGestureReverse;

  late final isRelative = Pref.useRelativeSlide;
  late final offset = isRelative
      ? Pref.sliderDuration / 100
      : Pref.sliderDuration * 1000;

  num get sliderScale => isRelative ? durationInMilliseconds * offset : offset;

  // 播放顺序相关
  late PlayRepeat playRepeat = Pref.playRepeat;

  TextStyle get subTitleStyle => TextStyle(
    height: 1.5,
    fontSize:
        16 * (isFullScreen.value ? subtitleFontScaleFS : subtitleFontScale),
    letterSpacing: 0.1,
    wordSpacing: 0.1,
    color: Colors.white,
    fontWeight: FontWeight.values[subtitleFontWeight],
    backgroundColor: subtitleBgOpacity == 0
        ? null
        : Colors.black.withValues(alpha: subtitleBgOpacity),
  );

  late final Rx<SubtitleViewConfiguration> subtitleConfig = getSubConfig.obs;

  SubtitleViewConfiguration get getSubConfig {
    final subTitleStyle = this.subTitleStyle;
    return SubtitleViewConfiguration(
      style: subTitleStyle,
      strokeStyle: subtitleBgOpacity == 0
          ? subTitleStyle.copyWith(
              color: null,
              background: null,
              backgroundColor: null,
              foreground: Paint()
                ..color = Colors.black
                ..style = PaintingStyle.stroke
                ..strokeWidth = subtitleStrokeWidth,
            )
          : null,
      padding: EdgeInsets.only(
        left: subtitlePaddingH.toDouble(),
        right: subtitlePaddingH.toDouble(),
        bottom: subtitlePaddingB.toDouble(),
      ),
      textScaleFactor: 1,
    );
  }

  void updateSubtitleStyle() {
    subtitleConfig.value = getSubConfig;
  }

  void onUpdatePadding(EdgeInsets padding) {
    tmpSubtitlePaddingB = null;
    subtitlePaddingB = padding.bottom.round().clamp(0, 200);
    updateSubtitleStyle();
    putSubtitleSettings();
  }

  static PlPlayerController? get instance => _instance;

  static bool instanceExists() {
    return _instance != null;
  }

  static void setPlayCallBack(
    PlayCallback? playCallBack, {
    PlayOwner? playOwner,
  }) {
    _playCallBack = playCallBack;
    _playOwner = playOwner;
  }

  static PlayOwner? _playOwner;
  static PlayOwner? get playOwner => _playOwner;
  static PlayCallback? _playCallBack;

  static Future<void>? playIfExists() {
    return _playCallBack?.call();
  }

  // try to get PlayerStatus
  static PlayerStatus? getPlayerStatusIfExists() {
    return _instance?.playerStatus;
  }

  static Future<void>? pauseIfExists({
    bool notify = true,
    bool isInterrupt = false,
  }) {
    if (_instance?.playerStatus.isPlaying ?? false) {
      return _instance?.pause(notify: notify, isInterrupt: isInterrupt);
    }
    return null;
  }

  static Future<void>? seekToIfExists(Duration position) {
    return _instance?.seekTo(position);
  }

  static double? getVolumeIfExists() {
    return _instance?.volume.value;
  }

  static Future<void>? setVolumeIfExists(
    double volumeNew, {
    bool showIndicator = true,
  }) {
    return _instance?.setVolume(volumeNew, showIndicator: showIndicator);
  }

  Box video = GStorage.video;

  bool visible = true;

  DeviceOrientation? _orientation;
  late final checkIsAutoRotate = Platform.isAndroid && mode != .gravity;
  StreamSubscription<OrientationParams>? _orientationListener;

  void _stopOrientationListener() {
    _orientationListener?.cancel();
    _orientationListener = null;
  }

  void _onOrientationChanged(OrientationParams param) {
    _orientation = param.orientation;
    if (Platform.isIOS && !visible) return;
    if (controlsLock.value) return;
    final orientation = param.orientation;
    final isFullScreen = this.isFullScreen.value;
    if (checkIsAutoRotate &&
        param.isAutoRotate != true &&
        (!isFullScreen ||
            _isVertical ||
            orientation == .portraitUp ||
            orientation == .portraitDown)) {
      return;
    }
    switch (orientation) {
      case .portraitUp:
        if (!horizontalScreen && !_isVertical && isFullScreen) {
          if (!isManualFS) {
            triggerFullScreen(status: false, orientation: orientation);
          }
        } else {
          portraitUpMode();
        }
      case .portraitDown:
        if (!horizontalScreen) return;
        portraitDownMode();
      case .landscapeLeft:
        if (!horizontalScreen && !isFullScreen) {
          triggerFullScreen(orientation: orientation, isManualFS: false);
        } else {
          landscapeLeftMode();
        }
      case .landscapeRight:
        if (!horizontalScreen && !isFullScreen) {
          triggerFullScreen(orientation: orientation, isManualFS: false);
        } else {
          landscapeRightMode();
        }
    }
  }

  // 添加一个私有构造函数
  PlPlayerController._() {
    if (PlatformUtils.isMobile && !DeviceUtils.isChromeOS) {
      _orientationListener = NativeDeviceOrientationPlatform.instance
          .onOrientationChanged(
            checkIsAutoRotate: checkIsAutoRotate,
            angleDegrees: Platform.isAndroid ? Pref.angleDegrees : null,
          )
          .listen(_onOrientationChanged);
    }

    if (Platform.isAndroid && autoPiP) {
      if (DeviceUtils.sdkInt < 31) {
        final func = Runnable.implement($Runnable(run: _onUserLeaveHint));
        AndroidHelper$ToDart.onUserLeaveHint = func;
        func.release();
      } else {
        _isAutoEnterPip = true;
      }
    } else if (Platform.isIOS && autoPiP && IOSPipHelper.isAvailable) {
      _isAutoEnterPip = true;
    }
  }

  void _onUserLeaveHint() {
    if (playerStatus.isPlaying && _isCurrVideoPage) {
      enterPip();
    }
  }

  // 获取实例 传参
  static PlPlayerController getInstance({bool isLive = false}) {
    // 如果实例尚未创建，则创建一个新实例
    return (_instance ??= PlPlayerController._())
      ..isLive = isLive
      .._playerCount += 1;
  }

  bool _processing = false;
  bool get processing => _processing;

  /// 本次播放是否走本地预取代理
  bool _proxied = false;
  final List<String> _proxyTokens = [];

  /// 数据源切换序号，用于丢弃被后一次调用取代的旧调用。
  int _sourceGen = 0;

  int get sourceGen => _sourceGen;

  /// 播放中断后的重载次数；播放成功或换源时清零。
  int _reloadFailures = 0;

  /// 重试次数用尽的提示只弹一次。
  bool _reloadGaveUp = false;

  /// 正在原地重开同一媒体：`open` 会先把位置复位成 0，别让进度条回退。
  bool _reopening = false;
  Timer? _reopenTimer;

  /// 上次播放是被中断提前结束的（不是真的播完）。
  bool _endedEarly = false;

  /// 已排队的重载，避免错误与提前 EOF 各排一次。
  bool _reloadScheduled = false;
  Timer? _reloadTimer;

  /// 本次重开的目标位置；位置真正前进后才算这次重开成功。
  Duration? _reopenFrom;

  /// 本次数据源是否允许走代理（退回直连时置位）。
  bool _proxyDisabled = false;

  /// 最近一次 setDataSource 传入的响度参数，退回直连时沿用。
  Volume? _volume;

  /// 重建时沿用的元数据（旋转、初始化回调）。
  int? _rotate;
  VoidCallback? _onInit;

  String get _systemProxy {
    if (!Pref.enableSystemProxy) return '';
    final host = Pref.systemProxyHost;
    final port = int.tryParse(Pref.systemProxyPort);
    if (port == null || host.isEmpty) return '';
    return 'http://$host:$port';
  }

  // offline
  bool get isFileSource => dataSource is FileSource;

  /// 把网络源换成本地预取代理地址；不满足条件时原样返回。
  ///
  /// 返回的 token 列表为空表示没有走代理。token 先记在本地，由调用方在确认
  /// 自己仍是最新一次切换后再提交，避免并发切换互相释放对方的会话。
  Future<(DataSource, List<String>)> _proxySource(DataSource source) async {
    if (_proxyDisabled ||
        isLive ||
        source is! NetworkSource ||
        Pref.prefetchThreads <= 1 ||
        const bool.fromEnvironment('DIRECT')) {
      await _releaseProxy();
      return (source, const <String>[]);
    }
    final headers = <String, String>{
      'user-agent': BrowserUa.pc,
      'referer': HttpString.baseUrl,
    };
    final tokens = <String>[];
    // 复用的旧 token：会话和临时文件都留着，重载时读端不用重新下载。
    final reused = <String>{};
    Future<String?> rewrite(String url, MediaKind kind) async {
      final proxied = await PrefetchProxy.instance.register(
        url: url,
        headers: headers,
        kind: kind,
      );
      if (proxied == null) return null;
      final token = _tokenOf(proxied);
      // EDL 里同一地址可能出现多次，复用后拿到的 token 会重复。
      if (!tokens.contains(token)) tokens.add(token);
      if (_proxyTokens.contains(token)) reused.add(token);
      return proxied;
    }

    Future<(DataSource, List<String>)> fail() async {
      for (final token in tokens) {
        if (!reused.contains(token)) {
          await PrefetchProxy.instance.release(token);
        }
      }
      await _releaseProxy();
      return (source, const <String>[]);
    }

    final video = source.videoSource;
    final String? videoSource;
    if (isEdl(video)) {
      final entries = parseEdl(video);
      final rewritten = <EdlEntry>[];
      var ok = true;
      for (final entry in entries) {
        if (!entry.isUrl) {
          rewritten.add(entry);
          continue;
        }
        final proxied = await rewrite(entry.url, MediaKind.video);
        if (proxied == null) {
          ok = false;
          break;
        }
        rewritten.add(EdlEntry(proxied, entry.suffix));
      }
      videoSource = ok ? buildEdl(rewritten) : null;
    } else {
      videoSource = await rewrite(video, MediaKind.video);
    }
    if (videoSource == null) return fail();

    String? audioSource;
    if (source.audioSource case final audio? when (audio.isNotEmpty)) {
      audioSource = await rewrite(audio, MediaKind.audio);
      // 代理视频配直连音频时，mpv 的 http-proxy 是整条媒体全局的，直连音频
      // 可能还需要系统代理。宁可整组退回原始源，也不要静默丢掉音轨。
      if (audioSource == null) return fail();
    }
    // 全部注册成功后才释放没被复用的旧 token。若先释放再注册，重载时旧会话
    // 和临时文件已经删掉，读端只能从空缓存重新下载，播放到缓存末尾就停住。
    for (final token in List<String>.of(_proxyTokens)) {
      if (reused.contains(token)) continue;
      _proxyTokens.remove(token);
      await PrefetchProxy.instance.release(token);
    }
    debugPrint('[prefetch] proxied ${tokens.length} url(s)');
    return (
      NetworkSource(videoSource: videoSource, audioSource: audioSource),
      tokens,
    );
  }

  static String _tokenOf(String url) => Uri.parse(url).pathSegments.first;

  Future<void> _releaseProxy() async {
    if (_proxyTokens.isEmpty) return;
    final tokens = List<String>.of(_proxyTokens);
    _proxyTokens.clear();
    for (final token in tokens) {
      await PrefetchProxy.instance.release(token);
    }
  }

  /// 数据源切换串行链：两次切换并发时，后一次等前一次跑完再开始，
  /// 否则两个 `player.open` 会交错完成，旧源可能盖掉新源。
  Future<void> _loadChain = Future<void>.value();

  /// 排队等待上限：前一次 open 挂死时不至于把后续切换永久堵住。
  static const Duration kLoadChainTimeout = Duration(seconds: 20);

  /// 超时说明上一次 open 还卡在原生侧。media_kit 的 open 共用一把 Lock，
  /// 只让 Dart 链前进的话新 open 仍会排在挂死那次后面；command 不走那把锁，
  /// 发 stop 让 mpv 中止挂起的 loadfile 并回包，锁才会释放。
  void _abortHungOpen() {
    _videoPlayerController?.command(const ['stop']);
  }

  // 初始化资源。返回 false 表示排队期间已被后一次切换取代、本次没有执行。
  Future<bool> setDataSource(
    DataSource dataSource, {
    bool isLive = false,
    bool autoplay = true,
    // 初始化播放位置
    Duration? seekTo,
    // 初始化播放速度
    double speed = 1.0,
    int? width,
    int? height,
    Duration? duration,
    // 方向
    bool? isVertical,
    // 记录历史记录
    int? aid,
    String? bvid,
    int? cid,
    int? epid,
    int? seasonId,
    int? pgcType,
    VideoType? videoType,
    VoidCallback? onInit,
    Volume? volume,
    bool autoFullScreenFlag = false,
    int? rotate,
    // 退回直连时置 false，避免再次进入代理
    bool allowProxy = true,
    bool resetBuffer = false,
  }) {
    final gen = ++_sourceGen;
    _playRequested = false;
    _openingAutoplay = backgroundPlayback.allowAutoplay(gen, autoplay);
    _resetOpening = resetBuffer;
    _endedEarly = false;
    _reloadFailures = 0;
    _reloadGaveUp = false;
    _reopenFrom = null;
    _reloadTimer?.cancel();
    _reloadTimer = null;
    _reloadScheduled = false;
    // 前一次 open 若挂死，别让后面的切换无限排队；mpv 的 open 本身是 FIFO 的，
    // 超时后并行推进也不会乱序。
    final next = _loadChain
        .timeout(kLoadChainTimeout, onTimeout: _abortHungOpen)
        .then((_) async {
          // 切后台时若已有 open 在途，串行重开同一源，保留原始起播位置。
          while (gen == _sourceGen) {
            final clearBuffer = _resetOpening;
            _resetOpening = false;
            final opened = await _setDataSource(
              gen,
              dataSource,
              isLive: isLive,
              seekTo: seekTo,
              speed: speed,
              width: width,
              height: height,
              duration: duration,
              isVertical: isVertical,
              aid: aid,
              bvid: bvid,
              cid: cid,
              epid: epid,
              seasonId: seasonId,
              pgcType: pgcType,
              videoType: videoType,
              onInit: onInit,
              volume: volume,
              autoFullScreenFlag: autoFullScreenFlag,
              rotate: rotate,
              allowProxy: allowProxy,
              resetBuffer: clearBuffer,
            );
            if (gen != _sourceGen) return false;
            if (opened && _resetOpening && _playerCount > 0) continue;
            _openingAutoplay = null;
            return opened;
          }
          return false;
        });
    // 统一成 Future<void>，否则 timeout 的 onTimeout 会按运行时类型做检查。
    _loadChain = next.then<void>((_) {}, onError: (_) {});
    return next;
  }

  Future<bool> _setDataSource(
    int gen,
    DataSource dataSource, {
    bool isLive = false,
    Duration? seekTo,
    double speed = 1.0,
    int? width,
    int? height,
    Duration? duration,
    bool? isVertical,
    int? aid,
    String? bvid,
    int? cid,
    int? epid,
    int? seasonId,
    int? pgcType,
    VideoType? videoType,
    VoidCallback? onInit,
    Volume? volume,
    bool autoFullScreenFlag = false,
    int? rotate,
    bool allowProxy = true,
    bool resetBuffer = false,
  }) async {
    // 排队期间已被后来的切换取代，直接跳过。
    if (gen != _sourceGen) return false;
    try {
      _processing = true;
      this.isLive = isLive;
      _videoType = videoType ?? VideoType.ugc;
      this.width = width;
      this.height = height;
      this.dataSource = dataSource;
      // 初始化数据加载状态
      dataStatus.value = DataStatus.loading;
      // 初始化全屏方向
      _isVertical = isVertical ?? false;
      _aid = aid;
      _bvid = bvid;
      this.cid = cid;
      _epid = epid;
      _seasonId = seasonId;
      _pgcType = pgcType;

      if (showSeekPreview) {
        _clearPreview();
      }
      cancelLongPressTimer();
      // 在 pause 的 await 之前赋值：被取代的旧任务恢复后不会再覆盖新任务的值。
      _proxyDisabled = !allowProxy;
      _volume = volume;
      _rotate = rotate;
      _onInit = onInit;
      if (_videoPlayerController != null &&
          _videoPlayerController!.state.playing) {
        await pause(notify: false);
      }

      if (_playerCount == 0) {
        return true;
      }
      if (resetBuffer) {
        // 普通重载会复用相同 URL 的预取会话，切后台则要从空缓存开始。
        if (gen != _sourceGen) return false;
        await _releaseProxy();
        if (gen != _sourceGen) return false;
      }
      final (playSource, tokens) = await _proxySource(dataSource);
      if (gen != _sourceGen) {
        // 已被后一次切换取代：释放本次注册的 token，且不再碰播放器。
        // 复用的 token 也一并摘掉释放，免得列表里留下没人管的死 token。
        for (final token in tokens) {
          _proxyTokens.remove(token);
          await PrefetchProxy.instance.release(token);
        }
        return false;
      }
      // 复用的 token 本来就在列表里，别重复登记。
      for (final token in tokens) {
        if (!_proxyTokens.contains(token)) _proxyTokens.add(token);
      }
      _proxied = tokens.isNotEmpty;
      // 配置Player 音轨、字幕等等
      await _createVideoController(gen, playSource, seekTo, volume, rotate);

      // 页面在创建期间销毁：刚挂上的播放器没人管，必须在这里收掉。
      if (_playerCount == 0) {
        _removeListeners();
        _videoPlayerController?.dispose();
        _videoPlayerController = null;
        _videoController = null;
        return true;
      }
      // 已被后一次切换取代：别再写 position / duration / dataStatus。
      if (gen != _sourceGen) return false;

      updateDuration(duration ?? _videoPlayerController!.state.duration);
      position.value = buffered.value = seekTo?.inSeconds ?? 0;

      dataStatus.value = .loaded;

      if (autoFullScreenFlag && autoEnterFullScreen) {
        triggerFullScreen(status: true);
      }

      if (!_resetOpening) await _initializePlayer(gen);
      if (gen == _sourceGen && !_resetOpening) onInit?.call();
      return true;
    } catch (err, stackTrace) {
      debugPrint('[player] ds error $err');
      // 已被取代的旧任务失败时，别把新任务的状态改成 error。
      if (gen == _sourceGen) dataStatus.value = DataStatus.error;
      if (kDebugMode) {
        debugPrint(stackTrace.toString());
        debugPrint('plPlayer err:  $err');
      }
      return false;
    } finally {
      if (gen == _sourceGen) _processing = false;
    }
  }

  String? shadersDirPath;
  Future<String> get copyShadersToExternalDirectory async {
    if (shadersDirPath != null) {
      return shadersDirPath!;
    }

    return shadersDirPath = await AssetUtils.getOrCopy(
      'assets/shaders',
      Assets.mpvAnime4KShaders.followedBy(Assets.mpvAnime4KShadersLite),
      path.join(appSupportDirPath, 'anime_shaders'),
    );
  }

  late final isAnim = _pgcType == 1 || _pgcType == 4;
  late final Rx<SuperResolutionType> superResolutionType =
      (!isAnim ? Pref.superResolutionType : SuperResolutionType.disable).obs;
  Future<void> setShader([SuperResolutionType? type, NativePlayer? pp]) async {
    if (type == null) {
      type = superResolutionType.value;
    } else {
      superResolutionType.value = type;
      if (!isAnim && !tempPlayerConf) {
        setting.put(SettingBoxKey.superResolutionType, type.index);
      }
    }
    pp ??= _videoPlayerController!;
    switch (type) {
      case SuperResolutionType.disable:
        return pp.command(const ['change-list', 'glsl-shaders', 'clr', '']);
      case SuperResolutionType.efficiency:
        return pp.command([
          'change-list',
          'glsl-shaders',
          'set',
          PathUtils.buildShadersAbsolutePath(
            await copyShadersToExternalDirectory,
            Assets.mpvAnime4KShadersLite,
          ),
        ]);
      case SuperResolutionType.quality:
        return pp.command([
          'change-list',
          'glsl-shaders',
          'set',
          PathUtils.buildShadersAbsolutePath(
            await copyShadersToExternalDirectory,
            Assets.mpvAnime4KShaders,
          ),
        ]);
    }
  }

  Future<Player> _initPlayer() async {
    assert(_videoPlayerController == null);
    final miSrEnabled = Platform.isAndroid && Pref.enableMiSr;
    final opt = {
      'video-sync': Pref.videoSync,
      if (Platform.isAndroid) 'ao': Pref.audioOutput,
      if (miSrEnabled) 'vd-lavc-o': 'mi_sr=1',
    };
    final autosync = Pref.autosync;
    if (autosync != '0') {
      opt['autosync'] = autosync;
    }
    final audioDelay = int.tryParse(Pref.audioDelay) ?? 0;
    if (audioDelay != 0) {
      opt['audio-delay'] = (audioDelay / 1000).toStringAsFixed(3);
    }

    final player = await Player.create(
      configuration: PlayerConfiguration(
        logLevel: kDebugMode ? .warn : .error,
        options: opt,
      ),
    );

    // >100% 的音量走 af 增益+限幅，避免直接放大 mpv volume 导致削波
    await setVolumeCapped(
      player,
      PlatformUtils.isMobile ? Pref.playerVolume / 100 : volume.value,
    );

    assert(_videoController == null);

    _videoController = await VideoController.create(
      player,
      configuration: VideoControllerConfiguration(
        enableHardwareAcceleration: hwdec != null,
        androidAttachSurfaceAfterVideoParameters: false,
        hwdec: hwdec,
      ),
    );

    if (Platform.isAndroid) {
      // Avoid sizing the surface using mpv's idle window between media loads.
      player.setProperty('force-window', 'no');
    }

    player.setMediaHeader(userAgent: BrowserUa.pc, referer: HttpString.baseUrl);

    _startListeners(player);

    return player;
  }

  late final buffer = Pref.initBuffer(_playbackSpeed.value);
  late final liveBuffer = Pref.initLiveBuffer();

  // 配置播放器
  Future<void> _createVideoController(
    int gen,
    DataSource dataSource,
    Duration? seekTo,
    Volume? volume,
    int? rotate,
  ) async {
    isBuffering.value = false;
    _heartDuration = 0;
    danmakuController?.clear();

    var player = _videoPlayerController;

    if (player == null) {
      player = await _initPlayer();
      if (_playerCount == 0) {
        _removeListeners();
        player.dispose();
        player = null;
        _videoController = null;
        return;
      }

      final pp = player;
      if (!isAnim) {
        await setShader(superResolutionType.value, pp);
      }
      pp.setProperty("sharpen", "0.3");
      await player.setAudioTrack(AudioTrack.auto());

      // 上面这些 await 期间页面可能已销毁，dispose 那时看到的还是 null，
      // 不会再释放这个新播放器，只能在这里收掉。
      if (_playerCount == 0) {
        _removeListeners();
        player.dispose();
        _videoController = null;
        return;
      }

      _videoPlayerController = player;
      if (isAnim && superResolutionType.value != .disable) {
        await setShader();
      }
    }

    // 走本地代理时上游 dio 已应用系统代理，mpv 直连回环即可，避免二次代理。
    // 该属性是全局的，必须每次重设，否则会跨视频泄漏。
    player.setProperty('http-proxy', _proxied ? '' : _systemProxy);

    final Map<String, String> extras = {
      if (dataSource is FileSource)
        'cache': 'no'
      else if (isLive)
        ...liveBuffer
      else
        ...buffer,
      // mpv 的 demuxer 缓存满了就停止读流，回环代理下继续合批只会让预取
      // 一直卡在「等缓冲播放完」，这里关掉回滞让读取持续进行。
      if (_proxied) 'demuxer-hysteresis-secs': '0',
      'video-rotate': ?rotate?.toString(),
    };

    String video = dataSource.videoSource;
    if (dataSource.audioSource case final audio? when (audio.isNotEmpty)) {
      if (onlyPlayAudio.value) {
        video = audio;
      } else {
        // dely_open need provide length
        video =
            ('edl://'
            '!no_chapters;'
            // '!delay_open,media_type=video;'
            '%${isFileSource ? utf8.encode(video).length : video.length}%$video;'
            '!new_stream;!no_chapters;'
            // '!delay_open,media_type=audio;'
            '%${isFileSource ? utf8.encode(audio).length : audio.length}%$audio');
      }
      audioFilterExtras(volume, map: extras);
    }

    assert(!isLive || seekTo == null);
    // 排队超时后旧任务可能还在跑：别再把旧媒体塞进播放器，交给新任务。
    if (gen != _sourceGen) return;
    await _openAt(
      player,
      Media(video, start: seekTo, extras: extras.isEmpty ? null : extras),
      play: false,
      expectStart: seekTo,
      gen: gen,
    );
    // 排队超时后旧 open 可能比新源更晚返回，此时播放器里已经是新源，
    // 再按旧位置 seek 会把新源跳错地方。
    if (gen != _sourceGen) return;
  }

  /// 打开媒体并抖一下 Surface。
  ///
  /// 位置走 `Media.start`：mpv 会把它当成一次普通 seek 在 demuxer 就绪后执行，
  /// 不会从头顺序读。
  Future<void> _openAt(
    Player player,
    Media media, {
    required bool play,
    Duration? expectStart,
    required int gen,
  }) async {
    _traceT0 = DateTime.now();
    debugPrint('[pl] open start=${expectStart?.inMilliseconds} play=$play');
    await player.open(media, play: play);
    debugPrint('[pl] opened +${_elapsed()}ms');
    _nudgeSurface();
    if (expectStart != null && expectStart > Duration.zero) {
      await _ensureStartPosition(player, expectStart, gen);
    }
    debugPrint('[pl] openAt done +${_elapsed()}ms');
  }

  DateTime? _traceT0;
  int _traceCount = 0;
  Timer? _traceTimer;

  int _elapsed() =>
      DateTime.now().difference(_traceT0 ?? DateTime.now()).inMilliseconds;

  /// `--start` 在 EDL 上会漏（实测约一半概率直接从头播），
  /// 等一小会儿看位置有没有到目标，没到就自己 seek 一次。
  Future<void> _ensureStartPosition(
    Player player,
    Duration target,
    int gen,
  ) async {
    // 容差随目标缩小：2s 的目标即使从头播也满足「目标 - 3s」。
    final half = target ~/ 2;
    final tolerance = half < const Duration(seconds: 3)
        ? half
        : const Duration(seconds: 3);
    final deadline = DateTime.now().add(const Duration(seconds: 2));
    while (DateTime.now().isBefore(deadline)) {
      // 等待期间可能已经切源或销毁，别把新源跳到旧位置。
      if (!_isCurrent(player, gen)) return;
      final position = player.state.position;
      if (kDebugMode) {
        debugPrint(
          '[pl] ensure pos=${position.inMilliseconds} +${_elapsed()}ms',
        );
      }
      // 已经到目标就没事；位置离开 0 说明 mpv 在从头播，立刻补一次 seek。
      // 停在 0 多半只是还在 seek/缓冲，再等一会儿，别白做一次重复 seek。
      if (position >= target - tolerance) return;
      if (position > Duration.zero) break;
      await Future<void>.delayed(const Duration(milliseconds: 100));
    }
    if (!_isCurrent(player, gen)) return;
    debugPrint('[pl] fallback seek ${target.inMilliseconds} +${_elapsed()}ms');
    await player.seek(target);
  }

  bool _isCurrent(Player player, int gen) =>
      gen == _sourceGen && identical(player, _videoPlayerController);

  /// open 会新建 android.view.Surface，但 controller.id 只在创建控制器时赋值
  /// 一次，不抖一下的话控件还挂在已被销毁的旧 Surface 上（黑屏）。
  void _nudgeSurface() {
    final videoController = _videoController;
    if (videoController == null) return;
    final id = videoController.id.value;
    videoController.id.value = null;
    unawaited(
      Future<void>.delayed(Duration.zero, () => videoController.id.value = id),
    );
  }

  Future<void>? refreshPlayer() {
    if (dataSource is FileSource) {
      return null;
    }
    final ctr = _videoPlayerController;
    if (ctr == null || ctr.current.isEmpty) {
      return null;
    }
    // 与 setDataSource 走同一条链，避免重开与切源的两个 open 交错。
    final gen = _sourceGen;
    final next = _loadChain
        .timeout(kLoadChainTimeout, onTimeout: _abortHungOpen)
        .then((
          _,
        ) async {
          if (gen != _sourceGen) return;
          final current = _videoPlayerController;
          if (current == null || current.current.isEmpty) return;
          await _reopen(current, gen);
        });
    _loadChain = next.then<void>((_) {}, onError: (_) {});
    return next;
  }

  final backgroundPlayback = BackgroundPlayback();

  Future<void> resumeAfterBackground() async {
    final gen = _sourceGen;
    await _loadChain;
    if (gen == _sourceGen &&
        dataStatus.loaded &&
        !backgroundPlayback.isBackground) {
      await play();
    }
  }

  /// 切后台时立即重开网络媒体。先取位置，暂停后再读可能已经归零。
  Future<void> resetBackgroundBuffer(bool autoplay) async {
    final player = _videoPlayerController;
    if (openingSource) {
      final gen = _sourceGen;
      _openingAutoplay = autoplay;
      _resetOpening = true;
      if (!autoplay && player?.state.playing == true) await pause();
      if (gen != _sourceGen) return;
      await _loadChain;
      if (gen == _sourceGen && dataStatus.value == .error) {
        throw StateError('Background open failed');
      }
      return;
    }
    if (player == null) return;
    if (isFileSource || dataStatus.value != .loaded) {
      if (!autoplay && player.state.playing) await pause();
      return;
    }
    final position = player.state.position;
    final opened = await setDataSource(
      dataSource,
      isLive: isLive,
      seekTo: isLive ? null : position,
      autoplay: autoplay,
      volume: _volume,
      allowProxy: !_proxyDisabled,
      resetBuffer: true,
      videoType: _videoType,
      width: width,
      height: height,
      isVertical: _isVertical,
      aid: _aid,
      bvid: _bvid,
      cid: cid,
      epid: _epid,
      seasonId: _seasonId,
      pgcType: _pgcType,
      rotate: _rotate,
      onInit: _onInit,
    );
    if (!opened && dataStatus.value == .error) {
      throw StateError('Background reset failed');
    }
    if (opened && !autoplay && !isLive) await _awaitBuffer(position);
  }

  Future<void> _reopen(Player ctr, int gen) async {
    var media = ctr.current.last;
    if (_proxied) {
      // 会话可能已因空闲销毁，换成新 token 再打开。
      final uri = await PrefetchProxy.instance.revive(media.uri);
      if (gen != _sourceGen) {
        // revive 期间已被切源取代：别打开旧媒体，也别留下没人持有的 token。
        if (uri != media.uri) {
          await PrefetchProxy.instance.release(_tokenOf(uri));
        }
        return;
      }
      if (uri != media.uri) {
        final oldToken = _tokenOf(media.uri);
        _proxyTokens
          ..remove(oldToken)
          ..add(_tokenOf(uri));
        // 旧 token 已不再被引用，释放掉它的注册项，否则会一直占着名额。
        await PrefetchProxy.instance.release(oldToken);
        media = media.copyWith(uri: uri);
      }
    }
    // 重开要带当前位置：`current.last` 是最初打开时的 Media，start 通常是空的。
    final startPos = isLive ? null : ctr.state.position;
    if (startPos != null) media = media.copyWith(start: startPos);
    // 排队超时后旧重开可能还在跑：别再把旧媒体塞回去。
    if (gen != _sourceGen) return;
    _beginReopen(ctr.state.position);
    try {
      // 先不播：重开后缓存是空的，立刻开播会直接撞到缓存末尾卡住。
      // 等垫起一点缓冲再开始，画面才不会在开头停住。
      await _openAt(ctr, media, play: false, expectStart: startPos, gen: gen);
      if (gen != _sourceGen) return;
      await _awaitBuffer(startPos);
      if (gen != _sourceGen) return;
      if (backgroundPlayback.canPlayInBackground) await ctr.play();
    } finally {
      _endReopen();
    }
  }

  /// 等播放位置之后垫出一点缓冲，最多等 [kReopenBufferWait]。
  Future<void> _awaitBuffer(Duration? target) async {
    final from =
        target?.inSeconds ??
        _videoPlayerController?.state.position.inSeconds ??
        0;
    final deadline = DateTime.now().add(kReopenBufferWait);
    while (DateTime.now().isBefore(deadline)) {
      // 已经垫住就不等了：正常网络下这里直接返回，不增加延迟。
      if (buffered.value > from) return;
      await Future<void>.delayed(const Duration(milliseconds: 20));
    }
  }

  /// 播放中断后重载。次数与间隔沿用「连接重试次数 / 连接重试间隔」设置，
  /// 错误与提前 EOF 共用，排队期间只排一次。
  void _scheduleReload() {
    if (_reloadScheduled) return;
    final maxTries = Pref.retryCount;
    // 还走代理时次数用尽可以退回直连，直连也用尽才放弃。
    if (_reloadFailures >= maxTries && !_proxied) {
      if (!_reloadGaveUp) {
        _reloadGaveUp = true;
        SmartDialog.showToast('视频加载失败，重试次数已用尽');
      }
      return;
    }
    _reloadScheduled = true;
    final gen = _sourceGen;
    _reloadTimer = Timer(Duration(milliseconds: Pref.retryDelay), () {
      _reloadTimer = null;
      _reloadScheduled = false;
      // 期间已换源：这次重载属于旧视频，交给新源自己的流程。
      if (gen != _sourceGen) return;
      // 提前 EOF 说明播放已经停了，缓冲量不作数；普通错误仍要求确实卡住。
      // 直播的缓冲量没有参考意义，直接重连。
      if (!isLive) {
        // 丢弃这次排队时要放掉节流键，否则紧接着的真卡顿会被节流吞掉。
        if (buffered.value != 0 && !_endedEarly) {
          EasyThrottle.cancel('controllerStream.error.listen');
          return;
        }
        if (!isBuffering.value && !_endedEarly) {
          EasyThrottle.cancel('controllerStream.error.listen');
          return;
        }
      }
      SmartDialog.showToast(
        '视频链接打开失败，重试中',
        displayTime: const Duration(milliseconds: 500),
      );
      debugPrint('[player] reload #${_reloadFailures + 1}/$maxTries');
      if (_reloadFailures >= maxTries) {
        // 重试次数用尽还走代理就退回直连，别在同一地址上死循环。
        unawaited(_fallbackToDirect());
        return;
      }
      _reloadFailures++;
      refreshPlayer();
    });
  }

  /// 重开期间屏蔽 `open` 复位出的 0 位置，避免进度条先回退再跳回。
  void _beginReopen(Duration from) {
    _reopening = true;
    _endedEarly = false;
    _reopenFrom = from;
    _reopenTimer?.cancel();
    // 重开失败、位置一直为 0 时兜底恢复，别让 0 位置被永久吞掉。
    _reopenTimer = Timer(const Duration(seconds: 5), () => _reopening = false);
  }

  void _endReopen() {
    _reopenTimer?.cancel();
    _reopenTimer = null;
    _reopening = false;
  }

  /// 代理连续打开失败后退回原始直连源，避免在同一地址上无限重试。
  Future<void> _fallbackToDirect() async {
    final ctr = _videoPlayerController;
    if (ctr == null) return;
    final gen = _sourceGen;
    final source = dataSource;
    final position = ctr.state.position;
    debugPrint('[prefetch] fallback to direct source');
    // _releaseProxy 会同步清空 token 列表，随后才 await 关闭会话。
    await _releaseProxy();
    // 期间已切到新源：代理状态与位置由新源自己的 setDataSource 决定。
    if (gen != _sourceGen) return;
    _proxied = false;
    await setDataSource(
      source,
      isLive: isLive,
      seekTo: isLive ? null : position,
      autoplay: true,
      volume: _volume,
      allowProxy: false,
      videoType: _videoType,
      width: width,
      height: height,
      isVertical: _isVertical,
      aid: _aid,
      bvid: _bvid,
      cid: cid,
      epid: _epid,
      seasonId: _seasonId,
      pgcType: _pgcType,
      rotate: _rotate,
      onInit: _onInit,
    );
  }

  // 开始播放
  Future<void> _initializePlayer(int gen) async {
    if (_instance == null) return;
    // 设置倍速
    if (_videoPlayerController != null) {
      final speed = isLive ? 1.0 : playbackSpeed;
      if (_videoPlayerController!.state.rate != speed) {
        await setPlaybackSpeed(speed);
      }
    }
    _initVideoFit();

    // 自动播放。先等一点缓冲再开播：刚 open 完缓存是空的，立刻播会撞到
    // 缓存末尾卡住（重载后尤其明显），最多等 kReopenBufferWait。
    if (_openingAutoplay == true && gen == _sourceGen && !_resetOpening) {
      if (_videoPlayerController case final player?) {
        await _awaitBuffer(player.state.position);
        if (_instance == null ||
            gen != _sourceGen ||
            _resetOpening ||
            _openingAutoplay != true) {
          return;
        }
      }
      debugPrint('[pl] autoplay cb=${_playCallBack != null}');
      playIfExists();
    }
  }

  List<StreamSubscription>? _subscriptions;
  final Set<ValueChanged<Duration>> _positionListeners = {};
  final Set<ValueChanged<PlayerStatus>> _statusListeners = {};

  Timer? _wakeLockTimer;

  void _startWakeLockTimer() {
    _wakeLockTimer?.cancel();
    _wakeLockTimer = Timer(
      const Duration(milliseconds: 500),
      _stopWakeLock,
    );
  }

  void _stopWakeLockTimer() {
    _wakeLockTimer?.cancel();
    _wakeLockTimer = null;
  }

  void _stopWakeLock() {
    WakelockPlus.disable();
    _updatePlaybackState(debugLabel: 'onVideoPaused');
  }

  void _updatePlaybackState({Duration? position, String? debugLabel}) {
    videoPlayerServiceHandler?.onUpdateState(
      playerStatus,
      isBuffering.value,
      isLive,
      position: position ?? _videoPlayerController!.state.position,
      speed: playbackSpeed,
      debugLabel: debugLabel,
    );
    _updateIOSPip(position);
  }

  /// 播放事件监听
  void _startListeners(NativePlayer player) {
    assert(_subscriptions == null);
    final stream = player.stream;
    _traceTimer ??= Timer.periodic(const Duration(seconds: 1), (_) {
      if (!kDebugMode) return;
      final p = _videoPlayerController;
      debugPrint(
        '[pl] state status=${playerStatus.name} '
        'pos=${p?.state.position.inMilliseconds} '
        'playing=${p?.state.playing} buf=${isBuffering.value} '
        'buffered=${buffered.value} '
        'dur=${p?.state.duration.inMilliseconds}',
      );
    });
    _subscriptions = [
      /// playing
      stream.playing.listen((bool playing) {
        if (playing) {
          playerStatus = .playing;
          _stopWakeLockTimer();
          _updatePlaybackState();
          WakelockPlus.enable();

          if (_isAutoEnterPip) {
            if (_isCurrVideoPage) {
              enterPip(autoEnter: true);
            } else {
              _disableAutoEnterPip();
            }
          }
        } else {
          playerStatus = .paused;
          _startWakeLockTimer();
          _disableAutoEnterPip();
          _updateIOSPip();
        }

        for (final element in _statusListeners) {
          element(playing ? .playing : .paused);
        }

        final seconds = videoPlayerController!.state.position.inSeconds;
        if (seconds != 0) {
          makeHeartBeat(seconds, type: .status);
        }
      }),

      ///completed
      stream.completed.listen((bool completed) {
        if (completed) {
          // 网络中断时 mpv 也会置 eof-reached，位置离结尾还远就不算播完，
          // 否则重载期间会被当成播放结束而自动切下一集。时长未知（重载失败、
          // 还没解析出来）同样按中断处理。
          final duration = player.state.duration;
          if (!isLive &&
              (duration <= Duration.zero ||
                  player.state.position <
                      duration - const Duration(seconds: 3))) {
            _endedEarly = true;
            _scheduleReload();
            return;
          }
          playerStatus = .completed;
          _startWakeLockTimer();

          for (final element in _statusListeners) {
            element(.completed);
          }

          makeHeartBeat(-1, type: .completed);
        }
      }),

      /// position
      stream.position.listen((Duration position) {
        if (kDebugMode && (_traceCount++ < 10 || _traceCount % 10 == 0)) {
          debugPrint('[pl] pos=${position.inMilliseconds} +${_elapsed()}ms');
        }
        // 原地重开时 `open` 会先复位成 0，等真正的起点位置再更新。
        if (_reopening && position == Duration.zero) return;
        // 位置真的往前走了才算重开成功：`open(play: true)` 自己就会发
        // playing=true，不能拿它当成功信号，否则重试计数永远清零。
        if (_reopenFrom case final from?
            when position > from + const Duration(seconds: 1)) {
          _reopenFrom = null;
          _reloadFailures = 0;
          _reloadGaveUp = false;
        }
        final posInSeconds = position.inSeconds;

        if (posInSeconds != this.position.value) {
          if (posInSeconds == 0 && playerStatus.isPlaying) {
            _updatePlaybackState(position: position);
          }

          this.position.value = posInSeconds;

          makeHeartBeat(posInSeconds);
        }

        for (final element in _positionListeners) {
          element(position);
        }
      }),
      stream.duration.listen((Duration duration) {
        updateDuration(duration);
        _updateIOSPip();
      }),
      stream.buffer.listen((Duration buffer) {
        buffered.value = buffer.inSeconds;
      }),
      stream.buffering.listen((bool buffering) {
        debugPrint('[pl] buffering=$buffering +${_elapsed()}ms');
        isBuffering.value = buffering;
        if (!playerStatus.isCompleted) {
          _stopWakeLockTimer();
          _updatePlaybackState();
        }
      }),
      if (kDebugMode)
        stream.log.listen(((PlayerLog log) {
          if (log.level == 'error' || log.level == 'fatal') {
            Utils.reportError(
              '${log.level}: ${log.prefix}: ${log.text}\n${player.state.playlist}',
              null,
            );
          } else {
            debugPrint(log.toString());
          }
        })),
      stream.error.listen((String event) {
        if (dataSource is FileSource &&
            event.startsWith("Failed to open file")) {
          return;
        }
        if (isLive) {
          if (event.startsWith('tcp: ffurl_read returned ') ||
              event.startsWith('http: Error reading HTTP response') ||
              event.startsWith('Seek failed') ||
              event.startsWith("Failed to open https://") ||
              event.startsWith("Failed to open http://") ||
              event.startsWith("Can not open external file https://") ||
              event.startsWith("Can not open external file http://")) {
            _scheduleReload();
          }
          return;
        }
        if (event.startsWith("Failed to open https://") ||
            event.startsWith("Failed to open http://") ||
            event.startsWith("Can not open external file https://") ||
            event.startsWith("Can not open external file http://") ||
            //tcp: ffurl_read returned 0xdfb9b0bb
            //tcp: ffurl_read returned 0xffffff99
            event.startsWith('tcp: ffurl_read returned ') ||
            // 读流中断：demuxer 会一直重试失败，只能重开
            event.startsWith('http: Error reading HTTP response') ||
            event.startsWith('Seek failed')) {
          EasyThrottle.throttle(
            'controllerStream.error.listen',
            const Duration(milliseconds: 10000),
            _scheduleReload,
          );
        } else if (event.startsWith('Could not open codec')) {
          SmartDialog.showToast('无法加载解码器, $event，可能会切换至软解');
        } else if (!onlyPlayAudio.value) {
          if (event.startsWith("error running") ||
              event.startsWith("Failed to open .") ||
              event.startsWith("Cannot open") ||
              event.startsWith("Can not open")) {
            return;
          }
          if (!kDebugMode) {
            Utils.reportError('$event\n${player.state.playlist}');
          }
          // SmartDialog.showToast('视频加载错误, $event');
        }
      }),
    ];
  }

  /// 移除事件监听
  void _removeListeners() {
    _subscriptions?.forEach((e) => e.cancel());
    _subscriptions?.clear();
    _subscriptions = null;
  }

  /// 跳转至指定位置
  Future<void> seekTo(Duration position) async {
    if (_playerCount == 0) return;

    _heartDuration = position.inSeconds;

    danmakuController?.clear();
    try {
      await _videoPlayerController?.seek(position);
      _updateIOSPip(position);
    } catch (e) {
      if (kDebugMode) debugPrint('seek failed: $e');
    }
  }

  /// 设置倍速
  Future<void> setPlaybackSpeed(double speed) async {
    lastPlaybackSpeed = playbackSpeed;

    if (speed == _videoPlayerController?.state.rate) return;

    await _videoPlayerController?.setRate(speed);
    if (!isLive) _playbackSpeed.value = speed;
    _updatePlaybackState();
    if (danmakuController != null) {
      try {
        danmakuController?.updateOption(
          danmakuController!.option.copyWith(
            duration: DanmakuOptions.danmakuDuration / speed,
            staticDuration: DanmakuOptions.danmakuStaticDuration / speed,
          ),
        );
      } catch (_) {}
    }
  }

  /// 播放视频
  Future<void> play({bool repeat = false, bool hideControls = true}) async {
    debugPrint(
      '[pl] play count=$_playerCount null=${_videoPlayerController == null}',
    );
    if (_playerCount == 0) return;
    _playRequested = true;
    // 播放时自动隐藏控制条
    if (hideControls) controls = false;
    // repeat为true，将从头播放
    if (repeat) {
      await seekTo(Duration.zero);
    }

    await _videoPlayerController?.play();
    debugPrint(
      '[pl] played playing=${_videoPlayerController?.state.playing} '
      'buf=${_videoPlayerController?.state.buffering}',
    );

    audioSessionHandler?.setActive(true);

    playerStatus = .playing;
  }

  /// 暂停播放
  Future<void> pause({bool notify = true, bool isInterrupt = false}) async {
    debugPrint('[pl] pause notify=$notify interrupt=$isInterrupt');
    _playRequested = false;
    await _videoPlayerController?.pause();
    playerStatus = .paused;

    // 主动暂停时让出音频焦点
    if (!isInterrupt) {
      audioSessionHandler?.setActive(false);
    }
  }

  bool tripling = false;

  /// 隐藏控制条
  void hideTaskControls() {
    _timer?.cancel();
    _timer = Timer(showControlDuration, () {
      if (!isSeeking.value && !tripling && hoverDx == null) {
        controls = false;
      }
      _timer = null;
    });
  }

  void onSeekStart(int seekFrom) {
    seekPosition.value = seekFrom;
    isSeeking.value = true;
  }

  void onSeekEnd() {
    hidePreviewIfNeeded();
    hasToasted = false;
    isSeeking.value = false;
    hideTaskControls();
  }

  final RxBool volumeIndicator = false.obs;
  Timer? volumeTimer;
  bool volumeInterceptEventStream = false;

  final double maxVolume = PlatformUtils.isDesktop ? Pref.maxVolume : 1.0;
  Future<void> setVolume(double volume, {bool showIndicator = true}) async {
    if (this.volume.value != volume) {
      this.volume.value = volume;
      try {
        if (PlatformUtils.isDesktop) {
          await setVolumeCapped(_videoPlayerController, volume);
        } else {
          FlutterVolumeController.updateShowSystemUI(false);
          await FlutterVolumeController.setVolume(volume);
        }
      } catch (err) {
        if (kDebugMode) debugPrint(err.toString());
      }
    }
    if (showIndicator) {
      volumeIndicator.value = true;
    }
    volumeInterceptEventStream = true;
    volumeTimer?.cancel();
    volumeTimer = Timer(const Duration(milliseconds: 200), () {
      volumeIndicator.value = false;
      volumeInterceptEventStream = false;
      if (PlatformUtils.isDesktop) {
        setting.put(
          SettingBoxKey.desktopVolume,
          double.parse(volume.toStringAsFixed(3)),
        );
      }
    });
  }

  /// Toggle Change the videofit accordingly
  void toggleVideoFit(VideoFitType value) {
    _prefFit = videoFit.value = value;
    video.put(VideoBoxKey.cacheVideoFit, value.index);
  }

  /// 读取fit
  var _prefFit = VideoFitType.values[Pref.cacheVideoFit];
  void _initVideoFit() {
    if (_prefFit == .fill && _isVertical) {
      videoFit.value = .contain;
    } else {
      videoFit.value = _prefFit;
    }
  }

  /// 设置后台播放
  void setBackgroundPlay(bool val) {
    videoPlayerServiceHandler?.enableBackgroundPlay = val;
    if (!tempPlayerConf) {
      setting.put(SettingBoxKey.enableBackgroundPlay, val);
    }
  }

  set controls(bool visible) {
    showControls.value = visible;
    _timer?.cancel();
    if (visible) {
      hideTaskControls();
    }
  }

  Timer? longPressTimer;
  void cancelLongPressTimer() {
    longPressTimer?.cancel();
    longPressTimer = null;
  }

  /// 设置长按倍速状态 live模式下禁用
  Future<void> setLongPressStatus(bool val) async {
    if (isLive) {
      return;
    }
    if (controlsLock.value) {
      return;
    }
    if (longPressStatus.value == val) {
      return;
    }
    if (val) {
      if (playerStatus.isPlaying) {
        longPressStatus.value = val;
        HapticFeedback.lightImpact();
        await setPlaybackSpeed(
          enableAutoLongPressSpeed ? playbackSpeed * 2 : longPressSpeed,
        );
      }
    } else {
      // if (kDebugMode) debugPrint('$playbackSpeed');
      longPressStatus.value = val;
      await setPlaybackSpeed(lastPlaybackSpeed);
    }
  }

  bool get isCompleted =>
      videoPlayerController!.state.completed ||
      durationInMilliseconds - positionInMilliseconds <= 50;

  void toggleDanmaku() {
    final newVal = !enableShowDanmakuAdaptive.value;
    enableShowDanmakuAdaptive.value = newVal;
    if (!tempPlayerConf) {
      setting.put(
        isLive
            ? SettingBoxKey.enableShowLiveDanmaku
            : SettingBoxKey.enableShowDanmaku,
        newVal,
      );
    }
  }

  // 双击播放、暂停
  Future<void> onDoubleTapCenter() async {
    if (!isLive && isCompleted) {
      await videoPlayerController!.seek(Duration.zero);
      await videoPlayerController!.play();
    } else if (videoPlayerController!.state.playing) {
      await pause();
    } else {
      await play(hideControls: false);
    }
  }

  final RxBool mountSeekBackwardButton = false.obs;
  final RxBool mountSeekForwardButton = false.obs;

  void onDoubleTapSeekBackward() {
    mountSeekBackwardButton.value = true;
  }

  void onDoubleTapSeekForward() {
    mountSeekForwardButton.value = true;
  }

  void onForward(Duration duration) {
    onForwardBackward(videoPlayerController!.state.position + duration);
  }

  void onBackward(Duration duration) {
    onForwardBackward(videoPlayerController!.state.position - duration);
  }

  void multiBackwardStart([_]) {
    isSeeking.value = true;
    seekPosition.value = max(0, seekPosition.value - fastForBackwardInSeconds);
  }

  void multiBackwardEnd() {
    if (isSeeking.value) {
      isSeeking.value = false;
      onForwardBackward(Duration(seconds: seekPosition.value));
    } else {
      onBackward(fastForBackwardDuration);
    }
  }

  void onForwardBackward(Duration duration) {
    seekTo(
      duration.clamp(Duration.zero, videoPlayerController!.state.duration),
    ).whenComplete(play);
  }

  void doubleTapFuc(DoubleTapType type) {
    if (!enableQuickDouble) {
      onDoubleTapCenter();
      return;
    }
    switch (type) {
      case DoubleTapType.left:
        // 双击左边区域 👈
        onDoubleTapSeekBackward();
        break;
      case DoubleTapType.center:
        onDoubleTapCenter();
        break;
      case DoubleTapType.right:
        // 双击右边区域 👈
        onDoubleTapSeekForward();
        break;
    }
  }

  /// 关闭控制栏
  void onLockControl(bool val) {
    feedBack();
    controlsLock.value = val;
    if (!val && showControls.value) {
      showControls.refresh();
    }
    controls = !val;
  }

  void _setFullScreen(bool val) {
    isFullScreen.value = val;
    updateSubtitleStyle();
  }

  double screenRatio = 0.0;
  bool isManualFS = true;
  late final FullScreenMode mode = Pref.fullScreenMode;
  late final horizontalScreen = GlobalData().horizontalScreen;
  late final removeSafeArea = Pref.removeSafeArea;

  Future<void>? changeOrientation({
    required bool isVertical,
    DeviceOrientation? orientation,
  }) {
    if (orientation == null && (mode == .none || mode == .gravity)) {
      return null;
    }
    if (orientation == null &&
        (mode == .vertical ||
            (mode == .auto && isVertical) ||
            (mode == .ratio && (isVertical || screenRatio < kScreenRatio)))) {
      return portraitUpMode();
    } else {
      // https://github.com/flutter/flutter/issues/73651
      // https://github.com/flutter/flutter/issues/183708
      if (Platform.isAndroid) {
        if ((orientation ?? _orientation) == .landscapeRight) {
          return landscapeRightMode();
        } else {
          return landscapeLeftMode();
        }
      } else {
        if (orientation == .landscapeLeft) {
          return landscapeLeftMode();
        } else {
          return landscapeRightMode();
        }
      }
    }
  }

  // 全屏
  bool _fsProcessing = false;
  Future<void> triggerFullScreen({
    bool status = true,
    bool inAppFullScreen = false,
    DeviceOrientation? orientation,
    bool isManualFS = true,
  }) async {
    if (isDesktopPip) return;
    if (isFullScreen.value == status) return;

    if (_fsProcessing) return;
    _fsProcessing = true;
    this.isManualFS = isManualFS;
    try {
      if (status) {
        if (PlatformUtils.isMobile) {
          hideSystemBar();
          await changeOrientation(
            isVertical: isVertical,
            orientation: orientation,
          );
        } else {
          enterDesktopFullScreen(inAppFullScreen: inAppFullScreen);
        }
      } else {
        if (PlatformUtils.isMobile) {
          if (!removeSafeArea) {
            showSystemBar();
          }
          if (orientation == null && mode == .none) {
            return;
          }
          await resetScreenRotation();
        } else {
          exitDesktopFullScreen();
        }
      }
    } finally {
      _setFullScreen(status);
      _fsProcessing = false;
    }
  }

  void addPositionListener(ValueChanged<Duration> listener) {
    if (_playerCount == 0) return;
    _positionListeners.add(listener);
  }

  void removePositionListener(ValueChanged<Duration> listener) =>
      _positionListeners.remove(listener);

  void addStatusLister(ValueChanged<PlayerStatus> listener) {
    if (_playerCount == 0) return;
    _statusListeners.add(listener);
  }

  void removeStatusLister(ValueChanged<PlayerStatus> listener) =>
      _statusListeners.remove(listener);

  // 记录播放记录
  Future<void>? makeHeartBeat(
    int progress, {
    HeartBeatType type = .playing,
    bool isManual = false,
    dynamic aid,
    dynamic bvid,
    dynamic cid,
    dynamic epid,
    dynamic seasonId,
    dynamic pgcType,
    VideoType? videoType,
  }) {
    if (isLive ||
        !enableHeart ||
        progress == 0 ||
        (playerStatus.isPaused && !isManual)) {
      return null;
    }

    Future<void> send() {
      return VideoHttp.heartBeat(
        aid: aid ?? _aid,
        bvid: bvid ?? _bvid,
        cid: cid ?? this.cid,
        progress: progress,
        epid: epid ?? _epid,
        seasonId: seasonId ?? _seasonId,
        subType: pgcType ?? _pgcType,
        videoType: videoType ?? _videoType,
      );
    }

    switch (type) {
      case .playing:
        if (progress - _heartDuration >= 5) {
          _heartDuration = progress;
          return send();
        }
      case .status:
        if (progress - _heartDuration >= 2) {
          _heartDuration = progress;
          return send();
        }
      case .completed:
        if (playerStatus.isCompleted &&
            (durationInMilliseconds - positionInMilliseconds) <= 1000) {
          progress = -1;
        }
        return send();
    }
    return null;
  }

  void setPlayRepeat(PlayRepeat type) {
    playRepeat = type;
    if (!tempPlayerConf) video.put(VideoBoxKey.playRepeat, type.index);
  }

  void putSubtitleSettings() {
    setting.putAllNE({
      SettingBoxKey.subtitleFontScale: subtitleFontScale,
      SettingBoxKey.subtitleFontScaleFS: subtitleFontScaleFS,
      SettingBoxKey.subtitlePaddingH: subtitlePaddingH,
      SettingBoxKey.subtitlePaddingB: subtitlePaddingB,
      SettingBoxKey.subtitleBgOpacity: subtitleBgOpacity,
      SettingBoxKey.subtitleStrokeWidth: subtitleStrokeWidth,
      SettingBoxKey.subtitleFontWeight: subtitleFontWeight,
    });
  }

  bool _isCloseAll = false;
  bool get isCloseAll => _isCloseAll;

  Future<void>? resetScreenRotation() {
    if (horizontalScreen) {
      return fullMode();
    } else {
      return portraitUpMode();
    }
  }

  void onCloseAll() {
    _isCloseAll = true;
    if (PlatformUtils.isDesktop) exitDesktopFullScreen();
    dispose();
    Get.until((route) => route.isFirst);
  }

  void dispose() {
    // 每次减1，最后销毁
    resetScreenRotation();
    cancelLongPressTimer();
    if (!_isCloseAll && _playerCount > 1) {
      _playerCount -= 1;
      _heartDuration = 0;
      return;
    }

    _playerCount = 0;
    // 让在途/排队的切换失效，它们会自行释放本次注册的 token。
    _sourceGen++;
    _reopenTimer?.cancel();
    _reloadTimer?.cancel();
    _reloadTimer = null;
    _reloadScheduled = false;
    _traceTimer?.cancel();
    _traceTimer = null;
    _proxyTokens.clear();
    unawaited(PrefetchProxy.instance.dispose());
    if (removeSafeArea) {
      showSystemBar();
    }
    danmakuController = null;
    _stopOrientationListener();
    _disableAutoEnterPip();
    setPlayCallBack(null);
    dmState.clear();
    if (showSeekPreview) {
      _clearPreview();
    }
    if (Platform.isAndroid) {
      AndroidHelper$ToDart.onUserLeaveHint = null;
    } else if (Platform.isIOS) {
      IOSPipHelper.dispose();
    }
    _timer?.cancel();
    // _position.close();
    // _playerEventSubs?.cancel();
    // _sliderPosition.close();
    // _sliderTempPosition.close();
    // _isSliderMoving.close();
    // _duration.close();
    // _buffered.close();
    // _showControls.close();
    // _controlsLock.close();

    // playerStatus.close();
    // dataStatus.close();

    if (PlatformUtils.isDesktop && isAlwaysOnTop.value) {
      WindowController.instance.window?.isAlwaysOnTop = false;
    }

    _removeListeners();
    _positionListeners.clear();
    _statusListeners.clear();
    _stopWakeLockTimer();
    WakelockPlus.disable();
    if (kDebugMode) {
      debugPrint('dispose player');
    }
    _videoPlayerController?.dispose();
    _videoPlayerController = null;
    _videoController = null;
    _instance = null;
    videoPlayerServiceHandler?.clear();
  }

  static void updatePlayCount() {
    if (_instance?._playerCount == 1) {
      _instance?.dispose();
    } else {
      _instance?._playerCount -= 1;
    }
  }

  void setContinuePlayInBackground() {
    continuePlayInBackground.toggle();
    if (!tempPlayerConf) {
      setting.put(
        SettingBoxKey.continuePlayInBackground,
        continuePlayInBackground.value,
      );
    }
  }

  late final Map<String, ui.Image?> previewCache = {};
  LoadingState<VideoShotData>? videoShot;
  double? hoverDx;
  late final RxBool showPreview = false.obs;
  late final showSeekPreview = Pref.showSeekPreview;
  late final previewIndex = RxnInt();

  void updatePreviewIndex(int seconds) {
    if (videoShot == null) {
      videoShot = LoadingState.loading();
      getVideoShot();
      return;
    }
    if (videoShot case Success(:final response)) {
      showPreview.value = true;
      final index = max(
        0,
        (response.index.where((item) => item <= seconds).length - 2),
      );
      if (previewIndex.value != index) {
        previewIndex.value = index;
      } else if (hoverDx != null) {
        previewIndex.refresh();
      }
    }
  }

  void hidePreviewIfNeeded() {
    if (showSeekPreview) {
      hidePreview();
    }
  }

  void hidePreview() {
    hoverDx = null;
    showPreview.value = false;
  }

  void _clearPreview() {
    hidePreview();
    previewIndex.value = null;
    videoShot = null;
    for (final i in previewCache.values) {
      i?.dispose();
    }
    previewCache.clear();
  }

  Future<void> getVideoShot() async {
    videoShot = await VideoHttp.videoshot(bvid: bvid, cid: cid!);
  }

  int _screenshotState = 0;
  Future<void> takeScreenshot() async {
    if (_screenshotState > 0) return;
    _screenshotState = 1;
    SmartDialog.showToast('截图中');
    final image = await videoPlayerController?.screenshot();
    if (image != null) {
      SmartDialog.showToast('点击弹窗或按 Enter 保存截图');
      await showDialog(
        context: Get.context!,
        requestFocus: true,
        builder: (context) {
          Future<void> save() async {
            if (_screenshotState > 1) return;
            _screenshotState = 2;
            final bytes = await image.toByteData(format: .png);
            if (bytes != null) {
              final time = DurationUtils.formatDuration(
                positionInMilliseconds / 1000,
              ).replaceAll(':', '-');
              ImageUtils.saveByteImg(
                bytes: bytes.buffer.asUint8List(),
                fileName: 'screenshot_${cid}_$time',
              );
            } else {
              SmartDialog.showToast('保存失败');
            }
            Get.back();
          }

          return Focus(
            autofocus: true,
            onKeyEvent: (node, event) {
              if (event is KeyDownEvent) {
                final key = event.logicalKey;
                if (key == .keyS || key == .enter || key == .numpadEnter) {
                  save();
                  return .handled;
                }
              }
              return .ignored;
            },
            child: GestureDetector(
              onTap: save,
              child: ScreenshotLayout(
                color: ColorScheme.of(context).onInverseSurface,
                child: RawImage(image: image),
              ),
            ),
          );
        },
      );
      image.dispose();
    } else {
      SmartDialog.showToast('截图失败');
    }
    _screenshotState = 0;
  }

  void onPopInvokedWithResult(bool didPop, Object? result) {
    if (didPop) {
      if (playerStatus.isPlaying) {
        pause();
      }

      setPlayCallBack(null);

      if (Platform.isAndroid && _playerCount <= 1) {
        _disableAutoEnterPip();
        if (!setSystemBrightness) {
          ScreenBrightnessPlatform.instance.resetApplicationScreenBrightness();
        }
      }

      return;
    }

    if (controlsLock.value) {
      onLockControl(false);
      return;
    }
    if (isDesktopPip) {
      exitDesktopPip();
      return;
    }
    if (isFullScreen.value) {
      triggerFullScreen(status: false);
      return;
    }
    Get.back();
  }
}
