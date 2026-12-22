import Foundation
import SwiftUI
import UIKit
import Combine

@MainActor
final class AppViewModel: ObservableObject {
    // Hosts
    @Published var profiles: [HostProfile] = []
    @Published var activeProfile: HostProfile?

    // Session
    /// True while the user wants to be in a remote session (drives the full-screen session UI).
    @Published var sessionActive = false
    @Published var connectionState: ConnectionState = .disconnected
    @Published var serverInfo: ServerHelloInfo?
    @Published var reconnectAttempt = 0
    @Published var statusBanner: String?
    @Published var lastError: String?

    // Stream
    @Published var streamSettings = StreamSettings()
    @Published var bandwidthKBps: Double = 0
    @Published var currentFPS = 0
    @Published var rttMs: Int?
    @Published var privacyCurtainEnabled = false
    @Published var activeDisplayProfile: RemoteDisplayProfile = .landscape720p
    @Published var displayProfileInFlight = false

    // Audio
    @Published var downlinkAudioEnabled = false
    @Published var micAlwaysOn = false
    @Published var micPttPressed = false
    @Published var micSpeaking = false

    // Input & UI
    @Published var preferences = UserPreferences() {
        didSet { if preferences != oldValue { savePreferences() } }
    }
    @Published var softKeyboardRequested = false
    @Published var softKeyboardVisible = false {
        didSet { if !softKeyboardVisible { softKeyboardRequested = false } }
    }
    @Published var resetZoomTrigger = 0
    /// Interface orientation of the session view, used to pick a matching Mac display profile.
    var interfaceIsPortrait = false

    let client = RemoteClient()
    let rendererHub = VideoRendererHub()
    let audioEngine = AudioEngine()
    let transformState = ViewportTransformState()
    let keyboard = KeyboardForwarder()
    var viewportCommands: ViewportCommands?

    private let profilesKey = "com.macminiremote.ios.profiles.v1"
    private let settingsKey = "com.macminiremote.ios.streamSettings.v1"
    private let preferencesKey = "com.macminiremote.ios.preferences.v1"

    private var hasAppliedAutoPrivacyCurtainForSession = false
    private var hasAppliedAutoDisplayProfileForSession = false
    private var waitingForInitialDisplayProfile = false
    private var displayProfileFallbackWorkItem: DispatchWorkItem?
    private var reconnectWorkItem: DispatchWorkItem?
    private var bannerClearWorkItem: DispatchWorkItem?
    private var hasConnectedThisSession = false
    private var isInBackground = false
    private var cancellables = Set<AnyCancellable>()

    var renderDisplays: [RemoteDisplayInfo] {
        if let displays = serverInfo?.displays, !displays.isEmpty {
            return displays
        }
        let b = desktopBounds
        return [RemoteDisplayInfo(index: 0, name: "主屏", x: Int(b.minX), y: Int(b.minY), width: Int(b.width), height: Int(b.height))]
    }

    var desktopBounds: CGRect {
        serverInfo?.desktopBounds ?? CGRect(x: 0, y: 0, width: 1280, height: 720)
    }

    var isMicActive: Bool { micAlwaysOn || micPttPressed }

    var isReconnecting: Bool {
        sessionActive && hasConnectedThisSession && !connectionState.isConnected
    }

    init() {
        loadSavedState()
        keyboard.client = client
        wireCallbacks()
        // Forward nested object changes so SwiftUI views observing the model refresh.
        transformState.objectWillChange
            .sink { [weak self] _ in self?.objectWillChange.send() }
            .store(in: &cancellables)
    }

    // MARK: - Wiring

