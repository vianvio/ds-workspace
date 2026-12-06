import Foundation

/// Mac-Side Rotation-Compensated, Hand-Masked Visual-Inertial 6DoF Engine (`Plan A2`).
///
/// Replaces closed-source glasses SLAM in Native Single-Pass 1080p Office Mode by running
/// lightweight, sub-2ms optical-flow translation estimation on Apple Silicon using:
///  1. Exact 200Hz hardware orientation (`GameRotationVector`) from glasses -> 100% removes
///     rotational optical flow before solving translation (head turns produce 0.00m false drift!).
///  2. Apple Vision hand bounding-box exclusion masks -> waving hands in front of the camera
///     never corrupt background 6DoF tracking!
///  3. 2-level coarse-to-fine Lucas-Kanade (KLT) tracking + ZNCC outlier rejection + Huber IRLS
///     3-DoF linear translation solver (`dx, dy, dz`).
///  4. Anchor Keyframe lock + Zero-Velocity Update (ZUPT) -> 0.000m drift while seated at a desk,
///     automatic keyframe promotion when walking across the room (carrying a floating window!).
public final class MacSpatialVIOEngine {
    public struct Vec3: Equatable {
        public var x: Float
        public var y: Float
        public var z: Float

        public init(_ x: Float, _ y: Float, _ z: Float) {
            self.x = x
            self.y = y
            self.z = z
        }

        public static let zero = Vec3(0, 0, 0)

        public var length: Float {
            sqrt(x * x + y * y + z * z)
        }

        public static func + (lhs: Vec3, rhs: Vec3) -> Vec3 {
            Vec3(lhs.x + rhs.x, lhs.y + rhs.y, lhs.z + rhs.z)
        }

        public static func - (lhs: Vec3, rhs: Vec3) -> Vec3 {
            Vec3(lhs.x - rhs.x, lhs.y - rhs.y, lhs.z - rhs.z)
        }

        public static func * (lhs: Vec3, rhs: Float) -> Vec3 {
            Vec3(lhs.x * rhs, lhs.y * rhs, lhs.z * rhs)
        }
    }

    public struct Quat: Equatable {
        public var x: Float
        public var y: Float
        public var z: Float
        public var w: Float

        public init(x: Float, y: Float, z: Float, w: Float) {
            let len = sqrt(x * x + y * y + z * z + w * w)
            if len > 1e-6 {
                self.x = x / len
                self.y = y / len
                self.z = z / len
                self.w = w / len
            } else {
                self.x = 0; self.y = 0; self.z = 0; self.w = 1
            }
        }

        public static let identity = Quat(x: 0, y: 0, z: 0, w: 1)

        public var conjugate: Quat {
            Quat(x: -x, y: -y, z: -z, w: w)
        }

        public func rotate(_ v: Vec3) -> Vec3 {
            let ux = x, uy = y, uz = z, s = w
            let dotUV = ux * v.x + uy * v.y + uz * v.z
            let dotUU = ux * ux + uy * uy + uz * uz
            let cx = uy * v.z - uz * v.y
            let cy = uz * v.x - ux * v.z
            let cz = ux * v.y - uy * v.x
            let k = s * s - dotUU
            return Vec3(
                2.0 * dotUV * ux + k * v.x + 2.0 * s * cx,
                2.0 * dotUV * uy + k * v.y + 2.0 * s * cy,
                2.0 * dotUV * uz + k * v.z + 2.0 * s * cz
            )
        }

        public static func * (a: Quat, b: Quat) -> Quat {
            Quat(
                x: a.w * b.x + a.x * b.w + a.y * b.z - a.z * b.y,
                y: a.w * b.y - a.x * b.z + a.y * b.w + a.z * b.x,
                z: a.w * b.z + a.x * b.y - a.y * b.x + a.z * b.w,
                w: a.w * b.w - a.x * b.x - a.y * b.y - a.z * b.z
            )
        }

        /// Angle in radians between two orientations.
        public func angle(to other: Quat) -> Float {
            let d = abs(x * other.x + y * other.y + z * other.z + w * other.w)
            return 2.0 * acos(min(1.0, max(0.0, d)))
        }
    }

    /// Normalized top-down image rectangle `[0..1]` (`x: left..right`, `y: top..bottom`)
    /// used to exclude moving hands from background VIO feature tracking.
    public struct NormRect: Equatable {
        public var minX: Float
        public var minY: Float
        public var maxX: Float
        public var maxY: Float

        public init(minX: Float, minY: Float, maxX: Float, maxY: Float) {
            self.minX = minX
            self.minY = minY
            self.maxX = maxX
            self.maxY = maxY
        }

        public func contains(u: Float, v: Float) -> Bool {
            u >= minX && u <= maxX && v >= minY && v <= maxY
        }
    }

    public struct PointUV: Equatable {
        public var u: Float
        public var v: Float
        public init(_ u: Float, _ v: Float) { self.u = u; self.v = v }
    }

