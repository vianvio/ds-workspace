import Foundation

/// Binary protocol matching `glasses-spatial/src/cpp/spatial_protocol.h` (TCP port 27300).
public enum SpatialProtocol {
    public static let magic: UInt16 = 0x5344 // 'D', 'S'
    public static let defaultPort: UInt16 = 27300
    public static let headerSize: Int = 16

    public enum MsgType: UInt8 {
        case ping            = 0x01
        case pong            = 0x02
        case panelRecenter   = 0x10
        case panelTransform  = 0x11
        case panelState      = 0x12
        case panelPointer    = 0x13
        case panelRotate     = 0x14
        case workspaceLayout = 0x15
        case setRenderMode   = 0x16
        case panelCarry      = 0x17
        case videoConfig     = 0x20
        case videoFrame      = 0x21
        case audioConfig     = 0x22
        case audioData       = 0x23
        case setHandTracking = 0x30
        case handCameraFrame = 0x31
        case handOverlay     = 0x32
        case externalHeadPos = 0x33
        case handSkeleton    = 0x34
    }

    public enum PanelHotZone: UInt8, Equatable {
        case none       = 0
        case bottomMove = 1 // Quest 3 bottom grab bar -> move + carry while walking
        case cornerTL   = 2
        case cornerTR   = 3
        case cornerBL   = 4
        case cornerBR   = 5
        case borderLeft = 6
        case borderRight = 7
        case borderTop  = 8

        public var isResizeZone: Bool {
            switch self {
            case .cornerTL, .cornerTR, .cornerBL, .cornerBR, .borderLeft, .borderRight, .borderTop:
                return true
            default:
                return false
            }
        }
    }

    public enum PanelCarryPhase: UInt32, Equatable {
        case end    = 0
        case begin  = 1
        case update = 2
    }

    public struct CameraFrameMeta: Equatable {
        public let timestampUs: UInt64
        public let headQx: Float
        public let headQy: Float
        public let headQz: Float
        public let headQw: Float
        public let linAccX: Float
        public let linAccY: Float
        public let linAccZ: Float
        public let focalNorm: Float
        public let gazedPanelId: UInt8
        public let handHotZone: PanelHotZone
        public let recenterEpoch: UInt32

        public init(
            timestampUs: UInt64 = 0,
            headQx: Float = 0,
            headQy: Float = 0,
            headQz: Float = 0,
            headQw: Float = 1,
            linAccX: Float = 0,
            linAccY: Float = 0,
            linAccZ: Float = 0,
            focalNorm: Float = 0.4811,
            gazedPanelId: UInt8 = 0xFF,
            handHotZone: PanelHotZone = .none,
            recenterEpoch: UInt32 = 0
        ) {
            self.timestampUs = timestampUs
            self.headQx = headQx
            self.headQy = headQy
            self.headQz = headQz
            self.headQw = headQw
            self.linAccX = linAccX
            self.linAccY = linAccY
            self.linAccZ = linAccZ
            self.focalNorm = focalNorm
            self.gazedPanelId = gazedPanelId
            self.handHotZone = handHotZone
            self.recenterEpoch = recenterEpoch
        }
    }

    public struct HandCameraFrame: Equatable {
        public let seq: UInt32
        public let width: UInt16
        public let height: UInt16
        public let rotationDeg: UInt16
        public let flags: UInt16
        public let meta: CameraFrameMeta?
        public let jpegData: Data
    }

    public struct HandSkeletonJoint: Equatable {
        public var u: Float
        public var v: Float
        public var confidence: Float

        public init(u: Float = 0, v: Float = 0, confidence: Float = 0) {
            self.u = u
            self.v = v
            self.confidence = confidence
        }
    }

