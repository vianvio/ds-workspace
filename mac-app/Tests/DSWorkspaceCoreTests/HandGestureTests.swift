import XCTest
@testable import DSWorkspaceCore

final class HandGestureTests: XCTestCase {
    private func makeHand(
        x: Float = 0.5,
        y: Float = 0.5,
        scale: Float = 0.16,
        pinchRatio: Float = 0.70,
        openPalm: Bool = false
    ) -> HandGestureStateMachine.HandSample {
        HandGestureStateMachine.HandSample(
            pinchPoint: .init(x: x, y: y),
            palmCenter: .init(x: x, y: y),
            palmScale: scale,
            pinchRatio: pinchRatio,
            isOpenPalm: openPalm,
            confidence: 0.95
        )
    }

    func testPinchHysteresisAndSingleHandDragPlusDepth() {
        let sm = HandGestureStateMachine()

        // Frame 1: single pinch frame is NOT yet engaged (requires 2 consecutive frames)
        let r1 = sm.step(hands: [makeHand(x: 0.50, y: 0.50, scale: 0.16, pinchRatio: 0.30)], timestamp: 0.00, preferredPanelId: 2)
        XCTAssertTrue(r1.actions.isEmpty)
        XCTAssertEqual(r1.overlay.gesture, .hover)

        // Frame 2: second consecutive pinch frame engages pinch drag cleanly on panel 2
        let r2 = sm.step(hands: [makeHand(x: 0.50, y: 0.50, scale: 0.16, pinchRatio: 0.31)], timestamp: 0.05, preferredPanelId: 2)
        XCTAssertTrue(r2.actions.isEmpty) // anchor initialized
        XCTAssertEqual(r2.overlay.gesture, .pinchDrag)
        XCTAssertEqual(r2.overlay.targetPanel, 2)
        XCTAssertEqual(r2.overlay.hand0Pinch, 1.0, accuracy: 1e-4)

        // Frame 3: pinchRatio rises to 0.46 (inside hysteresis band 0.38..0.52) -> MUST stay locked!
        // Hand moves right (+0.08) and up (+0.05); preferredPanelId switches to 0 but locked panel MUST stay 2!
        let r3 = sm.step(hands: [makeHand(x: 0.58, y: 0.55, scale: 0.16, pinchRatio: 0.46)], timestamp: 0.10, preferredPanelId: 0)
        XCTAssertEqual(r3.overlay.gesture, .pinchDrag)
        XCTAssertEqual(r3.overlay.targetPanel, 2)
        XCTAssertEqual(r3.actions.count, 1)
        if case let .transform(pid, dx, dy, dz, scale) = r3.actions[0] {
            XCTAssertEqual(pid, 2)
            XCTAssertGreaterThan(dx, 0.05)
            XCTAssertGreaterThan(dy, 0.02)
            XCTAssertEqual(dz, 0.0, accuracy: 1e-5)
            XCTAssertEqual(scale, 1.0, accuracy: 1e-5)
        } else {
            XCTFail("Expected transform action")
        }

        // Frame 4..6: push hand farther away (palmScale shrinks 0.16 -> 0.11) -> dz > 0 (push farther)
        var totalDz: Float = 0
        for step in 1...4 {
            let r = sm.step(
                hands: [makeHand(x: 0.58, y: 0.55, scale: 0.11, pinchRatio: 0.30)],
                timestamp: 0.10 + Double(step) * 0.05,
                preferredPanelId: 0
            )
            for a in r.actions {
                if case let .transform(_, _, _, dz, _) = a { totalDz += dz }
            }
        }
        XCTAssertGreaterThan(totalDz, 0.10)

        // Frame 7: pinchRatio > 0.52 cleanly releases pinch
        let rRel = sm.step(hands: [makeHand(x: 0.65, y: 0.60, scale: 0.11, pinchRatio: 0.62)], timestamp: 0.40, preferredPanelId: 0)
        XCTAssertEqual(rRel.overlay.gesture, .hover)
        XCTAssertTrue(rRel.actions.isEmpty)
    }

    func testTwoHandPinchToZoom() {
        let sm = HandGestureStateMachine()

        // Engage both hands pinching at x=0.40 and x=0.60 (span = 0.20)
        _ = sm.step(
            hands: [
                makeHand(x: 0.40, y: 0.50, pinchRatio: 0.28),
                makeHand(x: 0.60, y: 0.50, pinchRatio: 0.28)
            ],
            timestamp: 0.00,
            preferredPanelId: 1
        )
        let engaged = sm.step(
            hands: [
                makeHand(x: 0.40, y: 0.50, pinchRatio: 0.28),
                makeHand(x: 0.60, y: 0.50, pinchRatio: 0.28)
            ],
            timestamp: 0.05,
            preferredPanelId: 1
        )
        XCTAssertEqual(engaged.overlay.count, 2)
        XCTAssertEqual(engaged.overlay.gesture, .twoHandScale)
        XCTAssertEqual(engaged.overlay.targetPanel, 1)

        // Spread hands apart to x=0.30 and x=0.70 (span = 0.40) -> scale > 1.0
        var totalScale: Float = 1.0
        for i in 1...4 {
            let r = sm.step(
                hands: [
                    makeHand(x: 0.30, y: 0.50, pinchRatio: 0.28),
                    makeHand(x: 0.70, y: 0.50, pinchRatio: 0.28)
                ],
                timestamp: 0.05 + Double(i) * 0.05,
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

        // Halfway at t=1.45
        let rMid = sm.step(hands: [open], timestamp: 1.45, preferredPanelId: 0)
        XCTAssertEqual(rMid.overlay.gesture, .openPalmRecenter)
        XCTAssertGreaterThanOrEqual(rMid.overlay.progressPct, 45)
        XCTAssertTrue(rMid.actions.isEmpty)

        // Complete hold at t=1.95 -> triggers recenter!
        let rDone = sm.step(hands: [open], timestamp: 1.95, preferredPanelId: 0)
        XCTAssertEqual(rDone.actions, [.recenter])

        // Immediately holding again during 2.5s cooldown must NOT trigger again
        let rCool = sm.step(hands: [open], timestamp: 2.50, preferredPanelId: 0)
        XCTAssertTrue(rCool.actions.isEmpty)
        XCTAssertEqual(rCool.overlay.gesture, .hover)
    }
}
