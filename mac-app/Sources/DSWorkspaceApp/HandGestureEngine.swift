import CoreGraphics
import DSWorkspaceCore
import Foundation
import ImageIO
import QuartzCore
import Vision

/// Phase 3 First-Person AR Hand Gesture Engine powered by Apple Vision (`VNDetectHumanHandPoseRequest`)
/// running natively on the Apple Silicon Neural Engine (ANE) in ~6–12 ms per 640×480 camera frame.
/// Zero external ML models, zero glasses thermal load.
final class HandGestureEngine {
    struct Stats {
        let framesProcessed: UInt64
        let lastInferenceMs: Double
        let detectedHands: Int
        let gesture: SpatialProtocol.HandOverlayGesture
        let detail: String?
    }

    var onAction: ((HandGestureStateMachine.Action) -> Void)?
    var onOverlay: ((SpatialProtocol.HandOverlayState) -> Void)?
    var onStats: ((Stats) -> Void)?
    var preferredPanelProvider: (() -> UInt8)?

    private let visionQueue = DispatchQueue(label: "dev.dsworkspace.spatial.handvision", qos: .userInteractive)
    private let slotLock = NSLock()
    private var pendingFrame: SpatialProtocol.HandCameraFrame?
    private var isProcessing = false
    private var enabled = false

