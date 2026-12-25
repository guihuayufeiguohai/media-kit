import 'dart:async';
import 'dart:convert';
import 'dart:math' as math;

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:media_kit/media_kit.dart';

import 'package:media_kit_video/src/video_controller/android_video_controller/device_tier.dart';
import 'package:media_kit_video/src/video_controller/android_video_controller/real.dart';
import 'package:media_kit_video/src/video_controller/platform_video_controller.dart';
import 'package:media_kit_video/src/video_controller/video_controller.dart';

/// P3: real render benchmark + first-launch background tier initialization.
///
/// The synthetic GL benchmark overestimates low-end GPUs by 4-10x, so this
/// renders the *real* mpv pipeline into an offscreen ImageReader surface and
/// measures sustainable fps from playback position + frame-drop counters.
/// Tier selection is driven purely by these per-pipeline measurements (no GPU
/// allow/deny list, no weighted composite score):
///
///  - `hdr`: gpu-next + true HDR direct output (pq/bt2020/500, rgb10_a2),
///    HDR10 2160p clips (30fps and 50fps), 1440 (and 2160 on 4K panels)
///    -> L0-L3 candidate (`realHdr` / `realHdr50`).
///  - `p5hdr`: P5 clips (720p30 / 720p50, RPU injected) on the HDR direct
///    candidate tiers, stepped down within L0-L3 until one sustains
///    26fps / 48fps -> `realP5Hdr` / `realP5Hdr50` (verified HDR direct P5).
///  - `p5gn`: P5 clips on gpu-next + SDR target tiers (L4a-L5c): the fast DV
///    path is measured at 1440 -> 1080 -> 720 (stops at the first resolution
///    that passes 26fps / 48fps), then the full DV pipeline is measured at
///    that resolution -> `realP5Gn` / `realP5Gn50` keyed by tier id.
///  - `p5gpu`: P5 clip on the vo_gpu fallback pipeline (Y2Y + IPT-C2 + LUT +
///    mobius, no HDR target) at 1080 -> 720 -> 540 -> 480 (stops at the first
///    height sustaining the 24fps capFps target) -> `realP5` keyed by height,
///    driving L6a-L6d.
///
/// All reuse `VideoControllerConfiguration.renderBench` (benchmark controller:
/// offscreen output, no auto-tier / embed / fpscap / downgrade).
const MethodChannel _benchChannel =
    MethodChannel('com.alexmercerind/media_kit_video');

bool _realBenchCancelled = false;
bool _tierInitRunning = false;

/// Aborts an in-flight real benchmark (e.g. the user opened a video first so
/// the benchmark does not fight playback for MediaCodec/VO resources).
void cancelRealRenderBenchmark() {
  _realBenchCancelled = true;
}

/// Clears a previous cancellation before starting a new benchmark run.
void resetRealRenderBenchmarkCancel() {
  _realBenchCancelled = false;
}

/// Device profile + P0 HEVC 10-bit decode probe, shared by [ensureTierReady]
/// and `AndroidVideoController._loadProfile` so both produce the same
/// `cacheKey` (tl=13|real=4).
Future<TierProfile> loadDeviceTierProfile({bool forceProbe = false}) async {
  String profRaw = '{}';
  try {
    profRaw = await _benchChannel.invokeMethod('Utils.DeviceProfile') ?? '{}';
  } catch (_) {}
  final profMap = (jsonDecode('$profRaw') as Map).cast<String, dynamic>();
  try {
    final renderer =
        await _benchChannel.invokeMethod('Utils.GetGlRenderer') ?? '';
    profMap['lowEndGpu'] = isLowEndGpuRenderer('$renderer');
  } catch (_) {
    profMap['lowEndGpu'] = false;
  }
  final legacy = profMap['hevcMain10'] == true;
  try {
    final prRaw = await _benchChannel
            .invokeMethod('Utils.ProbeHevc10', {'force': forceProbe}) ??
        '{}';
    final pr = (jsonDecode('$prRaw') as Map).cast<String, dynamic>();
    final state = '${pr['state'] ?? 'unknown'}';
    final k4 = '${pr['k4'] ?? 'unknown'}';
    bool p1080 = pr['p1080'] == true;
    bool p4k = pr['p4k'] == true;
    if (state == 'unknown') {
      p1080 = legacy;
      p4k = legacy;
    } else if (k4 == 'unknown') {
      p4k = legacy;
    }
    profMap['hevc10_1080'] = p1080;
    profMap['hevc10_4k'] = p4k;
    profMap['hevc10State'] = state;
    profMap['hevc10Dec'] = '${pr['dec'] ?? ''}';
    debugPrint(
      'media_kit: hevc10 probe state=$state k4=$k4 p1080=$p1080 p4k=$p4k '
      'legacy=$legacy dec=${pr['dec']} ms=${pr['ms']}',
    );
  } catch (e) {
    profMap['hevc10_1080'] = legacy;
    profMap['hevc10_4k'] = legacy;
    profMap['hevc10State'] = 'unknown';
    debugPrint('media_kit: hevc10 probe failed: $e');
  }
  return TierProfile.fromJson(profMap);
}

