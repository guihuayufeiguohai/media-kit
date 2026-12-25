/// This file is a part of media_kit (https://github.com/media-kit/media-kit).
///
/// Copyright © 2021 & onwards, Hitesh Kumar Saini <saini123hitesh@gmail.com>.
/// All rights reserved.
/// Use of this source code is governed by MIT license that can be found in the LICENSE file.
import 'dart:io';
import 'dart:async';
import 'dart:collection';
import 'dart:convert';
import 'dart:math' as math;
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:synchronized/synchronized.dart';

import 'package:media_kit/media_kit.dart';

import 'package:media_kit_video/src/utils/query_decoders.dart';
import 'package:media_kit_video/src/video_controller/platform_video_controller.dart';
import 'package:media_kit_video/src/video_controller/android_video_controller/device_tier.dart';
import 'package:media_kit_video/src/video_controller/android_video_controller/real_benchmark.dart';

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
      final sw = Stopwatch()..start();
      await setProperty(entry.key, entry.value);
      final ms = sw.elapsedMilliseconds;
      if (ms >= 20) {
        debugPrint('media_kit: setProperty slow ${entry.key}=${entry.value} '
            '${ms}ms');
      }
    }
  }

  /// 减负 4K 测试开关：true 时 SurfaceView 渲染原生 4K，同时给 libplacebo
  /// 减负（关 dither、轻量 tone map、关峰值计算），验证能否逼近 mdk 的
  /// 4K 流畅度。false 时回到「渲染 cap 到屏幕分辨率」的稳定方案。
  ///
  /// 实测结论（Adreno 660）：减负后 GPU 仍 100%、fdrops 持续上涨，说明
  /// 4K 瓶颈不在 dither/tone map 算法，而是 libplacebo 的多 pass 渲染
  /// 架构 + DV reshape 在 4K 像素下的固有开销。mdk 用单 pass 自研 shader
  /// 才能 4K 流畅。故保持 cap 到屏幕分辨率的稳定方案。
  static const bool _lightweight4k = false;

  /// Caps the mpv output surface to the physical display size.
  ///
  /// media_kit used to render at the *video* size (e.g. 3840x2160 for 4K),
  /// which makes libplacebo tone map/dither/reshape four times more pixels
  /// than the screen can show. Rendering at the display size keeps the same
  /// visual result while cutting GPU cost dramatically on mobile.
  ///
  /// This applies to every output mode (texture and SurfaceView alike): the
  /// 4K Y2Y + SurfaceView path still has to run the full Dolby Vision reshape
  /// + tone mapping per pixel on the GPU, and rendering those 8.3M pixels at
  /// 24fps exceeds the Adreno 660 budget. Capping to the panel's physical
  /// width drops that to ~1.1M pixels and removes the frame-drops / slow-motion.
  (int, int) _capToDisplay(int width, int height) {
    if (width <= 1 || height <= 1) {
      return (width, height);
    }
    if (_lowEndGpu && mode.value == VideoOutputMode.surfaceView) {
      // 极低端 GPU（Mali-G31 等，1-3 核）：libplacebo 的多 pass 渲染连
      // 1080p SDR 都扛不住（实测 fdrops 每秒 +1~2），渲染分辨率再 cap 到
      // 720p，SurfaceFlinger 缩放到屏幕显示。
      const maxW = 1280.0;
      const maxH = 720.0;
      final scale = math.min(1.0, math.min(maxW / width, maxH / height));
      if (scale >= 0.999) {
        return (width, height);
      }
      return ((width * scale).round(), (height * scale).round());
    }
    if (_lightweight4k && mode.value == VideoOutputMode.surfaceView) {
      // 减负 4K 测试：SurfaceView 直出，渲染原生 4K 交给 SurfaceFlinger 缩放。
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

  /// 输出规格（渲染分辨率 / mpv `android-surface-size`）。
  ///
  /// 'auto'     跟随当前屏幕方向下的物理分辨率（默认，等同之前的行为）
  /// 'original' 视频原始分辨率（4K 视频输出 3840x2160）
  /// '2160' / '1440' / '1080' / '720' 固定输出高度，宽度按视频宽高比
  static const List<String> outputSizeModes = <String>[
    'auto',
    'original',
    '2160',
    '1440',
    '1080',
    '720',
    '540',
    '480',
  ];
  String _outputMode = 'auto';

  String get outputMode => _outputMode;

  /// SDR content (not HDR10/HLG and not Dolby Vision): tiers only affect
  /// HDR/DV. SDR follows upstream mpv-android/media_kit behaviour instead:
  /// `vo=mediacodec_embed + hwdec=mediacodec` when hardware decode can write
  /// straight to the SurfaceView, otherwise `vo=gpu` with the upstream hwdec
  /// list; output resolution follows the display/video size (no tier cap).
  bool get _isSdrContent =>
      !_sourceIsHdr && (_dolbyVisionProfile ?? 0) == 0;

  /// P3 internal: real render benchmark controller (offscreen surface, fixed
  /// SDR vo_gpu pipeline, no auto tier / embed / fps cap / downgrade).
  bool get _benchmarkMode => configuration.benchmark;
  RenderBenchConfig? get _benchConfig => configuration.renderBench;

  /// DV profile without a backward-compatible base layer (P5, P9; compat id 0):
  /// needs the DV reshape pipeline. P7/P8/P4 carry a standard HDR10/HLG/SDR
  /// base layer (compat id 1/2/4) and are treated like ordinary HDR content.
  bool get _isDvNoCompat {
    final p = _dolbyVisionProfile ?? 0;
    if (p == 0) return false;
    if (_dvCompat >= 0) return _dvCompat == 0;
    return p == 5 || p == 9;
  }

  /// Non-P5 HDR (HDR10 / HLG / P8 / P7 / P4): standard base layer, can go
  /// through embed (original picture) unless the tier gives HDR direct output.
  bool get _isNonP5Hdr => !_isSdrContent && !_isDvNoCompat;

  /// Whether the device can run an HDR direct-output tier (L0-L3). Evaluated
  /// from profile + benchmark (not the possibly downgraded current tier) so a
  /// downgrade never flips the route mid-playback.
  bool get _hdrDirectTier {
    final st = _tierState;
    if (st == null) return false;
    return hdrDirectCapable(st.profile, st.bench, highFps: _highFps);
  }

  /// P2: non-P5 HDR prefers the upstream SDR-style embed route unless the
  /// device has an HDR direct tier (L0-L3).
  bool get _preferEmbed => _isNonP5Hdr && !_hdrDirectTier;

  /// Whether `mediacodec_embed + hwdec=mediacodec` can be used right now.
  /// Manual overrides (tier / vo / hwdec / output / color), software decode
  /// and non-SurfaceView outputs keep the tier path (respect user choice).
  bool get _canEmbed =>
      _preferEmbed &&
      mode.value == VideoOutputMode.surfaceView &&
      configuration.hwdec != 'no' &&
      !_dolbyVisionSoftware &&
      _hwdecOverride == null &&
      _voOverride == null &&
      _colorOverride == null &&
      _outputMode == 'auto' &&
      _tierOverride == 'auto' &&
      (_tierState?.profile.hevcHw ?? true) &&
      (!_contentIsHevc10 ||
          (_tierState?.profile.hevc10Supports(_sourceW, _sourceH) ?? true));

  bool get _embedRoute => _canEmbed;

  /// Effective output mode: explicit user selection wins, otherwise the auto
  /// tier preset (e.g. 1440p / 1080p / 720p / 540p). SDR ignores tiers and
  /// keeps 'auto' (upstream: display/video resolution).
  String get _effectiveOutputMode {
    if (_outputMode != 'auto') return _outputMode;
    if (_isSdrContent) return 'auto';
    if (_embedRoute) return 'auto';
    if (_tierState != null) return _currentPreset.outputMode;
    return 'auto';
  }

  /// L4a-L5c on HDR-capable devices keep the BT.2020 PQ EGL surface (same as
  /// L0-L3) and only lower the target to SDR brightness. L3 -> L5a then becomes
  /// a live target ramp + resize on the same VO/EGL surface (no pause, no
  /// black, decoder stays alive). Non-HDR devices keep the 8-bit SDR surface.
  bool get _pqSdrActive {
    if (_benchmarkMode) return false;
    if (_colorOverride != null) return false;
    if (_isSdrContent) return false;
    if (_embedRoute) return false;
    final st = _tierState;
    if (st == null || !st.profile.hdrOutput) return false;
    // Only on devices where HDR direct output was actually verified by the
    // HDR benchmark (realHdr/realHdr50 non-empty). Devices with hdrOutput=true
    // but a failing/unsupported offscreen HDR path (e.g. vivo Android 10) keep
    // the 8-bit SDR surface as before.
    final b = st.bench;
    if (b.realHdr.isEmpty && b.realHdr50.isEmpty) return false;
    return _currentPreset.pqSdr;
  }

  /// 计算 mpv/渲染输出尺寸。
  (int, int) _resolveOutputSize(int width, int height) {
    if (width <= 1 || height <= 1) {
      return (width, height);
    }
    final mode = _effectiveOutputMode;
    if (mode == 'original') {
      return (width, height);
    }
    final target = int.tryParse(mode);
    if (target != null && target > 1) {
      var w = (width * target / height).round();
      if (w.isOdd) {
        w += 1; // 偶数宽度，避免 YUV 4:2:0 采样错位
      }
      return (w < 2 ? 2 : w, target);
    }
    return _capToDisplay(width, height);
  }

  /// 切换输出规格（支持播放中调用；需要时重建 VO 的 android buffer 几何）。
  Future<void> setOutputSizeMode(String mode) async {
    if (!outputSizeModes.contains(mode)) {
      return;
    }
    _outputMode = mode;
    debugPrint('media_kit: output mode=$mode');
    await _publishTierProps();
    await lock.synchronized(() async {
      final r = rect.value;
      if (r == null) {
        return;
      }
      final width = r.width.toInt();
      final height = r.height.toInt();
      if (width <= 1 || height <= 1) {
        return;
      }
      final handle = await player.handle;
      final (sw, sh) = _resolveOutputSize(width, height);
      final surfaceSize = '${sw}x$sh';
      if (_surfaceSize != surfaceSize) {
        _surfaceSize = surfaceSize;
        // 触发 mpv VOCTRL_EXTERNAL_RESIZE → android_reconfig 按新尺寸
        // 重设 ANativeWindow buffer 几何与 swapchain。
        await setProperty('android-surface-size', surfaceSize);
      }
      await _channel.invokeMethod(
        'VideoOutputManager.SetSurfaceSize',
        {
          'handle': handle.toString(),
          'width': sw.toString(),
          'height': sh.toString(),
        },
      );
    });
  }

  /// Last `android-surface-size` pushed to mpv.
  String? _surfaceSize;

  /// `hwdec` currently in effect.
  ///
  /// Dolby Vision Profile 5 prefers the Y2Y zero-copy path (`mediacodec`):
  /// the aimagereader mpv plugin samples the MediaCodec external texture with
  /// `__samplerExternal2DY2YEXT` (GL_EXT_YUV_target), so the frame stays in
  /// the 10-bit YUV domain and libplacebo applies the IPT-PQ-C2 reshaping on
  /// the GPU without a P010 copy-back. Devices without GL_EXT_YUV_target fall
  /// back to `mediacodec-copy` (P010 byte-buffer output, still hardware
  /// decoded); that path also stays as the retry when Y2Y fails to start.
  bool _yuvTargetSupported = false;

  /// Whether mpv's MediaCodec zero-copy external-texture hwdec
  /// (`aimagereader`, used by `hwdec=mediacodec`) can actually load on this
  /// device: it needs AImageReader_newWithUsage (API 28) and the
  /// AHardwareBuffer family (API 26), which Android 7.x/8.x system libraries
  /// do not export. Probed via `Utils.SupportsAImageReader`; P5 additionally
  /// needs [_yuvTargetSupported] for the Y2Y sampler.
  bool _zeroCopyHwdec = false;

  /// Set when the Y2Y zero-copy decoder failed to initialize at runtime, so
  /// subsequent reconfigurations stick to the `mediacodec-copy` fallback.
  bool _y2yFailed = false;

  /// Whether the current clip's source transfer is HDR (PQ / HLG / Dolby
  /// Vision). Like iOS (`containerFor`), only HDR clips get the HDR PQ output
  /// surface + exposure boost; SDR clips stay on the SDR output path even on
  /// an HDR tier (otherwise SDR white would be boosted/clipped).
  bool _sourceIsHdr = false;

  /// HDR direct-output brightness calibration (`--tone-mapping-exposure`,
  /// applied only when the output target is HDR PQ; SDR tiers reset it to 1).
  ///
  /// Raw HDR10 PQ at 203-nit reference white looks much dimmer than SDR on
  /// phones, while the SDR tone-mapped path matches the iOS native Dolby
  /// Vision reference screenshot almost exactly (frame mean 67.5/56.1/49.8 vs
  /// 66.1/54.6/48.1). libplacebo's HDR-target exposure boost scales linear
  /// light by E and rolls highlights back into the display peak (tone-mapping
  /// into peak/E): midtones get brighter like the iOS EDR look, colour ratios
  /// (warm balance) are preserved and highlights roll off softly instead of
  /// clipping hard (a PQ-domain gamma lift washed the warm tone out and looked
  /// harsh).
  double _hdrExposure = 7.5;
  /// HDR output highlight ceiling in nits (`--target-peak`). iOS sets this to
  /// 100 x EDR headroom (~300-400 nits, roughly the SDR white level) instead
  /// of a fixed 1000 so highlights roll off at a comfortable level instead of
  /// blasting the phone panel; keeping it near SDR white also keeps the warm
  /// midtone balance. The exposure boost above maps midtones up to this
  /// ceiling with a soft BT.2390 shoulder.
  ///
  /// 7.5 / 500 nits is calibrated against the iOS native Dolby Vision reference
  /// screenshot on Xiaomi 11: frame mean 66.8/54.7/47.4 vs iOS 66.1/54.6/48.1
  /// (SDR path 67.5/56.1/49.8), p99 181 vs 176, warm R/G 1.22 vs 1.21.
  double _hdrTargetPeak = 500.0;
  static const String _sdrExposureValue = '1.0';
  String get _hdrExposureValue => _hdrExposure.toStringAsFixed(2);
  String get _hdrPeakValue => _hdrTargetPeak.toStringAsFixed(0);

  /// Whether the GPU is too weak to run libplacebo's 4K Dolby Vision reshape
  /// + HDR tone mapping. Low-end GPUs (Mali-G31/G5x/G7x on TV boxes, Adreno
  /// 5xx/6xx) get an SDR render path so playback stays smooth with correct
  /// color instead of dropping frames or going green.
  bool _lowEndGpu = false;

  String get _effectiveHwdec {
    if (_benchmarkMode) {
      return _benchConfig!.hwdec;
    }
    if (_hwdecOverride != null) {
      return _hwdecOverride!;
    }
    if (_isSdrContent) {
      // SDR follows upstream: direct SurfaceView output via
      // vo=mediacodec_embed + hwdec=mediacodec when the hardware decoder can
      // write to the Surface; otherwise use the upstream hwdec list
      // (mediacodec,mediacodec-copy / mediacodec-copy on API<28, or 'no' when
      // hardware acceleration is disabled).
      if (_useSdrEmbedVo) return 'mediacodec';
      return configuration.hwdec!;
    }
    if (_dolbyVisionSoftware) {
      return 'no';
    }
    // L7 is the software-decode tier (GPU rendering via vo_gpu, hwdec=no).
    if (_tierState != null && _currentPreset.swDecode) {
      return 'no';
    }
    final profile = _tierState?.profile;
    // P0 gate: HEVC Main10 content beyond the probed decode capability (e.g.
    // 4K Main10 on a 1080p-only decoder, or any Main10 when the probe says the
    // decoder fails) goes straight to software decoding instead of waiting for
    // a doomed MediaCodec open to fail.
    if (profile != null &&
        _contentIsHevc10 &&
        !profile.hevc10Supports(_sourceW, _sourceH)) {
      return 'no';
    }
    // No hardware HEVC decoder at all for HEVC content (emulators, ancient SoCs).
    if (profile != null && !profile.hevcHw && _contentCodec.contains('hevc')) {
      return 'no';
    }
    // P2: non-P5 HDR -> embed (original picture, zero GPU) when available.
    if (_embedRoute) {
      return 'mediacodec';
    }
    if (_dolbyVisionProfile == 5 || _isDvNoCompat) {
      // P5 needs raw YUV for IPT decode. Both zero-copy Y2Y and copy-back are
      // candidates: Y2Y is always preferred when the device supports it (it
      // avoids the P010/NV12 copy-back). Legacy vo_gpu can also consume Y2Y
      // (its single-pass shader samples the external texture with
      // __samplerExternal2DY2YEXT), so every tier tries Y2Y first and only
      // uses copy when Y2Y is unsupported, failed at runtime, or a tier
      // explicitly forces p5Copy.
      final preset = _tierState != null ? _currentPreset : null;
      final forceCopy = preset?.p5Copy ?? false;
      if (!forceCopy &&
          _yuvTargetSupported &&
          _zeroCopyHwdec &&
          !_y2yFailed) {
        return 'mediacodec';
      }
      return 'mediacodec-copy';
    }
    if (_useSdrEmbedVo) {
      // MediaCodec renders straight into the SurfaceView (no GPU sampling,
      // no byte-buffer copy). Only valid together with vo=mediacodec_embed.
      return 'mediacodec';
    }
    return configuration.hwdec!;
  }

  /// SDR direct-surface path: MediaCodec renders straight into the
  /// SurfaceView with `vo=mediacodec_embed` + `hwdec=mediacodec` (zero copy,
  /// zero GPU work). Upstream mpv-android/media_kit use `vo=gpu + hwdec=...`
  /// when GPU processing is needed, while `mediacodec_embed + mediacodec` is
  /// the direct-Surface path (no GPU shader/OSD). SDR needs no tone mapping or
  /// IPT-PQ-C2 reshaping and is independent of tiers, so use the direct path
  /// whenever a hardware decoder is present; otherwise fall back to the
  /// upstream `vo=gpu + hwdec` path (hardware zero-copy or software decode).
  bool get _useSdrEmbedVo =>
      !_benchmarkMode &&
      (_isSdrContent) &&
      ((_tierState?.profile.surface ?? false) ||
          (_tierState?.profile.hevcHw ?? false)) &&
      _hwdecOverride == null &&
      _voOverride == null &&
      configuration.hwdec != 'no' &&
      !_dolbyVisionSoftware &&
      mode.value == VideoOutputMode.surfaceView;

  /// Listener for updating the --wid property.
  Future<void> widListener({bool pauseIfHard = false}) {
    return lock.synchronized(() async {
      final widValue = wid.value?.toString() ?? '0';
      if (widValue == '0') {
        // Surface detached (background, fullscreen route swap, rotation...).
        // Only release the VO here. Do NOT (re)apply `hwdec`: with vo=null
        // the MediaCodec hardware decoder cannot create its device and
        // `hwdec-current` briefly reports "no"/empty, which _verifyHwdec()
        // used to misread as a broken Y2Y path and then stick the whole
        // session to mediacodec-copy (P010). The next SurfaceView's
        // widListener() re-applies hwdec together with the new VO.
        await setProperty('vo', 'null');
        await setProperty('wid', '0');
        _appliedProps = null;
        _appliedHardKey = null;
        _appliedPipelineSignature = null;
        return;
      }
      final width = rect.value?.width.toInt() ?? 1;
      final height = rect.value?.height.toInt() ?? 1;
      // Before video-params arrives the video size is unknown. For explicit
      // tier output modes assume 16:9 and resolve the tier's real output size
      // (e.g. L6ba -> 1280x720), so the first VO/frames are already at the
      // tier resolution. `0x0` used to let mpv render the first frames at the
      // full panel size (e.g. 1920x1080 on the TV) until video-params set the
      // size; on low-end TVs that showed wrong colour/fps for the first
      // seconds while the progress bar stayed at 0. 'auto' keeps 0x0 (the
      // ANativeWindow size).
      int surfaceWidth;
      int surfaceHeight;
      if (width > 1 && height > 1) {
        final s = _resolveOutputSize(width, height);
        surfaceWidth = s.$1;
        surfaceHeight = s.$2;
      } else if (_effectiveOutputMode == 'auto') {
        surfaceWidth = 0;
        surfaceHeight = 0;
      } else {
        final s = _resolveOutputSize(16, 9);
        surfaceWidth = s.$1;
        surfaceHeight = s.$2;
      }
      final surfaceSize = [surfaceWidth, surfaceHeight].join('x');
      _surfaceSize = surfaceSize;
      final androidSurfaceSizeValue = surfaceSize;
      // When --wid is 0, vo=null is required to avoid SIGSEGV.
      final voValue = effectiveVo;
      final preset = _tierState != null ? _currentPreset : null;
      final bc = _benchConfig;
      final bool hdrAvailable = bc != null
          ? (bc.target == 'hdr')
          : (_tierState?.profile.hdrOutput ?? false);
      // True HDR10 direct output: only for L0-L3 (or manual colour override
      // 'hdr', or the HDR bench variant) when the device exposes EGL
      // BT.2020 PQ + an HDR display.
      final bool wantHdr = bc != null
          ? (bc.target == 'hdr')
          : (_colorOverride == 'hdr' ||
              (_colorOverride == null &&
                  (preset?.hdrOutput ?? false) &&
                  _sourceIsHdr));
      final bool hdrOut = wantHdr && hdrAvailable;
      // Explicit SDR target (gamma2.2/bt709/100) for: manual 'sdr' override,
      // SDR tier presets, or an HDR tier that fell back to SDR because the
      // device has no HDR output.
      final bool sdrTarget = bc != null
          ? !hdrOut
          : (_colorOverride == 'sdr' ||
              (_colorOverride == null && _isSdrContent) ||
              (preset != null &&
                  (preset.forceSdr || preset.hdrOutput) &&
                  !hdrOut) ||
              (wantHdr && !hdrAvailable));
      // HDR-capable device + gpu-next SDR tier (L4a-L5c): keep the PQ surface,
      // target SDR brightness. `surfacePq` decides the EGL colorspace/format.
      final bool pqSdr = bc == null && _pqSdrActive;
      final bool surfacePq = hdrOut || pqSdr;
      debugPrint('media_kit: widListener tier=${preset?.tier} hdrOut=$hdrOut '
          'pqSdr=$pqSdr presetHdr=${preset?.hdrOutput} hdrAvail=$hdrAvailable '
          'lutFast=${preset?.lutFast} colorOverride=$_colorOverride '
          'hdrExp=${hdrOut ? _hdrExposureValue : _sdrExposureValue}');
      // High-frame-rate cap for L6*/L7 (vf=fpscap=24, pass-through drop) must be in
      // place before the VO is created.
      final vfValue = _effectiveVf;
      _appliedVf = vfValue;
      // `gpu-api=opengl` + `gpu-context=android` are re-applied together with
      // `vo` so a surface change (rotation / resize) cannot leave gpu-next
      // probing the Vulkan Android context, which has no MediaCodec interop.
      //
      // All colour/target/DV options are set BEFORE `vo`: the EGL window
      // surface is created with the VO, and its colorspace (BT.2020 PQ vs
      // SDR) is fixed at creation time. Applying target-* after vo=gpu-next
      // used to render the first frames (or a whole SDR switch on a PQ
      // surface) with a mismatched target, causing the initial colour cast
      // and the strong red/oversaturated SDR picture.
      final Map<String, String> props = <String, String>{
        // ORDER IS IMPORTANT.
        'android-surface-size': androidSurfaceSizeValue,
        'wid': widValue,
        'gpu-api': 'opengl',
        'gpu-context': 'android',
        // Must be set before `vo`: both options have UPDATE_VO change flags.
        'android-colorspace': surfacePq ? 'bt2020-pq' : 'auto',
        'egl-output-format': surfacePq ? 'rgb10_a2' : 'auto',
        // Dolby Vision fast path (libplacebo): tone map DV per-channel in
        // PQ RGB instead of the IPT round trip + gamut 3DLUT. mpv only
        // applies it to PL_COLOR_SYSTEM_DOLBYVISION frames, so HDR10/HLG/
        // HDR10+/SDR rendering is untouched.
        'dovi-fast-path': (bc != null
                ? bc.doviFastPath
                : (_doviFastUserSet
                    ? (_doviFastPath == 'yes')
                    : (preset?.fastPath ?? true)))
            ? 'yes'
            : 'no',
        'dovi-fast-gamut': bc != null
            ? 'off'
            : (_doviFastUserSet ? _doviFastGamut : 'off'),
        // vo_gpu P5 LUT shader fast path (L6ba): replaces the per-channel pow()
        // chain (PQ EOTF + gamma2.2) with static 1D LUT lookups.
        'dovi-lut-fast': (bc != null ? bc.lutFast : (preset?.lutFast ?? false))
            ? 'yes'
            : 'no',
        'vf': vfValue,
      };
      if (hdrOut) {
        // PQ/BT.2020 target into the 10-bit BT.2020 PQ EGL surface: true HDR10
        // direct output. tone-mapping-exposure lifts linear light (with
        // BT.2390 highlight roll-off) so the HDR picture has the same
        // perceived brightness and warm colour balance as the SDR / iOS
        // native Dolby Vision reference.
        props['target-trc'] = 'pq';
        props['target-prim'] = 'bt.2020';
        props['target-peak'] = _hdrPeakValue;
        // BT.2390 curve is used by the HDR exposure boost (peak/E -> *E).
        props['tone-mapping'] = 'bt.2390';
        props['tone-mapping-exposure'] = _hdrExposureValue;
      } else if (pqSdr) {
        // Same PQ surface as L0-L3. Xiaomi 11 calibration at the same frame:
        // old SDR target (gamma2.2/bt709/100) mean 55.0 / std 42.9; L3 HDR
        // (pq/bt2020/500/exposure 7.5) mean 53.9 / std 47.9; PQ with 100 nits
        // + exposure 1.0 is far too dark (mean 22.8). So match the calibrated
        // HDR exposure/peak here instead of dimming to 100 nits.
        props['target-trc'] = 'pq';
        props['target-prim'] = 'bt.2020';
        props['target-peak'] = _hdrPeakValue;
        props['tone-mapping'] = 'bt.2390';
        props['tone-mapping-mode'] = 'rgb';
        props['tone-mapping-exposure'] = _hdrExposureValue;
      } else if (sdrTarget) {
        props['target-trc'] = 'gamma2.2';
        props['target-prim'] = 'bt.709';
        props['target-peak'] = '100';
        props['tone-mapping-mode'] = 'rgb';
        props['tone-mapping-exposure'] = _sdrExposureValue;
        // Legacy vo_gpu has no LUT tone-mapping path: bt.2390 evaluates a
        // chain of pow() per pixel at output resolution. Use mobius whenever
        // the effective VO is vo_gpu (SDR and low-end P5/P8 tiers), so the
        // single-pass path stays within the low-end GPU budget. gpu-next
        // keeps bt.2390.
        props['tone-mapping'] = voValue == 'gpu' ? 'mobius' : 'bt.2390';
      } else {
        props['target-trc'] = 'auto';
        props['target-prim'] = 'auto';
        props['target-peak'] = 'auto';
        props['tone-mapping-exposure'] = _sdrExposureValue;
      }
      // A tier switch that only changes dynamic options (output height, DV
      // fast path, fps cap, target) on the same VO / hwdec / surface /
      // colourspace does NOT need a `vo=null` teardown. Tearing the VO down
      // destroys the EGL surface + MediaCodec interop, black-screens until
      // the next first frame and re-seeks the decoder. Apply the diff in
      // place instead: `android-surface-size` triggers VOCTRL_EXTERNAL_RESIZE
      // (window geometry + swapchain resize) while the VO and decoder stay
      // alive, and dovi-*/target-*/vf are live options (gpu/gpu-next poll
      // their option cache every frame).
      final hardKey = '$voValue|$_effectiveHwdec|$surfacePq|$widValue';
      if (_appliedHardKey == hardKey &&
          _appliedProps != null &&
          _appliedPipelineSignature != null) {
        const hardPropKeys = <String>{
          'wid',
          'gpu-api',
          'gpu-context',
          'android-colorspace',
          'egl-output-format',
        };
        final changed = <String, String>{};
        for (final e in props.entries) {
          if (hardPropKeys.contains(e.key)) continue;
          if (e.key == 'android-surface-size') continue;
          if (_appliedProps![e.key] != e.value) changed[e.key] = e.value;
        }
        if (_appliedProps!['android-surface-size'] !=
            androidSurfaceSizeValue) {
          // Resize last so the new DV/target options are already in effect
          // for the frame drawn at the new geometry.
          changed['android-surface-size'] = androidSurfaceSizeValue;
        }
        // Same-PQ-surface HDR <-> SDR-brightness switch (L3 -> L5a / back):
        // ramp peak + exposure in steps (~300ms) so the picture dims/brightens
        // smoothly instead of jumping, then apply the remaining options and
        // resize. No pause, no black, decoder stays alive.
        final oldProps = _appliedProps!;
        final oldPeak = double.tryParse(oldProps['target-peak'] ?? '');
        final newPeak = double.tryParse(changed['target-peak'] ?? '');
        final oldExp =
            double.tryParse(oldProps['tone-mapping-exposure'] ?? '');
        final newExp =
            double.tryParse(changed['tone-mapping-exposure'] ?? '');
        if (oldProps['target-trc'] == 'pq' &&
            props['target-trc'] == 'pq' &&
            oldPeak != null &&
            newPeak != null &&
            oldExp != null &&
            newExp != null &&
            ((oldPeak - newPeak).abs() >= 1.0 ||
                (oldExp - newExp).abs() >= 0.01)) {
          const steps = 6;
          debugPrint('media_kit: soft ramp peak=$oldPeak->$newPeak '
              'exposure=$oldExp->$newExp tier=${preset?.tier}');
          for (var i = 1; i <= steps; i++) {
            final t = i / steps;
            final peak = oldPeak + (newPeak - oldPeak) * t;
            final exp = oldExp + (newExp - oldExp) * t;
            await setProperty('target-peak', peak.round().toString());
            await setProperty('tone-mapping-exposure', exp.toStringAsFixed(2));
            if (i < steps) {
              await Future<void>.delayed(const Duration(milliseconds: 50));
            }
          }
          changed.remove('target-peak');
          changed.remove('tone-mapping-exposure');
        }
        if (changed.isNotEmpty) {
          debugPrint('media_kit: soft reconfigure tier=${preset?.tier} '
              'changed=${changed.keys.join(',')}');
          await setProperties(changed);
        }
        _appliedProps = props;
        _appliedPipelineSignature = _pipelineSignature();
        return;
      }
      // Optional pause for hard switches (VO / colour surface / hwdec
      // rebuild): stop audio+video before tearing the VO down, rebuild, seek
      // back, then resume together. Soft switches return above and never
      // pause. No second SurfaceView needed.
      final hardSw = Stopwatch()..start();
      int lap() {
        final v = hardSw.elapsedMilliseconds;
        hardSw.reset();
        return v;
      }

      var pausedForHardSwitch = false;
      var tPause = 0;
      if (pauseIfHard && player.state.playing) {
        pausedForHardSwitch = true;
        debugPrint('media_kit: hard switch pause tier=${preset?.tier} '
            'pos=${player.state.position.inMilliseconds}ms');
        try {
          await player.pause();
        } catch (_) {}
        tPause = lap();
      }
      // Only re-send properties that changed since the last applied VO.
      // Options persist across `vo=null`; re-setting unchanged ones (wid,
      // gpu-api, android-colorspace, egl-output-format, dovi-*) costs
      // 200-400ms each while the VO is down on Android (measured Xiaomi 11).
      const hardPropKeys = <String>{
        'wid',
        'gpu-api',
        'gpu-context',
        'android-colorspace',
        'egl-output-format',
        'android-surface-size',
      };
      final prevProps = _appliedProps;
      final oldSurfacePq = prevProps?['android-colorspace'] == 'bt2020-pq';
      final preProps = <String, String>{};
      final hardProps = <String, String>{};
      for (final e in props.entries) {
        if (prevProps != null && prevProps[e.key] == e.value) continue;
        if (hardPropKeys.contains(e.key)) {
          hardProps[e.key] = e.value;
        } else if (oldSurfacePq == surfacePq) {
          // Same surface: dynamic options (dovi-*, target-*, vf) can be
          // applied on the paused old VO before teardown (setting them after
          // vo=null blocks 200-400ms each). When the surface changes they must
          // wait until after vo=null: changing target-trc on the old PQ
          // surface redraws the paused frame with the wrong transfer (washed
          // out frame during the pause).
          preProps[e.key] = e.value;
        } else {
          hardProps[e.key] = e.value;
        }
      }
      if (preProps.isNotEmpty) await setProperties(preProps);
      final tProps = lap();
      // It is important to re-initialize --vo after --android-surface-size.
      await setProperty('vo', 'null');
      final tVoNull = lap();
      await setProperties(hardProps);
      // Create the VO only after every colour option is in place.
      await setProperty('vo', voValue);
      final tVo = lap();
      // `hwdec` must be applied *after* the VO exists: the MediaCodec
      // zero-copy interop (`aimagereader`) is registered by the VO, and
      // setting hwdec before that makes FFmpeg fail with
      // "Both surface and native_window are NULL" and stick to software
      // decoding for the whole file.
      await setProperty('hwdec', _effectiveHwdec);
      final tHwdec = lap();
      // It is important to re-initialize --vid in-case of --vo=mediacodec_embed.
      // Not doing so causes error "Could not open codec." & video never gets rendered.
      if (voValue == 'mediacodec_embed') {
        await setProperty('vid', 'auto');
      }
      // Instead of seeking to the start (Duration.zero), seek to the current playback position
      // without jumping the user to the start of the media. On the very first
      // VO creation (right after open, position ~0) the seek is skipped: it
      // would restart the decoder that was just started and add startup time.
      final currentPosition = player.state.position;
      if (currentPosition > const Duration(milliseconds: 500)) {
        await player.seek(currentPosition);
      }
      final tSeek = lap();
      _appliedProps = props;
      _appliedHardKey = hardKey;
      _appliedPipelineSignature = _pipelineSignature();
      if (pausedForHardSwitch) {
        // Give the paused seek a moment to put its first frame on the new VO
        // before audio resumes, so sound and picture restart together.
        await Future<void>.delayed(const Duration(milliseconds: 200));
        final tWait = lap();
        try {
          await player.play();
        } catch (_) {}
        final tPlay = lap();
        debugPrint('media_kit: hard switch resume tier=${preset?.tier} '
            'timing pause=${tPause}ms voNull=${tVoNull}ms props=${tProps}ms '
            'vo=${tVo}ms hwdec=${tHwdec}ms seek=${tSeek}ms wait=${tWait}ms '
            'play=${tPlay}ms');
      }
      _verifyHwdec();
    });
  }

  /// Confirms the selected hwdec actually came up.
  ///
  /// If the Y2Y zero-copy path (`mediacodec` + aimagereader) failed to
  /// initialize, mpv silently falls back to software decoding
  /// (`hwdec-current = no`). Retry with the P010 copy-back decoder so Dolby
  /// Vision still runs in hardware.
  ///
  /// Only a verdict taken while the VO is attached to the *same* surface is
  /// meaningful: when the SurfaceView is destroyed (background / fullscreen
  /// route swap) mpv has vo=null, the MediaCodec device cannot be created and
  /// `hwdec-current` reads "no"/empty. That is not a Y2Y failure; treating it
  /// as one permanently downgraded playback to mediacodec-copy (P010).
  Future<void> _verifyHwdec() async {
    if (_benchmarkMode) return;
    if (_hwdecOverride != null ||
        _dolbyVisionProfile != 5 ||
        !_yuvTargetSupported ||
        !_zeroCopyHwdec ||
        _y2yFailed) {
      return;
    }
    final attachedWid = wid.value;
    if (attachedWid == null || attachedWid == 0) {
      return;
    }
    await Future.delayed(const Duration(seconds: 1));
    // Poll for a conclusive verdict. On slow devices the decoder can take
    // several seconds to initialize (and tier switches / VO rebuilds reset it
    // to empty), so a single sample 2s in used to misread "" as a Y2Y failure
    // and permanently fall back to mediacodec-copy.
    for (var attempt = 0; attempt < 12; attempt++) {
      if (_dolbyVisionProfile != 5 || _y2yFailed) {
        return;
      }
      // Surface went away or swapped while waiting: this attempt says nothing
      // about Y2Y support, and the next widListener() schedules a fresh check.
      if (wid.value != attachedWid) {
        return;
      }
      try {
        final vo = (await platform.getProperty(
          'vo',
          waitForInitialization: false,
        ))
            .trim();
        if (vo != 'null' && vo.isNotEmpty) {
          final current = (await platform.getProperty(
            'hwdec-current',
            waitForInitialization: false,
          ))
              .trim();
          if (wid.value != attachedWid || _dolbyVisionProfile != 5) {
            return;
          }
          if (current == 'mediacodec') {
            return; // Y2Y active
          }
          if (current == 'no' || current == 'mediacodec-copy') {
            debugPrint(
              'media_kit: Y2Y hwdec did not initialize '
              '(hwdec-current="$current"), falling back to mediacodec-copy',
            );
            _y2yFailed = true;
            await lock.synchronized(() async {
              if (wid.value != null && wid.value != 0) {
                await setProperty('hwdec', _effectiveHwdec);
              }
            });
            return;
          }
          // Empty / still switching: keep waiting for the decoder.
        }
      } catch (_) {}
      await Future.delayed(const Duration(milliseconds: 500));
    }
  }

  /// Dolby Vision profile of the currently playing video track (`0` = not
  /// Dolby Vision, `5` = IPT-PQ-C2, `8` = HDR10-compatible base layer, ...).
  int? _dolbyVisionProfile;

  /// Content is HEVC Main10 (runtime `video-codec` + `codec-profile`, or the
  /// pre-open MP4 probe). Used for the P0 decode capability gate.
  bool _contentIsHevc10 = false;

  /// Source video dimensions (video-params dw/dh) for the 4K capability check.
  int _sourceW = 0;
  int _sourceH = 0;

  /// `dv_bl_signal_compatibility_id` from the container probe (-1 = unknown).
  int _dvCompat = -1;

  /// Content codec name (lowercase, e.g. 'hevc'); empty until known.
  String _contentCodec = '';

  /// Whether Dolby Vision Profile 5 forces software decoding.
  ///
  /// Now that the library ships the `mediacodec_dovi` FFmpeg patch, Profile 5
  /// plays on the zero-copy MediaCodec hardware path by default (libplacebo
  /// does the IPT-PQ-C2 reshaping using the RPU that the patch re-attaches to
  /// hardware frames). `_dolbyVisionSoftware` is kept only as an opt-in
  /// software fallback, e.g. for a build without the RPU patch.
  bool _dolbyVisionSoftware = false;

  /// Runtime debug overrides from the test app's settings panel.
  /// null means the default automatic behaviour.
  String? _voOverride;
  String? _hwdecOverride;
  String? _colorOverride;

  /// Auto tier state (profile + benchmark + scores + per-content tiers).
  TierState? _tierState;
  String _tierOverride = 'auto';
  bool _doviFastUserSet = false;

  /// Runtime downgrade monitor.
  Timer? _tierMonitor;
  bool _tierTickBusy = false;
  int _tierBadWindows = 0;
  int _tierDowngrades = 0;
  Duration _tierLastPos = Duration.zero;
  int _tierGraceUntilMs = 0;
  double _lastFd = 0;
  double _lastVd = 0;

  String get _currentTier {
    final st = _tierState;
    if (st == null) return 'L6b';
    return st.tierForContent(
      dvProfile: _dolbyVisionProfile,
      hdr: _sourceIsHdr,
      hevc10: _contentIsHevc10,
      width: _sourceW,
      height: _sourceH,
      highFps: _highFps,
    );
  }

  TierPreset get _currentPreset => presetForTier(_currentTier);

  /// DV 快速路径模式（off/basic/soft/lut）记录在 controller 上：widListener
  /// 在进/退全屏、旋转等 surface 变化时会重新下发属性，必须沿用用户选择，
  /// 否则会被重置回默认的 basic。
  String _doviFastPath = 'yes';
  String _doviFastGamut = 'off';

  /// The `--vo` currently in effect (accounts for the Dolby Vision switch
  /// and the explicit runtime override).
  String get effectiveVo {
    if (_benchmarkMode) return _benchConfig!.vo;
    if (_voOverride != null) return _voOverride!;
    if (_isSdrContent) {
      // SDR is tier-independent and follows upstream: direct SurfaceView
      // (mediacodec_embed) when available, otherwise the upstream vo_gpu path
      // (hardware zero-copy / copy / software decode).
      if (_useSdrEmbedVo) return 'mediacodec_embed';
      return 'gpu';
    }
    if (_embedRoute) return 'mediacodec_embed';
    if (_dolbyVisionSoftware) return 'gpu-next';
    if (_tierState != null) return _currentPreset.vo;
    return configuration.vo!;
  }

  /// Whether the video is high-frame-rate (> 40fps, e.g. 59.94fps).
  ///
  /// No longer used to force `mediacodec-copy`: the pink flashes on 59.94fps
  /// P5 were caused by the mediacodec_dovi RPU pairing bug (fixed in libmpv
  /// v0.4.0), not by the Y2Y AImageReader path (copy flashed too). Kept for
  /// diagnostics only.
  bool _highFps = false;

  /// Source container fps (from `container-fps`) and the video filter string
  /// currently applied. Low-end tiers (L6*/L7) cap high-frame-rate HDR/DV
  /// sources to 24fps via `vf=fpscap=24` (mpv built-in filter that drops
  /// frames without touching pixels / zero-copy Y2Y frames; libavfilter's
  /// `fps` cannot be used here because the lavfi bridge rejects the Y2Y
  /// hardware frame format).
  double _sourceFps = 0;
  String _pixelFormatFilter = '';
  String _appliedVf = '';

  bool get _wantFpsCap =>
      !_benchmarkMode &&
      !_isSdrContent &&
      !_embedRoute &&
      _tierState != null &&
      _currentPreset.capFps &&
      _sourceFps > 30.0;

  String get _effectiveVf {
    final parts = <String>[];
    if (_pixelFormatFilter.isNotEmpty) parts.add(_pixelFormatFilter);
    // Benchmark controllers always measure raw render headroom: capFps is
    // intentionally not applied (a 24fps cap would hide spare capacity).
    if (_benchmarkMode) return parts.join(',');
    if (_wantFpsCap) parts.add('fpscap=24');
    return parts.join(',');
  }

  Future<void> _applyFpsCap() async {
    final vf = _effectiveVf;
    if (vf == _appliedVf) return;
    final attached = wid.value;
    if (attached == null || attached == 0) return;
    await lock.synchronized(() async {
      _appliedVf = vf;
      await setProperty('vf', vf);
    });
    debugPrint(
      'media_kit: fps cap vf="$vf" srcFps=$_sourceFps tier=$_currentTier',
    );
  }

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
    double fps = 0;
    try {
      final value = await platform.getProperty(
        'container-fps',
        waitForInitialization: false,
      );
      fps = double.tryParse(value.trim()) ?? 0;
    } catch (_) {
      fps = 0;
    }
    _sourceFps = fps;
    // P0/P2: content codec + profile (e.g. "hevc" / "Main 10") for the
    // HEVC Main10 gate and DV classification.
    var contentChanged = false;
    try {
      final codec = (await platform.getProperty(
        'video-codec',
        waitForInitialization: false,
      ))
          .trim()
          .toLowerCase();
      final cprof = (await platform.getProperty(
        'current-tracks/video/codec-profile',
        waitForInitialization: false,
      ))
          .trim()
          .toLowerCase();
      if (codec.isNotEmpty) {
        final dv = profile ?? _dolbyVisionProfile ?? 0;
        final hevc = codec.contains('hevc') ||
            codec.contains('h265') ||
            codec.contains('h.265');
        final is10 = hevc &&
            (cprof.contains('10') || dv == 5 || dv == 8 || dv == 7 || dv == 4);
        if (codec != _contentCodec) {
          _contentCodec = codec;
          contentChanged = true;
        }
        if (is10 != _contentIsHevc10) {
          _contentIsHevc10 = is10;
          contentChanged = true;
        }
      }
    } catch (_) {}
    if (_sourceW == 0 || _sourceH == 0) {
      // Fallback for containers the MP4 probe cannot parse (MKV/TS) or when
      // the embed VO does not expose video-params: read the track's demux size.
      try {
        final dw = int.tryParse((await platform.getProperty(
                  'current-tracks/video/demux-w',
                  waitForInitialization: false,
                ))
                    .trim()) ??
            0;
        final dh = int.tryParse((await platform.getProperty(
                  'current-tracks/video/demux-h',
                  waitForInitialization: false,
                ))
                    .trim()) ??
            0;
        if (dw > 0 && dh > 0) {
          _sourceW = dw;
          _sourceH = dh;
          contentChanged = true;
        }
      } catch (_) {}
    }
    final highFps = fps > 40.0;
    if (profile == null && _dolbyVisionProfile != null) {
      // Dolby Vision profile property not parsed yet (empty right after
      // open): keep the pre-open probe hint instead of flapping to unknown.
      if (contentChanged) _maybeRebuildForContent();
      await _applyFpsCap();
      return;
    }
    if (profile == _dolbyVisionProfile) {
      // High-frame content (>30fps) uses the high-frame tier (p5_60 / hdr_60 /
      // p8_60) and, on capped tiers, vf=fps=24.
      if (highFps != _highFps) {
        _highFps = highFps;
        contentChanged = true;
        debugPrint(
          'media_kit: source fps=$fps highFps=$highFps tier=$_currentTier',
        );
        await _publishTierProps();
      }
      if (contentChanged) _maybeRebuildForContent();
      await _applyFpsCap();
      return;
    }
    _dolbyVisionProfile = profile;
    _highFps = highFps;
    await _publishTierProps();
    await applyDolbyVisionProfile();
    await _applyFpsCap();
  }

  /// Rebuilds the VO when content metadata (codec / HEVC 10-bit / size / DV
  /// compatibility) changed the effective pipeline (e.g. the P0 gate or the
  /// P2 embed route flipped).
  void _maybeRebuildForContent() {
    if (wid.value == null || wid.value == 0) return;
    if (_pipelineSignature() != _appliedPipelineSignature) {
      _scheduleVoRebuild();
    }
  }

  /// Keeps the renderer on the zero-copy MediaCodec hardware path for Dolby
  /// Vision playback.
  ///
  /// With the `mediacodec_dovi` FFmpeg patch, Profile 5 no longer needs
  /// software decoding: the RPU is parsed in FFmpeg and attached to the
  /// hardware-frame side data, so libplacebo under `vo=gpu-next` applies the
  /// IPT-PQ-C2 reshaping with correct colours. We simply make sure we stay on
  /// `gpu-next` (which does the DV reshape) and hardware decode. Everything
  /// happens automatically: the app never has to inspect the file or pick a
  /// VO per title.
  Future<void> applyDolbyVisionProfile() async {
    // Only manage the platform default VOs; a caller explicitly asking for
    // e.g. `mediacodec_embed` or a custom VO keeps full control.
    final vo = effectiveVo;
    if (vo != 'gpu' && vo != 'gpu-next') {
      return;
    }
    // The tier can differ per content type (SDR vs P5/P8): vo, output size,
    // SDR target and hwdec (Y2Y vs copy / legacy vo_gpu) may all change when
    // the profile becomes known. Only rebuild when the effective pipeline
    // really changed (e.g. the HDR hint already configured P5 correctly);
    // otherwise this would tear down the decoder for nothing.
    if (_pipelineSignature() == _appliedPipelineSignature) {
      return;
    }
    _scheduleVoRebuild();
  }

  /// Effective render-pipeline inputs that a VO rebuild depends on. Used to
  /// skip pointless rebuilds when only metadata (DV profile / fps) was learned
  /// after playback started.
  String _pipelineSignature() {
    final preset = _tierState != null ? _currentPreset : null;
    final hdrAvailable = _tierState?.profile.hdrOutput ?? false;
    final wantHdr = _colorOverride == 'hdr' ||
        (_colorOverride == null &&
            (preset?.hdrOutput ?? false) &&
            _sourceIsHdr);
    final hdrOut = wantHdr && hdrAvailable;
    final sdrTarget = _colorOverride == 'sdr' ||
        (_colorOverride == null && _isSdrContent) ||
        (preset != null &&
            (preset.forceSdr || preset.hdrOutput) &&
            !hdrOut) ||
        (wantHdr && !hdrAvailable);
    final sdr = _isSdrContent;
    final pqSdr = _pqSdrActive;
    // Embed route (non-P5 HDR -> mediacodec_embed): tier/preset fields do not
    // affect the pipeline at all, so a tier switch (e.g. high-frame class
    // after container-fps is read) must not tear the embed VO down.
    final embed = _embedRoute;
    return [
      effectiveVo,
      _effectiveHwdec,
      embed ? 'EMBED' : (sdr ? 'SDR' : (preset?.tier ?? '')),
      (embed || sdr) ? 'auto' : (preset?.outputMode ?? ''),
      (embed || sdr) ? false : (preset?.fastPath ?? false),
      (embed || sdr) ? false : (preset?.lutFast ?? false),
      embed ? false : hdrOut,
      embed ? false : sdrTarget,
      embed ? false : pqSdr,
      embed ? '' : (_colorOverride ?? ''),
      embed ? 'auto' : _effectiveOutputMode,
      embed
          ? false
          : (_doviFastUserSet
              ? _doviFastPath
              : (sdr ? false : (preset?.fastPath ?? true))),
      embed ? 'off' : (_doviFastUserSet ? _doviFastGamut : 'off'),
      _dolbyVisionProfile == 5,
      embed ? '' : _effectiveVf,
    ].join('|');
  }

  String? _appliedPipelineSignature;

  /// Snapshot of the last hard-applied VO (props + hard key: vo / hwdec /
  /// hdrOut / sdrTarget / wid). A same-key pipeline change (tier resolution,
  /// DV fast path, fps cap) is applied in place by [widListener] instead of
  /// `vo=null` teardown, which would black-screen and restart the decoder.
  Map<String, String>? _appliedProps;
  String? _appliedHardKey;

  /// Best-effort pre-open hint from a fast container probe (main.dart):
  /// whether the file is HDR / Dolby Vision and its DV profile. Lets the
  /// first VO be created with the HDR target + P5 hwdec already, so opening a
  /// P5 / HDR file no longer tears the VO down and restarts MediaCodec once
  /// the real metadata arrives. Runtime detection stays authoritative.
  Future<void> setHdrHint(
    bool hdr,
    int dvProfile, {
    bool hevc10 = false,
    int dvCompat = -1,
    int width = 0,
    int height = 0,
  }) async {
    var changed = false;
    if (hdr != _sourceIsHdr) {
      _sourceIsHdr = hdr;
      changed = true;
    }
    if ((_dolbyVisionProfile ?? 0) != dvProfile) {
      _dolbyVisionProfile = dvProfile;
      changed = true;
    }
    if (dvCompat != _dvCompat) {
      _dvCompat = dvCompat;
      changed = true;
    }
    if (hevc10 != _contentIsHevc10) {
      _contentIsHevc10 = hevc10;
      changed = true;
    }
    if (width > 0 && width != _sourceW) {
      _sourceW = width;
      changed = true;
    }
    if (height > 0 && height != _sourceH) {
      _sourceH = height;
      changed = true;
    }
    if (changed) {
      // The pre-open hint fixes the DV profile before refreshDolbyVision() runs;
      // that function then sees profile == _dolbyVisionProfile and skips its
      // publish, leaving user-data/tier at the SDR tier from controller create.
      await _publishTierProps();
    }
    if (changed && wid.value != null && wid.value != 0) {
      await widListener();
    }
  }

  /// 测试/诊断：切到软解（hwdec=no）或恢复自动硬解。
  ///
  /// 软解走 mpv 内置的 FFmpeg `hevcdec`（原生解析并附带 DV RPU，不经过
  /// `mediacodec_dovi` 补丁、AImageReader 零拷贝和 Y2Y），用于区分 P5/P8
  /// 的颜色异常出在解码/RPU 路径还是 libplacebo 渲染侧。
  Future<void> setSoftwareDecode(bool enabled) async {
    _dolbyVisionSoftware = enabled;
    debugPrint('media_kit: setSoftwareDecode($enabled)');
    await applyDolbyVisionProfile();
  }

  // ---------------------------------------------------------------------
  // 运行时调试开关（测试 App 的设置面板）：
  //   VO:          gpu-next / gpu
  //   hwdec:       auto / no / mediacodec (Y2Y) / mediacodec-copy (P010)
  //   像素格式:     auto / nv12 / p010（通过 vf=format=... 强制转换）
  //   色彩输出:     auto / sdr（bt.709, gamma2.2, 100nits）/ hdr（pq, bt.2020, 1000nits）
  // ---------------------------------------------------------------------

  /// Switches `--vo` at runtime ('auto' restores the configuration default).
  Future<void> setVideoOutput(String vo) async {
    final next = (vo.isEmpty || vo == 'auto') ? null : vo;
    if (next == _voOverride) {
      return;
    }
    _voOverride = next;
    debugPrint('media_kit: vo override=${next ?? 'auto'}');
    await _publishTierProps();
    final attached = wid.value;
    if (attached != null && attached != 0) {
      // widListener tears down the VO, re-applies the new one on the same
      // surface and seeks back to the current position.
      await widListener();
    }
  }

  /// Switches `--hwdec` at runtime ('auto' restores the automatic selection).
  Future<void> setHwdecMode(String mode) async {
    final next = (mode.isEmpty || mode == 'auto') ? null : mode;
    _hwdecOverride = next;
    if (next == null) {
      // Let the automatic Y2Y check run again after returning to auto.
      _y2yFailed = false;
    }
    debugPrint('media_kit: hwdec mode=${next ?? 'auto'}');
    await _publishTierProps();
    final attached = wid.value;
    if (attached == null || attached == 0) {
      return;
    }
    await lock.synchronized(() async {
      await setProperty('hwdec', _effectiveHwdec);
    });
    if (next == null) {
      _verifyHwdec();
    }
  }

  /// 切换 Dolby Vision 快速路径色域方案：off/basic/soft/lut。
  /// 同时记录到 controller，widListener 重建 VO 时继续沿用该选择。
  Future<void> setDoviFastMode(String mode) async {
    final m = mode.isEmpty ? 'basic' : mode;
    _doviFastUserSet = true;
    _doviFastPath = m == 'off' ? 'no' : 'yes';
    _doviFastGamut = m == 'soft' ? 'soft' : (m == 'lut' ? 'lut' : 'off');
    debugPrint(
      'media_kit: dovi fast mode=$m '
      '(path=$_doviFastPath gamut=$_doviFastGamut)',
    );
    await lock.synchronized(() async {
      await setProperty('dovi-fast-path', _doviFastPath);
      await setProperty('dovi-fast-gamut', _doviFastGamut);
    });
  }

  /// Forces the decoded/transferred software frame format with an FFmpeg
  /// `format` video filter: 'auto' clears it, 'nv12' = 8-bit, 'p010' = 10-bit.
  /// This is a diagnostic switch: it forces a copy/convert (breaks the Y2Y
  /// zero-copy path) and reloads the video chain.
  Future<void> setPixelFormat(String mode) async {
    final m = mode.isEmpty ? 'auto' : mode;
    String vf = '';
    if (m == 'nv12') {
      vf = 'format=nv12';
    } else if (m == 'p010') {
      vf = 'format=p010le';
    }
    _pixelFormatFilter = vf;
    final effective = _effectiveVf;
    _appliedVf = effective;
    debugPrint('media_kit: pixel format=$m vf=$effective');
    await setProperty('vf', effective);
  }

  /// Overrides the target colour space of output:
  /// 'auto' = follow the active tier (HDR tiers use the BT.2020 PQ surface),
  /// 'sdr' = pinned bt.709/gamma2.2/100nits on an SDR EGL surface,
  /// 'hdr' = PQ/BT.2020/1000nits on a 10-bit BT.2020 PQ EGL surface.
  ///
  /// The EGL window surface's colorspace/format (BT.2020 PQ 10-bit vs SDR) is
  /// fixed when the VO is created, so a colour-mode change rebuilds the VO via
  /// widListener(). Only changing target-trc on the existing surface made SDR
  /// (gamma2.2/bt709) render into a PQ/BT.2020-tagged surface, which came out
  /// badly red/oversaturated.
  Future<void> setTargetColorspace(String mode) async {
    final m = mode.isEmpty ? 'auto' : mode;
    _colorOverride = m == 'auto' ? null : m;
    debugPrint('media_kit: target colorspace=$m');
    await _publishTierProps();
    if (wid.value != null && wid.value != 0) {
      await widListener();
    }
  }

  /// Detects whether the current video source is HDR via `video-params/gamma`
  /// (same signal iOS uses: pq / hlg / dolbyvision). Rebuilds the VO when the
  /// state flips so SDR clips never run through the boosted HDR path and HDR
  /// clips get the PQ surface.
  Future<void> _refreshHdrSource() async {
    String gamma = '';
    try {
      gamma = (await platform.getProperty(
        'video-params/gamma',
        waitForInitialization: false,
      ))
          .trim()
          .toLowerCase();
    } catch (_) {}
    if (gamma.isEmpty) {
      // video-params is not parsed yet: keep the current/hinted state instead
      // of flapping back to SDR and rebuilding the VO for nothing.
      return;
    }
    final hdr = gamma == 'pq' ||
        gamma == 'hlg' ||
        gamma.startsWith('dolbyvision');
    if (hdr != _sourceIsHdr) {
      _sourceIsHdr = hdr;
      debugPrint('media_kit: source gamma=$gamma hdr=$hdr');
      await _publishTierProps();
      _scheduleVoRebuild();
    }
  }

  /// 测试/调试：调整 HDR 输出曝光增益（tone-mapping-exposure），立即重建 VO 生效。
  Future<void> setHdrExposure(double value) async {
    _hdrExposure = value.clamp(1.0, 10.0);
    debugPrint('media_kit: hdr exposure=$_hdrExposure');
    if (wid.value != null && wid.value != 0) {
      await widListener();
    }
  }

  /// 测试/调试：调整 HDR 输出峰值上限（target-peak，nits）。
  Future<void> setHdrTargetPeak(double value) async {
    _hdrTargetPeak = value.clamp(100.0, 4000.0);
    debugPrint('media_kit: hdr target peak=$_hdrTargetPeak');
    if (wid.value != null && wid.value != 0) {
      await widListener();
    }
  }

  /// [StreamSubscription] for listening to video [Rect].
  StreamSubscription<VideoParams>? videoParamsSubscription;

  /// {@macro android_video_controller}
  AndroidVideoController._(
    super.player,
    super.configuration,
  ) {
    wid.addListener(widListener);
    _tierMonitor = Timer.periodic(
      const Duration(seconds: 1),
      (_) => _tierTick(),
    );
    tracksSubscription = player.stream.tracks.listen(
      (_) async {
        await refreshDolbyVision();
        await _refreshHdrSource();
      },
    );
    videoParamsSubscription = player.stream.videoParams.listen(
      (event) async {
        // The track list may arrive before the video track is selected; the
        // first video-params event always has the final selection.
        await refreshDolbyVision();
        await _refreshHdrSource();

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
          if (!isZero && (width != _sourceW || height != _sourceH)) {
            _sourceW = width;
            _sourceH = height;
            _maybeRebuildForContent();
          }
          final isSame = width == rect.value?.width.toInt() &&
              height == rect.value?.height.toInt();
          if (isZero || isSame) {
            return;
          }

          final handle = await player.handle;
          final (surfaceWidth, surfaceHeight) = _resolveOutputSize(width, height);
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

  /// Coalesces VO rebuilds requested by async content detection (HDR source,
  /// DV profile) into a single widListener() call. The tracks and video-params
  /// events both fire right after open and each used to call widListener(),
  /// so every P5/HDR start tore the VO down and restarted MediaCodec twice
  /// (visible as extra startup time and `POC` / `Both surface ... NULL` spam).
  bool _voRebuildScheduled = false;
  Timer? _voRebuildTimer;

  void _scheduleVoRebuild() {
    if (wid.value == null || wid.value == 0) {
      return;
    }
    if (_voRebuildScheduled) {
      return;
    }
    _voRebuildScheduled = true;
    _voRebuildTimer?.cancel();
    _voRebuildTimer = Timer(const Duration(milliseconds: 120), () async {
      _voRebuildScheduled = false;
      if (wid.value == null || wid.value == 0) {
        return;
      }
      await widListener();
    });
  }

  // ---------------------------------------------------------------------
  // Auto tier: profile + synthetic benchmark -> score -> per-content tier.
  // ---------------------------------------------------------------------

  /// Loads device profile + HEVC 10-bit decode probe (P0), shared with
  /// [ensureTierReady] so first-launch init and controllers agree on the
  /// cacheKey. The probe result overrides the legacy `hevcMain10` claim;
  /// `unknown` (timeout / missing asset) falls back to the legacy claim.
  Future<TierProfile> _loadProfile({bool forceProbe = false}) async {
    final prof = await loadDeviceTierProfile(forceProbe: forceProbe);
    final profMap = prof.toJson();
    profMap['lowEndGpu'] = _lowEndGpu;
    return TierProfile.fromJson(profMap);
  }

  Future<void> _initAutoTier() async {
    try {
      final prof = await _loadProfile();
      TierState? cached;
      try {
        final raw = await _channel.invokeMethod('Utils.LoadTierState') ?? '';
        cached = parseTierState('$raw');
      } catch (_) {
        cached = null;
      }
      if (cached != null && cached.cacheKey == prof.cacheKey) {
        _tierState = cached;
        _tierOverride = cached.override;
        debugPrint(
          'media_kit: tier cache hit${cached.bench.hasReal ? '' : ' (synthetic fallback)'}: '
          '${cached.summary()}',
        );
      } else {
        await _runBenchmarkInternal(profile: prof);
      }
      await _publishTierProps();
    } catch (e) {
      debugPrint('media_kit: auto tier init failed: $e');
    }
  }

  Future<void> _runBenchmarkInternal({
    TierProfile? profile,
    bool forceProbe = false,
    bool useReal = false,
  }) async {
    final prof = profile ?? await _loadProfile(forceProbe: forceProbe);
    final voAttached = wid.value != null && wid.value != 0;
    Map<String, dynamic> benchMap = <String, dynamic>{};
    if (useReal && voAttached) {
      // Creating another EGL context for the synthetic GL benchmark while the
      // live VO already owns one deadlocks on some drivers (Adreno 660 hung in
      // eglInitialize). Keep the previous synthetic numbers (L0-L3 thresholds /
      // copy bandwidth) and only re-measure the real render benchmark.
      final prev = _tierState?.bench;
      if (prev != null) {
        benchMap = prev.toJson();
        // Drop every previous real measurement so a rerun cannot keep stale
        // P5/HDR numbers when the benchmark flow decides not to re-measure a
        // family (e.g. HDR direct already passes).
        for (final k in const <String>[
          'real',
          'realHdr',
          'realHdr50',
          'realP5',
          'realP5Hdr',
          'realP5Hdr50',
          'realP5Gn',
          'realP5Gn50',
          'realHdrTried',
          'realHdr50Tried',
          'realP5Tried',
          'realP5HdrTried',
          'realP5Hdr50Tried',
          'realP5GnTried',
          'realP5Gn50Tried',
        ]) {
          benchMap.remove(k);
        }
      }
      debugPrint('media_kit: rerun keeps synthetic bench (VO attached)');
    } else {
      try {
        final benchRaw =
            await _channel.invokeMethod('Utils.BenchmarkDevice') ?? '{}';
        final parsed = jsonDecode('$benchRaw');
        if (parsed is Map) {
          benchMap = parsed.cast<String, dynamic>();
        }
      } catch (e) {
        debugPrint('media_kit: benchmark failed: $e');
      }
    }
    if (useReal && !_benchmarkMode) {
      try {
        await runAllRealBenchmarks(prof, benchMap);
      } catch (e) {
        debugPrint('media_kit: real benchmark failed: $e');
      }
    }
    final bench = TierBench.fromJson(benchMap);
    final st = buildTierState(prof, bench, override: _tierOverride);
    _tierState = st;
    debugPrint(
      'media_kit: tier bench fast=${bench.fast} full=${bench.full} '
      'real=${bench.real} '
      'nv12Up=${bench.nv12UploadFps4k} p010Up=${bench.p010UploadFps4k} '
      'err=${bench.error}',
    );
    debugPrint('media_kit: tier state: ${st.summary()}');
    await _saveTierState();
  }

  Future<void> _saveTierState() async {
    final st = _tierState;
    if (st == null) return;
    try {
      await _channel.invokeMethod('Utils.SaveTierState', {
        'state': jsonEncode(st.toJson()),
      });
    } catch (_) {}
  }

  Future<void> _publishTierProps() async {
    final st = _tierState;
    if (st == null) return;
    try {
      await setProperty(
        'user-data/tier',
        _isSdrContent ? 'SDR' : (_embedRoute ? 'EMBED' : _currentTier),
      );
    } catch (_) {}
  }

  /// Shows/hides the native SurfaceView hosting this player's output right
  /// away (without disposing the platform view). Used when closing the player
  /// page: hybrid-composition platform views sit above Flutter's UI and are
  /// not transformed by route transitions, so hiding the surface prevents the
  /// video from lingering above the previous page while the route pops.
  Future<void> setSurfaceVisible(bool visible) async {
    final h = handle;
    if (h == null) return;
    try {
      await _channel.invokeMethod('VideoOutputManager.SetSurfaceVisible', {
        'handle': h.toString(),
        'visible': visible,
      });
    } catch (_) {}
  }

  /// Returns current tier info as JSON for the test app settings panel.
  Future<String> getTierInfoJson() async {
    final st = _tierState;
    if (st == null) {
      return jsonEncode(<String, dynamic>{'ready': false});
    }
    final preset = _currentPreset;
    final sdr = _isSdrContent;
    final embed = _embedRoute;
    return jsonEncode(<String, dynamic>{
      'ready': true,
      'tier': sdr ? 'SDR' : (embed ? 'EMBED' : _currentTier),
      'route': sdr ? 'sdr' : (embed ? 'embed' : 'tier'),
      'summary': st.summary(),
      'tiers': st.tiers,
      'override': st.override,
      'bench': st.bench.toJson(),
      'profile': st.profile.toJson(),
      'preset': <String, dynamic>{
        'vo': sdr ? effectiveVo : (embed ? 'mediacodec_embed' : preset.vo),
        'output': _effectiveOutputMode,
        'fastPath': sdr ? false : preset.fastPath,
        'forceSdr': sdr ? true : preset.forceSdr,
        'p5Copy': preset.p5Copy,
        'hdrOutput': sdr ? false : preset.hdrOutput,
        'lutFast': sdr ? false : preset.lutFast,
        'swDecode': sdr ? false : preset.swDecode,
        'capFps': sdr ? false : preset.capFps,
        'pqSdr': sdr ? false : preset.pqSdr,
      },
      'vf': _effectiveVf,
      'hwdec': _effectiveHwdec,
      'vo': effectiveVo,
      'zeroCopy': _zeroCopyHwdec,
    });
  }

  /// Manual tier override ('auto' restores automatic selection).
  Future<void> setTierOverride(String tier) async {
    final next = normalizeTierOverride(tier);
    _tierOverride = next;
    final st = _tierState;
    if (st != null) {
      _tierState = st.copyWith(override: next);
      await _saveTierState();
      await _publishTierProps();
      debugPrint('media_kit: tier override=$next -> ${_currentTier}');
      // Tiers only affect HDR/DV; SDR playback ignores tier changes.
      if (!_isSdrContent && wid.value != null && wid.value != 0) {
        await widListener(pauseIfHard: true);
      }
    }
  }

  /// Re-runs the device benchmark and recomputes all tiers.
  Future<void> rerunBenchmark() async {
    resetRealRenderBenchmarkCancel();
    await _runBenchmarkInternal(forceProbe: true, useReal: true);
    await _publishTierProps();
    // Tiers only affect HDR/DV; SDR playback ignores tier changes.
    if (!_isSdrContent && wid.value != null && wid.value != 0) {
      await widListener(pauseIfHard: true);
    }
  }

  Future<void> _tierTick() async {
    if (_tierTickBusy) return;
    if (_benchmarkMode) return;
    // Tiers only affect HDR/DV: SDR follows upstream and never downgrades.
    if (_isSdrContent) return;
    // Non-P5 HDR routed to embed has no tier to downgrade.
    if (_embedRoute) return;
    final st = _tierState;
    if (st == null || st.override != 'auto' || _tierDowngrades >= 6) return;
    if (wid.value == null || wid.value == 0) return;
    if (!player.state.playing) {
      _tierBadWindows = 0;
      return;
    }
    final nowMs = DateTime.now().millisecondsSinceEpoch;
    final pos = player.state.position;
    final jump = (pos - _tierLastPos).inMilliseconds.abs() > 2500;
    _tierLastPos = pos;
    if (jump || _tierGraceUntilMs == 0) {
      // Ignore the first 2 seconds after start/seek: startup drops and seek
      // reconfiguration are not real playback stalls.
      _tierGraceUntilMs = nowMs + 2000;
      _tierBadWindows = 0;
      _lastFd = 0;
      _lastVd = 0;
      return;
    }
    if (nowMs < _tierGraceUntilMs) return;
    _tierTickBusy = true;
    try {
      final fd = double.tryParse((await platform.getProperty(
        'frame-drop-count',
        waitForInitialization: false,
      ))
              .trim()) ??
          0;
      final vfps = double.tryParse((await platform.getProperty(
        'estimated-vf-fps',
        waitForInitialization: false,
      ))
              .trim()) ??
          0;
      final cfps = double.tryParse((await platform.getProperty(
        'container-fps',
        waitForInitialization: false,
      ))
              .trim()) ??
          0;
      final vd = double.tryParse((await platform.getProperty(
        'decoder-frame-drop-count',
        waitForInitialization: false,
      ))
              .trim()) ??
          0;
      final dFd = _lastFd > 0 ? fd - _lastFd : 0.0;
      final dVd = _lastVd > 0 ? vd - _lastVd : 0.0;
      _lastFd = fd;
      _lastVd = vd;
      // L6*/L7 intentionally cap high-frame-rate HDR/DV to 24fps; compare
      // vfps against the capped target instead of the source container fps.
      final targetFps = _wantFpsCap ? math.min(cfps, 24.0) : cfps;
      final slow = cfps > 1 && vfps > 0 && vfps < targetFps * 0.9;
      final bad = dFd >= 2 || dVd >= 2 || slow;
      if (bad) {
        _tierBadWindows++;
      } else {
        _tierBadWindows = 0;
      }
      if (_tierBadWindows >= 3) {
        _tierBadWindows = 0;
        await _downgradeTier();
      }
    } catch (_) {
    } finally {
      _tierTickBusy = false;
    }
  }

  Future<void> _downgradeTier() async {
    if (_isSdrContent || _embedRoute) return;
    final st = _tierState;
    if (st == null) return;
    final dv = _dolbyVisionProfile;
    final high = _highFps;
    // P1: HDR10/HLG use their own `hdr` key (no longer shared with sdr);
    // P5/P8 keep their own keys. `sdr` downgrades no longer touch hdr/p8.
    // High-frame content (>30fps) downgrades only its high-frame tier
    // (p5_60 / p8_60 / hdr_60) so the low-frame tier stays intact.
    final key = (dv == 5 || _isDvNoCompat)
        ? (high ? 'p5_60' : 'p5_30')
        : (dv == 8
            ? (high ? 'p8_60' : 'p8')
            : (_sourceIsHdr ? (high ? 'hdr_60' : 'hdr') : 'sdr'));
    final cur = st.tiers[key] ?? st.tiers['sdr'] ?? 'L7';
    final next = nextLowerTier(cur);
    if (next == cur) return;
    final tiers = Map<String, String>.from(st.tiers);
    tiers[key] = next;
    _tierState = st.copyWith(tiers: tiers);
    _tierDowngrades++;
    debugPrint(
      'media_kit: tier downgrade $key $cur -> $next '
      '(fd=$_lastFd vd=$_lastVd)',
    );
    await _saveTierState();
    await _publishTierProps();
    _tierGraceUntilMs = DateTime.now().millisecondsSinceEpoch + 2500;
    _lastFd = 0;
    _lastVd = 0;
    if (wid.value != null && wid.value != 0) {
      await widListener(pauseIfHard: true);
    }
  }

  /// {@macro android_video_controller}
  static Future<PlatformVideoController> create(
    Player player,
    VideoControllerConfiguration configuration,
  ) async {
    bool supportsAImageReader = false;
    try {
      supportsAImageReader =
          await _channel.invokeMethod('Utils.SupportsAImageReader') ?? false;
    } catch (_) {
      supportsAImageReader = false;
    }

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
      //
      // Android 7.x/8.x (API < 28) cannot load the aimagereader hwdec at all,
      // so skip the doomed `mediacodec` attempt and go straight to
      // `mediacodec-copy` (hardware decoder, byte-buffer output).
      if (!hw) return 'no';
      return supportsAImageReader
          ? 'mediacodec,mediacodec-copy'
          : 'mediacodec-copy';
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
    controller.handle = handle;
    // Android uses a SurfaceView platform view by default: mpv renders into
    // an independent SurfaceView layer, so Flutter's raster thread no longer
    // composites the video frames (required for smooth 4K output).
    controller.mode.value = VideoOutputMode.surfaceView;

    // Probe GL_EXT_YUV_target once per controller: it decides whether Dolby
    // Vision Profile 5 can use the Y2Y zero-copy external sampler.
    try {
      controller._yuvTargetSupported =
          await _channel.invokeMethod('Utils.SupportsYuvTarget') ?? false;
    } catch (_) {
      controller._yuvTargetSupported = false;
    }
    // aimagereader only needs API >= 28 (AImageReader_newWithUsage); the
    // Y2Y sampler (GL_EXT_YUV_target) is an extra requirement for P5 only.
    controller._zeroCopyHwdec = supportsAImageReader;
    debugPrint(
      'media_kit: zero-copy MediaCodec hwdec (AImageReader, API>=28): '
      '${controller._zeroCopyHwdec} (gles=${controller._yuvTargetSupported})',
    );
    // Probe the GPU model to tier low-end devices into the SDR render path.
    try {
      final renderer =
          await _channel.invokeMethod('Utils.GetGlRenderer') ?? '';
      controller._lowEndGpu = isLowEndGpuRenderer('$renderer');
    } catch (_) {
      controller._lowEndGpu = false;
    }
    debugPrint(
      'media_kit: GL_EXT_YUV_target support: '
      '${controller._yuvTargetSupported}',
    );
    debugPrint('media_kit: low-end GPU: ${controller._lowEndGpu}');

    // Auto tier: load cached profile/benchmark or run it once, then pick
    // per-content tiers (SDR / HDR / P8 / P5). Benchmark controllers (P3) run
    // a fixed pipeline and never touch the tier state.
    if (!configuration.benchmark) {
      await controller._initAutoTier();
    }

    // Register [_dispose] for execution upon [Player.dispose].
    player.platform?.release.add(controller._dispose);

    // Store the [VideoController] in the [_controllers].
    _controllers[handle] = controller;

    if (configuration.benchmark) {
      await _channel.invokeMethod(
        'VideoOutputManager.CreateOffscreen',
        {
          'handle': handle.toString(),
          'width': '1280',
          'height': '720',
        },
      );
    } else {
      await _channel.invokeMethod(
        'VideoOutputManager.Create',
        {
          'handle': handle.toString(),
        },
      );
    }

    await controller.setProperties(
      {
        // It is necessary to set vo=null here to avoid SIGSEGV, --wid must be assigned before vo=gpu-next is set.
        // `hwdec` is intentionally NOT set here; see `widListener()`.
        // 把 Y2Y 能力检测结果写进 mpv 属性，这样会出现在导出的日志里（Set property 行）。
        'user-data/y2y-support': controller._yuvTargetSupported ? '1' : '0',
        'user-data/low-end-gpu': controller._lowEndGpu ? '1' : '0',
        'user-data/tier':
            controller._isSdrContent ? 'SDR' : controller._currentTier,
        'vo': 'null',
        'vid': 'auto',
        'opengl-es': 'yes',
        'gpu-api': 'opengl',
        // Keep frame pacing in libplacebo's hands. We do NOT override
        // display-fps or force motion interpolation: the output size is capped
        // to the panel's physical width (_capToDisplay), so the GPU has plenty
        // of headroom and the default A/V sync stays smooth. Forcing a 120Hz
        // cadence on 4K rendering either dropped frames or degraded into a
        // slow-motion artifact.
        'force-window': 'yes',
        'gpu-context': 'android',
        'sub-use-margins': 'no',
        'sub-font-provider': 'none',
        'sub-scale-with-window': 'yes',
        'hwdec-codecs': 'h264,hevc,mpeg4,mpeg2video,vp8,vp9,av1,vc1',
        // --- libplacebo 减负（逼近 mdk 的 4K 渲染效率） ---
        // 关抖动：省 GPU，暗部可能轻微色带。
        'dither': 'no',
        // 轻量 tone mapping：Hable 比默认 BT.2390 简单得多。
        'tone-mapping': 'hable',
        // 不动态计算 HDR 峰值：省一趟分析 pass。
        'hdr-compute-peak': 'no',
        // 关闭去带（默认本来就关闭，这里显式声明避免被 profile 打开）。
        'deband': 'no',
        // 双线性缩放：远轻于默认的 ewa_lanczos。
        'scale': 'bilinear',
        'cscale': 'bilinear',
        'dscale': 'bilinear',
        'correct-downscaling': 'no',
        'linear-downscaling': 'yes',
        'sigmoid-upscaling': 'no',
        // 低端 GPU：强制输出 SDR，libplacebo 只做 DV reshape + 简单 tone map
        // 到 SDR，跳过昂贵的 HDR 处理，保证流畅且颜色正确。
        if (controller._lowEndGpu) ...{
          'target-trc': 'gamma2.2',
          'target-prim': 'bt.709',
          'target-peak': '100',
          'tone-mapping-mode': 'rgb',
        },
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
    _tierMonitor?.cancel();
    _voRebuildTimer?.cancel();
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
                    // SurfaceView mode (id == -1) reports the SurfaceView's
                    // own pixel size here (e.g. the full-screen provisional
                    // surface); the layout rect must be the video's real
                    // size, which comes from video-params. Letting the
                    // provisional size overwrite rect laid the video out as
                    // a portrait full-screen surface and stretched the first
                    // frames until video-params snapped it back.
                    if (id >= 0) {
                      _controllers[handle]?.rect.value = rect;
                    }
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
