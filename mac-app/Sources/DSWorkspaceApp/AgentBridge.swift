import Foundation
import Darwin
import DSWorkspaceCore

/// Manages the lifecycle of `ds-glasses-agent` on INMO Future and maintains a low-latency
/// dual-channel Direct LAN (UDP fast-mouse + TCP reliable control) connection, with
/// automatic `adb forward` loopback fallback for USB or client-isolated Wi-Fi networks.
final class AgentBridge {
    enum ConnectionState: Equatable {
        case disconnected(String)
        case connecting(String)
        case connected(serial: String, detail: String)
    }

    var onStateChanged: ((ConnectionState) -> Void)?
    var onConnectionLost: ((String) -> Void)?
    var onDiagnosticLog: ((String) -> Void)?

    private let lock = NSLock()
    private let moveLock = NSLock()
    private let sendQueue = DispatchQueue(label: "dev.dsworkspace.agent.tcp", qos: .userInteractive)
    private let udpQueue = DispatchQueue(label: "dev.dsworkspace.agent.udp", qos: .userInteractive)
    private let ctrlQueue = DispatchQueue(label: "dev.dsworkspace.agent.ctrl", qos: .utility)

    private var tcpFD: Int32 = -1
    private var udpFD: Int32 = -1
    private var sessionToken: [UInt8] = []
    private var udpSeq: UInt32 = 0
    private var activeSerial: String?
    private var usingDirectLAN: Bool = false

    private var heartbeatTimer: DispatchSourceTimer?
    private var keepAliveTimer: DispatchSourceTimer?
    private var lastPongTime: TimeInterval = 0
    private var state: ConnectionState = .disconnected("未连接")

    // Zero-wait immediate-first + 4ms (250Hz) adaptive mouse coalescer on dedicated udpQueue
    private var pendingMoveX: Int = 0
    private var pendingMoveY: Int = 0
    private var pendingMoveButtons: UInt8 = 0
    private var moveFlushScheduled: Bool = false
    private var isActiveCapture: Bool = false
    private var lastUDPSentTime: TimeInterval = 0

    // Smooth 8ms (125Hz) coalescer for native zero-click VirtualDisplay ACTION_SCROLL
    private var pendingScrollV: Double = 0
    private var pendingScrollH: Double = 0
    private var scrollFlushScheduled: Bool = false
    private var lastScrollSentTime: TimeInterval = 0

    let tcpPort: UInt16 = DSWProtocol.defaultPort
    let udpPort: UInt16 = DSWProtocol.defaultUDPPort

    var isConnected: Bool {
        lock.lock()
        defer { lock.unlock() }
        if case .connected = state, tcpFD >= 0 {
            return true
        }
        return false
    }

    var currentSerial: String? {
        lock.lock()
        defer { lock.unlock() }
        return activeSerial
    }

    var currentGlassesHost: String? {
        lock.lock()
        let serial = activeSerial
        lock.unlock()
        guard let serial else { return nil }
        if serial.contains(":") {
            let ip = String(serial.split(separator: ":").first ?? "")
            if ip.split(separator: ".").count == 4 { return ip }
        }
        return nil
    }

    var currentState: ConnectionState {
        lock.lock()
        defer { lock.unlock() }
        return state
    }

    // MARK: - Binary Path Resolution

    static func findBinary(_ names: [String]) -> String? {
        let searchDirs = [
            (NSHomeDirectory() as NSString).appendingPathComponent(".local/bin"),
            "/opt/homebrew/bin",
            "/usr/local/bin",
            "/usr/bin",
            "/bin",
        ]
        let fm = FileManager.default
        for name in names {
            for dir in searchDirs {
                let full = (dir as NSString).appendingPathComponent(name)
                if fm.isExecutableFile(atPath: full) {
                    return full
                }
            }
        }
        return nil
    }

    static func findAgentBinary() -> String? {
        let fm = FileManager.default
        if let resURL = Bundle.main.resourceURL {
            let bundled = resURL.appendingPathComponent("ds-glasses-agent-arm64").path
            if fm.isExecutableFile(atPath: bundled) {
                return bundled
            }
        }
        let execDir = (Bundle.main.executablePath as NSString?)?.deletingLastPathComponent ?? ""
        let candidates = [
            (FileManager.default.currentDirectoryPath as NSString)
                .appendingPathComponent("../glasses-agent/build/ds-glasses-agent-arm64"),
            (FileManager.default.currentDirectoryPath as NSString)
                .appendingPathComponent("glasses-agent/build/ds-glasses-agent-arm64"),
            (execDir as NSString)
                .appendingPathComponent("../../../../../glasses-agent/build/ds-glasses-agent-arm64"),
            resolveRepoRootFromDsw()
                .map { ($0 as NSString).appendingPathComponent("glasses-agent/build/ds-glasses-agent-arm64") } ?? "",
        ]
        for path in candidates where !path.isEmpty {
            let std = (path as NSString).standardizingPath
            if fm.isExecutableFile(atPath: std) {
                return std
            }
        }
        return nil
    }