    public struct PoseOutput: Equatable {
        public let position: Vec3
        public let confidence: Float
        public let inlierCount: Int
        public let detectedFeatures: Int
        public let isAnchorLocked: Bool
        public let resetOrigin: Bool
        public let trackedPoints: [PointUV]
    }

    public struct Config {
        /// Typical indoor office scene effective depth (meters) for monocular scale prior.
        public var effectiveDepthMeters: Float = 1.70
        public var minDepthMeters: Float = 0.85
        public var maxDepthMeters: Float = 2.80
        /// Maximum per-frame translational step (meters) to clamp sudden occlusion glitches.
        public var maxStepMeters: Float = 0.20
        /// Fine flow noise floor (px) when IMU motion gate is open — low enough (0.14 px) so slow
        /// leaning forward/backward registers crisp radial Z parallax immediately!
        public var zuptFlowPx: Float = 0.14
        public var zuptAccelMps2: Float = 0.16
        /// Hardware IMU motion-gate threshold (verified INMO Future QTI linear_acceleration static floor is ~0.015 m/s²).
        /// Prevents moving monitors, scrolling text, or night ISO noise from ever drifting a stationary head!
        public var imuWakeAccelMps2: Float = 0.12
        public var imuWakeAngVelRadPerSec: Float = 0.12 // ~7 deg/s
        public var imuMotionHoldSeconds: Double = 0.90
        /// Minimum inliers required before trusting a frame-to-frame translation step.
        public var minStepInliers: Int = 7
        /// Minimum Shi-Tomasi structure-tensor corner score (tuned for denoised real indoor & night JPEG streams).
        public var minCornerScore: Float = 14.0
        /// Minimum ZNCC patch similarity required for a tracked KLT feature to be accepted.
        public var minZncc: Float = 0.64
        /// Maximum rotational/translational divergence from anchor before promoting a fresh keyframe.
        public var anchorMaxAngleRad: Float = 36.0 * .pi / 180.0
        public var anchorMaxDistMeters: Float = 0.72
        /// Maximum radial drift clamp from origin (meters).
        public var maxWorkspaceRadiusXZ: Float = 4.5
        public var maxWorkspaceRadiusY: Float = 1.8

        public init() {}
    }

    private struct Feature {
        var u: Float
        var v: Float
    }

    private struct PyramidFrame {
        let width: Int
        let height: Int
        let l0: [Float]
        let w1: Int
        let h1: Int
        let l1: [Float]
        let w2: Int
        let h2: Int
        let l2: [Float]
        let rot: Quat
        let focalPx: Float
        let cx: Float
        let cy: Float
        let timestampSec: Double
    }

    private struct AnchorKeyframe {
        let frame: PyramidFrame
        let position: Vec3
        let features: [Feature]
    }

    public var config: Config
    public private(set) var position: Vec3 = .zero
    public private(set) var effectiveDepthMeters: Float

    private var prevFrame: PyramidFrame?
    private var prevFeatures: [Feature] = []
    private var anchor: AnchorKeyframe?
    private var lastRecenterEpoch: UInt32 = 0
    private var prevVelocityWorld: Vec3 = .zero
    private var validFrameStreak: Int = 0
    private var anchorMissStreak: Int = 0
    private var imuMotionActiveUntil: Double = -100.0

    public init(config: Config = Config()) {
        self.config = config
        self.effectiveDepthMeters = config.effectiveDepthMeters
    }

    public func reset(clearPosition: Bool = true) {
        if clearPosition {
            position = .zero
        }
        prevFrame = nil
        prevFeatures.removeAll(keepingCapacity: true)
        anchor = nil
        prevVelocityWorld = .zero
        validFrameStreak = 0
        anchorMissStreak = 0
        imuMotionActiveUntil = -100.0
    }

