/**
 * This file is a part of media_kit (https://github.com/media-kit/media-kit).
 * <p>
 * Copyright © 2021 & onwards, Hitesh Kumar Saini <saini123hitesh@gmail.com>.
 * All rights reserved.
 * Use of this source code is governed by MIT license that can be found in the LICENSE file.
 */
package com.alexmercerind.media_kit_video;

import android.content.Context;

import androidx.annotation.NonNull;

import java.util.HashMap;

import io.flutter.embedding.engine.plugins.FlutterPlugin;
import io.flutter.plugin.common.MethodCall;
import io.flutter.plugin.common.MethodChannel;
import io.flutter.plugin.common.MethodChannel.MethodCallHandler;
import io.flutter.plugin.common.MethodChannel.Result;

/**
 * MediaKitVideoPlugin
 */
public class MediaKitVideoPlugin implements FlutterPlugin, MethodCallHandler {
    private MethodChannel channel;
    private VideoOutputManager videoOutputManager;
    private Context appContext;

    @Override
    public void onAttachedToEngine(@NonNull FlutterPluginBinding flutterPluginBinding) {
        channel = new MethodChannel(flutterPluginBinding.getBinaryMessenger(), "com.alexmercerind/media_kit_video");
        channel.setMethodCallHandler(this);
        appContext = flutterPluginBinding.getApplicationContext();

        videoOutputManager = new VideoOutputManager(flutterPluginBinding.getTextureRegistry());

        // Android SurfaceView output mode (PlatformView): mpv renders into an
        // independent SurfaceView layer, bypassing Flutter's texture compositor.
        try {
            flutterPluginBinding.getPlatformViewRegistry().registerViewFactory(
                    "media_kit_video/video_surface_view",
                    new VideoSurfaceViewFactory(videoOutputManager));
        } catch (Throwable e) {
            android.util.Log.e("MediaKitVideoPlugin", "registerViewFactory", e);
        }

    }

    @Override
    public void onMethodCall(@NonNull MethodCall call, @NonNull Result result) {
        switch (call.method) {
            case "VideoOutputManager.Create": {
                final long handle = Long.parseLong(call.argument("handle"));
                videoOutputManager.create(handle, (id, wid, width, height) -> channel.invokeMethod("VideoOutput.Resize", new HashMap<String, Object>() {{
                    put("handle", handle);
                    put("id", id);
                    put("wid", wid);
                    put("rect", new HashMap<String, Object>() {{
                        put("left", 0);
                        put("top", 0);
                        put("width", width);
                        put("height", height);
                    }});
                }}));
                result.success(null);
                break;
            }
            case "VideoOutputManager.CreateOffscreen": {
                final long handle = Long.parseLong(call.argument("handle").toString());
                final int width = Integer.parseInt(call.argument("width").toString());
                final int height = Integer.parseInt(call.argument("height").toString());
                videoOutputManager.createOffscreen(handle, width, height, (id, wid, w, h) -> channel.invokeMethod("VideoOutput.Resize", new HashMap<String, Object>() {{
                    put("handle", handle);
                    put("id", id);
                    put("wid", wid);
                    put("rect", new HashMap<String, Object>() {{
                        put("left", 0);
                        put("top", 0);
                        put("width", w);
                        put("height", h);
                    }});
                }}));
                result.success(null);
                break;
            }
            case "VideoOutputManager.SetOffscreenSize": {
                final long handle = Long.parseLong(call.argument("handle").toString());
                final int width = Integer.parseInt(call.argument("width").toString());
                final int height = Integer.parseInt(call.argument("height").toString());
                videoOutputManager.setOffscreenSize(handle, width, height);
                result.success(null);
                break;
            }
            case "Utils.BenchmarkClip": {
                final String asset = call.argument("asset") == null
                        ? "bench_720p.mp4" : call.argument("asset").toString();
                result.success(Utils.benchmarkClipPath(appContext, asset));
                break;
            }
            case "VideoOutputManager.SetSurfaceSize": {
                final long handle = Long.parseLong(call.argument("handle"));
                final int width = Integer.parseInt(call.argument("width"));
                final int height = Integer.parseInt(call.argument("height"));
                videoOutputManager.setSurfaceSize(handle, width, height);
                result.success(null);
                break;
            }
            case "VideoOutputManager.SetSurfaceVisible": {
                final long handle = Long.parseLong(call.argument("handle").toString());
                final boolean visible = Boolean.TRUE.equals(call.argument("visible"));
                VideoSurfaceView.setVisibleForHandle(handle, visible);
                result.success(null);
                break;
            }
            case "VideoOutputManager.Dispose": {
                final long handle = Long.parseLong(call.argument("handle"));
                videoOutputManager.dispose(handle);
                result.success(null);
                break;
            }
            case "Utils.IsEmulator": {
                result.success(Utils.isEmulator());
                break;
            }
            case "Utils.SupportsYuvTarget": {
                result.success(Utils.supportsYuvTarget());
                break;
            }
            case "Utils.SupportsAImageReader": {
                result.success(Utils.supportsAImageReader());
                break;
            }
            case "Utils.GetGlRenderer": {
                result.success(Utils.glRenderer());
                break;
            }
            case "Utils.DeviceProfile": {
                result.success(Utils.deviceProfileJson(appContext));
                break;
            }
            case "Utils.BenchmarkDevice": {
                new Thread(new Runnable() {
                    @Override
                    public void run() {
                        String out;
                        try {
                            out = Utils.benchmarkDeviceJson();
                        } catch (Throwable e) {
                            out = "{\"error\":\"" + String.valueOf(e).replace("\"", "'") + "\"}";
                        }
                        final String res = out;
                        new android.os.Handler(android.os.Looper.getMainLooper()).post(new Runnable() {
                            @Override
                            public void run() {
                                result.success(res);
                            }
                        });
                    }
                }, "synthetic-bench").start();
                break;
            }
            case "Utils.LoadTierState": {
                result.success(Utils.loadTierState(appContext));
                break;
            }
            case "Utils.SaveTierState": {
                Utils.saveTierState(appContext, call.argument("state"));
                result.success(null);
                break;
            }
            case "Utils.ProbeHevc10": {
                final boolean force = call.argument("force") != null && (Boolean) call.argument("force");
                final android.content.Context pctx = appContext;
                new Thread(new Runnable() {
                    @Override
                    public void run() {
                        String out;
                        try {
                            out = Utils.probeHevc10Json(pctx, force);
                        } catch (Throwable e) {
                            out = "{\"state\":\"unknown\",\"k4\":\"unknown\"}";
                        }
                        final String res = out;
                        new android.os.Handler(android.os.Looper.getMainLooper()).post(new Runnable() {
                            @Override
                            public void run() {
                                result.success(res);
                            }
                        });
                    }
                }, "hevc10-probe-call").start();
                break;
            }
            default: {
                result.notImplemented();
                break;
            }
        }
    }

    @Override
    public void onDetachedFromEngine(@NonNull FlutterPluginBinding binding) {
        channel.setMethodCallHandler(null);
    }
}
