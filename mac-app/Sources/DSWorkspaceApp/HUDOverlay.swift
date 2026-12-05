import AppKit
import Foundation

/// Floating translucent pill HUD displayed briefly at the top-center of the active Mac screen
/// whenever focus toggles between Mac and INMO Future.
final class HUDOverlay {
    private var panel: NSPanel?
    private var titleLabel: NSTextField?
    private var subtitleLabel: NSTextField?
    private var hideWorkItem: DispatchWorkItem?

    func show(title: String, subtitle: String? = nil, accent: NSColor = .systemBlue, duration: TimeInterval = 1.4) {
        DispatchQueue.main.async { [weak self] in
            self?.presentOnMain(title: title, subtitle: subtitle, accent: accent, duration: duration)
        }
    }

    private func presentOnMain(title: String, subtitle: String?, accent: NSColor, duration: TimeInterval) {
        hideWorkItem?.cancel()

        let width: CGFloat = 340
        let height: CGFloat = subtitle == nil ? 46 : 64

        if panel == nil {
            let p = NSPanel(
                contentRect: NSRect(x: 0, y: 0, width: width, height: height),
                styleMask: [.nonactivatingPanel, .borderless],
                backing: .buffered,
                defer: false
            )
            p.level = .statusBar
            p.isOpaque = false
            p.backgroundColor = .clear
            p.hasShadow = true
            p.ignoresMouseEvents = true
            p.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .transient]

            let effect = NSVisualEffectView(frame: NSRect(x: 0, y: 0, width: width, height: height))
            effect.material = .hudWindow
            effect.blendingMode = .behindWindow
            effect.state = .active
            effect.wantsLayer = true
            effect.layer?.cornerRadius = 14
            effect.layer?.masksToBounds = true
            effect.layer?.borderWidth = 1.0
            effect.layer?.borderColor = NSColor.white.withAlphaComponent(0.18).cgColor

            let tLabel = NSTextField(labelWithString: "")
            tLabel.font = NSFont.systemFont(ofSize: 14, weight: .semibold)
            tLabel.alignment = .center
            tLabel.textColor = .labelColor
            tLabel.translatesAutoresizingMaskIntoConstraints = false

            let sLabel = NSTextField(labelWithString: "")
            sLabel.font = NSFont.systemFont(ofSize: 11, weight: .regular)
            sLabel.alignment = .center
            sLabel.textColor = .secondaryLabelColor
            sLabel.translatesAutoresizingMaskIntoConstraints = false

            let stack = NSStackView(views: [tLabel, sLabel])
            stack.orientation = .vertical
            stack.alignment = .centerX
            stack.spacing = 2
            stack.translatesAutoresizingMaskIntoConstraints = false

            effect.addSubview(stack)
            NSLayoutConstraint.activate([
                stack.centerXAnchor.constraint(equalTo: effect.centerXAnchor),
                stack.centerYAnchor.constraint(equalTo: effect.centerYAnchor),
                stack.leadingAnchor.constraint(greaterThanOrEqualTo: effect.leadingAnchor, constant: 16),
                stack.trailingAnchor.constraint(lessThanOrEqualTo: effect.trailingAnchor, constant: -16),
            ])

            p.contentView = effect
            self.panel = p
            self.titleLabel = tLabel
            self.subtitleLabel = sLabel
        }

        guard let panel else { return }
        titleLabel?.stringValue = title
        titleLabel?.textColor = accent
        if let subtitle, !subtitle.isEmpty {
            subtitleLabel?.stringValue = subtitle
            subtitleLabel?.isHidden = false
        } else {
            subtitleLabel?.isHidden = true
        }

        let screen = NSScreen.screens.first(where: { NSMouseInRect(NSEvent.mouseLocation, $0.frame, false) })
            ?? NSScreen.main
            ?? NSScreen.screens.first
        if let visible = screen?.visibleFrame {
            let x = visible.midX - width / 2
            let y = visible.maxY - height - 24
            panel.setFrame(NSRect(x: x, y: y, width: width, height: height), display: true)
            panel.contentView?.frame = NSRect(x: 0, y: 0, width: width, height: height)
        }

        panel.alphaValue = 1.0
        panel.orderFrontRegardless()

        let work = DispatchWorkItem { [weak panel] in
            NSAnimationContext.runAnimationGroup({ ctx in
                ctx.duration = 0.25
                panel?.animator().alphaValue = 0.0
            }, completionHandler: {
                panel?.orderOut(nil)
            })
        }
        hideWorkItem = work
        DispatchQueue.main.asyncAfter(deadline: .now() + duration, execute: work)
    }
}