Future<double> _propNum(AndroidVideoController plat, String name) async {
  try {
    return double.tryParse(
          (await plat.platform.getProperty(name, waitForInitialization: false))
              .trim(),
        ) ??
        0;
  } catch (_) {
    return 0;
  }
}

/// Waits until the VO has been rebuilt on the new offscreen surface.
Future<void> _waitVoReady(
  AndroidVideoController plat,
  int? oldWid,
  int timeoutMs,
) async {
  final sw = Stopwatch()..start();
  while (sw.elapsedMilliseconds < timeoutMs) {
    final w = plat.wid.value;
    if (w != null && w != 0 && w != oldWid) break;
    await Future<void>.delayed(const Duration(milliseconds: 50));
  }
  // widListener sets vo=null first, then re-creates it; wait for it back.
  await Future<void>.delayed(const Duration(milliseconds: 200));
  while (sw.elapsedMilliseconds < timeoutMs) {
    try {
      final vo = (await plat.platform.getProperty('vo',
              waitForInitialization: false))
          .trim();
      if (vo.isNotEmpty && vo != 'null') {
        await Future<void>.delayed(const Duration(milliseconds: 300));
        return;
      }
    } catch (_) {}
    await Future<void>.delayed(const Duration(milliseconds: 80));
  }
}

(int, int) _sizeForMode(String mode) {
  switch (mode) {
    case '480':
      return (854, 480);
    case '540':
      return (960, 540);
    case '720':
      return (1280, 720);
    case '1080':
      return (1920, 1080);
    case '1440':
      return (2560, 1440);
    case '2160':
      return (3840, 2160);
    default:
      return (1280, 720);
  }
}

String _benchHwdec(TierProfile prof) =>
    (prof.sdkInt >= 28 && prof.yuvTarget)
        ? 'mediacodec,mediacodec-copy'
        : 'mediacodec-copy';

class _BenchSpec {
  final String asset;
  final RenderBenchConfig config;
  final List<String> modes;
  final Duration warmup;
  final Duration measure;
  // When > 0: stop measuring further modes as soon as a mode reaches this
  // fps (modes are ordered from the most expensive resolution to the least).
  final double stopNeed;
  const _BenchSpec({
    required this.asset,
    required this.config,
    required this.modes,
    required this.warmup,
    required this.measure,
    this.stopNeed = 0,
  });
}

/// One measurement window. Uses mpv's `time-pos` (double seconds) instead of
/// the stream-backed `player.state.position` (~100-200ms update jitter), and
/// treats a zero-drop window as "full source frame rate": with a 60fps clip
/// a renderer faster than 60fps and one at exactly 60fps are indistinguishable,
/// but a single noisy sample used to report 57fps for a perfect 60fps run.
Future<Map<String, dynamic>> _measureWindow(
  AndroidVideoController plat,
  Duration window,
  double cfps,
) async {
  final fd0 = await _propNum(plat, 'frame-drop-count');
  final dd0 = await _propNum(plat, 'decoder-frame-drop-count');
  final pos0 = await _propNum(plat, 'time-pos');
  final wall0 = DateTime.now();
  await Future<void>.delayed(window);
  final wall1 = DateTime.now();
  final pos1 = await _propNum(plat, 'time-pos');
  final fd1 = await _propNum(plat, 'frame-drop-count');
  final dd1 = await _propNum(plat, 'decoder-frame-drop-count');
  final wall = wall1.difference(wall0).inMicroseconds / 1e6;
  final posD = pos1 - pos0;
  final drops = (fd1 - fd0) + (dd1 - dd0);
  double fps = 0;
  String kind = 'fail';
  if (cfps > 0 && wall > 0.3 && posD > 0) {
    if (drops <= 0.5 && posD >= wall * 0.85) {
      fps = cfps;
      kind = 'full';
    } else {
      var v = cfps * (posD / wall) - drops / wall;
      if (v < 0) v = 0;
      if (v > cfps) v = cfps;
      fps = v;
      kind = 'eff';
    }
  }
  return <String, dynamic>{
    'fps': double.parse(fps.toStringAsFixed(1)),
    'kind': kind,
    'wall': double.parse(wall.toStringAsFixed(2)),
    'pos': double.parse(posD.toStringAsFixed(2)),
    'drops': drops,
    'fd': fd1 - fd0,
    'dd': dd1 - dd0,
  };
}

