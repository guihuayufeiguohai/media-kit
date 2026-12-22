import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;

import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import 'package:flutter/scheduler.dart';
import 'package:flutter/services.dart';
import 'package:media_kit/media_kit.dart';
import 'package:media_kit_video/media_kit_video.dart';
import 'package:path_provider/path_provider.dart';
import 'package:share_plus/share_plus.dart';

/// Global log sink: writes to `<documents>/media_kit_simple.log` and can be
/// shared from the player screen.
final LogWriter log = LogWriter();

/// UI frame statistics (build/raster spans) so navigation & playback jank can
/// be correlated with the mpv log.
final FrameStats frameStats = FrameStats();

Future<String?> _findAutoplayFile() async {
  try {
    final dir = await getExternalStorageDirectory();
    if (dir == null) {
      return null;
    }
    // 仅调试用：开机自动起播由一次性标记文件 `files/autoplay` 触发
    // （用 `adb shell touch .../files/autoplay` 发命令，或把目标视频路径
    // 写进标记文件）。标记被消费后立即删除，之后普通启动只进文件列表，
    // 不会每次都弹出播放器。
    final marker = File('${dir.path}/autoplay');
    if (!await marker.exists()) {
      return null;
    }
    String? target;
    try {
      final raw = (await marker.readAsString()).trim();
      if (raw.isNotEmpty && File(raw).existsSync()) {
        target = raw;
      }
    } catch (_) {}
    if (target == null) {
      log.write('autoplay scan ${dir.path}');
      for (final e in dir.listSync()) {
        if (e is File && e.path.toLowerCase().endsWith('.mp4')) {
          target = e.path;
          break;
        }
      }
    }
    // 一次性：消费后删掉标记，避免每次启动都自动弹出播放器。
    try {
      await marker.delete();
    } catch (_) {}
    if (target != null) {
      log.write('autoplay marker consumed -> $target');
    }
    return target;
  } catch (error) {
    log.write('autoplay scan failed: $error');
  }
  return null;
}

/// Best-effort fast probe of a local MP4: walks the top-level boxes to the
/// `moov` box, then looks for Dolby Vision configuration (`dvcC`/`dvvC`, the
/// profile is 5 or 8) and an HDR transfer in `colr`/`nclx` (PQ = 16, HLG = 18).
/// Returns `(isHdr, dvProfile)`; anything unknown (MKV, missing boxes, IO
/// errors) returns `(false, 0)` and the runtime metadata detection in
/// AndroidVideoController stays the source of truth.
(bool, int) probeMp4Hdr(String path) {
  try {
    final file = File(path);
    if (!file.existsSync()) return (false, 0);
    final raf = file.openSync();
    try {
      final fileLen = raf.lengthSync();
      var pos = 0;
      var steps = 0;
      int moovStart = -1;
      var moovSize = 0;
      while (pos + 8 <= fileLen && steps++ < 512) {
        raf.setPositionSync(pos);
        final head = raf.readSync(16);
        if (head.length < 8) break;
        var size = (head[0] << 24) | (head[1] << 16) | (head[2] << 8) | head[3];
        final type = String.fromCharCodes(head.sublist(4, 8));
        var headerLen = 8;
        if (size == 1) {
          if (head.length < 16) break;
          final hi = (head[8] << 24) | (head[9] << 16) | (head[10] << 8) | head[11];
          final lo = (head[12] << 24) | (head[13] << 16) | (head[14] << 8) | head[15];
          size = (hi << 32) | lo;
          headerLen = 16;
        } else if (size == 0) {
          size = fileLen - pos;
        }
        if (size < headerLen) break;
        if (type == 'moov') {
          moovStart = pos + headerLen;
          moovSize = size - headerLen;
          break;
        }
        pos += size;
      }
      if (moovStart < 0 || moovSize <= 0 || moovSize > 32 * 1024 * 1024) {
        return (false, 0);
      }
      raf.setPositionSync(moovStart);
      final data = raf.readSync(moovSize);
      var dv = false;
      var profile = 0;
      var hdr = false;
      for (var i = 0; i + 8 <= data.length; i++) {
        final fourcc = String.fromCharCodes(data.sublist(i, i + 4));
        if (fourcc == 'dvcC' || fourcc == 'dvvC') {
          if (i + 8 <= data.length) {
            dv = true;
            // payload: major(1) minor(1) profile(7 bits)+level(6)...
            final p = data[i + 6] >> 1;
            if (p > 0 && p < 16) profile = p;
          }
        } else if (fourcc == 'colr') {
          if (i + 12 <= data.length &&
              data[i + 4] == 0x6e &&
              data[i + 5] == 0x63 &&
              data[i + 6] == 0x6c &&
              data[i + 7] == 0x78) {
            final trc = (data[i + 10] << 8) | data[i + 11];
            if (trc == 16 || trc == 18) hdr = true;
          }
        }
      }
      if (dv) hdr = true;
      return (hdr, profile);
    } finally {
      raf.closeSync();
    }
  } catch (_) {
    return (false, 0);
  }
}

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
  // Never let a native library load failure leave the app on a blank white
  // launch screen (seen on Android 7.1 / OPPO R9s): keep an error message and
  // still render the home UI so the reason is visible and a log can be saved.
  String? initError;
  try {
    MediaKit.ensureInitialized();
  } catch (e) {
    initError = 'MediaKit 初始化失败: $e';
    debugPrint('media_kit_simple: $initError');
  }
  try {
    await log.start();
  } catch (e) {
    debugPrint('media_kit_simple: log.start failed: $e');
  }
  if (initError != null) {
    log.write(initError);
  }
  SchedulerBinding.instance.addTimingsCallback(frameStats.add);
  Timer.periodic(const Duration(seconds: 1), (_) {
    final summary = frameStats.take();
    if (summary.isNotEmpty) {
      log.write('ui $summary');
    }
  });
  String? autoplayPath;
  try {
    autoplayPath = await _findAutoplayFile();
  } catch (_) {}
  if (autoplayPath != null) {
    log.write('autoplay file=$autoplayPath');
  }
  runApp(SimpleApp(autoplayPath: autoplayPath, initError: initError));
}

const _channel = MethodChannel('media_kit_simple/storage');

Future<bool> ensureStoragePermission() async {
  try {
    return await _channel.invokeMethod('requestStoragePermission') ?? false;
  } catch (_) {
    return true;
  }
}

class LogWriter {
  IOSink? _sink;
  String path = '';
  int _bytes = 0;

  static const int maxBytes = 16 * 1024 * 1024;

  Future<void> start() async {
    try {
      final directory = await getApplicationDocumentsDirectory();
      final file = File('${directory.path}/media_kit_simple.log');
      if (await file.exists()) {
        final previous = File(
          '${directory.path}/media_kit_simple.previous.log',
        );
        if (await previous.exists()) {
          await previous.delete();
        }
        await file.rename(previous.path);
      }
      _sink = file.openWrite();
      path = file.path;
      write('=== media_kit_simple log start ===');
      write(
        'platform=${Platform.operatingSystem} '
        '${Platform.operatingSystemVersion}',
      );
    } catch (error) {
      debugPrint('log start failed: $error');
    }
  }

