/// Auto device tier: profile + real render benchmark -> per-content tier
/// (see 项目文档/14-安卓低端电视DV与档位方案.md).
///
/// No phone/CPU model names and no weighted composite score are used for the
/// decision; only measured capability flags and per-pipeline real render
/// benchmark fps decide which tier a device gets:
///
///   L0-L3  : gpu-next + true HDR10 direct output (BT.2020 PQ surface),
///            measured with the HDR10 clips (`realHdr` / `realHdr50`), then
///            verified for P5 with the P5 clips (`realP5Hdr` / `realP5Hdr50`).
///   L4-L5  : gpu-next + SDR target (bt.2390 / gamma2.2 / bt709 / 100nits),
///            full libplacebo DV pipeline (L4a/L4c/L5b, dovi-fast-path=no) or
///            fast path (L4b/L5a/L5c, dovi-fast-path=yes), measured with the
///            P5 clips (`realP5Gn` / `realP5Gn50`).
///   L6a-d  : vo_gpu fallback, identical pipeline (Y2Y + IPT-C2 + mobius +
///            LUT + fpscap 24), only the output height differs:
///            L6a 1080p / L6b 720p / L6c 540p / L6d 480p
///            (`realP5` keyed by output height).
///   L7     : software-decode tier (hwdec=no, 540p) for devices without a
///            usable HEVC Main10 hardware decoder.
library;

import 'dart:convert';

/// Tier ids, highest (best) to lowest.
const List<String> kTierLadder = <String>[
  'L0',
  'L1',
  'L2',
  'L3',
  'L4a',
  'L4b',
  'L4c',
  'L5a',
  'L5b',
  'L5c',
  'L6a',
  'L6b',
  'L6c',
  'L6d',
  'L7',
];

const List<String> kTierChoices = <String>['auto', ...kTierLadder];

/// gpu-next true-HDR direct-output tiers (L0-L3).
const List<String> kHdrDirectTiers = <String>['L0', 'L1', 'L2', 'L3'];

/// gpu-next SDR-target tiers (L4-L5).
const List<String> kGpuNextSdrTiers = <String>[
  'L4a',
  'L4b',
  'L4c',
  'L5a',
  'L5b',
  'L5c',
];

/// vo_gpu fallback tiers (identical pipeline, resolution ladder).
const List<String> kVogpuTiers = <String>['L6a', 'L6b', 'L6c', 'L6d'];

/// P5 benchmark pass thresholds:
/// - [kP5Need]: low-frame class (30fps clip), 24fps target + ~8% headroom
/// - [kP5NeedHigh]: high-frame class (50fps clip), ~48fps target
/// - [kP5CapNeed]: capFps tiers (L6*/L7 cap the source to 24fps) -> 24fps
///   target measured on the 30fps clip (small tolerance below 24 for sampling)
const double kP5Need = 26.0;
const double kP5NeedHigh = 48.0;
const double kP5CapNeed = 23.0;

/// Legacy override aliases (removed tier ids) -> current tier id.
String normalizeTierOverride(String tier) {
  if (tier == 'L6ba') return 'L6b'; // old L6ba pipeline == new L6b (720p)
  return kTierLadder.contains(tier) ? tier : 'auto';
}

class TierProfile {
  final String renderer;
  final bool yuvTarget;
  final bool oesExternal;
  final bool oesExternalEssl3;
  final int sdkInt;
  final int ramMb;
  final int cpuCores;
  final int screenW;
  final int screenH;
  final double refreshHz;
  final int appVersionCode;
  final String appVersion;
  // Legacy codec-list claim (diagnostics only since P0; decisions use
  // hevcHw / hevc10_1080 / hevc10_4k from the real decode probe).
  final bool hevcMain10;
  // Any hardware HEVC decoder exists (8-bit included).
  final bool hevcHw;
  // Real decode probe results (P0): Main10 1080p / 4K actually decoded.
  final bool hevc10_1080;
  final bool hevc10_4k;
  // 'true' | '1080only' | 'false' | 'unknown'
  final String hevc10State;
  final String hevc10Dec;
  final bool surface;
  final bool p010;
  final bool nv12;
  // 备注：原生杜比直出 L-1（video/dolby-vision 硬解直通）暂无验证设备，已暂缓；
  // 不再探测/上报 dvDecoder，也不参与档位决策（见 14 号文档备注）。
  // Known-low-end GPU list: no longer decides tiers (benchmarks decide). Kept
  // for diagnostics and the runtime render-size guard in real.dart.
  final bool lowEndGpu;
  // EGL_EXT_gl_colorspace_bt2020_pq + HDR10/HLG display: L0-L3 HDR direct output.
  final bool hdrOutput;

