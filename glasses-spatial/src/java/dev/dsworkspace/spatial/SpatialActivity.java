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
import android.graphics.SurfaceTexture;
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
import android.util.Log;
import android.util.Size;
import android.view.KeyEvent;
import android.view.Surface;
import android.view.SurfaceHolder;
import android.view.SurfaceView;
import android.view.View;
import android.view.WindowManager;

import java.nio.ByteBuffer;
import java.util.Collections;
import java.util.concurrent.ArrayBlockingQueue;
import java.util.concurrent.TimeUnit;
import java.util.concurrent.atomic.AtomicBoolean;
import java.util.concurrent.atomic.AtomicInteger;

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

    private final PanelDecoderSlot[] decoderSlots = new PanelDecoderSlot[MAX_PANELS];
    private final AudioPlayerSlot audioPlayer = new AudioPlayerSlot();
    private final AtomicBoolean cameraProbeStarted = new AtomicBoolean(false);
    private HandlerThread cameraThread;
    private Handler cameraHandler;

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

        Log.i(TAG_XR, "SpatialActivity onCreate — renderMode=" + renderMode
                + (renderMode == RENDER_MODE_FULL_HD ? " (Full-HD 1920x1080)" : " (OpenXR 6DoF Stereo)"));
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
        stopCameraThread();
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
    }

    private void startEngineIfReady() {
        if (!isResumed || engineStarted) return;
        engineStarted = true;
        Log.i(TAG_XR, "Starting Unified OpenXR SixDof Engine (mode=" + renderMode
                + (renderMode == RENDER_MODE_FULL_HD ? ": True 6DoF Full-HD 1920x1080)" : ": True 6DoF Stereo 3D)"));
        nativeStart(getApplicationContext(), null, renderMode);
    }

    private void stopEngineCleanly() {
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

    /** Called from native engine when Mac toggles True 6DoF Full-HD (0) vs Stereo 3D (1) live in-place. */
    public void onNativeRequestRenderMode(int newMode) {
        final int target = (newMode == RENDER_MODE_OPENXR_6DOF) ? RENDER_MODE_OPENXR_6DOF : RENDER_MODE_FULL_HD;
        runOnUiThread(() -> {
            renderMode = target;
            getSharedPreferences(PREFS_NAME, MODE_PRIVATE).edit().putInt(PREF_RENDER_MODE, target).apply();
            Log.i(TAG_XR, "Saved live renderMode preference -> " + target);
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

    /** Called once on GL/XR thread when OpenXR session reaches FOCUSED state. */
    public void onNativeSixDofFocused() {
        if (!cameraProbeStarted.compareAndSet(false, true)) return;
        Log.i(TAG_CAM, "6DoF FOCUSED reached — scheduling Phase 3 Camera2 concurrency PoC in 2.5s");
        cameraThread = new HandlerThread("DSWCameraProbe");
        cameraThread.start();
        cameraHandler = new Handler(cameraThread.getLooper());
        cameraHandler.postDelayed(this::runCameraConcurrencyProbe, 2500);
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
    // Phase 3 De-Risking PoC: 16MP Camera2 Concurrency While OpenXR SixDof Runs
    // -------------------------------------------------------------------------

    private void runCameraConcurrencyProbe() {
        try {
            if (checkSelfPermission(Manifest.permission.CAMERA) != PackageManager.PERMISSION_GRANTED) {
                Log.w(TAG_CAM, "DSW_CAM_POC_RESULT: NO_PERMISSION (grant via adb shell pm grant dev.dsworkspace.spatial android.permission.CAMERA)");
                return;
            }
            CameraManager cm = (CameraManager) getSystemService(Context.CAMERA_SERVICE);
            if (cm == null) {
                Log.e(TAG_CAM, "DSW_CAM_POC_RESULT: NO_CAMERA_MANAGER");
                return;
            }

            String[] ids = cm.getCameraIdList();
            Log.i(TAG_CAM, "Camera2 enumerated " + ids.length + " camera(s) while OpenXR SixDof is active:");
            String targetId = null;
            for (String id : ids) {
                CameraCharacteristics cc = cm.getCameraCharacteristics(id);
                Integer facing = cc.get(CameraCharacteristics.LENS_FACING);
                Size pixelArray = cc.get(CameraCharacteristics.SENSOR_INFO_PIXEL_ARRAY_SIZE);
                Log.i(TAG_CAM, "  cameraId=" + id + " facing=" + facing + " pixelArray=" + pixelArray);
                if (targetId == null) {
                    targetId = id;
                }
            }
            if (targetId == null) {
                Log.w(TAG_CAM, "DSW_CAM_POC_RESULT: NO_CAMERAS_FOUND");
                return;
            }

            final String chosenId = targetId;
            final ImageReader reader = ImageReader.newInstance(640, 480, ImageFormat.YUV_420_888, 2);
            final AtomicInteger frameCount = new AtomicInteger(0);
            final CameraDevice[] openDevice = new CameraDevice[1];
            final CameraCaptureSession[] openSession = new CameraCaptureSession[1];

            Runnable cleanup = () -> {
                try { if (openSession[0] != null) openSession[0].close(); } catch (Exception ignored) {}
                try { if (openDevice[0] != null) openDevice[0].close(); } catch (Exception ignored) {}
                try { reader.close(); } catch (Exception ignored) {}
            };

            reader.setOnImageAvailableListener(r -> {
                Image img = null;
                try {
                    img = r.acquireLatestImage();
                    if (img != null) {
                        int n = frameCount.incrementAndGet();
                        if (n == 1) {
                            Log.i(TAG_CAM, "Camera2 first frame received! " + img.getWidth() + "x" + img.getHeight()
                                    + " ts=" + img.getTimestamp());
                        }
                        if (n >= 5) {
                            Log.i(TAG_CAM, "DSW_CAM_POC_RESULT: SUCCESS cameraId=" + chosenId
                                    + " frames=" + n + " simultaneous_with_6DoF=true");
                            cleanup.run();
                        }
                    }
                } finally {
                    if (img != null) img.close();
                }
            }, cameraHandler);

            // Watchdog timeout (6 seconds)
            cameraHandler.postDelayed(() -> {
                if (frameCount.get() < 5) {
                    Log.w(TAG_CAM, "DSW_CAM_POC_RESULT: TIMEOUT cameraId=" + chosenId
                            + " frames=" + frameCount.get());
                    cleanup.run();
                }
            }, 6000);

            Log.i(TAG_CAM, "Opening Camera2 id=" + chosenId + " concurrently with active OpenXR 6DoF...");
            cm.openCamera(chosenId, new ProbeCameraCallback(chosenId, reader, openDevice, openSession, cleanup), cameraHandler);

        } catch (CameraAccessException e) {
            Log.e(TAG_CAM, "DSW_CAM_POC_RESULT: CAMERA_ACCESS_EXCEPTION reason=" + e.getReason()
                    + " msg=" + e.getMessage());
        } catch (Exception e) {
            Log.e(TAG_CAM, "DSW_CAM_POC_RESULT: EXCEPTION " + e.getMessage(), e);
        }
    }

    private final class ProbeCameraCallback extends CameraDevice.StateCallback {
        private final String chosenId;
        private final ImageReader reader;
        private final CameraDevice[] openDevice;
        private final CameraCaptureSession[] openSession;
        private final Runnable cleanup;

        ProbeCameraCallback(
                String chosenId,
                ImageReader reader,
                CameraDevice[] openDevice,
                CameraCaptureSession[] openSession,
                Runnable cleanup
        ) {
            this.chosenId = chosenId;
            this.reader = reader;
            this.openDevice = openDevice;
            this.openSession = openSession;
            this.cleanup = cleanup;
        }

        @Override
        public void onOpened(CameraDevice camera) {
            openDevice[0] = camera;
            Log.i(TAG_CAM, "Camera2 onOpened(" + chosenId + ") succeeded!");
            try {
                CaptureRequest.Builder req = camera.createCaptureRequest(CameraDevice.TEMPLATE_PREVIEW);
                req.addTarget(reader.getSurface());
                camera.createCaptureSession(
                        Collections.singletonList(reader.getSurface()),
                        new ProbeSessionCallback(req, openSession, cleanup),
                        cameraHandler
                );
            } catch (CameraAccessException e) {
                Log.e(TAG_CAM, "DSW_CAM_POC_RESULT: CREATE_SESSION_FAIL " + e.getMessage());
                cleanup.run();
            }
        }

        @Override
        public void onDisconnected(CameraDevice camera) {
            Log.w(TAG_CAM, "DSW_CAM_POC_RESULT: DISCONNECTED cameraId=" + chosenId);
            cleanup.run();
        }

        @Override
        public void onError(CameraDevice camera, int error) {
            Log.e(TAG_CAM, "DSW_CAM_POC_RESULT: ERROR code=" + error + " cameraId=" + chosenId);
            cleanup.run();
        }
    }

    private final class ProbeSessionCallback extends CameraCaptureSession.StateCallback {
        private final CaptureRequest.Builder req;
        private final CameraCaptureSession[] openSession;
        private final Runnable cleanup;

        ProbeSessionCallback(
                CaptureRequest.Builder req,
                CameraCaptureSession[] openSession,
                Runnable cleanup
        ) {
            this.req = req;
            this.openSession = openSession;
            this.cleanup = cleanup;
        }

        @Override
        public void onConfigured(CameraCaptureSession session) {
            openSession[0] = session;
            try {
                session.setRepeatingRequest(req.build(), null, cameraHandler);
                Log.i(TAG_CAM, "Camera2 repeating preview started!");
            } catch (CameraAccessException e) {
                Log.e(TAG_CAM, "DSW_CAM_POC_RESULT: PREVIEW_FAIL " + e.getMessage());
                cleanup.run();
            }
        }

        @Override
        public void onConfigureFailed(CameraCaptureSession session) {
            Log.e(TAG_CAM, "DSW_CAM_POC_RESULT: SESSION_CONFIGURE_FAILED");
            cleanup.run();
        }
    }

    private void stopCameraThread() {
        if (cameraThread != null) {
            cameraThread.quitSafely();
            cameraThread = null;
            cameraHandler = null;
        }
    }
}
