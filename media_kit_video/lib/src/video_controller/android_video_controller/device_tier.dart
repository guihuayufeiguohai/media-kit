/// Auto device tier: profile + synthetic benchmark -> score -> tier
/// (see 项目文档/14-安卓低端电视DV与档位方案.md).
///
/// No phone/CPU model names are used for the decision; only measured
/// capability flags, GPU frame throughput and copy bandwidth.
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
  'L5d',
  'L5e',
  'L6a',
  'L6b',
  'L6ba',
  'L6c',
  'L7',
];

const List<String> kTierChoices = <String>['auto', ...kTierLadder];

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
  final bool hevcMain10;
  final bool surface;
  final bool p010;
  final bool nv12;
  final bool dvDecoder;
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
    this.surface = false,
    this.p010 = false,
    this.nv12 = false,
    this.dvDecoder = false,
    this.lowEndGpu = false,
    this.hdrOutput = false,
  });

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
      surface: b('surface'),
      p010: b('p010'),
      nv12: b('nv12'),
      dvDecoder: b('dvDecoder'),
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
        'surface': surface,
        'p010': p010,
        'nv12': nv12,
        'dvDecoder': dvDecoder,
        'lowEndGpu': lowEndGpu,
        'hdrOutput': hdrOutput,
      };

  String get cacheKey =>
      '$renderer|$sdkInt|$appVersionCode|low=${lowEndGpu ? 1 : 0}'
      '|hdr=${hdrOutput ? 1 : 0}|tl=6';
}

class TierBench {
  final Map<String, double> fast;
  final Map<String, double> full;
  final double nv12MemcpyFps4k;
  final double p010MemcpyFps4k;
  final double nv12UploadFps4k;
  final double p010UploadFps4k;
  final String error;

  const TierBench({
    this.fast = const <String, double>{},
    this.full = const <String, double>{},
    this.nv12MemcpyFps4k = 0,
    this.p010MemcpyFps4k = 0,
    this.nv12UploadFps4k = 0,
    this.p010UploadFps4k = 0,
    this.error = '',
  });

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
        'bandwidth': <String, dynamic>{
          'nv12MemcpyFps4k': nv12MemcpyFps4k,
          'p010MemcpyFps4k': p010MemcpyFps4k,
          'nv12UploadFps4k': nv12UploadFps4k,
          'p010UploadFps4k': p010UploadFps4k,
        },
        if (error.isNotEmpty) 'error': error,
      };
}

class TierScores {
  final double gpuFast;
  final double gpuFull;
  final double decode;
  final double bandwidth;
  final double system;
  final double total;

  const TierScores({
    this.gpuFast = 0,
    this.gpuFull = 0,
    this.decode = 0,
    this.bandwidth = 0,
    this.system = 0,
    this.total = 0,
  });

  factory TierScores.fromJson(Map<String, dynamic> j) => TierScores(
        gpuFast: (j['gpuFast'] as num?)?.toDouble() ?? 0,
        gpuFull: (j['gpuFull'] as num?)?.toDouble() ?? 0,
        decode: (j['decode'] as num?)?.toDouble() ?? 0,
        bandwidth: (j['bandwidth'] as num?)?.toDouble() ?? 0,
        system: (j['system'] as num?)?.toDouble() ?? 0,
        total: (j['total'] as num?)?.toDouble() ?? 0,
      );

  Map<String, dynamic> toJson() => <String, dynamic>{
        'gpuFast': gpuFast,
        'gpuFull': gpuFull,
        'decode': decode,
        'bandwidth': bandwidth,
        'system': system,
        'total': total,
      };
}

/// Runtime preset derived from a tier id.
class TierPreset {
  final String tier;
  final String vo; // 'gpu-next' or 'gpu'
  final String outputMode; // '1440' / '1080' / '720' / '540'
  final bool fastPath; // gpu-next DV fast path on
  final bool forceSdr;
  final bool p5Copy; // true = force mediacodec-copy for P5; false = Y2Y first, copy on failure
  // True HDR10 direct output: BT.2020 PQ EGL surface (10-bit) + PQ/BT.2020 target.
  final bool hdrOutput;
  // vo_gpu P5 LUT shader fast path (PQ EOTF + gamma2.2 via 1D LUTs, no pow).
  final bool lutFast;

