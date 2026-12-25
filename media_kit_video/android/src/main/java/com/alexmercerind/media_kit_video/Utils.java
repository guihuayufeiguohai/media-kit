/**
 * This file is a part of media_kit (https://github.com/media-kit/media-kit).
 * <p>
 * Copyright © 2021 & onwards, Hitesh Kumar Saini <saini123hitesh@gmail.com>.
 * All rights reserved.
 * Use of this source code is governed by MIT license that can be found in the LICENSE file.
 */
package com.alexmercerind.media_kit_video;

import android.opengl.EGL14;
import android.opengl.EGLConfig;
import android.opengl.EGLContext;
import android.opengl.EGLDisplay;
import android.opengl.EGLSurface;
import android.opengl.GLES30;
import android.os.Build;
import android.app.ActivityManager;
import android.content.Context;
import android.content.SharedPreferences;
import android.content.pm.PackageInfo;
import android.hardware.display.DisplayManager;
import android.media.MediaCodec;
import android.media.MediaCodecInfo;
import android.media.MediaCodecList;
import android.media.MediaExtractor;
import android.media.MediaFormat;
import android.util.DisplayMetrics;
import android.view.Display;

import org.json.JSONObject;

import java.io.File;
import java.io.FileOutputStream;
import java.io.InputStream;
import java.io.OutputStream;
import java.nio.ByteBuffer;

import io.flutter.Log;


public abstract class Utils {
    private static final String TAG = "Utils";


    public static boolean isEmulator() {
        try {
            // https://github.com/fluttercommunity/plus_plugins/blob/ff54dc49230ee5f8b772a3326d4ff3758618df80/packages/device_info_plus/device_info_plus/android/src/main/kotlin/dev/fluttercommunity/plus/device_info/MethodCallHandlerImpl.kt#L110-L125
            return Build.BRAND.startsWith("generic") && Build.DEVICE.startsWith("generic")
                    || Build.FINGERPRINT.startsWith("generic")
                    || Build.FINGERPRINT.startsWith("unknown")
                    || Build.HARDWARE.contains("goldfish")
                    || Build.HARDWARE.contains("ranchu")
                    || Build.MODEL.contains("google_sdk")
                    || Build.MODEL.contains("Emulator")
                    || Build.MODEL.contains("Android SDK built for x86")
                    || Build.MANUFACTURER.contains("Genymotion")
                    || Build.PRODUCT.contains("sdk_google")
                    || Build.PRODUCT.contains("google_sdk")
                    || Build.PRODUCT.contains("sdk")
                    || Build.PRODUCT.contains("sdk_x86")
                    || Build.PRODUCT.contains("vbox86p")
                    || Build.PRODUCT.contains("emulator")
                    || Build.PRODUCT.contains("simulator");
        } catch (Throwable e) {
            Log.e(TAG, "isEmulator", e);
        }
        return false;
    }

    /**
     * Whether the GLES driver exposes GL_EXT_YUV_target (and ESSL3 external
     * textures), i.e. whether the Y2Y zero-copy external sampler
     * (__samplerExternal2DY2YEXT) is usable. Probed with a throwaway EGL
     * context so it can be queried before any video output exists.
     */
    public static boolean supportsYuvTarget() {
        return queryGl().contains("GL_EXT_YUV_target");
    }

    /**
     * Whether mpv's MediaCodec zero-copy interop (hwdec=mediacodec, the
     * `aimagereader` hwdec) can load on this device. It resolves
     * AImageReader_newWithUsage (API 28) plus AImage_getHardwareBuffer,
     * AHardwareBuffer_describe and ANativeWindow_toSurface (API 26); on
     * Android 7.x/8.x those symbols do not exist in libmediandk/libandroid,
     * so the hwdec fails with "Could not resolve symbol" and mpv falls back
     * to byte-buffer copy (or software decoding for Dolby Vision P5).
     */
    public static boolean supportsAImageReader() {
        return Build.VERSION.SDK_INT >= 28;
    }

    /**
     * Returns the GL_RENDERER string (e.g. "Adreno (TM) 660", "Mali-G31").
     * Used to tier devices: low-end GPUs get an SDR / low-res render path so
     * Dolby Vision still plays smoothly with correct color.
     */
    public static String glRenderer() {
        final String info = queryGl();
        final int idx = info.indexOf('\n');
        return idx >= 0 ? info.substring(idx + 1) : "";
    }

