#include "gl_renderer.h"
#include "math3d.h"
#include "spatial_protocol.h"
#include "spatial_workspace.h"

#include <EGL/egl.h>
#include <GLES3/gl3.h>
#include <android/log.h>
#include <android/looper.h>
#include <android/native_window_jni.h>
#include <android/sensor.h>
#include <arpa/inet.h>
#include <errno.h>
#include <fcntl.h>
#include <jni.h>
#include <netinet/in.h>
#include <netinet/tcp.h>
#include <poll.h>
#include <sys/socket.h>
#include <unistd.h>

#define XR_USE_PLATFORM_ANDROID
#define XR_USE_GRAPHICS_API_OPENGL_ES
#include <openxr/openxr.h>
#include <openxr/openxr_platform.h>

#include <atomic>
#include <chrono>
#include <cmath>
#include <cstring>
#include <mutex>
#include <string>
#include <thread>
#include <vector>

#define LOG_TAG "DSW_XR"
#define LOGI(...) __android_log_print(ANDROID_LOG_INFO, LOG_TAG, __VA_ARGS__)
#define LOGW(...) __android_log_print(ANDROID_LOG_WARN, LOG_TAG, __VA_ARGS__)
#define LOGE(...) __android_log_print(ANDROID_LOG_ERROR, LOG_TAG, __VA_ARGS__)

namespace {

// INMO Future vendor OpenXR extension (`XR_INMO_tracking_control`):
// Verified directly in libinmoxrruntime.so: _Z29InmoXR_SetInitialTrackingModeP12XrInstance_Ti
// mode 0 = SixDof (Visual VIO SLAM), mode 1 = ThreeDof (IMU only)
using PFN_xrSetInitialTrackingModeINMO = XrResult(XRAPI_PTR*)(XrInstance instance, int32_t mode);
using PFN_xrStartTrackingWithModeINMO  = XrResult(XRAPI_PTR*)(XrSession session, int32_t mode);
using PFN_xrGetTrackingModeINMO        = XrResult(XRAPI_PTR*)(XrSession session, int32_t* outMode);

struct SwapchainTarget {
    XrSwapchain handle = XR_NULL_HANDLE;
    int32_t width = 0;
    int32_t height = 0;
    std::vector<XrSwapchainImageOpenGLESKHR> images;
    std::vector<GLuint> fbos;
    GLuint depthRbo = 0;
};

struct HeadSnapshot {
    dsw::Vec3 pos{0.0f, 0.0f, 0.0f};
    float yaw = 0.0f;
    float pitch = 0.0f;
    int32_t hoveredPanel = -1;
    bool valid6DoF = false;
};

class OpenXREngine {
public:
    void start(JavaVM* vm, jobject activityObj, jobject appCtxObj, jobject surfaceObj, jint renderMode) {
        std::lock_guard<std::mutex> lk(lifeMu_);
        // If previous threads exited asynchronously (e.g., after XR_SESSION_STATE_LOSS_PENDING),
        // join and reset them cleanly before starting a fresh session!
        if (running_.load()) return;
        if (renderThread_.joinable()) renderThread_.join();
        if (netThread_.joinable()) netThread_.join();
        if (sensorThread_.joinable()) sensorThread_.join();
        if (nativeWindow_) {
            ANativeWindow_release(nativeWindow_);
            nativeWindow_ = nullptr;
        }

        vm_ = vm;
        renderMode_ = (renderMode == 1) ? 1 : 0; // 0 = Native Full-HD 1920x1080, 1 = OpenXR 6DoF Stereo
        JNIEnv* env = nullptr;
        if (vm_->GetEnv(reinterpret_cast<void**>(&env), JNI_VERSION_1_6) == JNI_OK && env) {
            if (!appContextGlobal_ && appCtxObj) {
                appContextGlobal_ = env->NewGlobalRef(appCtxObj);
            }
            if (activityGlobal_) { env->DeleteGlobalRef(activityGlobal_); activityGlobal_ = nullptr; }
            if (activityClassGlobal_) { env->DeleteGlobalRef(activityClassGlobal_); activityClassGlobal_ = nullptr; }
            activityGlobal_ = env->NewGlobalRef(activityObj);
            jclass cls = env->GetObjectClass(activityObj);
            activityClassGlobal_ = reinterpret_cast<jclass>(env->NewGlobalRef(cls));
            onAttachSurfaceTexMethod_  = env->GetMethodID(activityClassGlobal_, "onNativeAttachPanelTexture", "(II)V");
            onUpdateVideoTexMethod_    = env->GetMethodID(activityClassGlobal_, "onNativeUpdateVideoTextures", "()V");
            onVideoConfigMethod_       = env->GetMethodID(activityClassGlobal_, "onNativeVideoConfig", "(IIII[B)V");
            onVideoFrameMethod_        = env->GetMethodID(activityClassGlobal_, "onNativeVideoFrame", "(II[B)V");
            onFocusedOnceMethod_       = env->GetMethodID(activityClassGlobal_, "onNativeSixDofFocused", "()V");
            onKeepScreenOnMethod_      = env->GetMethodID(activityClassGlobal_, "onNativeKeepScreenOnChanged", "(Z)V");
            onRequestRenderModeMethod_ = env->GetMethodID(activityClassGlobal_, "onNativeRequestRenderMode", "(I)V");
            if (renderMode_ == 0 && surfaceObj) {
                nativeWindow_ = ANativeWindow_fromSurface(env, surfaceObj);
            }
        }

        if (renderMode_ == 0 && !nativeWindow_) {
            LOGE("Full-HD 1080p mode requested without valid Surface; waiting for surface");
            return;
        }

        sessionState_ = XR_SESSION_STATE_UNKNOWN;
        sessionRunning_ = false;
        focusedNotified_ = false;
        fovLogged_ = false;
        qtiValid_.store(false);
        yawAnchorValid_ = false;
        yawDriftRad_ = 0.0f;
        vioPosLocked_ = false;
        screenKeepOnActive_ = true;
        stillAnchorValid_ = false;
        recenterRequested_.store(true);
        running_.store(true);
        sensorThread_ = std::thread(&OpenXREngine::qtiSensorLoop, this);
        netThread_ = std::thread(&OpenXREngine::netServerLoop, this);
        if (renderMode_ == 0) {
            LOGI("Starting Native Full-HD 1920x1080 Binocular-Same Spatial Engine (200Hz QTI zero-drift)");
            renderThread_ = std::thread(&OpenXREngine::fullHdLoop, this);
        } else {
            LOGI("Starting OpenXR SixDof Stereo Engine (960x1080 Half-SBS + VIO SLAM)");
            renderThread_ = std::thread(&OpenXREngine::xrLoop, this);
        }
    }

    void stop() {
        std::lock_guard<std::mutex> lk(lifeMu_);
        running_.store(false);

        if (listenFD_ >= 0) {
            shutdown(listenFD_, SHUT_RDWR);
            close(listenFD_);
            listenFD_ = -1;
        }
        if (renderThread_.joinable()) renderThread_.join();
        if (netThread_.joinable()) netThread_.join();
        if (sensorThread_.joinable()) sensorThread_.join();
        if (nativeWindow_) {
            ANativeWindow_release(nativeWindow_);
            nativeWindow_ = nullptr;
        }

        if (vm_) {
            JNIEnv* env = nullptr;
            if (vm_->GetEnv(reinterpret_cast<void**>(&env), JNI_VERSION_1_6) == JNI_OK && env) {
                if (activityGlobal_) { env->DeleteGlobalRef(activityGlobal_); activityGlobal_ = nullptr; }
                if (activityClassGlobal_) { env->DeleteGlobalRef(activityClassGlobal_); activityClassGlobal_ = nullptr; }
            }
        }
    }

    void requestRecenter() {
        recenterRequested_.store(true);
    }

    void notifyVideoFrameReady(int panelId, float aspectRatio) {
        workspace_.setPanelStreamState(panelId, true, aspectRatio);
    }

private:
    bool initEGL() {
        eglDisplay_ = eglGetDisplay(EGL_DEFAULT_DISPLAY);
        if (eglDisplay_ == EGL_NO_DISPLAY) {
            LOGE("eglGetDisplay failed");
            return false;
        }
        EGLint major = 0, minor = 0;
        if (!eglInitialize(eglDisplay_, &major, &minor)) {
            LOGE("eglInitialize failed");
            return false;
        }
        LOGI("EGL initialized: %d.%d", major, minor);

        const EGLint cfgAttribs[] = {
            EGL_RENDERABLE_TYPE, EGL_OPENGL_ES3_BIT,
            EGL_SURFACE_TYPE, EGL_PBUFFER_BIT,
            EGL_RED_SIZE, 8,
            EGL_GREEN_SIZE, 8,
            EGL_BLUE_SIZE, 8,
            EGL_ALPHA_SIZE, 8,
            EGL_DEPTH_SIZE, 24,
            EGL_NONE
        };
        EGLint numCfg = 0;
        if (!eglChooseConfig(eglDisplay_, cfgAttribs, &eglConfig_, 1, &numCfg) || numCfg < 1) {
            LOGE("eglChooseConfig failed (numCfg=%d)", numCfg);
            return false;
        }

        const EGLint ctxAttribs[] = {
            EGL_CONTEXT_CLIENT_VERSION, 3,
            EGL_NONE
        };
        eglContext_ = eglCreateContext(eglDisplay_, eglConfig_, EGL_NO_CONTEXT, ctxAttribs);
        if (eglContext_ == EGL_NO_CONTEXT) {
            LOGE("eglCreateContext failed (err=0x%x)", eglGetError());
            return false;
        }

        const EGLint pbufAttribs[] = { EGL_WIDTH, 16, EGL_HEIGHT, 16, EGL_NONE };
        eglSurface_ = eglCreatePbufferSurface(eglDisplay_, eglConfig_, pbufAttribs);
        if (eglSurface_ == EGL_NO_SURFACE) {
            LOGE("eglCreatePbufferSurface failed");
            return false;
        }

        if (!eglMakeCurrent(eglDisplay_, eglSurface_, eglSurface_, eglContext_)) {
            LOGE("eglMakeCurrent failed");
            return false;
        }
        LOGI("OpenGL ES Renderer: %s | Version: %s",
             glGetString(GL_RENDERER), glGetString(GL_VERSION));
        return true;
    }

