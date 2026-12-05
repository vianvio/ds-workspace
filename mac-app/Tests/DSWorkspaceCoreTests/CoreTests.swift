import XCTest
@testable import DSWorkspaceCore

final class CoreTests: XCTestCase {
    func testProtocolFrames() {
        let key = DSWProtocol.encodeKeyReport(modifiers: HIDKeyMap.modLeftCtrl, keys: [0x06]) // Ctrl+C
        XCTAssertEqual(key.count, 12)
        XCTAssertEqual(key[0], 0xD5)
        XCTAssertEqual(key[1], 0x01)
        XCTAssertEqual(key[2], 0x01)
        XCTAssertEqual(key[3], 0x00)
        XCTAssertEqual(key[4], 0x06)

        let mouse = DSWProtocol.encodeMouseReport(buttons: 0x01, dx: -300, dy: 512, wheelV: -2, wheelH: 1)
        XCTAssertEqual(mouse.count, 12)
        XCTAssertEqual(mouse[0], 0xD5)
        XCTAssertEqual(mouse[1], 0x02)
        XCTAssertEqual(mouse[2], 0x01)
        let decodedDx = Int16(bitPattern: UInt16(mouse[3]) | (UInt16(mouse[4]) << 8))
        let decodedDy = Int16(bitPattern: UInt16(mouse[5]) | (UInt16(mouse[6]) << 8))
        XCTAssertEqual(decodedDx, -300)
        XCTAssertEqual(decodedDy, 512)
        XCTAssertEqual(Int8(bitPattern: mouse[7]), -2)
        XCTAssertEqual(Int8(bitPattern: mouse[8]), 1)

        var pong = [UInt8](repeating: 0, count: 12)
        pong[0] = 0xD5
        pong[1] = 0x06
        XCTAssertTrue(DSWProtocol.isPong(pong))
    }

    func testHIDKeyMapAndState() {
        XCTAssertEqual(HIDKeyMap.hidUsage(forMacKeyCode: 0x00), 0x04) // A
        XCTAssertEqual(HIDKeyMap.hidUsage(forMacKeyCode: 0x24), 0x28) // Return
        XCTAssertEqual(HIDKeyMap.hidUsage(forMacKeyCode: 0x35), 0x29) // Escape

        let cmdAsCtrl = HIDKeyMap.hidModifiers(fromRawFlags: HIDKeyMap.nxLeftCommandMask, mapCommandToControl: true)
        XCTAssertEqual(cmdAsCtrl, HIDKeyMap.modLeftCtrl)

        let cmdAsGui = HIDKeyMap.hidModifiers(fromRawFlags: HIDKeyMap.nxLeftCommandMask, mapCommandToControl: false)
        XCTAssertEqual(cmdAsGui, HIDKeyMap.modLeftGUI)

        var st = HIDKeyboardState()
        st.setModifiers(HIDKeyMap.modLeftShift)
        st.keyDown(0x04)
        st.keyDown(0x05)
        st.keyUp(0x04)
        let frame = st.encodeFrame()
        XCTAssertEqual(frame[2], HIDKeyMap.modLeftShift)
        XCTAssertEqual(frame[4], 0x05)
        XCTAssertEqual(frame[5], 0x00)
    }

    func testDoubleRightOptionTogglesCleanly() {
        let det = DoubleTapDetector()
        let ropt = HIDKeyMap.macVKRightOption
        let down = HIDKeyMap.nxRightAltMask

        // Tap 1 down & up within 80ms
        XCTAssertEqual(det.handleFlagsChanged(keyCode: ropt, rawFlags: down, timestamp: 1.00), .none)
        XCTAssertEqual(det.handleFlagsChanged(keyCode: ropt, rawFlags: 0, timestamp: 1.08), .none)

        // Tap 2 down 150ms later -> toggle!
        XCTAssertEqual(det.handleFlagsChanged(keyCode: ropt, rawFlags: down, timestamp: 1.23), .toggle)
        // Releasing tap 2 must NOT arm a third tap
        XCTAssertEqual(det.handleFlagsChanged(keyCode: ropt, rawFlags: 0, timestamp: 1.30), .none)
        // Pressing again right after release must NOT immediately toggle
        XCTAssertEqual(det.handleFlagsChanged(keyCode: ropt, rawFlags: down, timestamp: 1.45), .none)
    }