    /**
     * Probes a throwaway EGL/GLES3 context and returns
     * "<GL_EXTENSIONS string>\n<GL_RENDERER>".
     */
    private static String queryGl() {
        EGLDisplay display = EGL14.EGL_NO_DISPLAY;
        EGLContext context = EGL14.EGL_NO_CONTEXT;
        EGLSurface surface = EGL14.EGL_NO_SURFACE;
        try {
            display = EGL14.eglGetDisplay(EGL14.EGL_DEFAULT_DISPLAY);
            if (display == EGL14.EGL_NO_DISPLAY) {
                Log.i(TAG, "queryGl: eglGetDisplay failed");
                return "";
            }
            final int[] version = new int[2];
            if (!EGL14.eglInitialize(display, version, 0, version, 1)) {
                Log.i(TAG, "queryGl: eglInitialize failed");
                return "";
            }
            final int[] configAttribs = {
                    EGL14.EGL_RENDERABLE_TYPE, 0x40 /* EGL_OPENGL_ES3_BIT_KHR */,
                    EGL14.EGL_SURFACE_TYPE, EGL14.EGL_PBUFFER_BIT,
                    EGL14.EGL_RED_SIZE, 8,
                    EGL14.EGL_GREEN_SIZE, 8,
                    EGL14.EGL_BLUE_SIZE, 8,
                    EGL14.EGL_NONE
            };
            final EGLConfig[] configs = new EGLConfig[1];
            final int[] numConfigs = new int[1];
            if (!EGL14.eglChooseConfig(display, configAttribs, 0, configs, 0, 1, numConfigs, 0)
                    || numConfigs[0] == 0) {
                Log.i(TAG, "queryGl: no ES3 config (num=" + numConfigs[0] + ")");
                return "";
            }
            final int[] contextAttribs = {
                    EGL14.EGL_CONTEXT_CLIENT_VERSION, 3,
                    EGL14.EGL_NONE
            };
            context = EGL14.eglCreateContext(display, configs[0], EGL14.EGL_NO_CONTEXT,
                    contextAttribs, 0);
            if (context == EGL14.EGL_NO_CONTEXT) {
                Log.i(TAG, "queryGl: eglCreateContext(ES3) failed, err="
                        + EGL14.eglGetError());
                return "";
            }
            final int[] surfaceAttribs = {
                    EGL14.EGL_WIDTH, 1,
                    EGL14.EGL_HEIGHT, 1,
                    EGL14.EGL_NONE
            };
            surface = EGL14.eglCreatePbufferSurface(display, configs[0], surfaceAttribs, 0);
            if (surface == EGL14.EGL_NO_SURFACE) {
                Log.i(TAG, "queryGl: eglCreatePbufferSurface failed");
                return "";
            }
            if (!EGL14.eglMakeCurrent(display, surface, surface, context)) {
                Log.i(TAG, "queryGl: eglMakeCurrent failed");
                return "";
            }
            final String extensions = GLES30.glGetString(GLES30.GL_EXTENSIONS);
            final String renderer = GLES30.glGetString(GLES30.GL_RENDERER);
            Log.i(TAG, "queryGl: renderer=" + renderer
                    + ", YUV_target=" + (extensions != null && extensions.contains("GL_EXT_YUV_target")));
            return (extensions == null ? "" : extensions) + "\n"
                    + (renderer == null ? "" : renderer);
        } catch (Throwable e) {
            Log.e(TAG, "queryGl", e);
            return "";
        } finally {
            try {
                EGL14.eglMakeCurrent(display, EGL14.EGL_NO_SURFACE, EGL14.EGL_NO_SURFACE,
                        EGL14.EGL_NO_CONTEXT);
                if (surface != EGL14.EGL_NO_SURFACE) {
                    EGL14.eglDestroySurface(display, surface);
                }
                if (context != EGL14.EGL_NO_CONTEXT) {
                    EGL14.eglDestroyContext(display, context);
                }
                // NOTE: do NOT call eglTerminate(display) here. EGL_DEFAULT_DISPLAY
                // is shared process-wide with the Flutter engine; terminating it
                // tears down the engine's EGL state and can corrupt rendering.
            } catch (Throwable ignored) {
            }
        }
    }

    // ------------------------------------------------------------------
    // Auto tier: device profile, synthetic benchmark, tier state cache
    // ------------------------------------------------------------------

