#pragma once

#include "math3d.h"
#include <algorithm>
#include <array>
#include <cmath>
#include <cstdint>
#include <mutex>
#include <string>

namespace dsw {

constexpr int kMaxSpatialPanels = 4;

struct SpatialPanel {
    int id = 0;
    bool visible = false;
    bool hasVideoStream = false;

    // 6DoF world-locked pose in OpenXR LOCAL space (meters)
    Vec3 position{0.0f, 0.0f, -1.65f};
    float yawRad = 0.0f;
    float pitchRad = 0.0f;

    // Free continuous scaling & aspect ratio
    float widthMeters = 1.15f;
    float aspectRatio = 16.0f / 9.0f;

    // Visual accent & interactive pointer state
    float accentR = 0.10f;
    float accentG = 0.78f;
    float accentB = 0.96f;

    bool hovered = false;
    bool selected = false;
    float pointerU = 0.5f; // [0..1] left -> right
    float pointerV = 0.5f; // [0..1] top -> bottom

    // Associated GL_TEXTURE_EXTERNAL_OES texture id (owned by GLRenderer / SurfaceTexture)
    uint32_t oesTexId = 0;
    bool videoFrameReady = false;

    float heightMeters() const {
        return widthMeters / std::max(0.4f, aspectRatio);
    }

    Quat orientation() const {
        return quatFromYawPitch(yawRad, pitchRad);
    }

    Mat4 modelMatrix() const {
        return mat4FromTranslationRotationScale(
            position,
            orientation(),
            {widthMeters, heightMeters(), 1.0f}
        );
    }
};

/// Thread-safe 6DoF multi-screen workspace state.
/// Supports independent panel placement, free continuous scaling, Z-depth push/pull,
/// workspace recentering to current head pose, and gaze/pointer ray intersection.
class SpatialWorkspace {
public:
    SpatialWorkspace() {
        resetDefaultLayout({0.0f, 0.0f, 0.0f}, 0.0f);
    }

    void resetDefaultLayout(const Vec3& headPos, float headYawRad) {
        std::lock_guard<std::mutex> lock(mu_);
        // Place 3 independent 6DoF spatial screens in an ergonomic arc tailored to INMO Future FoV:
        //   Panel 0 (Center): Mac Virtual Display #1 (Cyan)  — ~25.5 deg horizontal FoV (fits cleanly inside lens!)
        //   Panel 1 (Left)  : RustDesk Remote PC #1 (Emerald)
        //   Panel 2 (Right) : Mac Virtual Display #2 / RustDesk #2 (Amber)
        //   Panel 3 (Hidden): Extra slot ready for dynamic add
        const float distCenter = 1.95f;
        const float distSide = 1.98f;
        const float sideAngle = 0.48f; // ~27.5 deg

        auto placeOnArc = [&](int idx, float arcAngle, float dist, float width,
                              float r, float g, float b, bool vis) {
            auto& p = panels_[idx];
            p.id = idx;
            p.visible = vis;
            p.widthMeters = width;
            p.aspectRatio = 16.0f / 9.0f;
            float worldAngle = headYawRad + arcAngle;
            Vec3 forward{-std::sin(worldAngle), 0.0f, -std::cos(worldAngle)};
            p.position = headPos + forward * dist;
            p.yawRad = worldAngle;
            p.pitchRad = 0.0f;
            p.accentR = r;
            p.accentG = g;
            p.accentB = b;
            p.selected = (idx == 0);
        };

        placeOnArc(0, 0.0f,       distCenter, 0.88f, 0.12f, 0.82f, 0.98f, true);
        placeOnArc(1, +sideAngle, distSide,   0.82f, 0.16f, 0.88f, 0.56f, true);
        placeOnArc(2, -sideAngle, distSide,   0.82f, 0.98f, 0.68f, 0.18f, true);
        placeOnArc(3, 0.0f,       2.15f,      0.82f, 0.78f, 0.46f, 0.98f, false);
        activePanelId_ = 0;
    }

    void setPanelTexture(int panelId, uint32_t oesTexId) {
        std::lock_guard<std::mutex> lock(mu_);
        if (panelId < 0 || panelId >= kMaxSpatialPanels) return;
        panels_[panelId].oesTexId = oesTexId;
    }

    void setPanelStreamState(int panelId, bool hasStream, float aspectRatio) {
        std::lock_guard<std::mutex> lock(mu_);
        if (panelId < 0 || panelId >= kMaxSpatialPanels) return;
        panels_[panelId].hasVideoStream = hasStream;
        panels_[panelId].videoFrameReady = hasStream;
        if (hasStream) {
            panels_[panelId].visible = true;
        }
        if (aspectRatio > 0.4f && aspectRatio < 4.0f) {
            panels_[panelId].aspectRatio = aspectRatio;
        }
    }

    void setPanelAspect(int panelId, float aspectRatio) {
        std::lock_guard<std::mutex> lock(mu_);
        if (panelId < 0 || panelId >= kMaxSpatialPanels) return;
        if (aspectRatio > 0.4f && aspectRatio < 4.0f) {
            panels_[panelId].aspectRatio = aspectRatio;
        }
    }

    void setPanelVisible(int panelId, bool visible) {
        std::lock_guard<std::mutex> lock(mu_);
        if (panelId < 0 || panelId >= kMaxSpatialPanels) return;
        panels_[panelId].visible = visible;
    }