Future<Map<String, dynamic>> _runBenchSpec(_BenchSpec spec) async {
  final out = <String, dynamic>{
    'fps': <String, double>{},
    'detail': <String, dynamic>{},
  };
  if (_realBenchCancelled) {
    out['cancelled'] = true;
    return out;
  }
  String clip = '';
  try {
    clip = '${await _benchChannel.invokeMethod(
      'Utils.BenchmarkClip',
      {'asset': spec.asset},
    ) ?? ''}';
  } catch (e) {
    out['error'] = 'clip: $e';
    return out;
  }
  if (clip.isEmpty) {
    out['error'] = 'no clip ${spec.asset}';
    return out;
  }
  final player = Player(
    configuration: const PlayerConfiguration(logLevel: MPVLogLevel.error),
  );
  try {
    final controller = VideoController(
      player,
      configuration: VideoControllerConfiguration(renderBench: spec.config),
    );
    // VideoController.create() waits for the next Flutter frame; when no
    // widget is rebuilding (rerun from an idle page) no frame would be
    // scheduled and the future would never complete.
    WidgetsBinding.instance.scheduleFrame();
    final plat = (await controller.platform.future) as AndroidVideoController;
    final handle = '${await player.handle}';
    await player.open(Media(clip), play: true);
    final sw0 = Stopwatch()..start();
    while (plat.rect.value == null && sw0.elapsedMilliseconds < 5000) {
      await Future<void>.delayed(const Duration(milliseconds: 50));
    }
    final fps = <String, double>{};
    final detail = <String, dynamic>{};
    for (final mode in spec.modes) {
      if (_realBenchCancelled) {
        out['cancelled'] = true;
        break;
      }
      final (w, h) = _sizeForMode(mode);
      await plat.setOutputSizeMode(mode);
      final oldWid = plat.wid.value;
      try {
        await _benchChannel
            .invokeMethod('VideoOutputManager.SetOffscreenSize', {
          'handle': handle,
          'width': w,
          'height': h,
        });
      } catch (e) {
        detail['$mode.err'] = '$e';
      }
      await _waitVoReady(plat, oldWid, 7000);
      if (_realBenchCancelled) {
        out['cancelled'] = true;
        break;
      }
      await player.seek(Duration.zero);
      await player.play();
      // Warmup by mpv time-pos so decoder init / VO rebuild are excluded.
      final wsw = Stopwatch()..start();
      final warmSec = spec.warmup.inMilliseconds / 1000.0;
      while (wsw.elapsedMilliseconds < spec.warmup.inMilliseconds + 3500) {
        if (_realBenchCancelled) break;
        final tp = await _propNum(plat, 'time-pos');
        if (tp >= warmSec) break;
        await Future<void>.delayed(const Duration(milliseconds: 80));
      }
      if (_realBenchCancelled) {
        out['cancelled'] = true;
        break;
      }
      final cfps = double.tryParse(
            (await plat.platform.getProperty('container-fps',
                    waitForInitialization: false))
                .trim(),
          ) ??
          0;
      final m1 = await _measureWindow(plat, spec.measure, cfps);
      final f1 = (m1['fps'] as num?)?.toDouble() ?? 0;
      var fpsVal = f1;
      final modeDetail = Map<String, dynamic>.from(m1);
      if (m1['kind'] != 'full') {
        if (_realBenchCancelled) {
          out['cancelled'] = true;
          break;
        }
        // Dropped frames: sample a second window and keep the lower valid
        // rate (sampling noise only matters when frames are being dropped).
        final m2 =
            await _measureWindow(plat, const Duration(milliseconds: 900), cfps);
        final f2 = (m2['fps'] as num?)?.toDouble() ?? 0;
        final vals = <double>[if (f1 > 0) f1, if (f2 > 0) f2];
        fpsVal = vals.isEmpty ? 0 : vals.reduce(math.min);
        modeDetail['w2'] = m2;
      }
      double? f;
      if (fpsVal > 0) {
        f = double.parse(fpsVal.toStringAsFixed(1));
        fps[mode] = f;
      }
      String osd = '';
      try {
        osd = (await plat.platform
                .getProperty('osd-dimensions', waitForInitialization: false))
            .trim();
      } catch (_) {}
      modeDetail.addAll(<String, dynamic>{
        'fps': f,
        'cfps': cfps,
        'osd': osd,
        'out': '${w}x$h',
      });
      detail[mode] = modeDetail;
      debugPrint(
        'media_kit: bench(${spec.config.kind}) $mode -> fps=$f detail=$modeDetail',
      );
      if (spec.stopNeed > 0 && fpsVal >= spec.stopNeed) break;
    }
    out['fps'] = fps;
    out['detail'] = detail;
  } catch (e) {
    out['error'] = '$e';
    debugPrint('media_kit: bench(${spec.config.kind}) failed: $e');
  } finally {
    try {
      await player.dispose();
    } catch (_) {}
  }
  return out;
}