    public static String deviceProfileJson(Context ctx) {
        JSONObject o = new JSONObject();
        try {
            final String info = queryGl();
            final int nl = info.indexOf('\n');
            final String ext = nl >= 0 ? info.substring(0, nl) : info;
            final String renderer = nl >= 0 ? info.substring(nl + 1) : "";
            o.put("renderer", renderer);
            o.put("yuvTarget", ext.contains("GL_EXT_YUV_target"));
            o.put("oesExternal", ext.contains("GL_OES_EGL_image_external"));
            o.put("oesExternalEssl3", ext.contains("GL_OES_EGL_image_external_essl3"));
            o.put("sdkInt", Build.VERSION.SDK_INT);
            try {
                ActivityManager am = (ActivityManager) ctx.getSystemService(Context.ACTIVITY_SERVICE);
                ActivityManager.MemoryInfo mi = new ActivityManager.MemoryInfo();
                am.getMemoryInfo(mi);
                o.put("ramMb", mi.totalMem / (1024 * 1024));
            } catch (Throwable ignored) {
                o.put("ramMb", 0);
            }
            o.put("cpuCores", Runtime.getRuntime().availableProcessors());
            try {
                DisplayMetrics dm = ctx.getResources().getDisplayMetrics();
                o.put("screenW", Math.max(dm.widthPixels, dm.heightPixels));
                o.put("screenH", Math.min(dm.widthPixels, dm.heightPixels));
                float refresh = 60f;
                DisplayManager dmgr = (DisplayManager) ctx.getSystemService(Context.DISPLAY_SERVICE);
                if (dmgr != null) {
                    Display d = dmgr.getDisplay(Display.DEFAULT_DISPLAY);
                    if (d != null) refresh = d.getRefreshRate();
                }
                o.put("refreshHz", refresh);
            } catch (Throwable ignored) {
                o.put("screenW", 1920);
                o.put("screenH", 1080);
                o.put("refreshHz", 60);
            }
            try {
                PackageInfo pi = ctx.getPackageManager().getPackageInfo(ctx.getPackageName(), 0);
                o.put("appVersion", pi.versionName == null ? "" : pi.versionName);
                o.put("appVersionCode", Build.VERSION.SDK_INT >= 28 ? (int) pi.getLongVersionCode() : pi.versionCode);
            } catch (Throwable ignored) {
                o.put("appVersion", "");
                o.put("appVersionCode", 0);
            }

            // 备注：原生杜比直出 L-1（mediacodec_embed / ANativeWindow 直通，需 video/dolby-vision 硬解）
            // 暂无验证设备，已暂缓；不扫描/不上报杜比解码器探测，也不参与档位决策，不影响性能。
            // 未来接入时再在此恢复 MediaCodecList 的 video/dolby-vision 能力探测。
            boolean hevcHw = false, hevcMain10 = false, surface = false, p010 = false, nv12 = false;
            try {
                MediaCodecList list = new MediaCodecList(MediaCodecList.REGULAR_CODECS);
                for (MediaCodecInfo ci : list.getCodecInfos()) {
                    if (ci.isEncoder()) continue;
                    boolean hw = Build.VERSION.SDK_INT >= 29
                            ? ci.isHardwareAccelerated()
                            : !ci.getName().startsWith("OMX.google.") && !ci.getName().startsWith("c2.android.");
                    for (String mime : ci.getSupportedTypes()) {
                        if (!mime.equalsIgnoreCase(MediaFormat.MIMETYPE_VIDEO_HEVC) || !hw) continue;
                        try {
                            MediaCodecInfo.CodecCapabilities caps = ci.getCapabilitiesForType(mime);
                            hevcHw = true;
                            boolean main10 = false;
                            for (MediaCodecInfo.CodecProfileLevel pl : caps.profileLevels) {
                                if (pl.profile == MediaCodecInfo.CodecProfileLevel.HEVCProfileMain10
                                        || pl.profile == MediaCodecInfo.CodecProfileLevel.HEVCProfileMain10HDR10
                                        || pl.profile == MediaCodecInfo.CodecProfileLevel.HEVCProfileMain10HDR10Plus) {
                                    main10 = true;
                                }
                            }
                            if (main10) hevcMain10 = true;
                            for (int cf : caps.colorFormats) {
                                if (cf == 0x7F000789) surface = true;
                                if (cf == 54 || cf == 0x36) p010 = true;
                                if (cf == 21 || cf == 0x13 || cf == 0x7F420888) nv12 = true;
                            }
                        } catch (Throwable ignored) {
                        }
                    }
                }
            } catch (Throwable e) {
                Log.e(TAG, "profile codec scan", e);
            }
            o.put("hevcHw", hevcHw);
            o.put("hevcMain10", hevcMain10);
            o.put("surface", surface);
            o.put("p010", p010);
            o.put("nv12", nv12);

            // True HDR10 direct output capability: EGL BT.2020 PQ window
            // surface (EGL_EXT_gl_colorspace_bt2020_pq) + HDR10/HLG display.
            boolean eglPq = false;
            try {
                EGLDisplay ed = EGL14.eglGetDisplay(EGL14.EGL_DEFAULT_DISPLAY);
                int[] ev = new int[2];
                if (ed != EGL14.EGL_NO_DISPLAY && EGL14.eglInitialize(ed, ev, 0, ev, 1)) {
                    String eext = EGL14.eglQueryString(ed, 0x3055 /* EGL_EXTENSIONS */);
                    eglPq = eext != null && eext.contains("EGL_EXT_gl_colorspace_bt2020_pq");
                }
            } catch (Throwable ignored) {
            }
            boolean hdrDisplay = false;
            try {
                DisplayManager hdm = (DisplayManager) ctx.getSystemService(Context.DISPLAY_SERVICE);
                if (hdm != null) {
                    Display hd = hdm.getDisplay(Display.DEFAULT_DISPLAY);
                    if (hd != null) {
                        Display.HdrCapabilities hc = hd.getHdrCapabilities();
                        if (hc != null) {
                            for (int t : hc.getSupportedHdrTypes()) {
                                if (t == Display.HdrCapabilities.HDR_TYPE_HDR10
                                        || t == Display.HdrCapabilities.HDR_TYPE_HLG) {
                                    hdrDisplay = true;
                                }
                            }
                        }
                    }
                }
            } catch (Throwable ignored) {
            }
            o.put("hdrOutput", eglPq && hdrDisplay);
            Log.i(TAG, "hdrOutput: eglPq=" + eglPq + " hdrDisplay=" + hdrDisplay);
        } catch (Throwable e) {
            Log.e(TAG, "deviceProfileJson", e);
        }
        return o.toString();
    }

    public static String loadTierState(Context ctx) {
        try {
            SharedPreferences sp = ctx.getSharedPreferences("media_kit_tier", Context.MODE_PRIVATE);
            return sp.getString("state", "");
        } catch (Throwable e) {
            return "";
        }
    }

    public static void saveTierState(Context ctx, String json) {
        try {
            SharedPreferences sp = ctx.getSharedPreferences("media_kit_tier", Context.MODE_PRIVATE);
            sp.edit().putString("state", json == null ? "" : json).apply();
        } catch (Throwable e) {
            Log.e(TAG, "saveTierState", e);
        }
    }

    private static int compileShader(int type, String src) {
        int s = GLES30.glCreateShader(type);
        GLES30.glShaderSource(s, src);
        GLES30.glCompileShader(s);
        int[] ok = new int[1];
        GLES30.glGetShaderiv(s, GLES30.GL_COMPILE_STATUS, ok, 0);
        if (ok[0] == 0) {
            Log.e(TAG, "shader compile failed: " + GLES30.glGetShaderInfoLog(s));
            GLES30.glDeleteShader(s);
            return 0;
        }
        return s;
    }

    private static int linkProgram(String vs, String fs) {
        int v = compileShader(GLES30.GL_VERTEX_SHADER, vs);
        int f = compileShader(GLES30.GL_FRAGMENT_SHADER, fs);
        if (v == 0 || f == 0) return 0;
        int p = GLES30.glCreateProgram();
        GLES30.glAttachShader(p, v);
        GLES30.glAttachShader(p, f);
        GLES30.glLinkProgram(p);
        int[] ok = new int[1];
        GLES30.glGetProgramiv(p, GLES30.GL_LINK_STATUS, ok, 0);
        GLES30.glDeleteShader(v);
        GLES30.glDeleteShader(f);
        if (ok[0] == 0) {
            Log.e(TAG, "program link failed: " + GLES30.glGetProgramInfoLog(p));
            GLES30.glDeleteProgram(p);
            return 0;
        }
        return p;
    }