    bool initWindowEGL(int32_t& outWidth, int32_t& outHeight) {
        if (!nativeWindow_) return false;
        eglDisplay_ = eglGetDisplay(EGL_DEFAULT_DISPLAY);
        if (eglDisplay_ == EGL_NO_DISPLAY) {
            LOGE("Window eglGetDisplay failed");
            return false;
        }
        EGLint major = 0, minor = 0;
        if (!eglInitialize(eglDisplay_, &major, &minor)) {
            LOGE("Window eglInitialize failed");
            return false;
        }
        const EGLint cfgAttribs[] = {
            EGL_RENDERABLE_TYPE, EGL_OPENGL_ES3_BIT,
            EGL_SURFACE_TYPE, EGL_WINDOW_BIT,
            EGL_RED_SIZE, 8,
            EGL_GREEN_SIZE, 8,
            EGL_BLUE_SIZE, 8,
            EGL_ALPHA_SIZE, 8,
            EGL_DEPTH_SIZE, 24,
            EGL_NONE
        };
        EGLint numCfg = 0;
        if (!eglChooseConfig(eglDisplay_, cfgAttribs, &eglConfig_, 1, &numCfg) || numCfg < 1) {
            LOGE("Window eglChooseConfig failed (numCfg=%d)", numCfg);
            return false;
        }
        const EGLint ctxAttribs[] = {
            EGL_CONTEXT_CLIENT_VERSION, 3,
            EGL_NONE
        };
        eglContext_ = eglCreateContext(eglDisplay_, eglConfig_, EGL_NO_CONTEXT, ctxAttribs);
        if (eglContext_ == EGL_NO_CONTEXT) {
            LOGE("Window eglCreateContext failed (err=0x%x)", eglGetError());
            return false;
        }
        eglSurface_ = eglCreateWindowSurface(eglDisplay_, eglConfig_, nativeWindow_, nullptr);
        if (eglSurface_ == EGL_NO_SURFACE) {
            LOGE("eglCreateWindowSurface failed (err=0x%x)", eglGetError());
            return false;
        }
        if (!eglMakeCurrent(eglDisplay_, eglSurface_, eglSurface_, eglContext_)) {
            LOGE("Window eglMakeCurrent failed");
            return false;
        }
        eglSwapInterval(eglDisplay_, 1);
        EGLint w = 0, h = 0;
        eglQuerySurface(eglDisplay_, eglSurface_, EGL_WIDTH, &w);
        eglQuerySurface(eglDisplay_, eglSurface_, EGL_HEIGHT, &h);
        outWidth = w > 0 ? w : 1920;
        outHeight = h > 0 ? h : 1080;
        LOGI("Native Full-HD EGL window ready: %dx%d | GPU: %s",
             outWidth, outHeight, glGetString(GL_RENDERER));
        return true;
    }

    void updateStillnessWakeLock(
        JNIEnv* env,
        bool qtiReady,
        bool resetAnchor,
        std::chrono::steady_clock::time_point nowClock
    ) {
        if (!qtiReady) return;
        dsw::Quat curQti;
        {
            std::lock_guard<std::mutex> qlk(qtiQuatMu_);
            curQti = qtiQuat_;
        }
        if (!stillAnchorValid_ || resetAnchor) {
            stillAnchorQti_ = curQti;
            lastMotionTime_ = nowClock;
            stillAnchorValid_ = true;
            return;
        }
        float dotVal = std::fabs(
            curQti.x * stillAnchorQti_.x + curQti.y * stillAnchorQti_.y +
            curQti.z * stillAnchorQti_.z + curQti.w * stillAnchorQti_.w
        );
        float angleDeg = 2.0f * std::acos(std::clamp(dotVal, 0.0f, 1.0f)) * 57.2958f;
        float thresholdDeg = screenKeepOnActive_ ? 0.50f : 3.00f;
        if (angleDeg > thresholdDeg) {
            stillAnchorQti_ = curQti;
            lastMotionTime_ = nowClock;
            if (!screenKeepOnActive_) {
                screenKeepOnActive_ = true;
                LOGI("Significant motion detected (%.2f deg) — re-enabling FLAG_KEEP_SCREEN_ON", angleDeg);
                if (env && activityGlobal_ && onKeepScreenOnMethod_) {
                    env->CallVoidMethod(activityGlobal_, onKeepScreenOnMethod_, JNI_TRUE);
                }
            }
        } else if (screenKeepOnActive_) {
            auto stillSec = std::chrono::duration_cast<std::chrono::seconds>(nowClock - lastMotionTime_).count();
            if (stillSec >= 20) {
                screenKeepOnActive_ = false;
                LOGI("Glasses stationary for %llds — releasing FLAG_KEEP_SCREEN_ON for auto-sleep",
                     static_cast<long long>(stillSec));
                if (env && activityGlobal_ && onKeepScreenOnMethod_) {
                    env->CallVoidMethod(activityGlobal_, onKeepScreenOnMethod_, JNI_FALSE);
                }
            }
        }
    }

    /// Native Full-HD 1920x1080 Binocular-Same Spatial Render Loop (2.0x horizontal resolution vs OpenXR Half-SBS!).
    /// Driven by 200Hz Qualcomm Hexagon DSP `ASENSOR_TYPE_GAME_ROTATION_VECTOR` (verified 0.000 deg yaw drift
    /// on INMO Future hardware, zero camera thermal overhead, instant startup, crisp 1:1 square pixels).
    void fullHdLoop() {
        JNIEnv* env = nullptr;
        if (vm_->AttachCurrentThread(&env, nullptr) != JNI_OK) {
            LOGE("AttachCurrentThread failed for fullHdLoop");
            return;
        }

        int32_t winW = 1920, winH = 1080;
        if (!initWindowEGL(winW, winH)) {
            LOGE("Full-HD EGL initialization failed");
            vm_->DetachCurrentThread();
            return;
        }
        if (!renderer_.init()) {
            LOGE("GLRenderer init failed in Full-HD mode");
            shutdownEGL();
            vm_->DetachCurrentThread();
            return;
        }
        for (int p = 0; p < dsw::kMaxSpatialPanels; ++p) {
            GLuint tex = renderer_.createExternalVideoTexture();
            workspace_.setPanelTexture(p, tex);
            if (env && activityGlobal_ && onAttachSurfaceTexMethod_) {
                env->CallVoidMethod(activityGlobal_, onAttachSurfaceTexMethod_, p, static_cast<jint>(tex));
            }
        }

        constexpr float kInvSqrt2 = 0.7071067811865475f;
        const dsw::Quat qGlFromEnu{-kInvSqrt2, 0.0f, 0.0f, kInvSqrt2};
        // Match INMO Future real optical waveguide horizontal FoV (36.7 deg) with 1:1 square pixels
        constexpr float kHalfFovH = 18.35f * 3.14159265358979323846f / 180.0f;

        auto tStart = std::chrono::steady_clock::now();
        auto tLastPoseLog = tStart;
        bool initialRecenterDone = false;

        while (running_.load()) {
            if (env && activityGlobal_ && onUpdateVideoTexMethod_) {
                env->CallVoidMethod(activityGlobal_, onUpdateVideoTexMethod_);
            }

            EGLint curW = 0, curH = 0;
            eglQuerySurface(eglDisplay_, eglSurface_, EGL_WIDTH, &curW);
            eglQuerySurface(eglDisplay_, eglSurface_, EGL_HEIGHT, &curH);
            if (curW > 0 && curH > 0) {
                winW = curW;
                winH = curH;
            }

            bool qtiReady = qtiValid_.load();
            dsw::Quat headRot{0.0f, 0.0f, 0.0f, 1.0f};
            if (qtiReady) {
                dsw::Quat qtiQ;
                {
                    std::lock_guard<std::mutex> qlk(qtiQuatMu_);
                    qtiQ = qtiQuat_;
                }
                headRot = dsw::quatMultiply(qGlFromEnu, qtiQ);
            }

            dsw::Vec3 headPos{0.0f, 0.0f, 0.0f};
            dsw::Vec3 fwd = dsw::normalize(dsw::rotateByQuat(headRot, {0.0f, 0.0f, -1.0f}));
            float yaw = std::atan2(-fwd.x, -fwd.z);
            float pitch = std::asin(std::clamp(fwd.y, -1.0f, 1.0f));

            auto nowClock = std::chrono::steady_clock::now();
            bool wantRecenter = false;
            if (!initialRecenterDone && (qtiReady || std::chrono::duration_cast<std::chrono::milliseconds>(nowClock - tStart).count() > 250)) {
                initialRecenterDone = true;
                recenterRequested_.store(false);
                wantRecenter = true;
            } else if (recenterRequested_.exchange(false)) {
                wantRecenter = true;
            }

            if (wantRecenter) {
                workspace_.resetDefaultLayout(headPos, yaw);
                LOGI("Recentered Full-HD 1080p workspace at yaw=%.1f deg (qtiReady=%d res=%dx%d)",
                     yaw * 57.2958f, qtiReady ? 1 : 0, winW, winH);
            }

            int hitPanel = workspace_.updateGazeHover(headPos, fwd);
            {
                std::lock_guard<std::mutex> hlk(headMu_);
                headSnapshot_ = {headPos, yaw, pitch, hitPanel, false};
            }

            updateStillnessWakeLock(env, qtiReady, wantRecenter, nowClock);

            if (std::chrono::duration_cast<std::chrono::milliseconds>(nowClock - tLastPoseLog).count() >= 1500) {
                tLastPoseLog = nowClock;
                LOGI("FHD_1080P POSE: res=%dx%d qti=%d yaw=%.1f pitch=%.1f hover=%d",
                     winW, winH, qtiReady ? 1 : 0, yaw * 57.2958f, pitch * 57.2958f, hitPanel);
            }

            float aspect = static_cast<float>(winW) / static_cast<float>(std::max(1, winH));
            float halfFovV = std::atan(std::tan(kHalfFovH) / aspect);
            dsw::Mat4 viewMat = dsw::mat4InverseRigid(headPos, headRot);
            dsw::Mat4 projMat = dsw::mat4ProjectionFromFov(-kHalfFovH, +kHalfFovH, +halfFovV, -halfFovV, 0.05f, 50.0f);

            auto panels = workspace_.snapshot();
            float timeSec = std::chrono::duration<float>(nowClock - tStart).count();

            glBindFramebuffer(GL_FRAMEBUFFER, 0);
            glViewport(0, 0, winW, winH);
            renderer_.renderEye(viewMat, projMat, panels, timeSec);
            eglSwapBuffers(eglDisplay_, eglSurface_);
        }

        renderer_.shutdown();
        shutdownEGL();
        vm_->DetachCurrentThread();
        LOGI("Native Full-HD 1080p loop exited cleanly.");
    }