    public struct HandSkeletonHand: Equatable {
        /// Ordered 21 Vision joints:
        /// 0: wrist
        /// 1..4: thumb (CMC, MP, IP, Tip)
        /// 5..8: index (MCP, PIP, DIP, Tip)
        /// 9..12: middle (MCP, PIP, DIP, Tip)
        /// 13..16: ring (MCP, PIP, DIP, Tip)
        /// 17..20: little (MCP, PIP, DIP, Tip)
        public var joints: [HandSkeletonJoint]
        public var pinchRatio: Float
        public var thumbConf: Float
        public var indexConf: Float
        /// 0 = open/relaxed, 1 = near pinch, 2 = pinched active, 3 = open palm
        public var stateCode: Float

        public init(
            joints: [HandSkeletonJoint],
            pinchRatio: Float = 1.0,
            thumbConf: Float = 0.0,
            indexConf: Float = 0.0,
            stateCode: Float = 0.0
        ) {
            self.joints = joints
            self.pinchRatio = pinchRatio
            self.thumbConf = thumbConf
            self.indexConf = indexConf
            self.stateCode = stateCode
        }
    }

    public struct HandSkeletonPacketData: Equatable {
        public var visible: Bool
        public var hands: [HandSkeletonHand]

        public init(visible: Bool = true, hands: [HandSkeletonHand] = []) {
            self.visible = visible
            self.hands = hands
        }
    }

    public enum HandOverlayGesture: UInt8, Equatable {
        case none             = 0
        case hover            = 1
        case pinchDrag        = 2 // Grab bottom bar / move & walk-carry
        case twoHandScale     = 3 // Corner/border resize OR two-hand pinch zoom
        case openPalmRecenter = 4 // Single-hand open palm mode-toggle charge
        case twoPalmRecenter  = 5 // Two-hand open palm workspace recenter charge
        case lockedFeedback   = 6 // Brief lock/unlock status pulse
    }

    public struct HandOverlayState: Equatable {
        public var count: UInt8 = 0
        public var gesture: HandOverlayGesture = .none
        public var targetPanel: UInt8 = 0xFF
        public var progressPct: UInt8 = 0
        public var hand0U: Float = 0.5
        public var hand0V: Float = 0.5
        public var hand0Pinch: Float = 0.0
        public var hand1U: Float = 0.5
        public var hand1V: Float = 0.5
        public var hand1Pinch: Float = 0.0
        public var interactionLocked: Bool = false
        public var showChrome: Bool = true

        public init(
            count: UInt8 = 0,
            gesture: HandOverlayGesture = .none,
            targetPanel: UInt8 = 0xFF,
            progressPct: UInt8 = 0,
            hand0U: Float = 0.5,
            hand0V: Float = 0.5,
            hand0Pinch: Float = 0.0,
            hand1U: Float = 0.5,
            hand1V: Float = 0.5,
            hand1Pinch: Float = 0.0,
            interactionLocked: Bool = false,
            showChrome: Bool = true
        ) {
            self.count = count
            self.gesture = gesture
            self.targetPanel = targetPanel
            self.progressPct = progressPct
            self.hand0U = hand0U
            self.hand0V = hand0V
            self.hand0Pinch = hand0Pinch
            self.hand1U = hand1U
            self.hand1V = hand1V
            self.hand1Pinch = hand1Pinch
            self.interactionLocked = interactionLocked
            self.showChrome = showChrome
        }
    }

    public enum WorkspaceLayoutMode: UInt32, Equatable {
        case curvedArc   = 0
        case flatWall    = 1
        case alignCurrent = 2
    }

    public enum RenderMode: UInt32, Equatable {
        case fullHD1080p    = 0 // Native 1920x1080 binocular-same (2x horizontal sharpness)
        case openXR6DoF3D   = 1 // OpenXR SixDof stereo (960x1080 half-SBS + VIO parallax)
    }

    public struct PongTelemetry: Equatable {
        public let seq: UInt32
        public let flags: UInt32
        public let hoveredPanel: Int32
        public let headX: Float
        public let headY: Float
        public let headZ: Float
        public let yawRad: Float
        public let pitchRad: Float

