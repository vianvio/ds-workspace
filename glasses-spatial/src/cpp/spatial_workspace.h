#pragma once

#include "math3d.h"
#include "spatial_protocol.h"
#include <algorithm>
#include <array>
#include <cmath>
#include <cstdint>
#include <mutex>
#include <string>

namespace dsw {

constexpr int kMaxSpatialPanels = 4;

enum class WorkspaceLayoutMode : int {
    CurvedArc = 0, // Ergonomic equal-distance arc facing the user, flush top/bottom edges
    FlatWall  = 1, // Single mathematically flat plane (all panels share identical yaw, pitch=0, roll=0)
};

struct SpatialPanel {
    int id = 0;
    bool visible = false;
    bool hasVideoStream = false;

    // World-locked pose in OpenXR/OpenGL LOCAL space (meters)
    Vec3 position{0.0f, 0.0f, -1.85f};
    float yawRad = 0.0f;
    float pitchRad = 0.0f;
    float rollRad = 0.0f;

    // Free continuous scaling & aspect ratio
    // Default height=0.60m at dist=1.85m -> 16:9 width=1.067m (~32.2 deg of 36.7 deg FoV = ~1685px crisp!)
    float widthMeters = 1.0667f;
    float aspectRatio = 16.0f / 9.0f;

    // Decoded source video resolution (used by CAS sharpening shader for exact texel step)
    int videoWidth = 1920;
    int videoHeight = 1080;

    // Visual accent & interactive pointer state
    float accentR = 0.10f;
    float accentG = 0.78f;
    float accentB = 0.96f;

    bool hovered = false;
    bool selected = false;
    bool carried = false;
    uint8_t hoveredHotZone = HOTZONE_NONE;
    float pointerU = 0.5f; // [0..1] left -> right
    float pointerV = 0.5f; // [0..1] top -> bottom

    // Associated GL_TEXTURE_EXTERNAL_OES texture id (owned by GLRenderer / SurfaceTexture)
    uint32_t oesTexId = 0;
    bool videoFrameReady = false;

    float heightMeters() const {
        return widthMeters / std::max(0.4f, aspectRatio);
    }

    Quat orientation() const {
        return quatFromYawPitchRoll(yawRad, pitchRad, rollRad);
    }

    Mat4 modelMatrix() const {
        return mat4FromTranslationRotationScale(
            position,
            orientation(),
            {widthMeters, heightMeters(), 1.0f}
        );
    }
};

/// Thread-safe multi-screen spatial workspace state.
/// Supports flush equal-height CurvedArc & FlatWall alignment, manual yaw/pitch/roll rotation,
/// independent placement without accidental pitch tilting, continuous scaling, Z-depth push/pull,
/// workspace recentering, and gaze/pointer ray intersection.
class SpatialWorkspace {
public:
    static constexpr float kDefaultDistanceMeters = 1.85f;
    static constexpr float kDefaultHeightMeters   = 0.48f;
    static constexpr float kDefaultGapMeters      = 0.055f;

    SpatialWorkspace() {
        resetDefaultLayout({0.0f, 0.0f, 0.0f}, 0.0f);
    }

    void resetDefaultLayout(const Vec3& headPos, float headYawRad) {
        std::lock_guard<std::mutex> lock(mu_);
        // Initialize standard accents & visibility on first reset while keeping active stream state intact
        const float accents[kMaxSpatialPanels][3] = {
            {0.12f, 0.82f, 0.98f}, // Panel 0 (Center): Cyan
            {0.16f, 0.88f, 0.56f}, // Panel 1 (Left)  : Emerald
            {0.98f, 0.68f, 0.18f}, // Panel 2 (Right) : Amber
            {0.78f, 0.46f, 0.98f}, // Panel 3 (Extra) : Violet
        };
        for (int i = 0; i < kMaxSpatialPanels; ++i) {
            auto& p = panels_[i];
            p.id = i;
            if (!initialized_) {
                p.visible = (i < 3);
                p.aspectRatio = 16.0f / 9.0f;
            }
            p.accentR = accents[i][0];
            p.accentG = accents[i][1];
            p.accentB = accents[i][2];
            p.selected = (i == activePanelId_);
        }
        initialized_ = true;
        clearCarryLocked();
        applyAlignedLayoutLocked(headPos, headYawRad, layoutMode_, kDefaultDistanceMeters, kDefaultHeightMeters);
    }