    void shutdownEGL() {
        if (eglDisplay_ != EGL_NO_DISPLAY) {
            eglMakeCurrent(eglDisplay_, EGL_NO_SURFACE, EGL_NO_SURFACE, EGL_NO_CONTEXT);
            if (eglSurface_ != EGL_NO_SURFACE) { eglDestroySurface(eglDisplay_, eglSurface_); eglSurface_ = EGL_NO_SURFACE; }
            if (eglContext_ != EGL_NO_CONTEXT) { eglDestroyContext(eglDisplay_, eglContext_); eglContext_ = EGL_NO_CONTEXT; }
            eglTerminate(eglDisplay_);
            eglDisplay_ = EGL_NO_DISPLAY;
        }
    }

    bool initOpenXR(JNIEnv* env) {
        // 1. Mandatory Khronos Android loader initialization (once per process)
        static bool s_loaderInitialized = false;
        if (!s_loaderInitialized) {
            PFN_xrInitializeLoaderKHR pfnInitLoader = nullptr;
            XrResult res = xrGetInstanceProcAddr(
                XR_NULL_HANDLE, "xrInitializeLoaderKHR",
                reinterpret_cast<PFN_xrVoidFunction*>(&pfnInitLoader)
            );
            if (XR_FAILED(res) || !pfnInitLoader) {
                LOGE("xrInitializeLoaderKHR lookup failed: %d", (int)res);
                return false;
            }
            XrLoaderInitInfoAndroidKHR loaderInfo{XR_TYPE_LOADER_INIT_INFO_ANDROID_KHR};
            loaderInfo.applicationVM = vm_;
            loaderInfo.applicationContext = appContextGlobal_ ? appContextGlobal_ : activityGlobal_;
            res = pfnInitLoader(reinterpret_cast<const XrLoaderInitInfoBaseHeaderKHR*>(&loaderInfo));
            if (XR_FAILED(res)) {
                LOGE("xrInitializeLoaderKHR failed: %d", (int)res);
                return false;
            }
            s_loaderInitialized = true;
            LOGI("OpenXR Android loader initialized cleanly!");
        }
        XrResult res = XR_SUCCESS;

        // 2. Enumerate runtime extensions
        uint32_t extCount = 0;
        res = xrEnumerateInstanceExtensionProperties(nullptr, 0, &extCount, nullptr);
        if (XR_FAILED(res)) {
            LOGE("xrEnumerateInstanceExtensionProperties count failed: %d", (int)res);
            return false;
        }
        std::vector<XrExtensionProperties> exts(extCount, {XR_TYPE_EXTENSION_PROPERTIES});
        xrEnumerateInstanceExtensionProperties(nullptr, extCount, &extCount, exts.data());

        bool hasInmoTracking = false;
        LOGI("OpenXR runtime offers %u extensions:", extCount);
        for (const auto& e : exts) {
            LOGI("  ext: %s (v%u)", e.extensionName, e.extensionVersion);
            if (std::strcmp(e.extensionName, "XR_INMO_tracking_control") == 0) {
                hasInmoTracking = true;
            }
        }

        std::vector<const char*> enabledExts = {
            XR_KHR_ANDROID_CREATE_INSTANCE_EXTENSION_NAME,
            XR_KHR_OPENGL_ES_ENABLE_EXTENSION_NAME,
        };
        if (hasInmoTracking) {
            enabledExts.push_back("XR_INMO_tracking_control");
        }

        // 3. Create OpenXR Instance
        XrInstanceCreateInfoAndroidKHR androidCreateInfo{XR_TYPE_INSTANCE_CREATE_INFO_ANDROID_KHR};
        androidCreateInfo.applicationVM = vm_;
        androidCreateInfo.applicationActivity = activityGlobal_;

        XrInstanceCreateInfo createInfo{XR_TYPE_INSTANCE_CREATE_INFO};
        createInfo.next = &androidCreateInfo;
        std::strncpy(createInfo.applicationInfo.applicationName, "ds-workspace-6dof", XR_MAX_APPLICATION_NAME_SIZE - 1);
        createInfo.applicationInfo.applicationVersion = 1;
        std::strncpy(createInfo.applicationInfo.engineName, "dsw-native-gles3", XR_MAX_ENGINE_NAME_SIZE - 1);
        createInfo.applicationInfo.engineVersion = 1;
        createInfo.applicationInfo.apiVersion = XR_API_VERSION_1_0;
        createInfo.enabledExtensionCount = static_cast<uint32_t>(enabledExts.size());
        createInfo.enabledExtensionNames = enabledExts.data();

        res = xrCreateInstance(&createInfo, &instance_);
        if (XR_FAILED(res)) {
            LOGE("xrCreateInstance failed: %d", (int)res);
            return false;
        }

        XrInstanceProperties instProps{XR_TYPE_INSTANCE_PROPERTIES};
        if (XR_SUCCEEDED(xrGetInstanceProperties(instance_, &instProps))) {
            LOGI("OpenXR Runtime: %s (v%u.%u.%u)",
                 instProps.runtimeName,
                 XR_VERSION_MAJOR(instProps.runtimeVersion),
                 XR_VERSION_MINOR(instProps.runtimeVersion),
                 XR_VERSION_PATCH(instProps.runtimeVersion));
        }

        // 4. Request TRUE SixDof BEFORE xrCreateSession via INMO's official vendor extension!
        if (hasInmoTracking) {
            PFN_xrSetInitialTrackingModeINMO pfnSetInitMode = nullptr;
            if (XR_SUCCEEDED(xrGetInstanceProcAddr(
                    instance_, "xrSetInitialTrackingModeINMO",
                    reinterpret_cast<PFN_xrVoidFunction*>(&pfnSetInitMode))) && pfnSetInitMode) {
                XrResult tRes = pfnSetInitMode(instance_, 0 /* 0 = SixDof, 1 = ThreeDof */);
                LOGI("xrSetInitialTrackingModeINMO(SixDof=0) -> %d", (int)tRes);
            } else {
                LOGW("xrSetInitialTrackingModeINMO proc not found");
            }
            xrGetInstanceProcAddr(
                instance_, "xrGetTrackingModeINMO",
                reinterpret_cast<PFN_xrVoidFunction*>(&pfnGetTrackingMode_)
            );
        }

        // 5. Get HMD System
        XrSystemGetInfo sysInfo{XR_TYPE_SYSTEM_GET_INFO};
        sysInfo.formFactor = XR_FORM_FACTOR_HEAD_MOUNTED_DISPLAY;
        res = xrGetSystem(instance_, &sysInfo, &systemId_);
        if (XR_FAILED(res)) {
            LOGE("xrGetSystem failed: %d", (int)res);
            return false;
        }

        XrSystemProperties sysProps{XR_TYPE_SYSTEM_PROPERTIES};
        if (XR_SUCCEEDED(xrGetSystemProperties(instance_, systemId_, &sysProps))) {
            LOGI("OpenXR System: %s | maxSwap=%ux%u | orientation=%d position=%d",
                 sysProps.systemName,
                 sysProps.graphicsProperties.maxSwapchainImageWidth,
                 sysProps.graphicsProperties.maxSwapchainImageHeight,
                 sysProps.trackingProperties.orientationTracking,
                 sysProps.trackingProperties.positionTracking);
        }

        // 6. Query OpenGL ES requirements (mandatory before xrCreateSession)
        PFN_xrGetOpenGLESGraphicsRequirementsKHR pfnGetGlesReq = nullptr;
        xrGetInstanceProcAddr(
            instance_, "xrGetOpenGLESGraphicsRequirementsKHR",
            reinterpret_cast<PFN_xrVoidFunction*>(&pfnGetGlesReq)
        );
        if (pfnGetGlesReq) {
            XrGraphicsRequirementsOpenGLESKHR req{XR_TYPE_GRAPHICS_REQUIREMENTS_OPENGL_ES_KHR};
            pfnGetGlesReq(instance_, systemId_, &req);
            LOGI("GLES requirements: min=%u.%u max=%u.%u",
                 XR_VERSION_MAJOR(req.minApiVersionSupported),
                 XR_VERSION_MINOR(req.minApiVersionSupported),
                 XR_VERSION_MAJOR(req.maxApiVersionSupported),
                 XR_VERSION_MINOR(req.maxApiVersionSupported));
        }

        // 7. Create EGL + GLES3 context and OpenXR Session
        if (!initEGL()) return false;

        XrGraphicsBindingOpenGLESAndroidKHR binding{XR_TYPE_GRAPHICS_BINDING_OPENGL_ES_ANDROID_KHR};
        binding.display = eglDisplay_;
        binding.config  = eglConfig_;
        binding.context = eglContext_;

        XrSessionCreateInfo sessInfo{XR_TYPE_SESSION_CREATE_INFO};
        sessInfo.next = &binding;
        sessInfo.systemId = systemId_;
        res = xrCreateSession(instance_, &sessInfo, &session_);
        if (XR_FAILED(res)) {
            LOGE("xrCreateSession failed: %d", (int)res);
            return false;
        }
        LOGI("OpenXR Session created cleanly!");

        // 8. Reference spaces: LOCAL (6DoF world-locked) + VIEW (head pose)
        XrReferenceSpaceCreateInfo localInfo{XR_TYPE_REFERENCE_SPACE_CREATE_INFO};
        localInfo.referenceSpaceType = XR_REFERENCE_SPACE_TYPE_LOCAL;
        localInfo.poseInReferenceSpace.orientation = {0, 0, 0, 1};
        localInfo.poseInReferenceSpace.position = {0, 0, 0};
        res = xrCreateReferenceSpace(session_, &localInfo, &localSpace_);
        if (XR_FAILED(res)) {
            LOGE("xrCreateReferenceSpace(LOCAL) failed: %d", (int)res);
            return false;
        }

        XrReferenceSpaceCreateInfo viewSpaceInfo{XR_TYPE_REFERENCE_SPACE_CREATE_INFO};
        viewSpaceInfo.referenceSpaceType = XR_REFERENCE_SPACE_TYPE_VIEW;
        viewSpaceInfo.poseInReferenceSpace.orientation = {0, 0, 0, 1};
        viewSpaceInfo.poseInReferenceSpace.position = {0, 0, 0};
        xrCreateReferenceSpace(session_, &viewSpaceInfo, &viewSpace_);

        // 9. Enumerate View Configuration (prefer STEREO, fallback MONO) & Blend Mode (prefer ADDITIVE)
        uint32_t vcCount = 0;
        xrEnumerateViewConfigurations(instance_, systemId_, 0, &vcCount, nullptr);
        std::vector<XrViewConfigurationType> vcs(vcCount);
        xrEnumerateViewConfigurations(instance_, systemId_, vcCount, &vcCount, vcs.data());
        viewConfigType_ = XR_VIEW_CONFIGURATION_TYPE_PRIMARY_STEREO;
        bool foundStereo = false;
        for (auto v : vcs) {
            if (v == XR_VIEW_CONFIGURATION_TYPE_PRIMARY_STEREO) foundStereo = true;
        }
        if (!foundStereo && !vcs.empty()) {
            viewConfigType_ = vcs[0];
        }

        uint32_t bmCount = 0;
        xrEnumerateEnvironmentBlendModes(instance_, systemId_, viewConfigType_, 0, &bmCount, nullptr);
        std::vector<XrEnvironmentBlendMode> bms(bmCount);
        xrEnumerateEnvironmentBlendModes(instance_, systemId_, viewConfigType_, bmCount, &bmCount, bms.data());
        blendMode_ = bms.empty() ? XR_ENVIRONMENT_BLEND_MODE_ADDITIVE : bms[0];
        for (auto bm : bms) {
            if (bm == XR_ENVIRONMENT_BLEND_MODE_ADDITIVE) {
                blendMode_ = bm;
                break;
            }
        }
        LOGI("ViewConfig=%d BlendMode=%d", (int)viewConfigType_, (int)blendMode_);

        // 10. Query eye view configs (defer swapchain creation until XR_SESSION_STATE_READY
        //     because InmoXRRuntime binds its backend service asynchronously after xrCreateSession!)
        uint32_t viewCount = 0;
        xrEnumerateViewConfigurationViews(instance_, systemId_, viewConfigType_, 0, &viewCount, nullptr);
        configViews_.assign(viewCount, {XR_TYPE_VIEW_CONFIGURATION_VIEW});
        xrEnumerateViewConfigurationViews(instance_, systemId_, viewConfigType_, viewCount, &viewCount, configViews_.data());
        views_.assign(viewCount, {XR_TYPE_VIEW});

        // 11. Initialize GLES3 renderer and allocate OES video textures for all spatial panels
        if (!renderer_.init()) return false;
        for (int p = 0; p < dsw::kMaxSpatialPanels; ++p) {
            GLuint tex = renderer_.createExternalVideoTexture();
            workspace_.setPanelTexture(p, tex);
            if (env && activityGlobal_ && onAttachSurfaceTexMethod_) {
                env->CallVoidMethod(activityGlobal_, onAttachSurfaceTexMethod_, p, static_cast<jint>(tex));
            }
        }
        return true;
    }

