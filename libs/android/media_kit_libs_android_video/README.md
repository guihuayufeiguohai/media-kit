# [package:media_kit_libs_android_video](https://github.com/media-kit/media-kit)

[![](https://img.shields.io/discord/1079685977523617792?color=33cd57&label=Discord&logo=discord&logoColor=discord)](https://discord.gg/h7qf2R9n57) [![Github Actions](https://github.com/media-kit/media-kit/actions/workflows/ci.yml/badge.svg)](https://github.com/media-kit/media-kit/actions/workflows/ci.yml)

Android package providing video (& audio) native libraries for [`package:media_kit`](https://github.com/media-kit/media-kit).

## Android upgrade (mpv 0.42 / FFmpeg 8.1.3 / libplacebo 7.387)

This package now downloads `libmpv.so` from
[`guihuayufeiguohai/libmpv-android-video-build-upgrade`](https://github.com/guihuayufeiguohai/libmpv-android-video-build-upgrade),
which mirrors the iOS `libmpv-darwin-build-upgrade` stack:

| Component | Version |
| --- | --- |
| mpv | 0.42.0 (`vo=gpu`, `vo=gpu-next` + libplacebo) |
| FFmpeg | 8.1.3 (MediaCodec, dav1d, TrueHD/MLP, PGS, VC-1, Blu-ray demuxing) |
| libplacebo | 7.387.0 (Vulkan + OpenGL ES) |
| libbluray / libudfread | 1.5.1 / 1.2.0 (Blu-ray ISO & BDMV) |
| libass / harfbuzz / fribidi / freetype | 0.17.5 / 14.6.0 / 1.0.17 / 2.14.3 |

* `minSdkVersion` is now **24** (libmpv links `libvulkan.so`).
* Defaults on Android: `vo=gpu-next` (libplacebo) + `hwdec=mediacodec,mediacodec-copy`.
  Zero-copy hardware decoding is preserved: mpv wraps the
  `GL_TEXTURE_EXTERNAL_OES` texture created by the AImageReader interop into a
  libplacebo texture (`hwdec_get_tex` + `pl_opengl_wrap`), so HDR10 / HLG frames
  are tone mapped by libplacebo without leaving the GPU.
* Dolby Vision Profile 8 (HDR10-compatible base layer) is hardware decoded and
  tone mapped as HDR10.
* Dolby Vision Profile 5 (IPT-PQ-C2, no HDR10 fallback) cannot carry its DOVI
  metadata through MediaCodec, so `media_kit_video` detects it from
  `current-tracks/video/dolby-vision-profile` and switches **that title** to
  software decoding (`hwdec=no`) so libplacebo can apply the Dolby Vision
  reshaping and RPU tone mapping. No app-side configuration is required; 1080p
  P5 is comfortable, 4K P5 is CPU-bound on mid-range devices.
* HDR defaults (`hdr-compute-peak=yes`, `target-peak=135`, `tone-mapping=bt.2390`,
  `target-prim=bt.709`, `target-trc=srgb`) are applied in `media_kit`.

## License

Copyright © 2021 & onwards, Hitesh Kumar Saini <<saini123hitesh@gmail.com>>

This project & the work under this repository is governed by MIT license that can be found in the [LICENSE](./LICENSE) file.