    /// Snaps all panels cleanly into flush equal-height alignment (`CurvedArc` or `FlatWall`)
    /// centered in front of the current head pose, preserving active video streams & aspect ratios.
    void alignAllPanels(const Vec3& headPos, float headYawRad, WorkspaceLayoutMode mode) {
        std::lock_guard<std::mutex> lock(mu_);
        layoutMode_ = mode;
        clearCarryLocked();
        // Preserve user's chosen center-panel height & distance if reasonable, otherwise use crisp defaults
        float baseHeight = std::clamp(panels_[0].heightMeters(), 0.35f, 1.35f);
        float baseDist = kDefaultDistanceMeters;
        float curDist = length(panels_[0].position - headPos);
        if (curDist >= 0.80f && curDist <= 3.80f) {
            baseDist = curDist;
        }
        applyAlignedLayoutLocked(headPos, headYawRad, mode, baseDist, baseHeight);
    }

    void alignAllPanelsCurrentMode(const Vec3& headPos, float headYawRad) {
        std::lock_guard<std::mutex> lock(mu_);
        float baseHeight = std::clamp(panels_[0].heightMeters(), 0.35f, 1.35f);
        float baseDist = kDefaultDistanceMeters;
        float curDist = length(panels_[0].position - headPos);
        if (curDist >= 0.80f && curDist <= 3.80f) {
            baseDist = curDist;
        }
        applyAlignedLayoutLocked(headPos, headYawRad, layoutMode_, baseDist, baseHeight);
    }

    WorkspaceLayoutMode layoutMode() const {
        std::lock_guard<std::mutex> lock(mu_);
        return layoutMode_;
    }

    void setPanelTexture(int panelId, uint32_t oesTexId) {
        std::lock_guard<std::mutex> lock(mu_);
        if (panelId < 0 || panelId >= kMaxSpatialPanels) return;
        panels_[panelId].oesTexId = oesTexId;
    }

    void setPanelVideoSize(int panelId, int width, int height) {
        std::lock_guard<std::mutex> lock(mu_);
        if (panelId < 0 || panelId >= kMaxSpatialPanels) return;
        if (width >= 64 && height >= 64) {
            panels_[panelId].videoWidth = width;
            panels_[panelId].videoHeight = height;
        }
    }

    void setPanelStreamState(int panelId, bool hasStream, float aspectRatio) {
        std::lock_guard<std::mutex> lock(mu_);
        if (panelId < 0 || panelId >= kMaxSpatialPanels) return;
        auto& p = panels_[panelId];
        p.hasVideoStream = hasStream;
        p.videoFrameReady = hasStream;
        if (hasStream) {
            p.visible = true;
        }
        if (aspectRatio > 0.4f && aspectRatio < 4.0f) {
            // Preserve heightMeters so mixed 16:10 + 16:9 panels stay perfectly flush top & bottom!
            float keepHeight = p.heightMeters();
            p.aspectRatio = aspectRatio;
            p.widthMeters = std::clamp(keepHeight * aspectRatio, 0.45f, 3.60f);
        }
    }

    void setPanelVisible(int panelId, bool visible) {
        std::lock_guard<std::mutex> lock(mu_);
        if (panelId < 0 || panelId >= kMaxSpatialPanels) return;
        panels_[panelId].visible = visible;
    }

    void setPanelAspect(int panelId, float aspectRatio) {
        std::lock_guard<std::mutex> lock(mu_);
        if (panelId < 0 || panelId >= kMaxSpatialPanels) return;
        if (aspectRatio > 0.4f && aspectRatio < 4.0f) {
            auto& p = panels_[panelId];
            float keepHeight = p.heightMeters();
            p.aspectRatio = aspectRatio;
            p.widthMeters = std::clamp(keepHeight * aspectRatio, 0.45f, 3.60f);
        }
    }

