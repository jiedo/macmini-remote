// Mirrors mac-client/Sources/MacMiniClient/RemoteClient.swift (protocol v2). Keep both in sync when changing the wire format.
import Foundation
import Network
import CoreGraphics

enum ConnectionState: Equatable {
    case disconnected
    case connecting
    /// NWConnection is alive but cannot reach the host yet (e.g. Local Network permission pending,
    /// Wi-Fi switching). Network.framework retries by itself while in this state.
    case waiting(String)
    case connected
    case failed(String)

    var isConnected: Bool {
        if case .connected = self { return true }
        return false
    }
}

final class RemoteClient {
    private let queue = DispatchQueue(label: "com.macminiclient.ws", qos: .userInteractive)
    private var connection: NWConnection?
    private var pingTimer: DispatchSourceTimer?
    private var statsTimer: DispatchSourceTimer?
    private var connectTimeoutTimer: DispatchSourceTimer?

    /// Seconds to wait for the WebSocket handshake before failing the attempt.
    var connectTimeout: TimeInterval = 8

    private var lastPingSentAt: CFAbsoluteTime = 0
    private var bytesReceivedSinceLastTick: Int = 0
    private var framesReceivedSinceLastTick: Int = 0

    var onStateChange: ((ConnectionState) -> Void)?
    var onHello: ((ServerHelloInfo) -> Void)?
    var onPrivacyCurtainState: ((Bool) -> Void)?
    var onDisplayProfileState: ((Bool, String) -> Void)?
    var onVersionMismatch: ((String) -> Void)?
    /// Another client took over the server; reconnecting would only steal the session back.
    var onSessionReplaced: ((String) -> Void)?
    var onVideoPacket: ((H264VideoPacket) -> Void)?
    var onDownlinkAudio: ((Data) -> Void)?
    var onStatsUpdate: ((_ bandwidthKBps: Double, _ fps: Int, _ rttMs: Int?) -> Void)?

    private var currentRttMs: Int?

    func connect(host: String, port: Int) {
        // Tear down silently: emitting `.disconnected` here would look like a dropped session.
        teardownConnection()

        let trimmedHost = host.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedHost.isEmpty, port > 0, port <= 65535 else {
            onStateChange?(.failed("地址或端口无效"))
            return
        }

        let urlString = "ws://\(trimmedHost):\(port)"
        guard let url = URL(string: urlString) else {
            onStateChange?(.failed("无法解析 URL: \(urlString)"))
            return
        }

        onStateChange?(.connecting)

        let parameters = NWParameters.tcp
        if let tcp = parameters.defaultProtocolStack.transportProtocol as? NWProtocolTCP.Options {
            tcp.noDelay = true
            tcp.enableKeepalive = true
            tcp.keepaliveIdle = 10
        }
        let wsOptions = NWProtocolWebSocket.Options()
        wsOptions.autoReplyPing = true
        wsOptions.maximumMessageSize = 8 * 1024 * 1024
        parameters.defaultProtocolStack.applicationProtocols.insert(wsOptions, at: 0)

        let endpoint = NWEndpoint.url(url)
        let conn = NWConnection(to: endpoint, using: parameters)
        connection = conn

        conn.stateUpdateHandler = { [weak self] state in
            guard let self, self.connection === conn else { return }
            switch state {
            case .ready:
                self.cancelConnectTimeout()
                self.currentRttMs = nil
                self.onStateChange?(.connected)
                self.sendClientHello()
                self.startTimers()
                self.receiveLoop(on: conn)
            case .waiting(let err):
                self.onStateChange?(.waiting(Self.describe(err)))
            case .failed(let err):
                self.cancelConnectTimeout()
                self.stopTimers()
                self.connection = nil
                self.onStateChange?(.failed("连接失败：\(Self.describe(err))"))
            case .cancelled:
                self.stopTimers()
                self.connection = nil
                self.onStateChange?(.disconnected)
            default:
                break
            }
        }

        conn.start(queue: queue)
        scheduleConnectTimeout(for: conn)
    }

    private func scheduleConnectTimeout(for conn: NWConnection) {
        queue.async { [weak self] in
            guard let self else { return }
            self.connectTimeoutTimer?.cancel()
            let timer = DispatchSource.makeTimerSource(queue: self.queue)
            timer.schedule(deadline: .now() + self.connectTimeout)
            timer.setEventHandler { [weak self] in
                guard let self, self.connection === conn else { return }
                if case .ready = conn.state { return }
                self.connectTimeoutTimer = nil
                self.connection = nil
                conn.stateUpdateHandler = nil
                conn.cancel()
                self.onStateChange?(.failed("连接超时：请确认 Mac 端已启动且与手机处于同一局域网"))
            }
            timer.resume()
            self.connectTimeoutTimer = timer
        }
    }

