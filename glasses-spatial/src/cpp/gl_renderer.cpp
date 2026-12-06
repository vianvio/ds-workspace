#include "gl_renderer.h"

#include <GLES2/gl2ext.h>
#include <android/log.h>
#include <cmath>
#include <vector>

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
// Uses 4-tap rotated-grid supersampling (eliminates 1px font dropout/aliasing on OES textures without mipmaps)
// + bounded Contrast-Adaptive Sharpening (CAS) for razor-sharp 1080p text on optical waveguides.
static const char* kVideoFS = R"(#version 300 es
#extension GL_OES_EGL_image_external_essl3 : require
precision highp float;
in vec2 vUV;
uniform samplerExternalOES uVideoTex;
uniform vec3 uAccent;
uniform float uAspect;
uniform vec2 uPointer;
uniform vec3 uState;       // x = hovered, y = selected, z = showPointer
uniform vec2 uTexelSize;   // (1.0 / videoWidth, 1.0 / videoHeight)
out vec4 fragColor;

float roundedBoxSDF(vec2 p, vec2 b, float r) {
    vec2 q = abs(p) - b + vec2(r);
    return min(max(q.x, q.y), 0.0) + length(max(q, 0.0)) - r;
}

vec3 sampleSharpVideo(vec2 uv) {
    vec2 du = dFdx(uv);
    vec2 dv = dFdy(uv);
    float footprintTexels = max(length(du / uTexelSize), length(dv / uTexelSize));

    // When downsampling (>1.15 source texels per display pixel), 4-tap rotated-grid SSAA
    // eliminates fine font shimmer & missing vertical strokes on mipmap-less OES textures.
    vec3 center;
    if (footprintTexels > 1.15) {
        vec2 o1 =  0.375 * du + 0.125 * dv;
        vec2 o2 = -0.125 * du + 0.375 * dv;
        center = 0.25 * (
            texture(uVideoTex, uv + o1).rgb +
            texture(uVideoTex, uv - o1).rgb +
            texture(uVideoTex, uv + o2).rgb +
            texture(uVideoTex, uv - o2).rgb
        );
    } else {
        center = texture(uVideoTex, uv).rgb;
    }

    // Bounded Contrast-Adaptive Sharpening (CAS): restores crisp sub-pixel font stems
    // while strictly clamping within local neighborhood [min, max] to prevent halo ringing.
    vec2 stepUV = max(uTexelSize, 0.5 * (abs(du) + abs(dv)));
    vec3 n = texture(uVideoTex, uv + vec2(0.0, -stepUV.y)).rgb;
    vec3 s = texture(uVideoTex, uv + vec2(0.0,  stepUV.y)).rgb;
    vec3 e = texture(uVideoTex, uv + vec2( stepUV.x, 0.0)).rgb;
    vec3 w = texture(uVideoTex, uv + vec2(-stepUV.x, 0.0)).rgb;

    vec3 mn = min(center, min(min(n, s), min(e, w)));
    vec3 mx = max(center, max(max(n, s), max(e, w)));
    vec3 avg = 0.25 * (n + s + e + w);
    float sharpenStrength = 0.38;
    vec3 sharpened = center + (center - avg) * sharpenStrength;
    return clamp(sharpened, mn, mx);
}

void main() {
    vec2 centered = (vUV - 0.5) * vec2(uAspect, 1.0);
    vec2 halfExt = vec2(uAspect * 0.5, 0.5);
    float d = roundedBoxSDF(centered, halfExt, 0.018);
    if (d > 0.0) discard;

    vec3 videoCol = sampleSharpVideo(vUV);

    // Subtle crisp focus bezel
    float hovered = uState.x;
    float selected = uState.y;
    float borderThick = (selected > 0.5 || hovered > 0.5) ? 0.008 : 0.004;
    float border = smoothstep(-borderThick, -0.001, d);
    vec3 col = mix(videoCol, uAccent, border * (selected > 0.5 ? 0.85 : 0.40));

    // Optional crisp pointer overlay
    if (uState.z > 0.5) {
        vec2 dp = (vUV - uPointer) * vec2(uAspect, 1.0);
        float dist = length(dp);
        float dotCore = smoothstep(0.009, 0.003, dist);
        float dotRing = smoothstep(0.004, 0.001, abs(dist - 0.014));
        col = mix(col, vec3(1.0), clamp(dotCore + dotRing * 0.7, 0.0, 1.0));
    }

    fragColor = vec4(col, 1.0);
}
)";