    void selectPanel(int panelId) {
        std::lock_guard<std::mutex> lock(mu_);
        if (panelId < 0 || panelId >= kMaxSpatialPanels) return;
        activePanelId_ = panelId;
        for (int i = 0; i < kMaxSpatialPanels; ++i) {
            panels_[i].selected = (i == panelId);
        }
    }

    /// Push farther (+deltaMeters) or pull closer (-deltaMeters) along view line from headPos.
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

    /// Freely resize any panel continuously.
    void scalePanel(int panelId, float factor) {
        std::lock_guard<std::mutex> lock(mu_);
        if (panelId < 0 || panelId >= kMaxSpatialPanels) return;
        auto& p = panels_[panelId];
        p.widthMeters = std::clamp(p.widthMeters * factor, 0.45f, 3.60f);
    }

    /// Move a panel cleanly in 3D space WITHOUT accidentally tilting pitch or roll!
    /// - Vertical (`upMeters`): translates strictly along world Y, preserving level bezels.
    /// - Horizontal (`rightMeters`):
    ///   - In `CurvedArc` mode (when `faceHead == true`): orbits around `headPos` at constant
    ///     horizontal radius and updates `yawRad` smoothly so the panel stays perpendicular to gaze.
    ///   - In `FlatWall` mode (or `faceHead == false`): slides parallel along panel's horizontal
    ///     right vector, keeping `yawRad`, `pitchRad`, and `rollRad` strictly unchanged.
    void movePanel(int panelId, float rightMeters, float upMeters, const Vec3& headPos, bool faceHead = true) {
        std::lock_guard<std::mutex> lock(mu_);
        if (panelId < 0 || panelId >= kMaxSpatialPanels) return;
        auto& p = panels_[panelId];

        if (std::fabs(rightMeters) > 1e-5f) {
            if (layoutMode_ == WorkspaceLayoutMode::CurvedArc && faceHead) {
                float dx = p.position.x - headPos.x;
                float dz = p.position.z - headPos.z;
                float r = std::hypot(dx, dz);
                if (r > 0.2f) {
                    // Angle of panel vector relative to -Z (left is +angle, right is -angle)
                    float curAngle = std::atan2(-dx, -dz);
                    float dAngle = -rightMeters / r;
                    float nextAngle = wrapAnglePi(curAngle + dAngle);
                    p.position.x = headPos.x - std::sin(nextAngle) * r;
                    p.position.z = headPos.z - std::cos(nextAngle) * r;
                    p.yawRad = nextAngle;
                } else {
                    Vec3 horizRight{std::cos(p.yawRad), 0.0f, -std::sin(p.yawRad)};
                    p.position = p.position + horizRight * rightMeters;
                }
            } else {
                // FlatWall or locked orientation: pure parallel slide, zero angle drift
                Vec3 horizRight{std::cos(p.yawRad), 0.0f, -std::sin(p.yawRad)};
                p.position = p.position + horizRight * rightMeters;
            }
        }

        if (std::fabs(upMeters) > 1e-5f) {
            p.position.y += upMeters;
        }
    }

    /// Manually rotate a panel's yaw (turn left/right), pitch (tilt up/down), and roll (bank),
    /// or snap its angles cleanly back to aligned (`resetToAligned = true`).
    void rotatePanel(
        int panelId,
        float dYawRad,
        float dPitchRad,
        float dRollRad,
        bool resetToAligned,
        const Vec3& headPos,
        float headYawRad
    ) {
        std::lock_guard<std::mutex> lock(mu_);
        if (panelId < 0 || panelId >= kMaxSpatialPanels) return;
        auto& p = panels_[panelId];
        if (resetToAligned) {
            p.pitchRad = 0.0f;
            p.rollRad = 0.0f;
            if (layoutMode_ == WorkspaceLayoutMode::FlatWall) {
                p.yawRad = headYawRad;
            } else {
                Vec3 toHead = headPos - p.position;
                float horiz = std::hypot(toHead.x, toHead.z);
                p.yawRad = horiz > 0.05f ? std::atan2(toHead.x, toHead.z) : headYawRad;
            }
            return;
        }
        p.yawRad   = wrapAnglePi(p.yawRad + dYawRad);
        p.pitchRad = std::clamp(p.pitchRad + dPitchRad, -1.05f, 1.05f); // ±60 deg
        p.rollRad  = std::clamp(p.rollRad + dRollRad,   -0.78f, 0.78f); // ±45 deg
    }