    private func cancelConnectTimeout() {
        connectTimeoutTimer?.cancel()
        connectTimeoutTimer = nil
    }

    /// Maps Network.framework errors to actionable Chinese messages.
    static func describe(_ error: NWError) -> String {
        switch error {
        case .dns(let code) where code == -65570: // kDNSServiceErr_PolicyDenied
            return "本地网络权限被拒绝：请在 设置 → 隐私与安全性 → 本地网络 中允许 Mac Remote"
        case .posix(let code) where code == .ECONNREFUSED:
            return "连接被拒绝：Mac 端服务未启动或端口错误"
        case .posix(let code) where code == .EHOSTUNREACH || code == .ENETUNREACH:
            return "无法访问主机：请检查 Wi-Fi 与 IP 地址"
        case .posix(let code) where code == .ETIMEDOUT:
            return "连接超时"
        default:
            let text = error.localizedDescription
            if text.contains("PolicyDenied") || text.contains("-65570") {
                return "本地网络权限被拒绝：请在 设置 → 隐私与安全性 → 本地网络 中允许 Mac Remote"
            }
            return text
        }
    }

    func disconnect() {
        teardownConnection()
        onStateChange?(.disconnected)
    }

    private func teardownConnection() {
        queue.sync {
            self.stopTimersLocked()
            self.cancelConnectTimeout()
            let conn = self.connection
            self.connection = nil
            conn?.stateUpdateHandler = nil
            conn?.cancel()
        }
    }

    // MARK: - Outgoing Control Messages

    func sendStreamConfig(screen: Bool, downlinkAudio: Bool, settings: StreamSettings) {
        sendJSON([
            "type": "stream_config",
            "screen": screen,
            "downlinkAudio": downlinkAudio,
            "width": settings.width,
            "fps": settings.fps,
            "quality": settings.quality,
            "showsCursor": settings.showsCursor
        ])
    }

    func sendSetRoi(active: Bool, displayIndex: Int, rect: CGRect) {
        sendJSON([
            "type": "set_roi",
            "active": active,
            "displayIndex": displayIndex,
            "x": Double(rect.origin.x),
            "y": Double(rect.origin.y),
            "w": Double(rect.size.width),
            "h": Double(rect.size.height)
        ])
    }

    func sendRequestKeyFrame(displayIndex: Int? = nil) {
        var payload: [String: Any] = ["type": "request_keyframe"]
        if let displayIndex {
            payload["displayIndex"] = displayIndex
        }
        sendJSON(payload)
    }

    func sendMouseAbs(nx: Double, ny: Double) {
        sendJSON([
            "type": "mouse_abs",
            "nx": min(max(nx, 0.0), 1.0),
            "ny": min(max(ny, 0.0), 1.0)
        ])
    }

    func sendMouseMove(dx: Double, dy: Double) {
        sendJSON([
            "type": "mouse_move",
            "dx": dx,
            "dy": dy
        ])
    }

    func sendMouseDown(button: String) {
        sendJSON([
            "type": "mouse_down",
            "button": button
        ])
    }

    func sendMouseUp(button: String) {
        sendJSON([
            "type": "mouse_up",
            "button": button
        ])
    }

    func sendMouseClick(button: String, count: Int = 1) {
        sendJSON([
            "type": "mouse_click",
            "button": button,
            "count": count
        ])
    }

    func sendScroll(dx: Double, dy: Double, precise: Bool = false) {
        sendJSON([
            "type": "scroll",
            "dx": dx,
            "dy": dy,
            "precise": precise
        ])
    }

    func sendKeyEvent(code: String, down: Bool, modifiers: [String]? = nil) {
        var payload: [String: Any] = [
            "type": "key_event",
            "code": code,
            "down": down
        ]
        if let modifiers {
            payload["modifiers"] = modifiers
        }
        sendJSON(payload)
    }

    func sendKey(code: String, modifiers: [String] = []) {
        sendJSON([
            "type": "key",
            "code": code,
            "modifiers": modifiers
        ])
    }

    func sendText(_ text: String) {
        guard !text.isEmpty else { return }
        sendJSON([
            "type": "text",
            "value": text
        ])
    }

    func sendReleaseAll() {
        sendJSON(["type": "release_all"])
    }

    func sendPrivacyCurtain(enabled: Bool) {
        sendJSON([
            "type": "set_privacy_curtain",
            "enabled": enabled
        ])
    }

    func sendApplyDisplayProfile(_ profile: String) {
        sendJSON([
            "type": "apply_display_profile",
            "profile": profile
        ])
    }

    func sendLockScreen() {
        sendJSON(["type": "lock_screen"])
    }