        public var renderMode: RenderMode {
            (flags & 0x1) != 0 ? .openXR6DoF3D : .fullHD1080p
        }

        public var isFlatWallLayout: Bool {
            (flags & 0x2) != 0
        }

        public var isExternal6DoFActive: Bool {
            (flags & 0x4) != 0
        }
    }

    public static func pack(
        type: MsgType,
        panelId: UInt8 = 0,
        flags: UInt32 = 0,
        seq: UInt32 = 0,
        payload: Data = Data()
    ) -> Data {
        var out = Data(capacity: headerSize + payload.count)
        appendLE(&out, magic)
        out.append(type.rawValue)
        out.append(panelId)
        appendLE(&out, flags)
        appendLE(&out, UInt32(payload.count))
        appendLE(&out, seq)
        if !payload.isEmpty {
            out.append(payload)
        }
        return out
    }

    public static func pingPacket(seq: UInt32) -> Data {
        pack(type: .ping, seq: seq)
    }

    public static func recenterPacket(seq: UInt32) -> Data {
        pack(type: .panelRecenter, seq: seq)
    }

    public static func transformPacket(
        panelId: UInt8,
        dxRight: Float = 0,
        dyUp: Float = 0,
        dzDepth: Float = 0,
        scaleFactor: Float = 1.0,
        seq: UInt32 = 0
    ) -> Data {
        var payload = Data(capacity: 16)
        appendLE(&payload, dxRight.bitPattern)
        appendLE(&payload, dyUp.bitPattern)
        appendLE(&payload, dzDepth.bitPattern)
        appendLE(&payload, scaleFactor.bitPattern)
        return pack(type: .panelTransform, panelId: panelId, seq: seq, payload: payload)
    }

    public static func panelStatePacket(
        panelId: UInt8,
        visible: Bool,
        selected: Bool,
        clearVideo: Bool = false,
        aspectRatio: Float = 16.0 / 9.0,
        seq: UInt32 = 0
    ) -> Data {
        var payload = Data(capacity: 8)
        payload.append(visible ? 1 : 0)
        payload.append(selected ? 1 : 0)
        payload.append(0)
        payload.append(0)
        appendLE(&payload, aspectRatio.bitPattern)
        return pack(
            type: .panelState,
            panelId: panelId,
            flags: clearVideo ? 1 : 0,
            seq: seq,
            payload: payload
        )
    }

    public static func pointerPacket(panelId: UInt8, u: Float, v: Float, seq: UInt32 = 0) -> Data {
        var payload = Data(capacity: 8)
        appendLE(&payload, u.bitPattern)
        appendLE(&payload, v.bitPattern)
        return pack(type: .panelPointer, panelId: panelId, seq: seq, payload: payload)
    }

    public static func rotatePacket(
        panelId: UInt8,
        dYawRad: Float = 0,
        dPitchRad: Float = 0,
        dRollRad: Float = 0,
        resetToAligned: Bool = false,
        seq: UInt32 = 0
    ) -> Data {
        var payload = Data(capacity: 12)
        appendLE(&payload, dYawRad.bitPattern)
        appendLE(&payload, dPitchRad.bitPattern)
        appendLE(&payload, dRollRad.bitPattern)
        return pack(
            type: .panelRotate,
            panelId: panelId,
            flags: resetToAligned ? 1 : 0,
            seq: seq,
            payload: payload
        )
    }

    public static func workspaceLayoutPacket(mode: WorkspaceLayoutMode, seq: UInt32 = 0) -> Data {
        pack(type: .workspaceLayout, panelId: 0, flags: mode.rawValue, seq: seq)
    }

    public static func setRenderModePacket(mode: RenderMode, seq: UInt32 = 0) -> Data {
        pack(type: .setRenderMode, panelId: 0, flags: mode.rawValue, seq: seq)
    }

