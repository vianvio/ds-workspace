import Foundation

/// Pure, deterministic first-person AR hand gesture state machine.
/// Converts normalized 2D hand landmarks (from Apple Vision `VNDetectHumanHandPoseRequest` on the
/// INMO Future 16MP first-person camera) into smooth 6DoF spatial panel commands and AR HUD overlay state.
///
/// Gestures:
///   1. Single-hand Thumb+Index Pinch Drag: move locked 6DoF panel left/right/up/down, plus smooth Z-depth
///      push/pull when moving the pinched hand away/toward the face (`palmScale` delta).
///   2. Two-hand Simultaneous Pinch Zoom: smoothly scale the locked 6DoF panel larger/smaller by
///      spreading or bringing both pinched hands together.
///   3. Open-Palm Steady Hold (~0.9s centered): charge circular HUD ring and recenter all 6DoF panels.
public final class HandGestureStateMachine {
    public struct Point2D: Equatable {
        public var x: Float
        public var y: Float

        public init(x: Float, y: Float) {
            self.x = x
            self.y = y
        }

        public func distance(to other: Point2D) -> Float {
            hypot(x - other.x, y - other.y)
        }
    }

    /// Per-hand extracted metrics in Vision normalized coordinates (`x: 0 left..1 right`, `y: 0 bottom..1 top`).
    public struct HandSample: Equatable {
        public var pinchPoint: Point2D
        public var palmCenter: Point2D
        public var palmScale: Float      // distance(wrist, middleMCP), scale-invariant normalizer
        public var pinchRatio: Float     // distance(thumbTip, indexTip) / palmScale
        public var isOpenPalm: Bool      // all 4 fingers cleanly extended & not pinching
        public var confidence: Float

        public init(
            pinchPoint: Point2D,
            palmCenter: Point2D,
            palmScale: Float,
            pinchRatio: Float,
            isOpenPalm: Bool,
            confidence: Float = 1.0
        ) {
            self.pinchPoint = pinchPoint
            self.palmCenter = palmCenter
            self.palmScale = palmScale
            self.pinchRatio = pinchRatio
            self.isOpenPalm = isOpenPalm
            self.confidence = confidence
        }
    }

    public enum Action: Equatable {
        case transform(panelId: UInt8, dxRight: Float, dyUp: Float, dzDepth: Float, scaleFactor: Float)
        case recenter
    }

    public struct StepOutput: Equatable {
        public var actions: [Action]
        public var overlay: SpatialProtocol.HandOverlayState
    }

    public struct Config {
        public var minPalmScale: Float = 0.075
        public var pinchEngageRatio: Float = 0.38
        public var pinchReleaseRatio: Float = 0.52
        public var pinchEngageFrames: Int = 2
        public var positionSmoothAlpha: Float = 0.45
        public var depthSmoothAlpha: Float = 0.26
        public var spanSmoothAlpha: Float = 0.42
        public var dragGainX: Float = 2.40
        public var dragGainY: Float = 1.80
        public var depthGainZ: Float = 1.55
        public var depthDeadzoneLog: Float = 0.038
        public var dragDeadzoneMeters: Float = 0.0035
        public var scaleDeadzone: Float = 0.008
        public var openPalmHoldSeconds: Double = 0.90
        public var openPalmCooldownSeconds: Double = 2.50
        public var openPalmMaxMovePerFrame: Float = 0.032

        public init() {}
    }

    private struct TrackedHand {
        var id: Int
        var smoothedPinch: Point2D
        var smoothedScale: Float
        var pinchRatio: Float
        var pinchConsecutiveFrames: Int
        var isPinched: Bool
        var isOpenPalm: Bool
        var palmCenter: Point2D
        var lastSeenTime: Double
    }

    private enum Mode {
        case idle
        case singlePinchDrag(handId: Int, panelId: UInt8, anchorPos: Point2D, anchorScale: Float)
        case twoHandScale(handAId: Int, handBId: Int, panelId: UInt8, anchorSpan: Float)
    }