    private static float benchProgram(int prog, int texY, int texUV, int w, int h) {
        GLES30.glUseProgram(prog);
        GLES30.glActiveTexture(GLES30.GL_TEXTURE0);
        GLES30.glBindTexture(GLES30.GL_TEXTURE_2D, texY);
        GLES30.glUniform1i(GLES30.glGetUniformLocation(prog, "u_texY"), 0);
        GLES30.glActiveTexture(GLES30.GL_TEXTURE1);
        GLES30.glBindTexture(GLES30.GL_TEXTURE_2D, texUV);
        GLES30.glUniform1i(GLES30.glGetUniformLocation(prog, "u_texUV"), 1);
        GLES30.glDrawArrays(GLES30.GL_TRIANGLES, 0, 3);
        GLES30.glDrawArrays(GLES30.GL_TRIANGLES, 0, 3);
        GLES30.glFinish();
        int frames = w >= 3840 ? 4 : 6;
        long t0 = System.nanoTime();
        for (int i = 0; i < frames; i++) GLES30.glDrawArrays(GLES30.GL_TRIANGLES, 0, 3);
        GLES30.glFinish();
        long dt = System.nanoTime() - t0;
        return frames * 1e9f / Math.max(1, dt);
    }

    private static double round1(double v) {
        return Math.round(v * 10.0) / 10.0;
    }

