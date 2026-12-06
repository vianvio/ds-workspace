#pragma once

#include "math3d.h"
#include "spatial_workspace.h"
#include <GLES3/gl3.h>
#include <array>

namespace dsw {

/// OpenGL ES 3.0 renderer designed for INMO Future additive optics (black = transparent).
/// Renders world-locked 6DoF multi-screen panels with either:
///  - Zero-copy `GL_TEXTURE_EXTERNAL_OES` video frames from Android MediaCodec/SurfaceTexture, OR
///  - Crisp procedural standby glass panels with glowing bezels and 6DoF spatial reference grid.
class GLRenderer {
public:
    bool init();
    void shutdown();

    /// Creates a `GL_TEXTURE_EXTERNAL_OES` texture for binding to an Android `SurfaceTexture`.
    GLuint createExternalVideoTexture();

    /// Renders all visible spatial panels into the currently bound framebuffer/viewport.
    void renderEye(
        const Mat4& viewMatrix,
        const Mat4& projMatrix,
        const std::array<SpatialPanel, kMaxSpatialPanels>& panels,
        float timeSec
    );

private:
    GLuint compileShader(GLenum type, const char* src);
    GLuint linkProgram(const char* vsSrc, const char* fsSrc);

    GLuint vao_ = 0;
    GLuint vbo_ = 0;
    GLuint standbyProg_ = 0;
    GLuint videoProg_ = 0;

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
};

} // namespace dsw
