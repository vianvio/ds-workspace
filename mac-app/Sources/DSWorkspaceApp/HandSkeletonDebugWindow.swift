import AppKit
import CoreGraphics
import DSWorkspaceCore
import Foundation

/// Live macOS Debug Window rendering INMO Future's first-person 640x480 camera stream with:
///  - Exact 21-joint Apple Vision hand skeleton + fingertip confidence & pinch ratio callouts
///  - Dashed mapped waveguide FOV boundary box
///  - Green MacSpatialVIOEngine tracked static background features & red hand-exclusion masks
///  - Real-time VIO 6DoF `(x, y, z)` coordinates, inliers, anchor lock, and IMU acceleration
final class HandSkeletonDebugWindow: NSObject, NSWindowDelegate {
    var onVisibilityChanged: ((Bool) -> Void)?

    private var window: NSPanel?
    private var canvasView: DebugCanvasView?

    var isVisible: Bool {
        window?.isVisible ?? false
    }

    func show() {
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            if let w = self.window {
                w.makeKeyAndOrderFront(nil)
                NSApp.activate(ignoringOtherApps: true)
                self.onVisibilityChanged?(true)
                return
            }

            let rect = NSRect(x: 120, y: 120, width: 640, height: 536)
            let panel = NSPanel(
                contentRect: rect,
                styleMask: [.titled, .closable, .resizable, .utilityWindow],
                backing: .buffered,
                defer: false
            )
            panel.title = "🦴 DS Workspace 手势骨架 & Mac 6DoF VIO 实时调试视图"
            panel.isFloatingPanel = true
            panel.level = .floating
            panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
            panel.minSize = NSSize(width: 480, height: 400)
            panel.delegate = self

            let canvas = DebugCanvasView(frame: NSRect(origin: .zero, size: rect.size))
            canvas.autoresizingMask = [.width, .height]
            panel.contentView = canvas

            self.window = panel
            self.canvasView = canvas
            panel.makeKeyAndOrderFront(nil)
            NSApp.activate(ignoringOtherApps: true)
            self.onVisibilityChanged?(true)
        }
    }

    func hide() {
        DispatchQueue.main.async { [weak self] in
            self?.window?.orderOut(nil)
            self?.onVisibilityChanged?(false)
        }
    }

    func toggle() {
        if isVisible { hide() } else { show() }
    }

    func update(snapshot: HandGestureEngine.DebugSnapshot) {
        DispatchQueue.main.async { [weak self] in
            guard let self, self.isVisible else { return }
            self.canvasView?.snapshot = snapshot
            self.canvasView?.needsDisplay = true
        }
    }

    func windowWillClose(_ notification: Notification) {
        onVisibilityChanged?(false)
    }
}

private final class DebugCanvasView: NSView {
    var snapshot: HandGestureEngine.DebugSnapshot?

    private static let bones: [(Int, Int)] = [
        (0, 1), (1, 2), (2, 3), (3, 4),
        (0, 5), (5, 6), (6, 7), (7, 8),
        (0, 9), (9, 10), (10, 11), (11, 12),
        (0, 13), (13, 14), (14, 15), (15, 16),
        (0, 17), (17, 18), (18, 19), (19, 20),
        (5, 9), (9, 13), (13, 17),
    ]

