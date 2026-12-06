package dev.dsworkspace.spatial;

import android.Manifest;
import android.app.Activity;
import android.content.Context;
import android.content.Intent;
import android.content.SharedPreferences;
import android.content.pm.PackageManager;
import android.graphics.Color;
import android.graphics.ImageFormat;
import android.graphics.PixelFormat;
import android.graphics.Rect;
import android.graphics.SurfaceTexture;
import android.graphics.YuvImage;
import android.hardware.camera2.CameraAccessException;
import android.hardware.camera2.CameraCaptureSession;
import android.hardware.camera2.CameraCharacteristics;
import android.hardware.camera2.CameraDevice;
import android.hardware.camera2.CameraManager;
import android.hardware.camera2.CaptureRequest;
import android.media.AudioAttributes;
import android.media.AudioFormat;
import android.media.AudioTrack;
import android.media.Image;
import android.media.ImageReader;
import android.media.MediaCodec;
import android.media.MediaFormat;
import android.os.Build;
import android.os.Bundle;
import android.os.Handler;
import android.os.HandlerThread;
import android.os.SystemClock;
import android.util.Log;
import android.util.Range;
import android.util.Size;
import android.util.SizeF;
import android.view.KeyEvent;
import android.view.Surface;
import android.view.SurfaceHolder;
import android.view.SurfaceView;
import android.view.View;
import android.view.WindowManager;

import java.io.ByteArrayOutputStream;
import java.nio.ByteBuffer;
import java.util.Collections;
import java.util.concurrent.ArrayBlockingQueue;
import java.util.concurrent.TimeUnit;
import java.util.concurrent.atomic.AtomicBoolean;

/**
 * Pure native OpenXR 6DoF Spatial Workspace Activity for INMO Future.
 *
 * Responsibilities:
 * 1. Hosts the native C++ OpenXR + GLES3 6DoF multi-screen engine (`libdsw_spatial.so`).
 * 2. Manages up to 4 zero-copy `MediaCodec -> SurfaceTexture -> GL_TEXTURE_EXTERNAL_OES`
 *    hardware video decoders for streaming Mac virtual displays and RustDesk windows.
 * 3. Runs a lightweight one-shot Camera2 concurrency PoC once 6DoF OpenXR reaches FOCUSED
 *    state, verifying whether the 16MP first-person camera can stream simultaneously with
 *    INMO's VIO 6DoF runtime (de-risking Phase 3 hand-gesture tracking).
 */
public class SpatialActivity extends Activity implements SurfaceHolder.Callback {
    private static final String TAG_XR = "DSW_XR";
    private static final String TAG_DEC = "DSW_DEC";
    private static final String TAG_AUD = "DSW_AUD";
    private static final String TAG_CAM = "DSW_CAM";
    private static final int MAX_PANELS = 4;
    private static final String PREFS_NAME = "dsw_spatial_prefs";
    private static final String PREF_RENDER_MODE = "render_mode";
    // 0 = Native Full-HD 1920x1080 Binocular-Same Spatial (2x horizontal sharpness, default)
    // 1 = OpenXR SixDof Stereo (960x1080 Half-SBS + VIO positional parallax)
    private static final int RENDER_MODE_FULL_HD = 0;
    private static final int RENDER_MODE_OPENXR_6DOF = 1;

    static {
        System.loadLibrary("openxr_loader");
        System.loadLibrary("dsw_spatial");
    }

    private native void nativeStart(Context appContext, Surface surface, int renderMode);
    private native void nativeStop();
    private native void nativeRecenter();
    private native void nativeNotifyVideoReady(int panelId, float aspectRatio);
    private native void nativeSendHandCameraFrame(int width, int height, int rotationDeg, long timestampUs, float focalNorm, byte[] jpegBytes);
    private native void nativeOnHandCameraClosed();

    private final PanelDecoderSlot[] decoderSlots = new PanelDecoderSlot[MAX_PANELS];
    private final AudioPlayerSlot audioPlayer = new AudioPlayerSlot();
    private final HandCameraStreamer handCamera = new HandCameraStreamer();

    private SurfaceView surfaceView;
    private Surface activeSurface;
    private boolean isResumed = false;
    private boolean engineStarted = false;
    private int renderMode = RENDER_MODE_FULL_HD;

    @Override
    protected void onCreate(Bundle savedInstanceState) {
        super.onCreate(savedInstanceState);
        enterImmersiveMode();
        getWindow().getDecorView().setBackgroundColor(Color.BLACK);

        SharedPreferences prefs = getSharedPreferences(PREFS_NAME, MODE_PRIVATE);
        renderMode = prefs.getInt(PREF_RENDER_MODE, RENDER_MODE_FULL_HD);
        applyIntentRenderMode(getIntent());

        for (int i = 0; i < MAX_PANELS; i++) {
            decoderSlots[i] = new PanelDecoderSlot(i);
        }

        surfaceView = new SurfaceView(this);
        surfaceView.setBackgroundColor(Color.TRANSPARENT);
        SurfaceHolder holder = surfaceView.getHolder();
        holder.setFormat(PixelFormat.RGBA_8888);
        holder.addCallback(this);
        setContentView(surfaceView);
        applyPreferredRefreshRate();

        Log.i(TAG_XR, "SpatialActivity onCreate — renderMode=" + renderMode
                + (renderMode == RENDER_MODE_FULL_HD ? " (Native 1080p Office + Mac 6DoF)" : " (OpenXR Stereo 3D 6DoF)"));
    }

