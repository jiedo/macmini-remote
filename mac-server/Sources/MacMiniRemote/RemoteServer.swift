import Foundation
import Network

enum BinaryPacketTag: UInt8 {
    case uplinkAudioAdpcm = 0x05    // Pad Mic -> Mac BlackHole 2ch (16kHz mono IMA-ADPCM)
    case downlinkAudioAdpcm = 0x06  // Mac System Audio -> Pad Speaker (16kHz mono IMA-ADPCM)
    case screenH264Frame = 0x07     // Mac Screen -> Pad Viewer (flags:1B + width:2B + height:2B + Annex-B H.264)
    case screenH264RoiFrame = 0x08  // Mac Screen ROI -> Pad Viewer (flags:1B + width:2B + height:2B + 16B Float32LE rect + Annex-B H.264)
}

final class RemoteServer {
    /// Semantic version (MAJOR.MINOR.PATCH).
    /// Same MAJOR version guarantees protocol compatibility between Pad and Server.
    /// Bump MAJOR only for breaking protocol changes.
    static let appVersion = "2.0.0"
    static let protocolMajor = 2

    private var listener: NWListener?
    private var activeConnection: NWConnection?
    private let queue = DispatchQueue(label: "com.macminiremote.server", qos: .userInteractive)

    let inputController = InputController()
    let audioRouter = AudioRouter()
    let streamer = ScreenAudioStreamer()
    let privacyCurtain = PrivacyCurtainController()
    let displayProfile = DisplayProfileController()
    private let displayWakeController = DisplayWakeController()
    private var wakeRecoveryWorkItem: DispatchWorkItem?
    private var disconnectLockWorkItem: DispatchWorkItem?
    private var curtainTeardownAfterLockWorkItem: DispatchWorkItem?
    private static let disconnectLockDelaySeconds: TimeInterval = 10.0
    private var lastSentDisplaySignature: String = ""
    private var activeDisplayProfileTransitions: Int = 0
    private var pendingStreamConfigSync = false

    private var videoInFlightCount = 0
    private let maxVideoInFlight = 4
    private var audioInFlightCount = 0
    private let maxAudioInFlight = 6
    private var waitingForH264KeyFrame: [Int: Bool] = [:]
    /// Displays that lost a frame to backpressure and need an IDR once the socket drains.
    private var congestedDisplays: Set<Int> = []
    /// Identifies the client session a frame was sent under, so late completions never touch a newer session.
    private var sendEpoch = 0
    private let sendLock = NSLock()

    // Adaptive frame rate: raised while input arrives, restored after a short pause.
    private static let interactionHoldSeconds: TimeInterval = 1.0
    private static let congestionBoostPauseSeconds: TimeInterval = 3.0
    private var clientAdaptiveFPS = false
    private var isInteracting = false
    private var lastInputAt = DispatchTime(uptimeNanoseconds: 0)
    private var boostBlockedUntil = DispatchTime(uptimeNanoseconds: 0)

    var onStateChange: ((_ running: Bool, _ clientConnected: Bool, _ statusText: String) -> Void)?
    var onUplinkActivity: (() -> Void)?
    var onStreamSettingsChange: ((_ width: Int, _ fps: Int, _ quality: Double) -> Void)?
    var onPrivacyCurtainChange: ((_ enabled: Bool, _ verified: Bool) -> Void)?
    var onAuthorizeKeyRequest: ((_ publicKey: String, _ device: String) -> Void)?

    private(set) var port: UInt16 = 8765
    private(set) var isRunning = false
    private(set) var isClientConnected = false
    private(set) var isActiveClientSSH = false
    private(set) var activeDisplayIndex: Int = 0
    private(set) var connectedClientVersion: String? = nil

    // Server-side bandwidth controls (override client stream_config for low-bandwidth / 4G networks)
    private(set) var streamWidth: Int = 1280
    private(set) var streamFPS: Int = 1
    private(set) var streamQuality: Double = 0.45
    private var clientWantsScreen = false
    private var clientWantsDownlinkAudio = false
    private var clientShowsCursor = false

    init() {
        streamer.onH264Frame = { [weak self] displayIndex, h264Data, isKeyFrame, width, height in
            self?.sendH264Frame(displayIndex: displayIndex, h264Data, isKeyFrame: isKeyFrame, width: width, height: height)
        }
        streamer.onH264RoiFrame = { [weak self] displayIndex, rect, h264Data, isKeyFrame, width, height in
            self?.sendH264RoiFrame(displayIndex: displayIndex, rect: rect, annexBData: h264Data, isKeyFrame: isKeyFrame, width: width, height: height)
        }
        streamer.onAudioADPCM = { [weak self] adpcmData in
            self?.sendDownlinkAudio(adpcmData)
        }
        streamer.onError = { [weak self] message in
            guard let self else { return }
            ServerLogger.error("RemoteServer", "Streamer error: \(message)")
            self.notifyState(status: message)
        }
        displayWakeController.onDisplayDidWake = { [weak self] in
            self?.scheduleDisplayWakeRecovery(forceRecoverStream: true)
        }
        displayWakeController.onDisplaysChanged = { [weak self] in
            self?.scheduleDisplayWakeRecovery(forceRecoverStream: false)
        }
        privacyCurtain.onWindowIDsChange = { [weak self] ids, onApplied in
            guard let self else {
                onApplied()
                return
            }
            let excludeSelf = !ids.isEmpty
            self.queue.async {
                self.streamer.setExcludeSelfApp(excludeSelf, onApplied: onApplied)
            }
        }
        privacyCurtain.onStateChange = { [weak self] enabled, verified in
            guard let self else { return }
            self.onPrivacyCurtainChange?(enabled, verified)
            self.queue.async {
                guard let conn = self.activeConnection, self.isClientConnected else { return }
                self.sendJSON([
                    "type": "privacy_curtain_state",
                    "enabled": enabled,
                    "verified": verified
                ], to: conn)
            }
        }
    }

