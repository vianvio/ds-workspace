#include "gl_renderer.h"

#include <GLES2/gl2ext.h>
#include <android/log.h>
#include <cmath>

#define LOG_TAG "DSW_GL"
#define LOGI(...) __android_log_print(ANDROID_LOG_INFO, LOG_TAG, __VA_ARGS__)
#define LOGE(...) __android_log_print(ANDROID_LOG_ERROR, LOG_TAG, __VA_ARGS__)

namespace dsw {

namespace {

// Unit quad centered at origin [-0.5..+0.5] with UV [0..1] (top-left = 0,0)
static const float kQuadVerts[] = {
    // x,     y,     z,     u,    v
    -0.5f, -0.5f, 0.0f,  0.0f, 1.0f,
     0.5f, -0.5f, 0.0f,  1.0f, 1.0f,
    -0.5f,  0.5f, 0.0f,  0.0f, 0.0f,
     0.5f,  0.5f, 0.0f,  1.0f, 0.0f,
};

static const char* kPanelVS = R"(#version 300 es
layout(location = 0) in vec3 aPos;
layout(location = 1) in vec2 aUV;
uniform mat4 uMVP;
out vec2 vUV;
void main() {
    vUV = aUV;
    gl_Position = uMVP * vec4(aPos, 1.0);
}
)";

// Procedural standby/6DoF calibration panel optimized for additive AR waveguides
// (pure black = transparent glass; crisp luminous grid + corner brackets + gaze reticle).
static const char* kStandbyFS = R"(#version 300 es
precision highp float;
in vec2 vUV;
uniform vec3 uAccent;
uniform float uAspect;
uniform float uTime;
uniform vec2 uPointer;
uniform vec3 uState; // x = hovered (0/1), y = selected (0/1), z = panelId
out vec4 fragColor;

float roundedBoxSDF(vec2 p, vec2 b, float r) {
    vec2 q = abs(p) - b + vec2(r);
    return min(max(q.x, q.y), 0.0) + length(max(q, 0.0)) - r;
}

void main() {
    vec2 centered = (vUV - 0.5) * vec2(uAspect, 1.0);
    vec2 halfExt = vec2(uAspect * 0.5, 0.5);
    float radius = 0.045;
    float d = roundedBoxSDF(centered, halfExt, radius);
    if (d > 0.0) discard;

    float hovered = uState.x;
    float selected = uState.y;

    // Luminous translucent glass tint (clearly visible through optical waveguides while staying see-through)
    vec3 col = uAccent * (0.14 + 0.08 * hovered + 0.06 * selected);

    // Fine spatial grid lines (makes 6DoF zero-drift head-locking immediately obvious!)
    vec2 gridUV = vUV * vec2(12.0, 7.0);
    vec2 gf = abs(fract(gridUV - 0.5) - 0.5) / fwidth(gridUV);
    float gridLine = 1.0 - min(min(gf.x, gf.y), 1.0);
    col += uAccent * gridLine * 0.28;

    // Top status bar stripe
    if (vUV.y < 0.065) {
        col += uAccent * (0.34 + 0.16 * selected);
    }

    // Center crosshair diamond to verify parallax/6DoF depth stability
    vec2 cp = centered;
    float crossH = smoothstep(0.010, 0.002, abs(cp.y)) * smoothstep(0.09, 0.07, abs(cp.x));
    float crossV = smoothstep(0.010, 0.002, abs(cp.x)) * smoothstep(0.09, 0.07, abs(cp.y));
    float ring = smoothstep(0.012, 0.003, abs(length(cp) - 0.15));
    col += uAccent * (max(crossH, crossV) * 0.85 + ring * 0.65);

    // Panel ID pips at top-left (1..4 bright dots so you know which screen slot is which)
    int count = int(uState.z) + 1;
    for (int i = 0; i < 4; ++i) {
        if (i < count) {
            vec2 pipPos = vec2(0.045 + float(i) * 0.032, 0.033);
            vec2 dp = (vUV - pipPos) * vec2(uAspect, 1.0);
            float pip = smoothstep(0.016, 0.009, length(dp));
            col += vec3(1.0) * pip * 0.9;
        }
    }

    // Crisp glowing outer bezel
    float borderThick = (selected > 0.5 || hovered > 0.5) ? 0.015 : 0.009;
    float border = smoothstep(-borderThick, -0.002, d);
    float pulse = 0.85 + 0.15 * sin(uTime * 3.0);
    col += uAccent * border * (selected > 0.5 ? 1.15 * pulse : (hovered > 0.5 ? 0.95 : 0.55));

    // Crisp gaze / Mac pointer reticle
    if (hovered > 0.5 || selected > 0.5) {
        vec2 dp = (vUV - uPointer) * vec2(uAspect, 1.0);
        float dist = length(dp);
        float dotCore = smoothstep(0.014, 0.006, dist);
        float dotRing = smoothstep(0.005, 0.001, abs(dist - 0.022));
        col += vec3(1.0, 1.0, 1.0) * (dotCore * 0.95 + dotRing * 0.75);
    }

    fragColor = vec4(clamp(col, 0.0, 1.0), 1.0);
}
)";

