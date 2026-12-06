import AppKit
import CoreGraphics
import DSWorkspaceCore
import DSWorkspaceVirtualDisplay
import Foundation
import ScreenCaptureKit

/// Coordinates Mac Virtual Displays (`CGVirtualDisplay`), `ScreenCaptureKit` capture
/// (displays + individual RustDesk / macOS windows), `VideoToolbox` H.264 streaming,
/// and 6DoF panel positioning / Z-depth / scaling over Direct LAN TCP `27300`.
final class SpatialWorkspaceController {
    enum PanelSource: Equatable {
        case standby
        case virtualDisplay(index: Int, displayID: CGDirectDisplayID, name: String)
        case window(windowID: CGWindowID, title: String, appName: String, ownerPID: pid_t)
        case mainDisplay(displayID: CGDirectDisplayID)

        var shortLabel: String {
            switch self {
            case .standby:
                return "待机（6DoF 虚框）"
            case .virtualDisplay(_, _, let name):
                return "Mac 虚拟扩展屏 · \(name)"
            case .window(_, let title, let appName, _):
                let trimmed = title.isEmpty ? appName : "\(appName) — \(title)"
                return trimmed.count > 34 ? String(trimmed.prefix(34)) + "…" : trimmed
            case .mainDisplay:
                return "Mac 主屏镜像"
            }
        }
    }

    struct ShareableWindowItem {
        let windowID: CGWindowID
        let title: String
        let appName: String
        let bundleID: String
        let ownerPID: pid_t
        let frame: CGRect
        let isRemoteDesktop: Bool
    }

    enum VirtualDisplayPreset: String, CaseIterable, Equatable {
        case hidpi1440   // 1440x810 @ 2x Retina (2880x1620 backing -> supersampled 1920x1080 capture!)
        case hidpi1600   // 1600x900 @ 2x Retina (3200x1800 backing -> supersampled 1920x1080 capture!)
        case native1080p // 1920x1080 @ 1x native

        var logicalSize: (Int, Int) {
            switch self {
            case .hidpi1440:   return (1440, 810)
            case .hidpi1600:   return (1600, 900)
            case .native1080p: return (1920, 1080)
            }
        }

        var isHiDPI: Bool {
            self != .native1080p
        }

        var menuTitle: String {
            switch self {
            case .hidpi1440:   return "1440×810 HiDPI（2× 视网膜超清大字 · 推荐）"
            case .hidpi1600:   return "1600×900 HiDPI（2× 视网膜高信息量）"
            case .native1080p: return "1920×1080 原生 1×（最大桌面空间）"
            }
        }

        var shortBadge: String {
            switch self {
            case .hidpi1440:   return "1440×810 Retina"
            case .hidpi1600:   return "1600×900 Retina"
            case .native1080p: return "1920×1080"
            }
        }
    }

    static let panelNames = ["主屏 (Panel 0 · 中)", "左屏 (Panel 1 · 左)", "右屏 (Panel 2 · 右)", "扩展屏 (Panel 3)"]

    let client = SpatialStreamClient()

    var onStateChanged: ((SpatialStreamClient.State) -> Void)?
    var onTelemetryChanged: ((SpatialProtocol.PongTelemetry) -> Void)?
    var onPanelsUpdated: (() -> Void)?
    var onToast: ((String) -> Void)?
    var onHandStats: ((HandGestureEngine.Stats) -> Void)?

    private(set) var panelSources: [PanelSource] = [.standby, .standby, .standby, .standby]
    private var pipelines: [UInt8: SpatialCapturePipeline] = [:]
    private var virtualDisplays: [Int: DSWVirtualDisplayHandle] = [:]
    private let audioCapture = SpatialAudioCapture()
    private let handEngine = HandGestureEngine()
    private(set) var audioStreamingEnabled: Bool = true
    private(set) var muteMacOnAudioStream: Bool = false
    /// In Mode 0 (Native 1080p Office), camera streaming stays ON by default to drive BOTH
    /// Mac-offloaded 6DoF VIO and always-on Quest 3 hand gestures concurrently!
    private(set) var handGestureEnabled: Bool = true
    private(set) var handInteractionLocked: Bool = false
    private(set) var showARSkeleton: Bool = true
    private let debugWindow = HandSkeletonDebugWindow()
    private(set) var lastTelemetry: SpatialProtocol.PongTelemetry?
    private(set) var activePanelId: UInt8 = 0
    private(set) var virtualDisplayPreset: VirtualDisplayPreset = .hidpi1440
    private(set) var renderMode: SpatialProtocol.RenderMode = .fullHD1080p
    private(set) var layoutMode: SpatialProtocol.WorkspaceLayoutMode = .curvedArc
    var gazeFollowSelection: Bool = true