    func setPrivacyCurtain(enabled: Bool) {
        privacyCurtain.setEnabled(enabled, forceRefresh: true)
    }

    /// SSH port-forwarding tunnels connect to this server via loopback (127.0.0.1 / ::1),
    /// whereas direct office LAN clients connect from a non-loopback LAN IP.
    private static func isLoopbackEndpoint(_ endpoint: NWEndpoint) -> Bool {
        switch endpoint {
        case .hostPort(let host, _):
            switch host {
            case .ipv4(let addr):
                let bytes = addr.rawValue
                return bytes.count == 4 && bytes[0] == 127
            case .ipv6(let addr):
                let bytes = addr.rawValue
                guard bytes.count == 16 else { return false }
                let isIPv6Loopback = bytes.prefix(15).allSatisfy { $0 == 0 } && bytes[15] == 1
                let isIPv4MappedLoopback = bytes.prefix(10).allSatisfy { $0 == 0 }
                    && bytes[10] == 0xFF && bytes[11] == 0xFF
                    && bytes[12] == 127
                return isIPv6Loopback || isIPv4MappedLoopback
            case .name(let name, _):
                let lower = name.lowercased()
                return lower == "localhost" || lower == "127.0.0.1" || lower == "::1"
            @unknown default:
                return false
            }
        default:
            return false
        }
    }

    private func cancelPendingDisconnectLock() -> Bool {
        let hadPending = (disconnectLockWorkItem != nil || curtainTeardownAfterLockWorkItem != nil)
        disconnectLockWorkItem?.cancel()
        disconnectLockWorkItem = nil
        curtainTeardownAfterLockWorkItem?.cancel()
        curtainTeardownAfterLockWorkItem = nil
        return hadPending
    }

