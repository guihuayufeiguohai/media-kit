import 'dart:async';

import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import 'package:media_kit/media_kit.dart';
import 'package:media_kit_video/media_kit_video.dart';

void main() {
  WidgetsFlutterBinding.ensureInitialized();
  MediaKit.ensureInitialized();
  runApp(const SimpleApp());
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

  Future<void> import() async {
    final result = await FilePicker.pickFiles(type: FileType.any);
    if (result == null || result.files.isEmpty) return;
    final path = result.files.first.path;
    if (path == null) return;
    setState(() => files.insert(0, path));
    open(path);
  }

  void open(String path) {
    Navigator.of(context).push(
      MaterialPageRoute(builder: (_) => PlayerScreen(path: path)),
    );
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(title: const Text('最小播放器')),
      floatingActionButton: FloatingActionButton.extended(
        onPressed: import,
        icon: const Icon(Icons.video_file),
        label: const Text('导入视频'),
      ),
      body: files.isEmpty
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
    );
  }
}

class PlayerScreen extends StatefulWidget {
  const PlayerScreen({super.key, required this.path});

  final String path;

  @override
  State<PlayerScreen> createState() => _PlayerScreenState();
}

class _PlayerScreenState extends State<PlayerScreen> {
  late final Player player = Player();
  late final VideoController controller = VideoController(
    player,
    configuration: const VideoControllerConfiguration(
      enableHardwareAcceleration: true,
    ),
  );

  final Map<String, String> stats = {};
  Timer? timer;

  static const keys = [
    'vo',
    'hwdec-current',
    'current-tracks/video/dolby-vision-profile',
    'video-params/pixelformat',
    'width',
    'height',
    'estimated-vf-fps',
    'decoder-frame-drop-count',
  ];

  Future<void> poll() async {
    final platform = player.platform;
    if (platform is! NativePlayer) return;
    final next = <String, String>{};
    for (final key in keys) {
      try {
        next[key] = (await platform.getProperty(
          key,
          waitForInitialization: false,
        ))
            .trim();
      } catch (_) {
        next[key] = '';
      }
    }
    if (!mounted) return;
    setState(() {
      stats
        ..clear()
        ..addAll(next);
    });
  }

  @override
  void initState() {
    super.initState();
    player.open(Media(widget.path));
    timer = Timer.periodic(const Duration(milliseconds: 500), (_) => poll());
  }

  @override
  void dispose() {
    timer?.cancel();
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
                ],
              ),
            ),
          ),
        ],
      ),
    );
  }
}