    public var config: Config
    private var nextTrackId: Int = 1
    private var tracked: [TrackedHand] = []
    private var mode: Mode = .idle

    // Open-palm steady hold state
    private var openPalmStartTime: Double?
    private var openPalmAnchor: Point2D?
    private var lastRecenterTime: Double = -100.0

    public init(config: Config = Config()) {
        self.config = config
    }

    public func reset() {
        tracked.removeAll()
        mode = .idle
        openPalmStartTime = nil
        openPalmAnchor = nil
    }

    /// Processes one frame of detected hands (`0..2` hands) at monotonic `timestamp` (seconds)
    /// and returns any 6DoF spatial actions plus the live AR HUD overlay state.
    public func step(
        hands rawHands: [HandSample],
        timestamp: Double,
        preferredPanelId: UInt8
    ) -> StepOutput {
        // Filter out tiny background noise hands or low-confidence detections
        let validHands = rawHands
            .filter { $0.palmScale >= config.minPalmScale && $0.confidence >= 0.35 }
            .prefix(2)

        updateTrackedHands(Array(validHands), timestamp: timestamp)

        var actions: [Action] = []
        var gesture: SpatialProtocol.HandOverlayGesture = tracked.isEmpty ? .none : .hover
        var targetPanel: UInt8 = preferredPanelId
        var progressPct: UInt8 = 0

        let pinchedHands = tracked.filter { $0.isPinched }

        if pinchedHands.count >= 2 {
            // Cancel open-palm charge whenever pinching
            openPalmStartTime = nil
            openPalmAnchor = nil

            let h0 = pinchedHands[0]
            let h1 = pinchedHands[1]
            let rawSpan = max(0.05, h0.smoothedPinch.distance(to: h1.smoothedPinch))
            gesture = .twoHandScale

            switch mode {
            case .twoHandScale(let aId, let bId, let pid, let prevSpan)
                where (aId == h0.id && bId == h1.id) || (aId == h1.id && bId == h0.id):
                targetPanel = pid
                let smoothedSpan = prevSpan + config.spanSmoothAlpha * (rawSpan - prevSpan)
                let ratio = smoothedSpan / max(0.05, prevSpan)
                if abs(ratio - 1.0) >= config.scaleDeadzone {
                    let clamped = max(0.88, min(1.14, ratio))
                    actions.append(.transform(panelId: pid, dxRight: 0, dyUp: 0, dzDepth: 0, scaleFactor: clamped))
                    mode = .twoHandScale(handAId: h0.id, handBId: h1.id, panelId: pid, anchorSpan: smoothedSpan)
                } else {
                    mode = .twoHandScale(handAId: h0.id, handBId: h1.id, panelId: pid, anchorSpan: prevSpan)
                }
            case .singlePinchDrag(_, let pid, _, _):
                // Preserve the panel the user was already holding!
                targetPanel = pid
                mode = .twoHandScale(handAId: h0.id, handBId: h1.id, panelId: pid, anchorSpan: rawSpan)
            case .idle, .twoHandScale:
                targetPanel = preferredPanelId
                mode = .twoHandScale(handAId: h0.id, handBId: h1.id, panelId: preferredPanelId, anchorSpan: rawSpan)
            }
        } else if pinchedHands.count == 1 {
            openPalmStartTime = nil
            openPalmAnchor = nil

            let h = pinchedHands[0]
            gesture = .pinchDrag

            switch mode {
            case .singlePinchDrag(let hid, let pid, let anchorPos, let anchorScale) where hid == h.id:
                targetPanel = pid
                let dxMeters = (h.smoothedPinch.x - anchorPos.x) * config.dragGainX
                let dyMeters = (h.smoothedPinch.y - anchorPos.y) * config.dragGainY
                let logScaleRatio = logf(max(0.02, anchorScale) / max(0.02, h.smoothedScale))

                var emitDx: Float = 0
                var emitDy: Float = 0
                var emitDz: Float = 0
                var newAnchorPos = anchorPos
                var newAnchorScale = anchorScale

                if hypot(dxMeters, dyMeters) >= config.dragDeadzoneMeters {
                    emitDx = max(-0.28, min(0.28, dxMeters))
                    emitDy = max(-0.24, min(0.24, dyMeters))
                    newAnchorPos = h.smoothedPinch
                }
                if abs(logScaleRatio) >= config.depthDeadzoneLog {
                    emitDz = max(-0.22, min(0.22, logScaleRatio * config.depthGainZ))
                    newAnchorScale = h.smoothedScale
                }

                if emitDx != 0 || emitDy != 0 || emitDz != 0 {
                    actions.append(.transform(
                        panelId: pid,
                        dxRight: emitDx,
                        dyUp: emitDy,
                        dzDepth: emitDz,
                        scaleFactor: 1.0
                    ))
                }
                mode = .singlePinchDrag(handId: hid, panelId: pid, anchorPos: newAnchorPos, anchorScale: newAnchorScale)

            case .twoHandScale(_, _, let pid, _):
                // Smoothly downgrade from 2-hand scale to 1-hand drag on the SAME panel without jumping
                targetPanel = pid
                mode = .singlePinchDrag(
                    handId: h.id,
                    panelId: pid,
                    anchorPos: h.smoothedPinch,
                    anchorScale: h.smoothedScale
                )

            case .idle, .singlePinchDrag:
                targetPanel = preferredPanelId
                mode = .singlePinchDrag(
                    handId: h.id,
                    panelId: preferredPanelId,
                    anchorPos: h.smoothedPinch,
                    anchorScale: h.smoothedScale
                )
            }
        } else {
            mode = .idle
            // Check Open-Palm Steady Hold -> Recenter (requires 1 open palm held steady near center)
            if tracked.count == 1,
               let h = tracked.first,
               h.isOpenPalm,
               h.smoothedScale >= 0.10,
               h.palmCenter.x >= 0.22 && h.palmCenter.x <= 0.78,
               h.palmCenter.y >= 0.22 && h.palmCenter.y <= 0.78,
               (timestamp - lastRecenterTime) >= config.openPalmCooldownSeconds {
                if let startT = openPalmStartTime, let anchor = openPalmAnchor {
                    if h.palmCenter.distance(to: anchor) > config.openPalmMaxMovePerFrame * 2.4 {
                        // Hand moved too much -> restart hold timer cleanly
                        openPalmStartTime = timestamp
                        openPalmAnchor = h.palmCenter
                        gesture = .openPalmRecenter
                        progressPct = 0
                    } else {
                        let elapsed = timestamp - startT
                        let frac = max(0.0, min(1.0, elapsed / config.openPalmHoldSeconds))
                        gesture = .openPalmRecenter
                        progressPct = UInt8((frac * 100.0).rounded())
                        if elapsed >= config.openPalmHoldSeconds {
                            actions.append(.recenter)
                            lastRecenterTime = timestamp
                            openPalmStartTime = nil
                            openPalmAnchor = nil
                            progressPct = 100
                        }
                    }
                } else {
                    openPalmStartTime = timestamp
                    openPalmAnchor = h.palmCenter
                    gesture = .openPalmRecenter
                    progressPct = 0
                }
            } else {
                openPalmStartTime = nil
                openPalmAnchor = nil
            }
        }

        let overlay = buildOverlay(gesture: gesture, targetPanel: targetPanel, progressPct: progressPct)
        return StepOutput(actions: actions, overlay: overlay)
    }