    func sendUplinkAudio(adpcmPayload: Data) {
        guard !adpcmPayload.isEmpty else { return }
        queue.async { [weak self] in
            guard let self, let conn = self.connection else { return }
            var packet = Data(capacity: adpcmPayload.count + 1)
            packet.append(BinaryPacketTag.uplinkAudioAdpcm.rawValue)
            packet.append(adpcmPayload)
            let meta = NWProtocolWebSocket.Metadata(opcode: .binary)
            let context = NWConnection.ContentContext(identifier: "uplink_audio", metadata: [meta])
            conn.send(content: packet, contentContext: context, isComplete: true, completion: .idempotent)
        }
    }

    // MARK: - Internal Transport

    private func sendClientHello() {
        sendJSON([
            "type": "client_hello",
            "clientVersion": ClientProtocol.appVersion,
            "protocolMajor": ClientProtocol.protocolMajor
        ])
    }

    private func sendJSON(_ dict: [String: Any]) {
        guard let data = try? JSONSerialization.data(withJSONObject: dict) else { return }
        queue.async { [weak self] in
            guard let self, let conn = self.connection else { return }
            let meta = NWProtocolWebSocket.Metadata(opcode: .text)
            let context = NWConnection.ContentContext(identifier: "json", metadata: [meta])
            conn.send(content: data, contentContext: context, isComplete: true, completion: .idempotent)
        }
    }

    private func receiveLoop(on conn: NWConnection) {
        conn.receiveMessage { [weak self] content, context, _, error in
            guard let self, self.connection === conn else { return }
            if let error {
                self.stopTimersLocked()
                self.connection = nil
                conn.cancel()
                self.onStateChange?(.failed("连接断开：\(Self.describe(error))"))
                return
            }

            if let data = content, !data.isEmpty,
               let wsMeta = context?.protocolMetadata(definition: NWProtocolWebSocket.definition) as? NWProtocolWebSocket.Metadata {
                self.bytesReceivedSinceLastTick += data.count
                switch wsMeta.opcode {
                case .text:
                    self.handleTextMessage(data)
                case .binary:
                    self.handleBinaryMessage(data)
                case .close:
                    self.stopTimersLocked()
                    self.connection = nil
                    conn.cancel()
                    self.onStateChange?(.disconnected)
                    return
                default:
                    break
                }
            }

            self.receiveLoop(on: conn)
        }
    }

    private func handleTextMessage(_ data: Data) {
        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let type = json["type"] as? String else { return }

        switch type {
        case "hello":
            let displaysRaw = json["displays"] as? [[String: Any]] ?? []
            let displays: [RemoteDisplayInfo] = displaysRaw.compactMap { item in
                guard let index = item["index"] as? Int,
                      let width = item["width"] as? Int,
                      let height = item["height"] as? Int else { return nil }
                return RemoteDisplayInfo(
                    index: index,
                    name: item["name"] as? String ?? "屏幕 \(index + 1)",
                    x: item["x"] as? Int ?? 0,
                    y: item["y"] as? Int ?? 0,
                    width: width,
                    height: height
                )
            }
            let hello = ServerHelloInfo(
                host: json["host"] as? String ?? "Mac mini",
                serverVersion: json["serverVersion"] as? String ?? "2.0.0",
                protocolMajor: json["protocolMajor"] as? Int ?? 2,
                desktopX: json["desktopX"] as? Int ?? 0,
                desktopY: json["desktopY"] as? Int ?? 0,
                desktopWidth: json["desktopWidth"] as? Int ?? (json["screenWidth"] as? Int ?? 1920),
                desktopHeight: json["desktopHeight"] as? Int ?? (json["screenHeight"] as? Int ?? 1080),
                activeDisplayIndex: json["activeDisplayIndex"] as? Int ?? 0,
                displays: displays,
                blackholeFound: json["blackholeFound"] as? Bool ?? false,
                blackholeName: json["blackholeName"] as? String ?? "未检测到 BlackHole",
                accessibilityGranted: json["accessibilityGranted"] as? Bool ?? false,
                screenRecordingGranted: json["screenRecordingGranted"] as? Bool ?? false,
                privacyCurtain: json["privacyCurtain"] as? Bool ?? false
            )
            onHello?(hello)

        case "privacy_curtain_state":
            let enabled = json["enabled"] as? Bool ?? false
            onPrivacyCurtainState?(enabled)

        case "display_profile_state":
            let ok = json["ok"] as? Bool ?? false
            let message = json["message"] as? String ?? ""
            onDisplayProfileState?(ok, message)

        case "version_mismatch":
            let message = json["message"] as? String ?? "客户端与服务端协议大版本不兼容"
            onVersionMismatch?(message)

        case "session_replaced":
            onSessionReplaced?(json["message"] as? String ?? "已被其他设备接管")

        case "pong":
            if lastPingSentAt > 0 {
                let rtt = Int(((CFAbsoluteTimeGetCurrent() - lastPingSentAt) * 1000.0).rounded())
                currentRttMs = max(0, rtt)
            }

        default:
            break
        }
    }

