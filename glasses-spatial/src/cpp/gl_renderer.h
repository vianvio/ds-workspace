#pragma once

#include "math3d.h"
#include "spatial_workspace.h"
#include <GLES3/gl3.h>
#include <array>

namespace dsw {

/// Screen-space AR hand gesture feedback indicator rendered with optical additive blending
/// (black = 100% transparent on INMO Future waveguides).
struct HandOverlayData {
    int count = 0;         // 0, 1, or 2 detected hands
    int gesture = 0;       // 0=none, 1=hover, 2=pinchCarry, 3=pinchResize/scale, 4=palmModeToggle, 5=twoPalmRecenter, 6=lockedFeedback
    int targetPanel = -1;  // 0..3 or -1
    float progress = 0.0f; // 0..1 (open-palm hold progress ring)
    float h0U = 0.5f, h0V = 0.5f, h0Pinch = 0.0f;
    float h1U = 0.5f, h1V = 0.5f, h1Pinch = 0.0f;
    bool interactionLocked = false;
    bool showChrome = true;
};

/// OpenGL ES 3.0 renderer designed for INMO Future additive optics (black = transparent).
/// Renders world-locked 6DoF multi-screen panels with either:
///  - Zero-copy `GL_TEXTURE_EXTERNAL_OES` video frames from Android MediaCodec/SurfaceTexture, OR
///  - Crisp procedural standby glass panels with glowing bezels and 6DoF spatial reference grid,
/// plus Meta Quest 3-style additive spatial window handles (bottom grab pill + 4 corner L-brackets).
class GLRenderer {
public:
    bool init();
    void shutdown();

    /// Creates a `GL_TEXTURE_EXTERNAL_OES` texture for binding to an Android `SurfaceTexture`.
    GLuint createExternalVideoTexture();

    /// Renders all visible spatial panels into the currently bound framebuffer/viewport.
    /// When `showSpatialChrome` is true, renders Quest 3-style bottom grab pill and corner/border
    /// resize handles around the currently gazed/carried panel.
    void renderEye(
        const Mat4& viewMatrix,
        const Mat4& projMatrix,
        const std::array<SpatialPanel, kMaxSpatialPanels>& panels,
        float timeSec,
        bool showSpatialChrome = false
    );

    /// Renders additive AR hand gesture feedback rings onto the currently bound viewport.
    /// `uMin..uMax` and `vMin..vMax` map viewport [0..1] into full display UV (including any
    /// Split-Tile ATW guard-band overscan) so indicators never tear across the center seam.
    void renderHandOverlay(
        const HandOverlayData& ov,
        float uMin,
        float uMax,
        float vMin,
        float vMax,
        float fullAspect,
        float timeSec
    );

private:
    GLuint compileShader(GLenum type, const char* src);
    GLuint linkProgram(const char* vsSrc, const char* fsSrc);

    GLuint vao_ = 0;
    GLuint vbo_ = 0;
    GLuint standbyProg_ = 0;
    GLuint videoProg_ = 0;
    GLuint chromeProg_ = 0;
    GLuint handProg_ = 0;

    // Standby shader uniforms
    GLint uStandbyMVP_ = -1;
    GLint uStandbyAccent_ = -1;
    GLint uStandbyAspect_ = -1;
    GLint uStandbyTime_ = -1;
    GLint uStandbyPointer_ = -1;
    GLint uStandbyState_ = -1;

    // Video OES shader uniforms
    GLint uVideoMVP_ = -1;
    GLint uVideoTex_ = -1;
    GLint uVideoAccent_ = -1;
    GLint uVideoAspect_ = -1;
    GLint uVideoPointer_ = -1;
    GLint uVideoState_ = -1;
    GLint uVideoTexelSize_ = -1;

    // Quest 3 Spatial Chrome shader uniforms (bottom grab pill + 4 corner L-brackets + border highlight)
    GLint uChromeMVP_ = -1;
    GLint uChromeParams_ = -1; // (aspect, hotZone, carried, timeSec)
    GLint uChromeAccent_ = -1;

    // Hand HUD overlay shader uniforms
    GLint uHandMeta_ = -1;     // (count, gesture, progress, timeSec)
    GLint uHandSpan_ = -1;     // (uMin, uMax, vMin, vMax)
    GLint uHand0_ = -1;        // (u, v, pinch, fullAspect)
    GLint uHand1_ = -1;        // (u, v, pinch, lockedFlag)
};

} // namespace dsw