/// Legacy SDR real render benchmark (vo_gpu + mobius + SDR target, 720p60
/// clip). Kept for manual diagnostics; tier selection now uses the P5
/// per-pipeline benchmarks below.
Future<Map<String, dynamic>> runRealRenderBenchmark({
  String hwdec = 'mediacodec,mediacodec-copy',
  Duration warmup = const Duration(milliseconds: 1000),
  Duration measure = const Duration(milliseconds: 1200),
}) {
  return _runBenchSpec(_BenchSpec(
    asset: 'bench_720p.mp4',
    config: RenderBenchConfig(
      kind: 'sdr',
      vo: 'gpu',
      target: 'sdr',
      hwdec: hwdec,
    ),
    modes: const <String>['720', '1080', '1440'],
    warmup: warmup,
    measure: measure,
  ));
}

/// HDR10 real render benchmark: gpu-next + true HDR direct output
/// (pq/bt2020/500, rgb10_a2) with the bundled HDR10 2160p clip.
/// Measures 1440p, plus 2160p on 4K screens.
///
/// [highFrame] uses the 50fps clip (bench_hdr10_2160p_50.mp4) for the
/// >30fps content class; the pipeline is identical, only the source frame
/// rate (and therefore the measurable fps ceiling) differs.
Future<Map<String, dynamic>> runHdrRenderBenchmark(
  TierProfile prof, {
  bool highFrame = false,
  Duration warmup = const Duration(milliseconds: 900),
  Duration measure = const Duration(milliseconds: 1200),
}) {
  final out = <String, dynamic>{
    'fps': <String, double>{},
    'detail': <String, dynamic>{},
  };
  if (!(prof.hdrOutput && prof.yuvTarget && prof.hevc10_1080)) {
    return Future<Map<String, dynamic>>.value(out);
  }
  final minSide = prof.screenW < prof.screenH ? prof.screenW : prof.screenH;
  final modes = <String>['1440', if (minSide >= 2160) '2160'];
  return _runBenchSpec(_BenchSpec(
    asset: highFrame ? 'bench_hdr10_2160p_50.mp4' : 'bench_hdr10_2160p.mp4',
    config: RenderBenchConfig(
      kind: highFrame ? 'hdr50' : 'hdr',
      vo: 'gpu-next',
      target: 'hdr',
      doviFastPath: false,
      lutFast: false,
      hwdec: _benchHwdec(prof),
    ),
    modes: modes,
    warmup: warmup,
    measure: measure,
  ));
}

