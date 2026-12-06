import CoreGraphics
import DSWorkspaceCore
import Foundation
import ImageIO
import QuartzCore
import Vision

/// Unified Mac-Offloaded Spatial Vision Pipeline (Plan A2):
/// Consumes ONE single 30fps Camera2 JPEG + 200Hz IMU stream from INMO Future and runs
/// BOTH engines off the same decoded frame on Apple Silicon (zero glasses camera conflict,
/// zero glasses SLAM heat):
///  1. Apple Vision ANE (`VNDetectHumanHandPoseRequest`) -> Always-on Quest 3 hand interaction
///     (Bottom Grab Carry-While-Walking, Corner/Border Resize, Open-Palm Mode Toggle, Dual-Palm Recenter)
///  2. `MacSpatialVIOEngine` (Hand-Masked, Rotation-Compensated KLT + IMU 6DoF) -> streams
///     smooth world-frame 6DoF head position `(x, y, z)` back to glasses at 30Hz!
final class HandGestureEngine {
    struct Stats {
        let framesProcessed: UInt64
        let lastInferenceMs: Double
        let detectedHands: Int
        let gesture: SpatialProtocol.HandOverlayGesture
        let vioPos: MacSpatialVIOEngine.Vec3?
        let vioInliers: Int
        let interactionLocked: Bool
        let detail: String?
    }

    var onAction: ((HandGestureStateMachine.Action) -> Void)?
    var onOverlay: ((SpatialProtocol.HandOverlayState) -> Void)?
    var onHeadPose: ((MacSpatialVIOEngine.PoseOutput) -> Void)?
    var onStats: ((Stats) -> Void)?
    var preferredPanelProvider: (() -> UInt8)?

    private let visionQueue = DispatchQueue(label: "dev.dsworkspace.spatial.handvision", qos: .userInteractive)
    private let slotLock = NSLock()
    private var pendingFrame: SpatialProtocol.HandCameraFrame?
    private var isProcessing = false
    private var enabled = false
    private var vioEnabled = true

    private let stateMachine = HandGestureStateMachine()
    private let vioEngine = MacSpatialVIOEngine()
    private let handPoseRequest: VNDetectHumanHandPoseRequest = {
        let req = VNDetectHumanHandPoseRequest()
        req.maximumHandCount = 2
        return req
    }()

    // Reusable 240x135 grayscale scratch buffers for sub-millisecond Mac VIO extraction
    private let vioWidth = 240
    private let vioHeight = 135
    private var grayBytes: [UInt8]
    private var lumaFloats: [Float]
    private let grayColorSpace = CGColorSpaceCreateDeviceGray()

    private var framesProcessed: UInt64 = 0
    private var lastOverlaySent = SpatialProtocol.HandOverlayState()
    private var lastLoggedGesture: SpatialProtocol.HandOverlayGesture = .none

    init() {
        grayBytes = [UInt8](repeating: 0, count: 240 * 135)
        lumaFloats = [Float](repeating: 0, count: 240 * 135)
    }

    var isInteractionLocked: Bool {
        slotLock.lock()
        defer { slotLock.unlock() }
        return stateMachine.interactionLocked
    }

    func setVioEnabled(_ on: Bool) {
        slotLock.lock()
        vioEnabled = on
        slotLock.unlock()
        if !on {
            visionQueue.async { [weak self] in
                self?.vioEngine.reset(clearPosition: true)
            }
        }
    }

    func setInteractionLocked(_ locked: Bool) {
        visionQueue.async { [weak self] in
            guard let self else { return }
            self.stateMachine.setInteractionLocked(locked)
            var ov = self.lastOverlaySent
            ov.interactionLocked = locked
            ov.showChrome = !locked
            ov.gesture = .lockedFeedback
            self.lastOverlaySent = ov
            self.onOverlay?(ov)
        }
    }

    func setEnabled(_ on: Bool) {
        slotLock.lock()
        enabled = on
        if !on {
            pendingFrame = nil
        }
        slotLock.unlock()

        if !on {
            visionQueue.async { [weak self] in
                guard let self else { return }
                self.stateMachine.reset()
                self.vioEngine.reset(clearPosition: true)
                self.lastLoggedGesture = .none
                let empty = SpatialProtocol.HandOverlayState()
                self.lastOverlaySent = empty
                self.onOverlay?(empty)
            }
        }
    }

    /// Enqueues the latest JPEG + IMU metadata frame from INMO Future's 16MP first-person camera.
    /// Overwrites any older unprocessed frame so latency never accumulates.
    func enqueueCameraFrame(_ frame: SpatialProtocol.HandCameraFrame) {
        slotLock.lock()
        guard enabled else {
            slotLock.unlock()
            return
        }
        pendingFrame = frame
        if isProcessing {
            slotLock.unlock()
            return
        }
        isProcessing = true
        slotLock.unlock()

        visionQueue.async { [weak self] in
            self?.drainLoop()
        }
    }

    private func drainLoop() {
        while true {
            slotLock.lock()
            guard enabled, let frame = pendingFrame else {
                isProcessing = false
                slotLock.unlock()
                return
            }
            pendingFrame = nil
            let runVio = vioEnabled
            slotLock.unlock()

            processFrame(frame, runVio: runVio)
        }
    }