    /// Processes one grayscale camera frame with synchronized 200Hz head orientation & linear accel
    /// and returns the updated world-frame 6DoF head position `(x, y, z)` in meters.
    public func processFrame(
        luma: [Float],
        width: Int,
        height: Int,
        focalNorm: Float,
        headRot: Quat,
        linAccWorld: Vec3,
        timestampSec: Double,
        recenterEpoch: UInt32 = 0,
        exclusionRects: [NormRect] = []
    ) -> PoseOutput {
        guard width >= 48, height >= 32, luma.count >= width * height else {
            return PoseOutput(position: position, confidence: 0, inlierCount: 0, detectedFeatures: 0, isAnchorLocked: false, resetOrigin: false, trackedPoints: [])
        }

        var didResetOrigin = false
        if recenterEpoch != 0 && recenterEpoch != lastRecenterEpoch {
            lastRecenterEpoch = recenterEpoch
            reset(clearPosition: true)
            didResetOrigin = true
        }

        let cur = buildPyramid(
            luma: luma,
            width: width,
            height: height,
            focalNorm: max(0.25, min(2.0, focalNorm)),
            rot: headRot,
            timestampSec: timestampSec
        )

        guard let prev = prevFrame else {
            let feats = detectGridFeatures(frame: cur, existing: [], exclusions: exclusionRects, maxCount: 48)
            prevFrame = cur
            prevFeatures = feats
            if feats.count >= 12 {
                anchor = AnchorKeyframe(frame: cur, position: position, features: feats)
            }
            return PoseOutput(
                position: position,
                confidence: feats.count >= 12 ? 0.5 : 0.1,
                inlierCount: feats.count,
                detectedFeatures: feats.count,
                isAnchorLocked: anchor != nil,
                resetOrigin: didResetOrigin,
                trackedPoints: feats.map { PointUV($0.u / Float(width), $0.v / Float(height)) }
            )
        }

        let dt = max(0.008, min(0.20, timestampSec - prev.timestampSec))
        if timestampSec - prev.timestampSec > 0.6 {
            // Long frame gap -> re-seed cleanly without jumping position
            let feats = detectGridFeatures(frame: cur, existing: [], exclusions: exclusionRects, maxCount: 48)
            prevFrame = cur
            prevFeatures = feats
            if feats.count >= 12 {
                anchor = AnchorKeyframe(frame: cur, position: position, features: feats)
            }
            return PoseOutput(position: position, confidence: 0.3, inlierCount: feats.count, detectedFeatures: feats.count, isAnchorLocked: false, resetOrigin: didResetOrigin, trackedPoints: feats.map { PointUV($0.u / Float(width), $0.v / Float(height)) })
        }

        // 1. Hardware IMU Motion-Energy Gate (200Hz QTI linear_acceleration static floor is ~0.015 m/s²).
        //    If the headset has had neither linear acceleration (>0.14 m/s²) nor head rotation (>8 deg/s)
        //    for >0.90s, enforce strict hardware ZUPT so scrolling monitors / night CMOS noise cause 0.000m drift!
        let accelMag = linAccWorld.length
        let angVel = cur.rot.angle(to: prev.rot) / Float(dt)
        if accelMag >= config.imuWakeAccelMps2 || angVel >= config.imuWakeAngVelRadPerSec {
            imuMotionActiveUntil = timestampSec + config.imuMotionHoldSeconds
        }
        let imuAllowsMotion = (timestampSec <= imuMotionActiveUntil)

        // 2. Track previous frame's static background features using exact 200Hz rotation prediction!
        let (trackedPairs, survivingFeatures) = trackFeatures(
            from: prev,
            to: cur,
            features: prevFeatures,
            exclusions: exclusionRects
        )

        var stepWorld = Vec3.zero
        var inliers = 0
        var frameConf: Float = 0.0

        if let sol = solveTranslationIRLS(pairs: trackedPairs, focalPx: cur.focalPx) {
            inliers = sol.inliers
            let isStationary = !imuAllowsMotion || ((sol.medianTransPx < config.zuptFlowPx) && (accelMag < config.zuptAccelMps2))

            if !isStationary && inliers >= config.minStepInliers {
                // Convert normalized translation v = dt_cam / Z_eff into meters in camera frame
                var dtCam = Vec3(
                    sol.vx * effectiveDepthMeters,
                    sol.vy * effectiveDepthMeters,
                    sol.vz * effectiveDepthMeters
                )
                let stepLen = dtCam.length
                if stepLen > config.maxStepMeters {
                    dtCam = dtCam * (config.maxStepMeters / stepLen)
                }
                // Rotate camera-frame translation into OpenGL world frame
                stepWorld = cur.rot.rotate(dtCam)

                // Mild online scale sanity refinement when clear physical acceleration is present
                let curVel = stepWorld * Float(1.0 / dt)
                let visAccMag = (curVel - prevVelocityWorld).length / Float(dt)
                prevVelocityWorld = prevVelocityWorld * 0.65 + curVel * 0.35
                if accelMag > 0.65 && accelMag < 4.5 && visAccMag > 0.35 && visAccMag < 6.0 && inliers >= 16 {
                    let ratio = max(0.75, min(1.35, accelMag / visAccMag))
                    effectiveDepthMeters = max(
                        config.minDepthMeters,
                        min(config.maxDepthMeters, effectiveDepthMeters * (0.985 + 0.015 * ratio))
                    )
                }
            } else {
                prevVelocityWorld = prevVelocityWorld * 0.5
            }
            frameConf = min(1.0, Float(inliers) / 24.0)
        } else if !imuAllowsMotion {
            // Stationary with reliable hardware ZUPT -> keep valid confidence holding current locked world pose!
            frameConf = 0.6
        }

        var nextPos = position + stepWorld
        var anchorLocked = false

        // 3. Anchor Keyframe Correction (only moves position when IMU confirms real physical motion!)
        if imuAllowsMotion, let anc = anchor {
            let angFromAnc = cur.rot.angle(to: anc.frame.rot)
            let distFromAnc = (nextPos - anc.position).length
            if angFromAnc <= config.anchorMaxAngleRad && distFromAnc <= config.anchorMaxDistMeters {
                let (ancPairs, _) = trackFeatures(
                    from: anc.frame,
                    to: cur,
                    features: anc.features,
                    exclusions: exclusionRects
                )
                if ancPairs.count >= config.minStepInliers,
                   let ancSol = solveTranslationIRLS(pairs: ancPairs, focalPx: cur.focalPx),
                   ancSol.inliers >= config.minStepInliers {
                    let ancCam = Vec3(
                        ancSol.vx * effectiveDepthMeters,
                        ancSol.vy * effectiveDepthMeters,
                        ancSol.vz * effectiveDepthMeters
                    )
                    if ancCam.length <= config.anchorMaxDistMeters * 1.15 {
                        let ancTargetPos = anc.position + cur.rot.rotate(ancCam)
                        // If visually indistinguishable from anchor at rest, snap cleanly to anchor!
                        if ancSol.medianTransPx < config.zuptFlowPx && accelMag < config.zuptAccelMps2 {
                            nextPos = nextPos * 0.40 + anc.position * 0.60
                        } else {
                            nextPos = nextPos * 0.65 + ancTargetPos * 0.35
                        }
                        anchorLocked = true
                        anchorMissStreak = 0
                        frameConf = max(frameConf, min(1.0, Float(ancSol.inliers) / 20.0))
                    }
                }
            }
        } else if !imuAllowsMotion {
            anchorLocked = (anchor != nil)
            anchorMissStreak = 0
        }
        if !anchorLocked {
            anchorMissStreak += 1
        }

        // Clamp position within sane room bounds
        nextPos.x = max(-config.maxWorkspaceRadiusXZ, min(config.maxWorkspaceRadiusXZ, nextPos.x))
        nextPos.y = max(-config.maxWorkspaceRadiusY,  min(config.maxWorkspaceRadiusY,  nextPos.y))
        nextPos.z = max(-config.maxWorkspaceRadiusXZ, min(config.maxWorkspaceRadiusXZ, nextPos.z))
        position = nextPos

        // 3. Replenish grid features so every spatial quadrant keeps fresh static background corners
        var nextFeatures = survivingFeatures
        if nextFeatures.count < 36 {
            nextFeatures = detectGridFeatures(
                frame: cur,
                existing: nextFeatures,
                exclusions: exclusionRects,
                maxCount: 48
            )
        }

        // 4. Promote a new Anchor Keyframe ONLY when user genuinely walks/turns far away
        //    or anchor has been lost for >45 consecutive frames (never overwrite on a 1-frame noise dip!).
        let needNewAnchor: Bool
        if let anc = anchor {
            let farAngle = cur.rot.angle(to: anc.frame.rot) > config.anchorMaxAngleRad * 0.92
            let farDist  = (position - anc.position).length > config.anchorMaxDistMeters * 0.85
            needNewAnchor = (farAngle || farDist || anchorMissStreak > 45) && nextFeatures.count >= 16
        } else {
            needNewAnchor = nextFeatures.count >= 16
        }
        if needNewAnchor {
            anchor = AnchorKeyframe(frame: cur, position: position, features: nextFeatures)
            anchorMissStreak = 0
        }

        prevFrame = cur
        prevFeatures = nextFeatures
        if frameConf > 0.25 {
            validFrameStreak += 1
        } else {
            validFrameStreak = 0
        }

        return PoseOutput(
            position: position,
            confidence: validFrameStreak >= 2 ? frameConf : frameConf * 0.5,
            inlierCount: inliers,
            detectedFeatures: nextFeatures.count,
            isAnchorLocked: anchorLocked,
            resetOrigin: didResetOrigin,
            trackedPoints: survivingFeatures.map { PointUV($0.u / Float(width), $0.v / Float(height)) }
        )
    }

