/// This file is a part of media_kit (https://github.com/media-kit/media-kit).
///
/// Copyright © 2021 & onwards, Hitesh Kumar Saini <saini123hitesh@gmail.com>.
/// All rights reserved.
/// Use of this source code is governed by MIT license that can be found in the LICENSE file.
import 'dart:io';
import 'dart:async';
import 'dart:collection';
import 'dart:math' as math;
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:synchronized/synchronized.dart';

import 'package:media_kit/media_kit.dart';

import 'package:media_kit_video/src/utils/query_decoders.dart';
import 'package:media_kit_video/src/video_controller/platform_video_controller.dart';

/// {@template android_video_controller}
///
/// AndroidVideoController
/// ----------------------
///
/// The [PlatformVideoController] implementation based on native JNI & C/C++ used on Android.
///
/// {@endtemplate}
class AndroidVideoController extends PlatformVideoController {
  /// Whether [AndroidVideoController] is supported on the current platform or not.
  static bool get supported => Platform.isAndroid;

  /// Pointer address to the global object reference of `android.view.Surface` i.e. `(intptr_t)(*android.view.Surface)`.
  final ValueNotifier<int?> wid = ValueNotifier<int?>(null);

  /// [Lock] used to synchronize [onLoadHooks], [onUnloadHooks] & [subscription].
  final lock = Lock();

  NativePlayer get platform => player.platform as NativePlayer;

  Future<void> setProperty(String key, String value) async {
    await platform.setProperty(key, value, waitForInitialization: false);
  }

  Future<void> setProperties(Map<String, String> properties) async {
    for (final entry in properties.entries) {
      await setProperty(entry.key, entry.value);
    }
  }

  /// Caps the mpv output surface to the physical display size.
  ///
  /// media_kit used to render at the *video* size (e.g. 3840x2160 for 4K),
  /// which makes libplacebo tone map/dither four times more pixels than the
  /// screen can show and makes Flutter's raster thread composite a 4K external
  /// texture. Rendering at the display size keeps the same visual result while
  /// cutting GPU cost dramatically on mobile.
  (int, int) _capToDisplay(int width, int height) {
    if (width <= 1 || height <= 1) {
      return (width, height);
    }
    final views = WidgetsBinding.instance.platformDispatcher.views;
    if (views.isEmpty) {
      return (width, height);
    }
    final size = views.first.physicalSize;
    if (size.isEmpty) {
      return (width, height);
    }
    final scale = math.min(
      1.0,
      math.min(size.width / width, size.height / height),
    );
    if (scale >= 0.999) {
      return (width, height);
    }
    return ((width * scale).round(), (height * scale).round());
  }

  /// Last `android-surface-size` pushed to mpv.
  String? _surfaceSize;

  /// `hwdec` currently in effect: Profile 5 forces software decoding.
  String get _effectiveHwdec =>
      _dolbyVisionSoftware ? 'no' : configuration.hwdec!;

  /// Listener for updating the --wid property.
  Future<void> widListener() {
    return lock.synchronized(() async {
      final width = rect.value?.width.toInt() ?? 1;
      final height = rect.value?.height.toInt() ?? 1;
      // `0x0` means "use the ANativeWindow size"; it avoids pinning a 1x1
      // surface when the size is not known yet.
      final (surfaceWidth, surfaceHeight) =
          width <= 1 || height <= 1 ? (0, 0) : _capToDisplay(width, height);
      final surfaceSize = [surfaceWidth, surfaceHeight].join('x');
      _surfaceSize = surfaceSize;
      final androidSurfaceSizeValue = surfaceSize;
      final widValue = wid.value?.toString() ?? '0';
      // When --wid is 0, vo=null is required to avoid SIGSEGV.
      final voValue = widValue == '0' ? 'null' : effectiveVo;
      final vidValue = widValue == '0' ? 'no' : 'auto';
      // It is important to re-initialize --vo after --android-surface-size.
      await setProperty('vo', 'null');
      // `gpu-api=opengl` + `gpu-context=android` are re-applied together with
      // `vo` so a surface change (rotation / resize) cannot leave gpu-next
      // probing the Vulkan Android context, which has no MediaCodec interop.
      await setProperties(
        {
          // ORDER IS IMPORTANT.
          'android-surface-size': androidSurfaceSizeValue,
          'wid': widValue,
          'gpu-api': 'opengl',
          'gpu-context': 'android',
          'vo': voValue,
          // `hwdec` must be applied *after* the VO exists: the MediaCodec
          // zero-copy interop (`aimagereader`) is registered by the VO, and
          // setting hwdec before that makes FFmpeg fail with
          // "Both surface and native_window are NULL" and stick to software
          // decoding for the whole file.
          'hwdec': _effectiveHwdec,
          // `vid` is set *last*, after `vo` and `hwdec`, so the decoder starts
          // only once the surface + final VO are in place. `vid=no` was set in
          // `create()`; this is the single point where it flips to `auto` and
          // decoding begins from the current (keyframe) position without a
          // mid-stream VO rebuild.
          'vid': vidValue,
        },
      );
      // Instead of seeking to the start (Duration.zero), seek to the current playback position
      // without jumping the user to the start of the media.
      final currentPosition = player.state.position;
      await player.seek(currentPosition);
    });
  }