    void selectPanel(int panelId) {
        std::lock_guard<std::mutex> lock(mu_);
        if (panelId < 0 || panelId >= kMaxSpatialPanels) return;
        activePanelId_ = panelId;
        for (int i = 0; i < kMaxSpatialPanels; ++i) {
            panels_[i].selected = (i == panelId);
        }
    }

    /// Push or pull a panel freely along its depth axis (solves fixed Z-depth pain point!).
    /// positive deltaMeters -> push farther away; negative deltaMeters -> pull closer!
    void adjustPanelDepth(int panelId, float deltaMeters, const Vec3& headPos) {
        std::lock_guard<std::mutex> lock(mu_);
        if (panelId < 0 || panelId >= kMaxSpatialPanels) return;
        auto& p = panels_[panelId];
        Vec3 toPanel = p.position - headPos;
        float curDist = length(toPanel);
        Vec3 dir = curDist > 0.05f ? (toPanel * (1.0f / curDist)) : Vec3{0.0f, 0.0f, -1.0f};
        float nextDist = std::clamp(curDist + deltaMeters, 0.65f, 4.50f);
        p.position = headPos + dir * nextDist;
    }

    /// Freely resize any panel continuously (solves rigid scaling pain point!).
    void scalePanel(int panelId, float factor) {
        std::lock_guard<std::mutex> lock(mu_);
        if (panelId < 0 || panelId >= kMaxSpatialPanels) return;
        auto& p = panels_[panelId];
        p.widthMeters = std::clamp(p.widthMeters * factor, 0.45f, 3.60f);
    }

    /// Move a panel freely in 3D space along its local right & up axes (and optionally re-orient toward head).
    void movePanel(int panelId, float rightMeters, float upMeters, const Vec3& headPos, bool faceHead = true) {
        std::lock_guard<std::mutex> lock(mu_);
        if (panelId < 0 || panelId >= kMaxSpatialPanels) return;
        auto& p = panels_[panelId];
        Quat q = p.orientation();
        Vec3 right = rotateByQuat(q, {1.0f, 0.0f, 0.0f});
        Vec3 up = rotateByQuat(q, {0.0f, 1.0f, 0.0f});
        p.position = p.position + right * rightMeters + up * upMeters;
        if (faceHead) {
            Vec3 toHead = headPos - p.position;
            float horiz = std::sqrt(toHead.x * toHead.x + toHead.z * toHead.z);
            if (horiz > 0.05f) {
                p.yawRad = std::atan2(toHead.x, toHead.z);
                p.pitchRad = std::clamp(std::atan2(-toHead.y, horiz), -0.6f, 0.6f);
            }
        }
    }

    void setPanelPointer(int panelId, float u, float v) {
        std::lock_guard<std::mutex> lock(mu_);
        if (panelId < 0 || panelId >= kMaxSpatialPanels) return;
        panels_[panelId].pointerU = std::clamp(u, 0.0f, 1.0f);
        panels_[panelId].pointerV = std::clamp(v, 0.0f, 1.0f);
    }

    /// Intersects head gaze ray with all visible 6DoF panels and updates hover state.
    /// Returns hit panel ID (or -1 if looking at empty space).
    int updateGazeHover(const Vec3& rayOrigin, const Vec3& rayDir) {
        std::lock_guard<std::mutex> lock(mu_);
        int bestId = -1;
        float bestT = 1e9f;
        float bestU = 0.5f, bestV = 0.5f;

        for (int i = 0; i < kMaxSpatialPanels; ++i) {
            panels_[i].hovered = false;
            if (!panels_[i].visible) continue;
            const auto& p = panels_[i];
            Quat q = p.orientation();
            Vec3 normal = rotateByQuat(q, {0.0f, 0.0f, 1.0f});
            float denom = dot(normal, rayDir);
            if (std::fabs(denom) < 1e-5f) continue;

            float t = dot(p.position - rayOrigin, normal) / denom;
            if (t <= 0.1f || t >= bestT) continue;

            Vec3 hit = rayOrigin + rayDir * t;
            Vec3 rel = hit - p.position;
            Vec3 right = rotateByQuat(q, {1.0f, 0.0f, 0.0f});
            Vec3 up = rotateByQuat(q, {0.0f, 1.0f, 0.0f});

            float halfW = p.widthMeters * 0.5f;
            float halfH = p.heightMeters() * 0.5f;
            float lx = dot(rel, right);
            float ly = dot(rel, up);
            if (std::fabs(lx) <= halfW && std::fabs(ly) <= halfH) {
                bestT = t;
                bestId = i;
                bestU = (lx / p.widthMeters) + 0.5f;
                bestV = 0.5f - (ly / p.heightMeters());
            }
        }

        if (bestId >= 0) {
            panels_[bestId].hovered = true;
            if (!panels_[bestId].hasVideoStream) {
                // In standby/demo mode show live gaze reticle on hovered panel
                panels_[bestId].pointerU = bestU;
                panels_[bestId].pointerV = bestV;
            }
        }
        return bestId;
    }

    std::array<SpatialPanel, kMaxSpatialPanels> snapshot() const {
        std::lock_guard<std::mutex> lock(mu_);
        return panels_;
    }

    int activePanelId() const {
        std::lock_guard<std::mutex> lock(mu_);
        return activePanelId_;
    }

private:
    mutable std::mutex mu_;
    std::array<SpatialPanel, kMaxSpatialPanels> panels_{};
    int activePanelId_ = 0;
};

} // namespace dsw