    private var pointerSyncTimer: Timer?
    private var lastGazeHoveredPanel: Int32 = -1
    private let targetPanelLock = NSLock()
    private var cachedTargetPanel: UInt8 = 0

    init() {
        audioCapture.onAudioConfig = { [weak self] sr, ch, bits in
            self?.client.sendAudioConfig(sampleRate: sr, channels: ch, bitsPerSample: bits)
        }
        audioCapture.onAudioData = { [weak self] pcm in
            self?.client.sendAudioData(pcm)
        }
        audioCapture.onError = { [weak self] msg in
            self?.onToast?(msg)
        }

        handEngine.preferredPanelProvider = { [weak self] in
            guard let self else { return 0 }
            self.targetPanelLock.lock()
            let pid = self.cachedTargetPanel
            self.targetPanelLock.unlock()
            return pid
        }
        handEngine.onAction = { [weak self] action in
            guard let self else { return }
            switch action {
            case let .transform(panelId, dx, dy, dz, scale):
                self.client.sendPanelTransform(panelId: panelId, dx: dx, dy: dy, dz: dz, scale: scale)
            case let .carryBegin(panelId):
                self.client.sendPanelCarry(panelId: panelId, phase: .begin)
            case let .carryUpdate(panelId, dx, dy, dz):
                self.client.sendPanelCarry(panelId: panelId, phase: .update, dxRight: dx, dyUp: dy, dzDepth: dz)
            case let .carryEnd(panelId):
                self.client.sendPanelCarry(panelId: panelId, phase: .end)
            case let .interactionLockChanged(locked):
                DispatchQueue.main.async { [weak self] in
                    guard let self else { return }
                    self.handInteractionLocked = locked
                    self.onPanelsUpdated?()
                    self.onToast?(locked
                        ? "🔒 手势已切至锁定浏览模式（防误触 · 单掌稳停 0.85s 解锁）"
                        : "🖐️ 手势已解锁：抓窗口正下方可随身走 · 抓四角/边框可缩放")
                }
            case .recenter:
                self.client.sendRecenter()
                DispatchQueue.main.async { [weak self] in
                    self?.onToast?("🙌 双掌稳停：空间工作台已召唤归中到你面前")
                }
            }
        }
        handEngine.onOverlay = { [weak self] ov in
            self?.client.sendHandOverlay(ov)
        }
        handEngine.onSkeleton = { [weak self] skel in
            self?.client.sendHandSkeleton(skel)
        }
        handEngine.onDebugFrame = { [weak self] snap in
            self?.debugWindow.update(snapshot: snap)
        }
        debugWindow.onVisibilityChanged = { [weak self] visible in
            self?.handEngine.setDebugPreviewActive(visible)
            self?.onPanelsUpdated?()
        }
        handEngine.setShowARSkeleton(showARSkeleton)
        handEngine.onHeadPose = { [weak self] pose in
            self?.client.sendExternalHeadPos(
                x: pose.position.x,
                y: pose.position.y,
                z: pose.position.z,
                confidence: pose.confidence,
                valid: pose.confidence > 0.05,
                resetOrigin: pose.resetOrigin
            )
        }
        handEngine.onStats = { [weak self] stats in
            self?.onHandStats?(stats)
        }

        client.onHandCameraFrame = { [weak self] frame in
            self?.handEngine.enqueueCameraFrame(frame)
        }

        client.onStateChanged = { [weak self] st in
            guard let self else { return }
            self.onStateChanged?(st)
            if case .connected = st {
                // Force fresh IDR keyframes & resend panel state for all active streams
                self.resyncActiveStreams()
                self.startPointerSync()
                if self.audioStreamingEnabled {
                    self.audioCapture.start(muteMacSpeakers: self.muteMacOnAudioStream)
                }
                self.syncVisionPipelineWithRenderMode()
            } else if case .disconnected = st {
                self.stopPointerSync()
                self.audioCapture.stop()
                self.handEngine.setEnabled(false)
            }
        }
        client.onTelemetry = { [weak self] pong in
            guard let self else { return }
            let modeChanged = (self.lastTelemetry == nil) || (self.renderMode != pong.renderMode)
            self.lastTelemetry = pong
            self.renderMode = pong.renderMode
            self.layoutMode = pong.isFlatWallLayout ? .flatWall : .curvedArc
            if modeChanged {
                self.syncVisionPipelineWithRenderMode()
                self.onPanelsUpdated?()
            }
            if self.gazeFollowSelection && pong.hoveredPanel >= 0 && pong.hoveredPanel < 4 {
                self.activePanelId = UInt8(pong.hoveredPanel)
            }
            self.lastGazeHoveredPanel = pong.hoveredPanel
            let target = self.targetPanelForManipulation()
            self.targetPanelLock.lock()
            self.cachedTargetPanel = target
            self.targetPanelLock.unlock()
            self.onTelemetryChanged?(pong)
        }
    }