    private func handleBinaryMessage(_ data: Data) {
        guard data.count > 1, let tag = BinaryPacketTag(rawValue: data[data.startIndex]) else { return }

        switch tag {
        case .downlinkAudioAdpcm:
            let payload = data.subdata(in: (data.startIndex + 1)..<data.endIndex)
            onDownlinkAudio?(payload)

        case .screenH264Frame:
            guard data.count > 6 else { return }
            let start = data.startIndex
            let flags = data[start + 1]
            let displayIndex = Int((flags >> 4) & 0x0F)
            let isKeyFrame = (flags & 0x01) != 0
            let width = Int(readUInt16LE(data, offset: start + 2))
            let height = Int(readUInt16LE(data, offset: start + 4))
            let annexB = data.subdata(in: (start + 6)..<data.endIndex)
            framesReceivedSinceLastTick += 1
            let packet = H264VideoPacket(
                displayIndex: displayIndex,
                isKeyFrame: isKeyFrame,
                width: width,
                height: height,
                isRoi: false,
                roiRect: CGRect(x: 0, y: 0, width: 1, height: 1),
                annexBData: annexB
            )
            onVideoPacket?(packet)

        case .screenH264RoiFrame:
            guard data.count > 22 else { return }
            let start = data.startIndex
            let flags = data[start + 1]
            let displayIndex = Int((flags >> 4) & 0x0F)
            let isKeyFrame = (flags & 0x01) != 0
            let width = Int(readUInt16LE(data, offset: start + 2))
            let height = Int(readUInt16LE(data, offset: start + 4))
            let rx = CGFloat(readFloat32LE(data, offset: start + 6))
            let ry = CGFloat(readFloat32LE(data, offset: start + 10))
            let rw = CGFloat(readFloat32LE(data, offset: start + 14))
            let rh = CGFloat(readFloat32LE(data, offset: start + 18))
            let annexB = data.subdata(in: (start + 22)..<data.endIndex)
            framesReceivedSinceLastTick += 1
            let packet = H264VideoPacket(
                displayIndex: displayIndex,
                isKeyFrame: isKeyFrame,
                width: width,
                height: height,
                isRoi: true,
                roiRect: CGRect(x: rx, y: ry, width: rw, height: rh),
                annexBData: annexB
            )
            onVideoPacket?(packet)

        default:
            break
        }
    }

    private func readUInt16LE(_ data: Data, offset: Int) -> UInt16 {
        UInt16(data[offset]) | (UInt16(data[offset + 1]) << 8)
    }

    private func readFloat32LE(_ data: Data, offset: Int) -> Float {
        let b0 = UInt32(data[offset])
        let b1 = UInt32(data[offset + 1]) << 8
        let b2 = UInt32(data[offset + 2]) << 16
        let b3 = UInt32(data[offset + 3]) << 24
        return Float(bitPattern: b0 | b1 | b2 | b3)
    }

    private func startTimers() {
        stopTimersLocked()

        let ping = DispatchSource.makeTimerSource(queue: queue)
        ping.schedule(deadline: .now() + 1.0, repeating: 4.0)
        ping.setEventHandler { [weak self] in
            guard let self, self.connection != nil else { return }
            self.lastPingSentAt = CFAbsoluteTimeGetCurrent()
            self.sendJSON(["type": "ping"])
        }
        ping.resume()
        pingTimer = ping

        let stats = DispatchSource.makeTimerSource(queue: queue)
        stats.schedule(deadline: .now() + 1.0, repeating: 1.0)
        stats.setEventHandler { [weak self] in
            guard let self else { return }
            let kbps = Double(self.bytesReceivedSinceLastTick) / 1024.0
            let fps = self.framesReceivedSinceLastTick
            self.bytesReceivedSinceLastTick = 0
            self.framesReceivedSinceLastTick = 0
            self.onStatsUpdate?(kbps, fps, self.currentRttMs)
        }
        stats.resume()
        statsTimer = stats
    }

    private func stopTimers() {
        queue.async { [weak self] in
            self?.stopTimersLocked()
        }
    }

    private func stopTimersLocked() {
        pingTimer?.cancel()
        pingTimer = nil
        statsTimer?.cancel()
        statsTimer = nil
        bytesReceivedSinceLastTick = 0
        framesReceivedSinceLastTick = 0
    }
}