// Meta Quest 3 / Vision Pro style additive Spatial Window Chrome:
// Renders outside the video bezel (0 interference with text sharpness!) around the currently
// gazed or carried panel:
//  - Floating Bottom Grab Pill (hover = cyan glow, active walk-carry = pulsing emerald-cyan)
//  - 4 Corner Curved L-Brackets (hover = bright amber-gold resize highlight)
//  - Side / Top Border Resize Edge Bar (hover = bright amber-gold highlight)
static const char* kChromeVS = R"(#version 300 es
layout(location = 0) in vec3 aPos;
layout(location = 1) in vec2 aUV;
uniform mat4 uMVP;
out vec2 vPanelUV;
void main() {
    // Expanded quad spans u in [-0.08, 1.08], v in [-0.08, 1.18]
    vPanelUV = vec2(-0.08 + aUV.x * 1.16, -0.08 + aUV.y * 1.26);
    gl_Position = uMVP * vec4(aPos, 1.0);
}
)";

static const char* kChromeFS = R"(#version 300 es
precision highp float;
in vec2 vPanelUV;
uniform vec4 uParams; // (aspect, hotZone, carried, timeSec)
uniform vec3 uAccent;
out vec4 fragColor;

float sdCapsule(vec2 p, vec2 a, vec2 b, float r) {
    vec2 pa = p - a, ba = b - a;
    float h = clamp(dot(pa, ba) / max(dot(ba, ba), 1e-6), 0.0, 1.0);
    return length(pa - ba * h) - r;
}

float sdRoundedBox(vec2 p, vec2 b, float r) {
    vec2 q = abs(p) - b + vec2(r);
    return min(max(q.x, q.y), 0.0) + length(max(q, 0.0)) - r;
}

