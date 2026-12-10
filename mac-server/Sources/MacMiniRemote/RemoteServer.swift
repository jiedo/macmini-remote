import Foundation
import Network

enum BinaryPacketTag: UInt8 {
    case uplinkAudio = 0x01         // Pad Mic -> Mac BlackHole 2ch (16kHz mono PCM16LE)
    case downlinkAudio = 0x02       // Mac System Audio -> Pad Speaker (16kHz mono PCM16LE)
    case screenFrame = 0x03         // Mac Screen -> Pad Viewer (Full-screen JPEG)
    case screenRoiFrame = 0x04      // Mac Screen ROI -> Pad Viewer (16B Float32LE rect + HD JPEG)
    case uplinkAudioAdpcm = 0x05    // Pad Mic -> Mac BlackHole 2ch (16kHz mono IMA-ADPCM)
    case downlinkAudioAdpcm = 0x06  // Mac System Audio -> Pad Speaker (16kHz mono IMA-ADPCM)
    case screenH264Frame = 0x07     // Mac Screen -> Pad Viewer (flags:1B + width:2B + height:2B + Annex-B H.264)
}

final class RemoteServer {
    /// Semantic version (MAJOR.MINOR.PATCH).
    /// Same MAJOR version guarantees protocol compatibility between Pad and Server.
    /// Bump MAJOR only for breaking protocol changes.
    static let appVersion = "1.6.0"
    static let protocolMajor = 1

    private var listener: NWListener?
    private var activeConnection: NWConnection?
    private let queue = DispatchQueue(label: "com.macminiremote.server", qos: .userInteractive)

    let inputController = InputController()
    let audioRouter = AudioRouter()
    let streamer = ScreenAudioStreamer()

    private var videoInFlight = false
    private var waitingForH264KeyFrame = true
    private let sendLock = NSLock()

    var onStateChange: ((_ running: Bool, _ clientConnected: Bool, _ statusText: String) -> Void)?
    var onUplinkActivity: (() -> Void)?
    var onStreamSettingsChange: ((_ width: Int, _ fps: Int, _ quality: Double) -> Void)?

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
    private var clientShowsCursor = true
    private var clientVideoCodec: ScreenAudioStreamer.VideoCodec = .jpeg