    private void applyPreferredRefreshRate() {
        try {
            WindowManager.LayoutParams lp = getWindow().getAttributes();
            lp.preferredRefreshRate = (renderMode == RENDER_MODE_FULL_HD) ? 90.0f : 60.0f;
            getWindow().setAttributes(lp);
        } catch (Throwable ignored) {}
    }

    @Override
    protected void onNewIntent(Intent intent) {
        super.onNewIntent(intent);
        setIntent(intent);
        int prev = renderMode;
        applyIntentRenderMode(intent);
        if (renderMode != prev && isResumed) {
            stopEngineCleanly();
            startEngineIfReady();
        }
    }

    private void applyIntentRenderMode(Intent intent) {
        if (intent != null && intent.hasExtra("render_mode")) {
            int req = intent.getIntExtra("render_mode", RENDER_MODE_FULL_HD);
            renderMode = (req == RENDER_MODE_OPENXR_6DOF) ? RENDER_MODE_OPENXR_6DOF : RENDER_MODE_FULL_HD;
            getSharedPreferences(PREFS_NAME, MODE_PRIVATE).edit().putInt(PREF_RENDER_MODE, renderMode).apply();
        }
    }

    @Override
    protected void onResume() {
        super.onResume();
        isResumed = true;
        enterImmersiveMode();
        getWindow().addFlags(WindowManager.LayoutParams.FLAG_KEEP_SCREEN_ON);
        startEngineIfReady();
    }

    @Override
    protected void onPause() {
        isResumed = false;
        Log.i(TAG_XR, "SpatialActivity onPause — pausing native engine cleanly");
        getWindow().clearFlags(WindowManager.LayoutParams.FLAG_KEEP_SCREEN_ON);
        stopEngineCleanly();
        super.onPause();
    }

    @Override
    protected void onDestroy() {
        Log.i(TAG_XR, "SpatialActivity onDestroy — final cleanup");
        stopEngineCleanly();
        handCamera.stopAndShutdown();
        super.onDestroy();
    }

    @Override
    public void surfaceCreated(SurfaceHolder holder) {
        activeSurface = holder.getSurface();
        Log.i(TAG_XR, "SurfaceView created (valid=" + (activeSurface != null && activeSurface.isValid()) + ")");
        startEngineIfReady();
    }

    @Override
    public void surfaceChanged(SurfaceHolder holder, int format, int width, int height) {
        activeSurface = holder.getSurface();
        Log.i(TAG_XR, "SurfaceView changed: " + width + "x" + height);
        startEngineIfReady();
    }

    @Override
    public void surfaceDestroyed(SurfaceHolder holder) {
        Log.i(TAG_XR, "SurfaceView destroyed");
        activeSurface = null;
        if (renderMode == RENDER_MODE_FULL_HD && engineStarted) {
            stopEngineCleanly();
        }
    }

    private void startEngineIfReady() {
        if (!isResumed || engineStarted) return;
        if (renderMode == RENDER_MODE_FULL_HD) {
            if (activeSurface == null || !activeSurface.isValid()) {
                Log.i(TAG_XR, "Native 1080p Office mode waiting for SurfaceView creation...");
                return;
            }
            engineStarted = true;
            Log.i(TAG_XR, "Starting Native Single-Pass 1920x1080 Office Engine (0px seam + Mac VIO 6DoF)");
            nativeStart(getApplicationContext(), activeSurface, RENDER_MODE_FULL_HD);
        } else {
            engineStarted = true;
            Log.i(TAG_XR, "Starting OpenXR SixDof Stereo 3D Engine (960x1080x2 Half-SBS)");
            nativeStart(getApplicationContext(), null, RENDER_MODE_OPENXR_6DOF);
        }
    }

    private void stopEngineCleanly() {
        handCamera.stop();
        if (engineStarted) {
            nativeStop();
            engineStarted = false;
        }
        audioPlayer.stopAndRelease();
        for (int i = 0; i < MAX_PANELS; i++) {
            if (decoderSlots[i] != null) {
                decoderSlots[i].releaseAll();
            }
        }
    }

    @Override
    public boolean onKeyDown(int keyCode, KeyEvent event) {
        if (keyCode == KeyEvent.KEYCODE_R
                || keyCode == KeyEvent.KEYCODE_F12
                || keyCode == KeyEvent.KEYCODE_ENTER
                || keyCode == KeyEvent.KEYCODE_DPAD_CENTER) {
            nativeRecenter();
            return true;
        }
        return super.onKeyDown(keyCode, event);
    }

