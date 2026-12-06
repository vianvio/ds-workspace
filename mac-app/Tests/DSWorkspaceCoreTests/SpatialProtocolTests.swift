import XCTest
@testable import DSWorkspaceCore

final class SpatialProtocolTests: XCTestCase {
    func testTransformPacketRoundTripHeader() {
        let pkt = SpatialProtocol.transformPacket(
            panelId: 2,
            dxRight: 0.25,
            dyUp: -0.10,
            dzDepth: -0.30,
            scaleFactor: 1.2,
            seq: 77
        )
        XCTAssertEqual(pkt.count, 16 + 16)
        XCTAssertEqual(pkt[0], 0x44)
        XCTAssertEqual(pkt[1], 0x53)
        XCTAssertEqual(pkt[2], SpatialProtocol.MsgType.panelTransform.rawValue)
        XCTAssertEqual(pkt[3], 2)
        // payloadLen = 16
        XCTAssertEqual(pkt[8], 16)
        // seq = 77
        XCTAssertEqual(pkt[12], 77)
    }

    func testParsePongTelemetry() {
        var hdr = Data(repeating: 0, count: 16)
        hdr[0] = 0x44; hdr[1] = 0x53
        hdr[2] = SpatialProtocol.MsgType.pong.rawValue
        hdr[8] = 24
        hdr[12] = 9

        var pay = Data()
        func putU32(_ v: UInt32) {
            var le = v.littleEndian
            withUnsafeBytes(of: &le) { pay.append(contentsOf: $0) }
        }
        putU32(UInt32(bitPattern: Int32(1)))
        putU32(Float(0.12).bitPattern)
        putU32(Float(-0.05).bitPattern)
        putU32(Float(0.34).bitPattern)
        putU32(Float(0.5).bitPattern)
        putU32(Float(-0.2).bitPattern)

        let pong = SpatialProtocol.parsePong(header: hdr, payload: pay)
        XCTAssertNotNil(pong)
        XCTAssertEqual(pong?.seq, 9)
        XCTAssertEqual(pong?.hoveredPanel, 1)
        XCTAssertEqual(pong?.headX ?? 0, 0.12, accuracy: 1e-5)
        XCTAssertEqual(pong?.headY ?? 0, -0.05, accuracy: 1e-5)
        XCTAssertEqual(pong?.headZ ?? 0, 0.34, accuracy: 1e-5)
        XCTAssertEqual(pong?.yawRad ?? 0, 0.5, accuracy: 1e-5)
        XCTAssertEqual(pong?.pitchRad ?? 0, -0.2, accuracy: 1e-5)
    }

    func testAvccToAnnexBWithParameterSets() {
        let sps = Data([0x67, 0x42, 0xE0, 0x1E])
        let pps = Data([0x68, 0xCE, 0x3C, 0x80])
        // Two AVCC NALUs: len=3 [0x65, 0x88, 0x84], len=2 [0x41, 0x9A]
        let avcc = Data([
            0x00, 0x00, 0x00, 0x03, 0x65, 0x88, 0x84,
            0x00, 0x00, 0x00, 0x02, 0x41, 0x9A
        ])
        let annexB = SpatialProtocol.avccToAnnexB(avcc, nalLengthFieldSize: 4, prefixParameterSets: [sps, pps])
        let expected = Data([
            0x00, 0x00, 0x00, 0x01, 0x67, 0x42, 0xE0, 0x1E,
            0x00, 0x00, 0x00, 0x01, 0x68, 0xCE, 0x3C, 0x80,
            0x00, 0x00, 0x00, 0x01, 0x65, 0x88, 0x84,
            0x00, 0x00, 0x00, 0x01, 0x41, 0x9A
        ])
        XCTAssertEqual(annexB, expected)
    }

