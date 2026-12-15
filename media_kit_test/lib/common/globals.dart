import 'package:flutter/foundation.dart';
import 'package:media_kit_video/media_kit_video.dart';

final configuration = ValueNotifier<VideoControllerConfiguration>(
  const VideoControllerConfiguration(
    // Leave `hwdec` unset so the platform default is used
    // (Android: mediacodec,mediacodec-copy zero-copy MediaCodec).
    enableHardwareAcceleration: true,
  ),
);