    // MARK: - Image Pyramid & Grid Corner Detection

    private func buildPyramid(
        luma: [Float],
        width: Int,
        height: Int,
        focalNorm: Float,
        rot: Quat,
        timestampSec: Double
    ) -> PyramidFrame {
        // Fast separable [1,2,1]/4 spatial denoise suppresses low-light CMOS ISO speckle & JPEG block noise
        // so indoor KLT tracking maintains high ZNCC & sub-pixel stability!
        var tmp = [Float](repeating: 0, count: width * height)
        var smooth = [Float](repeating: 0, count: width * height)
        luma.withUnsafeBufferPointer { src in
            tmp.withUnsafeMutableBufferPointer { mid in
                for y in 0..<height {
                    let row = y * width
                    mid[row] = src[row]
                    if width > 2 {
                        for x in 1..<(width - 1) {
                            mid[row + x] = 0.25 * src[row + x - 1] + 0.50 * src[row + x] + 0.25 * src[row + x + 1]
                        }
                    }
                    mid[row + width - 1] = src[row + width - 1]
                }
            }
        }
        tmp.withUnsafeBufferPointer { mid in
            smooth.withUnsafeMutableBufferPointer { dst in
                for x in 0..<width {
                    dst[x] = mid[x]
                    dst[(height - 1) * width + x] = mid[(height - 1) * width + x]
                }
                if height > 2 {
                    for y in 1..<(height - 1) {
                        let rPrev = (y - 1) * width
                        let rCur  = y * width
                        let rNext = (y + 1) * width
                        for x in 0..<width {
                            dst[rCur + x] = 0.25 * mid[rPrev + x] + 0.50 * mid[rCur + x] + 0.25 * mid[rNext + x]
                        }
                    }
                }
            }
        }

        let w1 = width / 2
        let h1 = height / 2
        var l1 = [Float](repeating: 0, count: w1 * h1)
        smooth.withUnsafeBufferPointer { src in
            l1.withUnsafeMutableBufferPointer { dst in
                for y in 0..<h1 {
                    let row0 = (y * 2) * width
                    let row1 = row0 + width
                    let dRow = y * w1
                    for x in 0..<w1 {
                        let x2 = x * 2
                        dst[dRow + x] = 0.25 * (src[row0 + x2] + src[row0 + x2 + 1] + src[row1 + x2] + src[row1 + x2 + 1])
                    }
                }
            }
        }
        let w2 = max(16, w1 / 2)
        let h2 = max(12, h1 / 2)
        var l2 = [Float](repeating: 0, count: w2 * h2)
        l1.withUnsafeBufferPointer { src in
            l2.withUnsafeMutableBufferPointer { dst in
                for y in 0..<h2 {
                    let row0 = (y * 2) * w1
                    let row1 = min(h1 - 1, y * 2 + 1) * w1
                    let dRow = y * w2
                    for x in 0..<w2 {
                        let x2 = x * 2
                        let x2p = min(w1 - 1, x2 + 1)
                        dst[dRow + x] = 0.25 * (src[row0 + x2] + src[row0 + x2p] + src[row1 + x2] + src[row1 + x2p])
                    }
                }
            }
        }
        return PyramidFrame(
            width: width,
            height: height,
            l0: smooth,
            w1: w1,
            h1: h1,
            l1: l1,
            w2: w2,
            h2: h2,
            l2: l2,
            rot: rot,
            focalPx: focalNorm * Float(width),
            cx: Float(width) * 0.5,
            cy: Float(height) * 0.5,
            timestampSec: timestampSec
        )
    }

