#include "../src/cpp/math3d.h"
#include "../src/cpp/spatial_workspace.h"

#include <cassert>
#include <cmath>
#include <cstdio>

static bool approx(float a, float b, float eps = 1e-3f) {
    return std::fabs(a - b) <= eps;
}

int main() {
    using namespace dsw;

    // 1. Default 3-screen equal-height flush CurvedArc layout around head at origin
    SpatialWorkspace ws;
    ws.resetDefaultLayout({0.0f, 0.0f, 0.0f}, 0.0f);
    auto snap = ws.snapshot();
    assert(snap[0].visible && snap[1].visible && snap[2].visible && !snap[3].visible);
    assert(approx(snap[0].position.x, 0.0f));
    assert(approx(snap[0].position.z, -SpatialWorkspace::kDefaultDistanceMeters));
    assert(snap[1].position.x < -0.5f);
    assert(snap[2].position.x > 0.5f);
    // All 3 panels have identical height, Y center, zero pitch, zero roll -> top/bottom edges flush!
    assert(approx(snap[0].heightMeters(), snap[1].heightMeters(), 1e-3f));
    assert(approx(snap[0].heightMeters(), snap[2].heightMeters(), 1e-3f));
    assert(approx(snap[0].position.y, snap[1].position.y, 1e-3f));
    assert(approx(snap[0].position.y, snap[2].position.y, 1e-3f));
    assert(approx(snap[0].pitchRad, 0.0f) && approx(snap[1].pitchRad, 0.0f) && approx(snap[2].pitchRad, 0.0f));
    assert(approx(snap[0].rollRad, 0.0f) && approx(snap[1].rollRad, 0.0f) && approx(snap[2].rollRad, 0.0f));

    // 2. Gaze ray straight ahead hits Panel 0 near center (u≈0.5, v≈0.5)
    int hit = ws.updateGazeHover({0.0f, 0.0f, 0.0f}, {0.0f, 0.0f, -1.0f});
    assert(hit == 0);
    snap = ws.snapshot();
    assert(snap[0].hovered && !snap[1].hovered && !snap[2].hovered);
    assert(approx(snap[0].pointerU, 0.5f, 0.02f));
    assert(approx(snap[0].pointerV, 0.5f, 0.02f));

    // 3. Gaze ray turned toward Panel 1 hits Panel 1
    Vec3 leftRay = normalize(snap[1].position);
    hit = ws.updateGazeHover({0.0f, 0.0f, 0.0f}, leftRay);
    assert(hit == 1);

    // 4. Z-depth push/pull clamping (0.65m .. 4.50m)
    ws.adjustPanelDepth(0, -0.50f, {0.0f, 0.0f, 0.0f});
    snap = ws.snapshot();
    assert(approx(length(snap[0].position), SpatialWorkspace::kDefaultDistanceMeters - 0.50f, 0.02f));

    ws.adjustPanelDepth(0, -10.0f, {0.0f, 0.0f, 0.0f});
    snap = ws.snapshot();
    assert(approx(length(snap[0].position), 0.65f, 0.02f));

    ws.adjustPanelDepth(0, +20.0f, {0.0f, 0.0f, 0.0f});
    snap = ws.snapshot();
    assert(approx(length(snap[0].position), 4.50f, 0.02f));

    // 5. Continuous scaling clamping (0.45m .. 3.60m)
    float origW = snap[0].widthMeters;
    ws.scalePanel(0, 1.5f);
    snap = ws.snapshot();
    assert(approx(snap[0].widthMeters, origW * 1.5f, 0.02f));
    ws.scalePanel(0, 100.0f);
    snap = ws.snapshot();
    assert(approx(snap[0].widthMeters, 3.60f, 0.01f));
    ws.scalePanel(0, 0.01f);
    snap = ws.snapshot();
    assert(approx(snap[0].widthMeters, 0.45f, 0.01f));

    // 6. Aspect ratio update preserves heightMeters so mixed 16:10 + 16:9 panels stay flush!
    ws.resetDefaultLayout({0.0f, 0.0f, 0.0f}, 0.0f);
    float hBefore = ws.snapshot()[0].heightMeters();
    ws.setPanelStreamState(0, true, 16.0f / 9.0f);
    ws.setPanelAspect(0, 16.0f / 10.0f);
    snap = ws.snapshot();
    assert(snap[0].hasVideoStream && snap[0].videoFrameReady);
    assert(approx(snap[0].aspectRatio, 1.6f, 0.01f));
    assert(approx(snap[0].heightMeters(), hBefore, 1e-3f));
    assert(approx(snap[0].heightMeters(), snap[2].heightMeters(), 1e-3f));

    // 7. Recenter around translated 6DoF head position (user walked 2m forward + turned 90 deg)
    ws.resetDefaultLayout({1.0f, 0.2f, -2.0f}, 1.5707963f);
    snap = ws.snapshot();
    assert(approx(snap[0].position.x, 1.0f - SpatialWorkspace::kDefaultDistanceMeters, 0.02f));
    assert(approx(snap[0].position.y, 0.2f, 0.02f));
    assert(approx(snap[0].position.z, -2.0f, 0.02f));

    // 8. Yaw drift compensation cancels both +12 deg and -18 deg ESKF drift across +45 deg pitch
    {
        float trueYaw = 0.25f;
        float pitch = 0.78f;
        for (float drift : {0.21f, -0.32f}) {
            Quat driftedHead = quatFromYawPitch(trueYaw + drift, pitch);
            Quat compensated = quatMultiply(quatFromAxisY(-drift), driftedHead);
            Vec3 fwd = normalize(rotateByQuat(compensated, {0.0f, 0.0f, -1.0f}));
            float recoveredYaw = std::atan2(-fwd.x, -fwd.z);
            float recoveredPitch = std::asin(fwd.y);
            assert(approx(wrapAnglePi(recoveredYaw - trueYaw), 0.0f, 1e-3f));
            assert(approx(recoveredPitch, pitch, 1e-3f));
        }
    }

    // 9. FlatWall alignment puts all 3 screens on one exact coplanar wall (identical yaw, Z, height)
    ws.alignAllPanels({0.0f, 0.0f, 0.0f}, 0.0f, WorkspaceLayoutMode::FlatWall);
    snap = ws.snapshot();
    assert(approx(snap[0].yawRad, 0.0f) && approx(snap[1].yawRad, 0.0f) && approx(snap[2].yawRad, 0.0f));
    assert(approx(snap[0].position.z, snap[1].position.z, 1e-3f));
    assert(approx(snap[0].position.z, snap[2].position.z, 1e-3f));
    assert(approx(snap[0].heightMeters(), snap[2].heightMeters(), 1e-3f));

    // 10. movePanel vertical + horizontal never accidentally tilts pitch or roll; manual rotatePanel works + resets
    ws.movePanel(1, -0.25f, +0.35f, {0.0f, 0.0f, 0.0f}, true);
    snap = ws.snapshot();
    assert(approx(snap[1].pitchRad, 0.0f));
    assert(approx(snap[1].rollRad, 0.0f));
    assert(approx(snap[1].position.y, 0.35f, 1e-3f));

    ws.rotatePanel(1, +0.15f, -0.10f, +0.05f, false, {0.0f, 0.0f, 0.0f}, 0.0f);
    snap = ws.snapshot();
    assert(approx(snap[1].yawRad, 0.15f, 1e-3f));
    assert(approx(snap[1].pitchRad, -0.10f, 1e-3f));
    assert(approx(snap[1].rollRad, +0.05f, 1e-3f));

    ws.rotatePanel(1, 0.0f, 0.0f, 0.0f, true, {0.0f, 0.0f, 0.0f}, 0.0f);
    snap = ws.snapshot();
    assert(approx(snap[1].yawRad, 0.0f, 1e-3f));
    assert(approx(snap[1].pitchRad, 0.0f, 1e-3f));
    assert(approx(snap[1].rollRad, 0.0f, 1e-3f));

    // 11. Quest 3 Hot-Zone classification (Bottom Grab Pill, 4 Corners, Side/Top Borders, safe Interior)
    assert(SpatialWorkspace::classifyHotZone(0.50f, 0.50f) == HOTZONE_NONE);
    assert(SpatialWorkspace::classifyHotZone(0.50f, 1.05f) == HOTZONE_BOTTOM_MOVE);
    assert(SpatialWorkspace::classifyHotZone(0.25f, 0.95f) == HOTZONE_BOTTOM_MOVE);
    assert(SpatialWorkspace::classifyHotZone(0.02f, 0.02f) == HOTZONE_CORNER_TL);
    assert(SpatialWorkspace::classifyHotZone(0.98f, 0.02f) == HOTZONE_CORNER_TR);
    assert(SpatialWorkspace::classifyHotZone(0.02f, 0.98f) == HOTZONE_CORNER_BL);
    assert(SpatialWorkspace::classifyHotZone(0.98f, 0.98f) == HOTZONE_CORNER_BR);
    assert(SpatialWorkspace::classifyHotZone(0.01f, 0.50f) == HOTZONE_BORDER_L);
    assert(SpatialWorkspace::classifyHotZone(0.99f, 0.50f) == HOTZONE_BORDER_R);
    assert(SpatialWorkspace::classifyHotZone(0.50f, 0.01f) == HOTZONE_BORDER_T);

    // 12. 3D ray hit-test onto Panel 0 bottom grab bar & bottom-right corner
    ws.resetDefaultLayout({0.0f, 0.0f, 0.0f}, 0.0f);
    snap = ws.snapshot();
    {
        float halfW = snap[0].widthMeters * 0.5f;
        float halfH = snap[0].heightMeters() * 0.5f;
        // Aim slightly below Panel 0 center -> hits Bottom Grab Pill!
        Vec3 bottomTarget{0.0f, -halfH * 1.10f, -SpatialWorkspace::kDefaultDistanceMeters};
        float u = 0, v = 0;
        uint8_t zBottom = ws.updateHandHotZone(0, true, {0, 0, 0}, normalize(bottomTarget), &u, &v);
        assert(zBottom == HOTZONE_BOTTOM_MOVE);
        assert(ws.snapshot()[0].hoveredHotZone == HOTZONE_BOTTOM_MOVE);

        // Aim at bottom-right corner -> hits CORNER_BR!
        Vec3 brTarget{+halfW * 0.96f, -halfH * 0.95f, -SpatialWorkspace::kDefaultDistanceMeters};
        uint8_t zBR = ws.updateHandHotZone(0, true, {0, 0, 0}, normalize(brTarget), &u, &v);
        assert(zBR == HOTZONE_CORNER_BR);

        // Aim dead center -> interior HOTZONE_NONE (no accidental grab!)
        uint8_t zCenter = ws.updateHandHotZone(0, true, {0, 0, 0}, {0, 0, -1}, &u, &v);
        assert(zCenter == HOTZONE_NONE);
    }

    // 13. Quest 3 Carry-While-Walking: grabbing Panel 0 lets you walk 2m & turn 90deg with window hovering in front,
    //     and dropping leaves it anchored in 6DoF world space at the new room position!
    {
        ws.resetDefaultLayout({0.0f, 0.0f, 0.0f}, 0.0f);
        ws.beginCarry(0, {0.0f, 0.0f, 0.0f}, 0.0f);
        assert(ws.carriedPanelId() == 0);
        assert(ws.snapshot()[0].carried);

        // User walks 2.0m forward (-Z) and 1.0m right (+X), turning +90deg left (yaw = +pi/2 -> facing -X)
        Vec3 walkedPos{1.0f, 0.15f, -2.0f};
        float turnedYaw = 1.5707963f;
        for (int f = 0; f < 60; ++f) {
            ws.stepCarryFollow(walkedPos, turnedYaw, 1.0f / 60.0f);
        }
        snap = ws.snapshot();
        // Panel 0 should now hover ~1.85m in front of walkedPos along -X!
        assert(approx(snap[0].position.x, walkedPos.x - SpatialWorkspace::kDefaultDistanceMeters, 0.03f));
        assert(approx(snap[0].position.y, walkedPos.y, 0.03f));
        assert(approx(snap[0].position.z, walkedPos.z, 0.03f));
        assert(approx(snap[0].yawRad, turnedYaw, 0.03f));

        // Release pinch -> panel stays world-locked at new position even when user walks away
        ws.endCarry(0);
        assert(ws.carriedPanelId() == -1);
        assert(!ws.snapshot()[0].carried);
        Vec3 anchoredPos = ws.snapshot()[0].position;
        ws.stepCarryFollow({3.0f, 0.0f, 0.0f}, 0.0f, 0.05f);
        assert(approx(ws.snapshot()[0].position.x, anchoredPos.x, 1e-4f));
    }

    std::printf("ALL 13 spatial_workspace C++ unit tests PASSED!\n");
    return 0;
}
