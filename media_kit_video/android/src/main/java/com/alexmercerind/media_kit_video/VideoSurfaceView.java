/**
 * This file is a part of media_kit (https://github.com/media-kit/media-kit).
 * <p>
 * Copyright © 2021 & onwards, Hitesh Kumar Saini <saini123hitesh@gmail.com>.
 * All rights reserved.
 * Use of this source code is governed by MIT license that can be found in the LICENSE file.
 */
package com.alexmercerind.media_kit_video;

import android.content.Context;
import android.view.SurfaceHolder;
import android.view.SurfaceView;
import android.view.View;

import io.flutter.plugin.platform.PlatformView;

/**
 * Android SurfaceView platform view used by the "surfaceView" output mode.
 * <p>
 * The SurfaceView's Surface is handed to mpv as --wid, so frames are rendered
 * straight into an independent layer and composited by SurfaceFlinger. This
 * avoids Flutter's external-texture composition of the video frames (the
 * raster thread no longer touches 4K video textures).
 */
public class VideoSurfaceView extends SurfaceView implements PlatformView, SurfaceHolder.Callback {
    /**
     * Unique per PlatformView instance. Fullscreen playback pushes a second
     * route with another [Video] sharing the same controller/handle, so two
     * SurfaceViews can be alive for one [VideoOutput]. The token lets
     * VideoOutput tell whose surface is being destroyed instead of letting
     * a stale view clear the live one (which left wid=0 / vo=null forever
     * after exiting fullscreen or returning from background).
     */
    private static final java.util.concurrent.atomic.AtomicLong NEXT_TOKEN =
            new java.util.concurrent.atomic.AtomicLong(1);
    private final long handle;
    private final long token = NEXT_TOKEN.getAndIncrement();
    private final VideoOutputManager manager;

    VideoSurfaceView(Context context, long handle, VideoOutputManager manager) {
        super(context);
        this.handle = handle;
        this.manager = manager;
        getHolder().addCallback(this);
        // Keep the SurfaceView's surface above the FlutterView surface.
        setZOrderMediaOverlay(true);
    }

    @Override
    public View getView() {
        return this;
    }

    @Override
    public void dispose() {
        getHolder().removeCallback(this);
        manager.setSurface(handle, token, null, 0, 0);
    }

    @Override
    public void surfaceCreated(SurfaceHolder holder) {
        manager.setSurface(handle, token, holder.getSurface(), getWidth(), getHeight());
    }

    @Override
    public void surfaceChanged(SurfaceHolder holder, int format, int width, int height) {
        manager.setSurface(handle, token, holder.getSurface(), width, height);
    }

    @Override
    public void surfaceDestroyed(SurfaceHolder holder) {
        manager.setSurface(handle, token, null, 0, 0);
    }
}