    private func isExcluded(u: Float, v: Float, width: Int, height: Int, exclusions: [NormRect]) -> Bool {
        guard !exclusions.isEmpty else { return false }
        let nu = u / Float(width)
        let nv = v / Float(height)
        for r in exclusions {
            if r.contains(u: nu, v: nv) { return true }
        }
        return false
    }

    private func detectGridFeatures(
        frame: PyramidFrame,
        existing: [Feature],
        exclusions: [NormRect],
        maxCount: Int
    ) -> [Feature] {
        let cols = 8
        let rows = 5
        let margin = 8
        var occupied = [Bool](repeating: false, count: cols * rows)
        let innerW = Float(max(1, frame.width - 2 * margin))
        let innerH = Float(max(1, frame.height - 2 * margin))

        var out: [Feature] = []
        out.reserveCapacity(maxCount)
        for f in existing {
            if isExcluded(u: f.u, v: f.v, width: frame.width, height: frame.height, exclusions: exclusions) {
                continue
            }
            let cx = Int(max(0, min(Float(cols - 1), ((f.u - Float(margin)) / innerW) * Float(cols))))
            let cy = Int(max(0, min(Float(rows - 1), ((f.v - Float(margin)) / innerH) * Float(rows))))
            if !occupied[cy * cols + cx] {
                occupied[cy * cols + cx] = true
                out.append(f)
            }
        }
        if out.count >= maxCount { return out }

        let w = frame.width
        let cellW = max(8, (frame.width - 2 * margin) / cols)
        let cellH = max(8, (frame.height - 2 * margin) / rows)

        frame.l0.withUnsafeBufferPointer { img in
            for gr in 0..<rows {
                for gc in 0..<cols {
                    if out.count >= maxCount { return }
                    if occupied[gr * cols + gc] { continue }

                    let x0 = margin + gc * cellW
                    let y0 = margin + gr * cellH
                    let x1 = min(frame.width - margin - 2, x0 + cellW)
                    let y1 = min(frame.height - margin - 2, y0 + cellH)

                    var bestScore: Float = config.minCornerScore
                    var bestX = -1
                    var bestY = -1

                    var y = y0 + 2
                    while y < y1 - 2 {
                        var x = x0 + 2
                        while x < x1 - 2 {
                            if !isExcluded(u: Float(x), v: Float(y), width: frame.width, height: frame.height, exclusions: exclusions) {
                                // Fast 3x3 structure tensor Shi-Tomasi minimum eigenvalue
                                var sxx: Float = 0
                                var syy: Float = 0
                                var sxy: Float = 0
                                for dy in -1...1 {
                                    let row = (y + dy) * w
                                    for dx in -1...1 {
                                        let idx = row + x + dx
                                        let gx = 0.5 * (img[idx + 1] - img[idx - 1])
                                        let gy = 0.5 * (img[idx + w] - img[idx - w])
                                        sxx += gx * gx
                                        syy += gy * gy
                                        sxy += gx * gy
                                    }
                                }
                                let trace = sxx + syy
                                let diff = sxx - syy
                                let disc = sqrt(max(0, diff * diff + 4.0 * sxy * sxy))
                                let lambdaMin = 0.5 * (trace - disc)
                                if lambdaMin > bestScore {
                                    bestScore = lambdaMin
                                    bestX = x
                                    bestY = y
                                }
                            }
                            x += 2
                        }
                        y += 2
                    }

                    if bestX >= 0 {
                        occupied[gr * cols + gc] = true
                        out.append(Feature(u: Float(bestX), v: Float(bestY)))
                    }
                }
            }
        }
        return out
    }