  /// Dolby Vision profile of the currently playing video track (`0` = not
  /// Dolby Vision, `5` = IPT-PQ-C2, `8` = HDR10-compatible base layer, ...).
  int? _dolbyVisionProfile;

  /// Whether Dolby Vision Profile 5 forced software decoding for this title.
  bool _dolbyVisionSoftware = false;

  /// `hwdec` / `vo` values to restore once the Profile 5 stream is replaced.
  String? _savedHwdec;
  String? _savedVo;

  /// The `--vo` currently in effect (accounts for the Dolby Vision switch).
  String get effectiveVo =>
      _dolbyVisionSoftware ? 'gpu-next' : configuration.vo!;

  /// [StreamSubscription] for listening to track changes.
  StreamSubscription<Tracks>? tracksSubscription;

  /// Queries mpv for the Dolby Vision profile of the selected video track and
  /// reconfigures decoding if needed.
  ///
  /// Android's MediaCodec HEVC decoder does not process the Dolby Vision RPU
  /// and FFmpeg's mediacodec wrapper never hands DOVI metadata to mpv, so a
  /// Profile 5 stream (IPT-PQ-C2, no HDR10-compatible base layer) hardware
  /// decoded through AImageReader comes out with wrong colors. Profile 8 has an
  /// HDR10-compatible base layer and stays on the zero-copy hardware path.
  Future<void> refreshDolbyVision() async {
    int? profile;
    try {
      final value = await platform.getProperty(
        'current-tracks/video/dolby-vision-profile',
        waitForInitialization: false,
      );
      profile = int.tryParse(value.trim());
    } catch (_) {
      profile = null;
    }
    if (profile == _dolbyVisionProfile) {
      return;
    }
    _dolbyVisionProfile = profile;
    await applyDolbyVisionProfile();
  }

  /// Toggles between the zero-copy MediaCodec hardware path and software
  /// decoding + libplacebo (which applies the Dolby Vision reshaping itself).
  ///
  /// Everything happens automatically: the app never has to inspect the file
  /// or pick a VO per title.
  Future<void> applyDolbyVisionProfile() async {
    // Only manage the platform default VOs; a caller explicitly asking for
    // e.g. `mediacodec_embed` or a custom VO keeps full control.
    final vo = configuration.vo ?? 'gpu-next';
    if (vo != 'gpu' && vo != 'gpu-next') {
      return;
    }
    final wantSoftware = _dolbyVisionProfile == 5;
    await lock.synchronized(() async {
      if (wantSoftware == _dolbyVisionSoftware) {
        return;
      }
      if (wantSoftware) {
        _savedHwdec = configuration.hwdec;
        _savedVo = effectiveVo;
        // Profile 5 needs libplacebo + FFmpeg's DOVI metadata.
        await setProperty('hwdec', 'no');
        if (effectiveVo != 'gpu-next') {
          await setProperty('vo', 'gpu-next');
        }
        debugPrint(
          'media_kit: Dolby Vision Profile 5 detected, using software decoding + libplacebo.',
        );
      } else {
        await setProperty('hwdec', _savedHwdec ?? configuration.hwdec!);
        if (effectiveVo != (_savedVo ?? 'gpu-next')) {
          await setProperty('vo', _savedVo ?? 'gpu-next');
        }
      }
      _dolbyVisionSoftware = wantSoftware;
    });
  }