    private void enterImmersiveMode() {
        View decor = getWindow().getDecorView();
        if (decor != null) {
            decor.setSystemUiVisibility(
                    View.SYSTEM_UI_FLAG_IMMERSIVE_STICKY
                            | View.SYSTEM_UI_FLAG_LAYOUT_STABLE
                            | View.SYSTEM_UI_FLAG_LAYOUT_HIDE_NAVIGATION
                            | View.SYSTEM_UI_FLAG_LAYOUT_FULLSCREEN
                            | View.SYSTEM_UI_FLAG_HIDE_NAVIGATION
                            | View.SYSTEM_UI_FLAG_FULLSCREEN
            );
        }
    }

    // -------------------------------------------------------------------------
    // JNI Callbacks from `openxr_engine.cpp`
    // -------------------------------------------------------------------------

    /** Called on GL/XR render thread once GLES3 OES textures are allocated. */
    public void onNativeAttachPanelTexture(int panelId, int oesTexId) {
        if (panelId < 0 || panelId >= MAX_PANELS) return;
        decoderSlots[panelId].attachTexture(oesTexId);
    }

    /** Called once per eye-pair frame on the GL/XR render thread. */
    public void onNativeUpdateVideoTextures() {
        for (int i = 0; i < MAX_PANELS; i++) {
            PanelDecoderSlot slot = decoderSlots[i];
            if (slot != null && slot.updateTexImageIfReady()) {
                if (!slot.notifiedReady) {
                    slot.notifiedReady = true;
                    nativeNotifyVideoReady(i, slot.aspectRatio);
                }
            }
        }
    }

    /** Called on TCP receiver thread when Mac hub sends MSG_VIDEO_CONFIG. */
    public void onNativeVideoConfig(int panelId, int codecFlags, int width, int height, byte[] csd) {
        if (panelId < 0 || panelId >= MAX_PANELS) return;
        boolean isHevc = (codecFlags & 0x1) != 0;
        decoderSlots[panelId].configure(isHevc, width, height, csd);
    }

    /** Called on TCP receiver thread when Mac hub sends MSG_VIDEO_FRAME. */
    public void onNativeVideoFrame(int panelId, int frameFlags, byte[] data) {
        if (panelId < 0 || panelId >= MAX_PANELS) return;
        boolean isKeyFrame = (frameFlags & 0x1) != 0;
        decoderSlots[panelId].decodeFrame(data, isKeyFrame);
    }

    /** Called on TCP receiver thread when Mac hub sends MSG_AUDIO_CONFIG. */
    public void onNativeAudioConfig(int sampleRate, int channels, int bitsPerSample) {
        audioPlayer.configure(sampleRate, channels, bitsPerSample);
    }

    /** Called on TCP receiver thread when Mac hub sends MSG_AUDIO_DATA (PCM S16LE). */
    public void onNativeAudioData(byte[] pcmData) {
        audioPlayer.enqueuePcm(pcmData);
    }

    /** Called from native engine when Mac switches between Native 1080p Office (0) and OpenXR Stereo 3D (1). */
    public void onNativeRequestRenderMode(int newMode) {
        final int target = (newMode == RENDER_MODE_OPENXR_6DOF) ? RENDER_MODE_OPENXR_6DOF : RENDER_MODE_FULL_HD;
        runOnUiThread(() -> {
            if (renderMode == target) return;
            renderMode = target;
            getSharedPreferences(PREFS_NAME, MODE_PRIVATE).edit().putInt(PREF_RENDER_MODE, target).apply();
            applyPreferredRefreshRate();
            Log.i(TAG_XR, "Switching render engine cleanly -> mode=" + target
                    + (target == RENDER_MODE_FULL_HD ? " (Native 1080p Office)" : " (OpenXR Stereo 3D)"));
            if (isResumed) {
                stopEngineCleanly();
                startEngineIfReady();
            }
        });
    }

    /** Called from native OpenXR engine when glasses stay completely stationary vs worn. */
    public void onNativeKeepScreenOnChanged(boolean keepOn) {
        runOnUiThread(() -> {
            if (keepOn) {
                getWindow().addFlags(WindowManager.LayoutParams.FLAG_KEEP_SCREEN_ON);
            } else {
                getWindow().clearFlags(WindowManager.LayoutParams.FLAG_KEEP_SCREEN_ON);
            }
            Log.i(TAG_XR, "FLAG_KEEP_SCREEN_ON -> " + keepOn);
        });
    }

    /** Called on TCP receiver thread when Mac hub toggles Phase 3 hand tracking. */
    public void onNativeSetHandTracking(boolean enabled, int targetFps, int jpegQuality) {
        if (enabled) {
            handCamera.start(targetFps, jpegQuality);
        } else {
            handCamera.stop();
        }
    }

    /** Called once on GL/XR thread when OpenXR session reaches FOCUSED state. */
    public void onNativeSixDofFocused() {
        Log.i(TAG_CAM, "6DoF FOCUSED reached — 16MP HandCameraStreamer standing by on demand");
    }