    private func wireCallbacks() {
        client.onStateChange = { [weak self] state in
            DispatchQueue.main.async { self?.handleStateChange(state) }
        }

        client.onHello = { [weak self] hello in
            DispatchQueue.main.async { self?.handleHello(hello) }
        }

        client.onPrivacyCurtainState = { [weak self] enabled in
            DispatchQueue.main.async { self?.privacyCurtainEnabled = enabled }
        }

        client.onDisplayProfileState = { [weak self] ok, message in
            DispatchQueue.main.async {
                guard let self else { return }
                let wasWaiting = self.waitingForInitialDisplayProfile
                self.waitingForInitialDisplayProfile = false
                self.displayProfileInFlight = false
                self.displayProfileFallbackWorkItem?.cancel()
                self.displayProfileFallbackWorkItem = nil
                if !ok && !message.isEmpty {
                    self.showBanner(message)
                }
                if wasWaiting && self.connectionState.isConnected {
                    self.applyStreamConfig()
                    self.client.sendRequestKeyFrame(displayIndex: nil)
                }
            }
        }

        client.onVersionMismatch = { [weak self] msg in
            DispatchQueue.main.async {
                guard let self else { return }
                // A protocol mismatch will not heal by reconnecting.
                self.lastError = msg
                self.endSession(reason: msg)
            }
        }

        client.onVideoPacket = { [weak self] packet in
            self?.rendererHub.enqueue(packet)
        }

        client.onDownlinkAudio = { [weak self] adpcm in
            self?.audioEngine.enqueueDownlinkADPCM(adpcm)
        }

        client.onStatsUpdate = { [weak self] kbps, fps, rtt in
            DispatchQueue.main.async {
                guard let self else { return }
                self.bandwidthKBps = kbps
                self.currentFPS = fps
                self.rttMs = rtt
            }
        }

        rendererHub.onRequestKeyFrame = { [weak self] displayIdx in
            self?.client.sendRequestKeyFrame(displayIndex: displayIdx)
        }

        rendererHub.onResolutionSummaryChange = { [weak self] summary in
            guard let self, self.transformState.activeResolutionText != summary else { return }
            self.transformState.activeResolutionText = summary
        }

        rendererHub.onFirstFrame = { [weak self] in
            guard let self, !self.transformState.hasRenderedFrame else { return }
            self.transformState.hasRenderedFrame = true
        }

        audioEngine.onUplinkADPCM = { [weak self] adpcm in
            self?.client.sendUplinkAudio(adpcmPayload: adpcm)
        }

        audioEngine.onMicLevelChange = { [weak self] speaking in
            DispatchQueue.main.async {
                guard let self, self.micSpeaking != speaking else { return }
                self.micSpeaking = speaking
            }
        }

        audioEngine.onAudioStoppedBySystem = { [weak self] message in
            self?.showBanner(message)
        }
    }

    private func handleStateChange(_ state: ConnectionState) {
        connectionState = state
        switch state {
        case .connecting:
            hasAppliedAutoPrivacyCurtainForSession = false
            hasAppliedAutoDisplayProfileForSession = false
            waitingForInitialDisplayProfile = false
            displayProfileFallbackWorkItem?.cancel()
            displayProfileFallbackWorkItem = nil
        case .waiting(let msg):
            if !hasConnectedThisSession {
                showBanner(msg)
            }
        case .connected:
            hasConnectedThisSession = true
            reconnectAttempt = 0
            lastError = nil
            updateIdleTimer()
        case .failed(let msg):
            cleanupConnectionState()
            handleConnectionLoss(message: msg)
        case .disconnected:
            cleanupConnectionState()
            if sessionActive {
                handleConnectionLoss(message: "连接已断开")
            }
        }
    }

    private func handleHello(_ hello: ServerHelloInfo) {
        let prevInfo = serverInfo
        let topologyChanged = prevInfo != nil && (
            prevInfo?.displays != hello.displays || prevInfo?.desktopBounds != hello.desktopBounds
        )
        serverInfo = hello
        activeDisplayProfile = Self.inferDisplayProfile(from: hello)

        if !hello.accessibilityGranted {
            showBanner("Mac 端未授予「辅助功能」权限，无法控制鼠标键盘")
        } else if !hello.screenRecordingGranted {
            showBanner("Mac 端未授予「屏幕录制」权限，无法投屏")
        }

        if preferences.autoPrivacyCurtainOnConnect && !hasAppliedAutoPrivacyCurtainForSession {
            hasAppliedAutoPrivacyCurtainForSession = true
            privacyCurtainEnabled = true
            if !hello.privacyCurtain {
                client.sendPrivacyCurtain(enabled: true)
            }
        } else {
            privacyCurtainEnabled = hello.privacyCurtain
        }

        if preferences.autoDisplayProfileOnConnect && !hasAppliedAutoDisplayProfileForSession {
            hasAppliedAutoDisplayProfileForSession = true
            let target: RemoteDisplayProfile = interfaceIsPortrait ? .portrait720p : .landscape720p
            let alreadyApplied: Bool = {
                guard hello.displays.count <= 1 else { return false }
                switch target {
                case .landscape720p: return hello.desktopWidth == 1280 && hello.desktopHeight == 720
                case .portrait720p: return hello.desktopWidth == 720 && hello.desktopHeight == 1280
                case .portrait1080p: return hello.desktopWidth == 1080 && hello.desktopHeight == 1920
                }
            }()
            if !alreadyApplied {
                activeDisplayProfile = target
                client.sendApplyDisplayProfile(target.rawValue)
                waitingForInitialDisplayProfile = true
                displayProfileInFlight = true
                displayProfileFallbackWorkItem?.cancel()
                let fallback = DispatchWorkItem { [weak self] in
                    guard let self, self.waitingForInitialDisplayProfile else { return }
                    self.waitingForInitialDisplayProfile = false
                    self.displayProfileInFlight = false
                    self.displayProfileFallbackWorkItem = nil
                    self.applyStreamConfig()
                }
                displayProfileFallbackWorkItem = fallback
                DispatchQueue.main.asyncAfter(deadline: .now() + 2.5, execute: fallback)
                return
            }
        }

        if topologyChanged {
            waitingForInitialDisplayProfile = false
            displayProfileFallbackWorkItem?.cancel()
            displayProfileFallbackWorkItem = nil
            rendererHub.resetAll()
            transformState.hasRenderedFrame = false
            applyStreamConfig()
            client.sendRequestKeyFrame(displayIndex: nil)
        } else if !waitingForInitialDisplayProfile {
            applyStreamConfig()
        }
    }