  /// [StreamSubscription] for listening to video [Rect].
  StreamSubscription<VideoParams>? videoParamsSubscription;

  /// {@macro android_video_controller}
  AndroidVideoController._(
    super.player,
    super.configuration,
  ) {
    wid.addListener(widListener);
    tracksSubscription = player.stream.tracks.listen(
      (_) => refreshDolbyVision(),
    );
    videoParamsSubscription = player.stream.videoParams.listen(
      (event) async {
        // The track list may arrive before the video track is selected; the
        // first video-params event always has the final selection.
        await refreshDolbyVision();

        await lock.synchronized(() async {
          final int width;
          final int height;
          if (event.rotate == 0 || event.rotate == 180) {
            width = event.dw ?? 0;
            height = event.dh ?? 0;
          } else {
            // width & height are swapped for 90 or 270 degrees rotation.
            width = event.dh ?? 0;
            height = event.dw ?? 0;
          }

          final isZero = width == 0 || height == 0;
          final isSame = width == rect.value?.width.toInt() &&
              height == rect.value?.height.toInt();
          if (isZero || isSame) {
            return;
          }

          final handle = await player.handle;
          final (surfaceWidth, surfaceHeight) = _capToDisplay(width, height);
          final surfaceSize = '${surfaceWidth}x$surfaceHeight';
          if (_surfaceSize != surfaceSize) {
            _surfaceSize = surfaceSize;
            // The VO reads this option when it reconfigures, which happens on
            // the window resize below.
            await setProperty('android-surface-size', surfaceSize);
          }

          await _channel.invokeMethod(
            'VideoOutputManager.SetSurfaceSize',
            {
              'handle': handle.toString(),
              'width': surfaceWidth.toString(),
              'height': surfaceHeight.toString(),
            },
          );

          rect.value = Rect.fromLTWH(
            0.0,
            0.0,
            width.toDouble(),
            height.toDouble(),
          );

          if (!waitUntilFirstFrameRenderedCompleter.isCompleted) {
            waitUntilFirstFrameRenderedCompleter.complete();
          }
        });
      },
    );
  }

  /// {@macro android_video_controller}
  static Future<PlatformVideoController> create(
    Player player,
    VideoControllerConfiguration configuration,
  ) async {
    Future<String> getDefaultHwdec() async {
      // Enforce software rendering in emulators.
      bool hw = configuration.enableHardwareAcceleration;
      final bool isEmulator = await _channel.invokeMethod('Utils.IsEmulator');
      if (isEmulator) {
        hw = false;
        debugPrint('media_kit: Emulator detected.');
        debugPrint('media_kit: Enforcing S/W rendering.');
      }
      // Zero-copy MediaCodec (`mediacodec`) keeps 10-bit HDR frames on the
      // GPU through AImageReader -> GLES external texture, so HDR10/HLG tone
      // mapping stays fully on the GPU. `mediacodec-copy` is the fallback for
      // devices whose EGL cannot import the hardware buffers.
      return hw ? 'mediacodec,mediacodec-copy' : 'no';
    }

    // Update [configuration] to have default values.
    // `gpu-next` runs on libplacebo and still consumes zero-copy MediaCodec
    // frames: mpv wraps the `GL_TEXTURE_EXTERNAL_OES` texture created by the
    // AImageReader interop into a `pl_tex` (`hwdec_get_tex`), so hardware
    // decoding is preserved while HDR10/HLG get libplacebo's tone mapping.
    // Dolby Vision Profile 5 cannot carry its DOVI metadata through
    // MediaCodec; `applyDolbyVisionProfile()` switches that case to software
    // decoding automatically.
    configuration = configuration.copyWith(
      vo: configuration.vo ?? 'gpu-next',
      hwdec: configuration.hwdec ?? await getDefaultHwdec(),
    );

    // Retrieve the native handle of the [Player].
    final handle = await player.handle;
    // Return the existing [VideoController] if it's already created.
    if (_controllers.containsKey(handle)) {
      return _controllers[handle]!;
    }

    // In case no video-decoders are found, this means media_kit_libs_***_audio is being used.
    // Thus, --vid=no is required to prevent libmpv from trying to decode video (otherwise bad things may happen).
    //
    // Search for common H264 decoder to check if video support is available.
    final decoders = await queryDecoders(handle);
    if (!decoders.contains('h264')) {
      throw UnsupportedError(
        '[VideoController] is not available.'
        ' '
        'Please use media_kit_libs_***_video instead of media_kit_libs_***_audio.',
      );
    }

    // Creation:
    final controller = AndroidVideoController._(
      player,
      configuration,
    );

    // Register [_dispose] for execution upon [Player.dispose].
    player.platform?.release.add(controller._dispose);

    // Store the [VideoController] in the [_controllers].
    _controllers[handle] = controller;

    await _channel.invokeMethod(
      'VideoOutputManager.Create',
      {
        'handle': handle.toString(),
      },
    );

    await controller.setProperties(
      {
        // It is necessary to set vo=null here to avoid SIGSEGV, --wid must be assigned before vo=gpu-next is set.
        // `hwdec` is intentionally NOT set here; see `widListener()`.
        'vo': 'null',
        // `vid=no` defers video decoding until the Android surface (`--wid`)
        // is allocated and `widListener()` has switched `vo` to its final
        // value. Starting the decoder before that makes mpv tear it down and
        // rebuild it mid-GOP when `--wid` arrives, which on HEVC floods
        // "Could not find ref with POC"/"First slice in a frame missing" and
        // skips Dolby Vision RPUs.
        'vid': 'no',
        'opengl-es': 'yes',
        'gpu-api': 'opengl',
        'force-window': 'yes',
        'gpu-context': 'android',
        'sub-use-margins': 'no',
        'sub-font-provider': 'none',
        'sub-scale-with-window': 'yes',
        'hwdec-codecs': 'h264,hevc,mpeg4,mpeg2video,vp8,vp9,av1,vc1',
      },
    );

    // Return the [PlatformVideoController].
    return controller;
  }