    public static String benchmarkDeviceJson() {
        JSONObject out = new JSONObject();
        EGLDisplay display = EGL14.EGL_NO_DISPLAY;
        EGLContext context = EGL14.EGL_NO_CONTEXT;
        EGLSurface surface = EGL14.EGL_NO_SURFACE;
        int[] texY = new int[1], texUV = new int[1], texOut = new int[1], fbo = new int[1];
        int progFast = 0, progFull = 0;
        try {
            display = EGL14.eglGetDisplay(EGL14.EGL_DEFAULT_DISPLAY);
            int[] ver = new int[2];
            if (!EGL14.eglInitialize(display, ver, 0, ver, 1)) {
                out.put("error", "eglInitialize");
                return out.toString();
            }
            int[] cfgAttr = {
                    EGL14.EGL_RENDERABLE_TYPE, 0x40,
                    EGL14.EGL_SURFACE_TYPE, EGL14.EGL_PBUFFER_BIT,
                    EGL14.EGL_RED_SIZE, 8,
                    EGL14.EGL_GREEN_SIZE, 8,
                    EGL14.EGL_BLUE_SIZE, 8,
                    EGL14.EGL_NONE
            };
            EGLConfig[] cfgs = new EGLConfig[1];
            int[] nc = new int[1];
            if (!EGL14.eglChooseConfig(display, cfgAttr, 0, cfgs, 0, 1, nc, 0) || nc[0] == 0) {
                out.put("error", "noConfig");
                return out.toString();
            }
            context = EGL14.eglCreateContext(display, cfgs[0], EGL14.EGL_NO_CONTEXT,
                    new int[]{EGL14.EGL_CONTEXT_CLIENT_VERSION, 3, EGL14.EGL_NONE}, 0);
            surface = EGL14.eglCreatePbufferSurface(display, cfgs[0],
                    new int[]{EGL14.EGL_WIDTH, 16, EGL14.EGL_HEIGHT, 16, EGL14.EGL_NONE}, 0);
            if (context == EGL14.EGL_NO_CONTEXT || surface == EGL14.EGL_NO_SURFACE
                    || !EGL14.eglMakeCurrent(display, surface, surface, context)) {
                out.put("error", "context");
                return out.toString();
            }
            final String vs = "#version 300 es\n"
                    + "out vec2 v_uv;\n"
                    + "void main() {\n"
                    + "  vec2 p = vec2(float((gl_VertexID & 1) << 2) - 1.0, float((gl_VertexID & 2) << 1) - 1.0);\n"
                    + "  v_uv = p * 0.5 + 0.5;\n"
                    + "  gl_Position = vec4(p, 0.0, 1.0);\n"
                    + "}\n";
            final String fsFast = "#version 300 es\n"
                    + "precision highp float;\n"
                    + "uniform sampler2D u_texY;\n"
                    + "uniform sampler2D u_texUV;\n"
                    + "in vec2 v_uv;\n"
                    + "out vec4 fragColor;\n"
                    + "vec3 pq_eotf(vec3 x) { return pow(max(x, vec3(0.0)), vec3(6.0)); }\n"
                    + "void main() {\n"
                    + "  vec3 acc = vec3(0.0);\n"
                    + "  for (int i = 0; i < 4; i++) {\n"
                    + "    vec2 uv = v_uv + vec2(float(i) * 0.011, float(i) * 0.007);\n"
                    + "    vec3 yuv = vec3(texture(u_texY, uv).r, texture(u_texUV, uv).rg);\n"
                    + "    mat3 m = mat3(1.164, 1.164, 1.164, 0.0, -0.213, -0.533, 1.793, 0.0, -2.112);\n"
                    + "    vec3 rgb = m * (yuv - vec3(0.0625, 0.5, 0.5));\n"
                    + "    vec3 tm = clamp(rgb * 1.1, 0.0, 1.0);\n"
                    + "    tm = tm / (tm + vec3(0.5)) * 1.5;\n"
                    + "    vec3 lin = pq_eotf(tm);\n"
                    + "    mat3 g = mat3(1.6605, -0.5876, -0.0728, -0.1246, 1.1329, -0.0083, -0.0182, -0.1006, 1.1187);\n"
                    + "    acc += g * lin;\n"
                    + "  }\n"
                    + "  fragColor = vec4(clamp(acc * 0.25, 0.0, 1.0), 1.0);\n"
                    + "}\n";
            final String fsFull = "#version 300 es\n"
                    + "precision highp float;\n"
                    + "uniform sampler2D u_texY;\n"
                    + "uniform sampler2D u_texUV;\n"
                    + "in vec2 v_uv;\n"
                    + "out vec4 fragColor;\n"
                    + "vec3 pq_eotf(vec3 x) { return pow(max(x, vec3(0.0)), vec3(6.0)); }\n"
                    + "vec3 pq_oetf(vec3 x) { return pow(max(x, vec3(0.0)), vec3(0.1666667)); }\n"
                    + "void main() {\n"
                    + "  vec3 acc = vec3(0.0);\n"
                    + "  for (int i = 0; i < 6; i++) {\n"
                    + "    vec2 uv = v_uv + vec2(float(i) * 0.011, float(i) * 0.007);\n"
                    + "    vec3 yuv = vec3(texture(u_texY, uv).r, texture(u_texUV, uv).rg);\n"
                    + "    vec2 uv2 = texture(u_texUV, uv * 0.5 + 0.25).rg;\n"
                    + "    mat3 m = mat3(1.164, 1.164, 1.164, 0.0, -0.213, -0.533, 1.793, 0.0, -2.112);\n"
                    + "    vec3 rgb = m * (yuv - vec3(0.0625, 0.5, 0.5)) + vec3(uv2.x, uv2.y, uv2.x) * 0.01;\n"
                    + "    vec3 lin = pq_eotf(rgb);\n"
                    + "    mat3 rgb2lms = mat3(0.4122, 0.2119, 0.0883, 0.3576, 0.7152, 0.1192, 0.1805, 0.0722, 0.9505);\n"
                    + "    vec3 lms = rgb2lms * lin;\n"
                    + "    lms = lms + 0.02 * vec3(lms.g * lms.b, lms.r * lms.b, lms.r * lms.g);\n"
                    + "    mat3 lms2ipt = mat3(0.4, 4.455, 0.8056, 0.4, -4.851, 0.3572, 0.2, 0.396, -1.1628);\n"
                    + "    vec3 ipt = lms2ipt * lms;\n"
                    + "    ipt.x = ipt.x / (ipt.x + 0.4) * 1.4;\n"
                    + "    mat3 ipt2lms = mat3(1.0, 1.0, 1.0, 0.0975689, -0.113876, 0.0326151, 0.205226, 0.133217, -0.676887);\n"
                    + "    vec3 lms2 = ipt2lms * ipt;\n"
                    + "    mat3 lms2rgb = mat3(3.4368148, -0.7910582, -0.0257268, -2.5067738, 1.9836017, -0.0991418, 0.0699519, -0.1925448, 1.1248741);\n"
                    + "    vec3 rgb2 = lms2rgb * lms2;\n"
                    + "    vec3 tm = pq_oetf(rgb2);\n"
                    + "    tm = tm / (tm + vec3(0.5)) * 1.5;\n"
                    + "    mat3 g = mat3(1.6605, -0.5876, -0.0728, -0.1246, 1.1329, -0.0083, -0.0182, -0.1006, 1.1187);\n"
                    + "    acc += g * tm;\n"
                    + "  }\n"
                    + "  fragColor = vec4(clamp(acc * 0.1666667, 0.0, 1.0), 1.0);\n"
                    + "}\n";
            progFast = linkProgram(vs, fsFast);
            progFull = linkProgram(vs, fsFull);
            if (progFast == 0 || progFull == 0) {
                out.put("error", "shader");
                return out.toString();
            }
            final int yW = 640, yH = 360, uvW = 320, uvH = 180;
            GLES30.glGenTextures(1, texY, 0);
            GLES30.glBindTexture(GLES30.GL_TEXTURE_2D, texY[0]);
            ByteBuffer yData = ByteBuffer.allocateDirect(yW * yH);
            for (int i = 0; i < yW * yH; i++) yData.put((byte) ((i * 7) & 0xFF));
            yData.position(0);
            GLES30.glTexImage2D(GLES30.GL_TEXTURE_2D, 0, GLES30.GL_R8, yW, yH, 0,
                    GLES30.GL_RED, GLES30.GL_UNSIGNED_BYTE, yData);
            GLES30.glTexParameteri(GLES30.GL_TEXTURE_2D, GLES30.GL_TEXTURE_MIN_FILTER, GLES30.GL_LINEAR);
            GLES30.glTexParameteri(GLES30.GL_TEXTURE_2D, GLES30.GL_TEXTURE_MAG_FILTER, GLES30.GL_LINEAR);
            GLES30.glTexParameteri(GLES30.GL_TEXTURE_2D, GLES30.GL_TEXTURE_WRAP_S, GLES30.GL_CLAMP_TO_EDGE);
            GLES30.glTexParameteri(GLES30.GL_TEXTURE_2D, GLES30.GL_TEXTURE_WRAP_T, GLES30.GL_CLAMP_TO_EDGE);
            GLES30.glGenTextures(1, texUV, 0);
            GLES30.glBindTexture(GLES30.GL_TEXTURE_2D, texUV[0]);
            ByteBuffer uvData = ByteBuffer.allocateDirect(uvW * uvH * 2);
            for (int i = 0; i < uvW * uvH * 2; i++) uvData.put((byte) ((i * 13) & 0xFF));
            uvData.position(0);
            GLES30.glTexImage2D(GLES30.GL_TEXTURE_2D, 0, GLES30.GL_RG8, uvW, uvH, 0,
                    GLES30.GL_RG, GLES30.GL_UNSIGNED_BYTE, uvData);
            GLES30.glTexParameteri(GLES30.GL_TEXTURE_2D, GLES30.GL_TEXTURE_MIN_FILTER, GLES30.GL_LINEAR);
            GLES30.glTexParameteri(GLES30.GL_TEXTURE_2D, GLES30.GL_TEXTURE_MAG_FILTER, GLES30.GL_LINEAR);
            GLES30.glTexParameteri(GLES30.GL_TEXTURE_2D, GLES30.GL_TEXTURE_WRAP_S, GLES30.GL_CLAMP_TO_EDGE);
            GLES30.glTexParameteri(GLES30.GL_TEXTURE_2D, GLES30.GL_TEXTURE_WRAP_T, GLES30.GL_CLAMP_TO_EDGE);
            GLES30.glGenTextures(1, texOut, 0);
            GLES30.glGenFramebuffers(1, fbo, 0);
            int[] widths = {1280, 1920, 2560, 3840};
            int[] heights = {720, 1080, 1440, 2160};
            String[] keys = {"720", "1080", "1440", "2160"};
            JSONObject fast = new JSONObject(), full = new JSONObject();
            for (int r = 0; r < widths.length; r++) {
                int w = widths[r], h = heights[r];
                GLES30.glBindTexture(GLES30.GL_TEXTURE_2D, texOut[0]);
                GLES30.glTexImage2D(GLES30.GL_TEXTURE_2D, 0, GLES30.GL_RGBA, w, h, 0,
                        GLES30.GL_RGBA, GLES30.GL_UNSIGNED_BYTE, null);
                GLES30.glTexParameteri(GLES30.GL_TEXTURE_2D, GLES30.GL_TEXTURE_MIN_FILTER, GLES30.GL_NEAREST);
                GLES30.glTexParameteri(GLES30.GL_TEXTURE_2D, GLES30.GL_TEXTURE_MAG_FILTER, GLES30.GL_NEAREST);
                GLES30.glBindFramebuffer(GLES30.GL_FRAMEBUFFER, fbo[0]);
                GLES30.glFramebufferTexture2D(GLES30.GL_FRAMEBUFFER, GLES30.GL_COLOR_ATTACHMENT0,
                        GLES30.GL_TEXTURE_2D, texOut[0], 0);
                GLES30.glViewport(0, 0, w, h);
                fast.put(keys[r], round1(benchProgram(progFast, texY[0], texUV[0], w, h)));
                full.put(keys[r], round1(benchProgram(progFull, texY[0], texUV[0], w, h)));
            }
            out.put("fast", fast);
            out.put("full", full);
            GLES30.glBindFramebuffer(GLES30.GL_FRAMEBUFFER, 0);

            JSONObject bw = new JSONObject();
            int nv12Bytes = 3840 * 2160 * 3 / 2;
            byte[] src = new byte[nv12Bytes];
            byte[] dst = new byte[nv12Bytes];
            for (int i = 0; i < src.length; i += 4096) src[i] = (byte) i;
            long t0 = System.nanoTime();
            for (int i = 0; i < 6; i++) System.arraycopy(src, 0, dst, 0, nv12Bytes);
            float nv12MemFps = 6f * 1e9f / Math.max(1, System.nanoTime() - t0);
            t0 = System.nanoTime();
            for (int i = 0; i < 6; i++) {
                System.arraycopy(src, 0, dst, 0, nv12Bytes);
                System.arraycopy(src, 0, dst, 0, nv12Bytes);
            }
            float p010MemFps = 6f * 1e9f / Math.max(1, System.nanoTime() - t0);
            bw.put("nv12MemcpyFps4k", round1(nv12MemFps));
            bw.put("p010MemcpyFps4k", round1(p010MemFps));

            int[] upY = new int[1], upUV = new int[1];
            GLES30.glGenTextures(1, upY, 0);
            GLES30.glBindTexture(GLES30.GL_TEXTURE_2D, upY[0]);
            GLES30.glTexImage2D(GLES30.GL_TEXTURE_2D, 0, GLES30.GL_R8, 3840, 2160, 0,
                    GLES30.GL_RED, GLES30.GL_UNSIGNED_BYTE, null);
            GLES30.glGenTextures(1, upUV, 0);
            GLES30.glBindTexture(GLES30.GL_TEXTURE_2D, upUV[0]);
            GLES30.glTexImage2D(GLES30.GL_TEXTURE_2D, 0, GLES30.GL_RG8, 1920, 1080, 0,
                    GLES30.GL_RG, GLES30.GL_UNSIGNED_BYTE, null);
            GLES30.glPixelStorei(GLES30.GL_UNPACK_ALIGNMENT, 1);
            ByteBuffer yUp = ByteBuffer.allocateDirect(3840 * 2160);
            ByteBuffer uvUp = ByteBuffer.allocateDirect(1920 * 1080 * 2);
            GLES30.glBindTexture(GLES30.GL_TEXTURE_2D, upY[0]);
            GLES30.glTexSubImage2D(GLES30.GL_TEXTURE_2D, 0, 0, 0, 3840, 2160,
                    GLES30.GL_RED, GLES30.GL_UNSIGNED_BYTE, yUp);
            GLES30.glBindTexture(GLES30.GL_TEXTURE_2D, upUV[0]);
            GLES30.glTexSubImage2D(GLES30.GL_TEXTURE_2D, 0, 0, 0, 1920, 1080,
                    GLES30.GL_RG, GLES30.GL_UNSIGNED_BYTE, uvUp);
            GLES30.glFinish();
            int frames = 4;
            t0 = System.nanoTime();
            for (int i = 0; i < frames; i++) {
                GLES30.glBindTexture(GLES30.GL_TEXTURE_2D, upY[0]);
                GLES30.glTexSubImage2D(GLES30.GL_TEXTURE_2D, 0, 0, 0, 3840, 2160,
                        GLES30.GL_RED, GLES30.GL_UNSIGNED_BYTE, yUp);
                GLES30.glBindTexture(GLES30.GL_TEXTURE_2D, upUV[0]);
                GLES30.glTexSubImage2D(GLES30.GL_TEXTURE_2D, 0, 0, 0, 1920, 1080,
                        GLES30.GL_RG, GLES30.GL_UNSIGNED_BYTE, uvUp);
            }
            GLES30.glFinish();
            float nv12UpFps = frames * 1e9f / Math.max(1, System.nanoTime() - t0);
            t0 = System.nanoTime();
            for (int i = 0; i < frames; i++) {
                for (int k = 0; k < 2; k++) {
                    GLES30.glBindTexture(GLES30.GL_TEXTURE_2D, upY[0]);
                    GLES30.glTexSubImage2D(GLES30.GL_TEXTURE_2D, 0, 0, 0, 3840, 2160,
                            GLES30.GL_RED, GLES30.GL_UNSIGNED_BYTE, yUp);
                    GLES30.glBindTexture(GLES30.GL_TEXTURE_2D, upUV[0]);
                    GLES30.glTexSubImage2D(GLES30.GL_TEXTURE_2D, 0, 0, 0, 1920, 1080,
                            GLES30.GL_RG, GLES30.GL_UNSIGNED_BYTE, uvUp);
                }
            }
            GLES30.glFinish();
            float p010UpFps = frames * 1e9f / Math.max(1, System.nanoTime() - t0);
            bw.put("nv12UploadFps4k", round1(nv12UpFps));
            bw.put("p010UploadFps4k", round1(p010UpFps));
            out.put("bandwidth", bw);
        } catch (Throwable e) {
            Log.e(TAG, "benchmarkDeviceJson", e);
            try {
                out.put("error", String.valueOf(e));
            } catch (Throwable ignored) {
            }
        } finally {
            try {
                if (progFast != 0) GLES30.glDeleteProgram(progFast);
                if (progFull != 0) GLES30.glDeleteProgram(progFull);
                EGL14.eglMakeCurrent(display, EGL14.EGL_NO_SURFACE, EGL14.EGL_NO_SURFACE,
                        EGL14.EGL_NO_CONTEXT);
                if (surface != EGL14.EGL_NO_SURFACE) EGL14.eglDestroySurface(display, surface);
                if (context != EGL14.EGL_NO_CONTEXT) EGL14.eglDestroyContext(display, context);
            } catch (Throwable ignored) {
            }
        }
        return out.toString();
    }