    func testDoubleRightOptionRejectsSlowAndInterruptedTaps() {
        let det = DoubleTapDetector()
        let ropt = HIDKeyMap.macVKRightOption
        let down = HIDKeyMap.nxRightAltMask

        // Interrupted by another key (Option + C shortcut)
        XCTAssertEqual(det.handleFlagsChanged(keyCode: ropt, rawFlags: down, timestamp: 2.00), .none)
        det.notifyOtherInput()
        XCTAssertEqual(det.handleFlagsChanged(keyCode: ropt, rawFlags: 0, timestamp: 2.08), .none)
        XCTAssertEqual(det.handleFlagsChanged(keyCode: ropt, rawFlags: down, timestamp: 2.20), .none)
        XCTAssertEqual(det.handleFlagsChanged(keyCode: ropt, rawFlags: 0, timestamp: 2.25), .none)

        // Gap too long (> 380ms)
        XCTAssertEqual(det.handleFlagsChanged(keyCode: ropt, rawFlags: down, timestamp: 3.00), .none)
        XCTAssertEqual(det.handleFlagsChanged(keyCode: ropt, rawFlags: 0, timestamp: 3.05), .none)
        XCTAssertEqual(det.handleFlagsChanged(keyCode: ropt, rawFlags: down, timestamp: 3.60), .none)

        // Left Option should never trigger
        let lopt = HIDKeyMap.macVKOption
        XCTAssertEqual(det.handleFlagsChanged(keyCode: lopt, rawFlags: HIDKeyMap.nxLeftAltMask, timestamp: 5.00), .none)
        XCTAssertEqual(det.handleFlagsChanged(keyCode: lopt, rawFlags: 0, timestamp: 5.05), .none)
        XCTAssertEqual(det.handleFlagsChanged(keyCode: lopt, rawFlags: HIDKeyMap.nxLeftAltMask, timestamp: 5.15), .none)
    }

    func testAuthCommitTextAndUDPMouseEncoding() {
        let token: [UInt8] = [0x01, 0x23, 0x45, 0x67, 0x89, 0xAB, 0xCD, 0xEF]
        let auth = DSWProtocol.encodeAuth(token: token)
        XCTAssertEqual(auth.count, 12)
        XCTAssertEqual(auth[0], 0xD5)
        XCTAssertEqual(auth[1], DSWProtocol.MessageType.auth.rawValue)
        XCTAssertEqual(Array(auth[2..<10]), token)
        XCTAssertEqual(DSWProtocol.tokenHex(token), "0123456789abcdef")

        let text = "你好 INMO Future!"
        let utf8Len = text.utf8.count
        let commit = DSWProtocol.encodeCommitText(text)
        XCTAssertEqual(commit.count, 12 + utf8Len)
        XCTAssertEqual(commit[0], 0xD5)
        XCTAssertEqual(commit[1], DSWProtocol.MessageType.commitText.rawValue)
        let encodedLen = Int(commit[2]) | (Int(commit[3]) << 8)
        XCTAssertEqual(encodedLen, utf8Len)
        XCTAssertEqual(String(bytes: commit[12...], encoding: .utf8), text)

        let udp = DSWProtocol.encodeUDPMouse(token: token, seq: 0x11223344, buttons: 0x01, dx: -15, dy: 42)
        XCTAssertEqual(udp.count, 20)
        XCTAssertEqual(udp[0], 0xD5)
        XCTAssertEqual(udp[1], DSWProtocol.MessageType.mouseReport.rawValue)
        XCTAssertEqual(Array(udp[2..<10]), token)
        let seq = UInt32(udp[10]) | (UInt32(udp[11]) << 8) | (UInt32(udp[12]) << 16) | (UInt32(udp[13]) << 24)
        XCTAssertEqual(seq, 0x11223344)
        XCTAssertEqual(udp[14], 0x01)
        let dx = Int16(bitPattern: UInt16(udp[15]) | (UInt16(udp[16]) << 8))
        let dy = Int16(bitPattern: UInt16(udp[17]) | (UInt16(udp[18]) << 8))
        XCTAssertEqual(dx, -15)
        XCTAssertEqual(dy, 42)

        let sf = DSWProtocol.encodeScrollFloat(vscroll: -2.35, hscroll: 0.75)
        XCTAssertEqual(sf.count, 12)
        XCTAssertEqual(sf[0], 0xD5)
        XCTAssertEqual(sf[1], DSWProtocol.MessageType.scrollFloat.rawValue)
        let vm = Int32(bitPattern: UInt32(sf[2]) | (UInt32(sf[3]) << 8) | (UInt32(sf[4]) << 16) | (UInt32(sf[5]) << 24))
        let hm = Int32(bitPattern: UInt32(sf[6]) | (UInt32(sf[7]) << 8) | (UInt32(sf[8]) << 16) | (UInt32(sf[9]) << 24))
        XCTAssertEqual(vm, -2350)
        XCTAssertEqual(hm, 750)
    }