    void setPanelPointer(int panelId, float u, float v) {
        std::lock_guard<std::mutex> lock(mu_);
        if (panelId < 0 || panelId >= kMaxSpatialPanels) return;
        panels_[panelId].pointerU = std::clamp(u, 0.0f, 1.0f);
        panels_[panelId].pointerV = std::clamp(v, 0.0f, 1.0f);
    }

    /// Intersects head gaze ray with all visible spatial panels and updates hover state.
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

    int carriedPanelId() const {
        std::lock_guard<std::mutex> lock(mu_);
        return carryPanelId_;
    }

    /// Classifies panel-local coordinates `(u, v)` (`u: 0 left..1 right`, `v: 0 top..1 bottom`,
    /// values > 1.0 extend below the panel onto the floating Quest 3 bottom grab bar) into a hot-zone.
    static uint8_t classifyHotZone(float u, float v) {
        // 1. Quest 3 Bottom Grab Pill centered right below the bottom bezel (generous ergonomic box)
        if (u >= 0.20f && u <= 0.80f && v >= 0.89f && v <= 1.24f) {
            return HOTZONE_BOTTOM_MOVE;
        }
        // 2. Four corner L-bracket resize zones
        if (u >= -0.16f && u <= 0.17f && v >= -0.17f && v <= 0.21f) return HOTZONE_CORNER_TL;
        if (u >=  0.83f && u <= 1.16f && v >= -0.17f && v <= 0.21f) return HOTZONE_CORNER_TR;
        if (u >= -0.16f && u <= 0.17f && v >=  0.79f && v <= 1.18f) return HOTZONE_CORNER_BL;
        if (u >=  0.83f && u <= 1.16f && v >=  0.79f && v <= 1.18f) return HOTZONE_CORNER_BR;
        // 3. Side & top edge border resize zones
        if (u >= -0.12f && u <= 0.08f && v > 0.21f && v < 0.79f) return HOTZONE_BORDER_L;
        if (u >=  0.92f && u <= 1.12f && v > 0.21f && v < 0.79f) return HOTZONE_BORDER_R;
        if (u >   0.17f && u <  0.83f && v >= -0.13f && v <= 0.09f) return HOTZONE_BORDER_T;
        return HOTZONE_NONE;
    }

    /// Intersects a 3D hand-cursor ray with the currently gazed/target panel plane and updates
    /// `hoveredHotZone` across all panels. Returns the matched hot-zone (0 if none/outside).
    uint8_t updateHandHotZone(
        int targetPanelId,
        bool handPresent,
        const Vec3& rayOrigin,
        const Vec3& rayDir,
        float* outU = nullptr,
        float* outV = nullptr
    ) {
        std::lock_guard<std::mutex> lock(mu_);
        for (int i = 0; i < kMaxSpatialPanels; ++i) {
            panels_[i].hoveredHotZone = HOTZONE_NONE;
        }
        if (!handPresent || targetPanelId < 0 || targetPanelId >= kMaxSpatialPanels) {
            return HOTZONE_NONE;
        }
        auto& p = panels_[targetPanelId];
        if (!p.visible) return HOTZONE_NONE;

        Quat q = p.orientation();
        Vec3 normal = rotateByQuat(q, {0.0f, 0.0f, 1.0f});
        float denom = dot(normal, rayDir);
        if (std::fabs(denom) < 1e-5f) return HOTZONE_NONE;

        float t = dot(p.position - rayOrigin, normal) / denom;
        if (t <= 0.1f || t > 8.0f) return HOTZONE_NONE;

        Vec3 hit = rayOrigin + rayDir * t;
        Vec3 rel = hit - p.position;
        Vec3 right = rotateByQuat(q, {1.0f, 0.0f, 0.0f});
        Vec3 up = rotateByQuat(q, {0.0f, 1.0f, 0.0f});
        float u = (dot(rel, right) / std::max(0.1f, p.widthMeters)) + 0.5f;
        float v = 0.5f - (dot(rel, up) / std::max(0.1f, p.heightMeters()));
        if (outU) *outU = u;
        if (outV) *outV = v;

        uint8_t zone = classifyHotZone(u, v);
        p.hoveredHotZone = zone;
        return zone;
    }