    // ------------------------------------------------------------------
    // HEVC 10-bit real decode probe (P0, 2026-12-24)
    // Codec-list claims are unreliable (R9s reports main10=true but fails to
    // decode any Main10 stream; P9 reports max=536x384 but decodes 4K 8-bit at
    // 60fps). Probe with a tiny built-in Main10 MP4: 1080p first, then 4K only
    // if 1080p decoded. Result is cached; unknown (timeout / asset missing)
    // falls back to the legacy hevcMain10 claim on the Dart side.
    // ------------------------------------------------------------------

    private static final String HEVC10_PREFS_KEY = "hevc10_probe";
    private static final int HEVC10_PROBE_VERSION = 1;

    /** First hardware HEVC decoder in MediaCodecList order (same pick as FFmpeg/mpv). */
    private static String pickHwHevcDecoder() {
        try {
            MediaCodecList list = new MediaCodecList(MediaCodecList.REGULAR_CODECS);
            for (MediaCodecInfo ci : list.getCodecInfos()) {
                if (ci.isEncoder()) continue;
                boolean hw = Build.VERSION.SDK_INT >= 29
                        ? ci.isHardwareAccelerated()
                        : !ci.getName().startsWith("OMX.google.") && !ci.getName().startsWith("c2.android.");
                if (!hw) continue;
                for (String mime : ci.getSupportedTypes()) {
                    if (mime.equalsIgnoreCase(MediaFormat.MIMETYPE_VIDEO_HEVC)) {
                        return ci.getName();
                    }
                }
            }
        } catch (Throwable e) {
            Log.e(TAG, "pickHwHevcDecoder", e);
        }
        return null;
    }