void main() {
    float aspect  = max(0.5, uParams.x);
    float zone    = uParams.y;
    float carried = uParams.z;
    float t       = uParams.w;

    // Aspect-normalized panel coordinates: center = (0,0), panel box = [-halfW..+halfW] x [-0.5..+0.5]
    // Note: +Y is DOWN here (matching vPanelUV.y: 0=top, 1=bottom, 1.07=below bottom edge).
    float halfW = 0.5 * aspect;
    float halfH = 0.5;
    vec2 p = (vPanelUV - vec2(0.5, 0.5)) * vec2(aspect, 1.0);

    vec3 col = vec3(0.0);

    // 1. Quest 3 Floating Bottom Grab Pill (centered at y = +0.568, just below bottom bezel)
    {
        bool bottomHot = (zone > 0.5 && zone < 1.5);
        bool isCarry   = (carried > 0.5);
        float pillHalfLen = isCarry ? (0.19 * aspect) : (bottomHot ? (0.175 * aspect) : (0.135 * aspect));
        float pillRad     = isCarry ? 0.017 : (bottomHot ? 0.015 : 0.010);
        vec2 pillCenter   = vec2(0.0, halfH + 0.068);
        float dPill = sdCapsule(p - pillCenter, vec2(-pillHalfLen, 0.0), vec2(pillHalfLen, 0.0), pillRad);
        float fill = smoothstep(0.005, -0.002, dPill);
        float glow = exp(-max(dPill, 0.0) * 55.0) * (isCarry ? 0.48 : (bottomHot ? 0.38 : 0.10));

        vec3 pillCol = vec3(0.80, 0.90, 0.98) * 0.62;
        if (isCarry) {
            float pulse = 0.90 + 0.12 * sin(t * 7.0);
            pillCol = vec3(0.18, 1.00, 0.72) * pulse;
        } else if (bottomHot) {
            pillCol = vec3(0.32, 0.96, 1.00) * 1.00;
        }
        col += pillCol * (fill + glow);
    }

    // 2. Four Corner Curved L-Brackets hugging slightly outside the window bezel
    {
        vec2 outerExt = vec2(halfW + 0.026, halfH + 0.026);
        float dBox = sdRoundedBox(p, outerExt, 0.052);
        // Which quadrant does this fragment belong to?
        // TL: x<0, y<0 (zone 2) | TR: x>0, y<0 (zone 3) | BL: x<0, y>0 (zone 4) | BR: x>0, y>0 (zone 5)
        float qZone = (p.y < 0.0) ? (p.x < 0.0 ? 2.0 : 3.0) : (p.x < 0.0 ? 4.0 : 5.0);
        bool cornerHot = (abs(zone - qZone) < 0.35);

        float armLen = cornerHot ? 0.155 : 0.115;
        float thick  = cornerHot ? 0.014 : 0.009;
        // Keep only the L-bracket arc near each corner
        float inCornerX = step(outerExt.x - armLen, abs(p.x));
        float inCornerY = step(outerExt.y - armLen, abs(p.y));
        // Exclude pixels deep inside the video quad itself so video text stays 100% clean
        float outsideVideo = step(0.004, sdRoundedBox(p, vec2(halfW, halfH), 0.022));
        float bracketMask = inCornerX * inCornerY * outsideVideo;

        if (bracketMask > 0.5) {
            float stroke = smoothstep(thick, 0.0015, abs(dBox));
            float glow   = exp(-abs(dBox) * 58.0) * (cornerHot ? 0.45 : 0.12);
            vec3 cCol = cornerHot ? vec3(1.00, 0.80, 0.22) : vec3(0.80, 0.90, 0.98) * 0.52;
            col += cCol * (stroke + glow);
        }
    }

    // 3. Active Side / Top Border Resize Highlight (zones 6=Left, 7=Right, 8=Top)
    if (zone > 5.5 && zone < 8.5) {
        float dEdge = 10.0;
        if (zone < 6.5) {
            // Left border
            dEdge = sdCapsule(p, vec2(-halfW - 0.020, -0.26), vec2(-halfW - 0.020, 0.26), 0.011);
        } else if (zone < 7.5) {
            // Right border
            dEdge = sdCapsule(p, vec2(halfW + 0.020, -0.26), vec2(halfW + 0.020, 0.26), 0.011);
        } else {
            // Top border
            dEdge = sdCapsule(p, vec2(-0.24 * aspect, -halfH - 0.020), vec2(0.24 * aspect, -halfH - 0.020), 0.011);
        }
        float barFill = smoothstep(0.004, -0.001, dEdge);
        float barGlow = exp(-max(dEdge, 0.0) * 60.0) * 0.40;
        col += vec3(1.00, 0.80, 0.22) * (barFill + barGlow);
    }

    if (max(col.r, max(col.g, col.b)) < 0.005) discard;
    fragColor = vec4(clamp(col, 0.0, 1.0), 1.0);
}
)";

const char* kHandVS = R"(#version 300 es
precision highp float;
layout(location = 0) in vec3 aPos;
layout(location = 1) in vec2 aUV;
uniform vec4 uSpan; // (uMin, uMax, vMin, vMax)
out vec2 vScreenUV;
void main() {
    gl_Position = vec4(aPos.xy * 2.0, 0.0, 1.0);
    // Vision/OpenGL normalized Y: 0.0 = bottom of screen, 1.0 = top of screen
    vScreenUV = vec2(mix(uSpan.x, uSpan.y, aPos.x + 0.5), mix(uSpan.z, uSpan.w, aPos.y + 0.5));
}
)";

const char* kHandFS = R"(#version 300 es
precision highp float;
in vec2 vScreenUV;
uniform vec4 uMeta; // (count, gesture, progress, timeSec)
uniform vec4 uSpan; // (uMin, uMax, vMin, vMax)
uniform vec4 uH0;   // (u, v, pinch, fullAspect)
uniform vec4 uH1;   // (u, v, pinch, lockedFlag)
out vec4 fragColor;

float sdSegment(vec2 p, vec2 a, vec2 b) {
    vec2 pa = p - a, ba = b - a;
    float h = clamp(dot(pa, ba) / max(dot(ba, ba), 1e-6), 0.0, 1.0);
    return length(pa - ba * h);
}