    private func processFrame(_ frame: SpatialProtocol.HandCameraFrame, runVio: Bool) {
        let t0 = CACurrentMediaTime()

        guard let cgImage = decodeJPEG(frame.jpegData) else { return }
        let orientation = cgOrientation(fromDegrees: frame.rotationDeg)
        let handler = VNImageRequestHandler(cgImage: cgImage, orientation: orientation, options: [:])

        do {
            try handler.perform([handPoseRequest])
        } catch {
            return
        }

        let observations = handPoseRequest.results ?? []
        var samples: [HandGestureStateMachine.HandSample] = []
        var handMasks: [MacSpatialVIOEngine.NormRect] = []
        samples.reserveCapacity(min(2, observations.count))
        handMasks.reserveCapacity(min(2, observations.count))

        for obs in observations.prefix(2) {
            if let (sample, maskRect) = extractHandSampleAndMask(from: obs) {
                samples.append(sample)
                handMasks.append(maskRect)
            }
        }

        let now = CACurrentMediaTime()

        // 1. Mac-Offloaded Visual-Inertial 6DoF Position Estimation (masked against moving hands!)
        var vioOut: MacSpatialVIOEngine.PoseOutput?
        if runVio, let meta = frame.meta, extractLuma(from: cgImage) {
            let tsSec = meta.timestampUs > 0 ? (Double(meta.timestampUs) * 1e-6) : now
            let rot = MacSpatialVIOEngine.Quat(x: meta.headQx, y: meta.headQy, z: meta.headQz, w: meta.headQw)
            let acc = MacSpatialVIOEngine.Vec3(meta.linAccX, meta.linAccY, meta.linAccZ)
            let out = vioEngine.processFrame(
                luma: lumaFloats,
                width: vioWidth,
                height: vioHeight,
                focalNorm: meta.focalNorm,
                headRot: rot,
                linAccWorld: acc,
                timestampSec: tsSec,
                recenterEpoch: meta.recenterEpoch,
                exclusionRects: handMasks
            )
            vioOut = out
            onHeadPose?(out)
        }

        // 2. Quest 3 Hot-Zone Spatial Hand Interaction State Machine
        let preferredPanel: UInt8
        if let meta = frame.meta, meta.gazedPanelId < 4 {
            preferredPanel = meta.gazedPanelId
        } else {
            preferredPanel = preferredPanelProvider?() ?? 0
        }
        let hotZone = frame.meta?.handHotZone ?? .bottomMove

        let out = stateMachine.step(
            hands: samples,
            timestamp: now,
            preferredPanelId: preferredPanel,
            hotZone: hotZone
        )

        for action in out.actions {
            onAction?(action)
        }

        if out.overlay != lastOverlaySent || out.overlay.count > 0 || out.overlay.gesture == .lockedFeedback {
            lastOverlaySent = out.overlay
            onOverlay?(out.overlay)
        }

        framesProcessed += 1
        let elapsedMs = (CACurrentMediaTime() - t0) * 1000.0
        let gestureChanged = (out.overlay.gesture != lastLoggedGesture)
        lastLoggedGesture = out.overlay.gesture

        if framesProcessed == 1 || (framesProcessed % 45 == 0) || gestureChanged {
            var parts: [String] = []
            parts.append("zone=\(hotZone.rawValue)")
            if let v = vioOut {
                parts.append(String(
                    format: "vio=(%.2f,%.2f,%.2f) feat=%d inl=%d anc=%d",
                    v.position.x, v.position.y, v.position.z, v.detectedFeatures, v.inlierCount, v.isAnchorLocked ? 1 : 0
                ))
            }
            if let s = samples.first {
                parts.append(String(
                    format: "hand=(%.2f,%.2f) ratio=%.2f palm=%d",
                    s.pinchPoint.x, s.pinchPoint.y, s.pinchRatio, s.isOpenPalm ? 1 : 0
                ))
            }
            onStats?(Stats(
                framesProcessed: framesProcessed,
                lastInferenceMs: elapsedMs,
                detectedHands: samples.count,
                gesture: out.overlay.gesture,
                vioPos: vioOut?.position,
                vioInliers: vioOut?.inlierCount ?? 0,
                interactionLocked: stateMachine.interactionLocked,
                detail: parts.joined(separator: " | ")
            ))
        }
    }

    private func decodeJPEG(_ data: Data) -> CGImage? {
        guard let src = CGImageSourceCreateWithData(data as CFData, nil) else { return nil }
        return CGImageSourceCreateImageAtIndex(src, 0, nil)
    }

