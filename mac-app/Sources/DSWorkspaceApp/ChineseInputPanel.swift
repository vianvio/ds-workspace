import AppKit
import Foundation

/// Sleek floating macOS input pill that leverages macOS's native Chinese IME
/// (Apple Pinyin, WeType, Sogou, Rime/Squirrel, etc.) and streams every committed
/// UTF-8 phrase straight into INMO Future's focused input field via `dsw-agent`.
final class ChineseInputPanel {
    enum SpecialKey {
        case enter
        case backspace
        case forwardDelete
        case tab
        case left
        case right
        case up
        case down
    }

    var onCommitText: ((String) -> Void)?
    var onSpecialKey: ((SpecialKey) -> Void)?
    var onRequestClose: (() -> Void)?
    var onEmergencyRelease: (() -> Void)?

    private var panel: KeyableHUDPanel?
    private var textView: IMEProxyTextView?
    private var feedbackLabel: NSTextField?
    private(set) var isVisible: Bool = false

    func show() {
        DispatchQueue.main.async { [weak self] in
            self?.presentOnMain()
        }
    }

    func hide() {
        DispatchQueue.main.async { [weak self] in
            self?.dismissOnMain()
        }
    }

    func updateSentFeedback(_ text: String) {
        DispatchQueue.main.async { [weak self] in
            let preview = text.replacingOccurrences(of: "\n", with: " ")
            let clipped = preview.count > 18 ? String(preview.prefix(18)) + "…" : preview
            self?.feedbackLabel?.stringValue = "✓ 已输入：\(clipped)"
            self?.feedbackLabel?.textColor = .systemGreen
        }
    }

    private func presentOnMain() {
        let width: CGFloat = 460
        let height: CGFloat = 82

        if panel == nil {
            let p = KeyableHUDPanel(
                contentRect: NSRect(x: 0, y: 0, width: width, height: height),
                styleMask: [.borderless],
                backing: .buffered,
                defer: false
            )
            p.level = .statusBar
            p.isOpaque = false
            p.backgroundColor = .clear
            p.hasShadow = true
            p.hidesOnDeactivate = false
            p.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]

            let effect = NSVisualEffectView(frame: NSRect(x: 0, y: 0, width: width, height: height))
            effect.material = .hudWindow
            effect.blendingMode = .behindWindow
            effect.state = .active
            effect.wantsLayer = true
            effect.layer?.cornerRadius = 14
            effect.layer?.masksToBounds = true
            effect.layer?.borderWidth = 1.2
            effect.layer?.borderColor = NSColor.systemCyan.withAlphaComponent(0.45).cgColor

            let header = NSTextField(labelWithString: "🇨🇳 中文输入直通眼镜 · Esc 返回键鼠 · 双击右 Option 切回 Mac")
            header.font = NSFont.systemFont(ofSize: 11, weight: .medium)
            header.textColor = .secondaryLabelColor
            header.translatesAutoresizingMaskIntoConstraints = false

            let fb = NSTextField(labelWithString: "用 Mac 输入法打字，选词后自动发送")
            fb.font = NSFont.systemFont(ofSize: 11, weight: .regular)
            fb.textColor = .tertiaryLabelColor
            fb.alignment = .right
            fb.lineBreakMode = .byTruncatingTail
            fb.translatesAutoresizingMaskIntoConstraints = false

            let inputContainer = NSView()
            inputContainer.wantsLayer = true
            inputContainer.layer?.cornerRadius = 8
            inputContainer.layer?.backgroundColor = NSColor.textBackgroundColor.withAlphaComponent(0.35).cgColor
            inputContainer.translatesAutoresizingMaskIntoConstraints = false

            let tv = IMEProxyTextView(frame: NSRect(x: 0, y: 0, width: width - 32, height: 30))
            tv.drawsBackground = false
            tv.isRichText = false
            tv.isFieldEditor = true
            tv.font = NSFont.systemFont(ofSize: 15, weight: .regular)
            tv.textColor = .labelColor
            tv.insertionPointColor = .systemCyan
            tv.textContainerInset = NSSize(width: 6, height: 6)
            tv.translatesAutoresizingMaskIntoConstraints = false

            tv.onCommitText = { [weak self] committed in
                self?.updateSentFeedback(committed)
                self?.onCommitText?(committed)
            }
            tv.onSpecialKey = { [weak self] key in
                self?.onSpecialKey?(key)
            }
            tv.onRequestClose = { [weak self] in
                self?.onRequestClose?()
            }
            tv.onEmergencyRelease = { [weak self] in
                self?.onEmergencyRelease?()
            }

            inputContainer.addSubview(tv)
            effect.addSubview(header)
            effect.addSubview(inputContainer)
            effect.addSubview(fb)

            NSLayoutConstraint.activate([
                header.topAnchor.constraint(equalTo: effect.topAnchor, constant: 9),
                header.leadingAnchor.constraint(equalTo: effect.leadingAnchor, constant: 14),
                header.trailingAnchor.constraint(equalTo: effect.trailingAnchor, constant: -14),

                inputContainer.topAnchor.constraint(equalTo: header.bottomAnchor, constant: 6),
                inputContainer.leadingAnchor.constraint(equalTo: effect.leadingAnchor, constant: 12),
                inputContainer.trailingAnchor.constraint(equalTo: effect.trailingAnchor, constant: -12),
                inputContainer.heightAnchor.constraint(equalToConstant: 32),

                tv.leadingAnchor.constraint(equalTo: inputContainer.leadingAnchor, constant: 4),
                tv.trailingAnchor.constraint(equalTo: inputContainer.trailingAnchor, constant: -4),
                tv.topAnchor.constraint(equalTo: inputContainer.topAnchor),
                tv.bottomAnchor.constraint(equalTo: inputContainer.bottomAnchor),

                fb.topAnchor.constraint(equalTo: inputContainer.bottomAnchor, constant: 3),
                fb.leadingAnchor.constraint(equalTo: effect.leadingAnchor, constant: 14),
                fb.trailingAnchor.constraint(equalTo: effect.trailingAnchor, constant: -14),
            ])

            p.contentView = effect
            self.panel = p
            self.textView = tv
            self.feedbackLabel = fb
        }