/// P5 benchmark on gpu-next true-HDR direct-output tiers (L0-L3): starts at
/// [startTier] (the HDR10-bench candidate) and steps down within L0-L3 until
/// the P5 clip sustains 26fps (30fps clip) / 48fps (50fps clip).
/// Returns `{'fps': {tier: fps}, 'detail': {...}}`.
Future<Map<String, dynamic>> runP5HdrBench(
  TierProfile prof,
  String startTier, {
  bool highFrame = false,
  Duration warmup = const Duration(milliseconds: 900),
  Duration measure = const Duration(milliseconds: 1200),
}) async {
  final out = <String, dynamic>{
    'fps': <String, double>{},
    'detail': <String, dynamic>{},
    'start': startTier,
  };
  final need = highFrame ? kP5NeedHigh : kP5Need;
  final asset = highFrame ? 'bench_p5_720p_50.mp4' : 'bench_p5_720p.mp4';
  final kind = highFrame ? 'p5hdr50' : 'p5hdr30';
  final hwdec = _benchHwdec(prof);
  final fps = <String, double>{};
  final detail = <String, dynamic>{};
  var t = startTier;
  var tries = 0;
  while (tries < 3 && kHdrDirectTiers.contains(t)) {
    tries++;
    if (_realBenchCancelled) {
      out['cancelled'] = true;
      break;
    }
    final preset = presetForTier(t);
    final res = await _runBenchSpec(_BenchSpec(
      asset: asset,
      config: RenderBenchConfig(
        kind: kind,
        vo: preset.vo,
        target: 'hdr',
        doviFastPath: preset.fastPath,
        lutFast: false,
        hwdec: hwdec,
      ),
      modes: <String>[preset.outputMode],
      warmup: warmup,
      measure: measure,
    ));
    if (res['cancelled'] == true) {
      out['cancelled'] = true;
      break;
    }
    double? f;
    final fm = res['fps'];
    if (fm is Map && fm.isNotEmpty) {
      f = (fm.values.first as num).toDouble();
    }
    debugPrint(
      'media_kit: $kind bench tier=$t (${preset.vo}/${preset.outputMode}/'
      'hdr/fast=${preset.fastPath}) fps=$f need=$need err=${res['error']}',
    );
    detail[t] = <String, dynamic>{
      'fps': f,
      'error': res['error'],
      'detail': res['detail'],
    };
    if (f == null || f <= 0) break;
    fps[t] = f;
    if (f >= need) break;
    final n = nextLowerTier(t);
    if (!kHdrDirectTiers.contains(n)) break;
    t = n;
  }
  out['fps'] = fps;
  out['detail'] = detail;
  return out;
}