  const TierProfile({
    this.renderer = '',
    this.yuvTarget = false,
    this.oesExternal = false,
    this.oesExternalEssl3 = false,
    this.sdkInt = 0,
    this.ramMb = 0,
    this.cpuCores = 1,
    this.screenW = 1920,
    this.screenH = 1080,
    this.refreshHz = 60,
    this.appVersionCode = 0,
    this.appVersion = '',
    this.hevcMain10 = false,
    this.hevcHw = false,
    this.hevc10_1080 = false,
    this.hevc10_4k = false,
    this.hevc10State = 'unknown',
    this.hevc10Dec = '',
    this.surface = false,
    this.p010 = false,
    this.nv12 = false,
    this.lowEndGpu = false,
    this.hdrOutput = false,
  });

  /// HEVC Main10 capability for content of the given size. Falls back to the
  /// legacy codec-list claim when the probe was inconclusive ('unknown').
  bool hevc10Supports(int width, int height) {
    if (hevc10State == 'unknown') return hevcMain10;
    if (width > 1920 || height > 1920) return hevc10_4k;
    return hevc10_1080;
  }

  factory TierProfile.fromJson(Map<String, dynamic> j) {
    bool b(String k) => j[k] == true;
    int i(String k, [int d = 0]) => (j[k] as num?)?.toInt() ?? d;
    return TierProfile(
      renderer: '${j['renderer'] ?? ''}',
      yuvTarget: b('yuvTarget'),
      oesExternal: b('oesExternal'),
      oesExternalEssl3: b('oesExternalEssl3'),
      sdkInt: i('sdkInt'),
      ramMb: i('ramMb'),
      cpuCores: i('cpuCores', 1),
      screenW: i('screenW', 1920),
      screenH: i('screenH', 1080),
      refreshHz: (j['refreshHz'] as num?)?.toDouble() ?? 60,
      appVersionCode: i('appVersionCode'),
      appVersion: '${j['appVersion'] ?? ''}',
      hevcMain10: b('hevcMain10'),
      hevcHw: b('hevcHw'),
      hevc10_1080: b('hevc10_1080'),
      hevc10_4k: b('hevc10_4k'),
      hevc10State: '${j['hevc10State'] ?? 'unknown'}',
      hevc10Dec: '${j['hevc10Dec'] ?? ''}',
      surface: b('surface'),
      p010: b('p010'),
      nv12: b('nv12'),
      lowEndGpu: b('lowEndGpu'),
      hdrOutput: b('hdrOutput'),
    );
  }

  Map<String, dynamic> toJson() => <String, dynamic>{
        'renderer': renderer,
        'yuvTarget': yuvTarget,
        'oesExternal': oesExternal,
        'oesExternalEssl3': oesExternalEssl3,
        'sdkInt': sdkInt,
        'ramMb': ramMb,
        'cpuCores': cpuCores,
        'screenW': screenW,
        'screenH': screenH,
        'refreshHz': refreshHz,
        'appVersionCode': appVersionCode,
        'appVersion': appVersion,
        'hevcMain10': hevcMain10,
        'hevcHw': hevcHw,
        'hevc10_1080': hevc10_1080,
        'hevc10_4k': hevc10_4k,
        'hevc10State': hevc10State,
        'hevc10Dec': hevc10Dec,
        'surface': surface,
        'p010': p010,
        'nv12': nv12,
        'lowEndGpu': lowEndGpu,
        'hdrOutput': hdrOutput,
      };

  /// tl=13: tier ladder redesign (L4-L5 gpu-next SDR, L6a=1080..L6d=480,
  /// L6ba removed); real=4: per-pipeline P5 benchmarks.
  String get cacheKey =>
      '$renderer|$sdkInt|$appVersionCode|low=${lowEndGpu ? 1 : 0}'
      '|hdr=${hdrOutput ? 1 : 0}'
      '|h10=${hevc10_1080 ? 1 : 0}${hevc10_4k ? 1 : 0}'
      '|${hevc10State == 'unknown' ? 'u' : ''}|tl=13|real=4';
}

class TierBench {
  final Map<String, double> fast;
  final Map<String, double> full;

  /// Legacy SDR vo_gpu benchmark (kept in the JSON for diagnostics /
  /// old-cache compatibility; no longer drives tier selection).
  final Map<String, double> real;

  /// P5 benchmark on the vo_gpu fallback pipeline (Y2Y + IPT-C2 + LUT +
  /// mobius, 30fps clip) keyed by output height: '1080' / '720' / '540' /
  /// '480'. Drives the L6a-L6d resolution ladder (capFps 24fps target).
  final Map<String, double> realP5;