        guard let panel, let textView else { return }
        textView.clearSilently()
        feedbackLabel?.stringValue = "用 Mac 输入法打字，选词后自动发送（Cmd+V 可直接粘贴）"
        feedbackLabel?.textColor = .tertiaryLabelColor

        let screen = NSScreen.screens.first(where: { NSMouseInRect(NSEvent.mouseLocation, $0.frame, false) })
            ?? NSScreen.main
            ?? NSScreen.screens.first
        if let visible = screen?.visibleFrame {
            let x = visible.midX - width / 2
            let y = visible.maxY - height - 28
            panel.setFrame(NSRect(x: x, y: y, width: width, height: height), display: true)
            panel.contentView?.frame = NSRect(x: 0, y: 0, width: width, height: height)
        }

        isVisible = true
        NSApp.activate(ignoringOtherApps: true)
        panel.makeKeyAndOrderFront(nil)
        panel.makeFirstResponder(textView)
    }

    private func dismissOnMain() {
        guard isVisible else { return }
        isVisible = false
        textView?.clearSilently()
        panel?.orderOut(nil)
    }
}

private final class KeyableHUDPanel: NSPanel {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }
}

private final class IMEProxyTextView: NSTextView {
    var onCommitText: ((String) -> Void)?
    var onSpecialKey: ((ChineseInputPanel.SpecialKey) -> Void)?
    var onRequestClose: (() -> Void)?
    var onEmergencyRelease: (() -> Void)?

    private var suppressCommit = false

    func clearSilently() {
        suppressCommit = true
        defer { suppressCommit = false }
        inputContext?.discardMarkedText()
        unmarkText()
        self.string = ""
        self.setSelectedRange(NSRange(location: 0, length: 0))
    }

    override func insertText(_ string: Any, replacementRange: NSRange) {
        let text: String
        if let s = string as? String {
            text = s
        } else if let attr = string as? NSAttributedString {
            text = attr.string
        } else {
            return
        }

        // Let NSTextView replace the active marked range cleanly so macOS's IME server
        // (SCIM / WeType / Sogou / Rime) knows the composition succeeded and will NOT
        // fire a fallback commit of the raw pinyin string (e.g. "ce'shi").
        super.insertText(string, replacementRange: replacementRange)

        // Remove only the committed text (preserve any trailing marked range if partial commit)
        if hasMarkedText() {
            let mr = markedRange()
            if mr.location > 0 {
                textStorage?.deleteCharacters(in: NSRange(location: 0, length: mr.location))
            }
        } else {
            self.string = ""
            self.setSelectedRange(NSRange(location: 0, length: 0))
        }

        guard !suppressCommit, !text.isEmpty else { return }
        onCommitText?(text)
    }

    override func doCommand(by selector: Selector) {
        if hasMarkedText() {
            // Let macOS Chinese IME handle backspace/arrows/enter/esc while composing pinyin
            super.doCommand(by: selector)
            return
        }

        switch selector {
        case #selector(insertNewline(_:)):
            onSpecialKey?(.enter)
        case #selector(deleteBackward(_:)):
            onSpecialKey?(.backspace)
        case #selector(deleteForward(_:)):
            onSpecialKey?(.forwardDelete)
        case #selector(insertTab(_:)):
            onSpecialKey?(.tab)
        case #selector(moveLeft(_:)):
            onSpecialKey?(.left)
        case #selector(moveRight(_:)):
            onSpecialKey?(.right)
        case #selector(moveUp(_:)):
            onSpecialKey?(.up)
        case #selector(moveDown(_:)):
            onSpecialKey?(.down)
        case #selector(cancelOperation(_:)):
            onRequestClose?()
        default:
            super.doCommand(by: selector)
        }
    }

    override func paste(_ sender: Any?) {
        if let str = NSPasteboard.general.string(forType: .string), !str.isEmpty {
            clearSilently()
            onCommitText?(str)
        }
    }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        let mods = event.modifierFlags.intersection([.command, .control, .option, .shift])
        // Cmd+V -> direct UTF-8 paste to glasses
        if mods == .command && event.charactersIgnoringModifiers?.lowercased() == "v" {
            paste(nil)
            return true
        }
        // Cmd+I -> close Chinese bar and return to HID glasses control
        if mods == .command && event.charactersIgnoringModifiers?.lowercased() == "i" {
            onRequestClose?()
            return true
        }
        // Ctrl+Space -> toggle Chinese bar closed
        if mods == .control && event.keyCode == 49 {
            onRequestClose?()
            return true
        }
        // Ctrl+Esc -> emergency release back to Mac
        if mods.contains(.control) && event.keyCode == 53 {
            onEmergencyRelease?()
            return true
        }
        return super.performKeyEquivalent(with: event)
    }
}