  const TierPreset({
    required this.tier,
    required this.vo,
    required this.outputMode,
    required this.fastPath,
    required this.forceSdr,
    required this.p5Copy,
    this.hdrOutput = false,
    this.lutFast = false,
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
    case 'L4b':
      return TierPreset(
        tier: tier,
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
        fastPath: true,
        forceSdr: true,
        p5Copy: false,
      );
    case 'L5a':
    case 'L5b':
      return TierPreset(
        tier: tier,
        vo: 'gpu-next',
        outputMode: '1080',
        fastPath: true,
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
    case 'L5d':
      return const TierPreset(
        tier: 'L5d',
        vo: 'gpu-next',
        outputMode: '540',
        fastPath: true,
        forceSdr: true,
        p5Copy: false,
      );
    case 'L5e':
      return const TierPreset(
        tier: 'L5e',
        vo: 'gpu-next',
        outputMode: '480',
        fastPath: true,
        forceSdr: true,
        p5Copy: false,
      );
    case 'L6a':
      // L6a: same vo_gpu 720p path as L6b; P5 also tries Y2Y first and only
      // falls back to mediacodec-copy when Y2Y is unavailable / fails.
      return const TierPreset(
        tier: 'L6a',
        vo: 'gpu',
        outputMode: '720',
        fastPath: false,
        forceSdr: true,
        p5Copy: false,
      );
    case 'L6b':
      // L6b: legacy vo_gpu + Y2Y zero-copy P5/P8 (no AVFrame memcpy) with the
      // direct single-pass output and cheap mobius tone map. On the Mali-G31
      // TV this plays P5/P8 4K at 720p at a steady 24fps (0 frame drops);
      // falls back to mediacodec-copy at runtime if Y2Y fails to initialize.
      return const TierPreset(
        tier: 'L6b',
        vo: 'gpu',
        outputMode: '720',
        fastPath: false,
        forceSdr: true,
        p5Copy: false,
      );
    case 'L6ba':
      // L6ba: 720p "extreme" vo_gpu tier: Y2Y zero-copy (8-bit path included),
      // direct single-pass output, mobius, and LUT-based PQ EOTF / gamma
      // (no per-channel pow) for P5.
      return const TierPreset(
        tier: 'L6ba',
        vo: 'gpu',
        outputMode: '720',
        fastPath: false,
        forceSdr: true,
        p5Copy: false,
        lutFast: true,
      );
    case 'L6c':
      return const TierPreset(
        tier: 'L6c',
        vo: 'gpu',
        outputMode: '540',
        fastPath: false,
        forceSdr: true,
        p5Copy: false,
      );
    default:
      // L7: fallback tier; P5 still prefers Y2Y (gpu-next supports it) and
      // falls back to mediacodec-copy on devices without Y2Y or on failure.
      return const TierPreset(
        tier: 'L7',
        vo: 'gpu-next',
        outputMode: '720',
        fastPath: true,
        forceSdr: true,
        p5Copy: false,
      );
  }
}

class TierState {
  final String cacheKey;
  final TierProfile profile;
  final TierBench bench;
  final TierScores scores;
  final Map<String, String> tiers; // sdr / hdr / p8 / p5
  final String override; // 'auto' or tier id

  const TierState({
    required this.cacheKey,
    required this.profile,
    required this.bench,
    required this.scores,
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
      scores: TierScores.fromJson(
        (j['scores'] as Map?)?.cast<String, dynamic>() ??
            const <String, dynamic>{},
      ),
      tiers: tm(j['tiers']),
      override: '${j['override'] ?? 'auto'}',
    );
  }

  Map<String, dynamic> toJson() => <String, dynamic>{
        'cacheKey': cacheKey,
        'profile': profile.toJson(),
        'bench': bench.toJson(),
        'scores': scores.toJson(),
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
        scores: scores,
        tiers: tiers ?? this.tiers,
        override: override ?? this.override,
      );

  String tierForContent({int? dvProfile}) {
    if (override != 'auto' && kTierLadder.contains(override)) {
      return override;
    }
    if (dvProfile == 5) return tiers['p5'] ?? tiers['sdr'] ?? 'L7';
    if (dvProfile == 8) return tiers['p8'] ?? tiers['sdr'] ?? 'L7';
    return tiers['sdr'] ?? 'L7';
  }

  String summary() {
    final t = tiers;
    return 'score=${scores.total.toStringAsFixed(0)} '
        '(gpu=${(scores.gpuFast + scores.gpuFull).toStringAsFixed(0)} '
        'dec=${scores.decode.toStringAsFixed(0)} '
        'bw=${scores.bandwidth.toStringAsFixed(0)} '
        'sys=${scores.system.toStringAsFixed(0)}) '
        'sdr=${t['sdr']} p8=${t['p8']} p5=${t['p5']} '
        'y2y=${profile.yuvTarget ? 1 : 0} '
        'dv=${profile.dvDecoder ? 1 : 0} '
        'override=$override';
  }
}

double _gpuPointsFor(Map<String, double> fps, String res) {
  final f = fps[res] ?? 0;
  const table = <String, List<int>>{
    '2160': <int>[25, 22, 18],
    '1440': <int>[19, 16, 13],
    '1080': <int>[13, 10, 8],
    '720': <int>[7, 4, 3],
  };
  final t = table[res]!;
  if (f >= 60) return t[0].toDouble();
  if (f >= 30) return t[1].toDouble();
  if (f >= 24) return t[2].toDouble();
  return 0;
}

double _gpuScore(Map<String, double> fps) {
  double best = 0;
  for (final r in const <String>['2160', '1440', '1080', '720']) {
    final p = _gpuPointsFor(fps, r);
    if (p > best) best = p;
  }
  return best;
}

TierScores computeTierScores(TierProfile p, TierBench b) {
  final gpuFast = _gpuScore(b.fast);
  final gpuFull = _gpuScore(b.full);

  double decode = 0;
  if (p.hevcMain10) decode += 8;
  if (p.yuvTarget) decode += 7;
  if (p.oesExternal) decode += 4;
  if (p.p010) decode += 3;
  if (p.nv12) decode += 3;

  double bandwidth = 0;
  final nv = b.nv12UploadFps4k;
  bandwidth += nv >= 60 ? 8 : (nv >= 30 ? 6 : (nv >= 24 ? 4 : 0));
  final pp = b.p010UploadFps4k;
  bandwidth += pp >= 60 ? 7 : (pp >= 30 ? 5 : (pp >= 24 ? 2 : 0));

  double system = 0;
  system += p.ramMb >= 4096 ? 4 : (p.ramMb >= 2048 ? 2 : 0);
  system += p.cpuCores >= 8 ? 3 : (p.cpuCores >= 4 ? 2 : 1);
  final longSide = p.screenW >= p.screenH ? p.screenW : p.screenH;
  if (longSide >= 2560 && p.refreshHz >= 58) {
    system += 3;
  } else if (longSide >= 1920 && p.refreshHz >= 58) {
    system += 2;
  } else {
    system += 1;
  }

  final total = gpuFast + gpuFull + decode + bandwidth + system;
  return TierScores(
    gpuFast: gpuFast,
    gpuFull: gpuFull,
    decode: decode,
    bandwidth: bandwidth,
    system: system,
    total: total,
  );
}

String chooseSdrTier(TierProfile p, TierBench b) {
  if (!p.hevcMain10) return 'L7';
  // Low-end TV GPUs (Mali-G31/G51/G52, Adreno 5xx/60x, PowerVR): the
  // synthetic benchmark overestimates real libplacebo cost badly (e.g. a
  // Mali-G31 TV scored fast 1440p=68fps). Real playback on that TV measured:
  // gpu-next SDR 720p ~25fps (smooth); gpu-next P5 fast path 720p ~18fps /
  // 540p ~22fps / 480p ~24fps. SDR stays on gpu-next 720p (L5c); P5/HDR/P8
  // use L6b (legacy vo_gpu + Y2Y zero-copy + direct single-pass output +
  // mobius tone map), which measured 24fps with 0 drops at 720p.
  if (p.lowEndGpu) return 'L5c';
  // HDR direct output tiers (L0-L3): only when the device has an HDR10/HLG
  // display and EGL BT.2020 PQ surface support (plus Y2Y for zero-copy).
  if (p.hdrOutput && p.yuvTarget) {
    final full2160 = b.full['2160'] ?? 0;
    final fast2160 = b.fast['2160'] ?? 0;
    final full1440 = b.full['1440'] ?? 0;
    final fast1440 = b.fast['1440'] ?? 0;
    final minSide = p.screenW < p.screenH ? p.screenW : p.screenH;
    if (minSide >= 2160) {
      if (full2160 >= 30) return 'L0';
      if (fast2160 >= 30) return 'L1';
    }
    if (full1440 >= 60) return 'L2';
    if (fast1440 >= 60) return 'L3';
  }
  final f1440 = b.fast['1440'] ?? 0;
  final f1080 = b.fast['1080'] ?? 0;
  final f720 = b.fast['720'] ?? 0;
  final y2y = p.yuvTarget;
  if (f1440 >= 60) return y2y ? 'L4a' : 'L4b';
  if (f1080 >= 60) return y2y ? 'L4c' : 'L5a';
  if (f1080 >= 30) return 'L5b';
  if (f720 >= 30) return 'L5c';
  if (f720 >= 24) return 'L6a';
  if (f720 >= 10) return 'L6c';
  return 'L7';
}

String chooseP5Tier(TierProfile p, TierBench b, String sdrTier) {
  if (!p.hevcMain10) return 'L7';
  // Low-end TV GPUs: L6ba (vo_gpu + Y2Y zero-copy, 8-bit Y2Y path, single-pass
  // direct output, mobius, LUT PQ/gamma shader) is the 720p extreme tier;
  // measured 24fps / 0 drops on the Mali-G31 TV. If it ever drops frames at
  // runtime the downgrade monitor falls back to L5e (gpu-next 480p).
  if (p.lowEndGpu) return 'L6ba';
  final copyFps = p.p010 ? b.p010UploadFps4k : b.nv12UploadFps4k;
  var t = sdrTier;
  // Without Y2Y, P5 must go through copy-back; if 4K copy cannot sustain
  // 24fps, cap at the 720p legacy-vo_gpu tier (L6a).
  if (!p.yuvTarget && copyFps > 0 && copyFps < 24) {
    final cur = kTierLadder.indexOf(t);
    final cap = kTierLadder.indexOf('L6a');
    if (cur >= 0 && cur < cap) t = 'L6a';
  }
  return t;
}

TierState buildTierState(TierProfile p, TierBench b, {String override = 'auto'}) {
  final scores = computeTierScores(p, b);
  String sdr;
  if (b.error.isNotEmpty || (b.fast.isEmpty && b.full.isEmpty)) {
    // Benchmark failed (e.g. no ES3 context): be conservative.
    sdr = p.hevcMain10 ? 'L6a' : 'L7';
  } else {
    sdr = chooseSdrTier(p, b);
  }
  final p5 = chooseP5Tier(p, b, sdr);
  // Low-end: P8/HDR also run real-time at 720p on L6b (vo_gpu + Y2Y +
  // direct output + mobius), same as P5.
  final hdr = p.lowEndGpu ? 'L6b' : sdr;
  return TierState(
    cacheKey: p.cacheKey,
    profile: p,
    bench: b,
    scores: scores,
    tiers: <String, String>{
      'sdr': sdr,
      'hdr': hdr,
      'p8': hdr,
      'p5': p5,
    },
    override: override,
  );
}

String nextLowerTier(String tier) {
  // L5e (gpu-next fast 480p) is the floor for auto downgrades. L6b
  // (vo_gpu + Y2Y 720p) drops straight to L5e when it cannot keep up, since
  // the tiers below it (L6c/L7) are not real-time on low-end Mali TVs.
  if (tier == 'L5e' || tier == 'L6b' || tier == 'L6ba') return 'L5e';
  final i = kTierLadder.indexOf(tier);
  if (i < 0) return 'L7';
  return i + 1 < kTierLadder.length ? kTierLadder[i + 1] : 'L7';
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