    func testRotateLayoutAndRenderModePackets() {
        let rot = SpatialProtocol.rotatePacket(
            panelId: 1, dYawRad: 0.1, dPitchRad: -0.05, dRollRad: 0.02, resetToAligned: true, seq: 42
        )
        XCTAssertEqual(rot.count, 16 + 12)
        XCTAssertEqual(rot[2], SpatialProtocol.MsgType.panelRotate.rawValue)
        XCTAssertEqual(rot[3], 1)
        XCTAssertEqual(rot[4], 1) // reset flag
        XCTAssertEqual(rot[8], 12) // payloadLen

        let layout = SpatialProtocol.workspaceLayoutPacket(mode: .flatWall, seq: 43)
        XCTAssertEqual(layout.count, 16)
        XCTAssertEqual(layout[2], SpatialProtocol.MsgType.workspaceLayout.rawValue)
        XCTAssertEqual(layout[4], 1)

        let mode = SpatialProtocol.setRenderModePacket(mode: .fullHD1080p, seq: 44)
        XCTAssertEqual(mode.count, 16)
        XCTAssertEqual(mode[2], SpatialProtocol.MsgType.setRenderMode.rawValue)
        XCTAssertEqual(mode[4], 0)

        let acfg = SpatialProtocol.audioConfigPacket(sampleRate: 48_000, channels: 2, bitsPerSample: 16, seq: 45)
        XCTAssertEqual(acfg.count, 16 + 8)
        XCTAssertEqual(acfg[2], SpatialProtocol.MsgType.audioConfig.rawValue)
        XCTAssertEqual(acfg[8], 8)

        let pcm = Data([0x01, 0x02, 0x03, 0x04])
        let adat = SpatialProtocol.audioDataPacket(pcmData: pcm, seq: 46)
        XCTAssertEqual(adat.count, 16 + 4)
        XCTAssertEqual(adat[2], SpatialProtocol.MsgType.audioData.rawValue)

        let hToggle = SpatialProtocol.setHandTrackingPacket(enabled: true, targetFps: 20, jpegQuality: 55, seq: 47)
        XCTAssertEqual(hToggle.count, 16 + 4)
        XCTAssertEqual(hToggle[2], SpatialProtocol.MsgType.setHandTracking.rawValue)
        XCTAssertEqual(hToggle[4], 1)
        XCTAssertEqual(hToggle[16], 20)
        XCTAssertEqual(hToggle[17], 55)

        let ov = SpatialProtocol.HandOverlayState(
            count: 2, gesture: .twoHandScale, targetPanel: 1, progressPct: 50,
            hand0U: 0.3, hand0V: 0.6, hand0Pinch: 1.0, hand1U: 0.7, hand1V: 0.6, hand1Pinch: 0.9
        )
        let hov = SpatialProtocol.handOverlayPacket(ov, seq: 48)
        XCTAssertEqual(hov.count, 16 + 28)
        XCTAssertEqual(hov[2], SpatialProtocol.MsgType.handOverlay.rawValue)
        XCTAssertEqual(hov[16], 2)
        XCTAssertEqual(hov[17], SpatialProtocol.HandOverlayGesture.twoHandScale.rawValue)
        XCTAssertEqual(hov[18], 1)
        XCTAssertEqual(hov[19], 50)

        var camHdr = Data(repeating: 0, count: 16)
        camHdr[0] = 0x44; camHdr[1] = 0x53
        camHdr[2] = SpatialProtocol.MsgType.handCameraFrame.rawValue
        camHdr[12] = 99
        var camPay = Data([0x80, 0x02, 0xE0, 0x01, 0x00, 0x00, 0x00, 0x00]) // 640x480 rot=0 flags=0
        camPay.append(contentsOf: [0xFF, 0xD8, 0xFF, 0xD9])
        let parsedCam = SpatialProtocol.parseHandCameraFrame(header: camHdr, payload: camPay)
        XCTAssertNotNil(parsedCam)
        XCTAssertEqual(parsedCam?.width, 640)
        XCTAssertEqual(parsedCam?.height, 480)
        XCTAssertEqual(parsedCam?.seq, 99)
        XCTAssertNil(parsedCam?.meta)
        XCTAssertEqual(parsedCam?.jpegData, Data([0xFF, 0xD8, 0xFF, 0xD9]))

        // Extended camera frame with 48-byte VIO pose + IMU + Quest 3 hot-zone metadata (flags & 1)
        var metaPay = Data([0x80, 0x02, 0x68, 0x01, 0x00, 0x00, 0x01, 0x00]) // 640x360 rot=0 flags=1
        func putU32(_ d: inout Data, _ v: UInt32) {
            var le = v.littleEndian
            withUnsafeBytes(of: &le) { d.append(contentsOf: $0) }
        }
        putU32(&metaPay, 123_456) // tsLo
        putU32(&metaPay, 0)       // tsHi
        putU32(&metaPay, Float(0.0).bitPattern)
        putU32(&metaPay, Float(0.25).bitPattern)
        putU32(&metaPay, Float(0.0).bitPattern)
        putU32(&metaPay, Float(0.968).bitPattern)
        putU32(&metaPay, Float(0.1).bitPattern)
        putU32(&metaPay, Float(-0.2).bitPattern)
        putU32(&metaPay, Float(0.3).bitPattern)
        putU32(&metaPay, Float(0.4811).bitPattern)
        metaPay.append(2) // gazedPanelId = 2
        metaPay.append(SpatialProtocol.PanelHotZone.cornerBR.rawValue)
        metaPay.append(contentsOf: [0, 0]) // reserved
        putU32(&metaPay, 7) // recenterEpoch
        metaPay.append(contentsOf: [0xFF, 0xD8, 0xAA, 0xFF, 0xD9])
        let parsedMeta = SpatialProtocol.parseHandCameraFrame(header: camHdr, payload: metaPay)
        XCTAssertNotNil(parsedMeta?.meta)
        XCTAssertEqual(parsedMeta?.meta?.timestampUs, 123_456)
        XCTAssertEqual(parsedMeta?.meta?.gazedPanelId, 2)
        XCTAssertEqual(parsedMeta?.meta?.handHotZone, .cornerBR)
        XCTAssertEqual(parsedMeta?.meta?.recenterEpoch, 7)
        XCTAssertEqual(parsedMeta?.meta?.focalNorm ?? 0, 0.4811, accuracy: 1e-4)
        XCTAssertEqual(parsedMeta?.jpegData, Data([0xFF, 0xD8, 0xAA, 0xFF, 0xD9]))

        // Panel Carry & External Head Position packets
        let carryBeg = SpatialProtocol.panelCarryPacket(panelId: 1, phase: .begin, seq: 50)
        XCTAssertEqual(carryBeg.count, 16)
        XCTAssertEqual(carryBeg[2], SpatialProtocol.MsgType.panelCarry.rawValue)
        XCTAssertEqual(carryBeg[3], 1)
        XCTAssertEqual(carryBeg[4], 1)

        let carryUpd = SpatialProtocol.panelCarryPacket(panelId: 1, phase: .update, dxRight: 0.1, dyUp: -0.05, dzDepth: 0, seq: 51)
        XCTAssertEqual(carryUpd.count, 16 + 12)
        XCTAssertEqual(carryUpd[4], 2)

        let extPos = SpatialProtocol.externalHeadPosPacket(x: 0.2, y: 0.1, z: -0.3, confidence: 0.9, valid: true, resetOrigin: true, seq: 52)
        XCTAssertEqual(extPos.count, 16 + 16)
        XCTAssertEqual(extPos[2], SpatialProtocol.MsgType.externalHeadPos.rawValue)
        XCTAssertEqual(extPos[4], 3) // valid | resetOrigin

        let joints = (0..<21).map { SpatialProtocol.HandSkeletonJoint(u: Float($0) * 0.04, v: 0.5, confidence: 0.95) }
        let skel = SpatialProtocol.HandSkeletonPacketData(
            visible: true,
            hands: [SpatialProtocol.HandSkeletonHand(joints: joints, pinchRatio: 0.06, thumbConf: 0.92, indexConf: 0.95, stateCode: 2.0)]
        )
        let skelPkt = SpatialProtocol.handSkeletonPacket(skel, seq: 53)
        XCTAssertEqual(skelPkt.count, 16 + 4 + 268)
        XCTAssertEqual(skelPkt[2], SpatialProtocol.MsgType.handSkeleton.rawValue)
        XCTAssertEqual(skelPkt[4], 1) // visible
        XCTAssertEqual(skelPkt[16], 1) // 1 hand
    }
}
