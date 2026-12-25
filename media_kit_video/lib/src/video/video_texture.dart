/// This file is a part of media_kit (https://github.com/media-kit/media-kit).
///
/// Copyright © 2021 & onwards, Hitesh Kumar Saini <saini123hitesh@gmail.com>.
/// All rights reserved.
/// Use of this source code is governed by MIT license that can be found in the LICENSE file.
import 'dart:io';
import 'dart:math' as math;
import 'dart:async';
import 'package:flutter/widgets.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/foundation.dart';
import 'package:media_kit/media_kit.dart';
import 'package:media_kit_video/media_kit_video_controls/media_kit_video_controls.dart';

import 'package:media_kit_video/src/subtitle/subtitle_view.dart';
import 'package:media_kit_video/media_kit_video_controls/media_kit_video_controls.dart'
    as media_kit_video_controls;
import 'package:media_kit_video/src/utils/dispose_safe_notifer.dart';

import 'package:media_kit_video/src/utils/wakelock.dart';
import 'package:media_kit_video/src/video_view_parameters.dart';
import 'package:media_kit_video/src/video_controller/video_controller.dart';
import 'package:media_kit_video/src/video_controller/platform_video_controller.dart';

/// {@template video}
///
/// Video
/// -----
/// [Video] widget is used to display video output.
///
/// Use [VideoController] to initialize & handle the video rendering.
///
/// **Example:**
///
/// ```dart
/// class MyScreen extends StatefulWidget {
///   const MyScreen({Key? key}) : super(key: key);
///   @override
///   State<MyScreen> createState() => MyScreenState();
/// }
///
/// class MyScreenState extends State<MyScreen> {
///   late final player = Player();
///   late final controller = VideoController(player);
///
///   @override
///   void initState() {
///     super.initState();
///     player.open(Media('https://user-images.githubusercontent.com/28951144/229373695-22f88f13-d18f-4288-9bf1-c3e078d83722.mp4'));
///   }
///
///   @override
///   void dispose() {
///     player.dispose();
///     super.dispose();
///   }
///
///   @override
///   Widget build(BuildContext context) {
///     return Scaffold(
///       body: Video(
///         controller: controller,
///       ),
///     );
///   }
/// }
/// ```
///
/// {@endtemplate}
class Video extends StatefulWidget {
  /// The [VideoController] reference to control this [Video] output.
  final VideoController controller;

  /// Width of this viewport.
  final double? width;

  /// Height of this viewport.
  final double? height;

  /// Fit of the viewport.
  final BoxFit fit;

  /// Background color to fill the video background.
  final Color fill;

  /// Alignment of the viewport.
  final Alignment alignment;

  /// Preferred aspect ratio of the viewport.
  final double? aspectRatio;

  /// Filter quality of the [Texture] widget displaying the video output.
  final FilterQuality filterQuality;

  /// Video controls builder.
  final VideoControlsBuilder? controls;

  /// Whether to acquire wake lock while playing the video.
  final bool wakelock;

  /// Whether to pause the video when application enters background mode.
  final bool pauseUponEnteringBackgroundMode;

  /// Whether to resume the video when application enters foreground mode.
  ///
  /// This attribute is only applicable if [pauseUponEnteringBackgroundMode] is `true`.
  ///
  final bool resumeUponEnteringForegroundMode;

  /// The configuration for subtitles e.g. [TextStyle] & padding etc.
  final SubtitleViewConfiguration subtitleViewConfiguration;

  /// The callback invoked when the [Video] enters fullscreen.
  final Future<void> Function() onEnterFullscreen;

  /// The callback invoked when the [Video] exits fullscreen.
  final Future<void> Function() onExitFullscreen;

  /// FocusNode for keyboard input.
  final FocusNode? focusNode;