    bool ensureSwapchainsCreated() {
        if (!swapchains_.empty()) return true;

        uint32_t viewCount = static_cast<uint32_t>(configViews_.size());
        uint32_t fmtCount = 0;
        xrEnumerateSwapchainFormats(session_, 0, &fmtCount, nullptr);
        std::vector<int64_t> formats(fmtCount);
        xrEnumerateSwapchainFormats(session_, fmtCount, &fmtCount, formats.data());
        int64_t chosenFormat = formats.empty() ? GL_RGBA8 : formats[0];
        for (auto f : formats) {
            if (f == GL_SRGB8_ALPHA8 || f == GL_RGBA8) {
                chosenFormat = f;
                if (f == GL_RGBA8) break;
            }
        }
        LOGI("Creating %u swapchains (format=0x%llx)", viewCount, (unsigned long long)chosenFormat);

        swapchains_.resize(viewCount);
        for (uint32_t i = 0; i < viewCount; ++i) {
            auto& sc = swapchains_[i];
            // Prefer native waveguide resolution (`maxImageRect`, 960x1080 per eye on INMO Future)
            // for 2x sharper vertical text clarity on floating Mac / RustDesk screens!
            sc.width  = static_cast<int32_t>(std::max(configViews_[i].recommendedImageRectWidth,
                                                      configViews_[i].maxImageRectWidth));
            sc.height = static_cast<int32_t>(std::max(configViews_[i].recommendedImageRectHeight,
                                                      configViews_[i].maxImageRectHeight));
            LOGI("  Eye %u: using=%dx%d (rec=%ux%u max=%ux%u)",
                 i, sc.width, sc.height,
                 configViews_[i].recommendedImageRectWidth, configViews_[i].recommendedImageRectHeight,
                 configViews_[i].maxImageRectWidth, configViews_[i].maxImageRectHeight);

            XrSwapchainCreateInfo sci{XR_TYPE_SWAPCHAIN_CREATE_INFO};
            sci.usageFlags = XR_SWAPCHAIN_USAGE_COLOR_ATTACHMENT_BIT | XR_SWAPCHAIN_USAGE_SAMPLED_BIT;
            sci.format = chosenFormat;
            sci.sampleCount = 1;
            sci.width = static_cast<uint32_t>(sc.width);
            sci.height = static_cast<uint32_t>(sc.height);
            sci.faceCount = 1;
            sci.arraySize = 1;
            sci.mipCount = 1;

            XrResult res = xrCreateSwapchain(session_, &sci, &sc.handle);
            if (XR_FAILED(res)) {
                LOGE("xrCreateSwapchain[%u] failed: %d", i, (int)res);
                for (auto& existing : swapchains_) {
                    if (existing.handle != XR_NULL_HANDLE) {
                        xrDestroySwapchain(existing.handle);
                        existing.handle = XR_NULL_HANDLE;
                    }
                }
                swapchains_.clear();
                return false;
            }

            uint32_t imgCount = 0;
            xrEnumerateSwapchainImages(sc.handle, 0, &imgCount, nullptr);
            sc.images.assign(imgCount, {XR_TYPE_SWAPCHAIN_IMAGE_OPENGL_ES_KHR});
            xrEnumerateSwapchainImages(
                sc.handle, imgCount, &imgCount,
                reinterpret_cast<XrSwapchainImageBaseHeader*>(sc.images.data())
            );

            glGenRenderbuffers(1, &sc.depthRbo);
            glBindRenderbuffer(GL_RENDERBUFFER, sc.depthRbo);
            glRenderbufferStorage(GL_RENDERBUFFER, GL_DEPTH_COMPONENT24, sc.width, sc.height);
            glBindRenderbuffer(GL_RENDERBUFFER, 0);

            sc.fbos.resize(imgCount, 0);
            glGenFramebuffers(static_cast<GLsizei>(imgCount), sc.fbos.data());
            for (uint32_t j = 0; j < imgCount; ++j) {
                glBindFramebuffer(GL_FRAMEBUFFER, sc.fbos[j]);
                glFramebufferTexture2D(GL_FRAMEBUFFER, GL_COLOR_ATTACHMENT0, GL_TEXTURE_2D, sc.images[j].image, 0);
                glFramebufferRenderbuffer(GL_FRAMEBUFFER, GL_DEPTH_ATTACHMENT, GL_RENDERBUFFER, sc.depthRbo);
            }
            glBindFramebuffer(GL_FRAMEBUFFER, 0);
        }
        LOGI("Swapchains created cleanly!");
        return true;
    }

