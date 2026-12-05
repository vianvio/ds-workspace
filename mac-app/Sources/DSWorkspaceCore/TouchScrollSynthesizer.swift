import Foundation

/// Converts macOS trackpad two-finger scroll deltas (and mouse wheel ticks) into smooth,
/// frame-paced Android touch-drag gestures (`Left-Button DOWN -> 3 paced slop-break moves ->
/// continuous drag -> UP -> cursor snap-back`).
///
/// Why frame-paced start matters on INMO Future:
/// `InmoAir3Launcher` renders at 60–90Hz (11–17ms/frame) and translates mouse `DOWN/MOVE/UP`
/// into touch events for 2D `UnityVD` panels (dropping raw `REL_WHEEL`). If `DOWN` and the
/// initial `MOVE` arrive within the same frame, Unity records `downPos` at the already-moved
/// coordinates, turning short scrolls into accidental clicks. Emitting `pressDown` alone
/// followed by 3 paced `.pacedStartMove` steps totaling >= `minSlopBreak` (~66px) guarantees
/// Android & Unity always classify the gesture as a scroll drag, never a click.
public final class TouchScrollSynthesizer {
    public enum Action: Equatable {
        case pressDown
        case pacedStartMove(dx: Int16, dy: Int16)
        case dragMove(dx: Int16, dy: Int16)
        case releaseUp
        case warpBack(dx: Int16, dy: Int16)
    }

    public var sensitivity: Double
    public var startThreshold: Double
    public var minSlopBreak: Int
    public var maxTravel: Int

    public private(set) var isDragging: Bool = false
    private var preAccumX: Double = 0
    private var preAccumY: Double = 0
    private var fracX: Double = 0
    private var fracY: Double = 0
    private var dragTotalX: Int = 0
    private var dragTotalY: Int = 0

    public init(
        sensitivity: Double = 2.0,
        startThreshold: Double = 11.0,
        minSlopBreak: Int = 66,
        maxTravel: Int = 260
    ) {
        self.sensitivity = sensitivity
        self.startThreshold = startThreshold
        self.minSlopBreak = minSlopBreak
        self.maxTravel = maxTravel
    }

    public func reset() {
        isDragging = false
        preAccumX = 0
        preAccumY = 0
        fracX = 0
        fracY = 0
        dragTotalX = 0
        dragTotalY = 0
    }

    /// Feed a macOS scroll delta (`deltaX` = horizontal points, `deltaY` = vertical points).
    /// Returns the ordered sequence of mouse actions to send to the glasses.
    public func feed(
        deltaX: Double,
        deltaY: Double,
        isMomentum: Bool,
        naturalScroll: Bool
    ) -> [Action] {
        // Ignore macOS synthetic inertia frames so Android handles fling smoothly
        // without re-grabbing the list mid-glide.
        if isMomentum {
            return []
        }
        if deltaX == 0 && deltaY == 0 {
            return []
        }

        let sign: Double = naturalScroll ? 1.0 : -1.0
        var rx = deltaX * sign
        var ry = deltaY * sign

        // Soft axis-lock: suppress minor lateral drift during vertical (or horizontal) scrolling
        if abs(ry) >= abs(rx) * 2.0 {
            rx = 0
        } else if abs(rx) >= abs(ry) * 2.0 {
            ry = 0
        }

        if !isDragging {
            if (rx > 0 && preAccumX < 0) || (rx < 0 && preAccumX > 0) { preAccumX = 0 }
            if (ry > 0 && preAccumY < 0) || (ry < 0 && preAccumY > 0) { preAccumY = 0 }
            preAccumX += rx
            preAccumY += ry
            let mag = hypot(preAccumX, preAccumY)
            if mag < startThreshold {
                return []
            }

            // Scale initial stroke and guarantee we cleanly exceed Android & Unity touchSlop
            // across 3 distinct display frames so a short scroll NEVER fires a click.
            var sx = preAccumX * sensitivity
            var sy = preAccumY * sensitivity
            let scaledMag = hypot(sx, sy)
            let minSlop = Double(minSlopBreak)
            if scaledMag > 0 && scaledMag < minSlop {
                let boost = minSlop / scaledMag
                sx *= boost
                sy *= boost
            }

            let ix = Int(sx.rounded())
            let iy = Int(sy.rounded())
            preAccumX = 0
            preAccumY = 0
            fracX = 0
            fracY = 0

            guard ix != 0 || iy != 0 else { return [] }

            // Split initial stroke into 3 smooth frame-paced chunks
            let s1x = ix / 3
            let s1y = iy / 3
            let s2x = (ix - s1x) / 2
            let s2y = (iy - s1y) / 2
            let s3x = ix - s1x - s2x
            let s3y = iy - s1y - s2y

            isDragging = true
            dragTotalX = ix
            dragTotalY = iy

            var actions: [Action] = [.pressDown]
            if s1x != 0 || s1y != 0 {
                actions.append(.pacedStartMove(dx: Int16(clamping: s1x), dy: Int16(clamping: s1y)))
            }
            if s2x != 0 || s2y != 0 {
                actions.append(.pacedStartMove(dx: Int16(clamping: s2x), dy: Int16(clamping: s2y)))
            }
            if s3x != 0 || s3y != 0 {
                actions.append(.pacedStartMove(dx: Int16(clamping: s3x), dy: Int16(clamping: s3y)))
            }
            return actions
        }

        // Active drag: accumulate scaled fractional pixels
        fracX += rx * sensitivity
        fracY += ry * sensitivity
        let stepX = Int(fracX.rounded(.towardZero))
        let stepY = Int(fracY.rounded(.towardZero))
        fracX -= Double(stepX)
        fracY -= Double(stepY)

        if stepX == 0 && stepY == 0 {
            return []
        }

        // Safe-zone recenter for infinite scrolling without hitting screen/window edges:
        // release button, warp back silently, and let next scroll cycle start cleanly.
        if abs(dragTotalX + stepX) > maxTravel || abs(dragTotalY + stepY) > maxTravel {
            let backX = -dragTotalX
            let backY = -dragTotalY
            isDragging = false
            dragTotalX = 0
            dragTotalY = 0
            preAccumX = 0
            preAccumY = 0
            fracX = 0
            fracY = 0
            var actions: [Action] = [.releaseUp]
            if backX != 0 || backY != 0 {
                actions.append(.warpBack(dx: Int16(clamping: backX), dy: Int16(clamping: backY)))
            }
            return actions
        }

        dragTotalX += stepX
        dragTotalY += stepY
        return [.dragMove(dx: Int16(clamping: stepX), dy: Int16(clamping: stepY))]
    }

    /// Finish the current scroll gesture, releasing Left Button and snapping cursor back.
    public func finish() -> [Action] {
        preAccumX = 0
        preAccumY = 0
        fracX = 0
        fracY = 0
        guard isDragging else {
            return []
        }
        isDragging = false
        let backX = -dragTotalX
        let backY = -dragTotalY
        dragTotalX = 0
        dragTotalY = 0

        var actions: [Action] = [.releaseUp]
        if backX != 0 || backY != 0 {
            actions.append(.warpBack(dx: Int16(clamping: backX), dy: Int16(clamping: backY)))
        }
        return actions
    }
}