    init() {
        streamer.onVideoFrame = { [weak self] jpegData in
            self?.sendVideoFrame(jpegData)
        }
        streamer.onRoiVideoFrame = { [weak self] rect, jpegData in
            self?.sendRoiVideoFrame(rect: rect, jpegData: jpegData)
        }
        streamer.onH264Frame = { [weak self] h264Data, isKeyFrame, width, height in
            self?.sendH264Frame(h264Data, isKeyFrame: isKeyFrame, width: width, height: height)
        }
        streamer.onAudioPCM16LE = { [weak self] pcmData in
            self?.sendBinary(tag: .downlinkAudio, payload: pcmData)
        }
        streamer.onAudioADPCM = { [weak self] adpcmData in
            self?.sendBinary(tag: .downlinkAudioAdpcm, payload: adpcmData)
        }
        streamer.onError = { [weak self] message in
            guard let self else { return }
            self.notifyState(status: message)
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
                self.notifyState(status: "MatePad 已连接")
                self.sendHello(to: conn)
                self.receiveLoop(on: conn)
            case .failed, .cancelled:
                if self.activeConnection === conn {
                    self.activeConnection = nil
                    self.isClientConnected = false
                    self.connectedClientVersion = nil
                    self.clientWantsScreen = false
                    self.clientWantsDownlinkAudio = false
                    self.clientShowsCursor = true
                    self.clientVideoCodec = .jpeg
                    self.sendLock.withLock {
                        self.videoInFlight = false
                        self.waitingForH264KeyFrame = true
                    }
                    self.inputController.releaseAllInputs()
                    self.streamer.setUseAdpcmAudio(false)
                    self.streamer.resetCrop()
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
            let dx = json["dx"] as? Double ?? 0
            let dy = json["dy"] as? Double ?? 0
            inputController.moveMouseRelative(dx: dx, dy: dy)

        case "mouse_abs":
            let nx = json["nx"] as? Double ?? 0
            let ny = json["ny"] as? Double ?? 0
            inputController.moveMouseNormalized(nx: nx, ny: ny)

        case "mouse_click":
            let button = json["button"] as? String ?? "left"
            let count = json["count"] as? Int ?? 1
            inputController.click(button: button, count: count)

        case "mouse_down":
            let button = json["button"] as? String ?? "left"
            inputController.mouseDown(button: button)

        case "mouse_up":
            let button = json["button"] as? String ?? "left"
            inputController.mouseUp(button: button)

        case "scroll":
            let dx = json["dx"] as? Double ?? 0
            let dy = json["dy"] as? Double ?? 0
            inputController.scroll(dx: dx, dy: dy)

        case "text":
            if let value = json["value"] as? String {
                inputController.typeText(value)
            }

        case "key":
            if let code = json["code"] as? String {
                let modifiers = json["modifiers"] as? [String] ?? []
                inputController.pressKey(code: code, modifiers: modifiers)
            }

        case "key_event":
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
                streamWidth = min(max(reqWidth, 320), 1920)
            } else if let reqWidthD = json["width"] as? Double {
                streamWidth = min(max(Int(reqWidthD), 320), 1920)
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
            if let codecStr = json["codec"] as? String,
               let parsedCodec = ScreenAudioStreamer.VideoCodec(rawValue: codecStr) {
                clientVideoCodec = parsedCodec
            } else {
                clientVideoCodec = .jpeg
            }
            if clientVideoCodec == .h264 && screen {
                sendLock.withLock {
                    waitingForH264KeyFrame = true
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
                showsCursor: clientShowsCursor,
                codec: clientVideoCodec
            )

        case "request_keyframe":
            sendLock.withLock {
                waitingForH264KeyFrame = true
            }
            streamer.requestKeyFrame()

        case "select_display":
            let index = json["index"] as? Int ?? 0
            selectDisplay(index: index, notify: conn)

        case "set_crop":
            let x = json["x"] as? Double ?? 0
            let y = json["y"] as? Double ?? 0
            let w = json["w"] as? Double ?? 1
            let h = json["h"] as? Double ?? 1
            streamer.setCrop(x: x, y: y, width: w, height: h)

        case "set_roi":
            let active = json["active"] as? Bool ?? false
            let x = json["x"] as? Double ?? 0
            let y = json["y"] as? Double ?? 0
            let w = json["w"] as? Double ?? 1
            let h = json["h"] as? Double ?? 1
            streamer.setRoi(active: active, x: x, y: y, width: w, height: h)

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
                let supportsAdpcm = Self.isVersionAtLeast(clientVer, minMajor: 1, minMinor: 4)
                streamer.setUseAdpcmAudio(supportsAdpcm)
                notifyState(status: "MatePad 已连接 (v\(clientVer))")
            }

        case "ping":
            sendJSON(["type": "pong"], to: conn)

        default:
            break
        }
    }

    private func handleBinaryMessage(_ data: Data) {
        guard data.count > 1, let tag = BinaryPacketTag(rawValue: data[data.startIndex]) else { return }
        switch tag {
        case .uplinkAudio:
            let pcm = data.subdata(in: (data.startIndex + 1)..<data.endIndex)
            audioRouter.enqueuePCM16LE(pcm)
            onUplinkActivity?()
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
            self.streamWidth = min(max(width, 320), 1920)
            self.streamFPS = min(max(fps, 1), 30)
            self.streamQuality = min(max(quality, 0.15), 0.9)
            if self.isClientConnected && (self.clientWantsScreen || self.clientWantsDownlinkAudio) {
                self.streamer.updateConfig(
                    screen: self.clientWantsScreen,
                    downlinkAudio: self.clientWantsDownlinkAudio,
                    fps: self.streamFPS,
                    quality: self.streamQuality,
                    width: self.streamWidth,
                    showsCursor: self.clientShowsCursor,
                    codec: self.clientVideoCodec
                )
            }
        }
    }

    func selectDisplay(index: Int, notify conn: NWConnection? = nil) {
        let displays = InputController.listDisplays()
        guard !displays.isEmpty else { return }
        let safeIdx = min(max(index, 0), displays.count - 1)
        activeDisplayIndex = safeIdx
        let target = displays[safeIdx]
        inputController.setActiveDisplay(id: target.id)
        streamer.selectDisplay(id: target.id)
        if let targetConn = conn ?? activeConnection, isClientConnected {
            sendHello(to: targetConn)
        }
    }

    private func sendHello(to conn: NWConnection) {
        let displays = InputController.listDisplays()
        let safeIdx = min(max(activeDisplayIndex, 0), max(displays.count - 1, 0))
        activeDisplayIndex = safeIdx
        let activeDisplay = displays.indices.contains(safeIdx) ? displays[safeIdx] : nil
        if let activeDisplay {
            inputController.setActiveDisplay(id: activeDisplay.id)
            streamer.selectDisplay(id: activeDisplay.id)
        }
        let displayList: [[String: Any]] = displays.map { d in
            [
                "index": d.index,
                "name": d.name,
                "width": d.width,
                "height": d.height
            ]
        }
        let payload: [String: Any] = [
            "type": "hello",
            "host": Host.current().localizedName ?? "Mac mini",
            "serverVersion": Self.appVersion,
            "protocolMajor": Self.protocolMajor,
            "audioCodec": "ima_adpcm",
            "videoCodecs": ["h264", "jpeg"],
            "screenWidth": activeDisplay?.width ?? 1920,
            "screenHeight": activeDisplay?.height ?? 1080,
            "activeDisplayIndex": safeIdx,
            "displays": displayList,
            "blackholeFound": audioRouter.activeDevice != nil,
            "blackholeName": audioRouter.activeDevice?.name ?? "未检测到 BlackHole",
            "accessibilityGranted": InputController.isAccessibilityGranted(prompt: false),
            "screenRecordingGranted": ScreenAudioStreamer.hasScreenRecordingPermission()
        ]
        sendJSON(payload, to: conn)
    }

    private func sendJSON(_ dict: [String: Any], to conn: NWConnection) {
        guard let data = try? JSONSerialization.data(withJSONObject: dict) else { return }
        let meta = NWProtocolWebSocket.Metadata(opcode: .text)
        let context = NWConnection.ContentContext(identifier: "json", metadata: [meta])
        conn.send(content: data, contentContext: context, isComplete: true, completion: .idempotent)
    }

    private func sendVideoFrame(_ jpegData: Data) {
        guard let conn = activeConnection, isClientConnected else { return }
        sendLock.lock()
        if videoInFlight {
            sendLock.unlock()
            return // Drop frame if previous frame is still transmitting
        }
        videoInFlight = true
        sendLock.unlock()

        var packet = Data(capacity: jpegData.count + 1)
        packet.append(BinaryPacketTag.screenFrame.rawValue)
        packet.append(jpegData)

        let meta = NWProtocolWebSocket.Metadata(opcode: .binary)
        let context = NWConnection.ContentContext(identifier: "video", metadata: [meta])
        conn.send(content: packet, contentContext: context, isComplete: true, completion: .contentProcessed { [weak self] _ in
            guard let self else { return }
            self.sendLock.lock()
            self.videoInFlight = false
            self.sendLock.unlock()
        })
    }

    private func sendRoiVideoFrame(rect: CGRect, jpegData: Data) {
        guard let conn = activeConnection, isClientConnected else { return }
        sendLock.lock()
        if videoInFlight {
            sendLock.unlock()
            return // Drop frame if previous frame is still transmitting
        }
        videoInFlight = true
        sendLock.unlock()

        var packet = Data(capacity: jpegData.count + 17)
        packet.append(BinaryPacketTag.screenRoiFrame.rawValue)
        var fx = Float(rect.origin.x).bitPattern.littleEndian
        var fy = Float(rect.origin.y).bitPattern.littleEndian
        var fw = Float(rect.size.width).bitPattern.littleEndian
        var fh = Float(rect.size.height).bitPattern.littleEndian
        withUnsafeBytes(of: &fx) { packet.append(contentsOf: $0) }
        withUnsafeBytes(of: &fy) { packet.append(contentsOf: $0) }
        withUnsafeBytes(of: &fw) { packet.append(contentsOf: $0) }
        withUnsafeBytes(of: &fh) { packet.append(contentsOf: $0) }
        packet.append(jpegData)

        let meta = NWProtocolWebSocket.Metadata(opcode: .binary)
        let context = NWConnection.ContentContext(identifier: "video_roi", metadata: [meta])
        conn.send(content: packet, contentContext: context, isComplete: true, completion: .contentProcessed { [weak self] _ in
            guard let self else { return }
            self.sendLock.lock()
            self.videoInFlight = false
            self.sendLock.unlock()
        })
    }

    private func sendH264Frame(_ annexBData: Data, isKeyFrame: Bool, width: Int, height: Int) {
        guard let conn = activeConnection, isClientConnected else { return }
        sendLock.lock()
        if waitingForH264KeyFrame && !isKeyFrame {
            sendLock.unlock()
            return
        }
        if videoInFlight {
            // Backpressure: drop this frame and force an IDR keyframe on recovery so decoder stays artifact-free
            waitingForH264KeyFrame = true
            sendLock.unlock()
            streamer.requestKeyFrame()
            return
        }
        videoInFlight = true
        if isKeyFrame {
            waitingForH264KeyFrame = false
        }
        sendLock.unlock()

        var packet = Data(capacity: annexBData.count + 6)
        packet.append(BinaryPacketTag.screenH264Frame.rawValue)
        packet.append(isKeyFrame ? 0x01 : 0x00)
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
            self.videoInFlight = false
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

    private static func isVersionAtLeast(_ version: String, minMajor: Int, minMinor: Int) -> Bool {
        let parts = version.split(separator: ".")
        let major = parts.count > 0 ? (Int(parts[0]) ?? 0) : 0
        let minor = parts.count > 1 ? (Int(parts[1]) ?? 0) : 0
        return major > minMajor || (major == minMajor && minor >= minMinor)
    }
}
