import Foundation
import Darwin
import DSWorkspaceCore

/// Direct LAN TCP client (`port 27300`) communicating with `glasses-spatial` on INMO Future.
/// Streams low-latency H.264/HEVC video frames & 6DoF panel transform/recenter/pointer commands,
/// and receives live 6DoF head pose & gaze-hovered panel telemetry via `MSG_PONG`.
final class SpatialStreamClient {
    enum State: Equatable {
        case disconnected(String)
        case connecting(String)
        case connected(endpoint: String)
    }

    var onStateChanged: ((State) -> Void)?
    var onTelemetry: ((SpatialProtocol.PongTelemetry) -> Void)?

    private let stateLock = NSLock()
    private let sendQueue = DispatchQueue(label: "dev.dsworkspace.spatial.send", qos: .userInteractive)
    private let ctrlQueue = DispatchQueue(label: "dev.dsworkspace.spatial.ctrl", qos: .utility)

    private var sockFD: Int32 = -1
    private var seqCounter: UInt32 = 1
    private var state: State = .disconnected("未连接 6DoF 空间")
    private var pingTimer: DispatchSourceTimer?
    private var reconnectTimer: DispatchSourceTimer?
    private var readThread: Thread?
    private var stopRequested = false
    private var autoReconnectEnabled = false
    private var lastHost: String?
    private var lastSerial: String?
    private var activeSerialForForward: String?

    // Per-panel pending video frame count so slow Wi-Fi never builds latency backlog
    private let dropLock = NSLock()
    private var queuedFramesPerPanel: [UInt8: Int] = [:]

    var isConnected: Bool {
        stateLock.lock()
        defer { stateLock.unlock() }
        if case .connected = state, sockFD >= 0 { return true }
        return false
    }

    func connect(glassesHost: String?, adbSerial: String?, autoReconnect: Bool = true) {
        ctrlQueue.async { [weak self] in
            guard let self else { return }
            self.lastHost = glassesHost
            self.lastSerial = adbSerial
            self.autoReconnectEnabled = autoReconnect
            self.connectSync(glassesHost: glassesHost, adbSerial: adbSerial)
            self.scheduleAutoReconnectIfNeeded()
        }
    }

    func disconnect() {
        ctrlQueue.async { [weak self] in
            guard let self else { return }
            self.autoReconnectEnabled = false
            self.reconnectTimer?.cancel()
            self.reconnectTimer = nil
            self.disconnectSync(reason: "已断开")
        }
    }

    private func scheduleAutoReconnectIfNeeded() {
        guard autoReconnectEnabled else {
            reconnectTimer?.cancel()
            reconnectTimer = nil
            return
        }
        if reconnectTimer != nil { return }
        let t = DispatchSource.makeTimerSource(queue: ctrlQueue)
        t.schedule(deadline: .now() + .seconds(2), repeating: .milliseconds(2500))
        t.setEventHandler { [weak self] in
            guard let self, self.autoReconnectEnabled, !self.isConnected else { return }
            self.connectSync(glassesHost: self.lastHost, adbSerial: self.lastSerial)
        }
        reconnectTimer = t
        t.resume()
    }

    private func setState(_ newState: State) {
        stateLock.lock()
        state = newState
        stateLock.unlock()
        DispatchQueue.main.async { [weak self] in
            self?.onStateChanged?(newState)
        }
    }

    private func nextSeq() -> UInt32 {
        stateLock.lock()
        defer { stateLock.unlock() }
        seqCounter &+= 1
        if seqCounter == 0 { seqCounter = 1 }
        return seqCounter
    }

    private func connectSync(glassesHost: String?, adbSerial: String?) {
        disconnectSync(reason: "重新连接…")
        stopRequested = false
        setState(.connecting("正在连接眼镜 6DoF 空间服务…"))

        var fd: Int32 = -1
        var endpoint = ""

        // 1. Try Direct LAN TCP 27300 (with 1x brief retry for macOS Local Network privacy)
        if let host = glassesHost, !host.isEmpty {
            fd = openTCP(host: host, port: SpatialProtocol.defaultPort, timeoutMs: 900)
            if fd < 0 {
                usleep(180_000)
                fd = openTCP(host: host, port: SpatialProtocol.defaultPort, timeoutMs: 900)
            }
            if fd >= 0 {
                endpoint = "Wi-Fi 直连 · \(host):\(SpatialProtocol.defaultPort)"
            }
        }

        // 2. Automatic fallback to `adb forward tcp:27300 tcp:27300`
        if fd < 0, let serial = adbSerial, !serial.isEmpty, let adb = AgentBridge.findBinary(["adb"]) {
            let p = Process()
            p.executableURL = URL(fileURLWithPath: adb)
            p.arguments = ["-s", serial, "forward", "tcp:\(SpatialProtocol.defaultPort)", "tcp:\(SpatialProtocol.defaultPort)"]
            p.standardOutput = Pipe()
            p.standardError = Pipe()
            try? p.run()
            p.waitUntilExit()
            if p.terminationStatus == 0 {
                activeSerialForForward = serial
                fd = openTCP(host: "127.0.0.1", port: SpatialProtocol.defaultPort, timeoutMs: 1200)
                if fd >= 0 {
                    endpoint = "ADB 隧道 · 127.0.0.1:\(SpatialProtocol.defaultPort)"
                }
            }
        }

        guard fd >= 0 else {
            setState(.disconnected("未检测到 6DoF 空间应用（请先在眼镜启动 DS Workspace 6DoF）"))
            return
        }

        stateLock.lock()
        sockFD = fd
        stateLock.unlock()

        setState(.connected(endpoint: endpoint))
        startPingAndReadLoops(fd: fd)
    }

