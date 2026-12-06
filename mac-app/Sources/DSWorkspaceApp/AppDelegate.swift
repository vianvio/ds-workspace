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

final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate {
    private var statusItem: NSStatusItem!
    private let bridge = AgentBridge()
    private lazy var captureEngine = InputCaptureEngine(bridge: bridge)
    private let spatialController = SpatialWorkspaceController()
    private let hud = HUDOverlay()
    private let chinesePanel = ChineseInputPanel()

    private var axPollTimer: Timer?
    private var soundFeedbackEnabled = true

    // Dynamic menu items
    private let statusMenuItem = NSMenuItem(title: "状态：正在初始化…", action: nil, keyEquivalent: "")
    private let spatialStatusMenuItem = NSMenuItem(title: "6DoF 空间：未连接", action: nil, keyEquivalent: "")
    private let hotkeyMenuItem = NSMenuItem(title: "热键监听：正在检测权限…", action: nil, keyEquivalent: "")
    private let focusMenuItem = NSMenuItem(title: "当前焦点：Mac（双击右 Option 切换）", action: nil, keyEquivalent: "")
    private let axMenuItem = NSMenuItem(title: "⚠️ 授予辅助功能权限（启用双击右 Option）", action: #selector(requestAccessibility), keyEquivalent: "")
    private let toggleMenuItem = NSMenuItem(title: "切入眼镜控制（双击右 Option）", action: #selector(onToggleCapture), keyEquivalent: "")
    private let chineseMenuItem = NSMenuItem(title: "中文输入条（眼镜模式按 Cmd+I / Ctrl+Space）", action: #selector(onToggleChineseInput), keyEquivalent: "i")
    private let reconnectMenuItem = NSMenuItem(title: "连接 / 重连眼镜无线 UHID 桥", action: #selector(onReconnect), keyEquivalent: "r")
    private let spatialLaunchMenuItem = NSMenuItem(title: "🧊 启动并连接 6DoF 多屏空间", action: #selector(onLaunchSpatial), keyEquivalent: "6")
    private let spatialHubMenu = NSMenu()
    private var rootMenu: NSMenu?
    private var cachedShareableWindows: [SpatialWorkspaceController.ShareableWindowItem] = []
    private let spatialGazeFollowItem = NSMenuItem(title: "视线自动跟随选中面板", action: #selector(onToggleGazeFollow), keyEquivalent: "")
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
        spatialController.shutdown()
        captureEngine.stop()
        bridge.disconnectAndCleanup(stopRemoteAgent: true)
    }

    // MARK: - Menu Bar Setup

    private func setupStatusItem() {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        updateStatusIcon()

        let menu = NSMenu()
        menu.delegate = self
        rootMenu = menu
        statusMenuItem.isEnabled = false
        spatialStatusMenuItem.isEnabled = false
        hotkeyMenuItem.isEnabled = false
        focusMenuItem.isEnabled = false
        menu.addItem(statusMenuItem)
        menu.addItem(spatialStatusMenuItem)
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

        // Phase 2: Pure Native OpenXR 6DoF Multi-Screen Spatial Hub (Mac Virtual Displays + RustDesk Windows)
        spatialLaunchMenuItem.target = self
        menu.addItem(spatialLaunchMenuItem)

        spatialHubMenu.delegate = self
        rebuildSpatialHubMenu(windows: [])
        let spatialHubParent = NSMenuItem(title: "🖥️ 6DoF 多屏空间工作台（虚拟屏 / RustDesk）", action: nil, keyEquivalent: "")
        spatialHubParent.submenu = spatialHubMenu
        menu.addItem(spatialHubParent)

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
        bridge.onDiagnosticLog = { msg in
            AppLog.info("Bridge: \(msg)")
        }

        bridge.onStateChanged = { [weak self] newState in
            guard let self else { return }
            switch newState {
            case .disconnected(let reason):
                AppLog.info("Bridge disconnected: \(reason)")
                self.statusMenuItem.title = "状态：未连接（\(reason)）"
                self.captureEngine.setCapturing(false)
            case .connecting(let msg):
                self.statusMenuItem.title = "状态：\(msg)"
            case .connected(_, let detail):
                self.statusMenuItem.title = "状态：已连接（\(detail)）"
                AppLog.info("Bridge connected: \(detail), tapActive=\(self.captureEngine.isTapActive)")
                // Automatically attach to glasses-spatial TCP 27300 if DS Workspace 6DoF is running
                self.spatialController.connectOnly(
                    adbSerial: self.bridge.currentSerial,
                    glassesHost: self.bridge.currentGlassesHost
                )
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

        captureEngine.onSpatialHotkey = { [weak self] action in
            guard let self else { return false }
            AppLog.info("Spatial hotkey action=\(action) connected=\(self.spatialController.client.isConnected) panel=\(self.spatialController.activePanelId)")
            guard self.spatialController.client.isConnected else {
                DispatchQueue.main.async {
                    self.spatialController.connectOnly(
                        adbSerial: self.bridge.currentSerial,
                        glassesHost: self.bridge.currentGlassesHost
                    )
                    self.hud.show(
                        title: "⏳ 正在连接 6DoF 空间…",
                        subtitle: "如眼镜端未打开，请点菜单「启动并连接 6DoF 多屏空间」",
                        accent: .systemOrange,
                        duration: 1.6
                    )
                }
                return true
            }
            DispatchQueue.main.async {
                let pid = self.spatialController.activePanelId
                switch action {
                case .recenter:
                    self.spatialController.recenterWorkspace()
                case .focusGazedPanel:
                    self.spatialController.focusMacInputOnCurrentPanel()
                case .pushFarther:
                    self.spatialController.adjustActivePanel(dz: +0.25)
                    self.hud.show(title: "🔭 面板 #\(pid) 推远", subtitle: "+0.25m", accent: .systemCyan, duration: 0.7)
                case .pullCloser:
                    self.spatialController.adjustActivePanel(dz: -0.25)
                    self.hud.show(title: "🔍 面板 #\(pid) 拉近", subtitle: "-0.25m", accent: .systemCyan, duration: 0.7)
                case .scaleUp:
                    self.spatialController.adjustActivePanel(scale: 1.14)
                    self.hud.show(title: "📐 面板 #\(pid) 放大", subtitle: "1.14x", accent: .systemCyan, duration: 0.7)
                case .scaleDown:
                    self.spatialController.adjustActivePanel(scale: 0.88)
                    self.hud.show(title: "📐 面板 #\(pid) 缩小", subtitle: "0.88x", accent: .systemCyan, duration: 0.7)
                case .moveLeft:
                    self.spatialController.adjustActivePanel(dx: -0.22)
                    self.hud.show(title: "⬅️ 面板 #\(pid) 左移", subtitle: "-0.22m", accent: .systemCyan, duration: 0.6)
                case .moveRight:
                    self.spatialController.adjustActivePanel(dx: +0.22)
                    self.hud.show(title: "➡️ 面板 #\(pid) 右移", subtitle: "+0.22m", accent: .systemCyan, duration: 0.6)
                case .moveUp:
                    self.spatialController.adjustActivePanel(dy: +0.16)
                    self.hud.show(title: "⬆️ 面板 #\(pid) 上移", subtitle: "+0.16m", accent: .systemCyan, duration: 0.6)
                case .moveDown:
                    self.spatialController.adjustActivePanel(dy: -0.16)
                    self.hud.show(title: "⬇️ 面板 #\(pid) 下移", subtitle: "-0.16m", accent: .systemCyan, duration: 0.6)
                case .yawLeft:
                    self.spatialController.rotateActivePanel(dYawDeg: +5.0)
                    self.hud.show(title: "↺ 面板 #\(pid) 向左转", subtitle: "偏航 +5°", accent: .systemCyan, duration: 0.6)
                case .yawRight:
                    self.spatialController.rotateActivePanel(dYawDeg: -5.0)
                    self.hud.show(title: "↻ 面板 #\(pid) 向右转", subtitle: "偏航 -5°", accent: .systemCyan, duration: 0.6)
                case .pitchUp:
                    self.spatialController.rotateActivePanel(dPitchDeg: +4.0)
                    self.hud.show(title: "⤴️ 面板 #\(pid) 向上仰", subtitle: "俯仰 +4°", accent: .systemCyan, duration: 0.6)
                case .pitchDown:
                    self.spatialController.rotateActivePanel(dPitchDeg: -4.0)
                    self.hud.show(title: "⤵️ 面板 #\(pid) 向下倾", subtitle: "俯仰 -4°", accent: .systemCyan, duration: 0.6)
                case .rollCCW:
                    self.spatialController.rotateActivePanel(dRollDeg: +2.0)
                    self.hud.show(title: "🔄 面板 #\(pid) 逆时针微倾", subtitle: "横滚 +2°", accent: .systemCyan, duration: 0.6)
                case .rollCW:
                    self.spatialController.rotateActivePanel(dRollDeg: -2.0)
                    self.hud.show(title: "🔄 面板 #\(pid) 顺时针微倾", subtitle: "横滚 -2°", accent: .systemCyan, duration: 0.6)
                case .alignCurvedArc:
                    self.spatialController.alignWorkspace(.curvedArc)
                case .alignFlatWall:
                    self.spatialController.alignWorkspace(.flatWall)
                case .toggleHandGesture:
                    self.spatialController.toggleHandGestureTracking()
                }
            }
            return true
        }

        spatialController.onStateChanged = { [weak self] st in
            guard let self else { return }
            switch st {
            case .disconnected(let reason):
                self.spatialStatusMenuItem.title = "6DoF 空间：未连接（\(reason)）"
                self.spatialLaunchMenuItem.title = "🧊 启动并连接 6DoF 多屏空间"
            case .connecting(let msg):
                self.spatialStatusMenuItem.title = "6DoF 空间：\(msg)"
            case .connected(let endpoint):
                AppLog.info("Spatial 6DoF connected: \(endpoint)")
                self.spatialStatusMenuItem.title = "6DoF 空间：✅ 已连接（\(endpoint)）"
                self.spatialLaunchMenuItem.title = "🧊 断开 6DoF 多屏空间"
                self.hud.show(
                    title: "🧊 6DoF 多屏空间已连通",
                    subtitle: "⌃⌥⌘R 回正 · ⌃⌥⌘F 跳焦 · ⌃⌥⌘Q/E 纵深 · ⌃⌥⌘WASD 移动",
                    accent: .systemCyan,
                    duration: 2.4
                )
            }
            self.rebuildSpatialHubMenu(windows: [])
        }

        spatialController.onTelemetryChanged = { [weak self] pong in
            guard let self else { return }
            let hoverLabel = (pong.hoveredPanel >= 0 && pong.hoveredPanel < 4)
                ? "注视面板 #\(pong.hoveredPanel)"
                : "空间自由视野"
            let dofTag: String
            if pong.renderMode == .openXR6DoF3D {
                dofTag = "Stereo 3D"
            } else {
                dofTag = pong.isExternal6DoFActive ? "Mac 6DoF" : "1080p 办公"
            }
            self.spatialStatusMenuItem.title = String(
                format: "6DoF 空间：✅ %@ [%@] · (%.2f, %.2f, %.2f)m",
                hoverLabel, dofTag, pong.headX, pong.headY, pong.headZ
            )
        }

        spatialController.onPanelsUpdated = { [weak self] in
            self?.rebuildSpatialHubMenu(windows: [])
        }

        spatialController.onToast = { [weak self] msg in
            self?.hud.show(title: "🧊 6DoF 空间", subtitle: msg, accent: .systemCyan, duration: 1.8)
        }

        spatialController.onHandStats = { stats in
            let extra = stats.detail.map { " \($0)" } ?? ""
            AppLog.info(String(
                format: "HandVision frame=#%llu infer=%.2fms hands=%d gesture=%d%@",
                stats.framesProcessed, stats.lastInferenceMs, stats.detectedHands, stats.gesture.rawValue, extra
            ))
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
                DispatchQueue.main.async {
                    self.hud.show(title: "⚠️ 连接失败", subtitle: msg, accent: .systemOrange, duration: 2.5)
                }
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

    // MARK: - 6DoF Spatial Workspace Hub Menu & Actions

    func menuNeedsUpdate(_ menu: NSMenu) {
        if menu === rootMenu {
            spatialController.fetchShareableWindows { [weak self] items in
                guard let self else { return }
                self.cachedShareableWindows = items
                self.rebuildSpatialHubMenu(windows: items)
            }
            return
        }
        guard menu === spatialHubMenu else { return }
        rebuildSpatialHubMenu(windows: cachedShareableWindows)
        spatialController.fetchShareableWindows { [weak self] items in
            guard let self else { return }
            self.cachedShareableWindows = items
            self.rebuildSpatialHubMenu(windows: items)
        }
    }

    private func rebuildSpatialHubMenu(windows: [SpatialWorkspaceController.ShareableWindowItem]) {
        spatialHubMenu.removeAllItems()

        let recenterItem = NSMenuItem(title: "🎯 回正全部 6DoF 空间屏幕 (⌃⌥⌘R)", action: #selector(onSpatialRecenter), keyEquivalent: "")
        recenterItem.target = self
        spatialHubMenu.addItem(recenterItem)

        let focusItem = NSMenuItem(title: "⚡ Mac 焦点跳至当前注视屏 (⌃⌥⌘F)", action: #selector(onSpatialFocusGazed), keyEquivalent: "")
        focusItem.target = self
        spatialHubMenu.addItem(focusItem)

        let quickDual = NSMenuItem(title: "🚀 一键开启双 Mac 虚拟扩展屏 (Panel 0 + 2)", action: #selector(onSpatialQuickDual), keyEquivalent: "")
        quickDual.target = self
        spatialHubMenu.addItem(quickDual)

        // One-click multi-panel alignment controls
        let alignArc = NSMenuItem(
            title: "\(spatialController.layoutMode == .curvedArc ? "● " : "○ ")🎯 一键对齐：弧形环绕（等高齐平 · ⌃⌥⌘0）",
            action: #selector(onSpatialAlignCurvedArc),
            keyEquivalent: ""
        )
        alignArc.target = self
        spatialHubMenu.addItem(alignArc)

        let alignFlat = NSMenuItem(
            title: "\(spatialController.layoutMode == .flatWall ? "● " : "○ ")📏 一键对齐：纯平面一字墙（完全平行 · ⌃⌥⌘\\）",
            action: #selector(onSpatialAlignFlatWall),
            keyEquivalent: ""
        )
        alignFlat.target = self
        spatialHubMenu.addItem(alignFlat)

        spatialHubMenu.addItem(NSMenuItem.separator())

        // Display clarity: Office Single-Pass 1080p (default) + Preserved Stereo 3D + Retina presets
        let renderMenu = NSMenu()
        let fullHdItem = NSMenuItem(
            title: "🖥️ 多窗口超清办公模式（单通 1080p 0 中缝 · 90Hz · Mac 6DoF + 常开手势 · 推荐）",
            action: #selector(onSelectRenderModeFullHD),
            keyEquivalent: ""
        )
        fullHdItem.target = self
        fullHdItem.state = (spatialController.renderMode == .fullHD1080p) ? .on : .off
        renderMenu.addItem(fullHdItem)

        let stereoItem = NSMenuItem(
            title: "🧊 双目立体 3D 模式（保留 Stereo 3D · 960×1080×2 · 硬件 6DoF）",
            action: #selector(onSelectRenderModeOpenXR6DoF),
            keyEquivalent: ""
        )
        stereoItem.target = self
        stereoItem.state = (spatialController.renderMode == .openXR6DoF3D) ? .on : .off
        renderMenu.addItem(stereoItem)

        renderMenu.addItem(NSMenuItem.separator())
        for preset in SpatialWorkspaceController.VirtualDisplayPreset.allCases {
            let pItem = NSMenuItem(
                title: "虚拟屏清晰度：\(preset.menuTitle)",
                action: #selector(onSelectVirtualDisplayPreset(_:)),
                keyEquivalent: ""
            )
            pItem.target = self
            pItem.representedObject = preset.rawValue
            pItem.state = (spatialController.virtualDisplayPreset == preset) ? .on : .off
            renderMenu.addItem(pItem)
        }
        let renderParent = NSMenuItem(
            title: "✨ 清晰度与渲染模式（\(spatialController.renderMode == .fullHD1080p ? "1080p 办公" : "Stereo 3D") · \(spatialController.virtualDisplayPreset.shortBadge)）",
            action: nil,
            keyEquivalent: ""
        )
        renderParent.submenu = renderMenu
        spatialHubMenu.addItem(renderParent)

        // Mac -> Glasses stereo system audio streaming controls
        let audioStreamItem = NSMenuItem(
            title: "🔊 Mac 系统音频同步到眼镜（48kHz 立体声）",
            action: #selector(onToggleSpatialAudio),
            keyEquivalent: ""
        )
        audioStreamItem.target = self
        audioStreamItem.state = spatialController.audioStreamingEnabled ? .on : .off
        spatialHubMenu.addItem(audioStreamItem)

        let muteMacItem = NSMenuItem(
            title: "🔇 串流音频时静音 Mac 本机扬声器",
            action: #selector(onToggleMuteMacSpeakers),
            keyEquivalent: ""
        )
        muteMacItem.target = self
        muteMacItem.state = spatialController.muteMacOnAudioStream ? .on : .off
        muteMacItem.isEnabled = spatialController.audioStreamingEnabled
        spatialHubMenu.addItem(muteMacItem)

        // Quest 3 Always-On Hand Interaction & Mac VIO Camera Controls
        let handStateLabel = !spatialController.handGestureEnabled
            ? "已关闭（仅 3DoF 极省电）"
            : (spatialController.handInteractionLocked ? "🔒 锁定防误触（单掌 0.85s 解锁）" : "🖐️ 编辑就绪（底条抓着走 · 四角缩放）")
        let handItem = NSMenuItem(
            title: "手势交互：\(handStateLabel) (⌃⌥⌘H)",
            action: #selector(onToggleHandGesture),
            keyEquivalent: ""
        )
        handItem.target = self
        handItem.state = (spatialController.handGestureEnabled && !spatialController.handInteractionLocked) ? .on : .off
        spatialHubMenu.addItem(handItem)

        let camMasterItem = NSMenuItem(
            title: "📷 眼镜视觉追踪流（Mac 6DoF 定位 + 常开手势 · 30fps）",
            action: #selector(onToggleCameraVisionMaster),
            keyEquivalent: ""
        )
        camMasterItem.target = self
        camMasterItem.state = spatialController.handGestureEnabled ? .on : .off
        spatialHubMenu.addItem(camMasterItem)

        let arSkelItem = NSMenuItem(
            title: "🦴 眼镜端显示 21 点手势骨架图（校准/防误判调试）",
            action: #selector(onToggleARSkeleton),
            keyEquivalent: ""
        )
        arSkelItem.target = self
        arSkelItem.state = spatialController.showARSkeleton ? .on : .off
        spatialHubMenu.addItem(arSkelItem)

        let debugWinItem = NSMenuItem(
            title: "🔬 打开 Mac 端骨架 + 6DoF 追踪实时调试窗口",
            action: #selector(onToggleHandDebugWindow),
            keyEquivalent: ""
        )
        debugWinItem.target = self
        debugWinItem.state = spatialController.isDebugWindowVisible ? .on : .off
        spatialHubMenu.addItem(debugWinItem)

        spatialHubMenu.addItem(NSMenuItem.separator())

        // Per-panel source assignment submenus (Panel 0..3)
        let vdBadge = spatialController.virtualDisplayPreset.shortBadge
        for panelIdx in 0..<4 {
            let src = spatialController.panelSources[panelIdx]
            let isSelected = (spatialController.activePanelId == UInt8(panelIdx))
            let title = "\(isSelected ? "● " : "○ ")\(SpatialWorkspaceController.panelNames[panelIdx])：\(src.shortLabel)"
            let panelItem = NSMenuItem(title: title, action: nil, keyEquivalent: "")
            let sub = NSMenu()

            let vd1 = NSMenuItem(title: "➕ 投射 Mac 虚拟扩展屏 #1 (\(vdBadge))", action: #selector(onAssignVirtualDisplay(_:)), keyEquivalent: "")
            vd1.target = self
            vd1.representedObject = [panelIdx, 0]
            sub.addItem(vd1)

            let vd2 = NSMenuItem(title: "➕ 投射 Mac 虚拟扩展屏 #2 (\(vdBadge))", action: #selector(onAssignVirtualDisplay(_:)), keyEquivalent: "")
            vd2.target = self
            vd2.representedObject = [panelIdx, 1]
            sub.addItem(vd2)

            let mainDisp = NSMenuItem(title: "💻 投射 Mac 主屏镜像", action: #selector(onAssignMainDisplay(_:)), keyEquivalent: "")
            mainDisp.target = self
            mainDisp.representedObject = panelIdx
            sub.addItem(mainDisp)

            sub.addItem(NSMenuItem.separator())

            if windows.isEmpty {
                let loading = NSMenuItem(title: "（正在扫描 RustDesk / 桌面窗口…）", action: nil, keyEquivalent: "")
                loading.isEnabled = false
                sub.addItem(loading)
            } else {
                for win in windows.prefix(18) {
                    let badge = win.isRemoteDesktop ? "🖥️ [远程桌面] " : "🪟 "
                    let rawLabel = win.title.isEmpty ? win.appName : "\(win.appName) — \(win.title)"
                    let short = rawLabel.count > 44 ? String(rawLabel.prefix(44)) + "…" : rawLabel
                    let wItem = NSMenuItem(title: badge + short, action: #selector(onAssignWindow(_:)), keyEquivalent: "")
                    wItem.target = self
                    wItem.representedObject = [panelIdx, Int(win.windowID)]
                    sub.addItem(wItem)
                }
            }

            sub.addItem(NSMenuItem.separator())
            let selItem = NSMenuItem(title: "选中此面板用于位置/缩放调节", action: #selector(onSelectSpatialPanel(_:)), keyEquivalent: "")
            selItem.target = self
            selItem.representedObject = panelIdx
            sub.addItem(selItem)

            let clearItem = NSMenuItem(title: "停止串流并恢复 6DoF 待机框", action: #selector(onClearSpatialPanel(_:)), keyEquivalent: "")
            clearItem.target = self
            clearItem.representedObject = panelIdx
            sub.addItem(clearItem)

            panelItem.submenu = sub
            spatialHubMenu.addItem(panelItem)
        }

        spatialHubMenu.addItem(NSMenuItem.separator())

        // Spatial placement / rotation / Z-depth / continuous scaling controls
        let adjustMenu = NSMenu()
        let adjustActions: [(String, Selector)] = [
            ("推远 Z 纵深 +0.25m (⌃⌥⌘[ 或 ⌃⌥⌘Q)", #selector(onSpatialPushFarther)),
            ("拉近 Z 纵深 -0.25m (⌃⌥⌘] 或 ⌃⌥⌘E)", #selector(onSpatialPullCloser)),
            ("无级放大 1.15x (⌃⌥⌘=)", #selector(onSpatialScaleUp)),
            ("无级缩小 0.87x (⌃⌥⌘-)", #selector(onSpatialScaleDown)),
            ("向左移动 (⌃⌥⌘← 或 ⌃⌥⌘A)", #selector(onSpatialMoveLeft)),
            ("向右移动 (⌃⌥⌘→ 或 ⌃⌥⌘D)", #selector(onSpatialMoveRight)),
            ("向上移动 (⌃⌥⌘↑ 或 ⌃⌥⌘W)", #selector(onSpatialMoveUp)),
            ("向下移动 (⌃⌥⌘↓ 或 ⌃⌥⌘S)", #selector(onSpatialMoveDown)),
        ]
        for (label, sel) in adjustActions {
            let item = NSMenuItem(title: label, action: sel, keyEquivalent: "")
            item.target = self
            adjustMenu.addItem(item)
        }
        adjustMenu.addItem(NSMenuItem.separator())
        let rotateActions: [(String, Selector)] = [
            ("↺ 向左转动角度 +5° (⌃⌥⌘J 或 ⌃⌥⌘,)", #selector(onSpatialYawLeft)),
            ("↻ 向右转动角度 -5° (⌃⌥⌘L 或 ⌃⌥⌘.)", #selector(onSpatialYawRight)),
            ("⤴️ 向上仰角 +4° (⌃⌥⌘I)", #selector(onSpatialPitchUp)),
            ("⤵️ 向下倾角 -4° (⌃⌥⌘K)", #selector(onSpatialPitchDown)),
            ("🔄 逆时针微调水平倾角 +2° (⌃⌥⌘U)", #selector(onSpatialRollCCW)),
            ("🔄 顺时针微调水平倾角 -2° (⌃⌥⌘O)", #selector(onSpatialRollCW)),
            ("⚖️ 重置当前屏角度归零（水平正对）", #selector(onSpatialResetAngle)),
        ]
        for (label, sel) in rotateActions {
            let item = NSMenuItem(title: label, action: sel, keyEquivalent: "")
            item.target = self
            adjustMenu.addItem(item)
        }
        let adjustParent = NSMenuItem(title: "📐 调节当前面板位置 / 角度 / 缩放", action: nil, keyEquivalent: "")
        adjustParent.submenu = adjustMenu
        spatialHubMenu.addItem(adjustParent)

        spatialGazeFollowItem.target = self
        spatialGazeFollowItem.state = spatialController.gazeFollowSelection ? .on : .off
        spatialHubMenu.addItem(spatialGazeFollowItem)

        let removeVD = NSMenuItem(title: "移除所有 Mac 虚拟扩展屏", action: #selector(onDestroyVirtualDisplays), keyEquivalent: "")
        removeVD.target = self
        spatialHubMenu.addItem(removeVD)
    }

    @objc private func onLaunchSpatial() {
        if spatialController.client.isConnected {
            spatialController.disconnect()
            return
        }
        if let serial = bridge.currentSerial, !serial.isEmpty {
            spatialController.launchAndConnect(
                adbSerial: serial,
                glassesHost: bridge.currentGlassesHost
            )
            return
        }
        // Bridge is disconnected (e.g., after glasses slept overnight): auto-reconnect bridge first, then launch 6DoF.
        hud.show(title: "⏳ 正在连接眼镜并启动 6DoF 空间…", subtitle: nil, accent: .systemCyan, duration: 2.0)
        bridge.connectAsync { [weak self] ok, msg in
            guard let self else { return }
            DispatchQueue.main.async {
                if ok {
                    self.spatialController.launchAndConnect(
                        adbSerial: self.bridge.currentSerial,
                        glassesHost: self.bridge.currentGlassesHost
                    )
                } else {
                    self.hud.show(title: "⚠️ 6DoF 启动失败", subtitle: msg, accent: .systemOrange, duration: 2.5)
                }
            }
        }
    }

    @objc private func onSpatialRecenter() {
        spatialController.recenterWorkspace()
    }

    @objc private func onSpatialFocusGazed() {
        spatialController.focusMacInputOnCurrentPanel()
    }

    @objc private func onSpatialQuickDual() {
        spatialController.assignVirtualDisplay(to: 0, virtualSlot: 0)
        spatialController.assignVirtualDisplay(to: 2, virtualSlot: 1)
    }

    @objc private func onAssignVirtualDisplay(_ sender: NSMenuItem) {
        guard let pair = sender.representedObject as? [Int], pair.count == 2 else { return }
        spatialController.assignVirtualDisplay(to: UInt8(pair[0]), virtualSlot: pair[1])
    }

    @objc private func onAssignMainDisplay(_ sender: NSMenuItem) {
        guard let pid = sender.representedObject as? Int else { return }
        spatialController.assignMainDisplay(to: UInt8(pid))
    }

    @objc private func onAssignWindow(_ sender: NSMenuItem) {
        guard let pair = sender.representedObject as? [Int], pair.count == 2 else { return }
        spatialController.assignWindow(to: UInt8(pair[0]), windowID: CGWindowID(pair[1]))
    }

    @objc private func onSelectSpatialPanel(_ sender: NSMenuItem) {
        guard let pid = sender.representedObject as? Int else { return }
        spatialController.selectPanel(UInt8(pid))
    }

    @objc private func onClearSpatialPanel(_ sender: NSMenuItem) {
        guard let pid = sender.representedObject as? Int else { return }
        spatialController.clearPanel(UInt8(pid))
    }

    @objc private func onSpatialPushFarther() { spatialController.adjustActivePanel(dz: +0.25) }
    @objc private func onSpatialPullCloser()  { spatialController.adjustActivePanel(dz: -0.25) }
    @objc private func onSpatialScaleUp()     { spatialController.adjustActivePanel(scale: 1.15) }
    @objc private func onSpatialScaleDown()   { spatialController.adjustActivePanel(scale: 0.87) }
    @objc private func onSpatialMoveLeft()    { spatialController.adjustActivePanel(dx: -0.20) }
    @objc private func onSpatialMoveRight()   { spatialController.adjustActivePanel(dx: +0.20) }
    @objc private func onSpatialMoveUp()      { spatialController.adjustActivePanel(dy: +0.14) }
    @objc private func onSpatialMoveDown()    { spatialController.adjustActivePanel(dy: -0.14) }
    @objc private func onSpatialYawLeft()     { spatialController.rotateActivePanel(dYawDeg: +5.0) }
    @objc private func onSpatialYawRight()    { spatialController.rotateActivePanel(dYawDeg: -5.0) }
    @objc private func onSpatialPitchUp()     { spatialController.rotateActivePanel(dPitchDeg: +4.0) }
    @objc private func onSpatialPitchDown()   { spatialController.rotateActivePanel(dPitchDeg: -4.0) }
    @objc private func onSpatialRollCCW()     { spatialController.rotateActivePanel(dRollDeg: +2.0) }
    @objc private func onSpatialRollCW()      { spatialController.rotateActivePanel(dRollDeg: -2.0) }
    @objc private func onSpatialResetAngle()  { spatialController.rotateActivePanel(resetToAligned: true) }
    @objc private func onSpatialAlignCurvedArc() { spatialController.alignWorkspace(.curvedArc) }
    @objc private func onSpatialAlignFlatWall()  { spatialController.alignWorkspace(.flatWall) }
    @objc private func onSelectRenderModeFullHD()     { spatialController.setRenderMode(.fullHD1080p) }
    @objc private func onSelectRenderModeOpenXR6DoF() { spatialController.setRenderMode(.openXR6DoF3D) }
    @objc private func onToggleSpatialAudio()         { spatialController.toggleAudioStreaming() }
    @objc private func onToggleMuteMacSpeakers()      { spatialController.toggleMuteMacOnAudioStream() }
    @objc private func onToggleHandGesture()          { spatialController.toggleHandGestureTracking() }
    @objc private func onToggleCameraVisionMaster()   { spatialController.toggleCameraVisionMasterSwitch() }
    @objc private func onToggleARSkeleton()           { spatialController.toggleARSkeletonOverlay() }
    @objc private func onToggleHandDebugWindow()      { spatialController.toggleHandDebugPreviewWindow() }

    @objc private func onSelectVirtualDisplayPreset(_ sender: NSMenuItem) {
        guard let raw = sender.representedObject as? String,
              let preset = SpatialWorkspaceController.VirtualDisplayPreset(rawValue: raw) else { return }
        spatialController.setVirtualDisplayPreset(preset)
    }

    @objc private func onToggleGazeFollow() {
        spatialController.gazeFollowSelection.toggle()
        spatialGazeFollowItem.state = spatialController.gazeFollowSelection ? .on : .off
    }

    @objc private func onDestroyVirtualDisplays() {
        spatialController.destroyAllVirtualDisplays()
    }
}