    void shutdownOpenXR() {
        renderer_.shutdown();
        for (auto& sc : swapchains_) {
            if (!sc.fbos.empty()) {
                glDeleteFramebuffers(static_cast<GLsizei>(sc.fbos.size()), sc.fbos.data());
                sc.fbos.clear();
            }
            if (sc.depthRbo) { glDeleteRenderbuffers(1, &sc.depthRbo); sc.depthRbo = 0; }
            if (sc.handle != XR_NULL_HANDLE) { xrDestroySwapchain(sc.handle); sc.handle = XR_NULL_HANDLE; }
        }
        swapchains_.clear();

        if (viewSpace_ != XR_NULL_HANDLE)  { xrDestroySpace(viewSpace_);  viewSpace_ = XR_NULL_HANDLE; }
        if (localSpace_ != XR_NULL_HANDLE) { xrDestroySpace(localSpace_); localSpace_ = XR_NULL_HANDLE; }
        if (session_ != XR_NULL_HANDLE)    { xrDestroySession(session_);  session_ = XR_NULL_HANDLE; }
        if (instance_ != XR_NULL_HANDLE)   { xrDestroyInstance(instance_); instance_ = XR_NULL_HANDLE; }
        shutdownEGL();
    }

    void pollEvents(JNIEnv* env) {
        XrEventDataBuffer ev{XR_TYPE_EVENT_DATA_BUFFER};
        while (xrPollEvent(instance_, &ev) == XR_SUCCESS) {
            if (ev.type == XR_TYPE_EVENT_DATA_SESSION_STATE_CHANGED) {
                auto* sc = reinterpret_cast<XrEventDataSessionStateChanged*>(&ev);
                sessionState_ = sc->state;
                LOGI("OpenXR SessionState -> %d", (int)sessionState_);
                if (sessionState_ == XR_SESSION_STATE_READY) {
                    XrSessionBeginInfo bi{XR_TYPE_SESSION_BEGIN_INFO};
                    bi.primaryViewConfigurationType = viewConfigType_;
                    XrResult br = xrBeginSession(session_, &bi);
                    LOGI("xrBeginSession -> %d", (int)br);
                    sessionRunning_ = XR_SUCCEEDED(br);
                    if (sessionRunning_) {
                        ensureSwapchainsCreated();
                        recenterRequested_.store(true);
                    }
                } else if (sessionState_ == XR_SESSION_STATE_FOCUSED) {
                    if (!focusedNotified_) {
                        focusedNotified_ = true;
                        if (pfnGetTrackingMode_) {
                            int32_t activeMode = -1;
                            XrResult mr = pfnGetTrackingMode_(session_, &activeMode);
                            LOGI("ACTIVE TRACKING MODE: mode=%d (0=SixDof, 1=ThreeDof) res=%d", activeMode, (int)mr);
                        }
                        if (env && activityGlobal_ && onFocusedOnceMethod_) {
                            env->CallVoidMethod(activityGlobal_, onFocusedOnceMethod_);
                        }
                    }
                } else if (sessionState_ == XR_SESSION_STATE_STOPPING) {
                    xrEndSession(session_);
                    sessionRunning_ = false;
                } else if (sessionState_ == XR_SESSION_STATE_EXITING ||
                           sessionState_ == XR_SESSION_STATE_LOSS_PENDING) {
                    running_.store(false);
                }
            }
            ev = {XR_TYPE_EVENT_DATA_BUFFER};
        }
    }