    /// Quest 3 Carry-While-Walking: attaches a panel to the user's head/body pose so it floats
    /// smoothly right in front of the user as they stand up, turn, or walk around the room.
    void beginCarry(int panelId, const Vec3& headPos, float headYawRad) {
        std::lock_guard<std::mutex> lock(mu_);
        if (panelId < 0 || panelId >= kMaxSpatialPanels) return;
        clearCarryLocked();

        auto& p = panels_[panelId];
        Vec3 rel = p.position - headPos;
        carryDist_ = std::clamp(std::hypot(rel.x, rel.z), 0.70f, 3.80f);
        float panelAngle = (std::hypot(rel.x, rel.z) > 0.15f)
            ? std::atan2(-rel.x, -rel.z)
            : headYawRad;
        carryYawOffset_ = wrapAnglePi(panelAngle - headYawRad);
        carryRelY_ = std::clamp(rel.y, -0.75f, 0.85f);
        carrySelfYawDelta_ = wrapAnglePi(p.yawRad - panelAngle);
        carryPanelId_ = panelId;
        p.carried = true;
        activePanelId_ = panelId;
        for (int i = 0; i < kMaxSpatialPanels; ++i) {
            panels_[i].selected = (i == panelId);
        }
    }

    /// Applies incremental hand drag `(dxRight, dyUp, dzDepth)` to the currently carried panel.
    void updateCarryOffset(int panelId, float dxRight, float dyUp, float dzDepth, const Vec3& headPos) {
        std::lock_guard<std::mutex> lock(mu_);
        if (panelId < 0 || panelId >= kMaxSpatialPanels) return;
        if (carryPanelId_ != panelId) {
            // Fallback if beginCarry packet was missed
            auto& p = panels_[panelId];
            Vec3 horizRight{std::cos(p.yawRad), 0.0f, -std::sin(p.yawRad)};
            p.position = p.position + horizRight * dxRight + Vec3{0.0f, dyUp, 0.0f};
            (void)headPos;
            return;
        }
        carryDist_ = std::clamp(carryDist_ + dzDepth, 0.65f, 4.20f);
        carryYawOffset_ = wrapAnglePi(carryYawOffset_ - dxRight / std::max(0.50f, carryDist_));
        carryRelY_ = std::clamp(carryRelY_ + dyUp, -0.90f, 0.95f);
    }

    /// Advances smooth body-follow interpolation for any actively carried panel (call once per frame).
    void stepCarryFollow(const Vec3& headPos, float headYawRad, float dtSec) {
        std::lock_guard<std::mutex> lock(mu_);
        if (carryPanelId_ < 0 || carryPanelId_ >= kMaxSpatialPanels) return;
        auto& p = panels_[carryPanelId_];
        float targetAngle = wrapAnglePi(headYawRad + carryYawOffset_);
        Vec3 targetPos{
            headPos.x - std::sin(targetAngle) * carryDist_,
            headPos.y + carryRelY_,
            headPos.z - std::cos(targetAngle) * carryDist_
        };
        float targetYaw = wrapAnglePi(targetAngle + carrySelfYawDelta_);
        float clampedDt = std::clamp(dtSec, 0.004f, 0.08f);
        float alpha = std::clamp(1.0f - std::exp(-clampedDt * 14.0f), 0.08f, 0.55f);

        p.position = p.position + (targetPos - p.position) * alpha;
        p.yawRad   = wrapAnglePi(p.yawRad + wrapAnglePi(targetYaw - p.yawRad) * alpha);
        p.pitchRad = p.pitchRad * (1.0f - alpha);
        p.rollRad  = p.rollRad  * (1.0f - alpha);
    }