  void write(String line) {
    if (_bytes > maxBytes) {
      return;
    }
    final now = DateTime.now();
    final hh = now.hour.toString().padLeft(2, '0');
    final mm = now.minute.toString().padLeft(2, '0');
    final ss = now.second.toString().padLeft(2, '0');
    final ms = now.millisecond.toString().padLeft(3, '0');
    final timestamp = '$hh:$mm:$ss.$ms';
    final text = '$timestamp $line';
    _bytes += text.length + 1;
    _sink?.writeln(text);
    debugPrint(text);
  }

  Future<void> flush() async {
    try {
      await _sink?.flush();
    } catch (_) {}
  }

  Future<String> read() async {
    await flush();
    try {
      final file = File(path);
      if (!await file.exists()) {
        return '';
      }
      final length = await file.length();
      const limit = 2 * 1024 * 1024;
      final start = length > limit ? length - limit : 0;
      final handle = await file.open();
      try {
        await handle.setPosition(start);
        final bytes = await handle.read(length - start);
        return String.fromCharCodes(bytes);
      } finally {
        await handle.close();
      }
    } catch (error) {
      return 'log read failed: $error';
    }
  }
}

class FrameStats {
  int frames = 0;
  int slow = 0;
  int worstBuildUs = 0;
  int worstRasterUs = 0;
  int worstTotalUs = 0;

  void add(List<FrameTiming> timings) {
    for (final timing in timings) {
      frames++;
      final build = timing.buildDuration.inMicroseconds;
      final raster = timing.rasterDuration.inMicroseconds;
      final total = timing.totalSpan.inMicroseconds;
      if (total > 16667) {
        slow++;
      }
      worstBuildUs = math.max(worstBuildUs, build);
      worstRasterUs = math.max(worstRasterUs, raster);
      worstTotalUs = math.max(worstTotalUs, total);
    }
  }

  String take() {
    if (frames == 0) {
      return '';
    }
    int ms(int us) => (us / 1000).round();
    final summary =
        'frames=$frames slow=$slow worst(build=${ms(worstBuildUs)}ms '
        'raster=${ms(worstRasterUs)}ms total=${ms(worstTotalUs)}ms)';
    frames = 0;
    slow = 0;
    worstBuildUs = 0;
    worstRasterUs = 0;
    worstTotalUs = 0;
    return summary;
  }
}

class SimpleApp extends StatelessWidget {
  const SimpleApp({super.key, this.autoplayPath, this.initError});

  final String? autoplayPath;
  final String? initError;

  @override
  Widget build(BuildContext context) {
    return MaterialApp(
      title: 'media_kit simple',
      debugShowCheckedModeBanner: false,
      theme: ThemeData.dark(useMaterial3: true),
      home: HomeScreen(autoplayPath: autoplayPath, initError: initError),
    );
  }
}

class HomeScreen extends StatefulWidget {
  const HomeScreen({super.key, this.autoplayPath, this.initError});

  final String? autoplayPath;
  final String? initError;

  @override
  State<HomeScreen> createState() => _HomeScreenState();
}

class _HomeScreenState extends State<HomeScreen> {
  final List<String> files = [];

  @override
  void initState() {
    super.initState();
    final p = widget.autoplayPath;
    if (p != null) {
      WidgetsBinding.instance.addPostFrameCallback((_) => open(p));
    }
  }

  Future<void> import() async {
    // 电视（Android TV）没有 DocumentsUI，系统选择器点击无效 → 直接走内置列表。
    // 手机：系统文件选择器优先（SAF 可访问任意位置），用户取消后再回退列表。
    // 两者互斥（用 leanback 特性判定），避免 SAF 弹窗和 bottom sheet 叠加卡死。
    try {
      final isTv = await _channel.invokeMethod('isTv') ?? false;
      if (!isTv) {
        final result = await FilePicker.pickFiles(type: FileType.any);
        final path = result?.files.firstOrNull?.path;
        if (path != null) {
          log.write('import path=$path');
          setState(() => files.insert(0, path));
          open(path);
          return;
        }
      }
    } catch (_) {}
    await _browse();
  }

  static const _videoExts = {
    '.mp4', '.mkv', '.ts', '.m2ts', '.avi', '.mov',
    '.webm', '.flv', '.m4v', '.mts', '.mpg', '.mpeg', '.vob', '.3gp',
  };

  List<String> _scanVideos() {
    final out = <String>[];
    final roots = <String>{};
    try {
      final storage = Directory('/storage');
      if (storage.existsSync()) {
        for (final e in storage.listSync()) {
          if (e is Directory) {
            final n = e.path.split('/').last;
            if (n == 'emulated' || n == 'self') continue;
            roots.add(e.path); // 外部挂载点（U 盘 / SD 卡）
          }
        }
      }
    } catch (_) {}
    roots.add('/storage/emulated/0');

    void scan(Directory dir, int depth) {
      if (depth > 3 || out.length >= 300) return;
      try {
        for (final e in dir.listSync()) {
          if (out.length >= 300) return;
          if (e is File) {
            final name = e.path.toLowerCase();
            if (_videoExts.any(name.endsWith)) {
              out.add(e.path);
            }
          } else if (e is Directory) {
            final n = e.path.split('/').last;
            if (n.startsWith('.') || n == 'Android') continue;
            scan(e, depth + 1);
          }
        }
      } catch (_) {}
    }

    for (final r in roots) {
      final d = Directory(r);
      if (d.existsSync()) {
        scan(d, 0);
      }
    }
    out.sort();
    return out;
  }