    public static String probeHevc10Json(Context ctx, boolean force) {
        SharedPreferences sp = null;
        try {
            sp = ctx.getSharedPreferences("media_kit_tier", Context.MODE_PRIVATE);
            if (!force) {
                String cached = sp.getString(HEVC10_PREFS_KEY, "");
                if (cached != null && cached.length() > 0) {
                    JSONObject c = new JSONObject(cached);
                    if (c.optInt("v", 0) == HEVC10_PROBE_VERSION) {
                        Log.i(TAG, "probeHevc10: cache hit " + cached);
                        return cached;
                    }
                }
            }
        } catch (Throwable ignored) {
        }
        JSONObject o = new JSONObject();
        try {
            o.put("v", HEVC10_PROBE_VERSION);
            String dec = pickHwHevcDecoder();
            o.put("dec", dec == null ? "" : dec);
            if (dec == null) {
                o.put("p1080", false);
                o.put("p4k", false);
                o.put("state", "false");
                o.put("k4", "fail");
                o.put("err", "no hw hevc decoder");
            } else {
                long t0 = System.currentTimeMillis();
                int r1080 = probeOne(ctx, dec, "hevc10_probe_1080.mp4", 2000);
                int r4k = -1;
                String state;
                String k4;
                if (r1080 == 0) {
                    state = "false";
                    k4 = "fail";
                } else if (r1080 < 0) {
                    state = "unknown";
                    k4 = "unknown";
                } else {
                    r4k = probeOne(ctx, dec, "hevc10_probe_4k.mp4", 3000);
                    if (r4k > 0) {
                        state = "true";
                        k4 = "ok";
                    } else if (r4k == 0) {
                        state = "1080only";
                        k4 = "fail";
                    } else {
                        state = "1080only";
                        k4 = "unknown";
                    }
                }
                o.put("p1080", r1080 > 0);
                o.put("p4k", r4k > 0);
                o.put("state", state);
                o.put("k4", k4);
                o.put("ms", System.currentTimeMillis() - t0);
            }
        } catch (Throwable e) {
            try {
                o.put("v", HEVC10_PROBE_VERSION);
                o.put("state", "unknown");
                o.put("k4", "unknown");
                o.put("err", String.valueOf(e));
            } catch (Throwable ignored) {
            }
        }
        String out = o.toString();
        try {
            if (sp != null) sp.edit().putString(HEVC10_PREFS_KEY, out).apply();
        } catch (Throwable ignored) {
        }
        Log.i(TAG, "probeHevc10: " + out);
        return out;
    }

    // ------------------------------------------------------------------
    // P3 real render benchmark: bundled 720p60 H.264 clip (8s, ~30KB)
    // ------------------------------------------------------------------
    private static final String BENCH_CLIP_ASSET = "bench_720p.mp4";

    /** Whitelist of bundled benchmark clips (asset name only). */
    private static final java.util.HashSet<String> BENCH_CLIPS = new java.util.HashSet<String>(
            java.util.Arrays.asList(BENCH_CLIP_ASSET, "bench_hdr10_2160p.mp4",
                    "bench_hdr10_2160p_50.mp4", "bench_p5_720p.mp4", "bench_p5_720p_50.mp4"));