    private func cleanupConnectionState() {
        audioEngine.stopAll()
        micAlwaysOn = false
        micPttPressed = false
        micSpeaking = false
        downlinkAudioEnabled = false
        bandwidthKBps = 0
        currentFPS = 0
        rttMs = nil
        privacyCurtainEnabled = false
        displayProfileInFlight = false
        hasAppliedAutoPrivacyCurtainForSession = false
        hasAppliedAutoDisplayProfileForSession = false
        waitingForInitialDisplayProfile = false
        displayProfileFallbackWorkItem?.cancel()
        displayProfileFallbackWorkItem = nil
        keyboard.releaseAllHeld()
        keyboard.clearSticky()
        viewportCommands?.cancelGestures()
        transformState.zoomScale = 1.0
        transformState.roiActive = false
        transformState.activeResolutionText = ""
        transformState.hasRenderedFrame = false
        rendererHub.resetAll()
        resetZoomTrigger += 1
        updateIdleTimer()
    }

    private func handleConnectionLoss(message: String) {
        guard sessionActive else { return }
        if !hasConnectedThisSession {
            // Never reached the server: return to the host list with the reason.
            lastError = message
            endSession(reason: message)
            return
        }
        guard preferences.autoReconnect, !isInBackground else {
            if !preferences.autoReconnect {
                lastError = message
                endSession(reason: message)
            }
            return
        }
        scheduleReconnect()
    }

    private func scheduleReconnect() {
        reconnectWorkItem?.cancel()
        reconnectAttempt += 1
        if reconnectAttempt > 8 {
            lastError = "多次重连失败，请检查网络与 Mac 端服务"
            endSession(reason: lastError)
            return
        }
        let delay = min(pow(2.0, Double(reconnectAttempt - 1)), 10.0)
        let work = DispatchWorkItem { [weak self] in
            guard let self, self.sessionActive, !self.connectionState.isConnected, let profile = self.activeProfile else { return }
            self.rendererHub.resetAll()
            self.client.connect(host: profile.host, port: profile.port)
        }
        reconnectWorkItem = work
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
    }

    // MARK: - Persistence

    private func loadSavedState() {
        let defaults = UserDefaults.standard
        if let data = defaults.data(forKey: profilesKey),
           let decoded = try? JSONDecoder().decode([HostProfile].self, from: data) {
            profiles = decoded
        }
        if let data = defaults.data(forKey: settingsKey),
           let decoded = try? JSONDecoder().decode(StreamSettings.self, from: data) {
            streamSettings = decoded
        }
        if let data = defaults.data(forKey: preferencesKey),
           let decoded = try? JSONDecoder().decode(UserPreferences.self, from: data) {
            preferences = decoded
        }
    }

    private func saveProfiles() {
        if let data = try? JSONEncoder().encode(profiles) {
            UserDefaults.standard.set(data, forKey: profilesKey)
        }
    }

    private func saveStreamSettings() {
        if let data = try? JSONEncoder().encode(streamSettings) {
            UserDefaults.standard.set(data, forKey: settingsKey)
        }
    }

    private func savePreferences() {
        if let data = try? JSONEncoder().encode(preferences) {
            UserDefaults.standard.set(data, forKey: preferencesKey)
        }
        updateIdleTimer()
    }

    // MARK: - Host profiles

    var sortedProfiles: [HostProfile] {
        profiles.sorted { a, b in
            switch (a.lastConnectedAt, b.lastConnectedAt) {
            case let (x?, y?): return x > y
            case (_?, nil): return true
            case (nil, _?): return false
            default: return a.name.localizedStandardCompare(b.name) == .orderedAscending
            }
        }
    }