  /// Sets the required size of the video output.
  /// This may yield substantial performance improvements if a small [width] & [height] is specified.
  ///
  /// Remember:
  /// * “Premature optimization is the root of all evil”
  /// * “With great power comes great responsibility”
  @override
  Future<void> setSize({
    int? width,
    int? height,
  }) {
    throw UnsupportedError(
      '[AndroidVideoController.setSize] is not available on Android',
    );
  }

  /// Disposes the instance. Releases allocated resources back to the system.
  Future<void> _dispose() async {
    super.dispose();
    wid.dispose();
    wid.removeListener(widListener);
    await tracksSubscription?.cancel();
    await videoParamsSubscription?.cancel();
    final handle = await player.handle;
    _controllers.remove(handle);
    await _channel.invokeMethod(
      'VideoOutputManager.Dispose',
      {
        'handle': handle.toString(),
      },
    );
  }

  /// Currently created [AndroidVideoController]s.
  static final _controllers = HashMap<int, AndroidVideoController>();

  /// [MethodChannel] for invoking platform specific native implementation.
  static final _channel =
      const MethodChannel('com.alexmercerind/media_kit_video')
        ..setMethodCallHandler(
          (MethodCall call) async {
            try {
              debugPrint(call.method.toString());
              debugPrint(call.arguments.toString());
              switch (call.method) {
                case 'VideoOutput.Resize':
                  {
                    // Notify about updated texture ID & [Rect].
                    final int handle = call.arguments['handle'];
                    final Rect rect = Rect.fromLTWH(
                      call.arguments['rect']['left'] * 1.0,
                      call.arguments['rect']['top'] * 1.0,
                      call.arguments['rect']['width'] * 1.0,
                      call.arguments['rect']['height'] * 1.0,
                    );
                    final int id = call.arguments['id'];
                    final int wid = call.arguments['wid'];
                    _controllers[handle]?.rect.value = rect;
                    _controllers[handle]?.id.value = id;
                    _controllers[handle]?.wid.value = wid;
                    break;
                  }
                case 'VideoOutput.WaitUntilFirstFrameRenderedNotify':
                  {
                    // Notify about updated texture ID & [Rect].
                    final int handle = call.arguments['handle'];
                    debugPrint(handle.toString());
                    // Notify about the first frame being rendered.
                    final completer = _controllers[handle]
                        ?.waitUntilFirstFrameRenderedCompleter;
                    if (!(completer?.isCompleted ?? true)) {
                      completer?.complete();
                    }
                    break;
                  }
                default:
                  {
                    break;
                  }
              }
            } catch (exception, stacktrace) {
              debugPrint(exception.toString());
              debugPrint(stacktrace.toString());
            }
          },
        );
}