    private let stateMachine = HandGestureStateMachine()
    private let handPoseRequest: VNDetectHumanHandPoseRequest = {
        let req = VNDetectHumanHandPoseRequest()
        req.maximumHandCount = 2
        return req
    }()
    private var framesProcessed: UInt64 = 0
    private var lastOverlaySent = SpatialProtocol.HandOverlayState()
    private var lastLoggedGesture: SpatialProtocol.HandOverlayGesture = .none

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
                self.lastLoggedGesture = .none
                let empty = SpatialProtocol.HandOverlayState()
                self.lastOverlaySent = empty
                self.onOverlay?(empty)
            }
        }
    }

    /// Enqueues the latest JPEG frame from INMO Future's 16MP first-person camera.
    /// Overwrites any older unprocessed frame so hand-to-glass latency never accumulates.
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
            slotLock.unlock()

            processFrame(frame)
        }
    }

    private func processFrame(_ frame: SpatialProtocol.HandCameraFrame) {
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
        samples.reserveCapacity(min(2, observations.count))

        for obs in observations.prefix(2) {
            if let sample = extractHandSample(from: obs) {
                samples.append(sample)
            }
        }

        let preferredPanel = preferredPanelProvider?() ?? 0
        let now = CACurrentMediaTime()
        let out = stateMachine.step(hands: samples, timestamp: now, preferredPanelId: preferredPanel)

        for action in out.actions {
            onAction?(action)
        }

        // Send overlay updates whenever hands are visible or transitioning back to 0 (hide HUD cleanly)
        if out.overlay.count > 0 || lastOverlaySent.count > 0 {
            lastOverlaySent = out.overlay
            onOverlay?(out.overlay)
        }

        framesProcessed += 1
        let elapsedMs = (CACurrentMediaTime() - t0) * 1000.0
        let gestureChanged = (out.overlay.gesture != lastLoggedGesture)
        if gestureChanged {
            lastLoggedGesture = out.overlay.gesture
        }

        if framesProcessed == 1 || gestureChanged || (framesProcessed % 80 == 0) {
            var detail: String? = nil
            if let s = samples.first {
                detail = String(
                    format: "panel=%d pos=(%.2f,%.2f) scale=%.2f ratio=%.2f posture=%d open=%d",
                    out.overlay.targetPanel,
                    s.pinchPoint.x, s.pinchPoint.y,
                    s.palmScale, s.pinchRatio,
                    s.isPinchPostureValid ? 1 : 0,
                    s.isOpenPalm ? 1 : 0
                )
            }
            onStats?(Stats(
                framesProcessed: framesProcessed,
                lastInferenceMs: elapsedMs,
                detectedHands: samples.count,
                gesture: out.overlay.gesture,
                detail: detail
            ))
        }
    }

    private func decodeJPEG(_ data: Data) -> CGImage? {
        guard let src = CGImageSourceCreateWithData(data as CFData, nil) else { return nil }
        return CGImageSourceCreateImageAtIndex(src, 0, nil)
    }

    private func cgOrientation(fromDegrees deg: UInt16) -> CGImagePropertyOrientation {
        switch deg % 360 {
        case 90:  return .right
        case 180: return .down
        case 270: return .left
        default:  return .up
        }
    }

    private func extractHandSample(from obs: VNHumanHandPoseObservation) -> HandGestureStateMachine.HandSample? {
        guard let pts = try? obs.recognizedPoints(.all) else { return nil }
        guard let wrist = pts[.wrist], wrist.confidence > 0.35,
              let midMCP = pts[.middleMCP], midMCP.confidence > 0.35,
              let thumbTip = pts[.thumbTip], thumbTip.confidence > 0.40,
              let indexTip = pts[.indexTip], indexTip.confidence > 0.40 else {
            return nil
        }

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

        // Measure non-pinching fingertips relative to wrist to distinguish deliberate OK-pinch
        // from closed fists, relaxed typing/mouse hands, and side-profile 2D tip overlaps.
        var maxOtherExt: Float = 0
        var visibleOtherCount = 0
        var dMid: Float = 0
        var dRng: Float = 0
        var dLit: Float = 0
        if let midTip = pts[.middleTip], midTip.confidence > 0.38 {
            dMid = HandGestureStateMachine.Point2D(x: Float(midTip.location.x), y: Float(midTip.location.y)).distance(to: pWrist) / palmScale
            maxOtherExt = max(maxOtherExt, dMid)
            visibleOtherCount += 1
        }
        if let ringTip = pts[.ringTip], ringTip.confidence > 0.38 {
            dRng = HandGestureStateMachine.Point2D(x: Float(ringTip.location.x), y: Float(ringTip.location.y)).distance(to: pWrist) / palmScale
            maxOtherExt = max(maxOtherExt, dRng)
            visibleOtherCount += 1
        }
        if let littleTip = pts[.littleTip], littleTip.confidence > 0.38 {
            dLit = HandGestureStateMachine.Point2D(x: Float(littleTip.location.x), y: Float(littleTip.location.y)).distance(to: pWrist) / palmScale
            maxOtherExt = max(maxOtherExt, dLit)
            visibleOtherCount += 1
        }

        // Valid deliberate pinch posture (for ENGAGING a new pinch):
        //  - High tip confidence (rejects occluded back-of-hand hallucinated tip collapse)
        //  - Index tip clearly extended beyond the knuckle line (rejects tightly curled fists)
        //  - At least one non-pinching finger not tightly curled into palm (anti-fist gate)
        let tipsConfident = thumbTip.confidence >= 0.48 && indexTip.confidence >= 0.48
        let notCurledFist = (visibleOtherCount > 0) ? (maxOtherExt >= 1.05) : (pinchRatio < 0.24)
        let isPinchPostureValid = tipsConfident && dIndex >= 1.00 && notCurledFist

        // Open palm check: all 4 fingertips clearly extended away from wrist AND thumb open
        let isOpenPalm = (pinchRatio >= 0.65)
            && (dIndex >= 1.40) && (dMid >= 1.45) && (dRng >= 1.38) && (dLit >= 1.25)

        let avgConf = (wrist.confidence + midMCP.confidence + thumbTip.confidence + indexTip.confidence) * 0.25
        return HandGestureStateMachine.HandSample(
            pinchPoint: pinchPoint,
            palmCenter: palmCenter,
            palmScale: palmScale,
            pinchRatio: pinchRatio,
            isOpenPalm: isOpenPalm,
            isPinchPostureValid: isPinchPostureValid,
            confidence: avgConf
        )
    }
}