/// P5 benchmark on gpu-next + SDR target tiers (L4a-L5c):
///  1. fast DV path (dovi-fast-path=yes) at 1440 -> 1080 -> 720, stopping at
///     the first resolution that reaches 26fps (30fps clip) / 48fps (50fps);
///  2. full DV path (dovi-fast-path=no) at that resolution (to pick the full
///     variant when it also passes, else the fast variant).
/// Result `p5gn` is keyed by tier id (measured subset of L4a-L5c):
///   1440 -> fast L4b / full L4a
///   1080 -> fast L5a / full L4c
///   720  -> fast L5c / full L5b
Future<Map<String, dynamic>> runP5GpuNextSdrBench(
  TierProfile prof, {
  bool highFrame = false,
  Duration warmup = const Duration(milliseconds: 900),
  Duration measure = const Duration(milliseconds: 1200),
}) async {
  final out = <String, dynamic>{
    'p5gn': <String, double>{},
    'detail': <String, dynamic>{},
  };
  final need = highFrame ? kP5NeedHigh : kP5Need;
  final asset = highFrame ? 'bench_p5_720p_50.mp4' : 'bench_p5_720p.mp4';
  final kind = highFrame ? 'p5gn50' : 'p5gn30';
  final hwdec = _benchHwdec(prof);
  const heights = <String>['1440', '1080', '720'];
  const fastTier = <String, String>{
    '1440': 'L4b',
    '1080': 'L5a',
    '720': 'L5c',
  };
  const fullTier = <String, String>{
    '1440': 'L4a',
    '1080': 'L4c',
    '720': 'L5b',
  };
  final fps = <String, double>{};
  final detail = <String, dynamic>{};
  // 1. Fast DV path, descending resolution, stop at the first pass.
  final fast = await _runBenchSpec(_BenchSpec(
    asset: asset,
    config: RenderBenchConfig(
      kind: '${kind}f',
      vo: 'gpu-next',
      target: 'sdr',
      doviFastPath: true,
      lutFast: false,
      hwdec: hwdec,
    ),
    modes: heights,
    warmup: warmup,
    measure: measure,
    stopNeed: need,
  ));
  if (fast['cancelled'] == true) {
    out['cancelled'] = true;
    return out;
  }
  final fastFps = fast['fps'] is Map ? fast['fps'] as Map : const {};
  String? passRes;
  for (final h in heights) {
    final v = (fastFps[h] as num?)?.toDouble();
    if (v == null) continue;
    fps[fastTier[h]!] = v;
    if (passRes == null && v >= need) passRes = h;
  }
  detail['fast'] = fast['detail'];
  detail['fastErr'] = fast['error'];
  debugPrint(
    'media_kit: $kind fast bench fps=$fastFps passRes=$passRes need=$need '
    'err=${fast['error']}',
  );
  // 2. Full DV path at the passing resolution.
  if (passRes != null) {
    if (_realBenchCancelled) {
      out['cancelled'] = true;
      return out;
    }
    final full = await _runBenchSpec(_BenchSpec(
      asset: asset,
      config: RenderBenchConfig(
        kind: '${kind}full',
        vo: 'gpu-next',
        target: 'sdr',
        doviFastPath: false,
        lutFast: false,
        hwdec: hwdec,
      ),
      modes: <String>[passRes],
      warmup: warmup,
      measure: measure,
    ));
    if (full['cancelled'] == true) {
      out['cancelled'] = true;
      return out;
    }
    final fullFps = full['fps'] is Map ? full['fps'] as Map : const {};
    final v = (fullFps[passRes] as num?)?.toDouble();
    if (v != null) fps[fullTier[passRes]!] = v;
    detail['full'] = full['detail'];
    detail['fullErr'] = full['error'];
    debugPrint(
      'media_kit: $kind full bench res=$passRes fps=$fullFps err=${full['error']}',
    );
  }
  out['p5gn'] = fps;
  out['detail'] = detail;
  out['passRes'] = passRes;
  return out;
}

/// P5 benchmark on the vo_gpu fallback pipeline (exact L6a-L6d pipeline:
/// vo=gpu + Y2Y/copy + IPT-C2 + mobius + LUT + SDR target, no fpscap in bench
/// mode) on the 30fps clip at 1080 -> 720 -> 540 -> 480; stops at the first
/// height reaching the capFps target ([kP5CapNeed]). Result `fps` is keyed
/// by output height.
Future<Map<String, dynamic>> runP5VoGpuBench(
  TierProfile prof, {
  Duration warmup = const Duration(milliseconds: 900),
  Duration measure = const Duration(milliseconds: 1200),
}) async {
  final res = await _runBenchSpec(_BenchSpec(
    asset: 'bench_p5_720p.mp4',
    config: RenderBenchConfig(
      kind: 'p5gpu',
      vo: 'gpu',
      target: 'sdr',
      doviFastPath: false,
      lutFast: true,
      hwdec: _benchHwdec(prof),
    ),
    modes: const <String>['1080', '720', '540', '480'],
    warmup: warmup,
    measure: measure,
    stopNeed: kP5CapNeed,
  ));
  final fps = res['fps'] is Map ? res['fps'] as Map : const {};
  debugPrint(
    'media_kit: p5gpu bench fps=$fps need=$kP5CapNeed err=${res['error']}',
  );
  return <String, dynamic>{
    'fps': fps,
    'detail': res['detail'],
    'error': res['error'],
    if (res['cancelled'] == true) 'cancelled': true,
  };
}