  Future<void> _browse() async {
    await ensureStoragePermission();
    final list = _scanVideos();
    if (!mounted) return;
    if (list.isEmpty) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('未找到视频文件，请确认文件在 /sdcard 或 U 盘根目录')),
      );
      return;
    }
    await showModalBottomSheet(
      context: context,
      isScrollControlled: true,
      builder: (_) => DraggableScrollableSheet(
        expand: false,
        initialChildSize: 0.7,
        builder: (_, controller) => ListView.builder(
          controller: controller,
          itemCount: list.length,
          itemBuilder: (_, i) {
            final p = list[i];
            return ListTile(
              leading: const Icon(Icons.movie),
              title: Text(p.split('/').last, maxLines: 1, overflow: TextOverflow.ellipsis),
              subtitle: Text(p, maxLines: 1, overflow: TextOverflow.ellipsis),
              onTap: () {
                Navigator.of(context).pop();
                log.write('browse path=$p');
                setState(() => files.insert(0, p));
                open(p);
              },
            );
          },
        ),
      ),
    );
  }

  void open(String path) {
    Navigator.of(context).push(
      MaterialPageRoute(
        builder: (_) => PlayerScreen(path: path),
      ),
    );
  }

  Future<void> export() async {
    await log.flush();
    final src = File(log.path);
    if (!await src.exists()) {
      return;
    }
    // 电视上 share_plus 分享弹不出系统面板，改成直接保存到公共 Download 目录，
    // 用户用文件管理器（或插 U 盘）即可取走日志。
    await ensureStoragePermission();
    final ts = DateTime.now().millisecondsSinceEpoch;
    final candidates = <String>[
      '/storage/emulated/0/Download/media_kit_simple_$ts.log',
      '/storage/emulated/0/media_kit_simple_$ts.log',
    ];
    // app 专属目录无需任何权限，作为最后兜底。
    try {
      final ext = await getExternalStorageDirectory();
      if (ext != null) {
        candidates.add('${ext.path}/media_kit_simple_$ts.log');
      }
    } catch (_) {}
    String? saved;
    String? err;
    for (final dest in candidates) {
      try {
        await src.copy(dest);
        saved = dest;
        break;
      } catch (e) {
        err = '$e';
      }
    }
    if (!mounted) return;
    if (saved != null) {
      final bytes = await src.length();
      log.write('log saved to $saved');
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text('日志已保存:\n$saved\n($bytes 字节)'),
          duration: const Duration(seconds: 6),
        ),
      );
    } else {
      log.write('log save failed: $err');
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text('保存失败: $err')),
      );
    }
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(
        title: const Text('最小播放器'),
        actions: [
          IconButton(
            onPressed: export,
            tooltip: '导出日志',
            icon: const Icon(Icons.ios_share),
          ),
        ],
      ),
      floatingActionButton: FloatingActionButton.extended(
        onPressed: import,
        icon: const Icon(Icons.video_file),
        label: const Text('导入视频'),
      ),
      body: Column(
        children: [
          if (widget.initError != null)
            Container(
              width: double.infinity,
              color: Colors.red.shade900,
              padding: const EdgeInsets.all(12),
              child: SelectableText(
                widget.initError!,
                style: const TextStyle(color: Colors.white, fontSize: 13),
              ),
            ),
          Expanded(
            child: files.isEmpty
                ? const Center(child: Text('点右下角导入一个本地视频'))
                : ListView.builder(
              itemCount: files.length,
              itemBuilder: (context, index) {
                final path = files[index];
                final name = path.split('/').last;
                return ListTile(
                  leading: const Icon(Icons.movie),
                  title: Text(
                    name,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                  ),
                  subtitle: Text(
                    path,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                  ),
                  onTap: () => open(path),
                );
              },
            ),
          ),
        ],
      ),
    );
  }
}

class PlayerScreen extends StatefulWidget {
  const PlayerScreen({super.key, required this.path});

  final String path;

  @override
  State<PlayerScreen> createState() => _PlayerScreenState();
}

/// 系统占用采样：进程 CPU、GPU（高通 kgsl）、进程内存。
class SystemStats {
  int? _lastCpuTicks;
  int? _lastMs;
  int? _lastGpuBusy;
  int? _lastGpuTotal;
  String? _lastGpu;

  Future<Map<String, String>> sample() async {
    final out = <String, String>{};
    final now = DateTime.now().millisecondsSinceEpoch;

    // CPU: /proc/self/stat 的 utime+stime（单位 jiffies，USER_HZ=100）。
    // 差值按单核 100% 计算，再除以逻辑核数，得到整机 CPU 占比（0-100%）。
    try {
      final stat = await File('/proc/self/stat').readAsString();
      final rp = stat.lastIndexOf(')');
      final parts = stat.substring(rp + 2).split(' ');
      final ticks = int.parse(parts[11]) + int.parse(parts[12]);
      if (_lastCpuTicks != null && _lastMs != null && now > _lastMs!) {
        final dt = (now - _lastMs!) / 1000.0;
        final cores = Platform.numberOfProcessors;
        final single = (ticks - _lastCpuTicks!) / 100.0 / dt * 100.0;
        final pct = (single / cores).clamp(0.0, 100.0);
        out['cpu'] = '${pct.toStringAsFixed(1)}%';
      } else {
        out['cpu'] = '...';
      }
      _lastCpuTicks = ticks;
    } catch (_) {
      out['cpu'] = 'n/a';
    }

    // 内存: 进程 VmRSS。
    try {
      final status = await File('/proc/self/status').readAsString();
      final m = RegExp(r'VmRSS:\s+(\d+)\s+kB').firstMatch(status);
      if (m != null) {
        final rssMb = int.parse(m.group(1)!) / 1024.0;
        out['mem'] = '${rssMb.toStringAsFixed(0)} MB';
      } else {
        out['mem'] = 'n/a';
      }
    } catch (_) {
      out['mem'] = 'n/a';
    }

    // GPU: 高通 kgsl 的 gpubusy（busy total 两个计数），算差值占比。
    try {
      final raw =
          (await File('/sys/class/kgsl/kgsl-3d0/gpubusy').readAsString())
              .trim();
      final p = raw.split(RegExp(r'\s+'));
      if (p.length >= 2) {
        final busy = int.parse(p[0]);
        final total = int.parse(p[1]);
        if (_lastGpuBusy != null && _lastGpuTotal != null) {
          final db = busy - _lastGpuBusy!;
          final dt = total - _lastGpuTotal!;
          // busy/total 两个计数偶发不同步（db < 0 或 dt <= 0），
          // 这一拍直接沿用上次结果，避免出现负数/异常值。
          if (dt > 0 && db >= 0) {
            final pct = (db / dt * 100.0).clamp(0.0, 100.0);
            _lastGpu = '${pct.toStringAsFixed(1)}%';
          }
        }
        // gpubusy 计数更新频率低于 1s，没变时沿用上次结果。
        out['gpu'] = _lastGpu ?? '...';
        _lastGpuBusy = busy;
        _lastGpuTotal = total;
      } else {
        out['gpu'] = 'n/a';
      }
    } catch (_) {
      out['gpu'] = 'n/a';
    }

    _lastMs = now;
    return out;
  }
}

class _PlayerScreenState extends State<PlayerScreen> {
  late final Player player = Player(
    configuration: const PlayerConfiguration(logLevel: MPVLogLevel.warn),
  );
  late final VideoController controller = VideoController(
    player,
    configuration: const VideoControllerConfiguration(
      enableHardwareAcceleration: true,
    ),
  );

  final SystemStats _sysStats = SystemStats();
  final Map<String, String> stats = {};
  final List<StreamSubscription> subscriptions = [];
  Timer? timer;
  String _outputMode = 'auto';
  String _voChoice = 'auto';
  String _hwdecChoice = 'auto';
  String _pixelFormatChoice = 'auto';
  String _colorChoice = 'auto';
  String _doviFastPathChoice = 'basic';
  String _tierOverrideChoice = 'auto';
  String _tierInfo = '';
  bool _fullscreen = false;
  bool _controlsVisible = true;
  bool _showDebug = true;
  bool _captureMode = false;
  Timer? _hideControlsTimer;
  // The page route's push animation must finish before the player is shown
  // and started: creating the SurfaceView / VO / opening the media during
  // the slide-in transition made the first frames appear mid-animation and
  // then flash once the transition settled.
  bool _routeReady = false;
  bool _routeWaitStarted = false;
  bool _started = false;
  Timer? _routeFallback;
  String _tierId = '';