    void xrLoop() {
        JNIEnv* env = nullptr;
        if (vm_->AttachCurrentThread(&env, nullptr) != JNI_OK) {
            LOGE("AttachCurrentThread failed for xrLoop");
            return;
        }

        if (!initOpenXR(env)) {
            LOGE("OpenXR initialization failed!");
            vm_->DetachCurrentThread();
            return;
        }

        auto tStart = std::chrono::steady_clock::now();
        auto tLastPoseLog = tStart;

        while (running_.load()) {
            pollEvents(env);
            if (!sessionRunning_) {
                std::this_thread::sleep_for(std::chrono::milliseconds(16));
                continue;
            }

            XrFrameWaitInfo waitInfo{XR_TYPE_FRAME_WAIT_INFO};
            XrFrameState frameState{XR_TYPE_FRAME_STATE};
            if (XR_FAILED(xrWaitFrame(session_, &waitInfo, &frameState))) {
                continue;
            }

            XrFrameBeginInfo beginInfo{XR_TYPE_FRAME_BEGIN_INFO};
            if (XR_FAILED(xrBeginFrame(session_, &beginInfo))) {
                continue;
            }

            std::vector<XrCompositionLayerBaseHeader*> layers;
            XrCompositionLayerProjection projLayer{XR_TYPE_COMPOSITION_LAYER_PROJECTION};
            std::vector<XrCompositionLayerProjectionView> projViews;

            if (frameState.shouldRender) {
                // Pull latest zero-copy MediaCodec video frames on the GL thread
                if (env && activityGlobal_ && onUpdateVideoTexMethod_) {
                    env->CallVoidMethod(activityGlobal_, onUpdateVideoTexMethod_);
                }

                // Locate 6DoF head pose in LOCAL world space
                XrSpaceLocation headLoc{XR_TYPE_SPACE_LOCATION};
                dsw::Vec3 headPos{0, 0, 0};
                dsw::Quat headRot{0, 0, 0, 1};
                if (viewSpace_ != XR_NULL_HANDLE &&
                    XR_SUCCEEDED(xrLocateSpace(viewSpace_, localSpace_, frameState.predictedDisplayTime, &headLoc))) {
                    bool orientOk = (headLoc.locationFlags & XR_SPACE_LOCATION_ORIENTATION_VALID_BIT) != 0;
                    bool posOk = (headLoc.locationFlags & XR_SPACE_LOCATION_POSITION_VALID_BIT) != 0;
                    if (orientOk) {
                        headRot = {headLoc.pose.orientation.x, headLoc.pose.orientation.y,
                                   headLoc.pose.orientation.z, headLoc.pose.orientation.w};
                    }
                    if (posOk) {
                        headPos = {headLoc.pose.position.x, headLoc.pose.position.y, headLoc.pose.position.z};
                    }

                    // Compute raw OpenXR forward/yaw & run QTI Hexagon DSP zero-drift yaw stabilization
                    // when InmoXR monocular VIO is unlocked (pos==0, pure ESKF with uncalibrated gyro bias).
                    dsw::Vec3 rawFwd = dsw::normalize(dsw::rotateByQuat(headRot, {0.0f, 0.0f, -1.0f}));
                    float rawHoriz = std::hypot(rawFwd.x, rawFwd.z);
                    float rawXrYaw = std::atan2(-rawFwd.x, -rawFwd.z);

                    if (posOk && dsw::length(headPos) > 0.02f) {
                        vioPosLocked_ = true;
                    }

                    bool wantRecenter = recenterRequested_.exchange(false);
                    bool qtiReady = qtiValid_.load();
                    float qtiYawNow = qtiYawRad_.load();
                    if (wantRecenter || (!yawAnchorValid_ && qtiReady)) {
                        xrYawRef_ = rawXrYaw;
                        qtiYawRef_ = qtiYawNow;
                        yawDriftRad_ = 0.0f;
                        yawAnchorValid_ = qtiReady;
                    } else if (!vioPosLocked_ && yawAnchorValid_ && qtiReady &&
                               qtiHorizOk_.load() && rawHoriz > 0.25f) {
                        float xrRel = dsw::wrapAnglePi(rawXrYaw - xrYawRef_);
                        float qtiRel = dsw::wrapAnglePi(qtiYawNow - qtiYawRef_);
                        float targetDrift = dsw::wrapAnglePi(xrRel - qtiRel);
                        yawDriftRad_ = dsw::wrapAnglePi(
                            yawDriftRad_ + dsw::wrapAnglePi(targetDrift - yawDriftRad_) * 0.35f
                        );
                    }

                    dsw::Quat qDriftComp = dsw::quatFromAxisY(-yawDriftRad_);
                    dsw::Quat stableHeadRot = dsw::quatMultiply(qDriftComp, headRot);

                    // Compute stabilized gaze ray and head yaw/pitch
                    dsw::Vec3 fwd = dsw::normalize(dsw::rotateByQuat(stableHeadRot, {0.0f, 0.0f, -1.0f}));
                    float yaw = std::atan2(-fwd.x, -fwd.z);
                    float pitch = std::asin(std::clamp(fwd.y, -1.0f, 1.0f));

                    if (wantRecenter) {
                        workspace_.resetDefaultLayout(headPos, yaw);
                        LOGI("Recentered 6DoF workspace at pos=(%.3f, %.3f, %.3f) yaw=%.1f deg (qtiReady=%d)",
                             headPos.x, headPos.y, headPos.z, yaw * 57.2958f, qtiReady ? 1 : 0);
                    }

                    int hitPanel = workspace_.updateGazeHover(headPos, fwd);
                    {
                        std::lock_guard<std::mutex> hlk(headMu_);
                        headSnapshot_ = {headPos, yaw, pitch, hitPanel, posOk};
                    }

                    // Periodic pose + drift-compensation telemetry (1.5s)
                    auto nowClock = std::chrono::steady_clock::now();
                    // Smart auto-sleep detection using zero-drift QTI DSP quaternion:
                    // - When worn on a human head, subtle micro-motion always exceeds 0.35 deg within seconds.
                    // - When taken off and placed on a desk (<0.35 deg for 20s), release FLAG_KEEP_SCREEN_ON
                    //   so Android's native screen timeout cleanly sleeps the glasses and saves battery!
                    if (qtiReady) {
                        dsw::Quat curQti;
                        {
                            std::lock_guard<std::mutex> qlk(qtiQuatMu_);
                            curQti = qtiQuat_;
                        }
                        if (!stillAnchorValid_ || wantRecenter) {
                            stillAnchorQti_ = curQti;
                            lastMotionTime_ = nowClock;
                            stillAnchorValid_ = true;
                        } else {
                            float dotVal = std::fabs(
                                curQti.x * stillAnchorQti_.x + curQti.y * stillAnchorQti_.y +
                                curQti.z * stillAnchorQti_.z + curQti.w * stillAnchorQti_.w
                            );
                            float angleDeg = 2.0f * std::acos(std::clamp(dotVal, 0.0f, 1.0f)) * 57.2958f;
                            // While worn, natural head sway (>0.5 deg) keeps screen awake.
                            // Once stationary on a desk, ignore tiny desk vibrations (<3.0 deg)
                            // so it reliably sleeps; waking from sleep is strictly via power button.
                            float thresholdDeg = screenKeepOnActive_ ? 0.50f : 3.00f;
                            if (angleDeg > thresholdDeg) {
                                stillAnchorQti_ = curQti;
                                lastMotionTime_ = nowClock;
                                if (!screenKeepOnActive_) {
                                    screenKeepOnActive_ = true;
                                    LOGI("Significant motion detected (%.2f deg) — re-enabling FLAG_KEEP_SCREEN_ON", angleDeg);
                                    if (env && activityGlobal_ && onKeepScreenOnMethod_) {
                                        env->CallVoidMethod(activityGlobal_, onKeepScreenOnMethod_, JNI_TRUE);
                                    }
                                }
                            } else if (screenKeepOnActive_) {
                                auto stillSec = std::chrono::duration_cast<std::chrono::seconds>(nowClock - lastMotionTime_).count();
                                if (stillSec >= 20) {
                                    screenKeepOnActive_ = false;
                                    LOGI("Glasses stationary for %llds (<0.35 deg) — releasing FLAG_KEEP_SCREEN_ON for auto-sleep",
                                         static_cast<long long>(stillSec));
                                    if (env && activityGlobal_ && onKeepScreenOnMethod_) {
                                        env->CallVoidMethod(activityGlobal_, onKeepScreenOnMethod_, JNI_FALSE);
                                    }
                                }
                            }
                        }
                    }

                    if (std::chrono::duration_cast<std::chrono::milliseconds>(nowClock - tLastPoseLog).count() >= 1500) {
                        tLastPoseLog = nowClock;
                        LOGI("6DoF POSE: pos=(%.3f, %.3f, %.3f) vioLock=%d yaw=%.1f rawXrYaw=%.1f driftComp=%+.2fdeg pitch=%.1f hover=%d",
                             headPos.x, headPos.y, headPos.z, vioPosLocked_ ? 1 : 0,
                             yaw * 57.2958f, rawXrYaw * 57.2958f, yawDriftRad_ * 57.2958f,
                             pitch * 57.2958f, hitPanel);
                    }
                }

                // Locate eye views
                XrViewLocateInfo locateInfo{XR_TYPE_VIEW_LOCATE_INFO};
                locateInfo.viewConfigurationType = viewConfigType_;
                locateInfo.displayTime = frameState.predictedDisplayTime;
                locateInfo.space = localSpace_;

                XrViewState viewState{XR_TYPE_VIEW_STATE};
                uint32_t viewCountOut = 0;
                XrResult locRes = xrLocateViews(
                    session_, &locateInfo, &viewState,
                    static_cast<uint32_t>(views_.size()), &viewCountOut, views_.data()
                );

                if (XR_SUCCEEDED(locRes) && (viewState.viewStateFlags & XR_VIEW_STATE_ORIENTATION_VALID_BIT)) {
                    if (!fovLogged_ && viewCountOut > 0) {
                        fovLogged_ = true;
                        const auto& f = views_[0].fov;
                        LOGI("Eye0 FOV deg: L=%.1f R=%.1f U=%.1f D=%.1f (H=%.1f V=%.1f)",
                             f.angleLeft * 57.2958f, f.angleRight * 57.2958f,
                             f.angleUp * 57.2958f, f.angleDown * 57.2958f,
                             (f.angleRight - f.angleLeft) * 57.2958f,
                             (f.angleUp - f.angleDown) * 57.2958f);
                    }
                    auto panels = workspace_.snapshot();
                    float timeSec = std::chrono::duration<float>(std::chrono::steady_clock::now() - tStart).count();
                    projViews.resize(viewCountOut, {XR_TYPE_COMPOSITION_LAYER_PROJECTION_VIEW});

                    for (uint32_t i = 0; i < viewCountOut && i < swapchains_.size(); ++i) {
                        auto& sc = swapchains_[i];
                        uint32_t imgIdx = 0;
                        XrSwapchainImageAcquireInfo acqInfo{XR_TYPE_SWAPCHAIN_IMAGE_ACQUIRE_INFO};
                        if (XR_FAILED(xrAcquireSwapchainImage(sc.handle, &acqInfo, &imgIdx))) continue;

                        XrSwapchainImageWaitInfo waitImg{XR_TYPE_SWAPCHAIN_IMAGE_WAIT_INFO};
                        waitImg.timeout = XR_INFINITE_DURATION;
                        xrWaitSwapchainImage(sc.handle, &waitImg);

                        glBindFramebuffer(GL_FRAMEBUFFER, sc.fbos[imgIdx]);
                        glViewport(0, 0, sc.width, sc.height);

                        const auto& v = views_[i];
                        dsw::Vec3 eyePos{v.pose.position.x, v.pose.position.y, v.pose.position.z};
                        dsw::Quat eyeRot{v.pose.orientation.x, v.pose.orientation.y,
                                         v.pose.orientation.z, v.pose.orientation.w};
                        dsw::Quat stableEyeRot = dsw::quatMultiply(dsw::quatFromAxisY(-yawDriftRad_), eyeRot);
                        dsw::Mat4 viewMat = dsw::mat4InverseRigid(eyePos, stableEyeRot);
                        dsw::Mat4 projMat = dsw::mat4ProjectionFromFov(
                            v.fov.angleLeft, v.fov.angleRight,
                            v.fov.angleUp, v.fov.angleDown,
                            0.05f, 50.0f
                        );

                        renderer_.renderEye(viewMat, projMat, panels, timeSec);
                        glBindFramebuffer(GL_FRAMEBUFFER, 0);

                        XrSwapchainImageReleaseInfo relInfo{XR_TYPE_SWAPCHAIN_IMAGE_RELEASE_INFO};
                        xrReleaseSwapchainImage(sc.handle, &relInfo);

                        projViews[i].pose = v.pose;
                        projViews[i].fov = v.fov;
                        projViews[i].subImage.swapchain = sc.handle;
                        projViews[i].subImage.imageRect.offset = {0, 0};
                        projViews[i].subImage.imageRect.extent = {sc.width, sc.height};
                        projViews[i].subImage.imageArrayIndex = 0;
                    }

                    projLayer.space = localSpace_;
                    projLayer.layerFlags = XR_COMPOSITION_LAYER_BLEND_TEXTURE_SOURCE_ALPHA_BIT;
                    projLayer.viewCount = static_cast<uint32_t>(projViews.size());
                    projLayer.views = projViews.data();
                    layers.push_back(reinterpret_cast<XrCompositionLayerBaseHeader*>(&projLayer));
                }
            }

            XrFrameEndInfo endInfo{XR_TYPE_FRAME_END_INFO};
            endInfo.displayTime = frameState.predictedDisplayTime;
            endInfo.environmentBlendMode = blendMode_;
            endInfo.layerCount = static_cast<uint32_t>(layers.size());
            endInfo.layers = layers.empty() ? nullptr : layers.data();
            xrEndFrame(session_, &endInfo);
        }

        shutdownOpenXR();
        vm_->DetachCurrentThread();
        LOGI("OpenXR loop exited cleanly.");
    }

