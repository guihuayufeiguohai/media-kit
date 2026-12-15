import 'dart:async';
import 'dart:io';
import 'dart:math' as math;

import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import 'package:flutter/scheduler.dart';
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

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
  MediaKit.ensureInitialized();
  await log.start();
  SchedulerBinding.instance.addTimingsCallback(frameStats.add);
  Timer.periodic(const Duration(seconds: 1), (_) {
    final summary = frameStats.take();
    if (summary.isNotEmpty) {
      log.write('ui $summary');
    }
  });
  runApp(const SimpleApp());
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
  const SimpleApp({super.key});

  @override
  Widget build(BuildContext context) {
    return MaterialApp(
      title: 'media_kit simple',
      debugShowCheckedModeBanner: false,
      theme: ThemeData.dark(useMaterial3: true),
      home: const HomeScreen(),
    );
  }
}

class HomeScreen extends StatefulWidget {
  const HomeScreen({super.key});

  @override
  State<HomeScreen> createState() => _HomeScreenState();
}

class _HomeScreenState extends State<HomeScreen> {
  final List<String> files = [];

  /// Align playback to the display refresh and mix frames so 23.976 fps
  /// content does not judder on a 60/120 Hz panel.
  bool smooth = true;

  Future<void> import() async {
    final result = await FilePicker.pickFiles(type: FileType.any);
    if (result == null || result.files.isEmpty) {
      return;
    }
    final path = result.files.first.path;
    if (path == null) {
      return;
    }
    log.write('import path=$path');
    setState(() => files.insert(0, path));
    open(path);
  }

  void open(String path) {
    Navigator.of(context).push(
      MaterialPageRoute(
        builder: (_) => PlayerScreen(path: path, smooth: smooth),
      ),
    );
  }

  Future<void> export() async {
    await log.flush();
    final file = File(log.path);
    if (!await file.exists()) {
      return;
    }
    await SharePlus.instance.share(
      ShareParams(
        files: [XFile(log.path, mimeType: 'text/plain')],
        subject: 'media_kit_simple log',
        text: 'media_kit_simple playback log',
      ),
    );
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
          SwitchListTile(
            value: smooth,
            onChanged: (value) => setState(() => smooth = value),
            title: const Text('平滑 24p（对齐刷新 + 插帧）'),
            subtitle: const Text('关闭后恢复 mpv 默认的 audio 同步'),
          ),
          const Divider(height: 1.0),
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
  const PlayerScreen({super.key, required this.path, this.smooth = true});

  final String path;
  final bool smooth;

  @override
  State<PlayerScreen> createState() => _PlayerScreenState();
}

class _PlayerScreenState extends State<PlayerScreen> {
  late final Player player = Player(
    configuration: const PlayerConfiguration(logLevel: MPVLogLevel.debug),
  );
  late final VideoController controller = VideoController(
    player,
    configuration: const VideoControllerConfiguration(
      enableHardwareAcceleration: true,
    ),
  );

  final Map<String, String> stats = {};
  final List<StreamSubscription> subscriptions = [];
  Timer? timer;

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
    final values = await poll();
    if (values.isEmpty) {
      return;
    }
    log.write(
      'state vo=${values['vo']} hwdec=${values['hwdec-current']} '
      'dv=${values['current-tracks/video/dolby-vision-profile']} '
      'fmt=${values['video-params/pixelformat']} '
      'size=${values['width']}x${values['height']} '
      'cfps=${values['container-fps']} vfps=${values['estimated-vf-fps']} '
      'out=${values['osd-dimensions']} dfps=${values['display-fps']} '
      'vdrops=${values['decoder-frame-drop-count']} '
      'fdrops=${values['frame-drop-count']} '
      'mistimed=${values['mistimed-frame-count']}',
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
    final file = File(log.path);
    if (!await file.exists()) {
      return;
    }
    await SharePlus.instance.share(
      ShareParams(
        files: [XFile(log.path, mimeType: 'text/plain')],
        subject: 'media_kit_simple log',
        text: 'media_kit_simple playback log',
      ),
    );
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
    _start();
  }

  Future<void> _start() async {
    // Wait for the Android video output to exist before loading the file:
    // hwdec and vo must already be initialized, otherwise FFmpeg logs
    // "Both surface and native_window are NULL" and software-decodes the
    // whole file.
    if (controller.id.value == null) {
      final ready = Completer<void>();
      void listener() {
        if (controller.id.value != null && !ready.isCompleted) {
          ready.complete();
        }
      }

      controller.id.addListener(listener);
      await ready.future.timeout(
        const Duration(seconds: 5),
        onTimeout: () {},
      );
      controller.id.removeListener(listener);
    }
    if (widget.smooth) {
      await _set('video-sync', 'display-resample');
      await _set('display-fps-override', '60');
      await _set('interpolation', 'yes');
    }
    log.write(
      'player open path=${widget.path} smooth=${widget.smooth} '
      'surface=${controller.id.value}',
    );
    await player.open(Media(widget.path));
    timer = Timer.periodic(const Duration(seconds: 1), (_) => sample());
  }

  Future<void> _set(String key, String value) async {
    final platform = player.platform;
    if (platform is NativePlayer) {
      await platform.setProperty(key, value, waitForInitialization: false);
    }
  }

  @override
  void dispose() {
    timer?.cancel();
    for (final subscription in subscriptions) {
      subscription.cancel();
    }
    log.write('player close');
    player.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      backgroundColor: Colors.black,
      body: Stack(
        children: [
          Positioned.fill(child: Video(controller: controller)),
          Positioned(
            top: 0,
            left: 0,
            right: 0,
            child: SafeArea(
              child: Row(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  IconButton(
                    onPressed: () => Navigator.of(context).pop(),
                    icon: const Icon(Icons.arrow_back, color: Colors.white),
                  ),
                  Expanded(
                    child: Padding(
                      padding: const EdgeInsets.only(top: 12.0),
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          for (final entry in stats.entries)
                            Text(
                              '${entry.key}: ${entry.value}',
                              style: const TextStyle(
                                color: Colors.white70,
                                fontSize: 11.0,
                                fontFamily: 'monospace',
                              ),
                            ),
                        ],
                      ),
                    ),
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
    );
  }
}