  // ---------------------------------------------------------------------
  // 临时性能对比开关（验证 4K 掉帧是否来自 libplacebo 渲染开销）
  //
  // 这里只动"渲染开销"类属性。不要在这里写 vo / gpu-api / gpu-context /
  // hwdec —— 这几个由 AndroidVideoController 在 surface 就绪后按固定顺序
  // (android-surface-size -> wid -> gpu-api/gpu-context -> vo -> hwdec)
  // 覆盖设置，在 open 之前写进去也会被冲掉。
  //
  // 想恢复原始行为做 A/B 对比：把 kPerfTweaks 改成 false 即可。
  // ---------------------------------------------------------------------
  static const bool kPerfTweaks = true;
  static const Map<String, String> _perfTweaks = <String, String>{
    'hdr-compute-peak': 'no',
    'deband': 'no',
    'dither-depth': 'no',
    'scale': 'bilinear',
    'dscale': 'bilinear',
    'cscale': 'bilinear',
    'tone-mapping': 'bt.2390',
  };

  Future<void> _applyPerfTweaks() async {
    if (!kPerfTweaks) {
      log.write('perf-tweaks disabled');
      return;
    }
    final platform = player.platform;
    if (platform is! NativePlayer) {
      log.write('perf-tweaks skipped: platform is not NativePlayer');
      return;
    }
    for (final entry in _perfTweaks.entries) {
      try {
        await platform.setProperty(entry.key, entry.value);
        log.write('perf-tweak ${entry.key}=${entry.value}');
      } catch (e) {
        log.write('perf-tweak failed ${entry.key}: $e');
      }
    }
  }