    static func findBridgeJar() -> String? {
        let fm = FileManager.default
        if let resURL = Bundle.main.resourceURL {
            let bundled = resURL.appendingPathComponent("dsw-bridge.jar").path
            if fm.isReadableFile(atPath: bundled) {
                return bundled
            }
        }
        let execDir = (Bundle.main.executablePath as NSString?)?.deletingLastPathComponent ?? ""
        let candidates = [
            (FileManager.default.currentDirectoryPath as NSString)
                .appendingPathComponent("../glasses-agent/build/dsw-bridge.jar"),
            (FileManager.default.currentDirectoryPath as NSString)
                .appendingPathComponent("glasses-agent/build/dsw-bridge.jar"),
            (execDir as NSString)
                .appendingPathComponent("../../../../../glasses-agent/build/dsw-bridge.jar"),
            resolveRepoRootFromDsw()
                .map { ($0 as NSString).appendingPathComponent("glasses-agent/build/dsw-bridge.jar") } ?? "",
        ]
        for path in candidates where !path.isEmpty {
            let std = (path as NSString).standardizingPath
            if fm.isReadableFile(atPath: std) {
                return std
            }
        }
        return nil
    }

    private static func resolveRepoRootFromDsw() -> String? {
        guard let dsw = findBinary(["dsw"]) else { return nil }
        let resolved = URL(fileURLWithPath: dsw).resolvingSymlinksInPath().path
        let binDir = (resolved as NSString).deletingLastPathComponent
        let cliDir = (binDir as NSString).deletingLastPathComponent
        return (cliDir as NSString).deletingLastPathComponent
    }

    // MARK: - Subprocess Helper

    @discardableResult
    private func runProcess(_ executable: String, _ args: [String], timeout: TimeInterval = 15.0) -> (Int32, String) {
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: executable)
        proc.arguments = args

        var env = ProcessInfo.processInfo.environment
        let extraPath = "\((NSHomeDirectory() as NSString).appendingPathComponent(".local/bin")):/opt/homebrew/bin:/usr/local/bin"
        env["PATH"] = extraPath + ":" + (env["PATH"] ?? "/usr/bin:/bin")
        proc.environment = env

        let pipe = Pipe()
        proc.standardOutput = pipe
        proc.standardError = pipe

        do {
            try proc.run()
        } catch {
            return (-1, "Launch error: \(error.localizedDescription)")
        }

