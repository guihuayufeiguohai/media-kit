/**
 * This file is a part of media_kit (https://github.com/media-kit/media-kit).
 * <p>
 * Copyright © 2021 & onwards, Hitesh Kumar Saini <saini123hitesh@gmail.com>.
 * All rights reserved.
 * Use of this source code is governed by MIT license that can be found in the LICENSE file.
 */
package com.alexmercerind.media_kit_video;

import android.os.Handler;
import android.os.Looper;
import android.util.Log;

import java.lang.reflect.Method;
import java.util.HashSet;
import java.util.LinkedHashMap;
import java.util.Locale;
import java.util.Map;
import java.util.Objects;

import io.flutter.view.TextureRegistry;

public class VideoOutput implements TextureRegistry.SurfaceProducer.Callback {
    private static final String TAG = "VideoOutput";
    private static final Method newGlobalObjectRef;
    private static final Method deleteGlobalObjectRef;
    private static final HashSet<Long> deletedGlobalObjectRefs = new HashSet<>();
    private static final Handler handler = new Handler(Looper.getMainLooper());

    static {
        try {
            // com.alexmercerind.mediakitandroidhelper.MediaKitAndroidHelper is part of package:media_kit_libs_android_video & package:media_kit_libs_android_audio packages.
            // Use reflection to invoke methods of com.alexmercerind.mediakitandroidhelper.MediaKitAndroidHelper.
            Class<?> mediaKitAndroidHelperClass = Class.forName("com.alexmercerind.mediakitandroidhelper.MediaKitAndroidHelper");
            newGlobalObjectRef = mediaKitAndroidHelperClass.getDeclaredMethod("newGlobalObjectRef", Object.class);
            deleteGlobalObjectRef = mediaKitAndroidHelperClass.getDeclaredMethod("deleteGlobalObjectRef", long.class);
            newGlobalObjectRef.setAccessible(true);
            deleteGlobalObjectRef.setAccessible(true);
        } catch (Throwable e) {
            Log.i("media_kit", "package:media_kit_libs_android_video missing. Make sure you have added it to pubspec.yaml.");
            throw new RuntimeException("Failed to initialize com.alexmercerind.media_kit_video.VideoOutput.");
        }
    }

    private long id = 0;
    private long wid = 0;

    private final TextureUpdateCallback textureUpdateCallback;

    private final TextureRegistry.SurfaceProducer surfaceProducer;

    private final Object lock = new Object();

    /**
     * One live SurfaceView surface per PlatformView instance (token).
     * <p>
     * Fullscreen playback in media_kit pushes a new route with a second Video
     * widget for the same controller/handle, so the main page and the
     * fullscreen page can both own a SurfaceView at the same time. Before this
     * registry a single shared `wid` was overwritten / nulled by whichever
     * SurfaceView was destroyed last, leaving mpv with wid=0 and vo=null
     * (no video) after entering/exiting fullscreen or returning from home.
     */
    private static final class SurfaceEntry {
        long token;
        android.view.Surface surface;
        long wid;
        int width;
        int height;
    }

    private final LinkedHashMap<Long, SurfaceEntry> surfaceEntries = new LinkedHashMap<>();
    private long currentSurfaceToken = 0;
    private int surfaceViewWidth = 0;
    private int surfaceViewHeight = 0;

    VideoOutput(TextureRegistry textureRegistryReference, TextureUpdateCallback textureUpdateCallback) {
        this.textureUpdateCallback = textureUpdateCallback;

        surfaceProducer = textureRegistryReference.createSurfaceProducer();
        surfaceProducer.setCallback(this);
    }

    public void dispose() {
        synchronized (lock) {
            try {
                surfaceProducer.getSurface().release();
            } catch (Throwable e) {
                Log.e(TAG, "dispose", e);
            }
            try {
                surfaceProducer.release();
            } catch (Throwable e) {
                Log.e(TAG, "dispose", e);
            }
            if (!surfaceEntries.isEmpty()) {
                for (SurfaceEntry entry : surfaceEntries.values()) {
                    final long widReference = entry.wid;
                    if (widReference != 0) {
                        handler.postDelayed(() -> deleteGlobalObjectRef(widReference), 5000);
                    }
                }
                surfaceEntries.clear();
                currentSurfaceToken = 0;
                wid = 0;
                id = -1;
            } else {
                onSurfaceCleanup();
            }
        }
    }

    public void setSurfaceSize(int width, int height) {
        setSurfaceSize(width, height, false);
    }

    private void setSurfaceSize(int width, int height, boolean force) {
        synchronized (lock) {
            try {
                if (!force && surfaceProducer.getWidth() == width && surfaceProducer.getHeight() == height) {
                    return;
                }
                surfaceProducer.setSize(width, height);
                onSurfaceAvailable();
            } catch (Throwable e) {
                Log.e(TAG, "setSurfaceSize", e);
            }
        }
    }

