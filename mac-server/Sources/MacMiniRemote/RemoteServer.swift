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
    private var lastSentDisplaySignature: String = ""
    private var hasAppliedRemoteDisplayProfile = false

    private var videoInFlightCount = 0
    private let maxVideoInFlight = 4
    private var waitingForH264KeyFrame: [Int: Bool] = [:]
    private let sendLock = NSLock()

    var onStateChange: ((_ running: Bool, _ clientConnected: Bool, _ statusText: String) -> Void)?
    var onUplinkActivity: (() -> Void)?
    var onStreamSettingsChange: ((_ width: Int, _ fps: Int, _ quality: Double) -> Void)?
    var onPrivacyCurtainChange: ((Bool) -> Void)?

    private(set) var port: UInt16 = 8765
    private(set) var isRunning = false
    private(set) var isClientConnected = false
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
            self?.sendBinary(tag: .downlinkAudioAdpcm, payload: adpcmData)
        }
        streamer.onError = { [weak self] message in
            guard let self else { return }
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
        privacyCurtain.onStateChange = { [weak self] enabled in
            guard let self else { return }
            self.onPrivacyCurtainChange?(enabled)
            self.queue.async {
                guard let conn = self.activeConnection, self.isClientConnected else { return }
                self.sendJSON([
                    "type": "privacy_curtain_state",
                    "enabled": enabled
                ], to: conn)
            }
        }
    }

    func setPrivacyCurtain(enabled: Bool) {
        privacyCurtain.setEnabled(enabled)
    }

    private func displayTopologySignature(_ displays: [DisplayInfo]) -> String {
        displays.map { "\($0.id):\($0.x),\($0.y),\($0.width)x\($0.height)" }.joined(separator: "|")
    }

    private func scheduleDisplayWakeRecovery(forceRecoverStream: Bool) {
        queue.async { [weak self] in
            guard let self else { return }
            self.wakeRecoveryWorkItem?.cancel()
            let item = DispatchWorkItem { [weak self] in
                guard let self,
                      let conn = self.activeConnection,
                      self.isClientConnected else { return }

                let displays = Array(InputController.listDisplays().prefix(ScreenAudioStreamer.maxDisplays))
                let signature = self.displayTopologySignature(displays)
                let topologyChanged = (signature != self.lastSentDisplaySignature)

                if topologyChanged {
                    self.sendHello(to: conn)
                }

                guard (forceRecoverStream || topologyChanged),
                      (self.clientWantsScreen || self.clientWantsDownlinkAudio) else { return }
                if self.clientWantsScreen {
                    self.sendLock.withLock {
                        for idx in 0..<ScreenAudioStreamer.maxDisplays {
                            self.waitingForH264KeyFrame[idx] = true
                        }
                    }
                }
                self.streamer.recoverAfterDisplayWake()
            }
            self.wakeRecoveryWorkItem = item
            // Give WindowServer a brief moment to bring displays online after wake / link training
            self.queue.asyncAfter(deadline: .now() + 0.35, execute: item)
        }
    }

    func start(port: UInt16 = 8765, audioDevice: AudioOutputDevice? = nil) {
        stop()
        self.port = port
        _ = audioRouter.configure(device: audioDevice)

        let parameters = NWParameters.tcp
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
                    self.notifyState(status: "监听中 \(NetworkUtils.primaryIP):\(port)")
                case .failed(let err):
                    self.isRunning = false
                    self.notifyState(status: "监听失败: \(err.localizedDescription)")
                case .cancelled:
                    self.isRunning = false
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
            notifyState(status: "启动失败: \(error.localizedDescription)")
        }
    }

    func stop() {
        wakeRecoveryWorkItem?.cancel()
        wakeRecoveryWorkItem = nil
        displayWakeController.release()
        privacyCurtain.setEnabled(false)
        if hasAppliedRemoteDisplayProfile {
            hasAppliedRemoteDisplayProfile = false
            displayProfile.restoreLocalDualPortraitProfile()
        }
        inputController.releaseAllInputs()
        Task { await streamer.stop() }
        audioRouter.stop()
        activeConnection?.cancel()
        activeConnection = nil
        listener?.cancel()
        listener = nil
        isRunning = false
        isClientConnected = false
        notifyState(status: "已停止")
    }

    private func acceptConnection(_ conn: NWConnection) {
        // Single active MatePad controller at a time
        activeConnection?.cancel()
        activeConnection = conn

        conn.stateUpdateHandler = { [weak self] state in
            guard let self else { return }
            switch state {
            case .ready:
                self.isClientConnected = true
                self.lastSentDisplaySignature = ""
                self.displayWakeController.setPreventDisplaySleep(true)
                self.displayWakeController.declareUserActivity(force: true)
                self.notifyState(status: "MatePad 已连接")
                self.sendHello(to: conn)
                self.receiveLoop(on: conn)
            case .failed, .cancelled:
                if self.activeConnection === conn {
                    self.activeConnection = nil
                    self.isClientConnected = false
                    self.lastSentDisplaySignature = ""
                    self.connectedClientVersion = nil
                    self.clientWantsScreen = false
                    self.clientWantsDownlinkAudio = false
                    self.clientShowsCursor = false
                    self.wakeRecoveryWorkItem?.cancel()
                    self.wakeRecoveryWorkItem = nil
                    self.displayWakeController.release()
                    self.sendLock.withLock {
                        self.videoInFlightCount = 0
                        self.waitingForH264KeyFrame.removeAll()
                    }
                    self.inputController.releaseAllInputs()
                    self.privacyCurtain.setEnabled(false)
                    if self.hasAppliedRemoteDisplayProfile {
                        self.hasAppliedRemoteDisplayProfile = false
                        self.displayProfile.restoreLocalDualPortraitProfile()
                    }
                    self.streamer.resetState()
                    Task { await self.streamer.stop() }
                    self.notifyState(status: "等待 MatePad 连接")
                }
            default:
                break
            }
        }
        conn.start(queue: queue)
    }

    private func receiveLoop(on conn: NWConnection) {
        conn.receiveMessage { [weak self] content, context, _, error in
            guard let self else { return }
            if let error {
                print("[RemoteServer] receive error: \(error)")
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
            displayWakeController.declareUserActivity()
            let dx = json["dx"] as? Double ?? 0
            let dy = json["dy"] as? Double ?? 0
            inputController.moveMouseRelative(dx: dx, dy: dy)

        case "mouse_abs":
            displayWakeController.declareUserActivity()
            let nx = json["nx"] as? Double ?? 0
            let ny = json["ny"] as? Double ?? 0
            inputController.moveMouseNormalized(nx: nx, ny: ny)

        case "mouse_click":
            displayWakeController.declareUserActivity()
            let button = json["button"] as? String ?? "left"
            let count = json["count"] as? Int ?? 1
            inputController.click(button: button, count: count)

        case "mouse_down":
            displayWakeController.declareUserActivity()
            let button = json["button"] as? String ?? "left"
            inputController.mouseDown(button: button)

        case "mouse_up":
            displayWakeController.declareUserActivity()
            let button = json["button"] as? String ?? "left"
            inputController.mouseUp(button: button)

        case "scroll":
            displayWakeController.declareUserActivity()
            let dx = json["dx"] as? Double ?? 0
            let dy = json["dy"] as? Double ?? 0
            let precise = json["precise"] as? Bool ?? false
            inputController.scroll(dx: dx, dy: dy, precise: precise)

        case "text":
            displayWakeController.declareUserActivity()
            if let value = json["value"] as? String {
                inputController.typeText(value)
            }

        case "key":
            displayWakeController.declareUserActivity()
            if let code = json["code"] as? String {
                let modifiers = json["modifiers"] as? [String] ?? []
                inputController.pressKey(code: code, modifiers: modifiers)
            }

        case "key_event":
            displayWakeController.declareUserActivity()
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
            if let reqWidth = json["width"] as? Int {
                streamWidth = min(max(reqWidth, 320), ScreenAudioStreamer.maxStreamWidth)
            } else if let reqWidthD = json["width"] as? Double {
                streamWidth = min(max(Int(reqWidthD), 320), ScreenAudioStreamer.maxStreamWidth)
            }
            if let reqFPS = json["fps"] as? Int {
                streamFPS = min(max(reqFPS, 1), 30)
            } else if let reqFPSD = json["fps"] as? Double {
                streamFPS = min(max(Int(reqFPSD), 1), 30)
            }
            if let reqQuality = json["quality"] as? Double {
                streamQuality = min(max(reqQuality, 0.15), 0.9)
            }
            if let showsCursor = json["showsCursor"] as? Bool {
                clientShowsCursor = showsCursor
            }
            if screen {
                displayWakeController.setPreventDisplaySleep(true)
                displayWakeController.declareUserActivity(force: true)
                sendLock.withLock {
                    for idx in 0..<ScreenAudioStreamer.maxDisplays {
                        waitingForH264KeyFrame[idx] = true
                    }
                }
                streamer.requestKeyFrame()
            }
            clientWantsScreen = screen
            clientWantsDownlinkAudio = downlinkAudio
            onStreamSettingsChange?(streamWidth, streamFPS, streamQuality)
            streamer.updateConfig(
                screen: screen,
                downlinkAudio: downlinkAudio,
                fps: streamFPS,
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
            privacyCurtain.setEnabled(enabled)

        case "apply_display_profile":
            let profile = json["profile"] as? String ?? "remote_mirrored_720p"
            let onProfileDone: (Bool, String) -> Void = { [weak self] ok, msg in
                guard let self else { return }
                self.queue.async {
                    guard let activeConn = self.activeConnection, self.isClientConnected else { return }
                    self.sendJSON([
                        "type": "display_profile_state",
                        "profile": profile,
                        "ok": ok,
                        "message": msg
                    ], to: activeConn)
                    if ok {
                        self.scheduleDisplayWakeRecovery(forceRecoverStream: true)
                    }
                }
            }
            if profile == "remote_mirrored_720p" {
                hasAppliedRemoteDisplayProfile = true
                displayProfile.applyRemoteMirroredProfile(completion: onProfileDone)
            } else if profile == "remote_mirrored_720p_portrait" {
                hasAppliedRemoteDisplayProfile = true
                displayProfile.applyRemoteMirroredPortraitProfile(completion: onProfileDone)
            } else if profile == "local_dual_portrait" {
                hasAppliedRemoteDisplayProfile = false
                displayProfile.restoreLocalDualPortraitProfile(completion: onProfileDone)
            }

        case "lock_screen":
            inputController.releaseAllInputs()
            if !displayWakeController.lockScreen() {
                inputController.pressKey(code: "q", modifiers: ["ctrl", "cmd"])
            }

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
            self.streamFPS = min(max(fps, 1), 30)
            self.streamQuality = min(max(quality, 0.15), 0.9)
            if self.isClientConnected && (self.clientWantsScreen || self.clientWantsDownlinkAudio) {
                self.streamer.updateConfig(
                    screen: self.clientWantsScreen,
                    downlinkAudio: self.clientWantsDownlinkAudio,
                    fps: self.streamFPS,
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
            "privacyCurtain": privacyCurtain.isEnabled
        ]
        sendJSON(payload, to: conn)
    }

    private func sendJSON(_ dict: [String: Any], to conn: NWConnection) {
        guard let data = try? JSONSerialization.data(withJSONObject: dict) else { return }
        let meta = NWProtocolWebSocket.Metadata(opcode: .text)
        let context = NWConnection.ContentContext(identifier: "json", metadata: [meta])
        conn.send(content: data, contentContext: context, isComplete: true, completion: .idempotent)
    }

    private func sendH264Frame(displayIndex: Int, _ annexBData: Data, isKeyFrame: Bool, width: Int, height: Int) {
        guard let conn = activeConnection, isClientConnected else { return }
        sendLock.lock()
        let waiting = waitingForH264KeyFrame[displayIndex] ?? true
        if waiting && !isKeyFrame {
            sendLock.unlock()
            return
        }
        if videoInFlightCount >= maxVideoInFlight {
            // Backpressure: drop this frame and force an IDR keyframe on recovery so decoder stays artifact-free
            waitingForH264KeyFrame[displayIndex] = true
            sendLock.unlock()
            streamer.requestKeyFrame(displayIndex: displayIndex)
            return
        }
        videoInFlightCount += 1
        if isKeyFrame {
            waitingForH264KeyFrame[displayIndex] = false
        }
        sendLock.unlock()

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
            guard let self else { return }
            self.sendLock.lock()
            self.videoInFlightCount = max(0, self.videoInFlightCount - 1)
            self.sendLock.unlock()
        })
    }

    private func sendH264RoiFrame(displayIndex: Int, rect: CGRect, annexBData: Data, isKeyFrame: Bool, width: Int, height: Int) {
        guard let conn = activeConnection, isClientConnected else { return }
        sendLock.lock()
        let waiting = waitingForH264KeyFrame[displayIndex] ?? true
        if waiting && !isKeyFrame {
            sendLock.unlock()
            return
        }
        if videoInFlightCount >= maxVideoInFlight {
            waitingForH264KeyFrame[displayIndex] = true
            sendLock.unlock()
            streamer.requestKeyFrame(displayIndex: displayIndex)
            return
        }
        videoInFlightCount += 1
        if isKeyFrame {
            waitingForH264KeyFrame[displayIndex] = false
        }
        sendLock.unlock()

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
            guard let self else { return }
            self.sendLock.lock()
            self.videoInFlightCount = max(0, self.videoInFlightCount - 1)
            self.sendLock.unlock()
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