        let sem = DispatchSemaphore(value: 0)
        proc.terminationHandler = { _ in sem.signal() }
        if sem.wait(timeout: .now() + timeout) == .timedOut {
            proc.terminate()
            return (-2, "Command timed out")
        }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        let out = String(data: data, encoding: .utf8) ?? ""
        return (proc.terminationStatus, out.trimmingCharacters(in: .whitespacesAndNewlines))
    }

    // MARK: - Connect / Disconnect

    func connectAsync(completion: ((Bool, String) -> Void)? = nil) {
        ctrlQueue.async { [weak self] in
            guard let self else { return }
            self.setState(.connecting("正在连接眼镜并启动 UHID 桥…"))

            guard let adb = Self.findBinary(["adb"]) else {
                let msg = "未找到 adb（请确认 brew 已安装 android-platform-tools）"
                self.setState(.disconnected(msg))
                completion?(false, msg)
                return
            }

            guard let agentBin = Self.findAgentBinary() else {
                let msg = "未找到 ds-glasses-agent-arm64（请先运行 make build-agent）"
                self.setState(.disconnected(msg))
                completion?(false, msg)
                return
            }

            // 1. Fast path: use already-online Wi-Fi device; otherwise invoke `dsw connect`
            var serial = self.pickOnlineSerial(adb: adb, preferWifiOnly: true)
            if serial == nil {
                var dswOut = ""
                if let dsw = Self.findBinary(["dsw"]) {
                    let (rc, out) = self.runProcess(dsw, ["connect"], timeout: 22.0)
                    dswOut = out
                    if rc != 0 || !out.isEmpty {
                        self.onDiagnosticLog?("dsw connect rc=\(rc): \(out.replacingOccurrences(of: "\n", with: " | "))")
                    }
                }
                serial = self.pickOnlineSerial(adb: adb, preferWifiOnly: false)

                // Self-heal stale adb daemon poisoned by macOS Local Network privacy (EHOSTUNREACH)
                // by restarting adb directly from DSWorkspace.app (which holds Local Network permission).
                let lowerOut = dswOut.lowercased()
                if serial == nil && (
                    lowerOut.contains("no route to host")
                        || lowerOut.contains("operation not permitted")
                        || lowerOut.contains("host is down")
                ) {
                    self.onDiagnosticLog?("Restarting adb server under DSWorkspace.app to restore macOS Local Network access")
                    _ = self.runProcess(adb, ["kill-server"], timeout: 6.0)
                    Thread.sleep(forTimeInterval: 0.3)
                    _ = self.runProcess(adb, ["start-server"], timeout: 10.0)
                    Thread.sleep(forTimeInterval: 0.5)
                    if let dsw = Self.findBinary(["dsw"]) {
                        let (rc2, out2) = self.runProcess(dsw, ["connect"], timeout: 20.0)
                        self.onDiagnosticLog?("dsw connect retry rc=\(rc2): \(out2.replacingOccurrences(of: "\n", with: " | "))")
                    }
                    serial = self.pickOnlineSerial(adb: adb, preferWifiOnly: false)
                }

                // Brief poll in case USB ADB is finishing FUNCTIONFS_BIND re-enumeration after adbd restart
                if serial == nil {
                    for _ in 0..<5 {
                        Thread.sleep(forTimeInterval: 0.5)
                        if let found = self.pickOnlineSerial(adb: adb, preferWifiOnly: false) {
                            serial = found
                            break
                        }
                    }
                }
            }

            guard let serial else {
                let msg = "未检测到在线眼镜（请唤醒眼镜或插一次 USB 后重试）"
                self.onDiagnosticLog?("connectAsync failed: \(msg)")
                self.setState(.disconnected(msg))
                completion?(false, msg)
                return
            }

            let wifiIP = Self.extractIPv4(fromSerial: serial)
            let token = DSWProtocol.generateRandomToken()
            let tokenHex = DSWProtocol.tokenHex(token)

            // 2. Stop previous daemon before pushing (avoids ETXTBSY)
            let remoteBin = "/data/local/tmp/dsw-agent"
            _ = self.runProcess(
                adb,
                ["-s", serial, "shell", "pkill -TERM -x dsw-agent 2>/dev/null || true; pkill -TERM -x ds-glasses-agen 2>/dev/null || true; rm -f \(remoteBin)"],
                timeout: 8.0
            )
            Thread.sleep(forTimeInterval: 0.15)

            // 3. Push & launch dsw-agent (+ 4.7KB dsw-bridge.jar for zero-click scroll & sub-ms Chinese commit)
            let (pushCode, pushOut) = self.runProcess(adb, ["-s", serial, "push", agentBin, remoteBin], timeout: 15.0)
            if pushCode != 0 {
                let msg = "推送 glasses-agent 失败: \(pushOut)"
                self.setState(.disconnected(msg))
                completion?(false, msg)
                return
            }

            var bridgeFlag = ""
            if let bridgeJar = Self.findBridgeJar() {
                let remoteJar = "/data/local/tmp/dsw-bridge.jar"
                let (jarCode, _) = self.runProcess(adb, ["-s", serial, "push", bridgeJar, remoteJar], timeout: 10.0)
                if jarCode == 0 {
                    bridgeFlag = " --bridge \(remoteJar)"
                }
            }

            let bindFlag = wifiIP != nil
                ? "--bind 0.0.0.0 --port \(self.tcpPort) --udp-port \(self.udpPort) --token \(tokenHex)\(bridgeFlag)"
                : "--bind 127.0.0.1 --port \(self.tcpPort) --token \(tokenHex)\(bridgeFlag)"
            _ = self.runProcess(
                adb,
                ["-s", serial, "shell", "chmod +x \(remoteBin) && nohup \(remoteBin) \(bindFlag) > /data/local/tmp/dsw-agent.log 2>&1 < /dev/null &"],
                timeout: 8.0
            )

            // Brief wait for /dev/uhid registration & sockets
            Thread.sleep(forTimeInterval: 0.35)

            self.stopTimers()
            self.closeSockets()

            // 4. Prefer Direct LAN TCP + UDP (bypasses both adb proxies & TCP HOL blocking!)
            var connectedTCP: Int32? = nil
            var connectedUDP: Int32 = -1
            var directLAN = false

            if let ip = wifiIP {
                // Retry once after 180ms in case macOS Local Network privacy refreshes the app's UUID cache on first connect
                for attempt in 0..<2 {
                    if let fd = self.openTCPSocket(host: ip, port: self.tcpPort, timeoutMs: 700) {
                        if self.verifyAuthHandshake(fd: fd, token: token) {
                            connectedTCP = fd
                            connectedUDP = self.openUDPSocket(host: ip, port: self.udpPort) ?? -1
                            directLAN = true
                            break
                        } else {
                            Darwin.close(fd)
                        }
                    }
                    if attempt == 0 {
                        Thread.sleep(forTimeInterval: 0.18)
                    }
                }
            }

            // 5. Fallback: adb forward TCP loopback (USB or client-isolated Wi-Fi)
            if connectedTCP == nil {
                let (fwdCode, fwdOut) = self.runProcess(
                    adb,
                    ["-s", serial, "forward", "tcp:\(self.tcpPort)", "tcp:\(self.tcpPort)"],
                    timeout: 8.0
                )
                if fwdCode != 0 {
                    let msg = "建立端口转发失败: \(fwdOut)"
                    self.setState(.disconnected(msg))
                    completion?(false, msg)
                    return
                }
                guard let fd = self.openTCPSocket(host: "127.0.0.1", port: self.tcpPort, timeoutMs: 1200) else {
                    let (_, logOut) = self.runProcess(adb, ["-s", serial, "shell", "cat /data/local/tmp/dsw-agent.log"], timeout: 5.0)
                    let msg = "无法连接眼镜 UHID 守护进程 (\(logOut))"
                    self.setState(.disconnected(msg))
                    completion?(false, msg)
                    return
                }
                guard self.verifyAuthHandshake(fd: fd, token: token) else {
                    Darwin.close(fd)
                    let msg = "UHID 守护进程认证握手失败"
                    self.setState(.disconnected(msg))
                    completion?(false, msg)
                    return
                }
                connectedTCP = fd
            }

            guard let finalTCP = connectedTCP else { return }

            self.lock.lock()
            self.tcpFD = finalTCP
            self.udpFD = connectedUDP
            self.sessionToken = token
            self.udpSeq = 0
            self.activeSerial = serial
            self.usingDirectLAN = directLAN
            self.lastPongTime = Date().timeIntervalSince1970
            self.lock.unlock()

            self.clearPendingMove()

            let detail: String
            if directLAN, let ip = wifiIP {
                detail = connectedUDP >= 0 ? "Wi-Fi 直连 (UDP+TCP) · \(ip)" : "Wi-Fi 直连 (TCP) · \(ip)"
            } else if wifiIP != nil {
                detail = "Wi-Fi (ADB 隧道) · \(serial)"
            } else {
                detail = "USB · \(serial)"
            }

            self.setState(.connected(serial: serial, detail: detail))
            self.startTimers()
            completion?(true, "已连接 \(detail)")
        }
    }

    func disconnectAndCleanup(stopRemoteAgent: Bool = true) {
        setActiveCapture(false)
        stopTimers()
        sendReleaseAllSync()
        let serial = currentSerial
        closeSockets()
        setState(.disconnected("已断开"))

        if stopRemoteAgent, let serial, let adb = Self.findBinary(["adb"]) {
            _ = runProcess(adb, ["-s", serial, "shell", "pkill -TERM -x dsw-agent 2>/dev/null || true"], timeout: 4.0)
            _ = runProcess(adb, ["-s", serial, "forward", "--remove", "tcp:\(tcpPort)"], timeout: 4.0)
        }
    }

    // MARK: - Active Capture & Coalesced Mouse Movement

    func setActiveCapture(_ active: Bool) {
        moveLock.lock()
        isActiveCapture = active
        if !active {
            pendingMoveX = 0
            pendingMoveY = 0
        }
        moveLock.unlock()
    }

    /// Immediate-first + 4ms (250Hz) adaptive mouse coalescer on dedicated `udpQueue`.
    /// Eliminates fixed-timer beat aliasing against 60/90Hz displays AND never blocks on TCP.
    func queueMouseMove(buttons: UInt8, dx: Int, dy: Int) {
        let now = ProcessInfo.processInfo.systemUptime
        var immediateDelta: (UInt8, Int, Int)? = nil
        var needScheduledFlush = false

        moveLock.lock()
        pendingMoveX += dx
        pendingMoveY += dy
        pendingMoveButtons = buttons
        if !moveFlushScheduled {
            let elapsed = now - lastUDPSentTime
            if elapsed >= 0.004 {
                // Send immediately with zero timer delay!
                immediateDelta = (pendingMoveButtons, pendingMoveX, pendingMoveY)
                pendingMoveX = 0
                pendingMoveY = 0
                lastUDPSentTime = now
            } else {
                // Coalesce burst events arriving within <4ms into a single 4ms follow-up
                moveFlushScheduled = true
                needScheduledFlush = true
            }
        }
        moveLock.unlock()

        if let (btn, ix, iy) = immediateDelta, (ix != 0 || iy != 0) {
            udpQueue.async { [weak self] in
                self?.sendUDPMouseFast(buttons: btn, dx: Int16(clamping: ix), dy: Int16(clamping: iy))
            }
        } else if needScheduledFlush {
            udpQueue.asyncAfter(deadline: .now() + .milliseconds(4)) { [weak self] in
                self?.drainScheduledMouseMove()
            }
        }
    }

    private func drainScheduledMouseMove() {
        moveLock.lock()
        let dx = pendingMoveX
        let dy = pendingMoveY
        let buttons = pendingMoveButtons
        pendingMoveX = 0
        pendingMoveY = 0
        moveFlushScheduled = false
        if dx != 0 || dy != 0 {
            lastUDPSentTime = ProcessInfo.processInfo.systemUptime
        }
        moveLock.unlock()

        if dx != 0 || dy != 0 {
            sendUDPMouseFast(buttons: buttons, dx: Int16(clamping: dx), dy: Int16(clamping: dy))
        }
    }

    /// Flushes any accumulated mouse delta immediately over reliable TCP before clicks,
    /// drags, or key events so actions land at the exact pixel in strict order.
    func flushPendingMouseMoveSync() {
        moveLock.lock()
        let dx = pendingMoveX
        let dy = pendingMoveY
        let buttons = pendingMoveButtons
        pendingMoveX = 0
        pendingMoveY = 0
        moveFlushScheduled = false
        moveLock.unlock()

        if dx != 0 || dy != 0 {
            let frame = DSWProtocol.encodeMouseReport(
                buttons: buttons,
                dx: Int16(clamping: dx),
                dy: Int16(clamping: dy)
            )
            sendAllSync(frame)
        }
    }

    private func clearPendingMove() {
        moveLock.lock()
        pendingMoveX = 0
        pendingMoveY = 0
        pendingMoveButtons = 0
        moveFlushScheduled = false
        pendingScrollV = 0
        pendingScrollH = 0
        scrollFlushScheduled = false
        moveLock.unlock()
    }

    /// Streams smooth native Android `ACTION_SCROLL` deltas (vertical + horizontal) into the
    /// active 2D `UnityVD` VirtualDisplay with immediate-first + 8ms (125Hz) coalescing.
    func queueSmoothScroll(vscroll: Double, hscroll: Double) {
        if vscroll == 0 && hscroll == 0 { return }
        let now = ProcessInfo.processInfo.systemUptime
        var immediate: (Double, Double)? = nil
        var needScheduled = false

        moveLock.lock()
        pendingScrollV += vscroll
        pendingScrollH += hscroll
        if !scrollFlushScheduled {
            if (now - lastScrollSentTime) >= 0.008 {
                immediate = (pendingScrollV, pendingScrollH)
                pendingScrollV = 0
                pendingScrollH = 0
                lastScrollSentTime = now
            } else {
                scrollFlushScheduled = true
                needScheduled = true
            }
        }
        moveLock.unlock()

        if let (vs, hs) = immediate {
            sendFrame(DSWProtocol.encodeScrollFloat(vscroll: vs, hscroll: hs))
        } else if needScheduled {
            sendQueue.asyncAfter(deadline: .now() + .milliseconds(8)) { [weak self] in
                guard let self else { return }
                self.moveLock.lock()
                let vs = self.pendingScrollV
                let hs = self.pendingScrollH
                self.pendingScrollV = 0
                self.pendingScrollH = 0
                self.scrollFlushScheduled = false
                if vs != 0 || hs != 0 {
                    self.lastScrollSentTime = ProcessInfo.processInfo.systemUptime
                }
                self.moveLock.unlock()
                if vs != 0 || hs != 0 {
                    self.sendAllSync(DSWProtocol.encodeScrollFloat(vscroll: vs, hscroll: hs))
                }
            }
        }
    }

    // MARK: - Reliable Control Frame & UTF-8 Text Sending

    func sendFrame(_ frame: [UInt8]) {
        sendQueue.async { [weak self] in
            self?.sendAllSync(frame)
        }
    }

    func sendFrameAfterFlush(_ frame: [UInt8]) {
        sendQueue.async { [weak self] in
            guard let self else { return }
            self.flushPendingMouseMoveSync()
            self.sendAllSync(frame)
        }
    }

    func sendFramesSequential(_ frames: [[UInt8]]) {
        guard !frames.isEmpty else { return }
        sendQueue.async { [weak self] in
            guard let self else { return }
            self.flushPendingMouseMoveSync()
            for frame in frames {
                self.sendAllSync(frame)
            }
        }
    }

    func sendReleaseAllSync() {
        clearPendingMove()
        sendAllSync(DSWProtocol.encodeReleaseAll())
    }

    func sendCommitText(_ text: String) {
        guard !text.isEmpty else { return }
        let packet = DSWProtocol.encodeCommitText(text)
        sendQueue.async { [weak self] in
            self?.sendAllSync(packet)
        }
    }

    func sendHIDKeyTap(usage: UInt8, modifiers: UInt8 = 0) {
        let down = DSWProtocol.encodeKeyReport(modifiers: modifiers, keys: [usage])
        let up = DSWProtocol.encodeKeyReport(modifiers: 0, keys: [])
        sendFrame(down)
        sendQueue.asyncAfter(deadline: .now() + 0.025) { [weak self] in
            self?.sendAllSync(up)
        }
    }

    func sendConsumerTap(usage: UInt16) {
        sendFrame(DSWProtocol.encodeConsumerKey(usage: usage))
        sendQueue.asyncAfter(deadline: .now() + 0.05) { [weak self] in
            self?.sendAllSync(DSWProtocol.encodeConsumerKey(usage: 0))
        }
    }

    private func sendAllSync(_ data: [UInt8]) {
        lock.lock()
        let fd = tcpFD
        lock.unlock()
        guard fd >= 0, !data.isEmpty else { return }

        var total = 0
        let count = data.count
        let ok = data.withUnsafeBytes { rawBuf -> Bool in
            guard let base = rawBuf.baseAddress else { return false }
            while total < count {
                let n = Darwin.send(fd, base.advanced(by: total), count - total, 0)
                if n <= 0 {
                    if n < 0 && errno == EINTR { continue }
                    return false
                }
                total += n
            }
            return true
        }
        if !ok {
            handleUnexpectedDisconnect(reason: "与眼镜的 UHID 连接已断开")
        }
    }

    private func sendUDPMouseFast(buttons: UInt8, dx: Int16, dy: Int16) {
        lock.lock()
        let ufd = udpFD
        let tok = sessionToken
        udpSeq &+= 1
        let seq = udpSeq
        lock.unlock()

        if ufd >= 0 {
            let pkt = DSWProtocol.encodeUDPMouse(token: tok, seq: seq, buttons: buttons, dx: dx, dy: dy)
            _ = pkt.withUnsafeBytes { rawBuf in
                Darwin.send(ufd, rawBuf.baseAddress, pkt.count, 0)
            }
        } else {
            // USB / ADB fallback uses reliable TCP
            sendAllSync(DSWProtocol.encodeMouseReport(buttons: buttons, dx: dx, dy: dy))
        }
    }

    private func sendUDPKeepAlive() {
        lock.lock()
        let ufd = udpFD
        let tok = sessionToken
        udpSeq &+= 1
        let seq = udpSeq
        lock.unlock()
        guard ufd >= 0 else { return }

        let pkt = DSWProtocol.encodeUDPKeepAlive(token: tok, seq: seq)
        _ = pkt.withUnsafeBytes { rawBuf in
            Darwin.send(ufd, rawBuf.baseAddress, pkt.count, 0)
        }
    }

    // MARK: - Quick Helper Actions

    func wakeGlasses() {
        ctrlQueue.async { [weak self] in
            guard let self, let adb = Self.findBinary(["adb"]), let serial = self.currentSerial ?? self.pickOnlineSerial(adb: adb) else { return }
            _ = self.runProcess(adb, ["-s", serial, "shell", "input keyevent KEYCODE_WAKEUP"], timeout: 5.0)
        }
    }

    func openKeyboardSettings() {
        ctrlQueue.async { [weak self] in
            guard let self, let adb = Self.findBinary(["adb"]), let serial = self.currentSerial ?? self.pickOnlineSerial(adb: adb) else { return }
            _ = self.runProcess(adb, ["-s", serial, "shell", "am start -a android.settings.HARD_KEYBOARD_SETTINGS"], timeout: 6.0)
        }
    }

    func launchDswBackground(_ subArgs: [String], completion: ((Bool, String) -> Void)? = nil) {
        ctrlQueue.async { [weak self] in
            guard let self else { return }
            guard let dsw = Self.findBinary(["dsw"]) else {
                completion?(false, "未找到 dsw 命令")
                return
            }
            let (code, out) = self.runProcess(dsw, subArgs, timeout: 15.0)
            completion?(code == 0, out)
        }
    }

    // MARK: - Internal Sockets & Timers

    private static func extractIPv4(fromSerial serial: String) -> String? {
        guard let colon = serial.firstIndex(of: ":") else { return nil }
        let host = String(serial[..<colon])
        var addr = in_addr()
        return inet_pton(AF_INET, host, &addr) == 1 ? host : nil
    }

    private func pickOnlineSerial(adb: String, preferWifiOnly: Bool = false) -> String? {
        let (code, out) = runProcess(adb, ["devices", "-l"], timeout: 6.0)
        guard code == 0 else { return nil }
        var wifiSerial: String?
        var usbSerial: String?
        for line in out.components(separatedBy: .newlines) {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.isEmpty || trimmed.hasPrefix("List of") || trimmed.hasPrefix("*") { continue }
            let parts = trimmed.split(whereSeparator: { $0.isWhitespace })
            guard parts.count >= 2, parts[1] == "device" else { continue }
            let ser = String(parts[0])
            if ser.contains(":") {
                wifiSerial = ser
            } else {
                usbSerial = ser
            }
        }
        return preferWifiOnly ? wifiSerial : (wifiSerial ?? usbSerial)
    }

    private func configureLowLatencyQoS(fd: Int32) {
        // WMM AC_VO (DSCP EF 0xB8) + macOS NET_SERVICE_TYPE_VO for lowest Wi-Fi jitter
        var tos: Int32 = 0xB8
        _ = setsockopt(fd, IPPROTO_IP, IP_TOS, &tos, socklen_t(MemoryLayout<Int32>.size))
        var svc: Int32 = NET_SERVICE_TYPE_VO
        _ = setsockopt(fd, SOL_SOCKET, SO_NET_SERVICE_TYPE, &svc, socklen_t(MemoryLayout<Int32>.size))
    }

    private func openTCPSocket(host: String, port: UInt16, timeoutMs: Int32) -> Int32? {
        let fd = Darwin.socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { return nil }

        var one: Int32 = 1
        _ = setsockopt(fd, IPPROTO_TCP, TCP_NODELAY, &one, socklen_t(MemoryLayout<Int32>.size))
        _ = setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))
        configureLowLatencyQoS(fd: fd)

        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = port.bigEndian
        guard inet_pton(AF_INET, host, &addr.sin_addr) == 1 else {
            Darwin.close(fd)
            return nil
        }

        // Non-blocking connect with short timeout so Direct LAN fallback is instant
        let flags = fcntl(fd, F_GETFL, 0)
        _ = fcntl(fd, F_SETFL, flags | O_NONBLOCK)

        let rc = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { saPtr in
                Darwin.connect(fd, saPtr, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        if rc != 0 && errno != EINPROGRESS {
            Darwin.close(fd)
            return nil
        }

        if rc != 0 {
            var pfd = pollfd(fd: fd, events: Int16(POLLOUT), revents: 0)
            let prc = Darwin.poll(&pfd, 1, timeoutMs)
            if prc <= 0 {
                Darwin.close(fd)
                return nil
            }
            var soErr: Int32 = 0
            var soLen = socklen_t(MemoryLayout<Int32>.size)
            getsockopt(fd, SOL_SOCKET, SO_ERROR, &soErr, &soLen)
            if soErr != 0 {
                Darwin.close(fd)
                return nil
            }
        }

        // Restore blocking mode with clean send/recv timeouts
        _ = fcntl(fd, F_SETFL, flags)
        var tv = timeval(tv_sec: 1, tv_usec: 500_000)
        _ = setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
        _ = setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
        return fd
    }

    private func openUDPSocket(host: String, port: UInt16) -> Int32? {
        let fd = Darwin.socket(AF_INET, SOCK_DGRAM, 0)
        guard fd >= 0 else { return nil }

        var one: Int32 = 1
        _ = setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))
        configureLowLatencyQoS(fd: fd)

        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = port.bigEndian
        guard inet_pton(AF_INET, host, &addr.sin_addr) == 1 else {
            Darwin.close(fd)
            return nil
        }

        let rc = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { saPtr in
                Darwin.connect(fd, saPtr, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        if rc != 0 {
            Darwin.close(fd)
            return nil
        }
        return fd
    }

    private func verifyAuthHandshake(fd: Int32, token: [UInt8]) -> Bool {
        let auth = DSWProtocol.encodeAuth(token: token)
        let sent = auth.withUnsafeBytes { ptr in
            Darwin.send(fd, ptr.baseAddress, auth.count, 0)
        }
        guard sent == auth.count else { return false }

        var buf = [UInt8](repeating: 0, count: DSWProtocol.frameSize)
        let n = buf.withUnsafeMutableBytes { ptr in
            Darwin.recv(fd, ptr.baseAddress, DSWProtocol.frameSize, MSG_WAITALL)
        }
        return n == DSWProtocol.frameSize && DSWProtocol.isPong(buf)
    }

    private func startTimers() {
        stopTimers()

        // 1. 25ms active-capture Wi-Fi anti-sleep pulse on dedicated udpQueue
        let kTimer = DispatchSource.makeTimerSource(queue: udpQueue)
        kTimer.schedule(deadline: .now() + .milliseconds(25), repeating: .milliseconds(25), leeway: .milliseconds(5))
        kTimer.setEventHandler { [weak self] in
            guard let self else { return }
            let now = ProcessInfo.processInfo.systemUptime
            self.moveLock.lock()
            let active = self.isActiveCapture
            let idle = now - self.lastUDPSentTime
            let shouldPulse = active && idle >= 0.025
            if shouldPulse {
                self.lastUDPSentTime = now
            }
            self.moveLock.unlock()

            if shouldPulse {
                self.sendUDPKeepAlive()
            }
        }

        // 2. TCP heartbeat watchdog (0.7s) on isolated TCP sendQueue
        let hTimer = DispatchSource.makeTimerSource(queue: sendQueue)
        hTimer.schedule(deadline: .now() + 0.7, repeating: 0.7)
        hTimer.setEventHandler { [weak self] in
            guard let self else { return }
            self.lock.lock()
            let fd = self.tcpFD
            self.lock.unlock()
            guard fd >= 0 else { return }

            let hb = DSWProtocol.encodeHeartbeat()
            let sent = hb.withUnsafeBytes { ptr in
                Darwin.send(fd, ptr.baseAddress, hb.count, 0)
            }
            if sent != hb.count {
                self.handleUnexpectedDisconnect(reason: "心跳发送失败，眼镜连接已断开")
                return
            }

            var buf = [UInt8](repeating: 0, count: 64)
            let n = buf.withUnsafeMutableBytes { ptr in
                Darwin.recv(fd, ptr.baseAddress, 64, MSG_DONTWAIT)
            }
            if n == 0 {
                self.handleUnexpectedDisconnect(reason: "眼镜端 UHID 守护进程已退出")
                return
            } else if n > 0 {
                self.lock.lock()
                self.lastPongTime = Date().timeIntervalSince1970
                self.lock.unlock()
            } else {
                self.lock.lock()
                let age = Date().timeIntervalSince1970 - self.lastPongTime
                self.lock.unlock()
                if age > 3.5 {
                    self.handleUnexpectedDisconnect(reason: "眼镜无线连接响应超时")
                }
            }
        }

        lock.lock()
        keepAliveTimer = kTimer
        heartbeatTimer = hTimer
        lock.unlock()
        kTimer.resume()
        hTimer.resume()
    }

    private func stopTimers() {
        lock.lock()
        let kt = keepAliveTimer
        let ht = heartbeatTimer
        keepAliveTimer = nil
        heartbeatTimer = nil
        lock.unlock()
        kt?.cancel()
        ht?.cancel()
    }

    private func closeSockets() {
        lock.lock()
        let tfd = tcpFD
        let ufd = udpFD
        tcpFD = -1
        udpFD = -1
        usingDirectLAN = false
        lock.unlock()
        if tfd >= 0 { Darwin.close(tfd) }
        if ufd >= 0 { Darwin.close(ufd) }
    }

    private func handleUnexpectedDisconnect(reason: String) {
        setActiveCapture(false)
        stopTimers()
        closeSockets()
        let wasConnected: Bool
        lock.lock()
        if case .connected = state {
            wasConnected = true
        } else {
            wasConnected = false
        }
        lock.unlock()
        setState(.disconnected(reason))
        if wasConnected {
            DispatchQueue.main.async { [weak self] in
                self?.onConnectionLost?(reason)
            }
        }
    }

    private func setState(_ newState: ConnectionState) {
        lock.lock()
        state = newState
        lock.unlock()
        DispatchQueue.main.async { [weak self] in
            self?.onStateChanged?(newState)
        }
    }
}
