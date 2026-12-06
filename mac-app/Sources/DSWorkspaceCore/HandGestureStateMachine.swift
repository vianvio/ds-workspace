import Foundation

/// Pure, deterministic Meta Quest 3-style first-person AR hand gesture state machine.
///
/// Always-on Spatial Window Interaction Model:
///   1. **Gaze + Bottom Grab Bar Pinch (`HOTZONE_BOTTOM_MOVE`)**:
///      Grab the glowing Quest 3 pill below the gazed window to move it smoothly in 3D AND
///      **carry it while walking** (`carryBegin` -> `carryUpdate` -> `carryEnd`), keeping it
///      floating in front of you as you stand up, turn, or walk across the room, then anchoring
///      it into 6DoF world space on release!
///   2. **Gaze + Corner / Border Pinch (`HOTZONE_CORNER_*` / `HOTZONE_BORDER_*`)**:
///      Grab any highlighted corner L-bracket or side/top border and drag outward/inward to
///      smoothly scale the window larger or smaller.
///   3. **Safe Interior (`HOTZONE_NONE`)**:
///      Hovering or gesturing over the center of a window never hijacks or drags it accidentally.
///   4. **Specific Gesture Mode Switching**:
///      - **Single-Hand Open Palm Steady Hold (`🖐️`, ~0.85s centered)**: toggles
///        `Spatial Edit Mode` ↔ `View Lock Mode` (disables all window grabs while typing/reading).
///      - **Two-Hand Open Palm Steady Hold (`🖐️🖐️`, ~0.80s)**: summons & recenters all spatial
///        windows cleanly in front of your current standing/walking position!
///   5. **Two-Hand Simultaneous Pinch (`🤏🤏`, when unlocked)**: quick global scale shortcut.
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
        public var thumbTipConfidence: Float
        public var indexTipConfidence: Float
        public var confidence: Float

        public init(
            pinchPoint: Point2D,
            palmCenter: Point2D,
            palmScale: Float,
            pinchRatio: Float,
            isOpenPalm: Bool,
            isPinchPostureValid: Bool = true,
            thumbTipConfidence: Float = 0.9,
            indexTipConfidence: Float = 0.9,
            confidence: Float = 1.0
        ) {
            self.pinchPoint = pinchPoint
            self.palmCenter = palmCenter
            self.palmScale = palmScale
            self.pinchRatio = pinchRatio
            self.isOpenPalm = isOpenPalm
            self.isPinchPostureValid = isPinchPostureValid
            self.thumbTipConfidence = thumbTipConfidence
            self.indexTipConfidence = indexTipConfidence
            self.confidence = confidence
        }
    }

    public enum Action: Equatable {
        case transform(panelId: UInt8, dxRight: Float, dyUp: Float, dzDepth: Float, scaleFactor: Float)
        case carryBegin(panelId: UInt8)
        case carryUpdate(panelId: UInt8, dxRight: Float, dyUp: Float, dzDepth: Float)
        case carryEnd(panelId: UInt8)
        case interactionLockChanged(locked: Bool)
        case recenter
    }

    public struct StepOutput: Equatable {
        public var actions: [Action]
        public var overlay: SpatialProtocol.HandOverlayState
    }

    public struct Config {
        public var minPalmScale: Float = 0.068
        /// Ignore hands resting flat on desk/keyboard (bottom 10% of the tall 4:3 640x480 camera frame).
        public var minInteractY: Float = 0.10
        /// Precision pinch engage threshold (real egocentric pinches measure 0.01..0.14;
        /// relaxed-hand perspective overlap measures 0.20..0.35 -> cleanly rejected!).
        public var pinchEngageRatio: Float = 0.17
        public var pinchReleaseRatio: Float = 0.34
        /// Require 3 consecutive frames (~100ms) + high thumb/index tip confidence to engage a new pinch.
        public var pinchEngageFrames: Int = 3
        public var minTipConfidenceForEngage: Float = 0.45
        /// Hold active pinch/carry lock through brief FOV-edge dips & motion blur while walking (seconds).
        public var holdGraceSeconds: Double = 0.55
        /// Hold hovering hand cursor briefly across motion-blur frames to eliminate flicker.
        public var hoverGraceSeconds: Double = 0.18
        /// Sticky grace window so slight fingertip shift while closing a pinch on a hot-zone still triggers it.
        public var hotZoneLatchSeconds: Double = 0.24
        public var positionSmoothAlpha: Float = 0.55
        public var depthSmoothAlpha: Float = 0.24
        public var spanSmoothAlpha: Float = 0.42
        /// 1:1 visual coupling with the AR hand ring at default 1.85m screen distance (`31°` H / `17.7°` V FoV).
        public var dragGainX: Float = 1.80
        public var dragGainY: Float = 1.05
        /// Gain mapping outward corner/border drag (normalized Vision units) to log-scale factor.
        public var cornerResizeGain: Float = 3.20
        public var dragDeadzoneMeters: Float = 0.003
        public var scaleDeadzone: Float = 0.008
        public var minTwoHandSpan: Float = 0.08
        /// Single-hand open palm hold duration -> toggles Spatial Edit ↔ View Lock mode.
        public var modeToggleHoldSeconds: Double = 0.85
        /// Two-hand open palm hold duration -> summons & recenters all windows to current pose.
        public var twoPalmRecenterHoldSeconds: Double = 0.80
        public var gestureCooldownSeconds: Double = 2.20
        public var openPalmMaxMovePerFrame: Float = 0.036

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
        case carryPanel(handId: Int, panelId: UInt8, anchorPos: Point2D)
        case cornerResize(handId: Int, panelId: UInt8, zone: SpatialProtocol.PanelHotZone, anchorPos: Point2D)
        case twoHandScale(handAId: Int, handBId: Int, panelId: UInt8, anchorSpan: Float)
    }

    public var config: Config
    public private(set) var interactionLocked: Bool = false

    private var nextTrackId: Int = 1
    private var tracked: [TrackedHand] = []
    private var mode: Mode = .idle

    // Sticky hot-zone latch to absorb fingertip dip while closing thumb+index onto a handle
    private var latchedHotZone: SpatialProtocol.PanelHotZone = .none
    private var latchedPanelId: UInt8 = 0
    private var latchedHotZoneTime: Double = -100.0

    // Single-hand open-palm (Mode Toggle) & Two-hand open-palm (Recenter) hold timers
    private var singlePalmStartTime: Double?
    private var singlePalmAnchor: Point2D?
    private var twoPalmStartTime: Double?
    private var twoPalmAnchors: (Point2D, Point2D)?
    private var lastModeToggleTime: Double = -100.0
    private var lastRecenterTime: Double = -100.0
    private var lockFeedbackUntil: Double = -100.0

    public init(config: Config = Config()) {
        self.config = config
    }

    public func setInteractionLocked(_ locked: Bool) {
        interactionLocked = locked
        if locked {
            mode = .idle
        }
    }

    public func reset() {
        tracked.removeAll()
        mode = .idle
        latchedHotZone = .none
        latchedHotZoneTime = -100.0
        singlePalmStartTime = nil
        singlePalmAnchor = nil
        twoPalmStartTime = nil
        twoPalmAnchors = nil
    }

    /// Processes one frame of detected hands (`0..2` hands) at monotonic `timestamp` (seconds),
    /// using the glasses-computed Quest 3 `hotZone` on `preferredPanelId`, and returns spatial
    /// actions plus the live AR HUD overlay state.
    public func step(
        hands rawHands: [HandSample],
        timestamp: Double,
        preferredPanelId: UInt8,
        hotZone: SpatialProtocol.PanelHotZone = .bottomMove
    ) -> StepOutput {
        let validHands = rawHands
            .filter { $0.palmScale >= config.minPalmScale && $0.confidence >= 0.28 }
            .prefix(2)

        updateTrackedHands(Array(validHands), timestamp: timestamp)

        if hotZone != .none {
            latchedHotZone = hotZone
            latchedPanelId = preferredPanelId
            latchedHotZoneTime = timestamp
        } else if (timestamp - latchedHotZoneTime) > config.hotZoneLatchSeconds {
            latchedHotZone = .none
        }

        var actions: [Action] = []
        var gesture: SpatialProtocol.HandOverlayGesture = tracked.isEmpty ? .none : .hover
        var targetPanel: UInt8 = preferredPanelId
        var progressPct: UInt8 = 0

        let pinchedHands = tracked.filter { $0.isPinched }

        // Helper to cleanly exit carry mode whenever releasing or switching gesture
        func releaseCarryIfNeeded() {
            if case .carryPanel(_, let pid, _) = mode {
                actions.append(.carryEnd(panelId: pid))
            }
            mode = .idle
        }

        if !interactionLocked && pinchedHands.count >= 2 {
            // Two-hand simultaneous pinch zoom shortcut (always works when unlocked!)
            singlePalmStartTime = nil
            singlePalmAnchor = nil
            twoPalmStartTime = nil
            twoPalmAnchors = nil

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
            case .carryPanel(_, let pid, _):
                actions.append(.carryEnd(panelId: pid))
                targetPanel = pid
                mode = .twoHandScale(handAId: h0.id, handBId: h1.id, panelId: pid, anchorSpan: max(config.minTwoHandSpan, rawSpan))
            case .cornerResize(_, let pid, _, _):
                targetPanel = pid
                mode = .twoHandScale(handAId: h0.id, handBId: h1.id, panelId: pid, anchorSpan: max(config.minTwoHandSpan, rawSpan))
            case .idle, .twoHandScale:
                targetPanel = preferredPanelId
                mode = .twoHandScale(handAId: h0.id, handBId: h1.id, panelId: preferredPanelId, anchorSpan: max(config.minTwoHandSpan, rawSpan))
            }
        } else if !interactionLocked && pinchedHands.count == 1 {
            singlePalmStartTime = nil
            singlePalmAnchor = nil
            twoPalmStartTime = nil
            twoPalmAnchors = nil

            let h = pinchedHands[0]
            switch mode {
            case .carryPanel(let hid, let pid, let anchorPos) where hid == h.id:
                targetPanel = pid
                gesture = .pinchDrag
                if !h.isOccluded {
                    let dxRaw = (h.smoothedPinch.x - anchorPos.x) * config.dragGainX
                    let dyRaw = (h.smoothedPinch.y - anchorPos.y) * config.dragGainY
                    let dx = abs(dxRaw) >= config.dragDeadzoneMeters ? max(-0.22, min(0.22, dxRaw)) : 0.0
                    let dy = abs(dyRaw) >= config.dragDeadzoneMeters ? max(-0.16, min(0.16, dyRaw)) : 0.0
                    var nextAnchor = anchorPos
                    if dx != 0 || dy != 0 {
                        nextAnchor = h.smoothedPinch
                        actions.append(.carryUpdate(panelId: pid, dxRight: dx, dyUp: dy, dzDepth: 0))
                    }
                    mode = .carryPanel(handId: hid, panelId: pid, anchorPos: nextAnchor)
                }

            case .cornerResize(let hid, let pid, let zone, let anchorPos) where hid == h.id:
                targetPanel = pid
                gesture = .twoHandScale
                if !h.isOccluded {
                    let dpx = h.smoothedPinch.x - anchorPos.x
                    let dpy = h.smoothedPinch.y - anchorPos.y
                    let (ox, oy) = outwardUnitVector(for: zone)
                    let outward = dpx * ox + dpy * oy
                    let rawScale = exp(outward * config.cornerResizeGain)
                    if abs(rawScale - 1.0) >= config.scaleDeadzone {
                        let clamped = max(0.92, min(1.09, rawScale))
                        actions.append(.transform(panelId: pid, dxRight: 0, dyUp: 0, dzDepth: 0, scaleFactor: clamped))
                        mode = .cornerResize(handId: hid, panelId: pid, zone: zone, anchorPos: h.smoothedPinch)
                    }
                }

            case .twoHandScale(_, _, let pid, _):
                // Downgrading from two-hand scale to single pinch -> settle back to idle cleanly
                targetPanel = pid
                mode = .idle
                gesture = .hover

            case .idle, .carryPanel, .cornerResize:
                releaseCarryIfNeeded()
                let effectiveZone = (hotZone != .none) ? hotZone : latchedHotZone
                let effectivePanel = (hotZone != .none) ? preferredPanelId : latchedPanelId

                if effectiveZone == .bottomMove {
                    // Quest 3 Bottom Grab Bar -> attach panel for smooth dragging AND carry-while-walking!
                    targetPanel = effectivePanel
                    gesture = .pinchDrag
                    mode = .carryPanel(handId: h.id, panelId: effectivePanel, anchorPos: h.smoothedPinch)
                    actions.append(.carryBegin(panelId: effectivePanel))
                } else if effectiveZone.isResizeZone {
                    // Quest 3 Corner / Border Resize Handle -> lock corner resize mode!
                    targetPanel = effectivePanel
                    gesture = .twoHandScale
                    mode = .cornerResize(handId: h.id, panelId: effectivePanel, zone: effectiveZone, anchorPos: h.smoothedPinch)
                } else {
                    // Interior / empty space -> ignore accidental pinches so reading & typing stay undisturbed!
                    mode = .idle
                    gesture = .hover
                }
            }
        } else {
            // Zero active pinches (or interactionLocked) -> drop any carried panel into world space!
            releaseCarryIfNeeded()

            // Check 1: Two-Hand Open Palm Steady Hold -> Summon & Recenter All Windows!
            if tracked.count == 2,
               !tracked[0].isOccluded, !tracked[1].isOccluded,
               tracked[0].isOpenPalm, tracked[1].isOpenPalm,
               tracked[0].smoothedScale >= 0.085, tracked[1].smoothedScale >= 0.085,
               (timestamp - lastRecenterTime) >= config.gestureCooldownSeconds {
                singlePalmStartTime = nil
                singlePalmAnchor = nil
                let p0 = tracked[0].palmCenter
                let p1 = tracked[1].palmCenter
                if let startT = twoPalmStartTime, let anc = twoPalmAnchors {
                    let maxDrift = max(p0.distance(to: anc.0), p1.distance(to: anc.1))
                    if maxDrift > config.openPalmMaxMovePerFrame * 2.8 {
                        twoPalmStartTime = timestamp
                        twoPalmAnchors = (p0, p1)
                        gesture = .twoPalmRecenter
                        progressPct = 0
                    } else {
                        let elapsed = timestamp - startT
                        let frac = max(0.0, min(1.0, elapsed / config.twoPalmRecenterHoldSeconds))
                        gesture = .twoPalmRecenter
                        progressPct = UInt8((frac * 100.0).rounded())
                        if elapsed >= config.twoPalmRecenterHoldSeconds {
                            actions.append(.recenter)
                            lastRecenterTime = timestamp
                            twoPalmStartTime = nil
                            twoPalmAnchors = nil
                            progressPct = 100
                        }
                    }
                } else {
                    twoPalmStartTime = timestamp
                    twoPalmAnchors = (p0, p1)
                    gesture = .twoPalmRecenter
                    progressPct = 0
                }
            } else {
                twoPalmStartTime = nil
                twoPalmAnchors = nil

                // Check 2: Single-Hand Open Palm Steady Hold -> Toggle Spatial Edit ↔ View Lock Mode!
                if tracked.count == 1,
                   let h = tracked.first,
                   !h.isOccluded,
                   h.isOpenPalm,
                   h.smoothedScale >= 0.095,
                   h.palmCenter.x >= 0.22 && h.palmCenter.x <= 0.78,
                   h.palmCenter.y >= 0.24 && h.palmCenter.y <= 0.80,
                   (timestamp - lastModeToggleTime) >= config.gestureCooldownSeconds {
                    if let startT = singlePalmStartTime, let anc = singlePalmAnchor {
                        if h.palmCenter.distance(to: anc) > config.openPalmMaxMovePerFrame * 2.6 {
                            singlePalmStartTime = timestamp
                            singlePalmAnchor = h.palmCenter
                            gesture = .openPalmRecenter
                            progressPct = 0
                        } else {
                            let elapsed = timestamp - startT
                            let frac = max(0.0, min(1.0, elapsed / config.modeToggleHoldSeconds))
                            gesture = .openPalmRecenter
                            progressPct = UInt8((frac * 100.0).rounded())
                            if elapsed >= config.modeToggleHoldSeconds {
                                interactionLocked.toggle()
                                actions.append(.interactionLockChanged(locked: interactionLocked))
                                lastModeToggleTime = timestamp
                                lockFeedbackUntil = timestamp + 0.65
                                singlePalmStartTime = nil
                                singlePalmAnchor = nil
                                gesture = .lockedFeedback
                                progressPct = 100
                            }
                        }
                    } else {
                        singlePalmStartTime = timestamp
                        singlePalmAnchor = h.palmCenter
                        gesture = .openPalmRecenter
                        progressPct = 0
                    }
                } else {
                    singlePalmStartTime = nil
                    singlePalmAnchor = nil
                    if timestamp <= lockFeedbackUntil {
                        gesture = .lockedFeedback
                    }
                }
            }
        }

        let overlay = buildOverlay(gesture: gesture, targetPanel: targetPanel, progressPct: progressPct)
        return StepOutput(actions: actions, overlay: overlay)
    }

    // MARK: - Outward Resize Direction Vectors (Vision Coords: +X right, +Y up)

    private func outwardUnitVector(for zone: SpatialProtocol.PanelHotZone) -> (Float, Float) {
        let diag: Float = 0.70710678
        switch zone {
        case .cornerTL:    return (-diag, +diag)
        case .cornerTR:    return (+diag, +diag)
        case .cornerBL:    return (-diag, -diag)
        case .cornerBR:    return (+diag, -diag)
        case .borderLeft:  return (-1.0,  0.0)
        case .borderRight: return (+1.0,  0.0)
        case .borderTop:   return ( 0.0, +1.0)
        default:           return (+diag, +diag)
        }
    }

    // MARK: - Nearest-Neighbor Multi-Hand Tracking + Pinch Hysteresis + Occlusion Grace

    private func updateTrackedHands(_ samples: [HandSample], timestamp: Double) {
        var usedPrev = Set<Int>()
        var updated: [TrackedHand] = []

        for s in samples {
            var bestIdx: Int?
            // When tracking a single hand, allow a wider match radius so a fast swipe never spawns a ghost 2nd hand
            var bestDist: Float = (samples.count == 1 && tracked.count == 1) ? 0.55 : 0.28
            for (idx, prev) in tracked.enumerated() where !usedPrev.contains(idx) {
                let d = s.pinchPoint.distance(to: prev.smoothedPinch)
                if d < bestDist {
                    bestDist = d
                    bestIdx = idx
                }
            }

            let canEngagePinch = s.pinchRatio < config.pinchEngageRatio
                && s.isPinchPostureValid
                && s.thumbTipConfidence >= config.minTipConfidenceForEngage
                && s.indexTipConfidence >= config.minTipConfidenceForEngage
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

        // Preserve hands briefly across momentary Vision motion-blur dropouts
        for (idx, var prev) in tracked.enumerated() where !usedPrev.contains(idx) {
            let grace = prev.isPinched ? config.holdGraceSeconds : config.hoverGraceSeconds
            if (timestamp - prev.lastSeenTime) <= grace && updated.count < 2 {
                prev.isOccluded = true
                updated.append(prev)
            }
        }

        updated.sort { $0.smoothedPinch.x < $1.smoothedPinch.x }
        tracked = updated
    }

    /// Maps Vision normalized 4:3 camera coordinates (`x: 0..1`, `y: 0 bottom..1 top`)
    /// into optical waveguide display UV `[0.02..0.98]`, centered slightly below eye horizon
    /// (`y = 0.43`) where hands naturally operate and spanning a wide ergonomic arm swing.
    public static func mapCameraPointToDisplay(_ pt: Point2D) -> (Float, Float) {
        let u = max(0.02, min(0.98, 0.5 + (pt.x - 0.50) * 1.45))
        let v = max(0.02, min(0.98, 0.5 + (pt.y - 0.43) * 1.55))
        return (u, v)
    }

    /// Returns whether any tracked hand near `pt` is currently confirmed pinched.
    public func isTrackedPinched(near pt: Point2D) -> Bool {
        for h in tracked where h.smoothedPinch.distance(to: pt) < 0.16 {
            if h.isPinched { return true }
        }
        return false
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
        ov.interactionLocked = interactionLocked
        ov.showChrome = !interactionLocked

        func pinchVisual(_ h: TrackedHand) -> Float {
            if h.isPinched { return 1.0 }
            let raw = (0.45 - h.pinchRatio) / (0.45 - config.pinchEngageRatio)
            return max(0.0, min(0.75, raw))
        }

        if tracked.count >= 1 {
            let (u, v) = Self.mapCameraPointToDisplay(tracked[0].smoothedPinch)
            ov.hand0U = u
            ov.hand0V = v
            ov.hand0Pinch = pinchVisual(tracked[0])
        }
        if tracked.count >= 2 {
            let (u, v) = Self.mapCameraPointToDisplay(tracked[1].smoothedPinch)
            ov.hand1U = u
            ov.hand1V = v
            ov.hand1Pinch = pinchVisual(tracked[1])
        }
        return ov
    }
}
