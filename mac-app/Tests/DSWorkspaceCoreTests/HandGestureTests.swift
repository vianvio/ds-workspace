import XCTest
@testable import DSWorkspaceCore

final class HandGestureTests: XCTestCase {
    private func makeHand(
        x: Float = 0.5,
        y: Float = 0.5,
        scale: Float = 0.16,
        pinchRatio: Float = 0.70,
        openPalm: Bool = false,
        pinchPostureValid: Bool = true,
        thumbConf: Float = 0.90,
        indexConf: Float = 0.92
    ) -> HandGestureStateMachine.HandSample {
        HandGestureStateMachine.HandSample(
            pinchPoint: .init(x: x, y: y),
            palmCenter: .init(x: x, y: y),
            palmScale: scale,
            pinchRatio: pinchRatio,
            isOpenPalm: openPalm,
            isPinchPostureValid: pinchPostureValid,
            thumbTipConfidence: thumbConf,
            indexTipConfidence: indexConf,
            confidence: 0.95
        )
    }

    func testBottomGrabBarPinchCarryBeginUpdateAndReleaseDrop() {
        let sm = HandGestureStateMachine()

        // Frames 1..2: requires 3 consecutive deliberate tight pinch frames (<0.17) before locking
        let r1 = sm.step(
            hands: [makeHand(x: 0.50, y: 0.50, scale: 0.16, pinchRatio: 0.08)],
            timestamp: 0.00, preferredPanelId: 2, hotZone: .bottomMove
        )
        XCTAssertTrue(r1.actions.isEmpty)
        XCTAssertEqual(r1.overlay.gesture, .hover)

        let r2 = sm.step(
            hands: [makeHand(x: 0.50, y: 0.50, scale: 0.16, pinchRatio: 0.08)],
            timestamp: 0.035, preferredPanelId: 2, hotZone: .bottomMove
        )
        XCTAssertTrue(r2.actions.isEmpty)

        // Frame 3: engages Quest 3 Bottom Grab Carry on panel 2 -> emits carryBegin(2)!
        let r3Engage = sm.step(
            hands: [makeHand(x: 0.50, y: 0.50, scale: 0.16, pinchRatio: 0.08)],
            timestamp: 0.070, preferredPanelId: 2, hotZone: .bottomMove
        )
        XCTAssertEqual(r3Engage.actions, [.carryBegin(panelId: 2)])
        XCTAssertEqual(r3Engage.overlay.gesture, .pinchDrag)
        XCTAssertEqual(r3Engage.overlay.targetPanel, 2)
        XCTAssertEqual(r3Engage.overlay.hand0Pinch, 1.0, accuracy: 1e-4)

        // Frame 4: pinchRatio inside hysteresis (0.28 < 0.34), hand moves right & up,
        // even if hotZone shifts to .none and gaze looks elsewhere -> stays locked on panel 2!
        let r4 = sm.step(
            hands: [makeHand(x: 0.58, y: 0.55, scale: 0.11, pinchRatio: 0.28)],
            timestamp: 0.105, preferredPanelId: 0, hotZone: .none
        )
        XCTAssertEqual(r4.overlay.gesture, .pinchDrag)
        XCTAssertEqual(r4.overlay.targetPanel, 2)
        XCTAssertEqual(r4.actions.count, 1)
        if case let .carryUpdate(pid, dx, dy, dz) = r4.actions[0] {
            XCTAssertEqual(pid, 2)
            XCTAssertGreaterThan(dx, 0.04)
            XCTAssertGreaterThan(dy, 0.015)
            XCTAssertEqual(dz, 0.0, accuracy: 1e-5)
        } else {
            XCTFail("Expected carryUpdate action, got \(r4.actions)")
        }

        // Frame 5: release pinch (> 0.34) -> cleanly emits carryEnd(2) so panel anchors in 6DoF world!
        let rRel = sm.step(
            hands: [makeHand(x: 0.65, y: 0.60, scale: 0.11, pinchRatio: 0.45)],
            timestamp: 0.14, preferredPanelId: 0, hotZone: .none
        )
        XCTAssertEqual(rRel.overlay.gesture, .hover)
        XCTAssertEqual(rRel.actions, [.carryEnd(panelId: 2)])
    }