    /// 200Hz native NDK Qualcomm Hexagon DSP (`ASENSOR_TYPE_GAME_ROTATION_VECTOR`) reader.
    /// Provides factory + online gyro-bias-calibrated world-Z yaw (`0.000 deg` drift measured
    /// on INMO Future hardware) to cancel InmoXR's uncalibrated ESKF drift when monocular VIO
    /// is unlocked indoors or while looking up at low-texture ceilings.
    void qtiSensorLoop() {
        ASensorManager* sm = ASensorManager_getInstanceForPackage("dev.dsworkspace.spatial");
        if (!sm) {
            LOGW("ASensorManager unavailable; QTI yaw stabilizer disabled");
            return;
        }
        const ASensor* gameRV = ASensorManager_getDefaultSensor(sm, ASENSOR_TYPE_GAME_ROTATION_VECTOR);
        if (!gameRV) {
            LOGW("ASENSOR_TYPE_GAME_ROTATION_VECTOR unavailable");
            return;
        }
        ALooper* looper = ALooper_prepare(ALOOPER_PREPARE_ALLOW_NON_CALLBACKS);
        ASensorEventQueue* queue = ASensorManager_createEventQueue(sm, looper, 1, nullptr, nullptr);
        if (!queue) return;

        ASensorEventQueue_enableSensor(queue, gameRV);
        ASensorEventQueue_setEventRate(queue, gameRV, 5000); // 200Hz
        LOGI("QTI Hexagon DSP GameRotationVector yaw stabilizer started (200Hz)");

        ASensorEvent ev[32];
        while (running_.load()) {
            ALooper_pollOnce(20, nullptr, nullptr, nullptr);
            ssize_t n = 0;
            while ((n = ASensorEventQueue_getEvents(queue, ev, 32)) > 0) {
                for (ssize_t i = 0; i < n; ++i) {
                    if (ev[i].type == ASENSOR_TYPE_GAME_ROTATION_VECTOR) {
                        float qx = ev[i].data[0];
                        float qy = ev[i].data[1];
                        float qz = ev[i].data[2];
                        float qw = ev[i].data[3];
                        if (qw == 0.0f) {
                            float sq = 1.0f - (qx * qx + qy * qy + qz * qz);
                            qw = sq > 0.0f ? std::sqrt(sq) : 0.0f;
                        }
                        // Verified on INMO Future: -Z_body is optical forward, ENU +Z is world UP
                        dsw::Quat qtiQ{qx, qy, qz, qw};
                        {
                            std::lock_guard<std::mutex> qlk(qtiQuatMu_);
                            qtiQuat_ = qtiQ;
                        }
                        dsw::Vec3 fwdEnu = dsw::rotateByQuat(qtiQ, {0.0f, 0.0f, -1.0f});
                        float horiz = std::hypot(fwdEnu.x, fwdEnu.y);
                        if (horiz > 0.25f) {
                            qtiYawRad_.store(std::atan2(fwdEnu.y, fwdEnu.x));
                            qtiHorizOk_.store(true);
                            qtiValid_.store(true);
                        } else {
                            qtiHorizOk_.store(false);
                        }
                    }
                }
            }
        }

        ASensorEventQueue_disableSensor(queue, gameRV);
        ASensorManager_destroyEventQueue(sm, queue);
        LOGI("QTI yaw stabilizer stopped cleanly.");
    }

    // MARK: - Direct LAN Control & Video Stream Receiver (TCP 27300)

    static bool recvExact(int fd, uint8_t* dst, size_t len) {
        size_t got = 0;
        while (got < len) {
            ssize_t n = recv(fd, dst + got, len - got, 0);
            if (n <= 0) {
                if (n < 0 && errno == EINTR) continue;
                return false;
            }
            got += static_cast<size_t>(n);
        }
        return true;
    }

    static bool sendAll(int fd, const uint8_t* src, size_t len) {
        size_t sent = 0;
        while (sent < len) {
            ssize_t n = send(fd, src + sent, len - sent, MSG_NOSIGNAL);
            if (n <= 0) {
                if (n < 0 && errno == EINTR) continue;
                return false;
            }
            sent += static_cast<size_t>(n);
        }
        return true;
    }

    void netServerLoop() {
        JNIEnv* env = nullptr;
        if (vm_->AttachCurrentThread(&env, nullptr) != JNI_OK) {
            LOGE("AttachCurrentThread failed for netServerLoop");
            return;
        }

        int s = socket(AF_INET, SOCK_STREAM | SOCK_CLOEXEC, 0);
        if (s < 0) {
            vm_->DetachCurrentThread();
            return;
        }
        int one = 1;
        setsockopt(s, SOL_SOCKET, SO_REUSEADDR, &one, sizeof(one));

        sockaddr_in addr{};
        addr.sin_family = AF_INET;
        addr.sin_addr.s_addr = htonl(INADDR_ANY);
        addr.sin_port = htons(dsw::kSpatialPort);
        if (bind(s, reinterpret_cast<sockaddr*>(&addr), sizeof(addr)) < 0 || listen(s, 4) < 0) {
            LOGE("Spatial TCP listen(%u) failed: %s", dsw::kSpatialPort, strerror(errno));
            close(s);
            vm_->DetachCurrentThread();
            return;
        }
        listenFD_ = s;
        LOGI("Spatial Display Receiver listening on 0.0.0.0:%u", dsw::kSpatialPort);

        std::vector<uint8_t> payload;
        while (running_.load()) {
            pollfd pfd{s, POLLIN, 0};
            int prc = poll(&pfd, 1, 250);
            if (prc <= 0) continue;

            int cfd = accept4(s, nullptr, nullptr, SOCK_CLOEXEC);
            if (cfd < 0) continue;
            setsockopt(cfd, IPPROTO_TCP, TCP_NODELAY, &one, sizeof(one));
            int tos = 0xB8;
            setsockopt(cfd, IPPROTO_IP, IP_TOS, &tos, sizeof(tos));
            LOGI("Mac Spatial Display Hub connected!");

            uint8_t hdr[dsw::kSpatialHeaderSize];
            while (running_.load() && recvExact(cfd, hdr, sizeof(hdr))) {
                uint16_t magic = static_cast<uint16_t>(hdr[0] | (hdr[1] << 8));
                if (magic != dsw::kSpatialMagic) break;

                uint8_t type = hdr[2];
                uint8_t panelId = hdr[3];
                uint32_t flags = hdr[4] | (hdr[5] << 8) | (hdr[6] << 16) | (hdr[7] << 24);
                uint32_t payLen = hdr[8] | (hdr[9] << 8) | (hdr[10] << 16) | (hdr[11] << 24);
                uint32_t seq = hdr[12] | (hdr[13] << 8) | (hdr[14] << 16) | (hdr[15] << 24);
                if (payLen > dsw::kSpatialMaxPayload) break;

                payload.resize(payLen);
                if (payLen > 0 && !recvExact(cfd, payload.data(), payLen)) break;

                handleSpatialPacket(env, cfd, type, panelId, flags, seq, payload);
            }
            close(cfd);
            LOGI("Mac Spatial Display Hub disconnected.");
        }

        if (listenFD_ >= 0) {
            close(listenFD_);
            listenFD_ = -1;
        }
        vm_->DetachCurrentThread();
    }