vec3 drawHandRing(vec2 uv, vec3 h, float gesture, float progress, float aspect, float locked, float t) {
    vec2 d = (uv - h.xy) * vec2(aspect, 1.0);
    float dist = length(d);
    float pinch = clamp(h.z, 0.0, 1.0);

    // Compact, crisp Quest 3 cursor dot/ring so it never obscures text
    float radius = mix(0.024, 0.015, pinch);
    float thick  = mix(0.0032, 0.0046, pinch);

    // Palette:
    //  hover = crisp cyan | carry = emerald-cyan | resize/scale = amber-gold
    //  palm mode toggle = electric violet | dual-palm recenter = bright mint-green
    vec3 colHover  = vec3(0.22, 0.88, 1.00);
    vec3 colCarry  = vec3(0.16, 1.00, 0.68);
    vec3 colResize = vec3(1.00, 0.80, 0.22);
    vec3 colToggle = vec3(0.76, 0.48, 1.00);
    vec3 colRecen  = vec3(0.28, 1.00, 0.62);

    vec3 baseCol = mix(colHover, colCarry, pinch);
    float dim = 1.0;
    if (gesture > 2.5 && gesture < 3.5) {
        baseCol = colResize;
    } else if (gesture > 3.5 && gesture < 4.5) {
        baseCol = colToggle;
    } else if (gesture > 4.5 && gesture < 5.5) {
        baseCol = colRecen;
    } else if (locked > 0.5) {
        // In View-Lock reading mode, keep hand indicator whisper-quiet unless charging unlock!
        baseCol = vec3(0.45, 0.55, 0.68);
        dim = 0.24;
    }

    float ring = smoothstep(thick, 0.0010, abs(dist - radius));
    float halo = exp(-abs(dist - radius) * 68.0) * 0.28;
    float core = smoothstep(mix(0.0055, 0.0095, pinch), 0.0022, dist) * mix(0.75, 1.0, pinch);

    vec3 outCol = baseCol * (ring * 0.92 + halo + core) * dim;

    // Radial charging ring for Single-Palm Mode Switch (gesture 4) or Dual-Palm Recenter (gesture 5)
    if (gesture > 3.5 && gesture < 5.5 && progress > 0.01) {
        float arcR = 0.044;
        float arcMask = smoothstep(0.0052, 0.0014, abs(dist - arcR));
        float ang = atan(d.x, d.y); // 0 at 12 o'clock, clockwise positive
        if (ang < 0.0) ang += 6.2831853;
        float frac = ang / 6.2831853;
        float filled = step(frac, progress);
        vec3 arcCol = (gesture < 4.5) ? colToggle : colRecen;
        outCol += arcCol * arcMask * filled * (0.92 + 0.08 * sin(t * 10.0));
    }
    return outCol;
}

void main() {
    float count    = uMeta.x;
    float gesture  = uMeta.y;
    float progress = uMeta.z;
    float timeSec  = uMeta.w;
    float aspect   = uH0.w;
    float locked   = uH1.w;

    vec3 col = vec3(0.0);

    // Subtle top-center mode flash pill on lock/unlock feedback (gesture == 6)
    if (gesture > 5.5 && gesture < 6.5) {
        vec2 p = (vScreenUV - vec2(0.5, 0.91)) * vec2(aspect, 1.0);
        float dBar = sdSegment(p, vec2(-0.14, 0.0), vec2(0.14, 0.0)) - 0.012;
        float fill = smoothstep(0.004, -0.001, dBar);
        vec3 fCol = (locked > 0.5) ? vec3(1.00, 0.62, 0.18) : vec3(0.20, 0.96, 1.00);
        col += fCol * fill * 0.95;
    }

    if (count >= 0.5) {
        col += drawHandRing(vScreenUV, uH0.xyz, gesture, progress, aspect, locked, timeSec);
        if (count > 1.5) {
            float p1 = (gesture > 4.5 && gesture < 5.5) ? progress : 0.0;
            col += drawHandRing(vScreenUV, uH1.xyz, gesture, p1, aspect, locked, timeSec);
            // Glowing zoom tension bar between both hands during Two-Hand Pinch Scale
            if (gesture > 2.5 && gesture < 3.5) {
                vec2 p = vScreenUV * vec2(aspect, 1.0);
                vec2 a = uH0.xy * vec2(aspect, 1.0);
                vec2 b = uH1.xy * vec2(aspect, 1.0);
                float seg = sdSegment(p, a, b);
                float line = smoothstep(0.0040, 0.0010, seg) * 0.70;
                float glow = exp(-seg * 90.0) * 0.24;
                col += vec3(1.00, 0.82, 0.28) * (line + glow);
            }
        }
    }

    if (max(col.r, max(col.g, col.b)) < 0.004) discard;
    fragColor = vec4(clamp(col, 0.0, 1.0), 1.0);
}
)";