    func testTouchScrollSynthesizerLifecycleAndSafety() {
        let synth = TouchScrollSynthesizer(sensitivity: 2.0, startThreshold: 11.0, minSlopBreak: 66, maxTravel: 150)

        // Small jitter below threshold must NEVER trigger pressDown (no accidental click)
        XCTAssertTrue(synth.feed(deltaX: 0, deltaY: -4, isMomentum: false, naturalScroll: true).isEmpty)
        XCTAssertTrue(synth.feed(deltaX: 0, deltaY: -5, isMomentum: false, naturalScroll: true).isEmpty)
        XCTAssertFalse(synth.isDragging)
        XCTAssertTrue(synth.finish().isEmpty)

        // Momentum frames must be ignored
        XCTAssertTrue(synth.feed(deltaX: 0, deltaY: -50, isMomentum: true, naturalScroll: true).isEmpty)
        XCTAssertFalse(synth.isDragging)

        // Real vertical scroll down (fingers up -> negative deltaY -> 3 frame-paced negative moves >= 66px)
        let start = synth.feed(deltaX: 1, deltaY: -12, isMomentum: false, naturalScroll: true)
        XCTAssertTrue(synth.isDragging)
        XCTAssertEqual(start.first, .pressDown)
        let pacedSteps = start.compactMap { act -> (Int16, Int16)? in
            if case .pacedStartMove(let dx, let dy) = act { return (dx, dy) }
            return nil
        }
        XCTAssertEqual(pacedSteps.count, 3)
        let movedY = pacedSteps.reduce(0) { $0 + Int($1.1) }
        XCTAssertLessThanOrEqual(movedY, -66)
        for step in pacedSteps {
            XCTAssertEqual(step.0, 0)
        }

        // Continue scrolling past maxTravel -> must recenter safely
        var recentered = false
        for _ in 0..<10 {
            let acts = synth.feed(deltaX: 0, deltaY: -12, isMomentum: false, naturalScroll: true)
            if acts.contains(.releaseUp) {
                recentered = true
                XCTAssertFalse(synth.isDragging)
                break
            }
        }
        XCTAssertTrue(recentered)

        // Start a fresh drag and finish -> cursor snaps back by exact inverse
        let start2 = synth.feed(deltaX: 0, deltaY: 14, isMomentum: false, naturalScroll: true)
        XCTAssertTrue(synth.isDragging)
        var totalY = start2.reduce(0) { acc, act in
            if case .pacedStartMove(_, let dy) = act { return acc + Int(dy) }
            return acc
        }
        let step2 = synth.feed(deltaX: 0, deltaY: 10, isMomentum: false, naturalScroll: true)
        totalY += step2.reduce(0) { acc, act in
            if case .dragMove(_, let dy) = act { return acc + Int(dy) }
            return acc
        }
        let end = synth.finish()
        XCTAssertEqual(end, [.releaseUp, .warpBack(dx: 0, dy: Int16(-totalY))])
        XCTAssertFalse(synth.isDragging)
    }
}
