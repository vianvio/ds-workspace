import Foundation

/// Pure, deterministic first-person AR hand gesture state machine.
/// Converts normalized 2D hand landmarks (from Apple Vision `VNDetectHumanHandPoseRequest` on the
/// INMO Future 16MP first-person camera) into smooth 6DoF spatial panel commands and AR HUD overlay state.
///
/// Gestures (strictly decoupled, one unambiguous gesture per axis):
///   1. Single-hand Thumb+Index Pinch Drag (`🤏`): PURE smooth XY 3D movement locked to the active panel
///      (1:1 visually coupled to the AR hand ring, zero fighting Z-depth foreshortening, with 220ms
///      occlusion grace hold so brief detection drops never switch or drop the grabbed screen).
///   2. Two-hand Simultaneous Pinch Zoom (`🤏🤏`): smoothly scale the locked 6DoF panel larger/smaller by
///      spreading or bringing both pinched hands together.
///   3. Open-Palm Steady Hold (`🖐️`, ~1.0s centered): charge circular HUD ring and recenter all 6DoF panels.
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
        public var palmScale: Float       // distance(wrist, middleMCP), scale-invariant normalizer
        public var pinchRatio: Float      // distance(thumbTip, indexTip) / palmScale
        public var isOpenPalm: Bool       // all 4 fingers cleanly extended & not pinching
        public var isPinchPostureValid: Bool // anti-fist / finger-extension gate for engaging a new pinch
        public var confidence: Float

        public init(
            pinchPoint: Point2D,
            palmCenter: Point2D,
            palmScale: Float,
            pinchRatio: Float,
            isOpenPalm: Bool,
            isPinchPostureValid: Bool = true,
            confidence: Float = 1.0
        ) {
            self.pinchPoint = pinchPoint
            self.palmCenter = palmCenter
            self.palmScale = palmScale
            self.pinchRatio = pinchRatio
            self.isOpenPalm = isOpenPalm
            self.isPinchPostureValid = isPinchPostureValid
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
        /// Ignore hands resting on desk/keyboard (bottom 20% of camera frame) when engaging a new pinch.
        public var minInteractY: Float = 0.20
        public var pinchEngageRatio: Float = 0.26
        public var pinchReleaseRatio: Float = 0.44
        public var pinchEngageFrames: Int = 2
        /// Hold active pinch lock through brief Vision occlusion/blur dropouts (seconds).
        public var holdGraceSeconds: Double = 0.28
        /// Hold hovering hand cursor briefly across 1..3 motion-blur frames to eliminate ring flicker.
        public var hoverGraceSeconds: Double = 0.14
        public var positionSmoothAlpha: Float = 0.55
        public var depthSmoothAlpha: Float = 0.24
        public var spanSmoothAlpha: Float = 0.42
        /// 1:1 visual coupling with the AR hand ring at default 1.85m screen distance (`31°` H / `17.7°` V FoV).
        public var dragGainX: Float = 1.80
        public var dragGainY: Float = 1.05
        /// Disabled by default: 2D wide-angle foreshortening during lateral drag makes monocular palmScale
        /// Z-depth fight XY dragging. Keep single-hand pinch purely XY for rock-solid manipulation.
        public var enableSingleHandDepth: Bool = false
        public var depthGainZ: Float = 1.20
        public var depthDeadzoneLog: Float = 0.055
        public var dragDeadzoneMeters: Float = 0.003
        public var scaleDeadzone: Float = 0.010
        public var minTwoHandSpan: Float = 0.08
        public var openPalmHoldSeconds: Double = 1.00
        public var openPalmCooldownSeconds: Double = 2.80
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
        var isOccluded: Bool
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
            .filter { $0.palmScale >= config.minPalmScale && $0.confidence >= 0.28 }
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
            let rawSpan = h0.smoothedPinch.distance(to: h1.smoothedPinch)
            let anyOccluded = h0.isOccluded || h1.isOccluded
            gesture = .twoHandScale

            switch mode {
            case .twoHandScale(let aId, let bId, let pid, let prevSpan)
                where (aId == h0.id && bId == h1.id) || (aId == h1.id && bId == h0.id):
                targetPanel = pid
                if anyOccluded || rawSpan < config.minTwoHandSpan {
                    mode = .twoHandScale(handAId: h0.id, handBId: h1.id, panelId: pid, anchorSpan: prevSpan)
                } else {
                    let smoothedSpan = prevSpan + config.spanSmoothAlpha * (rawSpan - prevSpan)
                    let ratio = smoothedSpan / max(config.minTwoHandSpan, prevSpan)
                    if abs(ratio - 1.0) >= config.scaleDeadzone {
                        let clamped = max(0.92, min(1.09, ratio))
                        actions.append(.transform(panelId: pid, dxRight: 0, dyUp: 0, dzDepth: 0, scaleFactor: clamped))
                        mode = .twoHandScale(handAId: h0.id, handBId: h1.id, panelId: pid, anchorSpan: smoothedSpan)
                    } else {
                        mode = .twoHandScale(handAId: h0.id, handBId: h1.id, panelId: pid, anchorSpan: prevSpan)
                    }
                }
            case .singlePinchDrag(_, let pid, _, _):
                // Preserve the panel the user was already holding!
                targetPanel = pid
                mode = .twoHandScale(
                    handAId: h0.id,
                    handBId: h1.id,
                    panelId: pid,
                    anchorSpan: max(config.minTwoHandSpan, rawSpan)
                )
            case .idle, .twoHandScale:
                targetPanel = preferredPanelId
                mode = .twoHandScale(
                    handAId: h0.id,
                    handBId: h1.id,
                    panelId: preferredPanelId,
                    anchorSpan: max(config.minTwoHandSpan, rawSpan)
                )
            }
        } else if pinchedHands.count == 1 {
            openPalmStartTime = nil
            openPalmAnchor = nil

            let h = pinchedHands[0]
            gesture = .pinchDrag

            switch mode {
            case .singlePinchDrag(let hid, let pid, let anchorPos, let anchorScale) where hid == h.id:
                targetPanel = pid
                if h.isOccluded {
                    // Hold panel lock steadily during brief 1..4 frame occlusion without moving or dropping
                    mode = .singlePinchDrag(handId: hid, panelId: pid, anchorPos: anchorPos, anchorScale: anchorScale)
                } else {
                    let dxMeters = (h.smoothedPinch.x - anchorPos.x) * config.dragGainX
                    let dyMeters = (h.smoothedPinch.y - anchorPos.y) * config.dragGainY

                    var emitDx: Float = 0
                    var emitDy: Float = 0
                    var emitDz: Float = 0
                    var newAnchorPos = anchorPos
                    var newAnchorScale = anchorScale

                    if hypot(dxMeters, dyMeters) >= config.dragDeadzoneMeters {
                        emitDx = max(-0.16, min(0.16, dxMeters))
                        emitDy = max(-0.12, min(0.12, dyMeters))
                        newAnchorPos = h.smoothedPinch
                    }

                    if config.enableSingleHandDepth {
                        let logScaleRatio = logf(max(0.02, anchorScale) / max(0.02, h.smoothedScale))
                        if abs(logScaleRatio) >= config.depthDeadzoneLog {
                            emitDz = max(-0.15, min(0.15, logScaleRatio * config.depthGainZ))
                            newAnchorScale = h.smoothedScale
                        }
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
                }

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
            // Check Open-Palm Steady Hold -> Recenter (requires 1 visible open palm held steady near center)
            if tracked.count == 1,
               let h = tracked.first,
               !h.isOccluded,
               h.isOpenPalm,
               h.smoothedScale >= 0.10,
               h.palmCenter.x >= 0.24 && h.palmCenter.x <= 0.76,
               h.palmCenter.y >= 0.26 && h.palmCenter.y <= 0.78,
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

    // MARK: - Nearest-Neighbor Multi-Hand Tracking + Pinch Hysteresis + Occlusion Grace

    private func updateTrackedHands(_ samples: [HandSample], timestamp: Double) {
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

            let canEngagePinch = s.pinchRatio < config.pinchEngageRatio
                && s.isPinchPostureValid
                && s.pinchPoint.y >= config.minInteractY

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
                prev.isOccluded = false
                prev.palmCenter = s.palmCenter
                prev.lastSeenTime = timestamp

                if prev.isPinched {
                    if s.pinchRatio > config.pinchReleaseRatio {
                        prev.isPinched = false
                        prev.pinchConsecutiveFrames = 0
                    }
                } else {
                    if canEngagePinch {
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
                let initFrames = canEngagePinch ? 1 : 0
                let initPinched = (initFrames >= config.pinchEngageFrames)
                updated.append(TrackedHand(
                    id: id,
                    smoothedPinch: s.pinchPoint,
                    smoothedScale: s.palmScale,
                    pinchRatio: s.pinchRatio,
                    pinchConsecutiveFrames: initFrames,
                    isPinched: initPinched,
                    isOpenPalm: s.isOpenPalm,
                    isOccluded: false,
                    palmCenter: s.palmCenter,
                    lastSeenTime: timestamp
                ))
            }
        }

        // Preserve hands briefly across momentary Vision motion-blur dropouts:
        //  - Pinched hands hold for `holdGraceSeconds` (280ms) so drags never drop or switch panels.
        //  - Hovering hands hold for `hoverGraceSeconds` (140ms) so the AR cursor never blinks and
        //    pinch engagement counter isn't wiped by a single blurry frame!
        for (idx, var prev) in tracked.enumerated() where !usedPrev.contains(idx) {
            let grace = prev.isPinched ? config.holdGraceSeconds : config.hoverGraceSeconds
            if (timestamp - prev.lastSeenTime) <= grace && updated.count < 2 {
                prev.isOccluded = true
                updated.append(prev)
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
            let raw = (0.60 - h.pinchRatio) / (0.60 - config.pinchEngageRatio)
            return max(0.0, min(0.80, raw))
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