    /// Releases the carried panel so it remains world-anchored in 6DoF space at its new location.
    void endCarry(int panelId = -1) {
        std::lock_guard<std::mutex> lock(mu_);
        if (panelId < 0 || carryPanelId_ == panelId) {
            clearCarryLocked();
        }
    }

private:
    void clearCarryLocked() {
        carryPanelId_ = -1;
        for (int i = 0; i < kMaxSpatialPanels; ++i) {
            panels_[i].carried = false;
        }
    }
    void applyAlignedLayoutLocked(
        const Vec3& headPos,
        float headYawRad,
        WorkspaceLayoutMode mode,
        float dist,
        float targetHeight
    ) {
        // Equalize heights across all 4 panels so top & bottom bezels align cleanly even across 16:9 + 16:10
        for (int i = 0; i < kMaxSpatialPanels; ++i) {
            auto& p = panels_[i];
            float ar = std::clamp(p.aspectRatio, 0.5f, 3.5f);
            p.widthMeters = std::clamp(targetHeight * ar, 0.45f, 3.60f);
            p.pitchRad = 0.0f;
            p.rollRad = 0.0f;
        }

        Vec3 fwd{-std::sin(headYawRad), 0.0f, -std::cos(headYawRad)};
        Vec3 right{std::cos(headYawRad), 0.0f, -std::sin(headYawRad)};

        if (mode == WorkspaceLayoutMode::FlatWall) {
            // Single flat wall perpendicular to headYawRad: zero inter-panel angle mismatch!
            Vec3 centerPos = headPos + fwd * dist;
            panels_[0].position = centerPos;
            panels_[0].yawRad = headYawRad;

            float offLeft  = (panels_[0].widthMeters + panels_[1].widthMeters) * 0.5f + kDefaultGapMeters;
            float offRight = (panels_[0].widthMeters + panels_[2].widthMeters) * 0.5f + kDefaultGapMeters;
            panels_[1].position = centerPos - right * offLeft;
            panels_[1].yawRad = headYawRad;

            panels_[2].position = centerPos + right * offRight;
            panels_[2].yawRad = headYawRad;

            // Panel 3 sits cleanly above Panel 0 (level, aligned with the wall)
            panels_[3].position = centerPos + Vec3{0.0f, targetHeight + kDefaultGapMeters, 0.0f};
            panels_[3].yawRad = headYawRad;
        } else {
            // CurvedArc: exact edge-to-edge angular spacing on a cylinder of radius `dist`
            auto placeArc = [&](int idx, float arcAngle, float yOffset) {
                float worldAngle = wrapAnglePi(headYawRad + arcAngle);
                Vec3 dir{-std::sin(worldAngle), 0.0f, -std::cos(worldAngle)};
                panels_[idx].position = headPos + dir * dist + Vec3{0.0f, yOffset, 0.0f};
                panels_[idx].yawRad = worldAngle;
            };

            float halfA0 = std::atan((panels_[0].widthMeters * 0.5f) / dist);
            float halfA1 = std::atan((panels_[1].widthMeters * 0.5f) / dist);
            float halfA2 = std::atan((panels_[2].widthMeters * 0.5f) / dist);
            float gapAng = kDefaultGapMeters / dist;

            placeArc(0, 0.0f, 0.0f);
            placeArc(1, +(halfA0 + halfA1 + gapAng), 0.0f);
            placeArc(2, -(halfA0 + halfA2 + gapAng), 0.0f);
            placeArc(3, 0.0f, targetHeight + kDefaultGapMeters);
        }
    }

    mutable std::mutex mu_;
    std::array<SpatialPanel, kMaxSpatialPanels> panels_{};
    WorkspaceLayoutMode layoutMode_ = WorkspaceLayoutMode::CurvedArc;
    int activePanelId_ = 0;
    bool initialized_ = false;
    int carryPanelId_ = -1;
    float carryDist_ = kDefaultDistanceMeters;
    float carryYawOffset_ = 0.0f;
    float carryRelY_ = 0.0f;
    float carrySelfYawDelta_ = 0.0f;
};

} // namespace dsw