    func upsertProfile(_ profile: HostProfile) {
        if let idx = profiles.firstIndex(where: { $0.id == profile.id }) {
            profiles[idx] = profile
        } else {
            profiles.append(profile)
        }
        saveProfiles()
    }

    func deleteProfile(_ profile: HostProfile) {
        profiles.removeAll { $0.id == profile.id }
        saveProfiles()
    }

    /// Validates `host[:port]` input; returns nil on success or an error message.
    static func validate(host: String, port: String) -> String? {
        let h = host.trimmingCharacters(in: .whitespacesAndNewlines)
        if h.isEmpty { return "请输入 Mac 的 IP 地址或主机名" }
        if h.contains(" ") || h.contains("/") { return "主机地址格式不正确" }
        guard let p = Int(port.trimmingCharacters(in: .whitespacesAndNewlines)), (1...65535).contains(p) else {
            return "端口需为 1–65535"
        }
        return nil
    }

    /// Splits pasted "192.168.1.100:8765" into host and port.
    static func splitHostPort(_ raw: String) -> (host: String, port: String?) {
        var text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if text.hasPrefix("ws://") { text.removeFirst(5) }
        if let colon = text.lastIndex(of: ":"), !text.contains("]"), text.filter({ $0 == ":" }).count == 1 {
            let host = String(text[..<colon])
            let port = String(text[text.index(after: colon)...])
            if Int(port) != nil { return (host, port) }
        }
        return (text, nil)
    }

    // MARK: - Session lifecycle

    func connect(to profile: HostProfile) {
        var updated = profile
        updated.lastConnectedAt = Date()
        upsertProfile(updated)
        activeProfile = updated
        lastError = nil
        statusBanner = nil
        reconnectAttempt = 0
        hasConnectedThisSession = false
        reconnectWorkItem?.cancel()
        sessionActive = true
        rendererHub.resetAll()
        transformState.hasRenderedFrame = false
        client.connect(host: updated.host, port: updated.port)
    }

    func disconnect() {
        endSession(reason: nil)
    }

    private func endSession(reason: String?) {
        reconnectWorkItem?.cancel()
        reconnectWorkItem = nil
        let wasConnected = connectionState.isConnected
        sessionActive = false
        if wasConnected {
            keyboard.releaseAllHeld()
            client.sendReleaseAll()
            if transformState.roiActive {
                client.sendSetRoi(active: false, displayIndex: 0, rect: CGRect(x: 0, y: 0, width: 1, height: 1))
            }
        }
        softKeyboardRequested = false
        client.disconnect()
        serverInfo = nil
        hasConnectedThisSession = false
        reconnectAttempt = 0
        if let reason, !reason.isEmpty {
            showBanner(reason)
        }
        updateIdleTimer()
    }

    func retryNow() {
        guard sessionActive, let profile = activeProfile else { return }
        reconnectWorkItem?.cancel()
        reconnectAttempt = 0
        rendererHub.resetAll()
        client.connect(host: profile.host, port: profile.port)
    }

    func handleScenePhase(_ phase: ScenePhase) {
        switch phase {
        case .active:
            let wasBackground = isInBackground
            isInBackground = false
            updateIdleTimer()
            guard sessionActive, wasBackground else { return }
            if connectionState.isConnected {
                applyStreamConfig()
                client.sendRequestKeyFrame(displayIndex: nil)
            } else if preferences.autoReconnect {
                retryNow()
            }
        case .inactive:
            // Control Center / app switcher: never leave keys or buttons stuck on the Mac.
            if sessionActive && connectionState.isConnected {
                viewportCommands?.cancelGestures()
                keyboard.releaseAllHeld()
                client.sendReleaseAll()
            }
        case .background:
            isInBackground = true
            UIApplication.shared.isIdleTimerDisabled = false
            guard sessionActive, connectionState.isConnected else { return }
            setPushToTalk(pressed: false)
            if preferences.pauseVideoInBackground {
                // Keep the socket (and downlink audio, if on) alive but stop paying for video.
                client.sendStreamConfig(screen: false, downlinkAudio: downlinkAudioEnabled, settings: streamSettings)
            }
        @unknown default:
            break
        }
    }

    private func updateIdleTimer() {
        let keepAwake = preferences.keepScreenAwake && sessionActive && connectionState.isConnected && !isInBackground
        if UIApplication.shared.isIdleTimerDisabled != keepAwake {
            UIApplication.shared.isIdleTimerDisabled = keepAwake
        }
    }

    // MARK: - Stream & display

