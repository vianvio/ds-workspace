import XCTest
@testable import DSWorkspaceCore

final class HandGestureTests: XCTestCase {
    private func makeHand(
        x: Float = 0.5,
        y: Float = 0.5,
        scale: Float = 0.16,
        pinchRatio: Float = 0.70,
        openPalm: Bool = false,
        pinchPostureValid: Bool = true
    ) -> HandGestureStateMachine.HandSample {
        HandGestureStateMachine.HandSample(
            pinchPoint: .init(x: x, y: y),
            palmCenter: .init(x: x, y: y),
            palmScale: scale,
            pinchRatio: pinchRatio,
            isOpenPalm: openPalm,
            isPinchPostureValid: pinchPostureValid,
            confidence: 0.95
        )
    }

    func testPinchHysteresisAndPureXYDrag() {
        let sm = HandGestureStateMachine()

        // Frame 1: requires 2 consecutive deliberate pinch frames before locking
        let r1 = sm.step(hands: [makeHand(x: 0.50, y: 0.50, scale: 0.16, pinchRatio: 0.18)], timestamp: 0.00, preferredPanelId: 2)
        XCTAssertTrue(r1.actions.isEmpty)
        XCTAssertEqual(r1.overlay.gesture, .hover)

        // Frame 2: engages pinch drag cleanly on panel 2
        let r2 = sm.step(hands: [makeHand(x: 0.50, y: 0.50, scale: 0.16, pinchRatio: 0.18)], timestamp: 0.035, preferredPanelId: 2)
        XCTAssertTrue(r2.actions.isEmpty) // anchor initialized
        XCTAssertEqual(r2.overlay.gesture, .pinchDrag)
        XCTAssertEqual(r2.overlay.targetPanel, 2)
        XCTAssertEqual(r2.overlay.hand0Pinch, 1.0, accuracy: 1e-4)

        // Frame 3: pinchRatio rises to 0.38 (inside hysteresis band 0.26..0.44) -> MUST stay locked!
        // Hand moves right (+0.08) and up (+0.05) AND foreshortens palmScale (0.16 -> 0.11):
        // preferredPanelId switches to 0 but locked panel MUST stay 2, and dz MUST be strictly 0!
        let r3 = sm.step(hands: [makeHand(x: 0.58, y: 0.55, scale: 0.11, pinchRatio: 0.38)], timestamp: 0.07, preferredPanelId: 0)
        XCTAssertEqual(r3.overlay.gesture, .pinchDrag)
        XCTAssertEqual(r3.overlay.targetPanel, 2)
        XCTAssertEqual(r3.actions.count, 1)
        if case let .transform(pid, dx, dy, dz, scale) = r3.actions[0] {
            XCTAssertEqual(pid, 2)
            XCTAssertGreaterThan(dx, 0.04)
            XCTAssertGreaterThan(dy, 0.015)
            XCTAssertEqual(dz, 0.0, accuracy: 1e-5, "Single-hand XY drag must not inject foreshortening Z-depth jumps")
            XCTAssertEqual(scale, 1.0, accuracy: 1e-5)
        } else {
            XCTFail("Expected transform action")
        }

        // Frame 4: pinchRatio > 0.44 cleanly releases pinch
        let rRel = sm.step(hands: [makeHand(x: 0.65, y: 0.60, scale: 0.11, pinchRatio: 0.54)], timestamp: 0.14, preferredPanelId: 0)
        XCTAssertEqual(rRel.overlay.gesture, .hover)
        XCTAssertTrue(rRel.actions.isEmpty)
    }

    func testHoverAntiFlickerGraceAcrossSingleMissedFrame() {
        let sm = HandGestureStateMachine()
        // Frame 1: hand begins pinching
        let r1 = sm.step(hands: [makeHand(x: 0.50, y: 0.40, pinchRatio: 0.10)], timestamp: 0.00, preferredPanelId: 0)
        XCTAssertEqual(r1.overlay.count, 1)
        XCTAssertEqual(r1.overlay.gesture, .hover)

        // Frame 2: single motion-blur miss (40ms < 140ms hoverGrace) -> cursor MUST stay visible without blinking!
        let rMiss = sm.step(hands: [], timestamp: 0.04, preferredPanelId: 0)
        XCTAssertEqual(rMiss.overlay.count, 1)
        XCTAssertEqual(rMiss.overlay.gesture, .hover)

        // Frame 3: hand returns pinching -> immediately locks pinch without restarting from 0!
        let rLock = sm.step(hands: [makeHand(x: 0.51, y: 0.40, pinchRatio: 0.10)], timestamp: 0.08, preferredPanelId: 0)
        XCTAssertEqual(rLock.overlay.gesture, .pinchDrag)

        // Long absence (>140ms) hides hover cursor cleanly
        sm.reset()
        _ = sm.step(hands: [makeHand(x: 0.50, y: 0.40, pinchRatio: 0.70)], timestamp: 1.00, preferredPanelId: 0)
        let rGone = sm.step(hands: [], timestamp: 1.25, preferredPanelId: 0)
        XCTAssertEqual(rGone.overlay.count, 0)
        XCTAssertEqual(rGone.overlay.gesture, .none)
    }