    @Override
    public void onSurfaceAvailable() {
        synchronized (lock) {
            Log.i(TAG, "onSurfaceAvailable");
            if (!surfaceEntries.isEmpty()) {
                // The SurfaceView owns the output; ignore the Flutter texture.
                return;
            }
            id = surfaceProducer.id();
            wid = newGlobalObjectRef(surfaceProducer.getSurface());
            textureUpdateCallback.onTextureUpdate(id, wid, surfaceProducer.getWidth(), surfaceProducer.getHeight());
        }
    }

    @Override
    public void onSurfaceCleanup() {
        synchronized (lock) {
            Log.i(TAG, "onSurfaceCleanup");
            if (!surfaceEntries.isEmpty()) {
                // SurfaceView mode: the texture producer is unused.
                return;
            }
            textureUpdateCallback.onTextureUpdate(id, 0, surfaceProducer.getWidth(), surfaceProducer.getHeight());
            if (wid != 0) {
                final long widReference = wid;
                handler.postDelayed(() -> deleteGlobalObjectRef(widReference), 5000);
            }
        }
    }

    private SurfaceEntry currentEntry() {
        SurfaceEntry entry = surfaceEntries.get(currentSurfaceToken);
        if (entry != null) {
            return entry;
        }
        SurfaceEntry last = null;
        for (Map.Entry<Long, SurfaceEntry> e : surfaceEntries.entrySet()) {
            last = e.getValue();
        }
        return last;
    }

    /**
     * Registers or removes the surface of one SurfaceView (token).
     * <p>
     * null surface only removes that token's entry; if it was not the current
     * one the active surface keeps rendering. When the current view goes away
     * we fall back to another live SurfaceView (the page revealed by exiting
     * fullscreen) instead of clearing wid, and only report wid=0 when no
     * SurfaceView remains.
     */
    public void setSurface(long token, android.view.Surface surface, int width, int height) {
        synchronized (lock) {
            Log.i(TAG, String.format(Locale.ENGLISH, "setSurface: token=%d %s %dx%d", token, surface, width, height));
            if (surface == null) {
                SurfaceEntry removed = surfaceEntries.remove(token);
                if (removed != null && removed.wid != 0) {
                    final long widReference = removed.wid;
                    handler.postDelayed(() -> deleteGlobalObjectRef(widReference), 5000);
                }
                if (token != currentSurfaceToken && currentSurfaceToken != 0) {
                    // A non-current SurfaceView went away; keep the active one.
                    return;
                }
                final SurfaceEntry fallback = currentEntry();
                if (fallback != null) {
                    currentSurfaceToken = fallback.token;
                    surfaceViewWidth = fallback.width;
                    surfaceViewHeight = fallback.height;
                    wid = fallback.wid;
                    id = -1;
                    textureUpdateCallback.onTextureUpdate(id, wid, fallback.width, fallback.height);
                    return;
                }
                currentSurfaceToken = 0;
                wid = 0;
                id = -1;
                textureUpdateCallback.onTextureUpdate(id, 0, surfaceViewWidth, surfaceViewHeight);
                return;
            }
            SurfaceEntry entry = surfaceEntries.get(token);
            if (entry == null) {
                entry = new SurfaceEntry();
                entry.token = token;
                entry.surface = surface;
                entry.wid = newGlobalObjectRef(surface);
                surfaceEntries.put(token, entry);
            } else if (!surface.equals(entry.surface)) {
                final long oldWid = entry.wid;
                if (oldWid != 0) {
                    handler.postDelayed(() -> deleteGlobalObjectRef(oldWid), 5000);
                }
                entry.surface = surface;
                entry.wid = newGlobalObjectRef(surface);
            }
            entry.width = width;
            entry.height = height;
            currentSurfaceToken = token;
            surfaceViewWidth = width;
            surfaceViewHeight = height;
            wid = entry.wid;
            id = -1;
            textureUpdateCallback.onTextureUpdate(id, wid, width, height);
        }
    }

    private static long newGlobalObjectRef(Object object) {
        Log.i(TAG, String.format(Locale.ENGLISH, "newGlobalRef: object = %s", object));
        try {
            return (long) Objects.requireNonNull(newGlobalObjectRef.invoke(null, object));
        } catch (Throwable e) {
            Log.e(TAG, "newGlobalRef", e);
            return 0;
        }
    }

    private static void deleteGlobalObjectRef(long ref) {
        if (deletedGlobalObjectRefs.contains(ref)) {
            Log.i(TAG, String.format(Locale.ENGLISH, "deleteGlobalObjectRef: ref = %d ALREADY DELETED", ref));
            return;
        }
        if (deletedGlobalObjectRefs.size() > 100) {
            deletedGlobalObjectRefs.clear();
        }
        deletedGlobalObjectRefs.add(ref);
        Log.i(TAG, String.format(Locale.ENGLISH, "deleteGlobalObjectRef: ref = %d", ref));
        try {
            deleteGlobalObjectRef.invoke(null, ref);
        } catch (Throwable e) {
            Log.e(TAG, "deleteGlobalObjectRef", e);
        }
    }
}