  /// P5 benchmark on gpu-next true-HDR direct-output tiers (target=hdr):
  /// 30fps clip -> realP5Hdr, 50fps clip -> realP5Hdr50, keyed by tier id.
  final Map<String, double> realP5Hdr;
  final Map<String, double> realP5Hdr50;

  /// P5 benchmark on gpu-next SDR-target tiers (L4a-L5c): 30fps clip ->
  /// realP5Gn, 50fps clip -> realP5Gn50, keyed by tier id.
  final Map<String, double> realP5Gn;
  final Map<String, double> realP5Gn50;

  /// HDR10 benchmark on gpu-next true-HDR direct output, keyed by output
  /// height ('1440', and '2160' on 4K panels).
  final Map<String, double> realHdr;
  final Map<String, double> realHdr50;

  /// True when the corresponding benchmark was attempted (even if it yielded
  /// no numbers) so first-launch init does not re-run it; lets selection tell
  /// "measured and failed" apart from "never measured".
  final bool realHdrTried;
  final bool realHdr50Tried;
  final bool realP5Tried;
  final bool realP5HdrTried;
  final bool realP5Hdr50Tried;
  final bool realP5GnTried;
  final bool realP5Gn50Tried;

  final double nv12MemcpyFps4k;
  final double p010MemcpyFps4k;
  final double nv12UploadFps4k;
  final double p010UploadFps4k;
  final String error;

  const TierBench({
    this.fast = const <String, double>{},
    this.full = const <String, double>{},
    this.real = const <String, double>{},
    this.realP5 = const <String, double>{},
    this.realP5Hdr = const <String, double>{},
    this.realP5Hdr50 = const <String, double>{},
    this.realP5Gn = const <String, double>{},
    this.realP5Gn50 = const <String, double>{},
    this.realHdr = const <String, double>{},
    this.realHdr50 = const <String, double>{},
    this.realHdrTried = false,
    this.realHdr50Tried = false,
    this.realP5Tried = false,
    this.realP5HdrTried = false,
    this.realP5Hdr50Tried = false,
    this.realP5GnTried = false,
    this.realP5Gn50Tried = false,
    this.nv12MemcpyFps4k = 0,
    this.p010MemcpyFps4k = 0,
    this.nv12UploadFps4k = 0,
    this.p010UploadFps4k = 0,
    this.error = '',
  });

  /// True when any real (non-synthetic) render measurement exists.
  bool get hasReal =>
      real.isNotEmpty ||
      realHdr.isNotEmpty ||
      realHdr50.isNotEmpty ||
      realP5.isNotEmpty ||
      realP5Hdr.isNotEmpty ||
      realP5Hdr50.isNotEmpty ||
      realP5Gn.isNotEmpty ||
      realP5Gn50.isNotEmpty;

  /// True when every benchmark that applies to [p] has been attempted
  /// (mirrors the conditional flow in `runAllRealBenchmarks`).
  bool hasAllBench(TierProfile p) {
    if (!p.hevc10_1080) return true;
    if (p.hdrOutput && p.yuvTarget && (!realHdrTried || !realHdr50Tried)) {
      return false;
    }
    var needVoGpu = false;
    for (final high in const <bool>[false, true]) {
      final hdrCand = chooseHdrDirectCandidate(p, this, high: high);
      if (hdrCand != null) {
        if (!(high ? realP5Hdr50Tried : realP5HdrTried)) return false;
        if (chooseHdrP5Tier(this, high: high) != null) continue;
      }
      if (!(high ? realP5Gn50Tried : realP5GnTried)) return false;
      if (chooseGpuNextSdrTier(this, high: high) != null) continue;
      needVoGpu = true;
    }
    if (needVoGpu && !realP5Tried) return false;
    return true;
  }

  static Map<String, double> _map(dynamic raw) {
    final out = <String, double>{};
    if (raw is Map) {
      raw.forEach((k, v) {
        if (v is num) out['$k'] = v.toDouble();
      });
    }
    return out;
  }