    func testAntiFistAndDeskHeightRejection() {
        let sm = HandGestureStateMachine()

        // Closed fist / invalid pinch posture must NEVER trigger pinch even with tiny pinchRatio
        for i in 0..<6 {
            let r = sm.step(
                hands: [makeHand(x: 0.50, y: 0.50, pinchRatio: 0.18, pinchPostureValid: false)],
                timestamp: Double(i) * 0.04,
                preferredPanelId: 0
            )
            XCTAssertEqual(r.overlay.gesture, .hover)
            XCTAssertTrue(r.actions.isEmpty)
        }

        // Resting hand near desk/keyboard (y < 0.22) must NEVER engage a new pinch
        sm.reset()
        for i in 0..<6 {
            let r = sm.step(
                hands: [makeHand(x: 0.50, y: 0.14, pinchRatio: 0.20, pinchPostureValid: true)],
                timestamp: Double(i) * 0.04,
                preferredPanelId: 0
            )
            XCTAssertEqual(r.overlay.gesture, .hover)
            XCTAssertTrue(r.actions.isEmpty)
        }
    }

    func testBriefOcclusionGracePreservesLockedPanel() {
        let sm = HandGestureStateMachine()
        // Engage pinch on panel 2
        for i in 0..<3 {
            _ = sm.step(
                hands: [makeHand(x: 0.50, y: 0.50, pinchRatio: 0.22)],
                timestamp: Double(i) * 0.04,
                preferredPanelId: 2
            )
        }

        // Vision misses the hand for 3 frames (120ms < 220ms grace) while gaze glances at panel 0
        for i in 3..<6 {
            let rDrop = sm.step(hands: [], timestamp: Double(i) * 0.04, preferredPanelId: 0)
            XCTAssertEqual(rDrop.overlay.gesture, .pinchDrag, "Must hold pinch lock through brief dropout")
            XCTAssertEqual(rDrop.overlay.targetPanel, 2, "Must NOT switch panel during brief dropout")
            XCTAssertTrue(rDrop.actions.isEmpty, "Must NOT emit phantom movement during dropout")
        }

        // Hand reappears moving right -> resumes dragging the SAME panel 2 seamlessly!
        let rBack = sm.step(
            hands: [makeHand(x: 0.56, y: 0.50, pinchRatio: 0.24)],
            timestamp: 0.24,
            preferredPanelId: 0
        )
        XCTAssertEqual(rBack.overlay.gesture, .pinchDrag)
        XCTAssertEqual(rBack.overlay.targetPanel, 2)
        if case let .transform(pid, dx, _, dz, _) = rBack.actions.first {
            XCTAssertEqual(pid, 2)
            XCTAssertGreaterThan(dx, 0.02)
            XCTAssertEqual(dz, 0.0, accuracy: 1e-5)
        } else {
            XCTFail("Expected seamless resume transform on panel 2")
        }

        // Long disappearance (>220ms) cleanly releases lock
        let rExpired = sm.step(hands: [], timestamp: 0.60, preferredPanelId: 0)
        XCTAssertEqual(rExpired.overlay.gesture, .none)
        XCTAssertEqual(rExpired.overlay.count, 0)
    }

    func testTwoHandPinchToZoom() {
        let sm = HandGestureStateMachine()

        // Engage both hands pinching over 3 frames at x=0.40 and x=0.60 (span = 0.20)
        var engaged: HandGestureStateMachine.StepOutput!
        for i in 0..<3 {
            engaged = sm.step(
                hands: [
                    makeHand(x: 0.40, y: 0.50, pinchRatio: 0.24),
                    makeHand(x: 0.60, y: 0.50, pinchRatio: 0.24)
                ],
                timestamp: Double(i) * 0.04,
                preferredPanelId: 1
            )
        }
        XCTAssertEqual(engaged.overlay.count, 2)
        XCTAssertEqual(engaged.overlay.gesture, .twoHandScale)
        XCTAssertEqual(engaged.overlay.targetPanel, 1)

        // Spread hands apart to x=0.30 and x=0.70 (span = 0.40) -> scale > 1.0
        var totalScale: Float = 1.0
        for i in 1...5 {
            let r = sm.step(
                hands: [
                    makeHand(x: 0.30, y: 0.50, pinchRatio: 0.24),
                    makeHand(x: 0.70, y: 0.50, pinchRatio: 0.24)
                ],
                timestamp: 0.08 + Double(i) * 0.04,
                preferredPanelId: 0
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

    func testOpenPalmSteadyHoldTriggersRecenterWithCooldown() {
        let sm = HandGestureStateMachine()
        let open = makeHand(x: 0.50, y: 0.52, scale: 0.16, pinchRatio: 0.85, openPalm: true)

        // Start charging at t=1.0
        let r0 = sm.step(hands: [open], timestamp: 1.0, preferredPanelId: 0)
        XCTAssertEqual(r0.overlay.gesture, .openPalmRecenter)
        XCTAssertEqual(r0.overlay.progressPct, 0)
        XCTAssertTrue(r0.actions.isEmpty)

        // Halfway at t=1.50
        let rMid = sm.step(hands: [open], timestamp: 1.50, preferredPanelId: 0)
        XCTAssertEqual(rMid.overlay.gesture, .openPalmRecenter)
        XCTAssertGreaterThanOrEqual(rMid.overlay.progressPct, 48)
        XCTAssertTrue(rMid.actions.isEmpty)

        // Complete hold at t=2.05 -> triggers recenter!
        let rDone = sm.step(hands: [open], timestamp: 2.05, preferredPanelId: 0)
        XCTAssertEqual(rDone.actions, [.recenter])

        // Immediately holding again during 2.8s cooldown must NOT trigger again
        let rCool = sm.step(hands: [open], timestamp: 2.60, preferredPanelId: 0)
        XCTAssertTrue(rCool.actions.isEmpty)
        XCTAssertEqual(rCool.overlay.gesture, .hover)
    }
}