    private func disconnectSync(reason: String) {
        stopRequested = true
        pingTimer?.cancel()
        pingTimer = nil

        stateLock.lock()
        let fd = sockFD
        sockFD = -1
        stateLock.unlock()

        if fd >= 0 {
            Darwin.shutdown(fd, SHUT_RDWR)
            Darwin.close(fd)
        }

        if let serial = activeSerialForForward, let adb = AgentBridge.findBinary(["adb"]) {
            activeSerialForForward = nil
            let p = Process()
            p.executableURL = URL(fileURLWithPath: adb)
            p.arguments = ["-s", serial, "forward", "--remove", "tcp:\(SpatialProtocol.defaultPort)"]
            p.standardOutput = Pipe()
            p.standardError = Pipe()
            try? p.run()
            p.waitUntilExit()
        }

        setState(.disconnected(reason))
    }

    private func startPingAndReadLoops(fd: Int32) {
        // 16 Hz telemetry ping for crisp 6DoF head pose & hoveredPanel updates
        let timer = DispatchSource.makeTimerSource(queue: sendQueue)
        timer.schedule(deadline: .now() + .milliseconds(50), repeating: .milliseconds(60))
        timer.setEventHandler { [weak self] in
            guard let self, self.isConnected else { return }
            let pkt = SpatialProtocol.pingPacket(seq: self.nextSeq())
            self.writePacketLockedOnSendQueue(pkt)
        }
        pingTimer = timer
        timer.resume()

        // Reader thread for PONG responses
        let t = Thread { [weak self] in
            guard let self else { return }
            var hdrBuf = [UInt8](repeating: 0, count: SpatialProtocol.headerSize)
            while !self.stopRequested {
                if !self.recvExact(fd: fd, into: &hdrBuf, count: SpatialProtocol.headerSize) {
                    break
                }
                let hdrData = Data(hdrBuf)
                let payLen = Int(UInt32(hdrBuf[8])
                    | (UInt32(hdrBuf[9]) << 8)
                    | (UInt32(hdrBuf[10]) << 16)
                    | (UInt32(hdrBuf[11]) << 24))
                if payLen > 65536 { break }
                var payBuf = [UInt8](repeating: 0, count: payLen)
                if payLen > 0 && !self.recvExact(fd: fd, into: &payBuf, count: payLen) {
                    break
                }
                if let pong = SpatialProtocol.parsePong(header: hdrData, payload: Data(payBuf)) {
                    DispatchQueue.main.async { [weak self] in
                        self?.onTelemetry?(pong)
                    }
                }
            }
            if !self.stopRequested {
                self.ctrlQueue.async { [weak self] in
                    self?.disconnectSync(reason: "6DoF 连接已中断")
                }
            }
        }
        t.name = "DSWSpatialReader"
        t.qualityOfService = .userInteractive
        readThread = t
        t.start()
    }

    // MARK: - Control & Video Send API

    func sendRecenter() {
        let pkt = SpatialProtocol.recenterPacket(seq: nextSeq())
        sendControlPacket(pkt)
    }

    func sendPanelTransform(panelId: UInt8, dx: Float = 0, dy: Float = 0, dz: Float = 0, scale: Float = 1.0) {
        let pkt = SpatialProtocol.transformPacket(
            panelId: panelId, dxRight: dx, dyUp: dy, dzDepth: dz, scaleFactor: scale, seq: nextSeq()
        )
        sendControlPacket(pkt)
    }

    func sendPanelState(panelId: UInt8, visible: Bool, selected: Bool, clearVideo: Bool = false, aspect: Float = 16.0 / 9.0) {
        let pkt = SpatialProtocol.panelStatePacket(
            panelId: panelId, visible: visible, selected: selected, clearVideo: clearVideo, aspectRatio: aspect, seq: nextSeq()
        )
        sendControlPacket(pkt)
    }

    func sendPanelPointer(panelId: UInt8, u: Float, v: Float) {
        let pkt = SpatialProtocol.pointerPacket(panelId: panelId, u: u, v: v, seq: nextSeq())
        sendControlPacket(pkt)
    }