/// Runs all applicable real render benchmarks for this device and merges the
/// results into [benchMap] (matches [TierBench.hasAllBench]):
///   1. HDR10 30fps/50fps clips on gpu-next HDR direct (hdrOutput && yuvTarget)
///      -> realHdr / realHdr50.
///   2. P5 per frame class (30fps / 50fps):
///      a. if the HDR10 bench produced an HDR direct candidate tier -> probe
///         the P5 clip on L0-L3 (realP5Hdr / realP5Hdr50); if it passes, done;
///      b. otherwise probe gpu-next SDR tiers L4a-L5c (realP5Gn / realP5Gn50);
///         if it passes, done;
///      c. otherwise mark that the vo_gpu ladder is needed.
///   3. vo_gpu P5 resolution ladder (realP5) when step 2c was reached for
///      either frame class (capFps tiers serve both frame classes).
/// Devices without a usable HEVC Main10 hardware decoder skip all real
/// benchmarks (everything HDR/DV deterministically falls to L7).
/// Returns false when cancelled.
Future<bool> runAllRealBenchmarks(
  TierProfile prof,
  Map<String, dynamic> benchMap,
) async {
  if (_realBenchCancelled) return false;
  if (!prof.hevc10_1080) {
    debugPrint('media_kit: real bench skipped (no HEVC Main10 hw decode)');
    return true;
  }
  // 1) HDR10 direct-output benchmark (L0-L3 candidates).
  if (prof.hdrOutput && prof.yuvTarget) {
    for (final high in const <bool>[false, true]) {
      final hdr = await runHdrRenderBenchmark(prof, highFrame: high);
      if (hdr['cancelled'] == true || _realBenchCancelled) return false;
      final hfps = hdr['fps'];
      if (hfps is Map && hfps.isNotEmpty) {
        benchMap[high ? 'realHdr50' : 'realHdr'] = <String, dynamic>{
          for (final e in hfps.entries)
            '${e.key}': (e.value as num).toDouble(),
        };
      }
      benchMap[high ? 'realHdr50Tried' : 'realHdrTried'] = true;
      debugPrint(
          'media_kit: real ${high ? 'hdr-50' : 'hdr-30'} benchmark fps=$hfps');
    }
  }
  // 2) P5 per frame class: HDR direct probe -> gpu-next SDR probe.
  var needVoGpu = false;
  for (final high in const <bool>[false, true]) {
    if (_realBenchCancelled) return false;
    final label = high ? 'p5-50' : 'p5-30';
    final partial = TierBench.fromJson(benchMap);
    final hdrCand = chooseHdrDirectCandidate(prof, partial, high: high);
    if (hdrCand != null) {
      final r = await runP5HdrBench(prof, hdrCand, highFrame: high);
      if (r['cancelled'] == true || _realBenchCancelled) return false;
      final f = r['fps'];
      if (f is Map && f.isNotEmpty) {
        benchMap[high ? 'realP5Hdr50' : 'realP5Hdr'] = <String, dynamic>{
          for (final e in f.entries) '${e.key}': (e.value as num).toDouble(),
        };
      }
      benchMap[high ? 'realP5Hdr50Tried' : 'realP5HdrTried'] = true;
      final ok =
          chooseHdrP5Tier(TierBench.fromJson(benchMap), high: high) != null;
      debugPrint(
          'media_kit: real $label hdr-direct start=$hdrCand fps=$f pass=$ok');
      if (ok) continue;
    }
    if (_realBenchCancelled) return false;
    final g = await runP5GpuNextSdrBench(prof, highFrame: high);
    if (g['cancelled'] == true || _realBenchCancelled) return false;
    final gf = g['p5gn'];
    if (gf is Map && gf.isNotEmpty) {
      benchMap[high ? 'realP5Gn50' : 'realP5Gn'] = <String, dynamic>{
        for (final e in gf.entries) '${e.key}': (e.value as num).toDouble(),
      };
    }
    benchMap[high ? 'realP5Gn50Tried' : 'realP5GnTried'] = true;
    final okG =
        chooseGpuNextSdrTier(TierBench.fromJson(benchMap), high: high) != null;
    debugPrint('media_kit: real $label gpu-next-sdr fps=$gf pass=$okG');
    if (!okG) needVoGpu = true;
  }
  // 3) vo_gpu L6 resolution ladder (serves both frame classes via capFps).
  if (needVoGpu) {
    if (_realBenchCancelled) return false;
    final v = await runP5VoGpuBench(prof);
    if (v['cancelled'] == true || _realBenchCancelled) return false;
    final vf = v['fps'];
    if (vf is Map && vf.isNotEmpty) {
      benchMap['realP5'] = <String, dynamic>{
        for (final e in vf.entries) '${e.key}': (e.value as num).toDouble(),
      };
    }
    benchMap['realP5Tried'] = true;
    debugPrint('media_kit: real p5 vo_gpu fps=$vf');
  }
  return true;
}

