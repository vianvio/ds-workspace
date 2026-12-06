import CoreGraphics
import DSWorkspaceCore
import Foundation
import ImageIO
import QuartzCore
import Vision

/// Phase 3 First-Person AR Hand Gesture Engine powered by Apple Vision (`VNDetectHumanHandPoseRequest`)
/// running natively on the Apple Silicon Neural Engine (ANE) in ~2–5 ms per 640×480 camera frame.
/// Zero external ML models, zero glasses thermal load.
final class HandGestureEngine {
    struct Stats {
        let framesProcessed: UInt64
        let lastInferenceMs: Double
        let detectedHands: Int
        let gesture: SpatialProtocol.HandOverlayGesture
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
        if framesProcessed == 1 || (framesProcessed % 40 == 0) || !out.actions.isEmpty {
            onStats?(Stats(
                framesProcessed: framesProcessed,
                lastInferenceMs: elapsedMs,
                detectedHands: samples.count,
                gesture: out.overlay.gesture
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
        guard let wrist = pts[.wrist], wrist.confidence > 0.30,
              let midMCP = pts[.middleMCP], midMCP.confidence > 0.30,
              let thumbTip = pts[.thumbTip], thumbTip.confidence > 0.35,
              let indexTip = pts[.indexTip], indexTip.confidence > 0.35 else {
            return nil
        }

        let pWrist = HandGestureStateMachine.Point2D(x: Float(wrist.location.x), y: Float(wrist.location.y))
        let pMidMCP = HandGestureStateMachine.Point2D(x: Float(midMCP.location.x), y: Float(midMCP.location.y))
        let pThumb = HandGestureStateMachine.Point2D(x: Float(thumbTip.location.x), y: Float(thumbTip.location.y))
        let pIndex = HandGestureStateMachine.Point2D(x: Float(indexTip.location.x), y: Float(indexTip.location.y))

        let palmScale = pWrist.distance(to: pMidMCP)
        guard palmScale > 0.03 else { return nil }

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

        // Open palm check: all 4 fingertips clearly extended away from wrist AND thumb open
        var isOpenPalm = false
        if pinchRatio >= 0.65,
           let midTip = pts[.middleTip], midTip.confidence > 0.40,
           let ringTip = pts[.ringTip], ringTip.confidence > 0.40,
           let littleTip = pts[.littleTip], littleTip.confidence > 0.40 {
            let dIdx = pIndex.distance(to: pWrist) / palmScale
            let dMid = HandGestureStateMachine.Point2D(x: Float(midTip.location.x), y: Float(midTip.location.y)).distance(to: pWrist) / palmScale
            let dRng = HandGestureStateMachine.Point2D(x: Float(ringTip.location.x), y: Float(ringTip.location.y)).distance(to: pWrist) / palmScale
            let dLit = HandGestureStateMachine.Point2D(x: Float(littleTip.location.x), y: Float(littleTip.location.y)).distance(to: pWrist) / palmScale
            if dIdx >= 1.40 && dMid >= 1.45 && dRng >= 1.38 && dLit >= 1.25 {
                isOpenPalm = true
            }
        }

        let avgConf = (wrist.confidence + midMCP.confidence + thumbTip.confidence + indexTip.confidence) * 0.25
        return HandGestureStateMachine.HandSample(
            pinchPoint: pinchPoint,
            palmCenter: palmCenter,
            palmScale: palmScale,
            pinchRatio: pinchRatio,
            isOpenPalm: isOpenPalm,
            confidence: avgConf
        )
    }
}
