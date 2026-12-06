import XCTest
@testable import DSWorkspaceCore

final class MacSpatialVIOTests: XCTestCase {
    private let w = 160
    private let h = 90
    private let focalNorm: Float = 0.50

    /// Renders a realistic textured 3D wall located at world `z = -wallDepth` as seen from
    /// camera at world `camPos` with OpenGL orientation `camRot` (`+X` right, `+Y` up, `-Z` forward).
    private func renderSyntheticWall(
        camPos: MacSpatialVIOEngine.Vec3,
        camRot: MacSpatialVIOEngine.Quat,
        wallDepth: Float = 1.65,
        movingBlobCenterUV: (Float, Float)? = nil
    ) -> [Float] {
        let fx = focalNorm * Float(w)
        let cx = Float(w) * 0.5
        let cy = Float(h) * 0.5
        var img = [Float](repeating: 0, count: w * h)

        for py in 0..<h {
            let ny = (cy - Float(py)) / fx
            for px in 0..<w {
                let nx = (Float(px) - cx) / fx
                // Ray in world frame: origin = camPos, dir = camRot * (nx, ny, -1)
                let dirW = camRot.rotate(MacSpatialVIOEngine.Vec3(nx, ny, -1.0))
                let denom = dirW.z
                var val: Float = 128.0
                if abs(denom) > 1e-4 {
                    let t = (-wallDepth - camPos.z) / denom
                    if t > 0.1 {
                        let wx = camPos.x + dirW.x * t
                        let wy = camPos.y + dirW.y * t
                        // Rich multi-frequency smooth checkerboard + circular dots (clean KLT corners!)
                        let p1 = sin(wx * 9.5) * cos(wy * 9.5)
                        let p2 = sin((wx + wy) * 17.0) * 0.55
                        let p3 = cos((wx - wy * 1.3) * 23.0) * 0.35
                        val = max(10, min(245, 128.0 + 62.0 * p1 + 36.0 * p2 + 24.0 * p3))
                    }
                }
                if let blob = movingBlobCenterUV {
                    let bu = Float(px) / Float(w)
                    let bv = Float(py) / Float(h)
                    let d = hypot(bu - blob.0, bv - blob.1)
                    if d < 0.18 {
                        val = 240.0 - 90.0 * (d / 0.18)
                    }
                }
                img[py * w + px] = val
            }
        }
        return img
    }

    private func quatYawPitch(yaw: Float, pitch: Float) -> MacSpatialVIOEngine.Quat {
        let hy = yaw * 0.5
        let hp = pitch * 0.5
        let qY = MacSpatialVIOEngine.Quat(x: 0, y: sin(hy), z: 0, w: cos(hy))
        let qP = MacSpatialVIOEngine.Quat(x: sin(hp), y: 0, z: 0, w: cos(hp))
        return qY * qP
    }

    func testStationaryHasZeroDrift() {
        let vio = MacSpatialVIOEngine()
        let img = renderSyntheticWall(camPos: .zero, camRot: .identity)
        var out: MacSpatialVIOEngine.PoseOutput?
        for i in 0..<15 {
            out = vio.processFrame(
                luma: img, width: w, height: h, focalNorm: focalNorm,
                headRot: .identity, linAccWorld: .zero,
                timestampSec: Double(i) * (1.0 / 30.0)
            )
        }
        XCTAssertNotNil(out)
        XCTAssertLessThan(out!.position.length, 0.002)
        XCTAssertGreaterThan(out!.inlierCount, 12)
    }

    func testPureHeadRotationProducesNearZeroFalseTranslation() {
        let vio = MacSpatialVIOEngine()
        // Smoothly turn head +14 deg yaw and +6 deg pitch with ZERO translation
        var lastPos = MacSpatialVIOEngine.Vec3.zero
        for i in 0..<12 {
            let frac = Float(i) / 11.0
            let rot = quatYawPitch(yaw: frac * 0.24, pitch: frac * 0.10)
            let img = renderSyntheticWall(camPos: .zero, camRot: rot)
            let out = vio.processFrame(
                luma: img, width: w, height: h, focalNorm: focalNorm,
                headRot: rot, linAccWorld: .zero,
                timestampSec: Double(i) * (1.0 / 30.0)
            )
            lastPos = out.position
        }
        XCTAssertLessThan(lastPos.length, 0.025, "Pure head turn should not cause false translation: \(lastPos)")
    }

    func testLateralStepAndStandingUpAndLeaningBack() {
        // 1. Step RIGHT (+0.24m along +X)
        do {
            let vio = MacSpatialVIOEngine()
            var last = MacSpatialVIOEngine.Vec3.zero
            for i in 0...12 {
                let x = Float(i) * 0.02
                let img = renderSyntheticWall(camPos: .init(x, 0, 0), camRot: .identity)
                let out = vio.processFrame(
                    luma: img, width: w, height: h, focalNorm: focalNorm,
                    headRot: .identity, linAccWorld: .init(0.4, 0, 0),
                    timestampSec: Double(i) * (1.0 / 30.0)
                )
                last = out.position
            }
            XCTAssertGreaterThan(last.x, 0.16)
            XCTAssertLessThan(last.x, 0.34)
            XCTAssertLessThan(abs(last.y), 0.04)
        }

        // 2. Stand UP (+0.20m along +Y)
        do {
            let vio = MacSpatialVIOEngine()
            var last = MacSpatialVIOEngine.Vec3.zero
            for i in 0...10 {
                let y = Float(i) * 0.02
                let img = renderSyntheticWall(camPos: .init(0, y, 0), camRot: .identity)
                let out = vio.processFrame(
                    luma: img, width: w, height: h, focalNorm: focalNorm,
                    headRot: .identity, linAccWorld: .init(0, 0.4, 0),
                    timestampSec: Double(i) * (1.0 / 30.0)
                )
                last = out.position
            }
            XCTAssertGreaterThan(last.y, 0.13)
            XCTAssertLessThan(last.y, 0.28)
            XCTAssertLessThan(abs(last.x), 0.04)
        }

        // 3. Lean BACKWARD (+0.24m along +Z -> scene shrinks toward principal point)
        do {
            let vio = MacSpatialVIOEngine()
            var last = MacSpatialVIOEngine.Vec3.zero
            for i in 0...12 {
                let z = Float(i) * 0.02
                let img = renderSyntheticWall(camPos: .init(0, 0, z), camRot: .identity)
                let out = vio.processFrame(
                    luma: img, width: w, height: h, focalNorm: focalNorm,
                    headRot: .identity, linAccWorld: .init(0, 0, 0.4),
                    timestampSec: Double(i) * (1.0 / 30.0)
                )
                last = out.position
            }
            XCTAssertGreaterThan(last.z, 0.14, "Leaning backward must produce positive +Z head translation: \(last)")
            XCTAssertLessThan(last.z, 0.36)
        }
    }