    func testCornerAndBorderResizeOutwardScalesUpInwardScalesDown() {
        let sm = HandGestureStateMachine()

        // Hover & pinch Bottom-Right corner of panel 1 (3 deliberate frames < 0.17)
        _ = sm.step(hands: [makeHand(x: 0.70, y: 0.40, pinchRatio: 0.08)], timestamp: 0.00, preferredPanelId: 1, hotZone: .cornerBR)
        _ = sm.step(hands: [makeHand(x: 0.70, y: 0.40, pinchRatio: 0.08)], timestamp: 0.035, preferredPanelId: 1, hotZone: .cornerBR)
        let rEngage = sm.step(hands: [makeHand(x: 0.70, y: 0.40, pinchRatio: 0.08)], timestamp: 0.070, preferredPanelId: 1, hotZone: .cornerBR)
        XCTAssertEqual(rEngage.overlay.gesture, .twoHandScale)
        XCTAssertEqual(rEngage.overlay.targetPanel, 1)

        // Pull BR corner outward (+x right, -y down in Vision coords) -> scale UP (> 1.0)!
        let rGrow = sm.step(hands: [makeHand(x: 0.78, y: 0.32, pinchRatio: 0.12)], timestamp: 0.105, preferredPanelId: 0, hotZone: .none)
        XCTAssertEqual(rGrow.actions.count, 1)
        if case let .transform(pid, dx, dy, dz, sf) = rGrow.actions[0] {
            XCTAssertEqual(pid, 1)
            XCTAssertEqual(dx, 0)
            XCTAssertEqual(dy, 0)
            XCTAssertEqual(dz, 0)
            XCTAssertGreaterThan(sf, 1.03, "Dragging BR corner outward must scale panel UP")
        } else {
            XCTFail("Expected corner resize transform")
        }

        // Push BR corner inward (-x left, +y up) -> scale DOWN (< 1.0)!
        let rShrink = sm.step(hands: [makeHand(x: 0.66, y: 0.44, pinchRatio: 0.12)], timestamp: 0.14, preferredPanelId: 0, hotZone: .none)
        if case let .transform(pid, _, _, _, sf) = rShrink.actions.first {
            XCTAssertEqual(pid, 1)
            XCTAssertLessThan(sf, 0.97, "Pushing BR corner inward must scale panel DOWN")
        } else {
            XCTFail("Expected inward shrink transform")
        }

        // Release and test Top Border upward drag -> scale UP!
        _ = sm.step(hands: [makeHand(x: 0.50, y: 0.70, pinchRatio: 0.70)], timestamp: 0.18, preferredPanelId: 0, hotZone: .borderTop)
        _ = sm.step(hands: [makeHand(x: 0.50, y: 0.70, pinchRatio: 0.08)], timestamp: 0.21, preferredPanelId: 0, hotZone: .borderTop)
        _ = sm.step(hands: [makeHand(x: 0.50, y: 0.70, pinchRatio: 0.08)], timestamp: 0.24, preferredPanelId: 0, hotZone: .borderTop)
        _ = sm.step(hands: [makeHand(x: 0.50, y: 0.70, pinchRatio: 0.08)], timestamp: 0.27, preferredPanelId: 0, hotZone: .borderTop)
        let rTop = sm.step(hands: [makeHand(x: 0.50, y: 0.78, pinchRatio: 0.08)], timestamp: 0.31, preferredPanelId: 0, hotZone: .none)
        if case let .transform(pid, _, _, _, sf) = rTop.actions.first {
            XCTAssertEqual(pid, 0)
            XCTAssertGreaterThan(sf, 1.03, "Pulling top border upward must scale panel UP")
        } else {
            XCTFail("Expected top-border scale up")
        }
    }