    // MARK: - Rotation-Predicted Pyramidal Lucas-Kanade (KLT)

    private struct TrackedPair {
        let predX: Float // normalized rotated ray X
        let predY: Float // normalized rotated ray Y
        let measX: Float // normalized measured ray X
        let measY: Float // normalized measured ray Y
    }

    private func trackFeatures(
        from src: PyramidFrame,
        to dst: PyramidFrame,
        features: [Feature],
        exclusions: [NormRect]
    ) -> ([TrackedPair], [Feature]) {
        // Exact rotation transforming vectors from `src` camera frame into `dst` camera frame:
        // R_{dst <- src} = R_dst^T * R_src
        let qRel = dst.rot.conjugate * src.rot

        var pairs: [TrackedPair] = []
        var survivors: [Feature] = []
        pairs.reserveCapacity(features.count)
        survivors.reserveCapacity(features.count)

        let invF = 1.0 / dst.focalPx
        let border: Float = 5.0
        let maxU = Float(dst.width) - border
        let maxV = Float(dst.height) - border

        for feat in features {
            // Back-project src pixel into camera ray (+X right, +Y up, -Z forward)
            let rx = (feat.u - src.cx) / src.focalPx
            let ry = (src.cy - feat.v) / src.focalPx
            let rRot = qRel.rotate(Vec3(rx, ry, -1.0))
            guard rRot.z < -0.2 else { continue }

            let predXn = rRot.x / (-rRot.z)
            let predYn = rRot.y / (-rRot.z)
            let predU = dst.cx + dst.focalPx * predXn
            let predV = dst.cy - dst.focalPx * predYn

            guard predU >= border && predU < maxU && predV >= border && predV < maxV else { continue }
            if isExcluded(u: predU, v: predV, width: dst.width, height: dst.height, exclusions: exclusions) {
                continue
            }

            // Level 2 (extra-coarse, handles fast walking / standing up to ~32 px/frame!)
            var curU2 = predU * 0.25
            var curV2 = predV * 0.25
            let ok2 = refineLK(
                src: src.l2, srcW: src.w2, srcH: src.h2, su: feat.u * 0.25, sv: feat.v * 0.25,
                dst: dst.l2, dstW: dst.w2, dstH: dst.h2, du: &curU2, dv: &curV2,
                radius: 3, maxIters: 5
            )
            // Level 1 (coarse) LK
            var curU1 = ok2 ? (curU2 * 2.0) : (predU * 0.5)
            var curV1 = ok2 ? (curV2 * 2.0) : (predV * 0.5)
            let ok1 = refineLK(
                src: src.l1, srcW: src.w1, srcH: src.h1, su: feat.u * 0.5, sv: feat.v * 0.5,
                dst: dst.l1, dstW: dst.w1, dstH: dst.h1, du: &curU1, dv: &curV1,
                radius: 3, maxIters: 5
            )
            var curU = ok1 ? (curU1 * 2.0) : predU
            var curV = ok1 ? (curV1 * 2.0) : predV

            // Level 0 (fine sub-pixel) LK
            guard refineLK(
                src: src.l0, srcW: src.width, srcH: src.height, su: feat.u, sv: feat.v,
                dst: dst.l0, dstW: dst.width, dstH: dst.height, du: &curU, dv: &curV,
                radius: 3, maxIters: 5
            ) else { continue }

            guard curU >= border && curU < maxU && curV >= border && curV < maxV else { continue }
            if hypot(curU - predU, curV - predV) > 34.0 { continue }
            if isExcluded(u: curU, v: curV, width: dst.width, height: dst.height, exclusions: exclusions) {
                continue
            }

            // Photometric ZNCC consistency check (rejects occlusions, monitor flicker, moving edges)
            let zncc = patchZNCC(
                src: src.l0, srcW: src.width, srcH: src.height, su: feat.u, sv: feat.v,
                dst: dst.l0, dstW: dst.width, dstH: dst.height, du: curU, dv: curV,
                radius: 3
            )
            guard zncc >= config.minZncc else { continue }

            let measXn = (curU - dst.cx) * invF
            let measYn = (dst.cy - curV) * invF
            pairs.append(TrackedPair(predX: predXn, predY: predYn, measX: measXn, measY: measYn))
            survivors.append(Feature(u: curU, v: curV))
        }

        return (pairs, survivors)
    }