    func testHandExclusionMaskPreventsWavingHandFromCorrupting6DoF() {
        let vio = MacSpatialVIOEngine()
        // Camera is completely stationary while a giant bright hand waves left -> right across the middle!
        var maxErr: Float = 0
        for i in 0..<12 {
            let bx: Float = 0.25 + Float(i) * 0.045
            let by: Float = 0.50
            let img = renderSyntheticWall(camPos: .zero, camRot: .identity, movingBlobCenterUV: (bx, by))
            let mask = MacSpatialVIOEngine.NormRect(
                minX: max(0, bx - 0.22),
                minY: max(0, by - 0.24),
                maxX: min(1, bx + 0.22),
                maxY: min(1, by + 0.24)
            )
            let out = vio.processFrame(
                luma: img, width: w, height: h, focalNorm: focalNorm,
                headRot: .identity, linAccWorld: .zero,
                timestampSec: Double(i) * (1.0 / 30.0),
                exclusionRects: [mask]
            )
            maxErr = max(maxErr, out.position.length)
        }
        XCTAssertLessThan(maxErr, 0.015, "Hand mask must block waving hand from inducing head drift: \(maxErr)")
    }

    func testRecenterEpochResetsOriginCleanly() {
        let vio = MacSpatialVIOEngine()
        for i in 0...8 {
            let img = renderSyntheticWall(camPos: .init(Float(i) * 0.02, 0, 0), camRot: .identity)
            _ = vio.processFrame(
                luma: img, width: w, height: h, focalNorm: focalNorm,
                headRot: .identity, linAccWorld: .init(0.4, 0, 0),
                timestampSec: Double(i) * (1.0 / 30.0),
                recenterEpoch: 1
            )
        }
        XCTAssertGreaterThan(vio.position.x, 0.10)

        let imgAfter = renderSyntheticWall(camPos: .init(0.16, 0, 0), camRot: .identity)
        let resetOut = vio.processFrame(
            luma: imgAfter, width: w, height: h, focalNorm: focalNorm,
            headRot: .identity, linAccWorld: .zero,
            timestampSec: 0.40,
            recenterEpoch: 2
        )
        XCTAssertTrue(resetOut.resetOrigin)
        XCTAssertEqual(resetOut.position, .zero)
    }

    func testNoisyLowLightStationaryHasZeroDrift() {
        let vio = MacSpatialVIOEngine()
        let base = renderSyntheticWall(camPos: .zero, camRot: .identity)
        var seed: UInt64 = 0x1234_5678_9ABC_DEF0
        var maxDrift: Float = 0
        for f in 0..<40 {
            var noisy = base
            for i in 0..<noisy.count {
                // Deterministic low-light CMOS ISO noise (±7 gray levels every frame)
                seed = seed &* 6364136223846793005 &+ 1442695040888963407
                let n = Float(Int((seed >> 33) & 0xF) - 7)
                noisy[i] = max(0, min(255, base[i] * 0.45 + n))
            }
            let out = vio.processFrame(
                luma: noisy, width: w, height: h, focalNorm: focalNorm,
                headRot: .identity, linAccWorld: .init(0.02, -0.01, 0.02),
                timestampSec: Double(f) * (1.0 / 30.0)
            )
            maxDrift = max(maxDrift, out.position.length)
        }
        XCTAssertLessThan(maxDrift, 0.015, "Low-light ISO noise while stationary must stay locked at 0m: \(maxDrift)")
    }

    func testScrollingMonitorInFrontOfStationaryHeadCausesZeroDrift() {
        let vio = MacSpatialVIOEngine()
        // Entire wall shifts 0.03m/frame (like watching a scrolling IDE / video on a monitor right in front of you)
        // while the user's head is completely still (QTI linear_acceleration = 0.01 m/s²).
        var maxDrift: Float = 0
        for i in 0..<20 {
            let fakeScrollY = Float(i) * 0.03
            let img = renderSyntheticWall(camPos: .init(0, fakeScrollY, 0), camRot: .identity)
            let out = vio.processFrame(
                luma: img, width: w, height: h, focalNorm: focalNorm,
                headRot: .identity, linAccWorld: .init(0.01, -0.01, 0.01),
                timestampSec: Double(i) * (1.0 / 30.0)
            )
            maxDrift = max(maxDrift, out.position.length)
        }
        XCTAssertLessThan(maxDrift, 0.001, "Scrolling monitor while head is still must produce 0.000m drift: \(maxDrift)")
    }
}