    void handleSpatialPacket(
        JNIEnv* env,
        int cfd,
        uint8_t type,
        uint8_t panelId,
        uint32_t flags,
        uint32_t seq,
        const std::vector<uint8_t>& payload
    ) {
        HeadSnapshot head;
        {
            std::lock_guard<std::mutex> hlk(headMu_);
            head = headSnapshot_;
        }

        switch (type) {
            case dsw::MSG_PING: {
                // Reply with PONG carrying renderMode/layoutMode in flags + hoveredPanel + live head pose!
                uint8_t resp[dsw::kSpatialHeaderSize + 24] = {0};
                resp[0] = static_cast<uint8_t>(dsw::kSpatialMagic & 0xFF);
                resp[1] = static_cast<uint8_t>((dsw::kSpatialMagic >> 8) & 0xFF);
                resp[2] = dsw::MSG_PONG;
                resp[3] = static_cast<uint8_t>(head.hoveredPanel >= 0 ? head.hoveredPanel : 0xFF);
                uint32_t pongFlags = (static_cast<uint32_t>(renderMode_) & 0x1u)
                    | ((workspace_.layoutMode() == dsw::WorkspaceLayoutMode::FlatWall ? 1u : 0u) << 1);
                uint32_t respLen = 24;
                std::memcpy(&resp[4], &pongFlags, 4);
                std::memcpy(&resp[8], &respLen, 4);
                std::memcpy(&resp[12], &seq, 4);
                std::memcpy(&resp[16], &head.hoveredPanel, 4);
                std::memcpy(&resp[20], &head.pos.x, 4);
                std::memcpy(&resp[24], &head.pos.y, 4);
                std::memcpy(&resp[28], &head.pos.z, 4);
                std::memcpy(&resp[32], &head.yaw, 4);
                std::memcpy(&resp[36], &head.pitch, 4);
                sendAll(cfd, resp, sizeof(resp));
                break;
            }
            case dsw::MSG_PANEL_RECENTER:
                recenterRequested_.store(true);
                break;
            case dsw::MSG_PANEL_TRANSFORM:
                if (payload.size() >= 16) {
                    float dx = 0, dy = 0, dz = 0, scale = 1.0f;
                    std::memcpy(&dx, &payload[0], 4);
                    std::memcpy(&dy, &payload[4], 4);
                    std::memcpy(&dz, &payload[8], 4);
                    std::memcpy(&scale, &payload[12], 4);
                    LOGI("PANEL_TRANSFORM panel=%u dx=%.2f dy=%.2f dz=%.2f scale=%.2f",
                         panelId, dx, dy, dz, scale);
                    if (dx != 0.0f || dy != 0.0f) workspace_.movePanel(panelId, dx, dy, head.pos, true);
                    if (dz != 0.0f) workspace_.adjustPanelDepth(panelId, dz, head.pos);
                    if (scale > 0.1f && std::fabs(scale - 1.0f) > 1e-4f) workspace_.scalePanel(panelId, scale);
                }
                break;
            case dsw::MSG_PANEL_ROTATE:
                if (payload.size() >= 12) {
                    float dYaw = 0, dPitch = 0, dRoll = 0;
                    std::memcpy(&dYaw, &payload[0], 4);
                    std::memcpy(&dPitch, &payload[4], 4);
                    std::memcpy(&dRoll, &payload[8], 4);
                    bool resetAngles = (flags & 0x1u) != 0;
                    LOGI("PANEL_ROTATE panel=%u dYaw=%.1f dPitch=%.1f dRoll=%.1f reset=%d",
                         panelId, dYaw * 57.2958f, dPitch * 57.2958f, dRoll * 57.2958f, resetAngles ? 1 : 0);
                    workspace_.rotatePanel(panelId, dYaw, dPitch, dRoll, resetAngles, head.pos, head.yaw);
                }
                break;
            case dsw::MSG_WORKSPACE_LAYOUT: {
                LOGI("WORKSPACE_LAYOUT flags=%u headYaw=%.1f deg", flags, head.yaw * 57.2958f);
                if (flags == 0) {
                    workspace_.alignAllPanels(head.pos, head.yaw, dsw::WorkspaceLayoutMode::CurvedArc);
                } else if (flags == 1) {
                    workspace_.alignAllPanels(head.pos, head.yaw, dsw::WorkspaceLayoutMode::FlatWall);
                } else {
                    workspace_.alignAllPanelsCurrentMode(head.pos, head.yaw);
                }
                break;
            }
            case dsw::MSG_SET_RENDER_MODE: {
                int reqMode = (flags & 0x1u) ? 1 : 0;
                LOGI("SET_RENDER_MODE requested=%d current=%d", reqMode, renderMode_);
                if (reqMode != renderMode_ && env && activityGlobal_ && onRequestRenderModeMethod_) {
                    env->CallVoidMethod(activityGlobal_, onRequestRenderModeMethod_, static_cast<jint>(reqMode));
                }
                break;
            }
            case dsw::MSG_PANEL_STATE:
                if (payload.size() >= 8) {
                    bool vis = payload[0] != 0;
                    bool sel = payload[1] != 0;
                    float aspect = 16.0f / 9.0f;
                    std::memcpy(&aspect, &payload[4], 4);
                    workspace_.setPanelVisible(panelId, vis);
                    if (sel) workspace_.selectPanel(panelId);
                    if ((flags & 0x1u) != 0) {
                        workspace_.setPanelStreamState(panelId, false, aspect);
                    } else if (aspect > 0.4f && aspect < 4.0f) {
                        workspace_.setPanelAspect(panelId, aspect);
                    }
                }
                break;
            case dsw::MSG_PANEL_POINTER:
                if (payload.size() >= 8) {
                    float u = 0.5f, v = 0.5f;
                    std::memcpy(&u, &payload[0], 4);
                    std::memcpy(&v, &payload[4], 4);
                    workspace_.setPanelPointer(panelId, u, v);
                }
                break;
            case dsw::MSG_VIDEO_CONFIG:
                if (payload.size() >= 4 && env && activityGlobal_ && onVideoConfigMethod_) {
                    uint16_t w = static_cast<uint16_t>(payload[0] | (payload[1] << 8));
                    uint16_t h = static_cast<uint16_t>(payload[2] | (payload[3] << 8));
                    workspace_.setPanelVideoSize(panelId, static_cast<int>(w), static_cast<int>(h));
                    int csdLen = static_cast<int>(payload.size() - 4);
                    jbyteArray arr = env->NewByteArray(csdLen);
                    if (csdLen > 0) {
                        env->SetByteArrayRegion(arr, 0, csdLen, reinterpret_cast<const jbyte*>(&payload[4]));
                    }
                    env->CallVoidMethod(
                        activityGlobal_, onVideoConfigMethod_,
                        static_cast<jint>(panelId), static_cast<jint>(flags),
                        static_cast<jint>(w), static_cast<jint>(h), arr
                    );
                    env->DeleteLocalRef(arr);
                }
                break;
            case dsw::MSG_VIDEO_FRAME:
                if (!payload.empty() && env && activityGlobal_ && onVideoFrameMethod_) {
                    jbyteArray arr = env->NewByteArray(static_cast<jsize>(payload.size()));
                    env->SetByteArrayRegion(arr, 0, static_cast<jsize>(payload.size()),
                                            reinterpret_cast<const jbyte*>(payload.data()));
                    env->CallVoidMethod(
                        activityGlobal_, onVideoFrameMethod_,
                        static_cast<jint>(panelId), static_cast<jint>(flags), arr
                    );
                    env->DeleteLocalRef(arr);
                }
                break;
            default:
                break;
        }
    }

    std::mutex lifeMu_;
    std::atomic<bool> running_{false};
    std::atomic<bool> recenterRequested_{true};
    std::thread renderThread_;
    std::thread netThread_;
    std::thread sensorThread_;
    int listenFD_ = -1;

    std::atomic<bool>  qtiValid_{false};
    std::atomic<bool>  qtiHorizOk_{false};
    std::atomic<float> qtiYawRad_{0.0f};
    std::mutex qtiQuatMu_;
    dsw::Quat  qtiQuat_{0.0f, 0.0f, 0.0f, 1.0f};
    dsw::Quat  stillAnchorQti_{0.0f, 0.0f, 0.0f, 1.0f};
    std::chrono::steady_clock::time_point lastMotionTime_{};
    bool  stillAnchorValid_ = false;
    bool  screenKeepOnActive_ = true;
    bool  yawAnchorValid_ = false;
    bool  vioPosLocked_ = false;
    float xrYawRef_ = 0.0f;
    float qtiYawRef_ = 0.0f;
    float yawDriftRad_ = 0.0f;

    JavaVM* vm_ = nullptr;
    jobject appContextGlobal_ = nullptr;
    jobject activityGlobal_ = nullptr;
    jclass activityClassGlobal_ = nullptr;
    jmethodID onAttachSurfaceTexMethod_ = nullptr;
    jmethodID onUpdateVideoTexMethod_ = nullptr;
    jmethodID onVideoConfigMethod_ = nullptr;
    jmethodID onVideoFrameMethod_ = nullptr;
    jmethodID onFocusedOnceMethod_ = nullptr;
    jmethodID onKeepScreenOnMethod_ = nullptr;
    jmethodID onRequestRenderModeMethod_ = nullptr;

    ANativeWindow* nativeWindow_ = nullptr;
    int renderMode_ = 0;

    EGLDisplay eglDisplay_ = EGL_NO_DISPLAY;
    EGLConfig  eglConfig_  = nullptr;
    EGLContext eglContext_ = EGL_NO_CONTEXT;
    EGLSurface eglSurface_ = EGL_NO_SURFACE;

    XrInstance instance_ = XR_NULL_HANDLE;
    XrSystemId systemId_ = XR_NULL_SYSTEM_ID;
    XrSession session_ = XR_NULL_HANDLE;
    XrSpace localSpace_ = XR_NULL_HANDLE;
    XrSpace viewSpace_ = XR_NULL_HANDLE;
    XrViewConfigurationType viewConfigType_ = XR_VIEW_CONFIGURATION_TYPE_PRIMARY_STEREO;
    XrEnvironmentBlendMode blendMode_ = XR_ENVIRONMENT_BLEND_MODE_ADDITIVE;
    XrSessionState sessionState_ = XR_SESSION_STATE_UNKNOWN;
    bool sessionRunning_ = false;
    bool focusedNotified_ = false;
    bool fovLogged_ = false;
    PFN_xrGetTrackingModeINMO pfnGetTrackingMode_ = nullptr;

    std::vector<XrViewConfigurationView> configViews_;
    std::vector<XrView> views_;
    std::vector<SwapchainTarget> swapchains_;

    dsw::GLRenderer renderer_;
    dsw::SpatialWorkspace workspace_;
    std::mutex headMu_;
    HeadSnapshot headSnapshot_;
};

static OpenXREngine g_engine;

} // namespace

extern "C" JNIEXPORT void JNICALL
Java_dev_dsworkspace_spatial_SpatialActivity_nativeStart(
    JNIEnv* env, jobject thiz, jobject appCtx, jobject surface, jint renderMode
) {
    JavaVM* vm = nullptr;
    env->GetJavaVM(&vm);
    g_engine.start(vm, thiz, appCtx, surface, renderMode);
}

extern "C" JNIEXPORT void JNICALL
Java_dev_dsworkspace_spatial_SpatialActivity_nativeStop(JNIEnv*, jobject) {
    g_engine.stop();
}

extern "C" JNIEXPORT void JNICALL
Java_dev_dsworkspace_spatial_SpatialActivity_nativeRecenter(JNIEnv*, jobject) {
    g_engine.requestRecenter();
}

extern "C" JNIEXPORT void JNICALL
Java_dev_dsworkspace_spatial_SpatialActivity_nativeNotifyVideoReady(
    JNIEnv*, jobject, jint panelId, jfloat aspectRatio
) {
    g_engine.notifyVideoFrameReady(panelId, aspectRatio);
}