Future<Map<String, dynamic>> _syntheticBenchMap() async {
  try {
    final raw =
        await _benchChannel.invokeMethod('Utils.BenchmarkDevice') ?? '{}';
    final m = jsonDecode('$raw');
    if (m is Map) return m.cast<String, dynamic>();
  } catch (_) {}
  return <String, dynamic>{};
}

/// P3 first-launch background initialization.
///
/// Loads the cached tier state; if it is missing / stale (cacheKey mismatch)
/// or lacks any benchmark applicable to this device, runs the synthetic
/// benchmark (copy bandwidth only), then the real HDR / P5 benchmarks for
/// each pipeline family, saves the resulting [TierState] (manual tier override
/// preserved).
Future<Map<String, dynamic>> ensureTierReady({bool force = false}) async {
  if (_tierInitRunning) {
    return <String, dynamic>{'ready': false, 'running': true};
  }
  _tierInitRunning = true;
  resetRealRenderBenchmarkCancel();
  final sw = Stopwatch()..start();
  try {
    final prof = await loadDeviceTierProfile();
    TierState? cached;
    try {
      final raw =
          await _benchChannel.invokeMethod('Utils.LoadTierState') ?? '';
      cached = parseTierState('$raw');
    } catch (_) {
      cached = null;
    }
    if (!force &&
        cached != null &&
        cached.cacheKey == prof.cacheKey &&
        cached.bench.hasAllBench(prof)) {
      debugPrint(
        'media_kit: ensureTierReady cache hit ms=${sw.elapsedMilliseconds} '
        '${cached.summary()}',
      );
      return <String, dynamic>{
        'ready': true,
        'cached': true,
        'ms': sw.elapsedMilliseconds,
        'tiers': cached.tiers,
        'realHdr': cached.bench.realHdr,
        'realHdr50': cached.bench.realHdr50,
        'realP5': cached.bench.realP5,
        'realP5Hdr': cached.bench.realP5Hdr,
        'realP5Hdr50': cached.bench.realP5Hdr50,
        'realP5Gn': cached.bench.realP5Gn,
        'realP5Gn50': cached.bench.realP5Gn50,
      };
    }
    if (_realBenchCancelled) {
      return <String, dynamic>{
        'ready': false,
        'cancelled': true,
        'ms': sw.elapsedMilliseconds,
      };
    }
    final benchMap = await _syntheticBenchMap();
    if (_realBenchCancelled) {
      return <String, dynamic>{
        'ready': false,
        'cancelled': true,
        'ms': sw.elapsedMilliseconds,
      };
    }
    final ok = await runAllRealBenchmarks(prof, benchMap);
    if (!ok) {
      debugPrint(
          'media_kit: ensureTierReady cancelled ms=${sw.elapsedMilliseconds}');
      return <String, dynamic>{
        'ready': false,
        'cancelled': true,
        'ms': sw.elapsedMilliseconds,
      };
    }
    final bench = TierBench.fromJson(benchMap);
    final override = cached?.override ?? 'auto';
    final st = buildTierState(prof, bench, override: override);
    try {
      await _benchChannel.invokeMethod('Utils.SaveTierState', {
        'state': jsonEncode(st.toJson()),
      });
    } catch (_) {}
    debugPrint(
      'media_kit: ensureTierReady done ms=${sw.elapsedMilliseconds} '
      'realHdr=${bench.realHdr} realHdr50=${bench.realHdr50} '
      'realP5Hdr=${bench.realP5Hdr} realP5Hdr50=${bench.realP5Hdr50} '
      'realP5Gn=${bench.realP5Gn} realP5Gn50=${bench.realP5Gn50} '
      'realP5=${bench.realP5} ${st.summary()}',
    );
    return <String, dynamic>{
      'ready': true,
      'cached': false,
      'ms': sw.elapsedMilliseconds,
      'tiers': st.tiers,
      'realHdr': bench.realHdr,
      'realHdr50': bench.realHdr50,
      'realP5': bench.realP5,
      'realP5Hdr': bench.realP5Hdr,
      'realP5Hdr50': bench.realP5Hdr50,
      'realP5Gn': bench.realP5Gn,
      'realP5Gn50': bench.realP5Gn50,
    };
  } catch (e) {
    debugPrint('media_kit: ensureTierReady failed: $e');
    return <String, dynamic>{
      'ready': false,
      'error': '$e',
      'ms': sw.elapsedMilliseconds,
    };
  } finally {
    _tierInitRunning = false;
  }
}