// Zero-copy MediaCodec SurfaceTexture external OES shader for live Mac Virtual Displays & RustDesk windows!
static const char* kVideoFS = R"(#version 300 es
#extension GL_OES_EGL_image_external_essl3 : require
precision highp float;
in vec2 vUV;
uniform samplerExternalOES uVideoTex;
uniform vec3 uAccent;
uniform float uAspect;
uniform vec2 uPointer;
uniform vec3 uState; // x = hovered, y = selected, z = showPointer
out vec4 fragColor;

float roundedBoxSDF(vec2 p, vec2 b, float r) {
    vec2 q = abs(p) - b + vec2(r);
    return min(max(q.x, q.y), 0.0) + length(max(q, 0.0)) - r;
}

void main() {
    vec2 centered = (vUV - 0.5) * vec2(uAspect, 1.0);
    vec2 halfExt = vec2(uAspect * 0.5, 0.5);
    float d = roundedBoxSDF(centered, halfExt, 0.025);
    if (d > 0.0) discard;

    // Android SurfaceTexture OES textures use bottom-up V (v=1 is top of video frame),
    // while our quad vUV uses top-down V (v=0 is top edge). Flip V here for upright screens!
    vec3 videoCol = texture(uVideoTex, vec2(vUV.x, 1.0 - vUV.y)).rgb;

    // Subtle glowing focus frame along the edge
    float hovered = uState.x;
    float selected = uState.y;
    float borderThick = (selected > 0.5 || hovered > 0.5) ? 0.011 : 0.005;
    float border = smoothstep(-borderThick, -0.001, d);
    vec3 col = mix(videoCol, uAccent, border * (selected > 0.5 ? 0.90 : 0.45));

    // Optional crisp pointer overlay
    if (uState.z > 0.5) {
        vec2 dp = (vUV - uPointer) * vec2(uAspect, 1.0);
        float dist = length(dp);
        float dotCore = smoothstep(0.010, 0.004, dist);
        float dotRing = smoothstep(0.004, 0.001, abs(dist - 0.015));
        col = mix(col, vec3(1.0), clamp(dotCore + dotRing * 0.7, 0.0, 1.0));
    }

    fragColor = vec4(col, 1.0);
}
)";

} // namespace

GLuint GLRenderer::compileShader(GLenum type, const char* src) {
    GLuint s = glCreateShader(type);
    glShaderSource(s, 1, &src, nullptr);
    glCompileShader(s);
    GLint ok = 0;
    glGetShaderiv(s, GL_COMPILE_STATUS, &ok);
    if (!ok) {
        char log[512];
        glGetShaderInfoLog(s, sizeof(log), nullptr, log);
        LOGE("Shader compile failed: %s", log);
        glDeleteShader(s);
        return 0;
    }
    return s;
}

GLuint GLRenderer::linkProgram(const char* vsSrc, const char* fsSrc) {
    GLuint vs = compileShader(GL_VERTEX_SHADER, vsSrc);
    GLuint fs = compileShader(GL_FRAGMENT_SHADER, fsSrc);
    if (!vs || !fs) {
        if (vs) glDeleteShader(vs);
        if (fs) glDeleteShader(fs);
        return 0;
    }
    GLuint prog = glCreateProgram();
    glAttachShader(prog, vs);
    glAttachShader(prog, fs);
    glLinkProgram(prog);
    glDeleteShader(vs);
    glDeleteShader(fs);

    GLint ok = 0;
    glGetProgramiv(prog, GL_LINK_STATUS, &ok);
    if (!ok) {
        char log[512];
        glGetProgramInfoLog(prog, sizeof(log), nullptr, log);
        LOGE("Program link failed: %s", log);
        glDeleteProgram(prog);
        return 0;
    }
    return prog;
}

bool GLRenderer::init() {
    standbyProg_ = linkProgram(kPanelVS, kStandbyFS);
    videoProg_ = linkProgram(kPanelVS, kVideoFS);
    if (!standbyProg_) {
        LOGE("Failed to build standby shader program");
        return false;
    }
    if (!videoProg_) {
        LOGI("Video OES shader unavailable; standby panels still active");
    }

    uStandbyMVP_     = glGetUniformLocation(standbyProg_, "uMVP");
    uStandbyAccent_  = glGetUniformLocation(standbyProg_, "uAccent");
    uStandbyAspect_  = glGetUniformLocation(standbyProg_, "uAspect");
    uStandbyTime_    = glGetUniformLocation(standbyProg_, "uTime");
    uStandbyPointer_ = glGetUniformLocation(standbyProg_, "uPointer");
    uStandbyState_   = glGetUniformLocation(standbyProg_, "uState");

    if (videoProg_) {
        uVideoMVP_     = glGetUniformLocation(videoProg_, "uMVP");
        uVideoTex_     = glGetUniformLocation(videoProg_, "uVideoTex");
        uVideoAccent_  = glGetUniformLocation(videoProg_, "uAccent");
        uVideoAspect_  = glGetUniformLocation(videoProg_, "uAspect");
        uVideoPointer_ = glGetUniformLocation(videoProg_, "uPointer");
        uVideoState_   = glGetUniformLocation(videoProg_, "uState");
    }

    glGenVertexArrays(1, &vao_);
    glGenBuffers(1, &vbo_);
    glBindVertexArray(vao_);
    glBindBuffer(GL_ARRAY_BUFFER, vbo_);
    glBufferData(GL_ARRAY_BUFFER, sizeof(kQuadVerts), kQuadVerts, GL_STATIC_DRAW);
    glEnableVertexAttribArray(0);
    glVertexAttribPointer(0, 3, GL_FLOAT, GL_FALSE, 5 * sizeof(float), (void*)0);
    glEnableVertexAttribArray(1);
    glVertexAttribPointer(1, 2, GL_FLOAT, GL_FALSE, 5 * sizeof(float), (void*)(3 * sizeof(float)));
    glBindVertexArray(0);
    return true;
}