    // MARK: - Nearest-Neighbor Multi-Hand Tracking + Pinch Hysteresis

    private func updateTrackedHands(_ samples: [HandSample], timestamp: Double) {
        if samples.isEmpty {
            tracked.removeAll()
            return
        }

        var usedPrev = Set<Int>()
        var updated: [TrackedHand] = []

        for s in samples {
            // Find closest previous tracked hand within generous motion radius
            var bestIdx: Int?
            var bestDist: Float = 0.28
            for (idx, prev) in tracked.enumerated() where !usedPrev.contains(idx) {
                let d = s.pinchPoint.distance(to: prev.smoothedPinch)
                if d < bestDist {
                    bestDist = d
                    bestIdx = idx
                }
            }

            if let idx = bestIdx {
                usedPrev.insert(idx)
                var prev = tracked[idx]
                let aP = config.positionSmoothAlpha
                let aS = config.depthSmoothAlpha
                prev.smoothedPinch = Point2D(
                    x: prev.smoothedPinch.x + aP * (s.pinchPoint.x - prev.smoothedPinch.x),
                    y: prev.smoothedPinch.y + aP * (s.pinchPoint.y - prev.smoothedPinch.y)
                )
                prev.smoothedScale = prev.smoothedScale + aS * (s.palmScale - prev.smoothedScale)
                prev.pinchRatio = s.pinchRatio
                prev.isOpenPalm = s.isOpenPalm
                prev.palmCenter = s.palmCenter
                prev.lastSeenTime = timestamp

                if prev.isPinched {
                    if s.pinchRatio > config.pinchReleaseRatio {
                        prev.isPinched = false
                        prev.pinchConsecutiveFrames = 0
                    }
                } else {
                    if s.pinchRatio < config.pinchEngageRatio {
                        prev.pinchConsecutiveFrames += 1
                        if prev.pinchConsecutiveFrames >= config.pinchEngageFrames {
                            prev.isPinched = true
                        }
                    } else {
                        prev.pinchConsecutiveFrames = 0
                    }
                }
                updated.append(prev)
            } else {
                let id = nextTrackId
                nextTrackId += 1
                let initFrames = (s.pinchRatio < config.pinchEngageRatio) ? 1 : 0
                let initPinched = (initFrames >= config.pinchEngageFrames)
                updated.append(TrackedHand(
                    id: id,
                    smoothedPinch: s.pinchPoint,
                    smoothedScale: s.palmScale,
                    pinchRatio: s.pinchRatio,
                    pinchConsecutiveFrames: initFrames,
                    isPinched: initPinched,
                    isOpenPalm: s.isOpenPalm,
                    palmCenter: s.palmCenter,
                    lastSeenTime: timestamp
                ))
            }
        }

        // Keep deterministic left-to-right ordering for overlay slots
        updated.sort { $0.smoothedPinch.x < $1.smoothedPinch.x }
        tracked = updated
    }