    public static func videoConfigPacket(
        panelId: UInt8,
        isHevc: Bool,
        width: UInt16,
        height: UInt16,
        csdAnnexB: Data,
        seq: UInt32 = 0
    ) -> Data {
        var payload = Data(capacity: 4 + csdAnnexB.count)
        appendLE(&payload, width)
        appendLE(&payload, height)
        payload.append(csdAnnexB)
        return pack(
            type: .videoConfig,
            panelId: panelId,
            flags: isHevc ? 1 : 0,
            seq: seq,
            payload: payload
        )
    }

    public static func videoFramePacket(
        panelId: UInt8,
        isKeyFrame: Bool,
        annexBData: Data,
        seq: UInt32 = 0
    ) -> Data {
        pack(
            type: .videoFrame,
            panelId: panelId,
            flags: isKeyFrame ? 1 : 0,
            seq: seq,
            payload: annexBData
        )
    }

    public static func audioConfigPacket(
        sampleRate: UInt32 = 48_000,
        channels: UInt16 = 2,
        bitsPerSample: UInt16 = 16,
        seq: UInt32 = 0
    ) -> Data {
        var payload = Data(capacity: 8)
        appendLE(&payload, sampleRate)
        appendLE(&payload, channels)
        appendLE(&payload, bitsPerSample)
        return pack(type: .audioConfig, panelId: 0, flags: 0, seq: seq, payload: payload)
    }

    public static func audioDataPacket(
        pcmData: Data,
        seq: UInt32 = 0
    ) -> Data {
        pack(type: .audioData, panelId: 0, flags: 0, seq: seq, payload: pcmData)
    }

    public static func setHandTrackingPacket(
        enabled: Bool,
        targetFps: UInt8 = 20,
        jpegQuality: UInt8 = 55,
        seq: UInt32 = 0
    ) -> Data {
        var payload = Data(capacity: 4)
        payload.append(targetFps)
        payload.append(jpegQuality)
        payload.append(0)
        payload.append(0)
        return pack(
            type: .setHandTracking,
            panelId: 0,
            flags: enabled ? 1 : 0,
            seq: seq,
            payload: payload
        )
    }

    public static func handOverlayPacket(
        _ state: HandOverlayState,
        seq: UInt32 = 0
    ) -> Data {
        var payload = Data(capacity: 28)
        payload.append(state.count)
        payload.append(state.gesture.rawValue)
        payload.append(state.targetPanel)
        payload.append(state.progressPct)
        appendLE(&payload, state.hand0U.bitPattern)
        appendLE(&payload, state.hand0V.bitPattern)
        appendLE(&payload, state.hand0Pinch.bitPattern)
        appendLE(&payload, state.hand1U.bitPattern)
        appendLE(&payload, state.hand1V.bitPattern)
        appendLE(&payload, state.hand1Pinch.bitPattern)
        var flags: UInt32 = 0
        if state.interactionLocked { flags |= 0x1 }
        if state.showChrome { flags |= 0x2 }
        return pack(type: .handOverlay, panelId: 0, flags: flags, seq: seq, payload: payload)
    }

    public static func panelCarryPacket(
        panelId: UInt8,
        phase: PanelCarryPhase,
        dxRight: Float = 0,
        dyUp: Float = 0,
        dzDepth: Float = 0,
        seq: UInt32 = 0
    ) -> Data {
        var payload = Data()
        if phase == .update {
            payload.reserveCapacity(12)
            appendLE(&payload, dxRight.bitPattern)
            appendLE(&payload, dyUp.bitPattern)
            appendLE(&payload, dzDepth.bitPattern)
        }
        return pack(type: .panelCarry, panelId: panelId, flags: phase.rawValue, seq: seq, payload: payload)
    }