  Future<void> _openSettings() async {
    _hideControlsTimer?.cancel();
    if (!mounted) return;
    await showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      builder: (ctx) {
        return StatefulBuilder(
          builder: (ctx, setSheetState) {
            Widget section(
              String title,
              Map<String, String> options,
              String current,
              Future<void> Function(String) onPick,
            ) {
              return Padding(
                padding: const EdgeInsets.only(bottom: 14),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      title,
                      style: const TextStyle(fontWeight: FontWeight.bold),
                    ),
                    const SizedBox(height: 6),
                    Wrap(
                      spacing: 8,
                      runSpacing: 4,
                      children: [
                        for (final e in options.entries)
                          ChoiceChip(
                            label: Text(e.value),
                            selected: current == e.key,
                            onSelected: (_) async {
                              await onPick(e.key);
                              if (ctx.mounted) setSheetState(() {});
                            },
                          ),
                      ],
                    ),
                  ],
                ),
              );
            }

            Future<void> invoke(
              String tag,
              Future<void> Function(dynamic platform) call,
            ) async {
              try {
                final platform = await controller.platform.future;
                await call(platform as dynamic);
                log.write(tag);
              } catch (e) {
                log.write('$tag failed: $e');
              }
            }

            return SafeArea(
              child: SingleChildScrollView(
                padding: const EdgeInsets.all(16),
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    const Text(
                      '调参 / 调试',
                      style: TextStyle(fontSize: 18, fontWeight: FontWeight.bold),
                    ),
                    const SizedBox(height: 12),
                    SwitchListTile(
                      contentPadding: EdgeInsets.zero,
                      title: const Text('调试信息框'),
                      subtitle: Text(_showDebug ? '显示' : '隐藏'),
                      value: _showDebug,
                      onChanged: (v) {
                        setState(() => _showDebug = v);
                        setSheetState(() {});
                        log.write('debug-overlay=${v ? 'on' : 'off'}');
                      },
                    ),
                    section(
                      '自动档位（跑分选档）',
                      {
                        'auto': '自动',
                        for (final t in const [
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
                        ])
                          t: t,
                      },
                      _tierOverrideChoice,
                      (k) async {
                        setState(() => _tierOverrideChoice = k);
                        await invoke('tier-override=$k', (p) => p.setTierOverride(k));
                        await _refreshTierInfo();
                      },
                    ),
                    Padding(
                      padding: const EdgeInsets.only(bottom: 10),
                      child: Row(
                        children: [
                          TextButton(
                            onPressed: () async {
                              await invoke('tier-benchmark-rerun', (p) async {
                                await p.rerunBenchmark();
                              });
                              await _refreshTierInfo();
                            },
                            child: const Text('重新跑分'),
                          ),
                          TextButton(
                            onPressed: _refreshTierInfo,
                            child: const Text('刷新档位信息'),
                          ),
                        ],
                      ),
                    ),
                    if (_tierInfo.isNotEmpty)
                      Padding(
                        padding: const EdgeInsets.only(bottom: 12),
                        child: Text(
                          _tierInfo,
                          style: const TextStyle(
                            fontSize: 11,
                            color: Colors.grey,
                            fontFamily: 'monospace',
                          ),
                        ),
                      ),
                    section(
                      '输出规格',
                      {
                        'auto': '自动（跟随屏幕）',
                        'original': '原始',
                        '2160': '2160p',
                        '1440': '1440p',
                        '1080': '1080p',
                        '720': '720p',
                      },
                      _outputMode,
                      (k) async {
                        setState(() => _outputMode = k);
                        await invoke('output-mode=$k', (p) => p.setOutputSizeMode(k));
                      },
                    ),
                    section(
                      'VO',
                      {'auto': '自动', 'gpu-next': 'gpu-next', 'gpu': 'gpu'},
                      _voChoice,
                      (k) async {
                        setState(() => _voChoice = k);
                        await invoke('vo-choice=$k', (p) => p.setVideoOutput(k));
                      },
                    ),
                    section(
                      '硬解',
                      {
                        'auto': '自动',
                        'mediacodec': 'mediacodec (Y2Y)',
                        'mediacodec-copy': 'mediacodec-copy (P010 回拷)',
                        'no': 'no（软解）',
                      },
                      _hwdecChoice,
                      (k) async {
                        setState(() => _hwdecChoice = k);
                        await invoke('hwdec-choice=$k', (p) => p.setHwdecMode(k));
                      },
                    ),
                    section(
                      '像素格式',
                      {'auto': '自动', 'nv12': 'nv12 (8bit)', 'p010': 'p010 (10bit)'},
                      _pixelFormatChoice,
                      (k) async {
                        setState(() => _pixelFormatChoice = k);
                        await invoke('pixel-format=$k', (p) => p.setPixelFormat(k));
                      },
                    ),
                    section(
                      '色彩输出',
                      {
                        'auto': '自动',
                        'sdr': 'SDR (bt709)',
                        'hdr': 'HDR (PQ/BT2020 实验)',
                      },
                      _colorChoice,
                      (k) async {
                        setState(() => _colorChoice = k);
                        await invoke('color-choice=$k', (p) => p.setTargetColorspace(k));
                      },
                    ),
                    section(
                      'DV 快速路径',
                      {
                        'off': '关（完整管线）',
                        'basic': '开·基础（无 LUT / 无 IPT）',
                        'soft': '开·C 解析软色域压缩',
                        'lut': '开·A 3D LUT 感知色域映射',
                      },
                      _doviFastPathChoice,
                      (k) async {
                        setState(() => _doviFastPathChoice = k);
                        await invoke('dovi-fast-path=$k', (p) async {
                          await p.setDoviFastMode(k);
                        });
                      },
                    ),
                    const Text(
                      '像素格式用 vf=format 强制转换（会退出 Y2Y 零拷贝）；HDR 为实验项。',
                      style: TextStyle(fontSize: 12, color: Colors.grey),
                    ),
                  ],
                ),
              ),
            );
          },
        );
      },
    );
    if (mounted) _scheduleHideControls();
  }

  Future<void> _refreshTierInfo() async {
    try {
      final platform = await controller.platform.future;
      final raw = await (platform as dynamic).getTierInfoJson() as String;
      if (!mounted) return;
      final map = jsonDecode(raw) as Map<String, dynamic>;
      if (map['ready'] != true) {
        setState(() => _tierInfo = '档位尚未就绪');
        return;
      }
      final b = map['bench'] as Map<String, dynamic>? ?? const {};
      final fast = b['fast'] as Map<String, dynamic>? ?? const {};
      final full = b['full'] as Map<String, dynamic>? ?? const {};
      final bw = b['bandwidth'] as Map<String, dynamic>? ?? const {};
      final preset = map['preset'] as Map<String, dynamic>? ?? const {};
      final info = 'tier=${map['tier']} override=${map['override']} '
          'vo=${map['vo']} hwdec=${map['hwdec']} out=${preset['output']} '
          'hdr=${preset['hdrOutput']} lut=${preset['lutFast']}\n'
          '${map['summary']}\n'
          'fast fps: 720=${fast['720']} 1080=${fast['1080']} 1440=${fast['1440']} 4k=${fast['2160']} '
          'upload4k: nv12=${bw['nv12UploadFps4k']} p010=${bw['p010UploadFps4k']}\n'
          'full fps: 720=${full['720']} 1080=${full['1080']} 1440=${full['1440']} 4k=${full['2160']}';
      setState(() {
        _tierInfo = info;
        _tierId = '${map['tier'] ?? ''}';
      });
      log.write('tier-info: $info');
    } catch (e) {
      log.write('tier-info failed: $e');
    }
  }

  void _toggleControls() {
    if (_captureMode) return;
    setState(() => _controlsVisible = !_controlsVisible);
    if (_controlsVisible) {
      _scheduleHideControls();
    } else {
      _hideControlsTimer?.cancel();
    }
  }

  void _scheduleHideControls() {
    _hideControlsTimer?.cancel();
    if (!player.state.playing) {
      return;
    }
    _hideControlsTimer = Timer(const Duration(seconds: 4), () {
      if (mounted && player.state.playing) {
        setState(() => _controlsVisible = false);
      }
    });
  }

  /// 自研全屏：只切换方向和沉浸式系统栏，不 push 新路由、不重建 Video /
  /// SurfaceView。同一块 Surface 保持挂载，wid 不变，mpv 的 VO 与解码器都
  /// 不会被重新初始化（不会出现进出全屏时重新加载/软解的那一下）。
  Future<void> _setFullscreen(bool value) async {
    if (_fullscreen == value) return;
    _fullscreen = value;
    if (value) {
      await SystemChrome.setEnabledSystemUIMode(SystemUiMode.immersiveSticky);
      await SystemChrome.setPreferredOrientations(<DeviceOrientation>[
        DeviceOrientation.landscapeLeft,
        DeviceOrientation.landscapeRight,
      ]);
    } else {
      await SystemChrome.setPreferredOrientations(<DeviceOrientation>[
        DeviceOrientation.portraitUp,
      ]);
      await SystemChrome.setEnabledSystemUIMode(SystemUiMode.edgeToEdge);
    }
    log.write('fullscreen=$value');
    if (!mounted) return;
    setState(() {
      _controlsVisible = true;
    });
    _scheduleHideControls();
  }

  Future<void> _handleBack() async {
    if (_fullscreen) {
      await _setFullscreen(false);
    } else if (mounted) {
      Navigator.of(context).maybePop();
    }
  }

  String _stat(String key) => (stats[key] ?? '').trim();

  String get _outSize {
    final raw = _stat('osd-dimensions');
    final w = RegExp(r'"w":\s*(\d+)').firstMatch(raw);
    final h = RegExp(r'"h":\s*(\d+)').firstMatch(raw);
    if (w != null && h != null) {
      return '${w.group(1)}x${h.group(1)}';
    }
    return '-';
  }

  /// 当前播放内容属于 SDR 还是 HDR（依据 mpv 解析出的色域/传递函数/DV profile）。
  String _rangeLabel() {
    final dv = _stat('current-tracks/video/dolby-vision-profile');
    final gamma = _stat('video-params/gamma');
    final prim = _stat('video-params/primaries');
    final g = gamma.toLowerCase();
    final hdr = dv.isNotEmpty || g == 'pq' || g == 'hlg';
    final String kind;
    if (!hdr) {
      kind = 'SDR';
    } else if (dv.isNotEmpty) {
      kind = 'HDR (Dolby Vision P$dv)';
    } else if (g == 'pq') {
      kind = 'HDR (HDR10/PQ)';
    } else {
      kind = 'HDR (HLG)';
    }
    final detail = <String>[
      if (gamma.isNotEmpty) 'gamma=$gamma',
      if (prim.isNotEmpty) 'prim=$prim',
    ].join(' ');
    return detail.isEmpty ? kind : '$kind | $detail';
  }

  static const keys = [
    'vo',
    'hwdec-current',
    'current-tracks/video/dolby-vision-profile',
    'video-params/pixelformat',
    'width',
    'height',
    'container-fps',
    'osd-dimensions',
    'display-fps',
    'estimated-vf-fps',
    'decoder-frame-drop-count',
    'frame-drop-count',
    'mistimed-frame-count',
    // HDR/DV 元数据探针（诊断 P8 亮度变化）：libplacebo 色调映射输入。
    'video-params/max-pq-y',
    'video-params/avg-pq-y',
    'video-params/max-luma',
    'video-params/min-luma',
    'video-params/sig-peak',
    'video-params/primaries',
    'video-params/gamma',
    'user-data/tier',
    'user-data/tier-score',
    'time-pos',
  ];

  Future<Map<String, String>> poll() async {
    final result = <String, String>{};
    final platform = player.platform;
    if (platform is! NativePlayer) {
      return result;
    }
    for (final key in keys) {
      try {
        result[key] = (await platform.getProperty(
          key,
          waitForInitialization: false,
        ))
            .trim();
      } catch (_) {
        result[key] = '';
      }
    }
    return result;
  }

  Future<void> sample() async {
    final polled = await poll();
    if (polled.isEmpty) {
      return;
    }
    final sys = await _sysStats.sample();
    final values = <String, String>{...sys, ...polled};
    log.write(
      'state pos=${values['time-pos']} vo=${values['vo']} hwdec=${values['hwdec-current']} '
      'dv=${values['current-tracks/video/dolby-vision-profile']} '
      'fmt=${values['video-params/pixelformat']} '
      'size=${values['width']}x${values['height']} '
      'cfps=${values['container-fps']} vfps=${values['estimated-vf-fps']} '
      'out=${values['osd-dimensions']} dfps=${values['display-fps']} '
      'vdrops=${values['decoder-frame-drop-count']} '
      'fdrops=${values['frame-drop-count']} '
      'mistimed=${values['mistimed-frame-count']} '
      'maxpq=${values['video-params/max-pq-y']} '
      'avgpq=${values['video-params/avg-pq-y']} '
      'maxluma=${values['video-params/max-luma']} '
      'minluma=${values['video-params/min-luma']} '
      'sigpeak=${values['video-params/sig-peak']} '
      'prim=${values['video-params/primaries']} '
      'gamma=${values['video-params/gamma']} '
      'cpu=${values['cpu']} gpu=${values['gpu']} mem=${values['mem']}',
    );
    log.write(
      'sys cpu=${values['cpu']} gpu=${values['gpu']} mem=${values['mem']}',
    );
    if (!mounted) {
      return;
    }
    setState(() {
      stats
        ..clear()
        ..addAll(values);
    });
  }

  Future<void> export() async {
    await log.flush();
    final src = File(log.path);
    if (!await src.exists()) {
      return;
    }
    // 电视上 share_plus 分享弹不出系统面板，改成直接保存到公共 Download 目录，
    // 用户用文件管理器（或插 U 盘）即可取走日志。
    await ensureStoragePermission();
    final ts = DateTime.now().millisecondsSinceEpoch;
    final candidates = <String>[
      '/storage/emulated/0/Download/media_kit_simple_$ts.log',
      '/storage/emulated/0/media_kit_simple_$ts.log',
    ];
    // app 专属目录无需任何权限，作为最后兜底。
    try {
      final ext = await getExternalStorageDirectory();
      if (ext != null) {
        candidates.add('${ext.path}/media_kit_simple_$ts.log');
      }
    } catch (_) {}
    String? saved;
    String? err;
    for (final dest in candidates) {
      try {
        await src.copy(dest);
        saved = dest;
        break;
      } catch (e) {
        err = '$e';
      }
    }
    if (!mounted) return;
    if (saved != null) {
      final bytes = await src.length();
      log.write('log saved to $saved');
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text('日志已保存:\n$saved\n($bytes 字节)'),
          duration: const Duration(seconds: 6),
        ),
      );
    } else {
      log.write('log save failed: $err');
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text('保存失败: $err')),
      );
    }
  }

  @override
  void initState() {
    super.initState();
    subscriptions.add(
      player.stream.log.listen((event) {
        log.write('mpv/${event.level} ${event.prefix}: ${event.text}');
      }),
    );
    subscriptions.add(
      player.stream.error.listen((event) => log.write('player/error: $event')),
    );
    subscriptions.add(
      player.stream.buffering.listen(
        (event) => log.write('player/buffering: $event'),
      ),
    );
    subscriptions.add(
      player.stream.playing.listen((playing) {
        if (!mounted) return;
        setState(() {});
        if (playing) {
          if (!_controlsVisible) _scheduleHideControls();
        } else {
          _hideControlsTimer?.cancel();
          if (!_controlsVisible && !_captureMode) {
            setState(() => _controlsVisible = true);
          }
        }
      }),
    );
    _scheduleHideControls();
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (_routeReady || _routeWaitStarted) return;
    _routeWaitStarted = true;
    final route = ModalRoute.of(context);
    final animation = route?.animation;
    if (animation == null || animation.isCompleted) {
      _onRouteReady();
      return;
    }
    void onStatus(AnimationStatus status) {
      if (status == AnimationStatus.completed) {
        animation.removeStatusListener(onStatus);
        _onRouteReady();
      }
    }

    animation.addStatusListener(onStatus);
    // Safety net: never leave the screen black if the route has no animation.
    _routeFallback = Timer(const Duration(milliseconds: 700), _onRouteReady);
  }

  void _onRouteReady() {
    _routeFallback?.cancel();
    _routeFallback = null;
    if (_routeReady || !mounted) return;
    // Mount the Video (and create the SurfaceView) only now that the route
    // transition is over, then start loading.
    setState(() => _routeReady = true);
    if (!_started) {
      _started = true;
      _start();
    }
  }

  Future<void> _start() async {
    log.write('player open path=${widget.path}');
    await _applyPerfTweaks();
    // Wait for the controller (tier cache/benchmark ready) and the Android
    // SurfaceView (wid) BEFORE opening. The tier is chosen and its VO/colour
    // pipeline applied first, so playback never starts with the previous tier
    // (wrong colour cast) and then switches mid-playback.
    dynamic plat;
    try {
      plat = await controller.platform.future
          .timeout(const Duration(seconds: 12));
    } catch (_) {
      plat = null;
    }

    // 测试用标记（仅调试）：在 player.open 之前处理，确保档位/颜色/输出规格
    // 起播前就位：tier_<id> 强制档位、tier_auto 自动、rerun_bench 重跑分、
    // dvfast*/outmode_*/color_*/hdr_gamma_* 等。seek_ms 在打开后再定位。
    // Pre-open HDR/DV hint: lets the first VO be created directly with the
    // HDR target (+P5 hwdec) instead of rebuilding after open (saves the
    // MediaCodec restart + tinted first frames on P5/HDR files).
    if (plat != null) {
      try {
        final (hdr, dvProfile) = probeMp4Hdr(widget.path);
        if (hdr || dvProfile > 0) {
          await plat.setHdrHint(hdr, dvProfile);
          log.write('hdr-probe hdr=$hdr dvProfile=$dvProfile');
        }
      } catch (_) {}
    }

    int? seekMs;
    try {
      final dir = await getExternalStorageDirectory();
      if (dir != null) {
        final hideDebug = File('${dir.path}/hide_debug').existsSync();
        final capture = File('${dir.path}/capture_mode').existsSync();
        if (hideDebug || capture) _showDebug = false;
        if (capture) {
          _captureMode = true;
          _controlsVisible = false;
        }
        try {
          final sf = File('${dir.path}/seek_ms');
          if (sf.existsSync()) {
            seekMs = int.tryParse(sf.readAsStringSync().trim());
          }
        } catch (_) {}
        final mOff = File('${dir.path}/dvfast_off').existsSync();
        final mBasic = File('${dir.path}/dvfast').existsSync();
        final mSoft = File('${dir.path}/dvfast_soft').existsSync();
        final mLut = File('${dir.path}/dvfast_lut').existsSync();
        final String? dvMode = mLut
            ? 'lut'
            : mSoft
                ? 'soft'
                : mBasic
                    ? 'basic'
                    : mOff
                        ? 'off'
                        : null;
        String? outmode;
        for (final m in const ['original', '2160', '1440', '1080', '720', '540', '480']) {
          if (File('${dir.path}/outmode_$m').existsSync()) {
            outmode = m;
            break;
          }
        }
        final String? colorMode = File('${dir.path}/color_sdr').existsSync()
            ? 'sdr'
            : File('${dir.path}/color_hdr').existsSync()
                ? 'hdr'
                : File('${dir.path}/color_auto').existsSync()
                    ? 'auto'
                    : null;
        String? tierMarker;
        for (final t in const [
          'auto',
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
        ]) {
          if (File('${dir.path}/tier_$t').existsSync()) {
            tierMarker = t;
            break;
          }
        }
        final rerun = File('${dir.path}/rerun_bench').existsSync();
        final doviGate = File('${dir.path}/dovi_gate').existsSync();
        if (plat != null) {
          // Tier first, then colour/output overrides: each triggers a VO
          // rebuild, so the last applied state is what playback starts with.
          if (rerun) {
            await plat.rerunBenchmark();
            log.write('tier benchmark rerun (marker)');
          }
          if (tierMarker != null) {
            await plat.setTierOverride(tierMarker);
            _tierOverrideChoice = tierMarker;
            log.write('tier-override=$tierMarker (marker)');
          }
          if (colorMode != null) {
            await plat.setTargetColorspace(colorMode);
            _colorChoice = colorMode;
            log.write('target-colorspace=$colorMode (marker)');
          }
          if (doviGate) {
            await plat.setProperty('hdr-film-strength', '0.5');
            log.write('gate-test hdr-film-strength=0.5');
          }
          if (dvMode != null) {
            await plat.setDoviFastMode(dvMode);
            _doviFastPathChoice = dvMode;
            log.write('dovi-fast-path=$dvMode (marker)');
          }
          if (outmode != null) {
            await plat.setOutputSizeMode(outmode);
            _outputMode = outmode;
            log.write('output-mode=$outmode (marker)');
          }
          for (final e in const ['2.0', '2.5', '3.0', '3.5', '4.0', '4.5', '5.0', '6.0', '6.5', '7.0', '7.5', '8.0']) {
            if (File('${dir.path}/hdr_exp_$e').existsSync()) {
              await plat.setHdrExposure(double.parse(e));
              log.write('hdr-exposure=$e (marker)');
            }
          }
          for (final pk in const ['300', '400', '500', '600', '800', '1000']) {
            if (File('${dir.path}/hdr_peak_$pk').existsSync()) {
              await plat.setHdrTargetPeak(double.parse(pk));
              log.write('hdr-peak=$pk (marker)');
            }
          }
        }
        if (mounted) setState(() {});
      }
    } catch (e) {
      log.write('debug markers failed: $e');
    }

    // Wait briefly for the Android SurfaceView (wid) to exist before opening
    // the media. This happens AFTER the tier/colour markers above, so the
    // first SurfaceView attaches straight to the final tier instead of
    // creating a VO with the default tier and rebuilding it immediately.
    // On phones the surface is ready almost immediately; on slow TVs the
    // SurfaceView creation is kicked off by the media open itself, so do not
    // block it for too long (2s).
    if (plat != null) {
      try {
        final deadline = DateTime.now().add(const Duration(seconds: 2));
        bool ready() {
          final w = plat.wid.value;
          return w != null && w != 0;
        }
        while (!ready() && DateTime.now().isBefore(deadline)) {
          await Future.delayed(const Duration(milliseconds: 30));
        }
        log.write('surface wait done wid=${plat.wid.value}');
      } catch (_) {}
    }
    // Tier info (debug overlay's tier id / score) must be ready before the
    // first frame, otherwise the overlay shows `tier=()` during the first
    // seconds while the picture is already playing.
    if (mounted) await _refreshTierInfo();
    await player.open(Media(widget.path));
    if (seekMs != null) {
      // 等文件加载/首帧就绪后再暂停定位（否则 seek 可能被忽略，停在黑帧），
      // 并校验实际位置，必要时重试。
      try {
        final deadline = DateTime.now().add(const Duration(seconds: 6));
        while (DateTime.now().isBefore(deadline)) {
          if (player.state.duration > Duration.zero &&
              player.state.position > Duration.zero) {
            break;
          }
          await Future.delayed(const Duration(milliseconds: 100));
        }
        await Future.delayed(const Duration(milliseconds: 300));
        await player.pause();
        for (var attempt = 0; attempt < 4; attempt++) {
          await player.seek(Duration(milliseconds: seekMs));
          await Future.delayed(const Duration(milliseconds: 900));
          final actual = player.state.position.inMilliseconds;
          if ((actual - seekMs).abs() < 400) break;
        }
        await Future.delayed(const Duration(milliseconds: 700));
        log.write(
          'capture seek target=$seekMs actual=${player.state.position.inMilliseconds}',
        );
      } catch (e) {
        log.write('capture seek failed: $e');
      }
    }
    timer = Timer.periodic(const Duration(seconds: 1), (_) => sample());
  }

  @override
  void dispose() {
    timer?.cancel();
    _hideControlsTimer?.cancel();
    _routeFallback?.cancel();
    SystemChrome.setPreferredOrientations(const <DeviceOrientation>[]);
    SystemChrome.setEnabledSystemUIMode(SystemUiMode.edgeToEdge);
    for (final subscription in subscriptions) {
      subscription.cancel();
    }
    log.write('player close');
    player.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final playing = player.state.playing;
    return PopScope(
      canPop: !_fullscreen,
      onPopInvokedWithResult: (didPop, _) {
        if (!didPop && _fullscreen) {
          _setFullscreen(false);
        }
      },
      child: Scaffold(
        backgroundColor: Colors.black,
        body: Stack(
          fit: StackFit.expand,
          children: [
            // 关闭 media_kit 自带的 AdaptiveVideoControls（它的全屏按钮会
            // push 新路由 + 第二个 Video/SurfaceView，导致进/出全屏重建 VO、
            // 重新加载）。这里用自定义播放/全屏控制。
            if (_routeReady)
              Video(controller: controller, controls: null)
            else
              const ColoredBox(color: Colors.black, child: SizedBox.expand()),
            // 点击画面/空白切换控制层显隐；半透明 hit test，按钮在更上层
            // 各自消费点击。
            GestureDetector(
              behavior: HitTestBehavior.translucent,
              onTap: _toggleControls,
              child: _controlsVisible
                  ? Stack(
                      children: [
                        Center(
                          child: Container(
                            decoration: const BoxDecoration(
                              color: Colors.black45,
                              shape: BoxShape.circle,
                            ),
                            child: IconButton(
                              iconSize: 44,
                              padding: const EdgeInsets.all(12),
                              color: Colors.white,
                              icon: Icon(
                                playing ? Icons.pause : Icons.play_arrow,
                              ),
                              onPressed: () async {
                                await player.playOrPause();
                                _scheduleHideControls();
                              },
                            ),
                          ),
                        ),
                        Positioned(
                          right: 12,
                          bottom: 52,
                          child: Container(
                            decoration: const BoxDecoration(
                              color: Colors.black45,
                              shape: BoxShape.circle,
                            ),
                            child: IconButton(
                              color: Colors.white,
                              tooltip: _fullscreen ? '退出全屏' : '全屏',
                              icon: Icon(
                                _fullscreen
                                    ? Icons.fullscreen_exit
                                    : Icons.fullscreen,
                              ),
                              onPressed: () => _setFullscreen(!_fullscreen),
                            ),
                          ),
                        ),
                      ],
                    )
                  : const SizedBox.expand(),
            ),
            // 进度条：始终显示（capture_mode 截图时隐藏），可拖动 seek。
            if (!_captureMode)
              Positioned(
                left: 0,
                right: 0,
                bottom: 0,
                child: SafeArea(
                  top: false,
                  child: _PlaybackProgressBar(player: player),
                ),
              ),
            // 调试信息：完整悬浮样式（原来字段全部列出），整体不拦点击。
            if (_showDebug)
              Positioned(
                top: 0,
                left: 0,
                right: 0,
                child: SafeArea(
                  child: Padding(
                    padding: const EdgeInsets.only(left: 52.0, top: 6.0, right: 112.0),
                    child: Align(
                      alignment: Alignment.topLeft,
                      child: IgnorePointer(
                        child: Container(
                          padding: const EdgeInsets.symmetric(
                            horizontal: 6.0,
                            vertical: 4.0,
                          ),
                          decoration: BoxDecoration(
                            color: Colors.black38,
                            borderRadius: BorderRadius.circular(4.0),
                          ),
                          child: Column(
                            mainAxisSize: MainAxisSize.min,
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              Text(
                                '${_rangeLabel()} | 设定 vo=$_voChoice hw=$_hwdecChoice '
                                'fmt=$_pixelFormatChoice color=$_colorChoice dvfast=$_doviFastPathChoice out=$_outputMode '
                                'tier=${_stat('user-data/tier').isNotEmpty ? _stat('user-data/tier') : (_tierId.isEmpty ? '-' : _tierId)}(${_stat('user-data/tier-score').isNotEmpty ? _stat('user-data/tier-score') : '-'})',
                                style: const TextStyle(
                                  color: Colors.white,
                                  fontSize: 10.5,
                                  fontFamily: 'monospace',
                                  fontWeight: FontWeight.bold,
                                ),
                              ),
                              for (final entry in stats.entries)
                                Text(
                                  '${entry.key}: ${entry.value}',
                                  style: const TextStyle(
                                    color: Colors.white70,
                                    fontSize: 10.5,
                                    fontFamily: 'monospace',
                                    height: 1.15,
                                  ),
                                ),
                            ],
                          ),
                        ),
                      ),
                    ),
                  ),
                ),
              ),
            if (_controlsVisible && !_captureMode)
              Positioned(
                top: 0,
                left: 0,
                right: 0,
                child: SafeArea(
                  child: Row(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      IconButton(
                        onPressed: _handleBack,
                        color: Colors.white,
                        icon: const Icon(Icons.arrow_back),
                      ),
                      const Spacer(),
                      IconButton(
                        onPressed: _openSettings,
                        tooltip: '调参 / 调试',
                        icon: const Icon(Icons.tune, color: Colors.white),
                      ),
                      IconButton(
                        onPressed: export,
                        tooltip: '导出日志',
                        icon: const Icon(Icons.ios_share, color: Colors.white),
                      ),
                    ],
                  ),
                ),
              ),
          ],
        ),
      ),
    );
  }
}