    deinit {
        shutdown()
    }

    func shutdown() {
        stopPointerSync()
        audioCapture.stop()
        handEngine.setEnabled(false)
        if client.isConnected {
            client.sendSetHandTracking(enabled: false)
        }
        for (_, p) in pipelines { p.stop() }
        pipelines.removeAll()
        for (_, vd) in virtualDisplays { vd.invalidate() }
        virtualDisplays.removeAll()
        client.disconnect()
    }

    // MARK: - Glasses 6DoF App Launch & Connection

    func launchAndConnect(adbSerial: String?, glassesHost: String?) {
        if let serial = adbSerial, !serial.isEmpty, let adb = AgentBridge.findBinary(["adb"]) {
            DispatchQueue.global(qos: .userInitiated).async { [weak self] in
                let wake = Process()
                wake.executableURL = URL(fileURLWithPath: adb)
                wake.arguments = ["-s", serial, "shell", "input", "keyevent", "KEYCODE_WAKEUP"]
                wake.standardOutput = Pipe()
                wake.standardError = Pipe()
                try? wake.run()
                wake.waitUntilExit()

                let p = Process()
                p.executableURL = URL(fileURLWithPath: adb)
                p.arguments = ["-s", serial, "shell", "am", "start", "-n", "dev.dsworkspace.spatial/.SpatialActivity"]
                p.standardOutput = Pipe()
                p.standardError = Pipe()
                try? p.run()
                p.waitUntilExit()
                Thread.sleep(forTimeInterval: 1.4)
                self?.client.connect(glassesHost: glassesHost, adbSerial: adbSerial)
            }
        } else {
            client.connect(glassesHost: glassesHost, adbSerial: adbSerial)
        }
    }

    func connectOnly(adbSerial: String?, glassesHost: String?) {
        client.connect(glassesHost: glassesHost, adbSerial: adbSerial)
    }

    func disconnect() {
        client.disconnect()
    }

    // MARK: - Virtual Display & Window Assignment