    func testInteriorPinchIgnoredAndStickyHotZoneLatchWorks() {
        let sm = HandGestureStateMachine()

        // Pinching inside the window interior (hotZone = .none) must NOT grab or drag the panel!
        for i in 0..<5 {
            let r = sm.step(
                hands: [makeHand(x: 0.50 + Float(i) * 0.02, y: 0.50, pinchRatio: 0.06)],
                timestamp: Double(i) * 0.035,
                preferredPanelId: 0,
                hotZone: .none
            )
            XCTAssertTrue(r.actions.isEmpty, "Interior pinch must not trigger window drag")
            XCTAssertEqual(r.overlay.gesture, .hover)
        }

        // Sticky hot-zone latch: hovering bottom bar right before 3-frame pinch finishes still triggers carry!
        sm.reset()
        _ = sm.step(hands: [makeHand(x: 0.50, y: 0.35, pinchRatio: 0.60)], timestamp: 1.00, preferredPanelId: 2, hotZone: .bottomMove)
        _ = sm.step(hands: [makeHand(x: 0.50, y: 0.35, pinchRatio: 0.08)], timestamp: 1.04, preferredPanelId: 2, hotZone: .none)
        _ = sm.step(hands: [makeHand(x: 0.50, y: 0.35, pinchRatio: 0.08)], timestamp: 1.08, preferredPanelId: 2, hotZone: .none)
        let rLatch = sm.step(hands: [makeHand(x: 0.50, y: 0.35, pinchRatio: 0.08)], timestamp: 1.12, preferredPanelId: 2, hotZone: .none)
        XCTAssertEqual(rLatch.actions, [.carryBegin(panelId: 2)], "Sticky hot-zone latch must honor recent bottom bar hover")
    }

    func testHoverAntiFlickerGraceAcrossSingleMissedFrame() {
        let sm = HandGestureStateMachine()
        let r1 = sm.step(hands: [makeHand(x: 0.50, y: 0.40, pinchRatio: 0.08)], timestamp: 0.00, preferredPanelId: 0, hotZone: .bottomMove)
        XCTAssertEqual(r1.overlay.count, 1)
        XCTAssertEqual(r1.overlay.gesture, .hover)

        // Single motion-blur miss (40ms < 180ms hoverGrace) -> cursor stays visible
        let rMiss = sm.step(hands: [], timestamp: 0.04, preferredPanelId: 0, hotZone: .none)
        XCTAssertEqual(rMiss.overlay.count, 1)
        XCTAssertEqual(rMiss.overlay.gesture, .hover)

        // Hand returns pinching -> completes 3-frame lock without restarting from 0!
        _ = sm.step(hands: [makeHand(x: 0.51, y: 0.40, pinchRatio: 0.08)], timestamp: 0.08, preferredPanelId: 0, hotZone: .bottomMove)
        let rLock = sm.step(hands: [makeHand(x: 0.51, y: 0.40, pinchRatio: 0.08)], timestamp: 0.12, preferredPanelId: 0, hotZone: .bottomMove)
        XCTAssertEqual(rLock.overlay.gesture, .pinchDrag)
        XCTAssertEqual(rLock.actions, [.carryBegin(panelId: 0)])

        // Long absence (>180ms) hides hover cursor cleanly
        sm.reset()
        _ = sm.step(hands: [makeHand(x: 0.50, y: 0.40, pinchRatio: 0.70)], timestamp: 1.00, preferredPanelId: 0, hotZone: .none)
        let rGone = sm.step(hands: [], timestamp: 1.25, preferredPanelId: 0, hotZone: .none)
        XCTAssertEqual(rGone.overlay.count, 0)
        XCTAssertEqual(rGone.overlay.gesture, .none)
    }