/// 进度条：监听 position/duration，可点击/拖动 seek。
class _PlaybackProgressBar extends StatefulWidget {
  const _PlaybackProgressBar({required this.player});

  final Player player;

  @override
  State<_PlaybackProgressBar> createState() => _PlaybackProgressBarState();
}

class _PlaybackProgressBarState extends State<_PlaybackProgressBar> {
  StreamSubscription<Duration>? _posSub;
  StreamSubscription<Duration>? _durSub;
  Duration _position = Duration.zero;
  Duration _duration = Duration.zero;
  double? _dragMs;

  @override
  void initState() {
    super.initState();
    _position = widget.player.state.position;
    _duration = widget.player.state.duration;
    _posSub = widget.player.stream.position.listen((p) {
      if (!mounted || _dragMs != null) return;
      setState(() => _position = p);
    });
    _durSub = widget.player.stream.duration.listen((d) {
      if (!mounted) return;
      setState(() => _duration = d);
    });
  }

  @override
  void dispose() {
    _posSub?.cancel();
    _durSub?.cancel();
    super.dispose();
  }

  static String _fmt(Duration d) {
    final neg = d.isNegative ? '-' : '';
    final s = d.abs().inSeconds;
    final h = s ~/ 3600;
    final m = (s % 3600) ~/ 60;
    final sec = s % 60;
    final mm = m.toString().padLeft(2, '0');
    final ss = sec.toString().padLeft(2, '0');
    return h > 0 ? '$neg$h:$mm:$ss' : '$neg$mm:$ss';
  }