    private func extractLuma(from cgImage: CGImage) -> Bool {
        let w = vioWidth
        let h = vioHeight
        let ok = grayBytes.withUnsafeMutableBytes { raw -> Bool in
            guard let base = raw.baseAddress else { return false }
            guard let ctx = CGContext(
                data: base,
                width: w,
                height: h,
                bitsPerComponent: 8,
                bytesPerRow: w,
                space: grayColorSpace,
                bitmapInfo: CGImageAlphaInfo.none.rawValue
            ) else { return false }
            ctx.interpolationQuality = .low
            ctx.draw(cgImage, in: CGRect(x: 0, y: 0, width: w, height: h))
            return true
        }
        guard ok else { return false }
        let n = w * h
        grayBytes.withUnsafeBufferPointer { src in
            lumaFloats.withUnsafeMutableBufferPointer { dst in
                for i in 0..<n {
                    dst[i] = Float(src[i])
                }
            }
        }
        return true
    }

    private func cgOrientation(fromDegrees deg: UInt16) -> CGImagePropertyOrientation {
        switch deg % 360 {
        case 90:  return .right
        case 180: return .down
        case 270: return .left
        default:  return .up
        }
    }

    private func extractHandSampleAndMask(
        from obs: VNHumanHandPoseObservation
    ) -> (HandGestureStateMachine.HandSample, MacSpatialVIOEngine.NormRect)? {
        guard let pts = try? obs.recognizedPoints(.all) else { return nil }
        guard let wrist = pts[.wrist], wrist.confidence > 0.25,
              let midMCP = pts[.middleMCP], midMCP.confidence > 0.25,
              let thumbTip = pts[.thumbTip], thumbTip.confidence > 0.30,
              let indexTip = pts[.indexTip], indexTip.confidence > 0.30 else {
            return nil
        }

        // Compute padded top-down normalized bounding box for VIO hand masking!
        // Note: Vision Y is bottom-up (0=bottom, 1=top), whereas VIO luma Y is top-down (0=top, 1=bottom).
        var minX: Float = 1.0, maxX: Float = 0.0
        var minYTop: Float = 1.0, maxYTop: Float = 0.0
        for (_, pt) in pts where pt.confidence > 0.20 {
            let x = Float(pt.location.x)
            let yTop = 1.0 - Float(pt.location.y)
            if x < minX { minX = x }
            if x > maxX { maxX = x }
            if yTop < minYTop { minYTop = yTop }
            if yTop > maxYTop { maxYTop = yTop }
        }
        let pad: Float = 0.08
        let maskRect = MacSpatialVIOEngine.NormRect(
            minX: max(0, minX - pad),
            minY: max(0, minYTop - pad),
            maxX: min(1, maxX + pad),
            maxY: min(1, maxYTop + pad)
        )

        let pWrist = HandGestureStateMachine.Point2D(x: Float(wrist.location.x), y: Float(wrist.location.y))
        let pMidMCP = HandGestureStateMachine.Point2D(x: Float(midMCP.location.x), y: Float(midMCP.location.y))
        let pThumb = HandGestureStateMachine.Point2D(x: Float(thumbTip.location.x), y: Float(thumbTip.location.y))
        let pIndex = HandGestureStateMachine.Point2D(x: Float(indexTip.location.x), y: Float(indexTip.location.y))

        let palmScale = pWrist.distance(to: pMidMCP)
        guard palmScale > 0.035 else { return nil }

        let pinchPoint = HandGestureStateMachine.Point2D(
            x: 0.5 * (pThumb.x + pIndex.x),
            y: 0.5 * (pThumb.y + pIndex.y)
        )
        let palmCenter = HandGestureStateMachine.Point2D(
            x: 0.5 * (pWrist.x + pMidMCP.x),
            y: 0.5 * (pWrist.y + pMidMCP.y)
        )
        let pinchDist = pThumb.distance(to: pIndex)
        let pinchRatio = pinchDist / palmScale
        let dIndex = pIndex.distance(to: pWrist) / palmScale

        var dMid: Float = 0
        var dRng: Float = 0
        var dLit: Float = 0
        if let midTip = pts[.middleTip], midTip.confidence > 0.35 {
            dMid = HandGestureStateMachine.Point2D(x: Float(midTip.location.x), y: Float(midTip.location.y)).distance(to: pWrist) / palmScale
        }
        if let ringTip = pts[.ringTip], ringTip.confidence > 0.35 {
            dRng = HandGestureStateMachine.Point2D(x: Float(ringTip.location.x), y: Float(ringTip.location.y)).distance(to: pWrist) / palmScale
        }
        if let littleTip = pts[.littleTip], littleTip.confidence > 0.35 {
            dLit = HandGestureStateMachine.Point2D(x: Float(littleTip.location.x), y: Float(littleTip.location.y)).distance(to: pWrist) / palmScale
        }

        let isPinchPostureValid = dIndex >= 0.72
        let isOpenPalm = (pinchRatio >= 0.65)
            && (dIndex >= 1.40) && (dMid >= 1.45) && (dRng >= 1.38) && (dLit >= 1.25)

        let avgConf = (wrist.confidence + midMCP.confidence + thumbTip.confidence + indexTip.confidence) * 0.25
        let sample = HandGestureStateMachine.HandSample(
            pinchPoint: pinchPoint,
            palmCenter: palmCenter,
            palmScale: palmScale,
            pinchRatio: pinchRatio,
            isOpenPalm: isOpenPalm,
            isPinchPostureValid: isPinchPostureValid,
            confidence: avgConf
        )
        return (sample, maskRect)
    }
}