    func testAntiFistLowConfidencePerspectiveOverlapAndDeskRejection() {
        let sm = HandGestureStateMachine()
        // 1. Invalid posture (fist / pointing overlap) rejected
        for i in 0..<5 {
            let r = sm.step(
                hands: [makeHand(x: 0.50, y: 0.50, pinchRatio: 0.08, pinchPostureValid: false)],
                timestamp: Double(i) * 0.04,
                preferredPanelId: 0,
                hotZone: .bottomMove
            )
            XCTAssertEqual(r.overlay.gesture, .hover)
            XCTAssertTrue(r.actions.isEmpty)
        }

        // 2. Relaxed-hand perspective overlap (ratio = 0.22 >= 0.17) cleanly rejected!
        sm.reset()
        for i in 0..<5 {
            let r = sm.step(
                hands: [makeHand(x: 0.50, y: 0.50, pinchRatio: 0.22)],
                timestamp: 1.0 + Double(i) * 0.04,
                preferredPanelId: 0,
                hotZone: .bottomMove
            )
            XCTAssertEqual(r.overlay.gesture, .hover)
            XCTAssertTrue(r.actions.isEmpty)
        }

        // 3. Occluded-thumb hallucination (thumbConf = 0.34 < 0.45) cleanly rejected!
        sm.reset()
        for i in 0..<5 {
            let r = sm.step(
                hands: [makeHand(x: 0.50, y: 0.50, pinchRatio: 0.05, thumbConf: 0.34, indexConf: 0.90)],
                timestamp: 2.0 + Double(i) * 0.04,
                preferredPanelId: 0,
                hotZone: .bottomMove
            )
            XCTAssertEqual(r.overlay.gesture, .hover)
            XCTAssertTrue(r.actions.isEmpty)
        }

        // 4. Desk/keyboard height (y < 0.10 in 4:3 frame) rejected!
        sm.reset()
        for i in 0..<5 {
            let r = sm.step(
                hands: [makeHand(x: 0.50, y: 0.06, pinchRatio: 0.06)],
                timestamp: 3.0 + Double(i) * 0.04,
                preferredPanelId: 0,
                hotZone: .bottomMove
            )
            XCTAssertEqual(r.overlay.gesture, .hover)
            XCTAssertTrue(r.actions.isEmpty)
        }
    }

    func testOcclusionGraceHoldsCarryThroughWalkingFovEdgeDip() {
        let sm = HandGestureStateMachine()
        for i in 0..<4 {
            _ = sm.step(
                hands: [makeHand(x: 0.50, y: 0.50, pinchRatio: 0.08)],
                timestamp: Double(i) * 0.04,
                preferredPanelId: 2,
                hotZone: .bottomMove
            )
        }

        // Hand dips briefly outside FOV for 360ms (< 550ms carry grace) while walking -> MUST keep carrying panel 2!
        for i in 4..<12 {
            let rDrop = sm.step(hands: [], timestamp: Double(i) * 0.04, preferredPanelId: 0, hotZone: .none)
            XCTAssertEqual(rDrop.overlay.gesture, .pinchDrag)
            XCTAssertEqual(rDrop.overlay.targetPanel, 2)
            XCTAssertTrue(rDrop.actions.isEmpty)
        }

        // Hand reappears -> seamlessly continues carrying panel 2
        let rBack = sm.step(hands: [makeHand(x: 0.56, y: 0.50, pinchRatio: 0.12)], timestamp: 0.50, preferredPanelId: 0, hotZone: .none)
        XCTAssertEqual(rBack.overlay.gesture, .pinchDrag)
        XCTAssertEqual(rBack.overlay.targetPanel, 2)
        if case let .carryUpdate(pid, dx, _, _) = rBack.actions.first {
            XCTAssertEqual(pid, 2)
            XCTAssertGreaterThan(dx, 0.02)
        } else {
            XCTFail("Expected seamless carryUpdate resume on panel 2")
        }

        // Long disappearance (>550ms) cleanly drops carried panel into world space!
        let rExpired = sm.step(hands: [], timestamp: 1.20, preferredPanelId: 0, hotZone: .none)
        XCTAssertEqual(rExpired.actions, [.carryEnd(panelId: 2)])
        XCTAssertEqual(rExpired.overlay.gesture, .none)
    }