void GLRenderer::shutdown() {
    if (vbo_) { glDeleteBuffers(1, &vbo_); vbo_ = 0; }
    if (vao_) { glDeleteVertexArrays(1, &vao_); vao_ = 0; }
    if (standbyProg_) { glDeleteProgram(standbyProg_); standbyProg_ = 0; }
    if (videoProg_) { glDeleteProgram(videoProg_); videoProg_ = 0; }
}

GLuint GLRenderer::createExternalVideoTexture() {
    GLuint tex = 0;
    glGenTextures(1, &tex);
    glBindTexture(GL_TEXTURE_EXTERNAL_OES, tex);
    glTexParameteri(GL_TEXTURE_EXTERNAL_OES, GL_TEXTURE_MIN_FILTER, GL_LINEAR);
    glTexParameteri(GL_TEXTURE_EXTERNAL_OES, GL_TEXTURE_MAG_FILTER, GL_LINEAR);
    glTexParameteri(GL_TEXTURE_EXTERNAL_OES, GL_TEXTURE_WRAP_S, GL_CLAMP_TO_EDGE);
    glTexParameteri(GL_TEXTURE_EXTERNAL_OES, GL_TEXTURE_WRAP_T, GL_CLAMP_TO_EDGE);
    glBindTexture(GL_TEXTURE_EXTERNAL_OES, 0);
    return tex;
}

void GLRenderer::renderEye(
    const Mat4& viewMatrix,
    const Mat4& projMatrix,
    const std::array<SpatialPanel, kMaxSpatialPanels>& panels,
    float timeSec
) {
    // Pure transparent black for additive AR optics (INMO Future waveguides)
    glClearColor(0.0f, 0.0f, 0.0f, 0.0f);
    glClear(GL_COLOR_BUFFER_BIT | GL_DEPTH_BUFFER_BIT);
    glEnable(GL_DEPTH_TEST);
    glDepthFunc(GL_LEQUAL);
    glDisable(GL_CULL_FACE);

    Mat4 vp = mat4Multiply(projMatrix, viewMatrix);
    glBindVertexArray(vao_);

    for (const auto& p : panels) {
        if (!p.visible) continue;
        Mat4 mvp = mat4Multiply(vp, p.modelMatrix());

        if (p.hasVideoStream && p.videoFrameReady && p.oesTexId != 0 && videoProg_ != 0) {
            glUseProgram(videoProg_);
            glUniformMatrix4fv(uVideoMVP_, 1, GL_FALSE, mvp.m);
            glUniform3f(uVideoAccent_, p.accentR, p.accentG, p.accentB);
            glUniform1f(uVideoAspect_, p.aspectRatio);
            glUniform2f(uVideoPointer_, p.pointerU, p.pointerV);
            glUniform3f(uVideoState_, p.hovered ? 1.0f : 0.0f, p.selected ? 1.0f : 0.0f, p.hovered ? 1.0f : 0.0f);
            glActiveTexture(GL_TEXTURE0);
            glBindTexture(GL_TEXTURE_EXTERNAL_OES, p.oesTexId);
            glUniform1i(uVideoTex_, 0);
            glDrawArrays(GL_TRIANGLE_STRIP, 0, 4);
            glBindTexture(GL_TEXTURE_EXTERNAL_OES, 0);
        } else {
            glUseProgram(standbyProg_);
            glUniformMatrix4fv(uStandbyMVP_, 1, GL_FALSE, mvp.m);
            glUniform3f(uStandbyAccent_, p.accentR, p.accentG, p.accentB);
            glUniform1f(uStandbyAspect_, p.aspectRatio);
            glUniform1f(uStandbyTime_, timeSec);
            glUniform2f(uStandbyPointer_, p.pointerU, p.pointerV);
            glUniform3f(uStandbyState_, p.hovered ? 1.0f : 0.0f, p.selected ? 1.0f : 0.0f, static_cast<float>(p.id));
            glDrawArrays(GL_TRIANGLE_STRIP, 0, 4);
        }
    }

    glBindVertexArray(0);
    glUseProgram(0);
}

} // namespace dsw