  /// {@macro video}
  const Video({
    super.key,
    required this.controller,
    this.width,
    this.height,
    this.fit = BoxFit.contain,
    this.fill = const Color(0xFF000000),
    this.alignment = Alignment.center,
    this.aspectRatio,
    this.filterQuality = FilterQuality.low,
    this.controls = media_kit_video_controls.AdaptiveVideoControls,
    this.wakelock = true,
    this.pauseUponEnteringBackgroundMode = true,
    this.resumeUponEnteringForegroundMode = false,
    this.subtitleViewConfiguration = const SubtitleViewConfiguration(),
    this.onEnterFullscreen = defaultEnterNativeFullscreen,
    this.onExitFullscreen = defaultExitNativeFullscreen,
    this.focusNode,
  });

  @override
  State<Video> createState() => VideoState();
}

class VideoState extends State<Video> with WidgetsBindingObserver {
  late final _contextNotifier = DisposeSafeNotifier<BuildContext?>(null);
  late ValueNotifier<VideoViewParameters> videoViewParametersNotifier;
  late bool _disposeNotifiers;
  final _subtitleViewKey = GlobalKey<SubtitleViewState>();
  final _wakelock = Wakelock();
  final _subscriptions = <StreamSubscription>[];
  late int? _width = widget.controller.player.state.width;
  late int? _height = widget.controller.player.state.height;
  late bool _visible = (_width ?? 0) > 0 && (_height ?? 0) > 0;

  bool _pauseDueToPauseUponEnteringBackgroundMode = false;
  // Public API:
  bool isFullscreen() {
    return media_kit_video_controls.isFullscreen(_contextNotifier.value!);
  }

  Future<void> enterFullscreen() {
    return media_kit_video_controls.enterFullscreen(_contextNotifier.value!);
  }

  Future<void> exitFullscreen() {
    return media_kit_video_controls.exitFullscreen(_contextNotifier.value!);
  }

  Future<void> toggleFullscreen() {
    return media_kit_video_controls.toggleFullscreen(_contextNotifier.value!);
  }

  void setSubtitleViewPadding(
    EdgeInsets padding, {
    Duration duration = const Duration(milliseconds: 100),
  }) {
    return _subtitleViewKey.currentState?.setPadding(
      padding,
      duration: duration,
    );
  }

  void update({
    double? width,
    double? height,
    BoxFit? fit,
    Color? fill,
    Alignment? alignment,
    double? aspectRatio,
    FilterQuality? filterQuality,
    VideoControlsBuilder? controls,
    SubtitleViewConfiguration? subtitleViewConfiguration,
    FocusNode? focusNode,
  }) {
    videoViewParametersNotifier.value =
        videoViewParametersNotifier.value.copyWith(
      width: width,
      height: height,
      fit: fit,
      fill: fill,
      alignment: alignment,
      aspectRatio: aspectRatio,
      filterQuality: filterQuality,
      controls: controls,
      subtitleViewConfiguration: subtitleViewConfiguration,
      focusNode: focusNode,
    );
  }

  @override
  void didChangeDependencies() {
    videoViewParametersNotifier =
        media_kit_video_controls.VideoStateInheritedWidget.maybeOf(
              context,
            )?.videoViewParametersNotifier ??
            ValueNotifier<VideoViewParameters>(
              VideoViewParameters(
                width: widget.width,
                height: widget.height,
                fit: widget.fit,
                fill: widget.fill,
                alignment: widget.alignment,
                aspectRatio: widget.aspectRatio,
                filterQuality: widget.filterQuality,
                controls: widget.controls,
                subtitleViewConfiguration: widget.subtitleViewConfiguration,
                focusNode: widget.focusNode,
              ),
            );
    _disposeNotifiers =
        media_kit_video_controls.VideoStateInheritedWidget.maybeOf(
              context,
            )?.disposeNotifiers ??
            true;
    super.didChangeDependencies();
  }