    func sendVideoConfig(panelId: UInt8, isHevc: Bool, width: UInt16, height: UInt16, csdAnnexB: Data) {
        let pkt = SpatialProtocol.videoConfigPacket(
            panelId: panelId, isHevc: isHevc, width: width, height: height, csdAnnexB: csdAnnexB, seq: nextSeq()
        )
        sendControlPacket(pkt)
    }

    func sendVideoFrame(panelId: UInt8, isKeyFrame: Bool, annexBData: Data) {
        guard isConnected else { return }

        dropLock.lock()
        let pending = queuedFramesPerPanel[panelId, default: 0]
        if !isKeyFrame && pending >= 2 {
            // Drop stale delta frame so Wi-Fi jitter never accumulates glass-to-glass lag
            dropLock.unlock()
            return
        }
        queuedFramesPerPanel[panelId] = pending + 1
        dropLock.unlock()

        let pkt = SpatialProtocol.videoFramePacket(
            panelId: panelId, isKeyFrame: isKeyFrame, annexBData: annexBData, seq: nextSeq()
        )
        sendQueue.async { [weak self] in
            guard let self else { return }
            defer {
                self.dropLock.lock()
                let cur = self.queuedFramesPerPanel[panelId, default: 1]
                self.queuedFramesPerPanel[panelId] = max(0, cur - 1)
                self.dropLock.unlock()
            }
            self.writePacketLockedOnSendQueue(pkt)
        }
    }

    private func sendControlPacket(_ pkt: Data) {
        guard isConnected else { return }
        sendQueue.async { [weak self] in
            self?.writePacketLockedOnSendQueue(pkt)
        }
    }

    private func writePacketLockedOnSendQueue(_ data: Data) {
        stateLock.lock()
        let fd = sockFD
        stateLock.unlock()
        guard fd >= 0 else { return }

        let ok = data.withUnsafeBytes { raw -> Bool in
            guard let base = raw.baseAddress else { return false }
            var sent = 0
            while sent < raw.count {
                let n = Darwin.send(fd, base.advanced(by: sent), raw.count - sent, 0)
                if n > 0 {
                    sent += n
                } else if errno == EINTR {
                    continue
                } else {
                    return false
                }
            }
            return true
        }
        if !ok && !stopRequested {
            ctrlQueue.async { [weak self] in
                self?.disconnectSync(reason: "发送失败")
            }
        }
    }

    // MARK: - Low-level Socket Helpers

    private func openTCP(host: String, port: UInt16, timeoutMs: Int) -> Int32 {
        let fd = Darwin.socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { return -1 }

        var one: Int32 = 1
        setsockopt(fd, IPPROTO_TCP, TCP_NODELAY, &one, socklen_t(MemoryLayout<Int32>.size))
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))
        var sndBuf: Int32 = 512 * 1024
        setsockopt(fd, SOL_SOCKET, SO_SNDBUF, &sndBuf, socklen_t(MemoryLayout<Int32>.size))
        var tos: Int32 = 0xB8 // WMM DSCP EF low-latency Wi-Fi QoS
        setsockopt(fd, IPPROTO_IP, IP_TOS, &tos, socklen_t(MemoryLayout<Int32>.size))

        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = port.bigEndian
        guard inet_pton(AF_INET, host, &addr.sin_addr) == 1 else {
            Darwin.close(fd)
            return -1
        }

        // Non-blocking connect with timeout
        let origFlags = fcntl(fd, F_GETFL, 0)
        _ = fcntl(fd, F_SETFL, origFlags | O_NONBLOCK)

        let res = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                Darwin.connect(fd, sa, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        if res != 0 && errno != EINPROGRESS {
            Darwin.close(fd)
            return -1
        }
        if res != 0 {
            var pfd = pollfd(fd: fd, events: Int16(POLLOUT), revents: 0)
            let pr = Darwin.poll(&pfd, 1, Int32(timeoutMs))
            var soErr: Int32 = 0
            var len = socklen_t(MemoryLayout<Int32>.size)
            getsockopt(fd, SOL_SOCKET, SO_ERROR, &soErr, &len)
            if pr <= 0 || soErr != 0 {
                Darwin.close(fd)
                return -1
            }
        }

        // Restore blocking mode with sane send timeout
        _ = fcntl(fd, F_SETFL, origFlags)
        var tv = timeval(tv_sec: 3, tv_usec: 0)
        setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
        return fd
    }

    private func recvExact(fd: Int32, into buf: inout [UInt8], count: Int) -> Bool {
        var got = 0
        while got < count {
            let n = buf.withUnsafeMutableBytes { raw -> ssize_t in
                guard let base = raw.baseAddress else { return -1 }
                return Darwin.recv(fd, base.advanced(by: got), count - got, 0)
            }
            if n > 0 {
                got += n
            } else if n == 0 {
                return false
            } else if errno == EINTR {
                continue
            } else {
                return false
            }
        }
        return true
    }
}