  factory TierBench.fromJson(Map<String, dynamic> j) {
    final bw = j['bandwidth'] is Map
        ? (j['bandwidth'] as Map).cast<String, dynamic>()
        : const <String, dynamic>{};
    double n(String k) => (bw[k] as num?)?.toDouble() ?? 0;
    return TierBench(
      fast: _map(j['fast']),
      full: _map(j['full']),
      real: _map(j['real']),
      realP5: _map(j['realP5']),
      realP5Hdr: _map(j['realP5Hdr']),
      realP5Hdr50: _map(j['realP5Hdr50']),
      realP5Gn: _map(j['realP5Gn']),
      realP5Gn50: _map(j['realP5Gn50']),
      realHdr: _map(j['realHdr']),
      realHdr50: _map(j['realHdr50']),
      realHdrTried: j['realHdrTried'] == true,
      realHdr50Tried: j['realHdr50Tried'] == true,
      realP5Tried: j['realP5Tried'] == true,
      realP5HdrTried: j['realP5HdrTried'] == true,
      realP5Hdr50Tried: j['realP5Hdr50Tried'] == true,
      realP5GnTried: j['realP5GnTried'] == true,
      realP5Gn50Tried: j['realP5Gn50Tried'] == true,
      nv12MemcpyFps4k: n('nv12MemcpyFps4k'),
      p010MemcpyFps4k: n('p010MemcpyFps4k'),
      nv12UploadFps4k: n('nv12UploadFps4k'),
      p010UploadFps4k: n('p010UploadFps4k'),
      error: '${j['error'] ?? ''}',
    );
  }

  Map<String, dynamic> toJson() => <String, dynamic>{
        'fast': fast,
        'full': full,
        if (real.isNotEmpty) 'real': real,
        if (realP5.isNotEmpty) 'realP5': realP5,
        if (realP5Hdr.isNotEmpty) 'realP5Hdr': realP5Hdr,
        if (realP5Hdr50.isNotEmpty) 'realP5Hdr50': realP5Hdr50,
        if (realP5Gn.isNotEmpty) 'realP5Gn': realP5Gn,
        if (realP5Gn50.isNotEmpty) 'realP5Gn50': realP5Gn50,
        if (realHdr.isNotEmpty) 'realHdr': realHdr,
        if (realHdr50.isNotEmpty) 'realHdr50': realHdr50,
        if (realHdrTried) 'realHdrTried': true,
        if (realHdr50Tried) 'realHdr50Tried': true,
        if (realP5Tried) 'realP5Tried': true,
        if (realP5HdrTried) 'realP5HdrTried': true,
        if (realP5Hdr50Tried) 'realP5Hdr50Tried': true,
        if (realP5GnTried) 'realP5GnTried': true,
        if (realP5Gn50Tried) 'realP5Gn50Tried': true,
        'bandwidth': <String, dynamic>{
          'nv12MemcpyFps4k': nv12MemcpyFps4k,
          'p010MemcpyFps4k': p010MemcpyFps4k,
          'nv12UploadFps4k': nv12UploadFps4k,
          'p010UploadFps4k': p010UploadFps4k,
        },
        if (error.isNotEmpty) 'error': error,
      };
}

/// Runtime preset derived from a tier id.
class TierPreset {
  final String tier;
  final String vo; // 'gpu-next' or 'gpu'
  final String outputMode; // '1440' / '1080' / '720' / '540' / '480'
  final bool fastPath; // dovi-fast-path (gpu-next L4/L5 full vs fast; L1/L3)
  final bool forceSdr;
  final bool p5Copy; // true = force mediacodec-copy for P5; false = Y2Y first
  // True HDR10 direct output: BT.2020 PQ EGL surface (10-bit) + PQ/BT.2020 target.
  final bool hdrOutput;
  // vo_gpu P5 LUT shader fast path (PQ EOTF + gamma2.2 via 1D LUTs, no pow).
  final bool lutFast;
  // Software decode tier (L7): force hwdec=no (GPU rendering still via vo_gpu).
  final bool swDecode;
  // Cap high-frame-rate sources to 24fps (mpv vf=fpscap=24) to save GPU/CPU
  // on low-end tiers (all L6* tiers and L7). Applied only to HDR/DV.
  final bool capFps;
  // gpu-next SDR tiers (L4a-L5c) on HDR-capable devices: keep the BT.2020 PQ
  // EGL surface (same as L0-L3) and only lower the target to SDR brightness
  // (pq target, 100-nit peak, exposure 1.0). Makes L3 -> L5a a live target
  // ramp + resize instead of a VO/EGL rebuild (no pause, no black). Ignored
  // on non-HDR devices, which keep the 8-bit SDR surface.
  final bool pqSdr;

  const TierPreset({
    required this.tier,
    required this.vo,
    required this.outputMode,
    required this.fastPath,
    required this.forceSdr,
    required this.p5Copy,
    this.hdrOutput = false,
    this.lutFast = false,
    this.swDecode = false,
    this.capFps = false,
    this.pqSdr = false,
  });
}