    // -------------------------------------------------------------------------
    // Low-Latency Stereo PCM AudioTrack Receiver (Mac System Audio -> Temple Speakers)
    // -------------------------------------------------------------------------

    private final class AudioPlayerSlot {
        private final Object lock = new Object();
        private final ArrayBlockingQueue<byte[]> queue = new ArrayBlockingQueue<>(10);
        private volatile boolean running = false;
        private AudioTrack track;
        private Thread playThread;
        private int curRate = 0;
        private int curChannels = 0;
        private long packetsPlayed = 0;

        void configure(int sampleRate, int channels, int bitsPerSample) {
            if (sampleRate < 8000 || sampleRate > 96000 || (channels != 1 && channels != 2) || bitsPerSample != 16) {
                Log.w(TAG_AUD, "Ignoring unsupported audio format: " + sampleRate + "Hz " + channels + "ch " + bitsPerSample + "b");
                return;
            }
            synchronized (lock) {
                if (running && track != null && curRate == sampleRate && curChannels == channels) {
                    queue.clear();
                    return;
                }
                stopLocked();

                int chMask = (channels == 1) ? AudioFormat.CHANNEL_OUT_MONO : AudioFormat.CHANNEL_OUT_STEREO;
                int minBuf = AudioTrack.getMinBufferSize(sampleRate, chMask, AudioFormat.ENCODING_PCM_16BIT);
                int bytesPerSec = sampleRate * channels * 2;
                int targetBuf = Math.max(minBuf, (bytesPerSec * 45) / 1000); // ~45ms ultra-low jitter buffer

                try {
                    AudioAttributes attrs = new AudioAttributes.Builder()
                            .setUsage(AudioAttributes.USAGE_MEDIA)
                            .setContentType(AudioAttributes.CONTENT_TYPE_MOVIE)
                            .build();
                    AudioFormat fmt = new AudioFormat.Builder()
                            .setSampleRate(sampleRate)
                            .setChannelMask(chMask)
                            .setEncoding(AudioFormat.ENCODING_PCM_16BIT)
                            .build();
                    AudioTrack at = new AudioTrack.Builder()
                            .setAudioAttributes(attrs)
                            .setAudioFormat(fmt)
                            .setBufferSizeInBytes(targetBuf)
                            .setTransferMode(AudioTrack.MODE_STREAM)
                            .setPerformanceMode(AudioTrack.PERFORMANCE_MODE_LOW_LATENCY)
                            .build();
                    at.play();
                    track = at;
                    curRate = sampleRate;
                    curChannels = channels;
                    packetsPlayed = 0;
                    queue.clear();
                    running = true;

                    playThread = new Thread(this::playbackLoop, "DSWAudioPlay");
                    playThread.setPriority(Thread.MAX_PRIORITY);
                    playThread.start();
                    Log.i(TAG_AUD, "Low-latency AudioTrack started: " + sampleRate + "Hz " + channels + "ch buf=" + targetBuf + "B");
                } catch (Throwable t) {
                    Log.e(TAG_AUD, "AudioTrack init failed: " + t.getMessage());
                    stopLocked();
                }
            }
        }

        void enqueuePcm(byte[] pcm) {
            if (!running || pcm == null || pcm.length == 0) return;
            // Drop oldest packet if queue is full so audio stays tightly synced with video
            while (!queue.offer(pcm)) {
                queue.poll();
            }
        }

        private void playbackLoop() {
            while (running) {
                try {
                    byte[] chunk = queue.poll(100, TimeUnit.MILLISECONDS);
                    if (chunk == null) continue;
                    AudioTrack at = track;
                    if (at != null && running) {
                        at.write(chunk, 0, chunk.length, AudioTrack.WRITE_BLOCKING);
                        packetsPlayed++;
                        if (packetsPlayed == 1 || (packetsPlayed % 400 == 0)) {
                            Log.i(TAG_AUD, "Played audio packet #" + packetsPlayed + " (" + chunk.length + "B)");
                        }
                    }
                } catch (InterruptedException ie) {
                    break;
                } catch (Throwable t) {
                    Log.w(TAG_AUD, "AudioTrack write error: " + t.getMessage());
                }
            }
        }

        void stopAndRelease() {
            synchronized (lock) {
                stopLocked();
            }
        }

        private void stopLocked() {
            running = false;
            queue.clear();
            if (playThread != null) {
                playThread.interrupt();
                try { playThread.join(250); } catch (InterruptedException ignored) {}
                playThread = null;
            }
            if (track != null) {
                try { track.pause(); track.flush(); track.stop(); } catch (Throwable ignored) {}
                try { track.release(); } catch (Throwable ignored) {}
                track = null;
            }
            curRate = 0;
            curChannels = 0;
        }
    }

    // -------------------------------------------------------------------------
    // Zero-Copy MediaCodec -> SurfaceTexture Decoder Slot
    // -------------------------------------------------------------------------