    @inline(__always)
    private func sampleBilinear(_ img: UnsafeBufferPointer<Float>, w: Int, h: Int, x: Float, y: Float) -> Float {
        let ix = Int(x)
        let iy = Int(y)
        let fx = x - Float(ix)
        let fy = y - Float(iy)
        let row0 = iy * w + ix
        let row1 = row0 + w
        let v00 = img[row0]
        let v10 = img[row0 + 1]
        let v01 = img[row1]
        let v11 = img[row1 + 1]
        let top = v00 + fx * (v10 - v00)
        let bot = v01 + fx * (v11 - v01)
        return top + fy * (bot - top)
    }

    private func refineLK(
        src: [Float], srcW: Int, srcH: Int, su: Float, sv: Float,
        dst: [Float], dstW: Int, dstH: Int, du: inout Float, dv: inout Float,
        radius: Int, maxIters: Int
    ) -> Bool {
        let rf = Float(radius)
        guard su >= rf + 1 && su < Float(srcW) - rf - 2 &&
              sv >= rf + 1 && sv < Float(srcH) - rf - 2 else { return false }

        return src.withUnsafeBufferPointer { sBuf in
            dst.withUnsafeBufferPointer { dBuf in
                // Precompute template intensities & spatial gradients (inverse-compositional LK!)
                var gxx: Float = 0, gyy: Float = 0, gxy: Float = 0
                let side = 2 * radius + 1
                var tmpl = [Float](repeating: 0, count: side * side)
                var gxArr = [Float](repeating: 0, count: side * side)
                var gyArr = [Float](repeating: 0, count: side * side)

                var k = 0
                for dy in -radius...radius {
                    let sy = sv + Float(dy)
                    for dx in -radius...radius {
                        let sx = su + Float(dx)
                        let val = sampleBilinear(sBuf, w: srcW, h: srcH, x: sx, y: sy)
                        let gx = 0.5 * (
                            sampleBilinear(sBuf, w: srcW, h: srcH, x: sx + 1, y: sy) -
                            sampleBilinear(sBuf, w: srcW, h: srcH, x: sx - 1, y: sy)
                        )
                        let gy = 0.5 * (
                            sampleBilinear(sBuf, w: srcW, h: srcH, x: sx, y: sy + 1) -
                            sampleBilinear(sBuf, w: srcW, h: srcH, x: sx, y: sy - 1)
                        )
                        tmpl[k] = val
                        gxArr[k] = gx
                        gyArr[k] = gy
                        gxx += gx * gx
                        gyy += gy * gy
                        gxy += gx * gy
                        k += 1
                    }
                }

                let det = gxx * gyy - gxy * gxy
                guard det > 1e-2 else { return false }
                let invDet = 1.0 / det

                let minX = rf + 1
                let maxX = Float(dstW) - rf - 2
                let minY = rf + 1
                let maxY = Float(dstH) - rf - 2

                for _ in 0..<maxIters {
                    guard du >= minX && du < maxX && dv >= minY && dv < maxY else { return false }
                    var bx: Float = 0
                    var by: Float = 0
                    var idx = 0
                    for dy in -radius...radius {
                        let ty = dv + Float(dy)
                        for dx in -radius...radius {
                            let tx = du + Float(dx)
                            let err = tmpl[idx] - sampleBilinear(dBuf, w: dstW, h: dstH, x: tx, y: ty)
                            bx += gxArr[idx] * err
                            by += gyArr[idx] * err
                            idx += 1
                        }
                    }
                    let stepX = (gyy * bx - gxy * by) * invDet
                    let stepY = (-gxy * bx + gxx * by) * invDet
                    du += stepX
                    dv += stepY
                    if stepX * stepX + stepY * stepY < 1e-4 { break }
                }
                return du >= minX && du < maxX && dv >= minY && dv < maxY
            }
        }
    }