    func applyStreamConfig() {
        saveStreamSettings()
        guard connectionState.isConnected else { return }
        client.sendStreamConfig(screen: !isInBackground || !preferences.pauseVideoInBackground,
                                downlinkAudio: downlinkAudioEnabled,
                                settings: streamSettings)
    }

    func applyPreset(_ preset: StreamPreset) {
        streamSettings = preset.settings
        applyStreamConfig()
        showBanner("画质：\(preset.title)")
    }

    func setShowsCursor(_ shows: Bool) {
        streamSettings.showsCursor = shows
        applyStreamConfig()
    }

    func applyDisplayProfile(_ profile: RemoteDisplayProfile) {
        guard connectionState.isConnected else { return }
        hasAppliedAutoDisplayProfileForSession = true
        activeDisplayProfile = profile
        displayProfileInFlight = true
        client.sendApplyDisplayProfile(profile.rawValue)
        showBanner("正在切换 Mac 显示：\(profile.title)")
    }

    private static func inferDisplayProfile(from hello: ServerHelloInfo) -> RemoteDisplayProfile {
        if hello.desktopWidth >= hello.desktopHeight { return .landscape720p }
        return hello.desktopWidth >= 1080 ? .portrait1080p : .portrait720p
    }

    func resetZoom() {
        resetZoomTrigger += 1
    }

    func requestKeyFrame() {
        client.sendRequestKeyFrame(displayIndex: nil)
    }

    // MARK: - Audio

    func toggleDownlinkAudio() {
        downlinkAudioEnabled.toggle()
        if downlinkAudioEnabled {
            audioEngine.startDownlinkPlayback()
        } else {
            audioEngine.stopDownlinkPlayback()
        }
        applyStreamConfig()
    }

    private func handleMicStartFailure(_ result: MicCaptureStartResult) {
        switch result {
        case .started:
            break
        case .permissionDenied:
            showBanner("麦克风权限未授予，请在 设置 → Mac Remote 中开启")
        case .noInputDevice:
            showBanner("未检测到可用的麦克风")
        case .engineError(let message):
            showBanner("麦克风启动失败：\(message)")
        }
    }

    func toggleMicAlwaysOn() {
        if micAlwaysOn {
            micAlwaysOn = false
            if !micPttPressed {
                audioEngine.stopUplinkCapture()
            }
            return
        }
        audioEngine.startUplinkCapture { [weak self] result in
            guard let self else { return }
            if case .started = result {
                self.micAlwaysOn = true
            } else {
                self.handleMicStartFailure(result)
            }
        }
    }

    func setPushToTalk(pressed: Bool) {
        guard pressed != micPttPressed else { return }
        micPttPressed = pressed
        if pressed {
            guard !micAlwaysOn else { return }
            audioEngine.startUplinkCapture { [weak self] result in
                guard let self else { return }
                if case .started = result {
                    // Released before the engine finished starting.
                    if !self.micPttPressed && !self.micAlwaysOn {
                        self.audioEngine.stopUplinkCapture()
                    }
                    return
                }
                self.micPttPressed = false
                self.handleMicStartFailure(result)
            }
        } else if !micAlwaysOn {
            audioEngine.stopUplinkCapture()
        }
    }

    // MARK: - Remote actions

    func togglePrivacyCurtain() {
        let next = !privacyCurtainEnabled
        privacyCurtainEnabled = next
        client.sendPrivacyCurtain(enabled: next)
    }

    func lockRemoteScreen() {
        keyboard.releaseAllHeld()
        client.sendLockScreen()
        showBanner("已发送锁定 Mac 指令")
    }

    func sendRemoteKey(_ code: String, modifiers: [String] = []) {
        keyboard.sendKey(code, modifiers: modifiers)
    }

    func sendComposedText(_ text: String) {
        guard !text.isEmpty else { return }
        client.sendText(text)
        if preferences.sendEnterAfterCompose {
            client.sendKey(code: "enter", modifiers: [])
        }
    }

    func releaseAllInputs() {
        keyboard.releaseAllHeld()
        keyboard.clearSticky()
        client.sendReleaseAll()
        showBanner("已重置远端所有按键状态")
    }

    func toggleSoftKeyboard() {
        softKeyboardRequested.toggle()
    }

    func reclaimKeyboardFocus() {
        viewportCommands?.reclaimKeyboardFocus()
    }

    func showBanner(_ message: String) {
        statusBanner = message
        bannerClearWorkItem?.cancel()
        let item = DispatchWorkItem { [weak self] in
            self?.statusBanner = nil
        }
        bannerClearWorkItem = item
        DispatchQueue.main.asyncAfter(deadline: .now() + 3.5, execute: item)
    }
}