    private final class PanelDecoderSlot {
        final int panelId;
        final Object lock = new Object();
        final AtomicBoolean frameAvailable = new AtomicBoolean(false);

        SurfaceTexture surfaceTexture;
        Surface surface;
        MediaCodec codec;
        int width = 0;
        int height = 0;
        boolean isHevc = false;
        volatile float aspectRatio = 16.0f / 9.0f;
        volatile boolean notifiedReady = false;
        long ptsUs = 0;
        long decodedFrames = 0;

        PanelDecoderSlot(int panelId) {
            this.panelId = panelId;
        }

        void attachTexture(int oesTexId) {
            synchronized (lock) {
                releaseSurfaceLocked();
                surfaceTexture = new SurfaceTexture(oesTexId);
                surfaceTexture.setOnFrameAvailableListener(st -> frameAvailable.set(true));
                surface = new Surface(surfaceTexture);
                Log.i(TAG_DEC, "Panel " + panelId + " attached SurfaceTexture to OES tex=" + oesTexId);
            }
        }

        void configure(boolean hevc, int w, int h, byte[] csd) {
            synchronized (lock) {
                if (surface == null) {
                    Log.w(TAG_DEC, "Panel " + panelId + " configure skipped: Surface not attached yet");
                    return;
                }
                if (w < 64 || h < 64) {
                    Log.w(TAG_DEC, "Panel " + panelId + " invalid video dims " + w + "x" + h);
                    return;
                }
                releaseCodecLocked();

                this.isHevc = hevc;
                this.width = w;
                this.height = h;
                this.aspectRatio = (float) w / (float) h;
                this.notifiedReady = false;
                this.ptsUs = 0;
                this.decodedFrames = 0;

                String mime = hevc ? MediaFormat.MIMETYPE_VIDEO_HEVC : MediaFormat.MIMETYPE_VIDEO_AVC;
                try {
                    surfaceTexture.setDefaultBufferSize(w, h);
                    MediaCodec mc = MediaCodec.createDecoderByType(mime);
                    MediaFormat fmt = MediaFormat.createVideoFormat(mime, w, h);
                    fmt.setInteger(MediaFormat.KEY_PRIORITY, 0);
                    fmt.setInteger(MediaFormat.KEY_OPERATING_RATE, 120);
                    if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.R) {
                        fmt.setInteger(MediaFormat.KEY_LOW_LATENCY, 1);
                    }
                    mc.configure(fmt, surface, null, 0);
                    mc.start();
                    this.codec = mc;

                    if (csd != null && csd.length > 0) {
                        queueBufferLocked(csd, MediaCodec.BUFFER_FLAG_CODEC_CONFIG);
                    }
                    Log.i(TAG_DEC, "Panel " + panelId + " MediaCodec started: " + mime + " " + w + "x" + h
                            + " csd=" + (csd == null ? 0 : csd.length) + "B");
                } catch (Exception e) {
                    Log.e(TAG_DEC, "Panel " + panelId + " MediaCodec configure failed: " + e.getMessage(), e);
                    releaseCodecLocked();
                }
            }
        }

        void decodeFrame(byte[] annexBData, boolean isKeyFrame) {
            synchronized (lock) {
                if (codec == null || annexBData == null || annexBData.length == 0) return;
                try {
                    drainOutputLocked();
                    int flags = isKeyFrame ? MediaCodec.BUFFER_FLAG_KEY_FRAME : 0;
                    queueBufferLocked(annexBData, flags);
                    drainOutputLocked();
                } catch (Exception e) {
                    Log.e(TAG_DEC, "Panel " + panelId + " decode error: " + e.getMessage());
                }
            }
        }

        private void queueBufferLocked(byte[] data, int flags) {
            int inIdx = codec.dequeueInputBuffer(15_000);
            if (inIdx < 0) return;
            ByteBuffer buf = codec.getInputBuffer(inIdx);
            if (buf == null) return;
            buf.clear();
            if (data.length > buf.capacity()) {
                Log.w(TAG_DEC, "Panel " + panelId + " frame too large: " + data.length + " > " + buf.capacity());
                return;
            }
            buf.put(data);
            ptsUs += 16_666;
            codec.queueInputBuffer(inIdx, 0, data.length, ptsUs, flags);
        }

        private void drainOutputLocked() {
            MediaCodec.BufferInfo info = new MediaCodec.BufferInfo();
            for (int tries = 0; tries < 8; tries++) {
                int outIdx = codec.dequeueOutputBuffer(info, 0);
                if (outIdx >= 0) {
                    boolean render = info.size > 0;
                    codec.releaseOutputBuffer(outIdx, render);
                    if (render) {
                        decodedFrames++;
                        if (decodedFrames == 1 || decodedFrames % 300 == 0) {
                            Log.i(TAG_DEC, "Panel " + panelId + " decoded frame #" + decodedFrames
                                    + " (" + width + "x" + height + ")");
                        }
                    }
                } else if (outIdx == MediaCodec.INFO_OUTPUT_FORMAT_CHANGED) {
                    MediaFormat outFmt = codec.getOutputFormat();
                    Log.i(TAG_DEC, "Panel " + panelId + " output format changed: " + outFmt);
                } else {
                    break;
                }
            }
        }