    private func buildOverlay(
        gesture: SpatialProtocol.HandOverlayGesture,
        targetPanel: UInt8,
        progressPct: UInt8
    ) -> SpatialProtocol.HandOverlayState {
        var ov = SpatialProtocol.HandOverlayState()
        ov.count = UInt8(min(2, tracked.count))
        ov.gesture = gesture
        ov.targetPanel = targetPanel
        ov.progressPct = progressPct

        func mapToDisplay(_ pt: Point2D) -> (Float, Float) {
            // Map the ergonomic central ~55°x42° of the 92°x76° camera into [0.05, 0.95] of the waveguide
            // so the ring follows naturally while staying visible at comfortable chest height.
            let u = max(0.04, min(0.96, 0.5 + (pt.x - 0.5) * 1.75))
            let v = max(0.05, min(0.95, 0.5 + (pt.y - 0.5) * 1.75))
            return (u, v)
        }

        func pinchVisual(_ h: TrackedHand) -> Float {
            if h.isPinched { return 1.0 }
            let raw = (0.64 - h.pinchRatio) / (0.64 - config.pinchEngageRatio)
            return max(0.0, min(0.85, raw))
        }

        if tracked.count >= 1 {
            let (u, v) = mapToDisplay(tracked[0].smoothedPinch)
            ov.hand0U = u
            ov.hand0V = v
            ov.hand0Pinch = pinchVisual(tracked[0])
        }
        if tracked.count >= 2 {
            let (u, v) = mapToDisplay(tracked[1].smoothedPinch)
            ov.hand1U = u
            ov.hand1V = v
            ov.hand1Pinch = pinchVisual(tracked[1])
        }
        return ov
    }
}