    override func draw(_ dirtyRect: NSRect) {
        guard let ctx = NSGraphicsContext.current?.cgContext else { return }
        ctx.setFillColor(NSColor(calibratedWhite: 0.08, alpha: 1.0).cgColor)
        ctx.fill(bounds)

        let hudHeight: CGFloat = 56
        let imgRect = NSRect(x: 0, y: hudHeight, width: bounds.width, height: max(1, bounds.height - hudHeight))

        guard let snap = snapshot else {
            let msg = "等待眼镜 640×480 摄像头流…（连接办公模式后自动显示）"
            let attrs: [NSAttributedString.Key: Any] = [
                .font: NSFont.systemFont(ofSize: 14, weight: .medium),
                .foregroundColor: NSColor.secondaryLabelColor,
            ]
            msg.draw(at: NSPoint(x: 24, y: bounds.midY), withAttributes: attrs)
            return
        }

        // 1. Raw camera frame (4:3 aspect fit)
        let imgAspect = CGFloat(snap.image.width) / CGFloat(max(1, snap.image.height))
        let viewAspect = imgRect.width / imgRect.height
        let drawRect: NSRect
        if viewAspect > imgAspect {
            let w = imgRect.height * imgAspect
            drawRect = NSRect(x: imgRect.minX + (imgRect.width - w) * 0.5, y: imgRect.minY, width: w, height: imgRect.height)
        } else {
            let h = imgRect.width / imgAspect
            drawRect = NSRect(x: imgRect.minX, y: imgRect.minY + (imgRect.height - h) * 0.5, width: imgRect.width, height: h)
        }
        ctx.draw(snap.image, in: drawRect)

        // Helper: Vision normalized (x: 0..1 left->right, y: 0..1 bottom->top) -> view CGPoint
        func ptVision(_ u: Float, _ v: Float) -> CGPoint {
            CGPoint(
                x: drawRect.minX + CGFloat(u) * drawRect.width,
                y: drawRect.minY + CGFloat(v) * drawRect.height
            )
        }
        // Helper: Top-down normalized (u: 0..1 left->right, v: 0..1 top->bottom) -> view CGPoint
        func ptTopDown(_ u: Float, _ v: Float) -> CGPoint {
            CGPoint(
                x: drawRect.minX + CGFloat(u) * drawRect.width,
                y: drawRect.maxY - CGFloat(v) * drawRect.height
            )
        }

        // 2. Dashed Cyan Box showing the mapped waveguide FOV hand-interaction region
        ctx.saveGState()
        let xMin: Float = 0.50 - 0.48 / 1.45
        let xMax: Float = 0.50 + 0.48 / 1.45
        let yMin: Float = 0.43 - 0.48 / 1.55
        let yMax: Float = 0.43 + 0.48 / 1.55
        let pBL = ptVision(xMin, yMin)
        let pTR = ptVision(xMax, yMax)
        ctx.setStrokeColor(NSColor.systemCyan.withAlphaComponent(0.55).cgColor)
        ctx.setLineWidth(1.5)
        ctx.setLineDash(phase: 0, lengths: [6, 4])
        ctx.stroke(CGRect(x: pBL.x, y: pBL.y, width: pTR.x - pBL.x, height: pTR.y - pBL.y))
        ctx.restoreGState()

        // 3. Red Hand-Exclusion VIO masks
        for m in snap.handMasks {
            let tl = ptTopDown(m.minX, m.minY)
            let br = ptTopDown(m.maxX, m.maxY)
            let r = CGRect(x: tl.x, y: br.y, width: br.x - tl.x, height: tl.y - br.y)
            ctx.setFillColor(NSColor.systemRed.withAlphaComponent(0.14).cgColor)
            ctx.fill(r)
            ctx.setStrokeColor(NSColor.systemRed.withAlphaComponent(0.70).cgColor)
            ctx.setLineWidth(1.2)
            ctx.stroke(r)
        }

        // 4. Green MacSpatialVIOEngine tracked static background features
        ctx.setFillColor(NSColor.systemGreen.withAlphaComponent(0.90).cgColor)
        for p in snap.vioPoints {
            let cg = ptTopDown(p.u, p.v)
            ctx.fillEllipse(in: CGRect(x: cg.x - 2.5, y: cg.y - 2.5, width: 5, height: 5))
        }

        // 5. Exact 21-Joint Vision Hand Skeletons + Pinch Bridge + Tip Confidence Color Coding
        for hand in snap.hands {
            let boneCol: NSColor
            if hand.isOpenPalm {
                boneCol = .systemPurple
            } else if hand.isPinched {
                boneCol = .systemGreen
            } else if hand.pinchRatio < 0.24 {
                boneCol = .systemYellow
            } else {
                boneCol = .systemCyan
            }

            ctx.setLineWidth(2.4)
            ctx.setStrokeColor(boneCol.withAlphaComponent(0.88).cgColor)
            for (a, b) in Self.bones {
                guard a < hand.joints.count, b < hand.joints.count else { continue }
                let ja = hand.joints[a], jb = hand.joints[b]
                guard ja.confidence >= 0.18, jb.confidence >= 0.18 else { continue }
                ctx.beginPath()
                ctx.move(to: ptVision(ja.u, ja.v))
                ctx.addLine(to: ptVision(jb.u, jb.v))
                ctx.strokePath()
            }

            // Pinch gap bridge line between Thumb Tip (4) & Index Tip (8)
            if hand.joints.count >= 9 && hand.joints[4].confidence >= 0.18 && hand.joints[8].confidence >= 0.18 {
                let p4 = ptVision(hand.joints[4].u, hand.joints[4].v)
                let p8 = ptVision(hand.joints[8].u, hand.joints[8].v)
                ctx.setLineWidth(hand.isPinched ? 3.5 : 2.0)
                ctx.setStrokeColor((hand.isPinched ? NSColor.systemGreen : NSColor.systemYellow).cgColor)
                ctx.beginPath()
                ctx.move(to: p4)
                ctx.addLine(to: p8)
                ctx.strokePath()
            }

            // All 21 joint dots
            for (idx, j) in hand.joints.enumerated() where j.confidence >= 0.18 {
                let pt = ptVision(j.u, j.v)
                let isPinchTip = (idx == 4 || idx == 8)
                let rad: CGFloat = isPinchTip ? 6.0 : 3.5
                let fill: NSColor
                if isPinchTip {
                    if j.confidence < 0.45 {
                        fill = .systemRed // Low confidence fingertip -> explains pinch rejection!
                    } else if hand.isPinched {
                        fill = .systemGreen
                    } else if hand.pinchRatio < 0.24 {
                        fill = .systemYellow
                    } else {
                        fill = .white
                    }
                } else {
                    fill = boneCol
                }
                ctx.setFillColor(fill.cgColor)
                ctx.fillEllipse(in: CGRect(x: pt.x - rad, y: pt.y - rad, width: rad * 2, height: rad * 2))
            }
        }

        // 6. Bottom Numeric Telemetry HUD Bar
        ctx.setFillColor(NSColor(calibratedWhite: 0.06, alpha: 0.96).cgColor)
        ctx.fill(CGRect(x: 0, y: 0, width: bounds.width, height: hudHeight))

        let line1 = String(
            format: "Mac 6DoF VIO: pos=(%+.2f, %+.2f, %+.2f)m | inliers=%d/%d | anc=%@ | IMU acc=%.2f m/s² | %.1fms",
            snap.vioPos.x, snap.vioPos.y, snap.vioPos.z,
            snap.vioInliers, snap.vioFeatures,
            snap.vioAnchorLocked ? "LOCK" : "FREE",
            snap.linAccMag, snap.inferenceMs
        )
        let line2: String
        if let h = snap.hands.first {
            line2 = String(
                format: "Hand0: ratio=%.2f (pinch<0.17) | thumbC=%.2f idxC=%.2f | post=%@ | %@ | zone=%@ | %@",
                h.pinchRatio, h.thumbConf, h.indexConf,
                h.isPostureValid ? "OK" : "NO",
                h.isPinched ? "PINCHED" : (h.isOpenPalm ? "PALM" : "OPEN"),
                zoneLabel(snap.hotZone),
                snap.interactionLocked ? "LOCKED" : "EDIT"
            )
        } else {
            line2 = "Hand: 未检测到手部（将手抬至青色虚线框内） | 绿点=VIO背景追踪点 · 红框=手部遮罩 | \(snap.interactionLocked ? "LOCKED" : "EDIT")"
        }

        let monoFont = NSFont.monospacedSystemFont(ofSize: 11.5, weight: .medium)
        line1.draw(at: NSPoint(x: 12, y: 31), withAttributes: [.font: monoFont, .foregroundColor: NSColor.systemCyan])
        line2.draw(at: NSPoint(x: 12, y: 10), withAttributes: [.font: monoFont, .foregroundColor: NSColor.white])
    }

    private func zoneLabel(_ z: SpatialProtocol.PanelHotZone) -> String {
        switch z {
        case .none:        return "INTERIOR"
        case .bottomMove:  return "BOTTOM_BAR"
        case .cornerTL:    return "CORNER_TL"
        case .cornerTR:    return "CORNER_TR"
        case .cornerBL:    return "CORNER_BL"
        case .cornerBR:    return "CORNER_BR"
        case .borderLeft:  return "BORDER_L"
        case .borderRight: return "BORDER_R"
        case .borderTop:   return "BORDER_T"
        }
    }
}