    /// Creates (if needed) a real headless macOS Virtual Display using `virtualDisplayPreset`
    /// (default: 1440x810 @ 2x Retina HiDPI captured at supersampled 1920x1080 @ 60Hz, 18Mbps)
    /// and starts live hardware H.264 streaming onto the chosen spatial panel.
    func assignVirtualDisplay(to panelId: UInt8, virtualSlot: Int) {
        guard panelId < 4 else { return }
        let name = "DS Spatial #\(virtualSlot + 1)"
        let (logicalW, logicalH) = virtualDisplayPreset.logicalSize
        let wantHiDPI = virtualDisplayPreset.isHiDPI

        var handle = virtualDisplays[virtualSlot]
        if let existing = handle,
           (Int(existing.width) != logicalW || Int(existing.height) != logicalH || existing.hiDPI != wantHiDPI) {
            existing.invalidate()
            virtualDisplays.removeValue(forKey: virtualSlot)
            handle = nil
        }
        if handle == nil {
            handle = DSWVirtualDisplayHandle(
                name: name,
                serialNum: UInt32(101 + virtualSlot),
                width: UInt(logicalW),
                height: UInt(logicalH),
                refreshRate: 60.0,
                hiDPI: wantHiDPI
            )
            guard let created = handle, created.displayID != 0 else {
                onToast?("创建 Mac 虚拟扩展屏失败")
                return
            }
            virtualDisplays[virtualSlot] = created
        }

        guard let vd = handle else { return }
        let targetDisplayID = vd.displayID

        Task {
            // Give WindowServer a brief moment to register newly-created virtual display in ScreenCaptureKit
            var matchedDisplay: SCDisplay?
            for attempt in 0..<8 {
                if attempt > 0 {
                    try? await Task.sleep(nanoseconds: 250_000_000)
                }
                do {
                    let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: false)
                    if let found = content.displays.first(where: { $0.displayID == targetDisplayID }) {
                        matchedDisplay = found
                        break
                    }
                } catch {
                    await MainActor.run {
                        self.onToast?("请授予「屏幕录制」权限：\(error.localizedDescription)")
                    }
                    return
                }
            }

            guard let scDisplay = matchedDisplay else {
                await MainActor.run {
                    self.onToast?("未在 ScreenCaptureKit 找到虚拟屏 \(name)")
                }
                return
            }

            await startDisplayPipeline(
                panelId: panelId,
                scDisplay: scDisplay,
                source: .virtualDisplay(index: virtualSlot, displayID: targetDisplayID, name: name),
                label: name
            )
        }
    }

    func assignMainDisplay(to panelId: UInt8) {
        guard panelId < 4 else { return }
        let mainID = CGMainDisplayID()
        Task {
            do {
                let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: false)
                guard let scDisplay = content.displays.first(where: { $0.displayID == mainID }) ?? content.displays.first else {
                    await MainActor.run { self.onToast?("未找到 Mac 主显示器") }
                    return
                }
                await startDisplayPipeline(
                    panelId: panelId,
                    scDisplay: scDisplay,
                    source: .mainDisplay(displayID: scDisplay.displayID),
                    label: "Mac 主屏"
                )
            } catch {
                await MainActor.run { self.onToast?("屏幕录制权限未授予：\(error.localizedDescription)") }
            }
        }
    }

    /// Streams any running macOS window (especially RustDesk remote desktop sessions!)
    /// directly onto an independent 6DoF floating spatial screen.
    func assignWindow(to panelId: UInt8, windowID: CGWindowID) {
        guard panelId < 4 else { return }
        Task {
            do {
                let content = try await SCShareableContent.excludingDesktopWindows(true, onScreenWindowsOnly: false)
                guard let win = content.windows.first(where: { $0.windowID == windowID }) else {
                    await MainActor.run { self.onToast?("目标窗口已关闭或不可捕获") }
                    return
                }
                let appName = win.owningApplication?.applicationName ?? "Window"
                let title = win.title ?? ""
                let pid = win.owningApplication?.processID ?? 0
                let w = max(640, Int(win.frame.width * 2.0))
                let h = max(360, Int(win.frame.height * 2.0))

                await MainActor.run {
                    self.pipelines[panelId]?.stop()
                    self.pipelines[panelId] = nil
                }

                let pipe = SpatialCapturePipeline(
                    panelId: panelId,
                    displayName: "\(appName) \(title)",
                    width: w,
                    height: h,
                    sourceFrame: win.frame
                )
                self.wirePipeline(pipe)
                try await pipe.start(target: .window(win), fps: 60, bitrateMbps: 18.0)

                let aspect = Float(pipe.captureWidth) / Float(max(1, pipe.captureHeight))
                await MainActor.run {
                    self.pipelines[panelId] = pipe
                    self.panelSources[Int(panelId)] = .window(windowID: windowID, title: title, appName: appName, ownerPID: pid)
                    self.activePanelId = panelId
                    self.client.sendPanelState(panelId: panelId, visible: true, selected: true, clearVideo: false, aspect: aspect)
                    self.onPanelsUpdated?()
                    self.onToast?("已将「\(appName)」投射到 6DoF 面板 \(panelId)")
                }
            } catch {
                await MainActor.run { self.onToast?("窗口投射失败：\(error.localizedDescription)") }
            }
        }
    }

    func clearPanel(_ panelId: UInt8) {
        guard panelId < 4 else { return }
        pipelines[panelId]?.stop()
        pipelines[panelId] = nil
        panelSources[Int(panelId)] = .standby
        client.sendPanelState(panelId: panelId, visible: panelId < 3, selected: false, clearVideo: true, aspect: 16.0 / 9.0)
        onPanelsUpdated?()
    }

    func destroyAllVirtualDisplays() {
        for pid in UInt8(0)..<4 {
            if case .virtualDisplay = panelSources[Int(pid)] {
                clearPanel(pid)
            }
        }
        for (_, vd) in virtualDisplays {
            vd.invalidate()
        }
        virtualDisplays.removeAll()
        onPanelsUpdated?()
        onToast?("已移除所有 Mac 虚拟扩展屏")
    }

    /// Enumerates capturable macOS windows, pinning RustDesk / remote desktop windows at the top.
    func fetchShareableWindows(completion: @escaping ([ShareableWindowItem]) -> Void) {
        Task {
            do {
                let content = try await SCShareableContent.excludingDesktopWindows(true, onScreenWindowsOnly: false)
                let remoteKeywords = ["rustdesk", "moonlight", "parsec", "sunshine", "remote", "vnc", "rdp", "windows app"]
                var items: [ShareableWindowItem] = []
                for w in content.windows {
                    guard w.frame.width >= 260, w.frame.height >= 180 else { continue }
                    guard w.windowLayer == 0 else { continue }
                    let appName = w.owningApplication?.applicationName ?? ""
                    let bundleID = w.owningApplication?.bundleIdentifier ?? ""
                    let title = w.title ?? ""
                    if appName.isEmpty || appName == "DSWorkspace" || appName == "Window Server" { continue }
                    let lower = "\(appName) \(bundleID) \(title)".lowercased()
                    let isRemote = remoteKeywords.contains(where: { lower.contains($0) })
                    items.append(ShareableWindowItem(
                        windowID: w.windowID,
                        title: title,
                        appName: appName,
                        bundleID: bundleID,
                        ownerPID: w.owningApplication?.processID ?? 0,
                        frame: w.frame,
                        isRemoteDesktop: isRemote
                    ))
                }
                items.sort { a, b in
                    if a.isRemoteDesktop != b.isRemoteDesktop { return a.isRemoteDesktop }
                    if a.appName != b.appName { return a.appName < b.appName }
                    return a.title < b.title
                }
                let result = items
                await MainActor.run { completion(result) }
            } catch {
                await MainActor.run {
                    self.onToast?("获取窗口列表失败（需屏幕录制权限）")
                    completion([])
                }
            }
        }
    }

    // MARK: - 6DoF Spatial Placement, Scaling, Z-Depth & Gaze Focus Jump

    func recenterWorkspace() {
        client.sendRecenter()
        onToast?("6DoF 空间屏幕已回正")
    }

    func selectPanel(_ panelId: UInt8) {
        guard panelId < 4 else { return }
        activePanelId = panelId
        targetPanelLock.lock()
        cachedTargetPanel = panelId
        targetPanelLock.unlock()
        let aspect: Float
        if let pipe = pipelines[panelId] {
            aspect = Float(pipe.captureWidth) / Float(max(1, pipe.captureHeight))
        } else {
            aspect = 16.0 / 9.0
        }
        client.sendPanelState(panelId: panelId, visible: true, selected: true, clearVideo: false, aspect: aspect)
        onPanelsUpdated?()
    }

    func adjustActivePanel(dx: Float = 0, dy: Float = 0, dz: Float = 0, scale: Float = 1.0) {
        let target = targetPanelForManipulation()
        client.sendPanelTransform(panelId: target, dx: dx, dy: dy, dz: dz, scale: scale)
    }

    func rotateActivePanel(
        dYawDeg: Float = 0,
        dPitchDeg: Float = 0,
        dRollDeg: Float = 0,
        resetToAligned: Bool = false
    ) {
        let target = targetPanelForManipulation()
        let degToRad = Float.pi / 180.0
        client.sendPanelRotate(
            panelId: target,
            dYawRad: dYawDeg * degToRad,
            dPitchRad: dPitchDeg * degToRad,
            dRollRad: dRollDeg * degToRad,
            resetToAligned: resetToAligned
        )
    }

    func alignWorkspace(_ mode: SpatialProtocol.WorkspaceLayoutMode) {
        if mode != .alignCurrent {
            layoutMode = mode
        }
        client.sendWorkspaceLayout(mode)
        switch mode {
        case .curvedArc:
            onToast?("已一键对齐：弧形环绕（等高齐平）")
        case .flatWall:
            onToast?("已一键对齐：纯平面一字墙（完全平行）")
        case .alignCurrent:
            onToast?("已一键齐平全部空间窗口")
        }
        onPanelsUpdated?()
    }

    func setRenderMode(_ mode: SpatialProtocol.RenderMode) {
        renderMode = mode
        // In Stereo 3D OpenXR mode, default camera off so InmoXR hardware VIO runs freely unless user turns gestures on.
        // In Office 1080p mode, default camera ON so Mac VIO 6DoF + always-on Quest 3 hand gestures run concurrently!
        if mode == .fullHD1080p {
            handGestureEnabled = true
        } else {
            handGestureEnabled = false
        }
        handEngine.setVioEnabled(mode == .fullHD1080p)
        client.sendRenderMode(mode)
        onToast?(mode == .fullHD1080p
            ? "已切换：多窗口超清办公模式（单通 1080p 0 中缝 · Mac 6DoF + 常开手势）"
            : "已切换：双目立体 3D 模式（保留 Stereo 3D · 960×1080×2）")
        onPanelsUpdated?()
    }

    func toggleAudioStreaming() {
        audioStreamingEnabled.toggle()
        if audioStreamingEnabled {
            if client.isConnected {
                audioCapture.start(muteMacSpeakers: muteMacOnAudioStream)
            }
            onToast?("已开启：Mac 系统音频同步到眼镜（48kHz 立体声）")
        } else {
            audioCapture.stop()
            onToast?("已关闭：眼镜音频串流")
        }
        onPanelsUpdated?()
    }

    func toggleMuteMacOnAudioStream() {
        muteMacOnAudioStream.toggle()
        audioCapture.setMuteMacSpeakers(muteMacOnAudioStream)
        onToast?(muteMacOnAudioStream
            ? "已开启：串流到眼镜时自动静音 Mac 扬声器"
            : "已关闭：Mac 扬声器恢复同步发声")
        onPanelsUpdated?()
    }

    private func syncVisionPipelineWithRenderMode() {
        guard client.isConnected else { return }
        let isOffice = (renderMode == .fullHD1080p)
        handEngine.setVioEnabled(isOffice)
        let wantCam = handGestureEnabled
        handEngine.setEnabled(wantCam)
        client.sendSetHandTracking(enabled: wantCam, targetFps: 30, jpegQuality: 45)
    }

    func toggleHandInteractionLock() {
        handInteractionLocked.toggle()
        handEngine.setInteractionLocked(handInteractionLocked)
        onToast?(handInteractionLocked
            ? "🔒 手势已切至锁定浏览模式（Mac 6DoF 继续运行 · 单掌 0.85s 解锁）"
            : "🖐️ 手势已解锁：抓窗口正下方可随身走 · 抓四角/边框可缩放")
        onPanelsUpdated?()
    }

    func toggleHandGestureTracking() {
        if renderMode == .fullHD1080p && handGestureEnabled {
            // In Office Mode, ⌃⌥⌘H toggles Edit ↔ View Lock without shutting down Mac VIO 6DoF!
            toggleHandInteractionLock()
            return
        }
        handGestureEnabled.toggle()
        syncVisionPipelineWithRenderMode()
        onToast?(handGestureEnabled
            ? "🖐️ 手势交互已开启（注视窗口正下方抓取可移动/随身走 · 四角/边框缩放）"
            : "已关闭摄像头追踪（已释放摄像头）")
        onPanelsUpdated?()
    }

    func toggleCameraVisionMasterSwitch() {
        handGestureEnabled.toggle()
        syncVisionPipelineWithRenderMode()
        onToast?(handGestureEnabled
            ? "📷 已开启视觉追踪（Mac 6DoF + 常开 Quest 3 手势）"
            : "📷 已关闭摄像头（极低功耗 3DoF 模式）")
        onPanelsUpdated?()
    }

    var isDebugWindowVisible: Bool {
        debugWindow.isVisible
    }

    func toggleARSkeletonOverlay() {
        showARSkeleton.toggle()
        handEngine.setShowARSkeleton(showARSkeleton)
        onToast?(showARSkeleton
            ? "🦴 已开启：眼镜端 21 点手势骨架叠加（绿=捏住 · 黄=接近 · 红=指尖遮挡低置信度）"
            : "已隐藏眼镜端手势骨架叠加")
        onPanelsUpdated?()
    }

    func toggleHandDebugPreviewWindow() {
        debugWindow.toggle()
        onPanelsUpdated?()
    }

    func setVirtualDisplayPreset(_ preset: VirtualDisplayPreset) {
        guard preset != virtualDisplayPreset else { return }
        virtualDisplayPreset = preset
        // Recreate any currently-active virtual display panels smoothly with the new Retina scaling
        var activeAssignments: [(UInt8, Int)] = []
        for (pid, src) in panelSources.enumerated() {
            if case .virtualDisplay(let slot, _, _) = src {
                activeAssignments.append((UInt8(pid), slot))
                pipelines[UInt8(pid)]?.stop()
                pipelines.removeValue(forKey: UInt8(pid))
            }
        }
        for (_, vd) in virtualDisplays { vd.invalidate() }
        virtualDisplays.removeAll()
        onToast?("虚拟屏清晰度已切换为 \(preset.shortBadge)")
        onPanelsUpdated?()
        for (pid, slot) in activeAssignments {
            assignVirtualDisplay(to: pid, virtualSlot: slot)
        }
    }

    /// Moves macOS cursor directly onto the Virtual Display or brings the RustDesk window
    /// to front for the currently-gazed (or active) 6DoF panel — enabling instant native
    /// Mac keyboard, Chinese IME, and 120Hz two-finger trackpad scroll!
    func focusMacInputOnCurrentPanel() {
        let target = targetPanelForManipulation()
        switch panelSources[Int(target)] {
        case .virtualDisplay(_, let displayID, let name):
            let bounds = CGDisplayBounds(displayID)
            let center = CGPoint(x: bounds.midX, y: bounds.midY)
            CGWarpMouseCursorPosition(center)
            onToast?("焦点已跳至：\(name)")
        case .mainDisplay(let displayID):
            let bounds = CGDisplayBounds(displayID)
            CGWarpMouseCursorPosition(CGPoint(x: bounds.midX, y: bounds.midY))
            onToast?("焦点已跳至：Mac 主屏")
        case .window(_, let title, let appName, let ownerPID):
            if let app = NSRunningApplication(processIdentifier: ownerPID) {
                app.activate(options: [.activateIgnoringOtherApps])
            }
            if let pipe = pipelines[target] {
                let c = CGPoint(x: pipe.sourceFrame.midX, y: pipe.sourceFrame.midY)
                CGWarpMouseCursorPosition(c)
            }
            onToast?("焦点已聚焦窗口：\(appName) \(title)")
        case .standby:
            onToast?("面板 \(target) 当前为待机状态，请先投射虚拟屏或 RustDesk 窗口")
        }
    }

    private func targetPanelForManipulation() -> UInt8 {
        if gazeFollowSelection && lastGazeHoveredPanel >= 0 && lastGazeHoveredPanel < 4 {
            return UInt8(lastGazeHoveredPanel)
        }
        return activePanelId
    }

    // MARK: - Internal Pipeline Helpers

    private func startDisplayPipeline(
        panelId: UInt8,
        scDisplay: SCDisplay,
        source: PanelSource,
        label: String
    ) async {
        await MainActor.run {
            self.pipelines[panelId]?.stop()
            self.pipelines[panelId] = nil
        }

        let bounds = CGDisplayBounds(scDisplay.displayID)
        // Query real backing pixel dimensions (e.g. 2880x1620 for 1440x810 Retina HiDPI)
        // so ScreenCaptureKit captures a supersampled 1920x1080 stream instead of logical points!
        var capW = scDisplay.width
        var capH = scDisplay.height
        if let mode = CGDisplayCopyDisplayMode(scDisplay.displayID) {
            capW = max(capW, mode.pixelWidth)
            capH = max(capH, mode.pixelHeight)
        }
        let pipe = SpatialCapturePipeline(
            panelId: panelId,
            displayName: label,
            width: capW,
            height: capH,
            sourceFrame: bounds
        )
        wirePipeline(pipe)

        do {
            try await pipe.start(target: .display(scDisplay), fps: 60, bitrateMbps: 18.0)
            let aspect = Float(pipe.captureWidth) / Float(max(1, pipe.captureHeight))
            await MainActor.run {
                self.pipelines[panelId] = pipe
                self.panelSources[Int(panelId)] = source
                self.activePanelId = panelId
                self.client.sendPanelState(panelId: panelId, visible: true, selected: true, clearVideo: false, aspect: aspect)
                self.onPanelsUpdated?()
                self.onToast?("已将「\(label)」投射到 6DoF 面板 \(panelId)")
            }
        } catch {
            await MainActor.run {
                self.onToast?("启动 \(label) 串流失败：\(error.localizedDescription)")
            }
        }
    }

    private func wirePipeline(_ pipe: SpatialCapturePipeline) {
        pipe.onVideoConfig = { [weak self] pid, isHevc, w, h, csd in
            self?.client.sendVideoConfig(panelId: pid, isHevc: isHevc, width: w, height: h, csdAnnexB: csd)
        }
        pipe.onVideoFrame = { [weak self] pid, isKey, data in
            self?.client.sendVideoFrame(panelId: pid, isKeyFrame: isKey, annexBData: data)
        }
        pipe.onError = { [weak self] pid, msg in
            self?.onToast?("面板 \(pid) 捕获中断：\(msg)")
        }
    }

    private func resyncActiveStreams() {
        audioCapture.resendConfigIfRunning()
        for (pid, pipe) in pipelines {
            let aspect = Float(pipe.captureWidth) / Float(max(1, pipe.captureHeight))
            client.sendPanelState(panelId: pid, visible: true, selected: pid == activePanelId, clearVideo: false, aspect: aspect)
            pipe.requestKeyFrame()
        }
    }

    private func startPointerSync() {
        stopPointerSync()
        pointerSyncTimer = Timer.scheduledTimer(withTimeInterval: 1.0 / 30.0, repeats: true) { [weak self] _ in
            self?.syncMacCursorToSpatialPanels()
        }
    }

    private func stopPointerSync() {
        pointerSyncTimer?.invalidate()
        pointerSyncTimer = nil
    }

    private func syncMacCursorToSpatialPanels() {
        guard client.isConnected, let loc = CGEvent(source: nil)?.location else { return }
        for (pid, source) in panelSources.enumerated() {
            let rect: CGRect
            switch source {
            case .virtualDisplay(_, let did, _), .mainDisplay(let did):
                rect = CGDisplayBounds(did)
            case .window:
                guard let pipe = pipelines[UInt8(pid)] else { continue }
                rect = pipe.sourceFrame
            case .standby:
                continue
            }
            if rect.width > 1 && rect.height > 1 && rect.contains(loc) {
                let u = Float((loc.x - rect.minX) / rect.width)
                let v = Float((loc.y - rect.minY) / rect.height)
                client.sendPanelPointer(panelId: UInt8(pid), u: u, v: v)
                break
            }
        }
    }
}