TierPreset presetForTier(String tier) {
  switch (tier) {
    case 'L0':
      // 4K full gpu-next pipeline with true HDR direct output (PQ/BT.2020).
      return const TierPreset(
        tier: 'L0',
        vo: 'gpu-next',
        outputMode: '2160',
        fastPath: false,
        forceSdr: false,
        p5Copy: false,
        hdrOutput: true,
      );
    case 'L1':
      // 4K fast path (basic/soft) with true HDR direct output.
      return const TierPreset(
        tier: 'L1',
        vo: 'gpu-next',
        outputMode: '2160',
        fastPath: true,
        forceSdr: false,
        p5Copy: false,
        hdrOutput: true,
      );
    case 'L2':
      // 1440p full gpu-next pipeline with true HDR direct output.
      return const TierPreset(
        tier: 'L2',
        vo: 'gpu-next',
        outputMode: '1440',
        fastPath: false,
        forceSdr: false,
        p5Copy: false,
        hdrOutput: true,
      );
    case 'L3':
      // 1440p fast path with true HDR direct output.
      return const TierPreset(
        tier: 'L3',
        vo: 'gpu-next',
        outputMode: '1440',
        fastPath: true,
        forceSdr: false,
        p5Copy: false,
        hdrOutput: true,
      );
    case 'L4a':
      // gpu-next + SDR target (bt.2390/gamma2.2/bt709/100), full libplacebo
      // DV pipeline (complete IPT + gamut mapping), 1440p.
      return const TierPreset(
        tier: 'L4a',
        vo: 'gpu-next',
        outputMode: '1440',
        fastPath: false,
        forceSdr: true,
        p5Copy: false,
      );
    case 'L4b':
      // gpu-next SDR target, fast DV path (dovi-fast-path=yes), 1440p.
      return const TierPreset(
        tier: 'L4b',
        vo: 'gpu-next',
        outputMode: '1440',
        fastPath: true,
        forceSdr: true,
        p5Copy: false,
      );
    case 'L4c':
      return const TierPreset(
        tier: 'L4c',
        vo: 'gpu-next',
        outputMode: '1080',
        fastPath: false,
        forceSdr: true,
        p5Copy: false,
      );
    case 'L5a':
      return const TierPreset(
        tier: 'L5a',
        vo: 'gpu-next',
        outputMode: '1080',
        fastPath: true,
        forceSdr: true,
        p5Copy: false,
        pqSdr: true,
      );
    case 'L5b':
      return const TierPreset(
        tier: 'L5b',
        vo: 'gpu-next',
        outputMode: '720',
        fastPath: false,
        forceSdr: true,
        p5Copy: false,
      );
    case 'L5c':
      return const TierPreset(
        tier: 'L5c',
        vo: 'gpu-next',
        outputMode: '720',
        fastPath: true,
        forceSdr: true,
        p5Copy: false,
      );
    case 'L6a':
      // vo_gpu fallback family: identical pipeline for L6a-L6d (Y2Y zero-copy
      // with copy fallback + IPT-PQ-C2 + mobius + single-pass + LUT PQ/gamma +
      // fpscap 24); only the output height differs. L6a = 1080p.
      return const TierPreset(
        tier: 'L6a',
        vo: 'gpu',
        outputMode: '1080',
        fastPath: false,
        forceSdr: true,
        p5Copy: false,
        lutFast: true,
        capFps: true,
      );
    case 'L6b':
      // 720p vo_gpu fallback (former L6ba pipeline).
      return const TierPreset(
        tier: 'L6b',
        vo: 'gpu',
        outputMode: '720',
        fastPath: false,
        forceSdr: true,
        p5Copy: false,
        lutFast: true,
        capFps: true,
      );
    case 'L6c':
      // 540p vo_gpu fallback.
      return const TierPreset(
        tier: 'L6c',
        vo: 'gpu',
        outputMode: '540',
        fastPath: false,
        forceSdr: true,
        p5Copy: false,
        lutFast: true,
        capFps: true,
      );
    case 'L6d':
      // 480p vo_gpu fallback; floor of the hardware-decode ladder.
      return const TierPreset(
        tier: 'L6d',
        vo: 'gpu',
        outputMode: '480',
        fastPath: false,
        forceSdr: true,
        p5Copy: false,
        lutFast: true,
        capFps: true,
      );
    default:
      // L7: software-decode tier (P5/HDR/P8 with no usable HEVC Main10
      // hardware decoder, or explicit override): vo_gpu 540p + LUT fast path
      // with hwdec=no.
      return const TierPreset(
        tier: 'L7',
        vo: 'gpu',
        outputMode: '540',
        fastPath: false,
        forceSdr: true,
        p5Copy: false,
        lutFast: true,
        swDecode: true,
        capFps: true,
      );
  }
}