  @override
  Widget build(BuildContext context) {
    final durMs = _duration.inMilliseconds.toDouble();
    final posMs = _dragMs ?? _position.inMilliseconds.toDouble();
    final maxMs = durMs > 0 ? durMs : 1.0;
    final value = posMs.clamp(0.0, maxMs).toDouble();
    final label = _dragMs != null
        ? Duration(milliseconds: _dragMs!.round())
        : _position;
    return Padding(
      padding: const EdgeInsets.only(left: 12.0, right: 12.0, bottom: 4.0),
      child: Row(
        children: [
          Text(
            _fmt(label),
            style: const TextStyle(
              color: Colors.white,
              fontSize: 11.0,
              fontFamily: 'monospace',
            ),
          ),
          Expanded(
            child: SliderTheme(
              data: SliderTheme.of(context).copyWith(
                trackHeight: 2.5,
                thumbShape: const RoundSliderThumbShape(enabledThumbRadius: 5.0),
                overlayShape: const RoundSliderOverlayShape(overlayRadius: 12.0),
                activeTrackColor: Colors.white,
                inactiveTrackColor: Colors.white30,
                thumbColor: Colors.white,
                overlayColor: Colors.white24,
              ),
              child: Slider(
                value: value,
                max: maxMs,
                onChanged: durMs > 0
                    ? (v) => setState(() => _dragMs = v)
                    : null,
                onChangeEnd: (v) async {
                  if (durMs <= 0) return;
                  final target = Duration(milliseconds: v.round());
                  setState(() {
                    _dragMs = null;
                    _position = target;
                  });
                  try {
                    await widget.player.seek(target);
                  } catch (_) {}
                },
              ),
            ),
          ),
          Text(
            _fmt(_duration),
            style: const TextStyle(
              color: Colors.white,
              fontSize: 11.0,
              fontFamily: 'monospace',
            ),
          ),
        ],
      ),
    );
  }
}