    /** Copies the benchmark clip out of the AAR assets into cacheDir; "" on failure. */
    public static String benchmarkClipPath(Context ctx) {
        return benchmarkClipPath(ctx, BENCH_CLIP_ASSET);
    }

    public static String benchmarkClipPath(Context ctx, String name) {
        try {
            if (name == null || !BENCH_CLIPS.contains(name)) {
                Log.e(TAG, "benchmarkClipPath: unknown asset " + name);
                return "";
            }
            File f = new File(ctx.getCacheDir(), name);
            if (!f.exists() || f.length() == 0) {
                InputStream in = null;
                OutputStream out = null;
                try {
                    in = ctx.getAssets().open(name);
                    out = new FileOutputStream(f);
                    byte[] buf = new byte[8192];
                    int n;
                    while ((n = in.read(buf)) > 0) {
                        out.write(buf, 0, n);
                    }
                } finally {
                    try {
                        if (out != null) out.close();
                    } catch (Throwable ignored) {
                    }
                    try {
                        if (in != null) in.close();
                    } catch (Throwable ignored) {
                    }
                }
            }
            return f.exists() && f.length() > 0 ? f.getAbsolutePath() : "";
        } catch (Throwable e) {
            Log.e(TAG, "benchmarkClipPath", e);
            return "";
        }
    }

    /** 1 = decoded >=1 frame, 0 = decoder error / no frame, -1 = timeout. */
    private static int probeOne(final Context ctx, final String decName, final String asset, int timeoutMs) {
        final int[] res = new int[] { -1 };
        Thread t = new Thread(new Runnable() {
            @Override
            public void run() {
                res[0] = probeOneBlocking(ctx, decName, asset);
            }
        }, "hevc10-probe");
        t.setDaemon(true);
        t.start();
        try {
            t.join(timeoutMs);
        } catch (InterruptedException ignored) {
        }
        if (t.isAlive()) {
            Log.i(TAG, "probeHevc10: " + asset + " timeout " + timeoutMs + "ms");
            return -1;
        }
        return res[0];
    }

    private static int probeOneBlocking(Context ctx, String decName, String asset) {
        MediaExtractor ex = null;
        MediaCodec codec = null;
        try {
            File f = new File(ctx.getCacheDir(), asset);
            if (!f.exists() || f.length() == 0) {
                InputStream in = null;
                OutputStream out = null;
                try {
                    in = ctx.getAssets().open(asset);
                    out = new FileOutputStream(f);
                    byte[] buf = new byte[8192];
                    int n;
                    while ((n = in.read(buf)) > 0) out.write(buf, 0, n);
                } finally {
                    try { if (out != null) out.close(); } catch (Throwable ignored) {}
                    try { if (in != null) in.close(); } catch (Throwable ignored) {}
                }
            }
            if (!f.exists() || f.length() == 0) {
                Log.i(TAG, "probeHevc10: " + asset + " missing");
                return -1;
            }
            ex = new MediaExtractor();
            ex.setDataSource(f.getAbsolutePath());
            int track = -1;
            for (int i = 0; i < ex.getTrackCount(); i++) {
                MediaFormat mf = ex.getTrackFormat(i);
                String m = mf.getString(MediaFormat.KEY_MIME);
                if (m != null && m.equalsIgnoreCase(MediaFormat.MIMETYPE_VIDEO_HEVC)) {
                    track = i;
                    break;
                }
            }
            if (track < 0) return 0;
            ex.selectTrack(track);
            MediaFormat fmt = ex.getTrackFormat(track);
            fmt.setString(MediaFormat.KEY_MIME, MediaFormat.MIMETYPE_VIDEO_HEVC);
            codec = MediaCodec.createByCodecName(decName);
            codec.configure(fmt, null, null, 0);
            codec.start();
            MediaCodec.BufferInfo info = new MediaCodec.BufferInfo();
            boolean inputDone = false;
            int stalls = 0;
            long deadline = System.currentTimeMillis() + 6000;
            while (System.currentTimeMillis() < deadline) {
                if (!inputDone) {
                    int inIdx = codec.dequeueInputBuffer(10000);
                    if (inIdx >= 0) {
                        ByteBuffer ib = codec.getInputBuffer(inIdx);
                        int sz = ib == null ? -1 : ex.readSampleData(ib, 0);
                        if (sz < 0) {
                            codec.queueInputBuffer(inIdx, 0, 0, 0, MediaCodec.BUFFER_FLAG_END_OF_STREAM);
                            inputDone = true;
                        } else {
                            long pts = ex.getSampleTime();
                            codec.queueInputBuffer(inIdx, 0, sz, pts, 0);
                            ex.advance();
                        }
                    }
                }
                int outIdx = codec.dequeueOutputBuffer(info, 20000);
                if (outIdx == MediaCodec.INFO_OUTPUT_FORMAT_CHANGED) continue;
                if (outIdx == MediaCodec.INFO_TRY_AGAIN_LATER
                        || outIdx == MediaCodec.INFO_OUTPUT_BUFFERS_CHANGED) {
                    stalls++;
                    if (inputDone && stalls > 200) break;
                    continue;
                }
                if (outIdx >= 0) {
                    boolean eos = (info.flags & MediaCodec.BUFFER_FLAG_END_OF_STREAM) != 0;
                    int size = info.size;
                    codec.releaseOutputBuffer(outIdx, false);
                    if (!eos && size > 0) return 1;
                    if (eos) break;
                }
            }
            return 0;
        } catch (Throwable e) {
            Log.i(TAG, "probeHevc10: " + asset + " err=" + String.valueOf(e));
            return 0;
        } finally {
            try {
                if (codec != null) {
                    codec.stop();
                    codec.release();
                }
            } catch (Throwable ignored) {
            }
            try {
                if (ex != null) ex.release();
            } catch (Throwable ignored) {
            }
        }
    }
}