  @override
  void didUpdateWidget(Video oldWidget) {
    super.didUpdateWidget(oldWidget);

    final currentParams = videoViewParametersNotifier.value;

    final newParams = currentParams.copyWith(
      width:
          widget.width != oldWidget.width ? widget.width : currentParams.width,
      height: widget.height != oldWidget.height
          ? widget.height
          : currentParams.height,
      fit: widget.fit != oldWidget.fit ? widget.fit : currentParams.fit,
      fill: widget.fill != oldWidget.fill ? widget.fill : currentParams.fill,
      alignment: widget.alignment != oldWidget.alignment
          ? widget.alignment
          : currentParams.alignment,
      aspectRatio: widget.aspectRatio != oldWidget.aspectRatio
          ? widget.aspectRatio
          : currentParams.aspectRatio,
      filterQuality: widget.filterQuality != oldWidget.filterQuality
          ? widget.filterQuality
          : currentParams.filterQuality,
      controls: widget.controls != oldWidget.controls
          ? widget.controls
          : currentParams.controls,
      subtitleViewConfiguration: widget.subtitleViewConfiguration !=
              oldWidget.subtitleViewConfiguration
          ? widget.subtitleViewConfiguration
          : currentParams.subtitleViewConfiguration,
      focusNode: widget.focusNode != oldWidget.focusNode
          ? widget.focusNode
          : currentParams.focusNode,
    );

    if (newParams != currentParams) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        videoViewParametersNotifier.value = newParams;
      });
    }
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (widget.pauseUponEnteringBackgroundMode) {
      if ([
        AppLifecycleState.paused,
        AppLifecycleState.detached,
      ].contains(state)) {
        // Remember whether hardware decoding was in use *before* leaving: a
        // clip that was already in software has nothing to recover, and this
        // reading stays valid while paused (it describes the live decoder).
        _rememberHardwareDecoderState();
        if (widget.controller.player.state.playing) {
          _pauseDueToPauseUponEnteringBackgroundMode = true;
          widget.controller.player.pause();
        }
      } else {
        if (state == AppLifecycleState.resumed &&
            _pauseDueToPauseUponEnteringBackgroundMode) {
          // iOS tears the VideoToolbox session down while backgrounded, and
          // 0013 means mpv no longer falls back to software when that happens
          // (so `hwdec-current` never reports "no" and there is nothing to
          // watch). Rebuild directly on resume instead: the hwdec toggle also
          // queues mpv's exact seek, which restarts decoding at a keyframe.
          _recoverHardwareDecoder();
        }
        if (widget.resumeUponEnteringForegroundMode &&
            _pauseDueToPauseUponEnteringBackgroundMode) {
          _pauseDueToPauseUponEnteringBackgroundMode = false;
          widget.controller.player.play();
        }
      }
    }
    super.didChangeAppLifecycleState(state);
  }

  bool _recoveringHardwareDecoder = false;

  /// Whether hardware decoding was really in use when the app went away.
  ///
  /// Only then is a rebuild worth anything: a clip that already plays in
  /// software (AV1 on an A15, an unsupported profile) reports
  /// `hwdec-current = no` the whole time, and toggling `hwdec` there would cost
  /// two exact seeks on every resume for no gain.
  bool _hwdecWasActive = false;

  /// Watches `hwdec-current` for a few seconds after resume. See
  /// `_watchHardwareDecoderAfterResume`.
  Timer? _hwdecWatch;

  Future<void> _rememberHardwareDecoderState() async {
    if (!Platform.isIOS) return;
    final platform = widget.controller.player.platform;
    if (platform is! NativePlayer) return;
    try {
      final current = await platform.getProperty('hwdec-current');
      _hwdecWasActive = current.isNotEmpty && current != 'no';
    } catch (_) {
      _hwdecWasActive = false;
    }
  }

  /// Rebuilds the decoder only if the VideoToolbox session really died.
  ///
  /// iOS invalidates the session while the app is in the background, and mpv
  /// only finds out on the first frame it decodes afterwards
  /// (`hevc: Failed to decode frame (invalid session, -12903)`). `hwdec-current`
  /// still reports `videotoolbox` until that happens, so asking at `resumed`
  /// answers nothing -- the verdict does not exist yet.
  ///
  /// So: let playback resume, then poll. A `no`/" " reading while the configured
  /// `hwdec` is a hardware one means the fallback happened, and only then is the
  /// two-step toggle worth its two exact seeks.
  void _watchHardwareDecoderAfterResume() {
    if (!Platform.isIOS || !_hwdecWasActive) return;
    final platform = widget.controller.player.platform;
    if (platform is! NativePlayer) return;
    _hwdecWatch?.cancel();
    var samples = 0;
    _hwdecWatch = Timer.periodic(
      const Duration(milliseconds: 300),
      (timer) async {
        samples += 1;
        String current;
        try {
          current = await platform.getProperty('hwdec-current');
        } catch (_) {
          timer.cancel();
          return;
        }
        if (current.isEmpty || current == 'no') {
          timer.cancel();
          debugPrint(
            'media_kit: hardware decoding was lost while backgrounded '
            '($current) -- rebuilding the decoder',
          );
          await _recoverHardwareDecoder();
          return;
        }
        // 6s covers the first decoded frame of a 4K stream plus a slow seek. A
        // session that survives that long is not going to fail on its own.
        if (samples >= 20) timer.cancel();
      },
    );
  }

  /// iOS invalidates the VideoToolbox session when the app goes to the
  /// background. mpv only finds out on the first decode after returning
  /// (`hevc: Failed to decode frame (invalid session, -12903)`), then gives up
  /// on the hardware decoder and spends the rest of the session in software --
  /// 4K HEVC then plays at a few frames per second. That is the "stutter after
  /// coming back from the background" symptom.
  ///
  /// mpv only rebuilds the decoder when an option carrying UPDATE_HWDEC
  /// actually changes (player/command.c), and vd_lavc's reinit() clears the
  /// attempted-hwdec list, so the hardware decoder is retried from scratch.
  /// Hence the two-step toggle. Each step costs one exact seek to the current
  /// position, which is still far cheaper than software 4K for the rest of the
  /// session.
  Future<void> _recoverHardwareDecoder() async {
    if (!Platform.isIOS) return;
    if (_recoveringHardwareDecoder) return;
    final platform = widget.controller.player.platform;
    if (platform is! NativePlayer) return;
    final hwdec = widget.controller.notifier.value?.configuration.hwdec;
    if (hwdec == null || hwdec == 'no') return;
    if (!_hwdecWasActive) return;
    _recoveringHardwareDecoder = true;
    try {
      await platform.setProperty(
        'hwdec',
        'no',
        waitForInitialization: false,
      );
      // 0013 (vd_lavc grace window) absorbs the -12909 frames between the
      // rebuild and mpv's queued exact seek, so the two toggles no longer need
      // a hand-inserted delay: the errors are no longer counted as hardware
      // failures and the seek gets to run.
      await platform.setProperty(
        'hwdec',
        hwdec,
        waitForInitialization: false,
      );
    } catch (exception) {
      debugPrint('media_kit: hardware decoder recovery failed: $exception');
    } finally {
      _recoveringHardwareDecoder = false;
    }
  }

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    // --------------------------------------------------
    // Do not show the video frame until width & height are available.
    // Since [ValueNotifier<Rect?>] inside [VideoController] only gets updated by the render loop (i.e. it will not fire when video's width & height are not available etc.), it's important to handle this separately here.
    _subscriptions.addAll(
      [
        widget.controller.player.stream.width.listen(
          (value) {
            _width = value;
            final visible = (_width ?? 0) > 0 && (_height ?? 0) > 0;
            if (_visible != visible) {
              setState(() {
                _visible = visible;
              });
            }
          },
        ),
        widget.controller.player.stream.height.listen(
          (value) {
            _height = value;
            final visible = (_width ?? 0) > 0 && (_height ?? 0) > 0;
            if (_visible != visible) {
              setState(() {
                _visible = visible;
              });
            }
          },
        ),
      ],
    );
    // --------------------------------------------------
    if (widget.wakelock) {
      if (widget.controller.player.state.playing) {
        _wakelock.enable();
      }
      _subscriptions.add(
        widget.controller.player.stream.playing.listen(
          (value) {
            if (value) {
              _wakelock.enable();
            } else {
              _wakelock.disable();
            }
          },
        ),
      );
    }
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _hwdecWatch?.cancel();
    _wakelock.disable();
    for (final subscription in _subscriptions) {
      subscription.cancel();
    }
    if (_disposeNotifiers) {
      videoViewParametersNotifier.dispose();
      _contextNotifier.dispose();
      VideoStateInheritedWidgetContextNotifierState.fallback.remove(this);
    }

    super.dispose();
  }

  void refreshView() {}

  @override
  Widget build(BuildContext context) {
    return media_kit_video_controls.VideoStateInheritedWidget(
      state: this as dynamic,
      contextNotifier: _contextNotifier,
      videoViewParametersNotifier: videoViewParametersNotifier,
      child: ValueListenableBuilder<VideoViewParameters>(
        valueListenable: videoViewParametersNotifier,
        builder: (context, videoViewParameters, _) {
          return Container(
            clipBehavior: Clip.none,
            width: videoViewParameters.width,
            height: videoViewParameters.height,
            color: videoViewParameters.fill,
            child: Stack(
              fit: StackFit.expand,
              children: [
                ClipRect(
                  child: FittedBox(
                    fit: videoViewParameters.fit,
                    alignment: videoViewParameters.alignment,
                    child: ValueListenableBuilder<PlatformVideoController?>(
                      valueListenable: widget.controller.notifier,
                      builder: (context, notifier, _) => notifier == null
                          ? const SizedBox.shrink()
                          : ValueListenableBuilder<VideoOutputMode>(
                              valueListenable: notifier.mode,
                              builder: (context, mode, _) {
                                return ValueListenableBuilder<int?>(
                                  valueListenable: notifier.id,
                                  builder: (context, id, _) {
                                    return ValueListenableBuilder<Rect?>(
                                      valueListenable: notifier.rect,
                                      builder: (context, rect, _) {
                                        final isLayer =
                                            mode ==
                                                VideoOutputMode.metalLayer;
                                        final isPlatformView =
                                            isLayer ||
                                            mode ==
                                                VideoOutputMode.surfaceView;
                                        // In platform-view mode there is no
                                        // Flutter texture; the PlatformView
                                        // owns the frames.
                                        //
                                        // PlatformView 模式下不要用 _visible 控制挂载：
                                        // _visible 跟随 mpv 的 width/height，而 VO 重建
                                        // （vo=null -> vo=gpu-next）时 width 会短暂变 0，
                                        // 导致 AndroidView 被移除（SurfaceView 销毁 ->
                                        // wid=0）又重建（新 Surface -> 新 wid），反过来
                                        // 再次触发 widListener 重建 VO，形成起播死循环
                                        // （表现为反复 seek/解码器重启的极度卡顿+条纹）。
                                        // 让 PlatformView 常驻，只由 rect 决定布局。
                                        // PlatformView mode must mount even
                                        // before the first video-params/rect
                                        // event: while video decoding is
                                        // gated off (vid=no) there is no
                                        // rect yet, and the SurfaceView is
                                        // what triggers wid -> vid=auto.
                                        final dpr = isPlatformView
                                            ? MediaQuery.devicePixelRatioOf(
                                                context,
                                              )
                                            : 1.0;
                                        // PlatformView mode must mount even
                                        // before the first video-params/rect
                                        // event (the surface is what lets mpv
                                        // enable hardware decoding). Use the
                                        // full screen as a provisional rect so
                                        // the native SurfaceView is created at
                                        // a sane size instead of 1x1.
                                        final mqSize =
                                            MediaQuery.sizeOf(context);
                                        // Before the first video-params event
                                        // (rect == null) only the 16:9
                                        // provisional surface exists so the
                                        // SurfaceView (and therefore mpv's
                                        // --wid) is created early. Using the
                                        // full portrait screen here made the
                                        // first decoded frames stretch to
                                        // fill the screen until video-params
                                        // arrived and the layout snapped back.
                                        var layoutRect = rect ??
                                            Rect.fromLTWH(
                                              0,
                                              0,
                                              mqSize.width * dpr,
                                              mqSize.width * dpr * 9 / 16,
                                            );
                                        if (isPlatformView) {
                                          // The Android SurfaceView punch-
                                          // through (window transparent region)
                                          // is computed from the native view's
                                          // untransformed bounds. A 4K video
                                          // laid out at 3840x2160 device px
                                          // extends past the screen, so on some
                                          // Android 10 devices (vivo) the area
                                          // below the video becomes transparent
                                          // and the previous route shows through.
                                          // Cap the native view to the screen
                                          // size; FittedBox scales the picture
                                          // to the same displayed size either
                                          // way.
                                          final maxW = mqSize.width * dpr;
                                          final maxH = mqSize.height * dpr;
                                          if (layoutRect.width > maxW ||
                                              layoutRect.height > maxH) {
                                            final s = math.min(
                                              maxW / layoutRect.width,
                                              maxH / layoutRect.height,
                                            );
                                            layoutRect = Rect.fromLTWH(
                                              0,
                                              0,
                                              layoutRect.width * s,
                                              layoutRect.height * s,
                                            );
                                          }
                                        }
                                        if ((id != null || isPlatformView) &&
                                            (rect != null || isPlatformView) &&
                                            (isPlatformView || _visible)) {
                                          // PlatformView modes lay the child
                                          // out in device pixels so the native
                                          // surface is rect.size (a 4K video
                                          // would otherwise get a
                                          // rect.size * dpr surface). FittedBox
                                          // only uses the child's aspect ratio,
                                          // so the picture is visually
                                          // identical.
                                          final width =
                                              videoViewParameters.aspectRatio ==
                                                      null
                                                  ? layoutRect.width
                                                  : layoutRect.height *
                                                      videoViewParameters
                                                          .aspectRatio!;
                                          return SizedBox(
                                            // Apply aspect ratio if provided.
                                            width: width / dpr,
                                            height: layoutRect.height / dpr,
                                            child: Stack(
                                              children: [
                                                const SizedBox(),
                                                Positioned.fill(
                                                  child: isPlatformView
                                                      ? (notifier.handle != null
                                                          ? _PlatformVideoView(
                                                              handle: notifier
                                                                  .handle!,
                                                              key: ValueKey(
                                                                'mk-layer-${notifier.handle}',
                                                              ),
                                                            )
                                                          : const SizedBox
                                                              .shrink())
                                                      : Texture(
                                                          textureId: id!,
                                                          filterQuality:
                                                              videoViewParameters
                                                                  .filterQuality,
                                                        ),
                                                ),
                                                // Keep the video hidden before the first frame renders. In native implementation, if no default frame size is passed (through VideoController), a starting 1 pixel sized texture/surface is created to initialize the render context & check for H/W support.
                                                // This is then resized based on the video dimensions & accordingly texture ID, texture, EGLDisplay, EGLSurface etc. (depending upon platform) are also changed. Just don't show that 1 pixel texture to the UI.
                                                // NOTE: Unmounting |Texture| causes the |MarkTextureFrameAvailable| to not do anything on GNU/Linux.
                                                if (layoutRect.width <= 1.0 &&
                                                    layoutRect.height <= 1.0)
                                                  Positioned.fill(
                                                    child: Container(
                                                      color:
                                                          videoViewParameters
                                                              .fill,
                                                    ),
                                                  ),
                                              ],
                                            ),
                                          );
                                        }
                                        return const SizedBox.shrink();
                                      },
                                    );
                                  },
                                );
                              },
                            ),
                    ),
                  ),
                ),
                if (videoViewParameters.subtitleViewConfiguration.visible &&
                    !(widget.controller.player.platform?.configuration.libass ??
                        false))
                  Positioned.fill(
                    child: SubtitleView(
                      controller: widget.controller,
                      key: _subtitleViewKey,
                      configuration:
                          videoViewParameters.subtitleViewConfiguration,
                    ),
                  ),
                if (videoViewParameters.controls != null)
                  Positioned.fill(
                    child: videoViewParameters.controls!.call(this),
                  ),
              ],
            ),
          );
        },
      ),
    );
  }
}

