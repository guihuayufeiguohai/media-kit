import 'dart:async';

import 'package:flutter/material.dart';
import 'package:media_kit/media_kit.dart';
import 'package:media_kit_video/media_kit_video.dart';

import '../common/globals.dart';
import '../common/sources/sources.dart';
import '../common/widgets.dart';

/// Live mpv diagnostics overlay: `vo`, `hwdec-current`, Dolby Vision profile,
/// frame drops & fps, plus buttons to A/B the video output and hardware
/// decoding without rebuilding the app.
class DiagnosticsScreen extends StatefulWidget {
  const DiagnosticsScreen({super.key});

  @override
  State<DiagnosticsScreen> createState() => _DiagnosticsScreenState();
}

class _DiagnosticsScreenState extends State<DiagnosticsScreen> {
  late final Player player = Player();
  late final VideoController controller = VideoController(
    player,
    configuration: configuration.value,
  );

  final Map<String, String> stats = {};
  Timer? timer;

  static const _keys = <String>[
    'vo',
    'current-vo',
    'hwdec',
    'hwdec-current',
    'current-tracks/video/dolby-vision-profile',
    'video-params/pixelformat',
    'video-params/primaries',
    'video-params/gamma',
    'width',
    'height',
    'container-fps',
    'estimated-vf-fps',
    'decoder-frame-drop-count',
    'frame-drop-count',
    'mistimed-frame-count',
    'video-sync',
    'display-sync-active',
  ];

  Future<void> _poll() async {
    final platform = player.platform;
    if (platform is! NativePlayer) return;
    final next = <String, String>{};
    for (final key in _keys) {
      try {
        final value = await platform.getProperty(
          key,
          waitForInitialization: false,
        );
        next[key] = value.trim();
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

  Future<void> _set(String key, String value) async {
    final platform = player.platform;
    if (platform is NativePlayer) {
      await platform.setProperty(key, value, waitForInitialization: false);
    }
    await _poll();
  }

  @override
  void initState() {
    super.initState();
    if (sources.isNotEmpty) {
      player.open(Media(sources.first));
    }
    timer = Timer.periodic(const Duration(milliseconds: 500), (_) => _poll());
  }

  @override
  void dispose() {
    timer?.cancel();
    player.dispose();
    super.dispose();
  }

  Widget _section(String title, List<Widget> children) {
    return Padding(
      padding: const EdgeInsets.only(bottom: 8.0),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            title,
            style: const TextStyle(
              color: Colors.white70,
              fontSize: 11.0,
              fontWeight: FontWeight.bold,
            ),
          ),
          Wrap(spacing: 4.0, children: children),
        ],
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(
        title: const Text('diagnostics'),
        actions: [
          TextButton(
            onPressed: () => showFilePicker(context, player),
            child: const Text('Open file'),
          ),
        ],
      ),
      body: Stack(
        children: [
          Positioned.fill(child: Video(controller: controller)),
          Positioned(
            top: 8.0,
            left: 8.0,
            right: 8.0,
            child: Container(
              padding: const EdgeInsets.all(8.0),
              decoration: BoxDecoration(
                color: Colors.black.withValues(alpha: 0.65),
                borderRadius: BorderRadius.circular(8.0),
              ),
              child: SingleChildScrollView(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    for (final entry in stats.entries)
                      Text(
                        '${entry.key}: ${entry.value}',
                        style: const TextStyle(
                          color: Colors.white,
                          fontSize: 11.0,
                          fontFamily: 'monospace',
                        ),
                      ),
                    const SizedBox(height: 8.0),
                    _section('vo', [
                      for (final value in [
                        'gpu',
                        'gpu-next',
                        'mediacodec_embed'
                      ])
                        OutlinedButton(
                          onPressed: () => _set('vo', value),
                          child: Text(
                            value,
                            style: const TextStyle(fontSize: 11.0),
                          ),
                        ),
                    ]),
                    _section('hwdec', [
                      for (final value in [
                        'no',
                        'mediacodec,mediacodec-copy',
                        'auto-safe',
                      ])
                        OutlinedButton(
                          onPressed: () => _set('hwdec', value),
                          child: Text(
                            value,
                            style: const TextStyle(fontSize: 11.0),
                          ),
                        ),
                    ]),
                    _section('hdr', [
                      OutlinedButton(
                        onPressed: () => _set('hdr-compute-peak', 'yes'),
                        child: const Text(
                          'compute-peak=yes',
                          style: TextStyle(fontSize: 11.0),
                        ),
                      ),
                      OutlinedButton(
                        onPressed: () => _set('hdr-compute-peak', 'no'),
                        child: const Text(
                          'compute-peak=no',
                          style: TextStyle(fontSize: 11.0),
                        ),
                      ),
                    ]),
                  ],
                ),
              ),
            ),
          ),
        ],
      ),
    );
  }
}