// 21-Joint AR Hand Skeleton Debug Visualizer (bones + glowing color-coded joint dots)
static const char* kSkelVS = R"(#version 300 es
precision highp float;
layout(location = 0) in vec2 aUV;
layout(location = 1) in vec3 aCol;
layout(location = 2) in float aSize;
uniform vec4 uSpan; // (uMin, uMax, vMin, vMax)
out vec3 vCol;
void main() {
    float nx = (aUV.x - uSpan.x) / max(1e-5, uSpan.y - uSpan.x) * 2.0 - 1.0;
    float ny = (aUV.y - uSpan.z) / max(1e-5, uSpan.w - uSpan.z) * 2.0 - 1.0;
    gl_Position = vec4(nx, ny, 0.0, 1.0);
    gl_PointSize = aSize;
    vCol = aCol;
}
)";

static const char* kSkelFS = R"(#version 300 es
precision highp float;
in vec3 vCol;
uniform int uMode; // 0 = bone line, 1 = circular joint dot
out vec4 fragColor;
void main() {
    if (uMode == 1) {
        vec2 c = gl_PointCoord - vec2(0.5);
        float d = length(c);
        if (d > 0.5) discard;
        float core = smoothstep(0.32, 0.14, d);
        float ring = smoothstep(0.50, 0.34, d) * 0.55;
        fragColor = vec4(clamp(vCol * (core + ring), 0.0, 1.0), 1.0);
    } else {
        fragColor = vec4(clamp(vCol, 0.0, 1.0), 1.0);
    }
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
    chromeProg_ = linkProgram(kChromeVS, kChromeFS);
    handProg_ = linkProgram(kHandVS, kHandFS);
    skelProg_ = linkProgram(kSkelVS, kSkelFS);
    if (!standbyProg_) {
        LOGE("Failed to build standby shader program");
        return false;
    }
    if (!videoProg_) {
        LOGI("Video OES shader unavailable; standby panels still active");
    }
    if (!chromeProg_) {
        LOGI("Spatial Chrome shader unavailable; continuing without Quest 3 handles");
    }
    if (!handProg_) {
        LOGI("Hand HUD shader unavailable; continuing without AR hand overlay");
    }

    uStandbyMVP_     = glGetUniformLocation(standbyProg_, "uMVP");
    uStandbyAccent_  = glGetUniformLocation(standbyProg_, "uAccent");
    uStandbyAspect_  = glGetUniformLocation(standbyProg_, "uAspect");
    uStandbyTime_    = glGetUniformLocation(standbyProg_, "uTime");
    uStandbyPointer_ = glGetUniformLocation(standbyProg_, "uPointer");
    uStandbyState_   = glGetUniformLocation(standbyProg_, "uState");

    if (videoProg_) {
        uVideoMVP_       = glGetUniformLocation(videoProg_, "uMVP");
        uVideoTex_       = glGetUniformLocation(videoProg_, "uVideoTex");
        uVideoAccent_    = glGetUniformLocation(videoProg_, "uAccent");
        uVideoAspect_    = glGetUniformLocation(videoProg_, "uAspect");
        uVideoPointer_   = glGetUniformLocation(videoProg_, "uPointer");
        uVideoState_     = glGetUniformLocation(videoProg_, "uState");
        uVideoTexelSize_ = glGetUniformLocation(videoProg_, "uTexelSize");
    }

    if (chromeProg_) {
        uChromeMVP_    = glGetUniformLocation(chromeProg_, "uMVP");
        uChromeParams_ = glGetUniformLocation(chromeProg_, "uParams");
        uChromeAccent_ = glGetUniformLocation(chromeProg_, "uAccent");
    }

    if (handProg_) {
        uHandMeta_ = glGetUniformLocation(handProg_, "uMeta");
        uHandSpan_ = glGetUniformLocation(handProg_, "uSpan");
        uHand0_    = glGetUniformLocation(handProg_, "uH0");
        uHand1_    = glGetUniformLocation(handProg_, "uH1");
    }

    if (skelProg_) {
        uSkelSpan_ = glGetUniformLocation(skelProg_, "uSpan");
        uSkelMode_ = glGetUniformLocation(skelProg_, "uMode");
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

    glGenVertexArrays(1, &skelVao_);
    glGenBuffers(1, &skelVbo_);
    glBindVertexArray(skelVao_);
    glBindBuffer(GL_ARRAY_BUFFER, skelVbo_);
    glBufferData(GL_ARRAY_BUFFER, 256 * 6 * sizeof(float), nullptr, GL_DYNAMIC_DRAW);
    glEnableVertexAttribArray(0);
    glVertexAttribPointer(0, 2, GL_FLOAT, GL_FALSE, 6 * sizeof(float), (void*)0);
    glEnableVertexAttribArray(1);
    glVertexAttribPointer(1, 3, GL_FLOAT, GL_FALSE, 6 * sizeof(float), (void*)(2 * sizeof(float)));
    glEnableVertexAttribArray(2);
    glVertexAttribPointer(2, 1, GL_FLOAT, GL_FALSE, 6 * sizeof(float), (void*)(5 * sizeof(float)));
    glBindVertexArray(0);
    return true;
}

void GLRenderer::shutdown() {
    if (vbo_) { glDeleteBuffers(1, &vbo_); vbo_ = 0; }
    if (vao_) { glDeleteVertexArrays(1, &vao_); vao_ = 0; }
    if (skelVbo_) { glDeleteBuffers(1, &skelVbo_); skelVbo_ = 0; }
    if (skelVao_) { glDeleteVertexArrays(1, &skelVao_); skelVao_ = 0; }
    if (standbyProg_) { glDeleteProgram(standbyProg_); standbyProg_ = 0; }
    if (videoProg_) { glDeleteProgram(videoProg_); videoProg_ = 0; }
    if (chromeProg_) { glDeleteProgram(chromeProg_); chromeProg_ = 0; }
    if (handProg_) { glDeleteProgram(handProg_); handProg_ = 0; }
    if (skelProg_) { glDeleteProgram(skelProg_); skelProg_ = 0; }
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
    float timeSec,
    bool showSpatialChrome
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
            glUniform2f(
                uVideoTexelSize_,
                1.0f / static_cast<float>(std::max(64, p.videoWidth)),
                1.0f / static_cast<float>(std::max(64, p.videoHeight))
            );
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

    // Second pass: Meta Quest 3 additive spatial chrome (Bottom Grab Pill + 4 Corner L-Brackets)
    // drawn cleanly outside the video border on the gazed / carried / hovered-handle panel!
    if (showSpatialChrome && chromeProg_ != 0) {
        glEnable(GL_BLEND);
        glBlendFunc(GL_ONE, GL_ONE);
        glDepthMask(GL_FALSE);
        glUseProgram(chromeProg_);
        for (const auto& p : panels) {
            if (!p.visible) continue;
            if (!p.hovered && !p.carried && p.hoveredHotZone == HOTZONE_NONE) continue;
            float h = p.heightMeters();
            Quat q = p.orientation();
            Vec3 upAxis = rotateByQuat(q, {0.0f, 1.0f, 0.0f});
            Vec3 normalAxis = rotateByQuat(q, {0.0f, 0.0f, 1.0f});
            // Offset chrome slightly in front (+2mm) & center-shifted -0.05*H for bottom grab pill margin
            Vec3 chromePos = p.position - upAxis * (0.05f * h) + normalAxis * 0.002f;
            Mat4 chromeModel = mat4FromTranslationRotationScale(
                chromePos, q, {p.widthMeters * 1.16f, h * 1.26f, 1.0f}
            );
            Mat4 chromeMVP = mat4Multiply(vp, chromeModel);
            glUniformMatrix4fv(uChromeMVP_, 1, GL_FALSE, chromeMVP.m);
            glUniform4f(
                uChromeParams_,
                p.aspectRatio,
                static_cast<float>(p.hoveredHotZone),
                p.carried ? 1.0f : 0.0f,
                timeSec
            );
            glUniform3f(uChromeAccent_, p.accentR, p.accentG, p.accentB);
            glDrawArrays(GL_TRIANGLE_STRIP, 0, 4);
        }
        glDepthMask(GL_TRUE);
        glDisable(GL_BLEND);
    }

    glBindVertexArray(0);
    glUseProgram(0);
}

void GLRenderer::renderHandOverlay(
    const HandOverlayData& ov,
    float uMin,
    float uMax,
    float vMin,
    float vMax,
    float fullAspect,
    float timeSec
) {
    if ((ov.count <= 0 && ov.gesture != 6) || handProg_ == 0 || vao_ == 0) return;

    glDisable(GL_DEPTH_TEST);
    glEnable(GL_BLEND);
    glBlendFunc(GL_ONE, GL_ONE); // Pure additive optical blending for waveguide clarity

    glUseProgram(handProg_);
    glUniform4f(uHandMeta_, static_cast<float>(ov.count), static_cast<float>(ov.gesture), ov.progress, timeSec);
    glUniform4f(uHandSpan_, uMin, uMax, vMin, vMax);
    glUniform4f(uHand0_, ov.h0U, ov.h0V, ov.h0Pinch, fullAspect);
    glUniform4f(uHand1_, ov.h1U, ov.h1V, ov.h1Pinch, ov.interactionLocked ? 1.0f : 0.0f);

    glBindVertexArray(vao_);
    glDrawArrays(GL_TRIANGLE_STRIP, 0, 4);
    glBindVertexArray(0);
    glUseProgram(0);

    glDisable(GL_BLEND);
    glEnable(GL_DEPTH_TEST);
}

void GLRenderer::renderHandSkeleton(
    const HandSkeletonData& skel,
    float uMin,
    float uMax,
    float vMin,
    float vMax
) {
    if (!skel.visible || skel.count <= 0 || skelProg_ == 0 || skelVao_ == 0) return;

    static constexpr int kBones[][2] = {
        {0, 1}, {1, 2}, {2, 3}, {3, 4},       // Thumb
        {0, 5}, {5, 6}, {6, 7}, {7, 8},       // Index
        {0, 9}, {9, 10}, {10, 11}, {11, 12},  // Middle
        {0, 13}, {13, 14}, {14, 15}, {15, 16},// Ring
        {0, 17}, {17, 18}, {18, 19}, {19, 20},// Little
        {5, 9}, {9, 13}, {13, 17}             // Palm arch
    };

    std::vector<float> lineVerts;
    std::vector<float> ptVerts;
    lineVerts.reserve(256 * 6);
    ptVerts.reserve(64 * 6);

    auto pushV = [](std::vector<float>& dst, float u, float v, float r, float g, float b, float sz) {
        dst.push_back(u); dst.push_back(v);
        dst.push_back(r); dst.push_back(g); dst.push_back(b);
        dst.push_back(sz);
    };

    int nHands = std::min(2, skel.count);
    for (int hi = 0; hi < nHands; ++hi) {
        const auto& h = skel.hands[hi];
        bool pinched  = (h.stateCode >= 1.5f && h.stateCode < 2.5f);
        bool nearPin  = (h.stateCode >= 0.5f && h.stateCode < 1.5f);
        bool openPalm = (h.stateCode >= 2.5f);

        // 1. Anatomical bones
        for (const auto& b : kBones) {
            const auto& ja = h.joints[b[0]];
            const auto& jb = h.joints[b[1]];
            if (ja.conf < 0.18f || jb.conf < 0.18f) continue;
            bool isThumbOrIndex = (b[1] <= 8);
            float r = 0.22f, g = 0.78f, bl = 0.95f;
            if (openPalm) {
                r = 0.55f; g = 0.48f; bl = 1.00f;
            } else if (isThumbOrIndex && pinched) {
                r = 0.15f; g = 1.00f; bl = 0.58f;
            } else if (isThumbOrIndex && nearPin) {
                r = 1.00f; g = 0.84f; bl = 0.22f;
            } else if (!isThumbOrIndex) {
                r = 0.20f; g = 0.56f; bl = 0.72f;
            }
            pushV(lineVerts, ja.u, ja.v, r, g, bl, 1.0f);
            pushV(lineVerts, jb.u, jb.v, r, g, bl, 1.0f);
        }

        // 2. Direct pinch gap indicator line connecting Thumb Tip (4) <-> Index Tip (8)
        if (h.joints[4].conf >= 0.18f && h.joints[8].conf >= 0.18f) {
            float r = pinched ? 0.15f : (nearPin ? 1.00f : 0.45f);
            float g = pinched ? 1.00f : (nearPin ? 0.85f : 0.55f);
            float bl = pinched ? 0.52f : (nearPin ? 0.18f : 0.65f);
            pushV(lineVerts, h.joints[4].u, h.joints[4].v, r, g, bl, 1.0f);
            pushV(lineVerts, h.joints[8].u, h.joints[8].v, r, g, bl, 1.0f);
        }

        // 3. All 21 joint dots (Thumb Tip & Index Tip highlighted larger + orange-red if low conf!)
        for (int ji = 0; ji < 21; ++ji) {
            const auto& j = h.joints[ji];
            if (j.conf < 0.18f) continue;
            bool isPinchTip = (ji == 4 || ji == 8);
            bool isOtherTip = (ji == 12 || ji == 16 || ji == 20);
            float sz = isPinchTip ? 18.0f : (isOtherTip ? 11.5f : 8.5f);
            float r = 0.45f, g = 0.90f, bl = 1.00f;
            if (isPinchTip) {
                if (j.conf < 0.45f) {
                    // Low confidence fingertip warning (orange-red): explains why pinch was rejected!
                    r = 1.00f; g = 0.34f; bl = 0.18f;
                } else if (pinched) {
                    r = 0.16f; g = 1.00f; bl = 0.58f;
                } else if (nearPin) {
                    r = 1.00f; g = 0.88f; bl = 0.20f;
                } else {
                    r = 0.92f; g = 0.98f; bl = 1.00f;
                }
            } else if (openPalm && isOtherTip) {
                r = 0.82f; g = 0.58f; bl = 1.00f;
            }
            pushV(ptVerts, j.u, j.v, r, g, bl, sz);
        }
    }

    if (lineVerts.empty() && ptVerts.empty()) return;

    glDisable(GL_DEPTH_TEST);
    glEnable(GL_BLEND);
    glBlendFunc(GL_ONE, GL_ONE);
    glUseProgram(skelProg_);
    glUniform4f(uSkelSpan_, uMin, uMax, vMin, vMax);
    glBindVertexArray(skelVao_);
    glBindBuffer(GL_ARRAY_BUFFER, skelVbo_);

    if (!lineVerts.empty()) {
        glLineWidth(3.0f);
        glUniform1i(uSkelMode_, 0);
        glBufferData(GL_ARRAY_BUFFER, static_cast<GLsizeiptr>(lineVerts.size() * sizeof(float)),
                     lineVerts.data(), GL_DYNAMIC_DRAW);
        glDrawArrays(GL_LINES, 0, static_cast<GLsizei>(lineVerts.size() / 6));
    }
    if (!ptVerts.empty()) {
        glUniform1i(uSkelMode_, 1);
        glBufferData(GL_ARRAY_BUFFER, static_cast<GLsizeiptr>(ptVerts.size() * sizeof(float)),
                     ptVerts.data(), GL_DYNAMIC_DRAW);
        glDrawArrays(GL_POINTS, 0, static_cast<GLsizei>(ptVerts.size() / 6));
    }

    glBindVertexArray(0);
    glUseProgram(0);
    glDisable(GL_BLEND);
    glEnable(GL_DEPTH_TEST);
}

} // namespace dsw