/// Hosts the native `CAMetalLayer` on iOS.
///
/// Composition limits worth remembering when placing widgets above this view:
///   * `ClipRect`, `SizedBox`, `FittedBox` and `Transform` work (Flutter maps
///     them onto the UIView's frame / CA transform).
///   * `ClipRRect` (rounded corners), `Opacity`, `ShaderMask` and
///     `BackdropFilter` do NOT apply: the view is a real UIView composited by
///     Core Animation, not part of Flutter's raster tree.
///   * `Hero` transitions make the video jump for the same reason.
///   * Screenshots (`RepaintBoundary.toImage`) do not include the video.
class _PlatformVideoView extends StatelessWidget {
  final int handle;

  const _PlatformVideoView({
    required this.handle,
    super.key,
  });

  @override
  Widget build(BuildContext context) {
    if (Platform.isAndroid) {
      // Hybrid composition (initExpensiveAndroidView): the SurfaceView is
      // added directly to the FlutterView hierarchy on the primary display.
      // The default AndroidView path hosts platform views on a Flutter
      // VirtualDisplay (flutter-vd#0), which has no HDR capabilities, so an
      // HDR (BT.2020 PQ) video layer would be composited as SDR and lose its
      // HDR colors. Hybrid composition keeps the SurfaceView layer on the
      // real display so SurfaceFlinger can switch it to HDR.
      return PlatformViewLink(
        viewType: 'media_kit_video/video_surface_view',
        surfaceFactory: (context, controller) {
          return AndroidViewSurface(
            controller: controller as AndroidViewController,
            gestureRecognizers: const <Factory<OneSequenceGestureRecognizer>>{},
            hitTestBehavior: PlatformViewHitTestBehavior.transparent,
          );
        },
        onCreatePlatformView: (params) {
          return PlatformViewsService.initExpensiveAndroidView(
            id: params.id,
            viewType: 'media_kit_video/video_surface_view',
            layoutDirection: TextDirection.ltr,
            creationParams: {'handle': handle.toString()},
            creationParamsCodec: const StandardMessageCodec(),
            onFocus: () => params.onFocusChanged(true),
          )
            ..addOnPlatformViewCreatedListener(params.onPlatformViewCreated)
            ..create();
        },
      );
    }
    if (!Platform.isIOS) {
      return const SizedBox.shrink();
    }
    return UiKitView(
      viewType: 'media_kit_video/video_layer',
      // Only the mpv handle: sizes come through VideoOutput.Resize so there is
      // a single source of truth.
      creationParams: {'handle': handle.toString()},
      creationParamsCodec: const StandardMessageCodec(),
      layoutDirection: TextDirection.ltr,
      // Let the Flutter gesture detector above win the arena, otherwise
      // tap-to-show-controls stops working over the video.
      hitTestBehavior: PlatformViewHitTestBehavior.transparent,
    );
  }
}