class TierState {
  final String cacheKey;
  final TierProfile profile;
  final TierBench bench;
  final Map<String, String> tiers; // sdr / hdr / p8 / p5
  final String override; // 'auto' or tier id

  const TierState({
    required this.cacheKey,
    required this.profile,
    required this.bench,
    required this.tiers,
    this.override = 'auto',
  });

  factory TierState.fromJson(Map<String, dynamic> j) {
    Map<String, String> tm(dynamic raw) {
      final out = <String, String>{};
      if (raw is Map) {
        raw.forEach((k, v) => out['$k'] = '$v');
      }
      return out;
    }

    return TierState(
      cacheKey: '${j['cacheKey'] ?? ''}',
      profile: TierProfile.fromJson(
        (j['profile'] as Map?)?.cast<String, dynamic>() ??
            const <String, dynamic>{},
      ),
      bench: TierBench.fromJson(
        (j['bench'] as Map?)?.cast<String, dynamic>() ??
            const <String, dynamic>{},
      ),
      tiers: tm(j['tiers']),
      override: normalizeTierOverride('${j['override'] ?? 'auto'}'),
    );
  }

  Map<String, dynamic> toJson() => <String, dynamic>{
        'cacheKey': cacheKey,
        'profile': profile.toJson(),
        'bench': bench.toJson(),
        'tiers': tiers,
        'override': override,
      };

  TierState copyWith({
    Map<String, String>? tiers,
    String? override,
  }) =>
      TierState(
        cacheKey: cacheKey,
        profile: profile,
        bench: bench,
        tiers: tiers ?? this.tiers,
        override: override ?? this.override,
      );

  /// Content tier selection (P1/P0).
  ///
  /// [hdr] is true for HDR10/HLG (non-DV) content; DV P5/P8 use their own keys.
  /// [hevc10] is true when the stream is HEVC Main10; content beyond the probed
  /// decode capability (e.g. 4K Main10 on a 1080p-only decoder) falls to L7.
  String tierForContent({
    int? dvProfile,
    bool hdr = false,
    bool hevc10 = false,
    int width = 0,
    int height = 0,
    bool highFps = false,
  }) {
    if (override != 'auto' && kTierLadder.contains(override)) {
      return override;
    }
    if (hevc10 && !profile.hevc10Supports(width, height)) return 'L7';
    if (dvProfile == 5) {
      return tiers[highFps ? 'p5_60' : 'p5_30'] ??
          tiers['p5'] ??
          tiers['sdr'] ??
          'L7';
    }
    if (dvProfile == 8) {
      return tiers[highFps ? 'p8_60' : 'p8'] ??
          tiers['hdr'] ??
          tiers['sdr'] ??
          'L7';
    }
    if (hdr) {
      return tiers[highFps ? 'hdr_60' : 'hdr'] ?? tiers['sdr'] ?? 'L7';
    }
    return tiers['sdr'] ?? 'L7';
  }

  String summary() {
    final t = tiers;
    String m(Map<String, double> mm) => mm.isEmpty
        ? '-'
        : mm.entries
            .map((e) => '${e.key}:${e.value.toStringAsFixed(0)}')
            .join(',');
    return 'sdr=${t['sdr']} hdr=${t['hdr']} hdr_60=${t['hdr_60']} '
        'p8=${t['p8']} p8_60=${t['p8_60']} '
        'p5_30=${t['p5_30']} p5_60=${t['p5_60']} '
        'y2y=${profile.yuvTarget ? 1 : 0} '
        'hw=${profile.hevcHw ? 1 : 0} '
        'h10=${profile.hevc10_1080 ? 1 : 0}/${profile.hevc10_4k ? 1 : 0}(${profile.hevc10State}) '
        'rHdr=${m(bench.realHdr)} rHdr50=${m(bench.realHdr50)} '
        'p5Hdr=${m(bench.realP5Hdr)} p5Hdr50=${m(bench.realP5Hdr50)} '
        'p5Gn=${m(bench.realP5Gn)} p5Gn50=${m(bench.realP5Gn50)} '
        'p5Gpu=${m(bench.realP5)} '
        'lowEnd=${profile.lowEndGpu ? 1 : 0} override=$override';
  }
}