    func testTwoHandPinchToZoom() {
        let sm = HandGestureStateMachine()
        var engaged: HandGestureStateMachine.StepOutput!
        for i in 0..<4 {
            engaged = sm.step(
                hands: [
                    makeHand(x: 0.40, y: 0.50, pinchRatio: 0.08),
                    makeHand(x: 0.60, y: 0.50, pinchRatio: 0.08)
                ],
                timestamp: Double(i) * 0.04,
                preferredPanelId: 1,
                hotZone: .none
            )
        }
        XCTAssertEqual(engaged.overlay.count, 2)
        XCTAssertEqual(engaged.overlay.gesture, .twoHandScale)
        XCTAssertEqual(engaged.overlay.targetPanel, 1)

        var totalScale: Float = 1.0
        for i in 1...5 {
            let r = sm.step(
                hands: [
                    makeHand(x: 0.30, y: 0.50, pinchRatio: 0.08),
                    makeHand(x: 0.70, y: 0.50, pinchRatio: 0.08)
                ],
                timestamp: 0.12 + Double(i) * 0.04,
                preferredPanelId: 0,
                hotZone: .none
            )
            for a in r.actions {
                if case let .transform(pid, dx, dy, dz, sf) = a {
                    XCTAssertEqual(pid, 1)
                    XCTAssertEqual(dx, 0)
                    XCTAssertEqual(dy, 0)
                    XCTAssertEqual(dz, 0)
                    totalScale *= sf
                }
            }
        }
        XCTAssertGreaterThan(totalScale, 1.15)
    }

    func testSingleOpenPalmTogglesEditLockAndDualOpenPalmTriggersRecenter() {
        let sm = HandGestureStateMachine()
        let open = makeHand(x: 0.50, y: 0.52, scale: 0.16, pinchRatio: 0.85, openPalm: true)

        // 1. Single-hand open palm hold (0.85s) -> locks interaction mode!
        let r0 = sm.step(hands: [open], timestamp: 1.00, preferredPanelId: 0, hotZone: .none)
        XCTAssertEqual(r0.overlay.gesture, .openPalmRecenter)
        XCTAssertFalse(sm.interactionLocked)

        let rMid = sm.step(hands: [open], timestamp: 1.45, preferredPanelId: 0, hotZone: .none)
        XCTAssertGreaterThanOrEqual(rMid.overlay.progressPct, 50)

        let rLocked = sm.step(hands: [open], timestamp: 1.90, preferredPanelId: 0, hotZone: .none)
        XCTAssertEqual(rLocked.actions, [.interactionLockChanged(locked: true)])
        XCTAssertTrue(sm.interactionLocked)
        XCTAssertTrue(rLocked.overlay.interactionLocked)
        XCTAssertFalse(rLocked.overlay.showChrome)

        // While locked, even pinching the Bottom Grab Bar must NOT grab the window!
        for i in 0..<4 {
            let rBlocked = sm.step(
                hands: [makeHand(x: 0.50, y: 0.50, pinchRatio: 0.10)],
                timestamp: 2.20 + Double(i) * 0.04,
                preferredPanelId: 0,
                hotZone: .bottomMove
            )
            XCTAssertTrue(rBlocked.actions.isEmpty)
        }

        // 2. Two-hand open palm hold (0.80s) -> summons & recenters workspace (even while locked!)
        let openL = makeHand(x: 0.32, y: 0.52, scale: 0.15, pinchRatio: 0.85, openPalm: true)
        let openR = makeHand(x: 0.68, y: 0.52, scale: 0.15, pinchRatio: 0.85, openPalm: true)
        let rp0 = sm.step(hands: [openL, openR], timestamp: 3.00, preferredPanelId: 0, hotZone: .none)
        XCTAssertEqual(rp0.overlay.gesture, .twoPalmRecenter)
        let rpDone = sm.step(hands: [openL, openR], timestamp: 3.85, preferredPanelId: 0, hotZone: .none)
        XCTAssertEqual(rpDone.actions, [.recenter])

        // 3. Another single-hand open palm hold after cooldown -> unlocks back to Spatial Edit mode!
        _ = sm.step(hands: [open], timestamp: 4.50, preferredPanelId: 0, hotZone: .none)
        let rUnlocked = sm.step(hands: [open], timestamp: 5.40, preferredPanelId: 0, hotZone: .none)
        XCTAssertEqual(rUnlocked.actions, [.interactionLockChanged(locked: false)])
        XCTAssertFalse(sm.interactionLocked)
    }
}
