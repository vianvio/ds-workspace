import AppKit
import Foundation

private enum AppLog {
    private static let logPath = "/tmp/ds-workspace-app.log"
    private static let formatter: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return f
    }()

    static func resetIfLarge() {
        let fm = FileManager.default
        if let attrs = try? fm.attributesOfItem(atPath: logPath),
           let size = attrs[.size] as? UInt64,
           size > 256 * 1024 {
            try? fm.removeItem(atPath: logPath)
        }
    }

    static func info(_ message: String) {
        let line = "[\(formatter.string(from: Date()))] \(message)\n"
        guard let data = line.data(using: .utf8) else { return }
        if !FileManager.default.fileExists(atPath: logPath) {
            FileManager.default.createFile(atPath: logPath, contents: data)
            return
        }
        if let handle = FileHandle(forWritingAtPath: logPath) {
            defer { try? handle.close() }
            _ = try? handle.seekToEnd()
            try? handle.write(contentsOf: data)
        }
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    private var statusItem: NSStatusItem!
    private let bridge = AgentBridge()
    private lazy var captureEngine = InputCaptureEngine(bridge: bridge)
    private let hud = HUDOverlay()
    private let chinesePanel = ChineseInputPanel()

    private var axPollTimer: Timer?
    private var soundFeedbackEnabled = true

    // Dynamic menu items
    private let statusMenuItem = NSMenuItem(title: "状态：正在初始化…", action: nil, keyEquivalent: "")
    private let hotkeyMenuItem = NSMenuItem(title: "热键监听：正在检测权限…", action: nil, keyEquivalent: "")
    private let focusMenuItem = NSMenuItem(title: "当前焦点：Mac（双击右 Option 切换）", action: nil, keyEquivalent: "")
    private let axMenuItem = NSMenuItem(title: "⚠️ 授予辅助功能权限（启用双击右 Option）", action: #selector(requestAccessibility), keyEquivalent: "")
    private let toggleMenuItem = NSMenuItem(title: "切入眼镜控制（双击右 Option）", action: #selector(onToggleCapture), keyEquivalent: "")
    private let chineseMenuItem = NSMenuItem(title: "中文输入条（眼镜模式按 Cmd+I / Ctrl+Space）", action: #selector(onToggleChineseInput), keyEquivalent: "i")
    private let reconnectMenuItem = NSMenuItem(title: "连接 / 重连眼镜无线 UHID 桥", action: #selector(onReconnect), keyEquivalent: "r")
    private let cmdCtrlMenuItem = NSMenuItem(title: "Cmd 映射为 Android Ctrl（顺手复制粘贴）", action: #selector(onToggleCmdCtrl), keyEquivalent: "")
    private let naturalScrollMenuItem = NSMenuItem(title: "自然滚动（Natural Scroll）", action: #selector(onToggleNaturalScroll), keyEquivalent: "")
    private let soundMenuItem = NSMenuItem(title: "切换提示音", action: #selector(onToggleSound), keyEquivalent: "")
    private let scrollNativeVDItem = NSMenuItem(title: "原生浮窗直滚（零误触推荐）", action: #selector(onSelectScrollNativeVD), keyEquivalent: "")
    private let scrollHIDWheelItem = NSMenuItem(title: "标准 HID 滚轮（远程桌面 / 原生应用）", action: #selector(onSelectScrollHIDWheel), keyEquivalent: "")
    private let scrollTouchDragItem = NSMenuItem(title: "触控拖拽模拟（3D 桌面横滑兼容）", action: #selector(onSelectScrollTouchDrag), keyEquivalent: "")
    private var sensitivityItems: [(Double, NSMenuItem)] = []

    func applicationDidFinishLaunching(_ notification: Notification) {
        AppLog.resetIfLarge()
        AppLog.info("DSWorkspace launching pid=\(ProcessInfo.processInfo.processIdentifier) bundle=\(Bundle.main.bundlePath)")
        NSApp.setActivationPolicy(.accessory)
        setupStatusItem()
        wireCallbacks()
        setupAccessibilityAndTap()
        bridge.connectAsync()
    }

    func applicationWillTerminate(_ notification: Notification) {
        axPollTimer?.invalidate()
        captureEngine.stop()
        bridge.disconnectAndCleanup(stopRemoteAgent: true)
    }

    // MARK: - Menu Bar Setup

    private func setupStatusItem() {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        updateStatusIcon()

        let menu = NSMenu()
        statusMenuItem.isEnabled = false
        hotkeyMenuItem.isEnabled = false
        focusMenuItem.isEnabled = false
        menu.addItem(statusMenuItem)
        menu.addItem(hotkeyMenuItem)
        menu.addItem(focusMenuItem)
        menu.addItem(NSMenuItem.separator())

        axMenuItem.target = self
        menu.addItem(axMenuItem)

        toggleMenuItem.target = self
        menu.addItem(toggleMenuItem)

        chineseMenuItem.target = self
        menu.addItem(chineseMenuItem)

        reconnectMenuItem.target = self
        menu.addItem(reconnectMenuItem)

        menu.addItem(NSMenuItem.separator())

        // Screen & Window viewing shortcuts (powered by `dsw` + scrcpy)
        let mirrorItem = NSMenuItem(title: "打开 1080P 主屏实时镜像窗口", action: #selector(onOpenMirror), keyEquivalent: "m")
        mirrorItem.target = self
        menu.addItem(mirrorItem)

        let windowItem = NSMenuItem(title: "打开当前 2D 空间浮窗 (UnityVD)", action: #selector(onOpenUnityWindow), keyEquivalent: "w")
        windowItem.target = self
        menu.addItem(windowItem)

        menu.addItem(NSMenuItem.separator())

        // Quick Android / Glasses controls
        let quickMenu = NSMenu()
        let homeItem = NSMenuItem(title: "发送 Home 主页键", action: #selector(onSendHome), keyEquivalent: "")
        homeItem.target = self
        let backItem = NSMenuItem(title: "发送 Back 返回键", action: #selector(onSendBack), keyEquivalent: "")
        backItem.target = self
        let wakeItem = NSMenuItem(title: "唤醒眼镜屏幕", action: #selector(onWakeGlasses), keyEquivalent: "")
        wakeItem.target = self
        let shotItem = NSMenuItem(title: "无线截屏保存到 captures/", action: #selector(onScreenshot), keyEquivalent: "")
        shotItem.target = self
        let kbSetItem = NSMenuItem(title: "打开眼镜物理键盘设置", action: #selector(onOpenKeyboardSettings), keyEquivalent: "")
        kbSetItem.target = self
        quickMenu.addItem(homeItem)
        quickMenu.addItem(backItem)
        quickMenu.addItem(NSMenuItem.separator())
        quickMenu.addItem(wakeItem)
        quickMenu.addItem(shotItem)
        quickMenu.addItem(kbSetItem)

        let quickParent = NSMenuItem(title: "眼镜快捷操作", action: nil, keyEquivalent: "")
        quickParent.submenu = quickMenu
        menu.addItem(quickParent)

        // Input preferences submenu
        let prefMenu = NSMenu()
        let sensMenu = NSMenu()
        for (val, label) in [(0.6, "0.6x 精细"), (1.0, "1.0x 标准"), (1.5, "1.5x 较快"), (2.0, "2.0x 极速")] {
            let item = NSMenuItem(title: label, action: #selector(onSelectSensitivity(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = val
            item.state = (val == captureEngine.mouseSensitivity) ? .on : .off
            sensMenu.addItem(item)
            sensitivityItems.append((val, item))
        }
        let sensParent = NSMenuItem(title: "鼠标灵敏度", action: nil, keyEquivalent: "")
        sensParent.submenu = sensMenu
        prefMenu.addItem(sensParent)

        let scrollModeMenu = NSMenu()
        scrollNativeVDItem.target = self
        scrollNativeVDItem.state = captureEngine.scrollMode == .nativeVirtualDisplay ? .on : .off
        scrollHIDWheelItem.target = self
        scrollHIDWheelItem.state = captureEngine.scrollMode == .hidWheel ? .on : .off
        scrollTouchDragItem.target = self
        scrollTouchDragItem.state = captureEngine.scrollMode == .touchDrag ? .on : .off
        scrollModeMenu.addItem(scrollNativeVDItem)
        scrollModeMenu.addItem(scrollHIDWheelItem)
        scrollModeMenu.addItem(scrollTouchDragItem)
        let scrollModeParent = NSMenuItem(title: "双指滚动模式", action: nil, keyEquivalent: "")
        scrollModeParent.submenu = scrollModeMenu
        prefMenu.addItem(scrollModeParent)

        cmdCtrlMenuItem.target = self
        cmdCtrlMenuItem.state = captureEngine.mapCommandToControl ? .on : .off
        prefMenu.addItem(cmdCtrlMenuItem)

        naturalScrollMenuItem.target = self
        naturalScrollMenuItem.state = captureEngine.naturalScroll ? .on : .off
        prefMenu.addItem(naturalScrollMenuItem)

        soundMenuItem.target = self
        soundMenuItem.state = soundFeedbackEnabled ? .on : .off
        prefMenu.addItem(soundMenuItem)

        let prefParent = NSMenuItem(title: "键鼠偏好设置", action: nil, keyEquivalent: "")
        prefParent.submenu = prefMenu
        menu.addItem(prefParent)

        menu.addItem(NSMenuItem.separator())

        let quitItem = NSMenuItem(title: "退出 ds-workspace", action: #selector(onQuit), keyEquivalent: "q")
        quitItem.target = self
        menu.addItem(quitItem)

        statusItem.menu = menu
    }

    private func wireCallbacks() {
        bridge.onStateChanged = { [weak self] newState in
            guard let self else { return }
            switch newState {
            case .disconnected(let reason):
                self.statusMenuItem.title = "状态：未连接（\(reason)）"
                self.captureEngine.setCapturing(false)
            case .connecting(let msg):
                self.statusMenuItem.title = "状态：\(msg)"
            case .connected(_, let detail):
                self.statusMenuItem.title = "状态：已连接（\(detail)）"
                AppLog.info("Bridge connected: \(detail), tapActive=\(self.captureEngine.isTapActive)")
                let readySubtitle = self.captureEngine.isTapActive
                    ? "双击右 Option 即可无缝切换 Mac ↔ INMO Future"
                    : "无线桥已连通，等待授予「辅助功能」权限激活双击右 Option"
                self.hud.show(
                    title: self.captureEngine.isTapActive ? "🕶️ ds-workspace 已就绪" : "🕶️ 眼镜已连接（待授权热键）",
                    subtitle: readySubtitle,
                    accent: self.captureEngine.isTapActive ? .systemGreen : .systemOrange,
                    duration: 2.2
                )
            }
            self.updateStatusIcon()
        }

        bridge.onConnectionLost = { [weak self] reason in
            guard let self else { return }
            self.captureEngine.setCapturing(false)
            self.hud.show(
                title: "⚠️ 已自动切回 Mac",
                subtitle: reason,
                accent: .systemOrange,
                duration: 2.2
            )
        }

        captureEngine.onCaptureChanged = { [weak self] capturing in
            guard let self else { return }
            if capturing {
                self.focusMenuItem.title = "当前焦点：INMO Future 眼镜"
                self.toggleMenuItem.title = "切回 Mac（双击右 Option 或 Ctrl+Esc）"
                if self.soundFeedbackEnabled { NSSound(named: "Tink")?.play() }
                self.hud.show(
                    title: "🕶️ 已切入 INMO Future",
                    subtitle: "Cmd+I / Ctrl+Space 中文输入 · 双击右 Option 切回 Mac",
                    accent: .systemCyan,
                    duration: 1.8
                )
            } else {
                self.chinesePanel.hide()
                self.focusMenuItem.title = "当前焦点：Mac（双击右 Option 切换）"
                self.toggleMenuItem.title = "切入眼镜控制（双击右 Option）"
                if self.soundFeedbackEnabled { NSSound(named: "Pop")?.play() }
                self.hud.show(
                    title: "💻 已切回 Mac",
                    subtitle: nil,
                    accent: .labelColor,
                    duration: 1.0
                )
            }
            self.updateStatusIcon()
        }

        captureEngine.onChineseInputModeChanged = { [weak self] active in
            guard let self else { return }
            if active {
                self.chinesePanel.show()
            } else {
                self.chinesePanel.hide()
                if self.captureEngine.isCapturing {
                    self.hud.show(
                        title: "🕶️ 已恢复眼镜键鼠直控",
                        subtitle: "双击右 Option 切回 Mac",
                        accent: .systemCyan,
                        duration: 1.0
                    )
                }
            }
        }

        captureEngine.onQuickStatus = { [weak self] title, subtitle in
            self?.hud.show(title: title, subtitle: subtitle, accent: .systemGreen, duration: 1.2)
        }

        chinesePanel.onCommitText = { [weak self] text in
            self?.bridge.sendCommitText(text)
        }

        chinesePanel.onSpecialKey = { [weak self] key in
            guard let self else { return }
            let usage: UInt8
            switch key {
            case .enter:         usage = 0x28
            case .backspace:     usage = 0x2A
            case .forwardDelete: usage = 0x4C
            case .tab:           usage = 0x2B
            case .left:          usage = 0x50
            case .right:         usage = 0x4F
            case .up:            usage = 0x52
            case .down:          usage = 0x51
            }
            self.bridge.sendHIDKeyTap(usage: usage)
        }

        chinesePanel.onRequestClose = { [weak self] in
            self?.captureEngine.setChineseInputMode(false)
        }

        chinesePanel.onEmergencyRelease = { [weak self] in
            self?.captureEngine.setCapturing(false)
        }

        captureEngine.onToggleRequestedWhileDisconnected = { [weak self] in
            guard let self else { return }
            self.hud.show(
                title: "⏳ 正在连接 INMO Future…",
                subtitle: "连上后再双击右 Option 切入",
                accent: .systemOrange,
                duration: 1.8
            )
            self.bridge.connectAsync()
        }
    }

    private func setupAccessibilityAndTap() {
        let initialResult = captureEngine.startWithDiagnostics()
        AppLog.info("Initial tap check: result=\(initialResult) axTrusted=\(AXIsProcessTrusted()) listenAccess=\(CGPreflightListenEventAccess())")
        applyTapState(initialResult, showActivatedHUD: false)

        if initialResult == .started {
            return
        }

        if case .needsAccessibility = initialResult {
            // Prompt once cleanly on launch if not trusted
            let opts = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary
            _ = AXIsProcessTrustedWithOptions(opts)
        } else if case .tapCreationFailed(let listenAccess) = initialResult, !listenAccess {
            _ = CGRequestListenEventAccess()
        }

        // Poll in .common RunLoop mode so status updates even while the status menu is open
        let timer = Timer(timeInterval: 1.0, repeats: true) { [weak self] timer in
            guard let self else { return }
            let result = self.captureEngine.startWithDiagnostics()
            self.applyTapState(result, showActivatedHUD: true)
            if result == .started {
                AppLog.info("Tap activated via poll! axTrusted=\(AXIsProcessTrusted()) listenAccess=\(CGPreflightListenEventAccess())")
                timer.invalidate()
                self.axPollTimer = nil
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        axPollTimer = timer
    }

    private func applyTapState(_ result: InputCaptureEngine.TapStartResult, showActivatedHUD: Bool) {
        switch result {
        case .started:
            axMenuItem.isHidden = true
            hotkeyMenuItem.title = "热键监听：✅ 已激活（双击右 Option）"
            if showActivatedHUD {
                hud.show(
                    title: "✅ 辅助功能已授权",
                    subtitle: "双击右 Option 全局切换已激活",
                    accent: .systemGreen,
                    duration: 2.2
                )
            }
        case .needsAccessibility:
            axMenuItem.isHidden = false
            axMenuItem.title = "⚠️ 授予辅助功能权限（启用双击右 Option）"
            hotkeyMenuItem.title = "热键监听：⏳ 等待辅助功能权限…"
        case .tapCreationFailed(let listenAccess):
            axMenuItem.isHidden = false
            axMenuItem.title = listenAccess
                ? "⚠️ 全局事件监听创建失败（点此重新授权）"
                : "⚠️ 还需开启「输入监控」权限（点此打开设置）"
            hotkeyMenuItem.title = listenAccess
                ? "热键监听：❌ CGEventTap 创建失败"
                : "热键监听：⏳ 等待输入监控权限…"
        }
        updateStatusIcon()
    }

    private func updateStatusIcon() {
        guard let button = statusItem?.button else { return }
        let symbolName: String
        let tooltip: String
        if captureEngine.isCapturing {
            symbolName = "eyeglasses"
            button.title = " AR"
            tooltip = "ds-workspace：当前正在控制 INMO Future（双击右 Option 切回 Mac）"
        } else if !captureEngine.isTapActive {
            symbolName = "eyeglasses"
            button.title = bridge.isConnected ? " ?" : " !"
            tooltip = "ds-workspace：等待辅助功能权限以激活双击右 Option"
        } else if bridge.isConnected {
            symbolName = "eyeglasses"
            button.title = ""
            tooltip = "ds-workspace：已连接 INMO Future（双击右 Option 切入控制）"
        } else {
            symbolName = "eyeglasses"
            button.title = " !"
            tooltip = "ds-workspace：未连接眼镜"
        }

        if let img = NSImage(systemSymbolName: symbolName, accessibilityDescription: "ds-workspace") {
            img.isTemplate = true
            button.image = img
        }
        button.toolTip = tooltip
        button.appearsDisabled = !bridge.isConnected && !captureEngine.isCapturing
    }

    // MARK: - Actions

    @objc private func requestAccessibility() {
        let result = captureEngine.startWithDiagnostics()
        AppLog.info("Manual permission request: result=\(result) axTrusted=\(AXIsProcessTrusted()) listenAccess=\(CGPreflightListenEventAccess())")
        applyTapState(result, showActivatedHUD: true)
        if result == .started {
            return
        }
        if case .tapCreationFailed(let listenAccess) = result, !listenAccess {
            _ = CGRequestListenEventAccess()
            if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ListenEvent") {
                NSWorkspace.shared.open(url)
            }
            return
        }
        let opts = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary
        _ = AXIsProcessTrustedWithOptions(opts)
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility") {
            NSWorkspace.shared.open(url)
        }
    }

    @objc private func onToggleCapture() {
        if !captureEngine.isTapActive && !captureEngine.startIfTrusted() {
            requestAccessibility()
            return
        }
        captureEngine.toggleCapture()
    }

    @objc private func onReconnect() {
        bridge.connectAsync { [weak self] ok, msg in
            guard let self else { return }
            if !ok {
                self.hud.show(title: "⚠️ 连接失败", subtitle: msg, accent: .systemOrange, duration: 2.5)
            }
        }
    }

    @objc private func onOpenMirror() {
        bridge.launchDswBackground(["mirror", "--bg", "--no-control"]) { [weak self] ok, msg in
            if !ok {
                self?.hud.show(title: "镜像启动失败", subtitle: msg, accent: .systemOrange, duration: 2.0)
            }
        }
    }

    @objc private func onOpenUnityWindow() {
        bridge.launchDswBackground(["window", "--bg"]) { [weak self] ok, msg in
            if !ok {
                self?.hud.show(title: "未找到活跃 2D 浮窗", subtitle: msg, accent: .systemOrange, duration: 2.0)
            }
        }
    }

    @objc private func onSendHome() {
        bridge.sendConsumerTap(usage: 0x0223) // HID Consumer: AC Home
    }

    @objc private func onSendBack() {
        bridge.sendConsumerTap(usage: 0x0224) // HID Consumer: AC Back
    }

    @objc private func onWakeGlasses() {
        bridge.wakeGlasses()
    }

    @objc private func onScreenshot() {
        bridge.launchDswBackground(["shot"]) { [weak self] ok, msg in
            self?.hud.show(
                title: ok ? "📸 截屏已保存" : "截屏失败",
                subtitle: msg,
                accent: ok ? .systemGreen : .systemOrange,
                duration: 2.0
            )
        }
    }

    @objc private func onOpenKeyboardSettings() {
        bridge.openKeyboardSettings()
    }

    @objc private func onSelectSensitivity(_ sender: NSMenuItem) {
        guard let val = sender.representedObject as? Double else { return }
        captureEngine.mouseSensitivity = val
        for (v, item) in sensitivityItems {
            item.state = (v == val) ? .on : .off
        }
    }

    @objc private func onToggleChineseInput() {
        captureEngine.setChineseInputMode(!captureEngine.isChineseInputMode)
    }

    @objc private func onSelectScrollNativeVD() {
        captureEngine.scrollMode = .nativeVirtualDisplay
        scrollNativeVDItem.state = .on
        scrollHIDWheelItem.state = .off
        scrollTouchDragItem.state = .off
    }

    @objc private func onSelectScrollTouchDrag() {
        captureEngine.scrollMode = .touchDrag
        scrollNativeVDItem.state = .off
        scrollTouchDragItem.state = .on
        scrollHIDWheelItem.state = .off
    }

    @objc private func onSelectScrollHIDWheel() {
        captureEngine.scrollMode = .hidWheel
        scrollNativeVDItem.state = .off
        scrollTouchDragItem.state = .off
        scrollHIDWheelItem.state = .on
    }

    @objc private func onToggleCmdCtrl() {
        captureEngine.mapCommandToControl.toggle()
        cmdCtrlMenuItem.state = captureEngine.mapCommandToControl ? .on : .off
    }

    @objc private func onToggleNaturalScroll() {
        captureEngine.naturalScroll.toggle()
        naturalScrollMenuItem.state = captureEngine.naturalScroll ? .on : .off
    }

    @objc private func onToggleSound() {
        soundFeedbackEnabled.toggle()
        soundMenuItem.state = soundFeedbackEnabled ? .on : .off
    }

    @objc private func onQuit() {
        NSApp.terminate(nil)
    }
}