/// Renderer string list of GPUs too weak for libplacebo's 4K Dolby Vision
/// reshape + HDR tone mapping. Kept only as a profile flag / diagnostics: it
/// no longer decides tiers (real benchmark measurements do).
bool isLowEndGpuRenderer(String renderer) {
  final r = renderer.toLowerCase();
  // Mali-G31/G51/G52/G71/G72 are 1-3 core GPUs found on cheap TV boxes.
  if (r.contains('mali-g31') ||
      r.contains('mali-g51') ||
      r.contains('mali-g52') ||
      r.contains('mali-g71') ||
      r.contains('mali-g72') ||
      r.contains('mali-t720') ||
      r.contains('mali-t760') ||
      r.contains('mali-t820') ||
      r.contains('mali-t830')) {
    return true;
  }
  // Adreno 5xx and low-end 6xx (610/612/615/616/618/620) are too slow.
  if (r.contains('adreno (tm) 5')) {
    return true;
  }
  if (r.contains('adreno (tm) 60') ||
      r.contains('adreno (tm) 61') ||
      r.contains('adreno (tm) 62')) {
    return true;
  }
  // PowerVR (cheap boxes / old TVs).
  if (r.contains('powervr')) {
    return true;
  }
  return false;
}

/// HDR direct-output candidate tier (L0-L3) from the real HDR benchmark (`realHdr` for
/// <=30fps content, `realHdr50` for >30fps content). Returns null when the
/// device cannot sustain HDR direct output (caller falls back to the gpu-next
/// SDR tiers / vo_gpu ladder).
///
/// A benchmark that ran but produced no numbers (e.g. the offscreen EGL
/// surface cannot create a PQ/BT.2020 HDR target) counts as "HDR direct not
/// verified" -> null, instead of guessing from the synthetic GL numbers.
String? chooseHdrDirectCandidate(TierProfile p, TierBench b, {required bool high}) {
  if (!hdrDirectOutputEligible(p)) return null;
  final minSide = p.screenW < p.screenH ? p.screenW : p.screenH;
  final m = high ? b.realHdr50 : b.realHdr;
  if (m.isNotEmpty) {
    final r2160 = m['2160'] ?? 0;
    final r1440 = m['1440'] ?? 0;
    if (high) {
      // 50fps clip: zero-drop reports 50. L0/L2 (full pipeline) need >=48;
      // L1/L3 (fast path) need >=30.
      if (minSide >= 2160) {
        if (r2160 >= 48) return 'L0';
        if (r2160 >= 30) return 'L1';
      }
      if (r1440 >= 48) return 'L2';
      if (r1440 >= 30) return 'L3';
      return null;
    }
    if (minSide >= 2160) {
      if (r2160 >= 30) return 'L0';
      if (r2160 >= 24) return 'L1';
    }
    if (r1440 >= 30) return 'L2';
    if (r1440 >= 24) return 'L3';
    return null;
  }
  if (high) return null;
  if (b.realHdrTried) return null; // measured, no numbers -> not verified
  // Never measured (legacy/partial state): synthetic fallback.
  final full2160 = b.full['2160'] ?? 0;
  final fast2160 = b.fast['2160'] ?? 0;
  final full1440 = b.full['1440'] ?? 0;
  final fast1440 = b.fast['1440'] ?? 0;
  if (minSide >= 2160) {
    if (full2160 >= 30) return 'L0';
    if (fast2160 >= 30) return 'L1';
  }
  if (full1440 >= 60) return 'L2';
  if (fast1440 >= 60) return 'L3';
  return null;
}

/// Whether this device can run an HDR direct-output tier (L0-L3). Mirrors
/// [chooseHdrDirectCandidate]; [highFps] selects the 50fps high-frame measurement.
bool hdrDirectCapable(TierProfile p, TierBench b, {bool highFps = false}) =>
    chooseHdrDirectCandidate(p, b, high: highFps) != null;

/// Static requirements for L0-L3: HDR10/HLG display + EGL BT.2020 PQ surface.
bool hdrDirectOutputEligible(TierProfile p) => p.hdrOutput && p.yuvTarget;

/// P5 tier on the HDR direct-output tiers (L0-L3), verified with the P5
/// benchmarks (`realP5Hdr` / `realP5Hdr50`, pass threshold 26 / 48 fps).
String? chooseHdrP5Tier(TierBench b, {required bool high}) {
  final m = high ? b.realP5Hdr50 : b.realP5Hdr;
  final need = high ? kP5NeedHigh : kP5Need;
  for (final t in kHdrDirectTiers) {
    final f = m[t];
    if (f != null && f >= need) return t;
  }
  return null;
}

