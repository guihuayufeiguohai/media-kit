/**
 * This file is a part of media_kit (https://github.com/media-kit/media-kit).
 * <p>
 * Copyright © 2021 & onwards, Hitesh Kumar Saini <saini123hitesh@gmail.com>.
 * All rights reserved.
 * Use of this source code is governed by MIT license that can be found in the LICENSE file.
 */
package com.alexmercerind.media_kit_video;

import android.content.Context;

import java.util.Map;

import io.flutter.plugin.common.StandardMessageCodec;
import io.flutter.plugin.platform.PlatformView;
import io.flutter.plugin.platform.PlatformViewFactory;

/**
 * Factory for the "media_kit_video/video_surface_view" platform view.
 * <p>
 * creationParams: { "handle": "<mpv player handle>" }
 */
public class VideoSurfaceViewFactory extends PlatformViewFactory {
    private final VideoOutputManager manager;

    VideoSurfaceViewFactory(VideoOutputManager manager) {
        super(StandardMessageCodec.INSTANCE);
        this.manager = manager;
    }

    @Override
    public PlatformView create(Context context, int viewId, Object args) {
        long handle = 0;
        if (args instanceof Map) {
            final Object value = ((Map<?, ?>) args).get("handle");
            if (value != null) {
                try {
                    handle = Long.parseLong(value.toString());
                } catch (Throwable ignored) {
                }
            }
        }
        return new VideoSurfaceView(context, handle, manager);
    }
}