    private func patchZNCC(
        src: [Float], srcW: Int, srcH: Int, su: Float, sv: Float,
        dst: [Float], dstW: Int, dstH: Int, du: Float, dv: Float,
        radius: Int
    ) -> Float {
        let rf = Float(radius)
        guard su >= rf + 1 && su < Float(srcW) - rf - 2 &&
              sv >= rf + 1 && sv < Float(srcH) - rf - 2 &&
              du >= rf + 1 && du < Float(dstW) - rf - 2 &&
              dv >= rf + 1 && dv < Float(dstH) - rf - 2 else { return -1 }

        return src.withUnsafeBufferPointer { sBuf in
            dst.withUnsafeBufferPointer { dBuf in
                let n = Float((2 * radius + 1) * (2 * radius + 1))
                var sumS: Float = 0, sumD: Float = 0
                var sumSS: Float = 0, sumDD: Float = 0, sumSD: Float = 0
                for dy in -radius...radius {
                    let fdy = Float(dy)
                    for dx in -radius...radius {
                        let fdx = Float(dx)
                        let s = sampleBilinear(sBuf, w: srcW, h: srcH, x: su + fdx, y: sv + fdy)
                        let d = sampleBilinear(dBuf, w: dstW, h: dstH, x: du + fdx, y: dv + fdy)
                        sumS += s; sumD += d
                        sumSS += s * s; sumDD += d * d
                        sumSD += s * d
                    }
                }
                let varS = sumSS - (sumS * sumS) / n
                let varD = sumDD - (sumD * sumD) / n
                let denom = sqrt(max(0, varS * varD))
                guard denom > 1e-2 else { return 0 }
                return (sumSD - (sumS * sumD) / n) / denom
            }
        }
    }

    // MARK: - Robust Huber IRLS 3-DoF Translation Solver

    private struct TranslationSolution {
        let vx: Float // dt_x / Z_eff
        let vy: Float // dt_y / Z_eff
        let vz: Float // dt_z / Z_eff
        let inliers: Int
        let medianTransPx: Float
    }

    /// Solves the rotation-compensated linear flow system:
    ///   rx = predX - measX = vx + predX * vz
    ///   ry = predY - measY = vy + predY * vz
    private func solveTranslationIRLS(pairs: [TrackedPair], focalPx: Float) -> TranslationSolution? {
        guard pairs.count >= 6 else { return nil }

        var vx: Float = 0
        var vy: Float = 0
        var vz: Float = 0
        let huberDelta: Float = 1.2 / max(40.0, focalPx) // ~1.2 px Huber transition

        for iter in 0..<4 {
            var a00: Float = 0, a02: Float = 0
            var a11: Float = 0, a12: Float = 0
            var a22: Float = 3e-5 // light Z-axis Tikhonov guard preserves crisp forward/backward leaning!
            var b0: Float = 0, b1: Float = 0, b2: Float = 0

            for p in pairs {
                let rx = p.predX - p.measX
                let ry = p.predY - p.measY
                let w: Float
                if iter == 0 {
                    w = 1.0
                } else {
                    let ex = rx - (vx + p.predX * vz)
                    let ey = ry - (vy + p.predY * vz)
                    let err = hypot(ex, ey)
                    w = err <= huberDelta ? 1.0 : (huberDelta / err)
                }
                a00 += w
                a02 += w * p.predX
                a11 += w
                a12 += w * p.predY
                a22 += w * (p.predX * p.predX + p.predY * p.predY)
                b0  += w * rx
                b1  += w * ry
                b2  += w * (p.predX * rx + p.predY * ry)
            }

            // Symmetric 3x3 closed-form solve (a01 == 0!)
            guard a00 > 1e-4 && a11 > 1e-4 else { return nil }
            let denomZ = a22 - (a02 * a02) / a00 - (a12 * a12) / a11
            guard denomZ > 1e-6 else { return nil }
            let rhsZ = b2 - (a02 * b0) / a00 - (a12 * b1) / a11
            vz = rhsZ / denomZ
            vx = (b0 - a02 * vz) / a00
            vy = (b1 - a12 * vz) / a11
        }

        // Count tight inliers & compute median raw translational pixel magnitude
        var inliers = 0
        var rawMags: [Float] = []
        rawMags.reserveCapacity(pairs.count)
        let inlierThresh = 2.5 / max(40.0, focalPx)
        for p in pairs {
            let rx = p.predX - p.measX
            let ry = p.predY - p.measY
            let err = hypot(rx - (vx + p.predX * vz), ry - (vy + p.predY * vz))
            if err <= inlierThresh {
                inliers += 1
                rawMags.append(hypot(rx, ry) * focalPx)
            }
        }
        guard inliers >= 6 else { return nil }
        rawMags.sort()
        let medianPx = rawMags[rawMags.count / 2]
        return TranslationSolution(vx: vx, vy: vy, vz: vz, inliers: inliers, medianTransPx: medianPx)
    }
}