/// P5 tier on the gpu-next SDR-target tiers (L4a-L5c) from `realP5Gn` /
/// `realP5Gn50`; walks the ladder top->bottom and returns the first measured
/// tier that sustains the target frame rate (26 / 48 fps).
String? chooseGpuNextSdrTier(TierBench b, {required bool high}) {
  final m = high ? b.realP5Gn50 : b.realP5Gn;
  final need = high ? kP5NeedHigh : kP5Need;
  for (final t in kGpuNextSdrTiers) {
    final f = m[t];
    if (f != null && f >= need) return t;
  }
  return null;
}

/// vo_gpu fallback ladder (L6a-L6d) from the P5 vo_gpu measurements keyed by
/// output height (`realP5`: {'1080','720','540','480'}). All L6 tiers cap
/// high-frame sources to 24fps, so the 24fps target ([kP5CapNeed]) applies.
String chooseVogpuTier(TierProfile p, TierBench b) {
  final r = b.realP5;
  if (r.isNotEmpty) {
    if ((r['1080'] ?? 0) >= kP5CapNeed) return 'L6a';
    if ((r['720'] ?? 0) >= kP5CapNeed) return 'L6b';
    if ((r['540'] ?? 0) >= kP5CapNeed) return 'L6c';
    return 'L6d';
  }
  // No vo_gpu P5 measurement (bench skipped / failed): conservative 720p
  // cap-fps tier.
  return 'L6b';
}

TierState buildTierState(TierProfile p, TierBench b, {String override = 'auto'}) {
  final hdr30 = p.hevc10_1080 ? chooseHdrDirectCandidate(p, b, high: false) : null;
  final hdr50 = p.hevc10_1080 ? chooseHdrDirectCandidate(p, b, high: true) : null;
  final gns30 = p.hevc10_1080 ? chooseGpuNextSdrTier(b, high: false) : null;
  final gns50 = p.hevc10_1080 ? chooseGpuNextSdrTier(b, high: true) : null;
  final p5Hdr30 = p.hevc10_1080 ? chooseHdrP5Tier(b, high: false) : null;
  final p5Hdr50 = p.hevc10_1080 ? chooseHdrP5Tier(b, high: true) : null;
  final l6 = chooseVogpuTier(p, b);

  // Non-P5 HDR (HDR10/HLG/P8): L0-L3 HDR direct -> gpu-next SDR -> vo_gpu L6.
  final String hdr = !p.hevc10_1080 ? 'L7' : (hdr30 ?? gns30 ?? l6);
  final String hdr60 = !p.hevc10_1080 ? 'L7' : (hdr50 ?? gns50 ?? l6);
  // P5: HDR direct verified with P5 clips -> gpu-next SDR -> vo_gpu L6.
  final String p5 = !p.hevc10_1080 ? 'L7' : (p5Hdr30 ?? gns30 ?? l6);
  final String p560 = !p.hevc10_1080 ? 'L7' : (p5Hdr50 ?? gns50 ?? l6);
  // SDR playback itself ignores tiers; sdr just records the best measured
  // pipeline family for diagnostics.
  final String sdr = hdr30 ?? gns30 ?? l6;
  return TierState(
    cacheKey: p.cacheKey,
    profile: p,
    bench: b,
    tiers: <String, String>{
      'sdr': sdr,
      'hdr': hdr,
      'hdr_60': hdr60,
      'p8': hdr,
      'p8_60': hdr60,
      'p5_30': p5,
      'p5_60': p560,
    },
    override: normalizeTierOverride(override),
  );
}

/// Next lower tier in the ladder. L6d (480p) and L7 (software decode, 540p)
/// are floors: L6d does not step into L7 and L7 stays at L7.
String nextLowerTier(String tier) {
  // Runtime downgrade skips jumps that do not actually get lighter:
  //  - L3 (1440 fast HDR) -> L5a (1080 fast SDR): same fast DV path, 56%
  //    pixels, SDR surface. L4a (1440 full SDR) is heavier than L3 fast.
  //  - L5c (720 fast gpu-next) -> L6b (720 vo_gpu capFps): same resolution,
  //    lighter single-pass pipeline. L6a (1080 vo_gpu) has 2.25x pixels.
  switch (tier) {
    case 'L3':
      return 'L5a';
    case 'L5c':
      return 'L6b';
    case 'L6d':
    case 'L7':
      return tier;
  }
  final i = kTierLadder.indexOf(tier);
  if (i < 0) return 'L7';
  return i + 1 < kTierLadder.length ? kTierLadder[i + 1] : tier;
}

TierState? parseTierState(String raw) {
  if (raw.trim().isEmpty) return null;
  try {
    final j = jsonDecode(raw);
    if (j is Map) {
      return TierState.fromJson(j.cast<String, dynamic>());
    }
  } catch (_) {}
  return null;
}