        boolean updateTexImageIfReady() {
            if (!frameAvailable.getAndSet(false)) return false;
            synchronized (lock) {
                if (surfaceTexture != null) {
                    try {
                        surfaceTexture.updateTexImage();
                        return true;
                    } catch (Exception e) {
                        Log.w(TAG_DEC, "Panel " + panelId + " updateTexImage error: " + e.getMessage());
                    }
                }
            }
            return false;
        }

        private void releaseCodecLocked() {
            if (codec != null) {
                try { codec.stop(); } catch (Exception ignored) {}
                try { codec.release(); } catch (Exception ignored) {}
                codec = null;
            }
        }

        private void releaseSurfaceLocked() {
            if (surface != null) {
                try { surface.release(); } catch (Exception ignored) {}
                surface = null;
            }
            if (surfaceTexture != null) {
                try { surfaceTexture.release(); } catch (Exception ignored) {}
                surfaceTexture = null;
            }
        }

        void releaseAll() {
            synchronized (lock) {
                releaseCodecLocked();
                releaseSurfaceLocked();
            }
        }
    }

    // -------------------------------------------------------------------------
    // Phase 3: Concurrent 16MP Camera2 -> Low-Latency 640x480 JPEG Hand Streamer
    // -------------------------------------------------------------------------

    private final class HandCameraStreamer {
        // Full uncropped 4:3 (640x480) uses the entire 92° x 76° physical 16MP sensor FOV (+33% more
        // vertical FOV than cropped 16:9 640x360!) so hands at chest/desk height never clip out of view.
        private static final int CAP_W = 640;
        private static final int CAP_H = 480;

        private final Object lock = new Object();
        private HandlerThread thread;
        private Handler handler;
        private CameraDevice device;
        private CameraCaptureSession session;
        private ImageReader reader;
        private boolean active = false;
        private int sensorOrientation = 0;
        private float focalNorm = 0.4811f;
        private long minIntervalMs = 50;
        private int jpegQuality = 55;
        private long lastEmitMs = 0;
        private long streamedCount = 0;
        private byte[] nv21Buf;
        private byte[] uRowTmp;
        private byte[] vRowTmp;
        private final ByteArrayOutputStream jpegOut = new ByteArrayOutputStream(32 * 1024);

        void start(int targetFps, int quality) {
            synchronized (lock) {
                // Subtract small jitter margin so 30fps sensor frames (~33.3ms) never beat-alias to 15fps!
                long rawInterval = 1000L / Math.max(5, Math.min(30, targetFps));
                minIntervalMs = Math.max(18L, rawInterval - 12L);
                jpegQuality = Math.max(25, Math.min(85, quality));
                if (active) {
                    Log.i(TAG_CAM, "HandCameraStreamer updated: fps=" + targetFps + " q=" + jpegQuality);
                    return;
                }
                if (checkSelfPermission(Manifest.permission.CAMERA) != PackageManager.PERMISSION_GRANTED) {
                    Log.w(TAG_CAM, "CAMERA permission missing; cannot start HandCameraStreamer");
                    return;
                }
                ensureThreadLocked();
                active = true;
                streamedCount = 0;
                lastEmitMs = 0;
                handler.post(this::openCameraOnCamThread);
            }
        }

        void stop() {
            synchronized (lock) {
                if (!active && device == null && session == null && reader == null) return;
                active = false;
                if (handler != null) {
                    handler.post(this::closeCameraOnCamThread);
                } else {
                    closeCameraOnCamThread();
                }
            }
        }

        void stopAndShutdown() {
            stop();
            synchronized (lock) {
                if (thread != null) {
                    thread.quitSafely();
                    thread = null;
                    handler = null;
                }
            }
        }

        private void ensureThreadLocked() {
            if (thread == null) {
                thread = new HandlerThread("DSWHandCam");
                thread.start();
                handler = new Handler(thread.getLooper());
            }
        }

        private void openCameraOnCamThread() {
            synchronized (lock) {
                if (!active) return;
                if (device != null) return;
            }
            try {
                CameraManager cm = (CameraManager) getSystemService(Context.CAMERA_SERVICE);
                if (cm == null) return;
                String[] ids = cm.getCameraIdList();
                if (ids.length == 0) return;

                String chosenId = ids[0];
                int orient = 0;
                float fNorm = 0.4811f;
                Range<Integer> bestFps = null;
                for (String id : ids) {
                    CameraCharacteristics cc = cm.getCameraCharacteristics(id);
                    Integer facing = cc.get(CameraCharacteristics.LENS_FACING);
                    if (facing != null && facing == CameraCharacteristics.LENS_FACING_BACK) {
                        chosenId = id;
                        Integer so = cc.get(CameraCharacteristics.SENSOR_ORIENTATION);
                        orient = (so != null) ? so : 0;
                        float[] focals = cc.get(CameraCharacteristics.LENS_INFO_AVAILABLE_FOCAL_LENGTHS);
                        SizeF physSize = cc.get(CameraCharacteristics.SENSOR_INFO_PHYSICAL_SIZE);
                        if (focals != null && focals.length > 0 && physSize != null && physSize.getWidth() > 0.5f) {
                            fNorm = focals[0] / physSize.getWidth();
                        }
                        Range<Integer>[] ranges = cc.get(CameraCharacteristics.CONTROL_AE_AVAILABLE_TARGET_FPS_RANGES);
                        if (ranges != null) {
                            for (Range<Integer> r : ranges) {
                                if (r.getUpper() == 30 && r.getLower() >= 24) {
                                    bestFps = r;
                                    break;
                                }
                                if (bestFps == null && r.getUpper() == 30) {
                                    bestFps = r;
                                }
                            }
                            if (bestFps == null) {
                                for (Range<Integer> r : ranges) {
                                    if (r.getUpper() == 24) {
                                        bestFps = r;
                                        break;
                                    }
                                }
                            }
                        }
                        break;
                    }
                }

                final Range<Integer> chosenFps = bestFps;
                final ImageReader newReader = ImageReader.newInstance(CAP_W, CAP_H, ImageFormat.YUV_420_888, 2);
                synchronized (lock) {
                    if (!active) {
                        newReader.close();
                        return;
                    }
                    sensorOrientation = orient;
                    focalNorm = fNorm;
                    reader = newReader;
                    if (nv21Buf == null || nv21Buf.length != CAP_W * CAP_H * 3 / 2) {
                        nv21Buf = new byte[CAP_W * CAP_H * 3 / 2];
                    }
                }

                newReader.setOnImageAvailableListener(this::onImageAvailable, handler);
                Log.i(TAG_CAM, "Opening Camera2 id=" + chosenId + " (" + CAP_W + "x" + CAP_H
                        + " orient=" + orient + " fps=" + chosenFps + ") for Phase 3 hand tracking...");
                cm.openCamera(chosenId, new CameraDevice.StateCallback() {
                    @Override
                    public void onOpened(CameraDevice cam) {
                        synchronized (lock) {
                            if (!active || reader == null) {
                                cam.close();
                                return;
                            }
                            device = cam;
                        }
                        try {
                            CaptureRequest.Builder req = cam.createCaptureRequest(CameraDevice.TEMPLATE_PREVIEW);
                            req.addTarget(newReader.getSurface());
                            req.set(CaptureRequest.CONTROL_MODE, CaptureRequest.CONTROL_MODE_AUTO);
                            req.set(CaptureRequest.CONTROL_AF_MODE, CaptureRequest.CONTROL_AF_MODE_CONTINUOUS_VIDEO);
                            if (chosenFps != null) {
                                req.set(CaptureRequest.CONTROL_AE_TARGET_FPS_RANGE, chosenFps);
                            }
                            cam.createCaptureSession(
                                    Collections.singletonList(newReader.getSurface()),
                                    new CameraCaptureSession.StateCallback() {
                                        @Override
                                        public void onConfigured(CameraCaptureSession s) {
                                            synchronized (lock) {
                                                if (!active || device == null) {
                                                    s.close();
                                                    return;
                                                }
                                                session = s;
                                            }
                                            try {
                                                s.setRepeatingRequest(req.build(), null, handler);
                                                Log.i(TAG_CAM, "HandCameraStreamer repeating capture started!");
                                            } catch (Exception e) {
                                                Log.e(TAG_CAM, "setRepeatingRequest failed: " + e.getMessage());
                                                closeCameraOnCamThread();
                                            }
                                        }

                                        @Override
                                        public void onConfigureFailed(CameraCaptureSession s) {
                                            Log.e(TAG_CAM, "HandCameraStreamer session configure failed");
                                            closeCameraOnCamThread();
                                        }
                                    },
                                    handler
                            );
                        } catch (Exception e) {
                            Log.e(TAG_CAM, "HandCameraStreamer createCaptureSession error: " + e.getMessage());
                            closeCameraOnCamThread();
                        }
                    }

                    @Override
                    public void onDisconnected(CameraDevice cam) {
                        Log.w(TAG_CAM, "HandCameraStreamer camera disconnected");
                        closeCameraOnCamThread();
                    }

                    @Override
                    public void onError(CameraDevice cam, int error) {
                        Log.e(TAG_CAM, "HandCameraStreamer camera error=" + error);
                        closeCameraOnCamThread();
                    }
                }, handler);
            } catch (Exception e) {
                Log.e(TAG_CAM, "HandCameraStreamer open failed: " + e.getMessage());
                closeCameraOnCamThread();
            }
        }

        private void closeCameraOnCamThread() {
            CameraCaptureSession s;
            CameraDevice d;
            ImageReader r;
            boolean stillActive;
            synchronized (lock) {
                s = session; session = null;
                d = device; device = null;
                r = reader; reader = null;
                stillActive = active;
            }
            try { if (s != null) s.close(); } catch (Exception ignored) {}
            try { if (d != null) d.close(); } catch (Exception ignored) {}
            try { if (r != null) r.close(); } catch (Exception ignored) {}
            Log.i(TAG_CAM, "HandCameraStreamer stopped and camera released cleanly.");
            if (d != null && !stillActive && engineStarted && renderMode == RENDER_MODE_OPENXR_6DOF) {
                nativeOnHandCameraClosed();
            }
        }

        private void onImageAvailable(ImageReader r) {
            Image img = null;
            try {
                img = r.acquireLatestImage();
                if (img == null) return;
                long nowMs = SystemClock.elapsedRealtime();
                long tsUs = img.getTimestamp() / 1000L;
                if (tsUs <= 0) tsUs = SystemClock.elapsedRealtimeNanos() / 1000L;
                int q;
                int rot;
                float fNorm;
                byte[] nv21;
                synchronized (lock) {
                    if (!active) return;
                    if (nowMs - lastEmitMs < minIntervalMs) return;
                    lastEmitMs = nowMs;
                    q = jpegQuality;
                    rot = sensorOrientation;
                    fNorm = focalNorm;
                    nv21 = nv21Buf;
                }
                int w = img.getWidth();
                int h = img.getHeight();
                if (nv21 == null || nv21.length < w * h * 3 / 2) return;
                if (!yuv420ToNv21(img, nv21)) return;

                jpegOut.reset();
                YuvImage yuv = new YuvImage(nv21, ImageFormat.NV21, w, h, null);
                yuv.compressToJpeg(new Rect(0, 0, w, h), q, jpegOut);
                byte[] jpegBytes = jpegOut.toByteArray();
                if (jpegBytes.length > 0) {
                    nativeSendHandCameraFrame(w, h, rot, tsUs, fNorm, jpegBytes);
                    streamedCount++;
                    if (streamedCount == 1 || (streamedCount % 200 == 0)) {
                        Log.i(TAG_CAM, "Streamed hand frame #" + streamedCount + ": " + w + "x" + h
                                + " rot=" + rot + " jpeg=" + jpegBytes.length + "B");
                    }
                }
            } catch (Throwable t) {
                Log.w(TAG_CAM, "Hand frame encode error: " + t.getMessage());
            } finally {
                if (img != null) img.close();
            }
        }

        private boolean yuv420ToNv21(Image img, byte[] out) {
            Image.Plane[] planes = img.getPlanes();
            if (planes == null || planes.length < 3) return false;
            int w = img.getWidth();
            int h = img.getHeight();
            int ySize = w * h;

            ByteBuffer yBuf = planes[0].getBuffer();
            ByteBuffer uBuf = planes[1].getBuffer();
            ByteBuffer vBuf = planes[2].getBuffer();
            int yRowStride = planes[0].getRowStride();
            int uRowStride = planes[1].getRowStride();
            int vRowStride = planes[2].getRowStride();
            int uPixStride = planes[1].getPixelStride();
            int vPixStride = planes[2].getPixelStride();

            // Copy Y plane
            int dst = 0;
            if (yRowStride == w) {
                yBuf.position(0);
                yBuf.get(out, 0, ySize);
                dst = ySize;
            } else {
                for (int row = 0; row < h; row++) {
                    yBuf.position(row * yRowStride);
                    yBuf.get(out, dst, w);
                    dst += w;
                }
            }

            // Copy interleaved VU (NV21) using bulk row reads (320x fewer ByteBuffer JNI crossings)
            int halfH = h / 2;
            int halfW = w / 2;
            int vRowSpan = (halfW - 1) * vPixStride + 1;
            int uRowSpan = (halfW - 1) * uPixStride + 1;
            if (vRowTmp == null || vRowTmp.length < vRowSpan) vRowTmp = new byte[vRowSpan];
            if (uRowTmp == null || uRowTmp.length < uRowSpan) uRowTmp = new byte[uRowSpan];
            int vLim = vBuf.limit();
            int uLim = uBuf.limit();
            for (int row = 0; row < halfH; row++) {
                int vOff = row * vRowStride;
                int uOff = row * uRowStride;
                int vAvail = Math.max(0, Math.min(vRowSpan, vLim - vOff));
                int uAvail = Math.max(0, Math.min(uRowSpan, uLim - uOff));
                if (vAvail > 0) {
                    vBuf.position(vOff);
                    vBuf.get(vRowTmp, 0, vAvail);
                }
                if (uAvail > 0) {
                    uBuf.position(uOff);
                    uBuf.get(uRowTmp, 0, uAvail);
                }
                int vi = 0;
                int ui = 0;
                for (int col = 0; col < halfW; col++) {
                    out[dst++] = (vi < vAvail) ? vRowTmp[vi] : (byte) 128;
                    out[dst++] = (ui < uAvail) ? uRowTmp[ui] : (byte) 128;
                    vi += vPixStride;
                    ui += uPixStride;
                }
            }
            return true;
        }
    }
}