typedef VideoControlsBuilder = Widget Function(VideoState state);

// --------------------------------------------------

/// Makes the native window enter fullscreen.
Future<void> defaultEnterNativeFullscreen() async {
  try {
    if (Platform.isAndroid || Platform.isIOS) {
      await Future.wait(
        [
          SystemChrome.setEnabledSystemUIMode(
            SystemUiMode.immersiveSticky,
            overlays: [],
          ),
          SystemChrome.setPreferredOrientations(
            [
              DeviceOrientation.landscapeLeft,
              DeviceOrientation.landscapeRight,
            ],
          ),
        ],
      );
    } else if (Platform.isMacOS || Platform.isWindows || Platform.isLinux) {
      await const MethodChannel('com.alexmercerind/media_kit_video')
          .invokeMethod(
        'Utils.EnterNativeFullscreen',
      );
    }
  } catch (exception, stacktrace) {
    debugPrint(exception.toString());
    debugPrint(stacktrace.toString());
  }
}

/// Makes the native window exit fullscreen.
Future<void> defaultExitNativeFullscreen() async {
  try {
    if (Platform.isAndroid || Platform.isIOS) {
      await Future.wait(
        [
          SystemChrome.setEnabledSystemUIMode(
            SystemUiMode.manual,
            overlays: SystemUiOverlay.values,
          ),
          SystemChrome.setPreferredOrientations(
            [],
          ),
        ],
      );
    } else if (Platform.isMacOS || Platform.isWindows || Platform.isLinux) {
      await const MethodChannel('com.alexmercerind/media_kit_video')
          .invokeMethod(
        'Utils.ExitNativeFullscreen',
      );
    }
  } catch (exception, stacktrace) {
    debugPrint(exception.toString());
    debugPrint(stacktrace.toString());
  }
}
// --------------------------------------------------