    private func scheduleDisconnectLock(wasSSH: Bool) {
        _ = cancelPendingDisconnectLock()
        let delay = Self.disconnectLockDelaySeconds
        ServerLogger.info("RemoteServer", "Client disconnected (ssh=\(wasSSH)); keeping privacy curtain and scheduling screen lock in \(Int(delay))s")
        notifyState(status: "远端已断开，保持遮罩，\(Int(delay)) 秒后锁屏")

        let lockItem = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.disconnectLockWorkItem = nil
            guard !self.isClientConnected, self.activeConnection == nil else { return }

            ServerLogger.info("RemoteServer", "Disconnect grace period (\(Int(delay))s) expired; locking screen before lifting curtain")
            self.inputController.releaseAllInputs()
            if !self.displayWakeController.lockScreen() {
                self.inputController.pressKey(code: "q", modifiers: ["ctrl", "cmd"])
            }

            let teardownItem = DispatchWorkItem { [weak self] in
                guard let self else { return }
                self.curtainTeardownAfterLockWorkItem = nil
                guard !self.isClientConnected, self.activeConnection == nil else { return }
                self.privacyCurtain.setEnabled(false)
                self.notifyState(status: "已自动锁屏，等待连接")
            }
            self.curtainTeardownAfterLockWorkItem = teardownItem
            self.queue.asyncAfter(deadline: .now() + 0.5, execute: teardownItem)
        }
        disconnectLockWorkItem = lockItem
        queue.asyncAfter(deadline: .now() + delay, execute: lockItem)
    }

    /// Reports the state of an offered SSH key to whichever client is connected; it ignores keys that are not its own.
    func sendAuthorizeKeyState(publicKey: String, state: String, message: String) {
        queue.async { [weak self] in
            guard let self, let conn = self.activeConnection, self.isClientConnected else { return }
            self.sendJSON([
                "type": "authorize_key_state",
                "publicKey": publicKey,
                "state": state,
                "message": message
            ], to: conn)
        }
    }

    private func displayTopologySignature(_ displays: [DisplayInfo]) -> String {
        displays.map { "\($0.id):\($0.x),\($0.y),\($0.width)x\($0.height)" }.joined(separator: "|")
    }

    private func scheduleDisplayWakeRecovery(forceRecoverStream: Bool, delay: TimeInterval = 0.35) {
        queue.async { [weak self] in
            guard let self else { return }
            // Suppress intermediate display reconfiguration events while an explicit display profile switch is in progress.
            if self.activeDisplayProfileTransitions > 0 {
                return
            }
            self.wakeRecoveryWorkItem?.cancel()
            let performRecovery = { [weak self] in
                guard let self,
                      self.activeDisplayProfileTransitions == 0,
                      let conn = self.activeConnection,
                      self.isClientConnected else { return }

                let displays = Array(InputController.listDisplays().prefix(ScreenAudioStreamer.maxDisplays))
                let signature = self.displayTopologySignature(displays)
                let topologyChanged = (signature != self.lastSentDisplaySignature)

                if topologyChanged || forceRecoverStream {
                    ServerLogger.info("RemoteServer", "Display wake/topology recovery (force=\(forceRecoverStream), topologyChanged=\(topologyChanged), signature=\(signature))")
                    self.sendHello(to: conn)
                }

                let needsConfigSync = self.pendingStreamConfigSync
                self.pendingStreamConfigSync = false

                guard (forceRecoverStream || topologyChanged || needsConfigSync),
                      (self.clientWantsScreen || self.clientWantsDownlinkAudio) else {
                    self.streamer.setVideoPaused(false)
                    return
                }
                if self.clientWantsScreen {
                    self.sendLock.withLock {
                        for idx in 0..<ScreenAudioStreamer.maxDisplays {
                            self.waitingForH264KeyFrame[idx] = true
                        }
                    }
                }
                if needsConfigSync {
                    self.streamer.updateConfig(
                        screen: self.clientWantsScreen,
                        downlinkAudio: self.clientWantsDownlinkAudio,
                        fps: self.streamFPS,
                        adaptiveFPS: self.clientAdaptiveFPS,
                        quality: self.streamQuality,
                        width: self.streamWidth,
                        showsCursor: self.clientShowsCursor,
                        unpauseVideo: true
                    )
                } else {
                    self.streamer.recoverAfterDisplayWake(unpauseVideo: true)
                }
            }
            if delay <= 0 {
                self.wakeRecoveryWorkItem = nil
                performRecovery()
                return
            }
            let item = DispatchWorkItem(block: performRecovery)
            self.wakeRecoveryWorkItem = item
            // Give WindowServer a brief moment to bring displays online after wake / link training
            self.queue.asyncAfter(deadline: .now() + delay, execute: item)
        }
    }

    func start(port: UInt16 = 8765, audioDevice: AudioOutputDevice? = nil) {
        stop()
        self.port = port
        _ = audioRouter.configure(device: audioDevice)

        let tcpOptions = NWProtocolTCP.Options()
        tcpOptions.noDelay = true
        let parameters = NWParameters(tls: nil, tcp: tcpOptions)
        parameters.allowLocalEndpointReuse = true
        let wsOptions = NWProtocolWebSocket.Options()
        wsOptions.autoReplyPing = true
        wsOptions.maximumMessageSize = 4 * 1024 * 1024
        parameters.defaultProtocolStack.applicationProtocols.insert(wsOptions, at: 0)

        do {
            guard let nwPort = NWEndpoint.Port(rawValue: port) else { return }
            let newListener = try NWListener(using: parameters, on: nwPort)
            newListener.stateUpdateHandler = { [weak self] state in
                guard let self else { return }
                switch state {
                case .ready:
                    self.isRunning = true
                    ServerLogger.info("RemoteServer", "Listener ready on \(NetworkUtils.primaryIP):\(port)")
                    self.notifyState(status: "监听中 \(NetworkUtils.primaryIP):\(port)")
                case .failed(let err):
                    self.isRunning = false
                    ServerLogger.error("RemoteServer", "Listener failed on port \(port): \(err.localizedDescription)")
                    self.notifyState(status: "监听失败: \(err.localizedDescription)")
                case .cancelled:
                    self.isRunning = false
                    ServerLogger.info("RemoteServer", "Listener cancelled on port \(port)")
                    self.notifyState(status: "已停止")
                default:
                    break
                }
            }

            newListener.newConnectionHandler = { [weak self] conn in
                self?.acceptConnection(conn)
            }

            newListener.start(queue: queue)
            listener = newListener
        } catch {
            ServerLogger.error("RemoteServer", "Failed to start listener on port \(port): \(error.localizedDescription)")
            notifyState(status: "启动失败: \(error.localizedDescription)")
        }
    }

    func stop() {
        if isRunning || listener != nil || activeConnection != nil {
            ServerLogger.info("RemoteServer", "Stopping server on port \(port)")
        }
        wakeRecoveryWorkItem?.cancel()
        wakeRecoveryWorkItem = nil
        _ = cancelPendingDisconnectLock()
        activeDisplayProfileTransitions = 0
        pendingStreamConfigSync = false
        streamer.setVideoPaused(false)
        displayWakeController.release()
        privacyCurtain.setEnabled(false)
        inputController.releaseAllInputs()
        Task { await streamer.stop() }
        audioRouter.stop()
        activeConnection?.cancel()
        activeConnection = nil
        listener?.cancel()
        listener = nil
        isRunning = false
        isClientConnected = false
        isActiveClientSSH = false
        notifyState(status: "已停止")
    }

    private func acceptConnection(_ conn: NWConnection) {
        // Single active MatePad controller at a time
        if let previous = activeConnection {
            ServerLogger.info("RemoteServer", "Replacing previous client \(previous.endpoint) with \(conn.endpoint)")
            // Tell a live client it was taken over so it does not auto-reconnect and steal the session back.
            sendJSON(["type": "session_replaced", "message": "已被其他设备接管"], to: previous)
            queue.asyncAfter(deadline: .now() + 0.15) {
                previous.cancel()
            }
            // The previous link may be half-dead (client reconnecting after a network drop). Drop its session state
            // so the new client's first stream_config is never mistaken for a redundant one.
            isClientConnected = false
            resetClientSession()
        }
        activeConnection = conn

        conn.stateUpdateHandler = { [weak self] state in
            guard let self else { return }
            switch state {
            case .ready:
                let hadPendingDisconnectLock = self.cancelPendingDisconnectLock()
                let isSSH = Self.isLoopbackEndpoint(conn.endpoint)
                self.isClientConnected = true
                self.isActiveClientSSH = isSSH
                self.lastSentDisplaySignature = ""
                self.displayWakeController.setPreventDisplaySleep(true)
                self.displayWakeController.declareUserActivity(force: true)
                if isSSH {
                    // Server-enforced privacy curtain for SSH connections (and re-verify if reconnecting within grace window).
                    self.privacyCurtain.setEnabled(true, forceRefresh: true)
                    ServerLogger.info("RemoteServer", "SSH client connected: \(conn.endpoint) (curtain enforced, pendingLockCancelled=\(hadPendingDisconnectLock))")
                    self.notifyState(status: "SSH 远端已连接（已开启遮罩）")
                } else {
                    // Direct office LAN connection: do not auto-enable curtain; clear any stale disconnect-grace curtain.
                    if hadPendingDisconnectLock {
                        self.privacyCurtain.setEnabled(false)
                    }
                    ServerLogger.info("RemoteServer", "LAN client connected: \(conn.endpoint)")
                    self.notifyState(status: "内网客户端已连接")
                }
                self.sendHello(to: conn)
                self.receiveLoop(on: conn)
            case .failed(let err):
                ServerLogger.warn("RemoteServer", "Client connection failed (\(conn.endpoint)): \(err.localizedDescription)")
                if self.activeConnection === conn {
                    self.handleActiveClientDisconnected()
                }
            case .cancelled:
                ServerLogger.info("RemoteServer", "Client disconnected (\(conn.endpoint))")
                if self.activeConnection === conn {
                    self.handleActiveClientDisconnected()
                }
            default:
                break
            }
        }
        conn.start(queue: queue)
    }

    /// Handles teardown when the active client connection fails or closes. Runs on `queue`.
    private func handleActiveClientDisconnected() {
        let wasSSH = isActiveClientSSH
        let shouldProtect = wasSSH || privacyCurtain.isEnabled
        activeConnection = nil
        isClientConnected = false
        isActiveClientSSH = false
        connectedClientVersion = nil
        wakeRecoveryWorkItem?.cancel()
        wakeRecoveryWorkItem = nil
        activeDisplayProfileTransitions = 0
        displayWakeController.release()
        resetClientSession()
        Task { await streamer.stop() }

        if shouldProtect {
            if wasSSH {
                // Ensure the physical curtain remains active & verified during the 10s reconnect grace window.
                privacyCurtain.setEnabled(true, forceRefresh: true)
            }
            scheduleDisconnectLock(wasSSH: wasSSH)
        } else {
            privacyCurtain.setEnabled(false)
            notifyState(status: "等待连接")
        }
    }

    /// Clears everything negotiated by or held for the current client. Runs on `queue`.
    private func resetClientSession() {
        lastSentDisplaySignature = ""
        clientWantsScreen = false
        clientWantsDownlinkAudio = false
        clientShowsCursor = false
        clientAdaptiveFPS = false
        isInteracting = false
        pendingStreamConfigSync = false
        sendLock.withLock {
            sendEpoch += 1
            videoInFlightCount = 0
            audioInFlightCount = 0
            waitingForH264KeyFrame.removeAll()
            congestedDisplays.removeAll()
        }
        inputController.releaseAllInputs()
        streamer.resetState()
    }

    /// Called for every pointer/keyboard message; raises the frame rate until input pauses. Runs on `queue`.
    private func noteUserInput() {
        displayWakeController.declareUserActivity()
        guard clientAdaptiveFPS else { return }
        let now = DispatchTime.now()
        lastInputAt = now
        guard !isInteracting, now >= boostBlockedUntil else { return }
        isInteracting = true
        streamer.setInteracting(true)
        scheduleInteractionEnd(after: Self.interactionHoldSeconds)
    }

    private func scheduleInteractionEnd(after delay: TimeInterval) {
        queue.asyncAfter(deadline: .now() + delay) { [weak self] in
            guard let self, self.isInteracting else { return }
            let idle = Double(DispatchTime.now().uptimeNanoseconds - self.lastInputAt.uptimeNanoseconds) / 1e9
            if idle < Self.interactionHoldSeconds {
                self.scheduleInteractionEnd(after: Self.interactionHoldSeconds - idle)
            } else {
                self.endInteraction()
            }
        }
    }

    private func endInteraction() {
        isInteracting = false
        streamer.setInteracting(false)
    }

    private func receiveLoop(on conn: NWConnection) {
        conn.receiveMessage { [weak self] content, context, _, error in
            guard let self else { return }
            // A replaced connection lingers briefly to flush its goodbye; it must no longer control the Mac.
            guard self.activeConnection === conn else { return }
            if let error {
                ServerLogger.warn("RemoteServer", "Receive error: \(error.localizedDescription)")
                conn.cancel()
                return
            }

            if let data = content, !data.isEmpty,
               let wsMeta = context?.protocolMetadata(definition: NWProtocolWebSocket.definition) as? NWProtocolWebSocket.Metadata {
                switch wsMeta.opcode {
                case .text:
                    self.handleTextMessage(data, on: conn)
                case .binary:
                    self.handleBinaryMessage(data)
                case .close:
                    conn.cancel()
                    return
                default:
                    break
                }
            }

            self.receiveLoop(on: conn)
        }
    }

    private func handleTextMessage(_ data: Data, on conn: NWConnection) {
        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let type = json["type"] as? String else { return }

        switch type {
        case "mouse_move":
            noteUserInput()
            let dx = json["dx"] as? Double ?? 0
            let dy = json["dy"] as? Double ?? 0
            inputController.moveMouseRelative(dx: dx, dy: dy)

        case "mouse_abs":
            noteUserInput()
            let nx = json["nx"] as? Double ?? 0
            let ny = json["ny"] as? Double ?? 0
            inputController.moveMouseNormalized(nx: nx, ny: ny)

        case "mouse_click":
            noteUserInput()
            let button = json["button"] as? String ?? "left"
            let count = json["count"] as? Int ?? 1
            inputController.click(button: button, count: count)

        case "mouse_down":
            noteUserInput()
            let button = json["button"] as? String ?? "left"
            inputController.mouseDown(button: button)

        case "mouse_up":
            noteUserInput()
            let button = json["button"] as? String ?? "left"
            inputController.mouseUp(button: button)

        case "scroll":
            noteUserInput()
            let dx = json["dx"] as? Double ?? 0
            let dy = json["dy"] as? Double ?? 0
            let precise = json["precise"] as? Bool ?? false
            inputController.scroll(dx: dx, dy: dy, precise: precise)

        case "text":
            noteUserInput()
            if let value = json["value"] as? String {
                inputController.typeText(value)
            }

        case "key":
            noteUserInput()
            if let code = json["code"] as? String {
                let modifiers = json["modifiers"] as? [String] ?? []
                inputController.pressKey(code: code, modifiers: modifiers)
            }

        case "key_event":
            noteUserInput()
            if let code = json["code"] as? String {
                let down = json["down"] as? Bool ?? true
                let modifiers = json["modifiers"] as? [String]
                inputController.keyEvent(code: code, down: down, modifiers: modifiers)
            }

        case "release_all":
            inputController.releaseAllInputs()

        case "stream_config":
            let screen = json["screen"] as? Bool ?? false
            let downlinkAudio = json["downlinkAudio"] as? Bool ?? false
            var nextWidth = streamWidth
            if let reqWidth = json["width"] as? Int {
                nextWidth = min(max(reqWidth, 320), ScreenAudioStreamer.maxStreamWidth)
            } else if let reqWidthD = json["width"] as? Double {
                nextWidth = min(max(Int(reqWidthD), 320), ScreenAudioStreamer.maxStreamWidth)
            }
            var nextFPS = streamFPS
            if let reqFPS = json["fps"] as? Int {
                nextFPS = min(max(reqFPS, 1), 30)
            } else if let reqFPSD = json["fps"] as? Double {
                nextFPS = min(max(Int(reqFPSD), 1), 30)
            }
            var nextQuality = streamQuality
            if let reqQuality = json["quality"] as? Double {
                nextQuality = min(max(reqQuality, 0.15), 0.9)
            }
            let nextShowsCursor = (json["showsCursor"] as? Bool) ?? clientShowsCursor
            let nextAdaptiveFPS = json["adaptiveFps"] as? Bool ?? false
            let configChanged = (screen != clientWantsScreen)
                || (downlinkAudio != clientWantsDownlinkAudio)
                || (nextWidth != streamWidth)
                || (nextFPS != streamFPS)
                || (abs(nextQuality - streamQuality) > 0.001)
                || (nextShowsCursor != clientShowsCursor)
                || (nextAdaptiveFPS != clientAdaptiveFPS)

            streamWidth = nextWidth
            streamFPS = nextFPS
            streamQuality = nextQuality
            clientShowsCursor = nextShowsCursor
            clientAdaptiveFPS = nextAdaptiveFPS
            if !nextAdaptiveFPS && isInteracting {
                endInteraction()
            }
            clientWantsScreen = screen
            clientWantsDownlinkAudio = downlinkAudio
            onStreamSettingsChange?(streamWidth, streamFPS, streamQuality)

            if screen {
                displayWakeController.setPreventDisplaySleep(true)
                displayWakeController.declareUserActivity(force: true)
            }
            // Skip redundant SCStream reconfigures (e.g. client echoing stream_config after hello).
            guard configChanged else { return }
            if activeDisplayProfileTransitions > 0 && (screen || downlinkAudio) {
                pendingStreamConfigSync = true
                return
            }
            if screen {
                sendLock.withLock {
                    for idx in 0..<ScreenAudioStreamer.maxDisplays {
                        waitingForH264KeyFrame[idx] = true
                    }
                }
                streamer.requestKeyFrame()
            }
            streamer.updateConfig(
                screen: screen,
                downlinkAudio: downlinkAudio,
                fps: streamFPS,
                adaptiveFPS: clientAdaptiveFPS,
                quality: streamQuality,
                width: streamWidth,
                showsCursor: clientShowsCursor
            )

        case "request_keyframe":
            displayWakeController.declareUserActivity()
            let reqDisplayIndex = json["displayIndex"] as? Int
            sendLock.withLock {
                if let idx = reqDisplayIndex {
                    waitingForH264KeyFrame[idx] = true
                } else {
                    for idx in 0..<ScreenAudioStreamer.maxDisplays {
                        waitingForH264KeyFrame[idx] = true
                    }
                }
            }
            streamer.requestKeyFrame(displayIndex: reqDisplayIndex)

        case "set_roi":
            let active = json["active"] as? Bool ?? false
            let displayIndex = json["displayIndex"] as? Int ?? 0
            let x = json["x"] as? Double ?? 0
            let y = json["y"] as? Double ?? 0
            let w = json["w"] as? Double ?? 1
            let h = json["h"] as? Double ?? 1
            streamer.setRoi(active: active, displayIndex: displayIndex, x: x, y: y, width: w, height: h)

        case "set_privacy_curtain":
            let enabled = json["enabled"] as? Bool ?? false
            privacyCurtain.setEnabled(enabled, forceRefresh: true)

        case "apply_display_profile":
            let profile = json["profile"] as? String ?? "remote_mirrored_720p"
            guard profile == "remote_mirrored_720p"
                || profile == "remote_mirrored_720p_portrait"
                || profile == "remote_mirrored_1080p_portrait" else { return }
            activeDisplayProfileTransitions += 1
            wakeRecoveryWorkItem?.cancel()
            wakeRecoveryWorkItem = nil
            // Pause video encoding/sending during multi-step display/Dock/window transition so Pad never sees
            // intermediate topologies or stretched frames.
            streamer.setVideoPaused(true)
            let onProfileDone: (Bool, String) -> Void = { [weak self] ok, msg in
                guard let self else { return }
                self.queue.async {
                    self.activeDisplayProfileTransitions = max(0, self.activeDisplayProfileTransitions - 1)
                    // If a newer rotation superseded this one, keep video paused until the latest transition finishes.
                    guard self.activeDisplayProfileTransitions == 0 else { return }
                    guard let activeConn = self.activeConnection, self.isClientConnected else {
                        self.streamer.setVideoPaused(false)
                        return
                    }
                    self.sendJSON([
                        "type": "display_profile_state",
                        "profile": profile,
                        "ok": ok,
                        "message": msg
                    ], to: activeConn)
                    if ok {
                        // Recover immediately (0ms delay): displays, Dock, and focused window are already settled.
                        self.scheduleDisplayWakeRecovery(forceRecoverStream: true, delay: 0)
                    } else {
                        self.streamer.setVideoPaused(false)
                    }
                }
            }
            if profile == "remote_mirrored_720p" {
                displayProfile.applyRemoteMirroredProfile(completion: onProfileDone)
            } else if profile == "remote_mirrored_720p_portrait" {
                displayProfile.applyRemoteMirroredPortraitProfile(completion: onProfileDone)
            } else if profile == "remote_mirrored_1080p_portrait" {
                displayProfile.applyRemoteMirroredPortrait1080pProfile(completion: onProfileDone)
            }

        case "lock_screen":
            inputController.releaseAllInputs()
            if !displayWakeController.lockScreen() {
                inputController.pressKey(code: "q", modifiers: ["ctrl", "cmd"])
            }

        case "authorize_key":
            // Only queues a request; nothing is written until the user approves it on the Mac.
            guard let publicKey = json["publicKey"] as? String else { return }
            onAuthorizeKeyRequest?(publicKey, json["device"] as? String ?? "")

        case "client_hello":
            let clientVer = json["clientVersion"] as? String ?? "1.0.0"
            let parsedMajor = (json["protocolMajor"] as? Int)
                ?? Int(clientVer.split(separator: ".").first ?? "") ?? 1
            connectedClientVersion = clientVer
            if parsedMajor != Self.protocolMajor {
                let msg = "版本不兼容：Pad v\(clientVer) 与 Server v\(Self.appVersion) 大版本不一致"
                notifyState(status: msg)
                sendJSON([
                    "type": "version_mismatch",
                    "serverVersion": Self.appVersion,
                    "protocolMajor": Self.protocolMajor,
                    "message": msg
                ], to: conn)
                queue.asyncAfter(deadline: .now() + 0.15) {
                    conn.cancel()
                }
            } else {
                notifyState(status: "MatePad 已连接 (v\(clientVer))")
            }

        case "ping":
            if clientWantsScreen {
                displayWakeController.keepDisplayAwakeIfIdle()
            }
            sendJSON(["type": "pong"], to: conn)

        default:
            break
        }
    }

    private func handleBinaryMessage(_ data: Data) {
        guard data.count > 1, let tag = BinaryPacketTag(rawValue: data[data.startIndex]) else { return }
        switch tag {
        case .uplinkAudioAdpcm:
            let adpcm = data.subdata(in: (data.startIndex + 1)..<data.endIndex)
            audioRouter.enqueueADPCM(adpcm)
            onUplinkActivity?()
        default:
            break
        }
    }

    func updateStreamSettings(width: Int, fps: Int, quality: Double) {
        queue.async { [weak self] in
            guard let self else { return }
            self.streamWidth = min(max(width, 320), ScreenAudioStreamer.maxStreamWidth)
            let nextFPS = min(max(fps, 1), 30)
            if nextFPS != self.streamFPS {
                // An explicit rate picked on the Mac is a cap, not a baseline to boost from.
                self.clientAdaptiveFPS = false
            }
            self.streamFPS = nextFPS
            self.streamQuality = min(max(quality, 0.15), 0.9)
            if self.isClientConnected && (self.clientWantsScreen || self.clientWantsDownlinkAudio) {
                self.streamer.updateConfig(
                    screen: self.clientWantsScreen,
                    downlinkAudio: self.clientWantsDownlinkAudio,
                    fps: self.streamFPS,
                    adaptiveFPS: self.clientAdaptiveFPS,
                    quality: self.streamQuality,
                    width: self.streamWidth,
                    showsCursor: self.clientShowsCursor
                )
            }
        }
    }

    private func sendHello(to conn: NWConnection) {
        let displays = Array(InputController.listDisplays().prefix(ScreenAudioStreamer.maxDisplays))
        lastSentDisplaySignature = displayTopologySignature(displays)
        let safeIdx = min(max(activeDisplayIndex, 0), max(displays.count - 1, 0))
        activeDisplayIndex = safeIdx
        let activeDisplay = displays.indices.contains(safeIdx) ? displays[safeIdx] : nil
        if let activeDisplay {
            inputController.setActiveDisplay(id: activeDisplay.id)
        }
        let union = InputController.allDisplaysUnionBounds()
        let displayList: [[String: Any]] = displays.map { d in
            [
                "index": d.index,
                "name": d.name,
                "x": d.x,
                "y": d.y,
                "width": d.width,
                "height": d.height
            ]
        }
        let payload: [String: Any] = [
            "type": "hello",
            "host": Host.current().localizedName ?? "Mac mini",
            "serverVersion": Self.appVersion,
            "protocolMajor": Self.protocolMajor,
            "screenWidth": Int(union.width),
            "screenHeight": Int(union.height),
            "desktopX": Int(union.origin.x),
            "desktopY": Int(union.origin.y),
            "desktopWidth": Int(union.width),
            "desktopHeight": Int(union.height),
            "activeDisplayIndex": safeIdx,
            "displays": displayList,
            "blackholeFound": audioRouter.activeDevice != nil,
            "blackholeName": audioRouter.activeDevice?.name ?? "未检测到 BlackHole",
            "accessibilityGranted": InputController.isAccessibilityGranted(prompt: false),
            "screenRecordingGranted": ScreenAudioStreamer.hasScreenRecordingPermission(),
            "privacyCurtain": privacyCurtain.isEnabled,
            "privacyCurtainVerified": privacyCurtain.isVerified,
            "isSSHConnection": isActiveClientSSH
        ]
        sendJSON(payload, to: conn)
    }

    private func sendJSON(_ dict: [String: Any], to conn: NWConnection) {
        guard let data = try? JSONSerialization.data(withJSONObject: dict) else { return }
        let meta = NWProtocolWebSocket.Metadata(opcode: .text)
        let context = NWConnection.ContentContext(identifier: "json", metadata: [meta])
        conn.send(content: data, contentContext: context, isComplete: true, completion: .idempotent)
    }

    /// Reserves an in-flight slot and returns the session epoch, or nil when the frame must be dropped.
    private func admitVideoFrame(displayIndex: Int, isKeyFrame: Bool) -> Int? {
        sendLock.lock()
        let waiting = waitingForH264KeyFrame[displayIndex] ?? true
        if waiting && !isKeyFrame {
            sendLock.unlock()
            return nil
        }
        if videoInFlightCount >= maxVideoInFlight {
            // Backpressure: resume with an IDR so the decoder stays artifact-free, but only once the socket has
            // drained (see videoSendCompleted) instead of encoding keyframes that would be dropped again.
            waitingForH264KeyFrame[displayIndex] = true
            congestedDisplays.insert(displayIndex)
            sendLock.unlock()
            queue.async { [weak self] in
                self?.pauseInteractionBoost()
            }
            return nil
        }
        videoInFlightCount += 1
        if isKeyFrame {
            waitingForH264KeyFrame[displayIndex] = false
        }
        let epoch = sendEpoch
        sendLock.unlock()
        return epoch
    }

    private func videoSendCompleted(epoch: Int) {
        let recovered: Set<Int> = sendLock.withLock {
            guard epoch == sendEpoch else { return [] }
            videoInFlightCount = max(0, videoInFlightCount - 1)
            guard videoInFlightCount <= 1 else { return [] }
            defer { congestedDisplays.removeAll() }
            return congestedDisplays
        }
        for displayIndex in recovered {
            streamer.requestKeyFrame(displayIndex: displayIndex)
        }
    }

    /// The link cannot keep up: fall back to the user's frame rate for a while.
    private func pauseInteractionBoost() {
        boostBlockedUntil = .now() + Self.congestionBoostPauseSeconds
        if isInteracting {
            endInteraction()
        }
    }

    private func sendH264Frame(displayIndex: Int, _ annexBData: Data, isKeyFrame: Bool, width: Int, height: Int) {
        guard let conn = activeConnection, isClientConnected else { return }
        guard let epoch = admitVideoFrame(displayIndex: displayIndex, isKeyFrame: isKeyFrame) else { return }

        var packet = Data(capacity: annexBData.count + 6)
        packet.append(BinaryPacketTag.screenH264Frame.rawValue)
        let flags = UInt8(((displayIndex & 0x0F) << 4) | (isKeyFrame ? 0x01 : 0x00))
        packet.append(flags)
        var wLE = UInt16(clamping: width).littleEndian
        var hLE = UInt16(clamping: height).littleEndian
        withUnsafeBytes(of: &wLE) { packet.append(contentsOf: $0) }
        withUnsafeBytes(of: &hLE) { packet.append(contentsOf: $0) }
        packet.append(annexBData)

        let meta = NWProtocolWebSocket.Metadata(opcode: .binary)
        let context = NWConnection.ContentContext(identifier: "video_h264", metadata: [meta])
        conn.send(content: packet, contentContext: context, isComplete: true, completion: .contentProcessed { [weak self] _ in
            self?.videoSendCompleted(epoch: epoch)
        })
    }

    private func sendH264RoiFrame(displayIndex: Int, rect: CGRect, annexBData: Data, isKeyFrame: Bool, width: Int, height: Int) {
        guard let conn = activeConnection, isClientConnected else { return }
        guard let epoch = admitVideoFrame(displayIndex: displayIndex, isKeyFrame: isKeyFrame) else { return }

        var packet = Data(capacity: annexBData.count + 22)
        packet.append(BinaryPacketTag.screenH264RoiFrame.rawValue)
        let flags = UInt8(((displayIndex & 0x0F) << 4) | (isKeyFrame ? 0x01 : 0x00))
        packet.append(flags)
        var wLE = UInt16(clamping: width).littleEndian
        var hLE = UInt16(clamping: height).littleEndian
        var fx = Float(rect.origin.x).bitPattern.littleEndian
        var fy = Float(rect.origin.y).bitPattern.littleEndian
        var fw = Float(rect.size.width).bitPattern.littleEndian
        var fh = Float(rect.size.height).bitPattern.littleEndian
        withUnsafeBytes(of: &wLE) { packet.append(contentsOf: $0) }
        withUnsafeBytes(of: &hLE) { packet.append(contentsOf: $0) }
        withUnsafeBytes(of: &fx) { packet.append(contentsOf: $0) }
        withUnsafeBytes(of: &fy) { packet.append(contentsOf: $0) }
        withUnsafeBytes(of: &fw) { packet.append(contentsOf: $0) }
        withUnsafeBytes(of: &fh) { packet.append(contentsOf: $0) }
        packet.append(annexBData)

        let meta = NWProtocolWebSocket.Metadata(opcode: .binary)
        let context = NWConnection.ContentContext(identifier: "video_h264_roi", metadata: [meta])
        conn.send(content: packet, contentContext: context, isComplete: true, completion: .contentProcessed { [weak self] _ in
            self?.videoSendCompleted(epoch: epoch)
        })
    }

    private func sendDownlinkAudio(_ payload: Data) {
        guard let conn = activeConnection, isClientConnected else { return }
        let epoch: Int? = sendLock.withLock {
            guard audioInFlightCount < maxAudioInFlight else { return nil }
            audioInFlightCount += 1
            return sendEpoch
        }
        guard let epoch else { return }

        var packet = Data(capacity: payload.count + 1)
        packet.append(BinaryPacketTag.downlinkAudioAdpcm.rawValue)
        packet.append(payload)

        let meta = NWProtocolWebSocket.Metadata(opcode: .binary)
        let context = NWConnection.ContentContext(identifier: "downlink_audio", metadata: [meta])
        conn.send(content: packet, contentContext: context, isComplete: true, completion: .contentProcessed { [weak self] _ in
            guard let self else { return }
            self.sendLock.withLock {
                if epoch == self.sendEpoch {
                    self.audioInFlightCount = max(0, self.audioInFlightCount - 1)
                }
            }
        })
    }

    private func sendBinary(tag: BinaryPacketTag, payload: Data) {
        guard let conn = activeConnection, isClientConnected else { return }
        var packet = Data(capacity: payload.count + 1)
        packet.append(tag.rawValue)
        packet.append(payload)

        let meta = NWProtocolWebSocket.Metadata(opcode: .binary)
        let context = NWConnection.ContentContext(identifier: "bin", metadata: [meta])
        conn.send(content: packet, contentContext: context, isComplete: true, completion: .idempotent)
    }

    private func notifyState(status: String) {
        onStateChange?(isRunning, isClientConnected, status)
    }
}