    public static func externalHeadPosPacket(
        x: Float,
        y: Float,
        z: Float,
        confidence: Float,
        valid: Bool = true,
        resetOrigin: Bool = false,
        seq: UInt32 = 0
    ) -> Data {
        var payload = Data(capacity: 16)
        appendLE(&payload, x.bitPattern)
        appendLE(&payload, y.bitPattern)
        appendLE(&payload, z.bitPattern)
        appendLE(&payload, confidence.bitPattern)
        var flags: UInt32 = 0
        if valid { flags |= 0x1 }
        if resetOrigin { flags |= 0x2 }
        return pack(type: .externalHeadPos, panelId: 0, flags: flags, seq: seq, payload: payload)
    }

    public static func handSkeletonPacket(
        _ data: HandSkeletonPacketData,
        seq: UInt32 = 0
    ) -> Data {
        let clampedHands = Array(data.hands.prefix(2))
        var payload = Data(capacity: 4 + clampedHands.count * 268)
        payload.append(UInt8(clampedHands.count))
        payload.append(0)
        payload.append(0)
        payload.append(0)
        for hand in clampedHands {
            for i in 0..<21 {
                let j = i < hand.joints.count ? hand.joints[i] : HandSkeletonJoint()
                appendLE(&payload, j.u.bitPattern)
                appendLE(&payload, j.v.bitPattern)
                appendLE(&payload, j.confidence.bitPattern)
            }
            appendLE(&payload, hand.pinchRatio.bitPattern)
            appendLE(&payload, hand.thumbConf.bitPattern)
            appendLE(&payload, hand.indexConf.bitPattern)
            appendLE(&payload, hand.stateCode.bitPattern)
        }
        return pack(type: .handSkeleton, panelId: 0, flags: data.visible ? 1 : 0, seq: seq, payload: payload)
    }

    public static func parseHandCameraFrame(header: Data, payload: Data) -> HandCameraFrame? {
        guard header.count >= headerSize, payload.count > 8 else { return nil }
        let m = readUInt16LE(header, offset: 0)
        guard m == magic, header[2] == MsgType.handCameraFrame.rawValue else { return nil }
        let seq = readUInt32LE(header, offset: 12)
        let w = readUInt16LE(payload, offset: 0)
        let h = readUInt16LE(payload, offset: 2)
        let rot = readUInt16LE(payload, offset: 4)
        let flags = readUInt16LE(payload, offset: 6)

        if (flags & 0x1) != 0 {
            guard payload.count > 56 else { return nil }
            let tsLo = UInt64(readUInt32LE(payload, offset: 8))
            let tsHi = UInt64(readUInt32LE(payload, offset: 12))
            let tsUs = tsLo | (tsHi << 32)
            let qx = Float(bitPattern: readUInt32LE(payload, offset: 16))
            let qy = Float(bitPattern: readUInt32LE(payload, offset: 20))
            let qz = Float(bitPattern: readUInt32LE(payload, offset: 24))
            let qw = Float(bitPattern: readUInt32LE(payload, offset: 28))
            let ax = Float(bitPattern: readUInt32LE(payload, offset: 32))
            let ay = Float(bitPattern: readUInt32LE(payload, offset: 36))
            let az = Float(bitPattern: readUInt32LE(payload, offset: 40))
            let focalNorm = Float(bitPattern: readUInt32LE(payload, offset: 44))
            let gazedPanel = payload[48]
            let zoneRaw = payload[49]
            let recenterEpoch = readUInt32LE(payload, offset: 52)
            let meta = CameraFrameMeta(
                timestampUs: tsUs,
                headQx: qx,
                headQy: qy,
                headQz: qz,
                headQw: qw,
                linAccX: ax,
                linAccY: ay,
                linAccZ: az,
                focalNorm: focalNorm > 0.1 ? focalNorm : 0.4811,
                gazedPanelId: gazedPanel,
                handHotZone: PanelHotZone(rawValue: zoneRaw) ?? .none,
                recenterEpoch: recenterEpoch
            )
            let jpeg = payload.subdata(in: 56..<payload.count)
            return HandCameraFrame(seq: seq, width: w, height: h, rotationDeg: rot, flags: flags, meta: meta, jpegData: jpeg)
        } else {
            let jpeg = payload.subdata(in: 8..<payload.count)
            return HandCameraFrame(seq: seq, width: w, height: h, rotationDeg: rot, flags: flags, meta: nil, jpegData: jpeg)
        }
    }

    public static func parsePong(header: Data, payload: Data) -> PongTelemetry? {
        guard header.count >= headerSize, payload.count >= 24 else { return nil }
        let m = readUInt16LE(header, offset: 0)
        guard m == magic, header[2] == MsgType.pong.rawValue else { return nil }
        let flags = readUInt32LE(header, offset: 4)
        let seq = readUInt32LE(header, offset: 12)
        let hovered = Int32(bitPattern: readUInt32LE(payload, offset: 0))
        let hx = Float(bitPattern: readUInt32LE(payload, offset: 4))
        let hy = Float(bitPattern: readUInt32LE(payload, offset: 8))
        let hz = Float(bitPattern: readUInt32LE(payload, offset: 12))
        let yaw = Float(bitPattern: readUInt32LE(payload, offset: 16))
        let pitch = Float(bitPattern: readUInt32LE(payload, offset: 20))
        return PongTelemetry(
            seq: seq,
            flags: flags,
            hoveredPanel: hovered,
            headX: hx,
            headY: hy,
            headZ: hz,
            yawRad: yaw,
            pitchRad: pitch
        )
    }

    /// Converts VideoToolbox AVCC/HVCC length-prefixed NALUs into standard Annex-B start-code stream.
    public static func avccToAnnexB(_ avcc: Data, nalLengthFieldSize: Int = 4, prefixParameterSets: [Data] = []) -> Data {
        let startCode: [UInt8] = [0x00, 0x00, 0x00, 0x01]
        var out = Data(capacity: avcc.count + prefixParameterSets.count * 32 + 32)
        for ps in prefixParameterSets where !ps.isEmpty {
            out.append(contentsOf: startCode)
            out.append(ps)
        }
        guard nalLengthFieldSize == 4 || nalLengthFieldSize == 2 || nalLengthFieldSize == 1 else {
            return out
        }

        let bytes = [UInt8](avcc)
        var offset = 0
        while offset + nalLengthFieldSize <= bytes.count {
            var nalLen = 0
            for i in 0..<nalLengthFieldSize {
                nalLen = (nalLen << 8) | Int(bytes[offset + i])
            }
            offset += nalLengthFieldSize
            guard nalLen > 0, offset + nalLen <= bytes.count else { break }
            out.append(contentsOf: startCode)
            out.append(contentsOf: bytes[offset..<(offset + nalLen)])
            offset += nalLen
        }
        return out
    }

    public static func buildAnnexBCSD(parameterSets: [Data]) -> Data {
        let startCode: [UInt8] = [0x00, 0x00, 0x00, 0x01]
        var out = Data()
        for ps in parameterSets where !ps.isEmpty {
            out.append(contentsOf: startCode)
            out.append(ps)
        }
        return out
    }

    private static func appendLE(_ data: inout Data, _ value: UInt16) {
        var le = value.littleEndian
        withUnsafeBytes(of: &le) { data.append(contentsOf: $0) }
    }

    private static func appendLE(_ data: inout Data, _ value: UInt32) {
        var le = value.littleEndian
        withUnsafeBytes(of: &le) { data.append(contentsOf: $0) }
    }

    private static func readUInt16LE(_ data: Data, offset: Int) -> UInt16 {
        UInt16(data[offset]) | (UInt16(data[offset + 1]) << 8)
    }

    private static func readUInt32LE(_ data: Data, offset: Int) -> UInt32 {
        UInt32(data[offset])
            | (UInt32(data[offset + 1]) << 8)
            | (UInt32(data[offset + 2]) << 16)
            | (UInt32(data[offset + 3]) << 24)
    }
}
