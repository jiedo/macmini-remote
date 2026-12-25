import Foundation
import SwiftUI
import UIKit
import AVFoundation
import Network
import SSHTunnelKit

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
    /// What the current attempt is waiting for, when there is more to say than the address.
    @Published private(set) var connectingDetail: String?

    // Stream
    @Published var streamSettings = StreamPreset.sharp.settings
    @Published var privacyCurtainEnabled = false
    /// Nil while the Mac shows a layout that is not one of the remote profiles.
    @Published var activeDisplayProfile: RemoteDisplayProfile?
    @Published var displayProfileInFlight = false

    // Audio
    @Published var downlinkAudioEnabled = false
    @Published var micAlwaysOn = false
    @Published private(set) var voiceKeyState: VoiceKeyController.State = .idle

    // Input & UI
    @Published var preferences = UserPreferences() {
        didSet { if preferences != oldValue { savePreferences() } }
    }
    @Published var softKeyboardRequested = false
    @Published var softKeyboardVisible = false {
        didSet { if !softKeyboardVisible { softKeyboardRequested = false } }
    }
    @Published var resetZoomTrigger = 0
    /// Picks the matching Mac display profile. Read from the scene because on a fast network the server's
    /// hello arrives before the session view has been laid out.
    private var interfaceIsPortrait: Bool {
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        guard let window = scenes.flatMap(\.windows).first(where: \.isKeyWindow) ?? scenes.first?.windows.first else {
            return true
        }
        return window.bounds.height > window.bounds.width
    }

    let client = RemoteClient()
    let rendererHub = VideoRendererHub()
    let audioEngine = AudioEngine()
    /// Observed directly by the views that need it; never forwarded into this model's objectWillChange.
    let transformState = ViewportTransformState()
    let liveStats = SessionLiveStats()
    let keyboard = KeyboardForwarder()
    let voiceKey = VoiceKeyController()
    var viewportCommands: ViewportCommands?

    private let profilesKey = "com.macminiremote.ios.profiles.v1"
    private let settingsKey = "com.macminiremote.ios.streamSettings.v2"
    private let preferencesKey = "com.macminiremote.ios.preferences.v1"

    private var hasAppliedAutoPrivacyCurtainForSession = false
    private var hasAppliedAutoDisplayProfileForSession = false
    private var hasAppliedAutoDownlinkAudioForSession = false
    private var waitingForInitialDisplayProfile = false
    private var displayProfileFallbackWorkItem: DispatchWorkItem?
    private lazy var reconnect = ReconnectScheduler { [weak self] in self?.openLink() }
    private let pathMonitor = NWPathMonitor()
    private var lastPathSignature: String?
    /// What to put back once a dropped link is up again; the server resets it for every new connection.
    private struct SessionResume {
        let privacyCurtain: Bool
        let downlinkAudio: Bool
    }
    private var sessionResume: SessionResume?
    /// Display profile chosen for this session, automatically or by the user.
    private var sessionDisplayProfile: RemoteDisplayProfile?
    private var voiceKeyWantsMic = false
    private var voiceKeyFnDown = false
    private var bannerClearWorkItem: DispatchWorkItem?
    private var hasConnectedThisSession = false
    private var isInBackground = false
    private var tunnel: SSHTunnel?
    /// Why the Mac refused to open the service port, reported just before the client connection fails.
    private var tunnelForwardError: String?
    /// True from opening a link until its loss was handled; tunnel and client both report the same loss.
    private var linkOpen = false
    /// Hosts whose public key was offered over the current link, by that key.
    private var offeredKeys: [String: UUID] = [:]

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

    var isReconnecting: Bool {
        sessionActive && hasConnectedThisSession && !connectionState.isConnected
    }

    init() {
        loadSavedState()
        keyboard.client = client
        wireCallbacks()
        wireVoiceKey()
        startPathMonitor()
    }

    deinit {
        pathMonitor.cancel()
    }

    // MARK: - Wiring

    private func wireVoiceKey() {
        voiceKey.prepareStart = { [weak self] in self?.prepareVoiceKey() ?? false }
        voiceKey.setFn = { [weak self] down in
            guard let self, down ? self.preferences.voiceKeyHoldsFn : self.voiceKeyFnDown else { return }
            self.voiceKeyFnDown = down
            self.client.sendKeyEvent(code: "fn", down: down)
        }
        voiceKey.setMic = { [weak self] on in self?.setVoiceKeyMic(on) }
        voiceKey.onStateChange = { [weak self] state in self?.voiceKeyState = state }
    }

    /// Reconnects as soon as the network is back instead of waiting out the backoff.
    private func startPathMonitor() {
        pathMonitor.pathUpdateHandler = { [weak self] path in
            let signature = path.status == .satisfied ? path.availableInterfaces.map(\.name).joined(separator: ",") : nil
            DispatchQueue.main.async { self?.handlePathChange(signature) }
        }
        pathMonitor.start(queue: DispatchQueue(label: "com.macminiremote.ios.path"))
    }

    private func handlePathChange(_ signature: String?) {
        defer { lastPathSignature = signature }
        guard signature != nil, signature != lastPathSignature, sessionActive, !isInBackground else { return }
        if connectionState.isConnected {
            // Wi-Fi <-> cellular: the old socket may be bound to an interface that is gone.
            client.probe(timeout: 3)
        } else {
            reconnect.retryIfWaiting()
        }
    }

    private func wireCallbacks() {
        client.onStateChange = { [weak self] state in
            DispatchQueue.main.async { self?.handleStateChange(state) }
        }

        client.onHello = { [weak self] hello in
            DispatchQueue.main.async { self?.handleHello(hello) }
        }

        client.onPrivacyCurtainState = { [weak self] enabled, verified in
            DispatchQueue.main.async { self?.privacyCurtainEnabled = enabled && verified }
        }

        client.onDisplayProfileState = { [weak self] ok, message in
            DispatchQueue.main.async {
                guard let self else { return }
                let wasWaiting = self.waitingForInitialDisplayProfile
                self.waitingForInitialDisplayProfile = false
                self.displayProfileInFlight = false
                self.displayProfileFallbackWorkItem?.cancel()
                self.displayProfileFallbackWorkItem = nil
                if !ok {
                    self.sessionDisplayProfile = nil
                    self.activeDisplayProfile = self.serverInfo.flatMap(Self.inferDisplayProfile)
                    if !message.isEmpty {
                        self.showBanner(message)
                    }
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

        client.onSessionReplaced = { [weak self] msg in
            DispatchQueue.main.async {
                guard let self else { return }
                self.lastError = msg
                self.endSession(reason: msg)
            }
        }

        client.onKeyAuthorizationState = { [weak self] state in
            DispatchQueue.main.async { self?.handleKeyAuthorization(state) }
        }

        client.onVideoPacket = { [weak self] packet in
            self?.rendererHub.enqueue(packet)
        }

        client.onDownlinkAudio = { [weak self] adpcm in
            self?.audioEngine.enqueueDownlinkADPCM(adpcm)
        }

        client.onStatsUpdate = { [weak self] kbps, fps, rtt in
            DispatchQueue.main.async {
                guard let stats = self?.liveStats else { return }
                stats.bandwidthKBps = kbps
                stats.currentFPS = fps
                stats.rttMs = rtt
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
                guard let stats = self?.liveStats, stats.micSpeaking != speaking else { return }
                stats.micSpeaking = speaking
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
            // A failure of the previous link may have scheduled a retry just before this attempt started.
            reconnect.cancelPending()
        case .waiting(let msg):
            if !hasConnectedThisSession {
                showBanner(msg)
            }
        case .connected:
            hasConnectedThisSession = true
            connectingDetail = nil
            reconnect.linkUp()
            reconnectAttempt = 0
            lastError = nil
            updateIdleTimer()
            offerSSHKeys()
        case .failed(let msg):
            handleConnectionLoss(message: tunnelForwardError ?? msg)
        case .disconnected:
            handleConnectionLoss(message: tunnelForwardError ?? "连接已断开")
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

        let resume = sessionResume
        sessionResume = nil
        let serverCurtainVerified = hello.privacyCurtain && hello.privacyCurtainVerified
        let isSshSession = (activeProfile?.ssh != nil) || hello.isSSHConnection
        privacyCurtainEnabled = serverCurtainVerified
        if let resume {
            if resume.privacyCurtain && !serverCurtainVerified {
                client.sendPrivacyCurtain(enabled: true)
            } else if !resume.privacyCurtain && !isSshSession && hello.privacyCurtain {
                client.sendPrivacyCurtain(enabled: false)
            }
            if resume.downlinkAudio && !downlinkAudioEnabled {
                downlinkAudioEnabled = true
                audioEngine.startDownlinkPlayback()
            }
        } else {
            if isSshSession && preferences.autoPrivacyCurtainOnConnect && !hasAppliedAutoPrivacyCurtainForSession {
                hasAppliedAutoPrivacyCurtainForSession = true
                if !serverCurtainVerified {
                    client.sendPrivacyCurtain(enabled: true)
                }
            }
            if preferences.autoPlayMacAudioOnConnect && !hasAppliedAutoDownlinkAudioForSession {
                hasAppliedAutoDownlinkAudioForSession = true
                if !downlinkAudioEnabled {
                    downlinkAudioEnabled = true
                    audioEngine.startDownlinkPlayback()
                }
            }
        }

        var targetProfile: RemoteDisplayProfile?
        if resume != nil {
            targetProfile = sessionDisplayProfile
        } else if preferences.autoDisplayProfileOnConnect && !hasAppliedAutoDisplayProfileForSession {
            hasAppliedAutoDisplayProfileForSession = true
            targetProfile = interfaceIsPortrait ? .portrait720p : .landscape720p
            sessionDisplayProfile = targetProfile
        }
        if let targetProfile, !targetProfile.matches(hello) {
            requestInitialDisplayProfile(targetProfile)
            return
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
            if resume != nil {
                viewportCommands?.resyncRoi()
            }
        }
    }

    /// Video starts only after the Mac has switched, so the first frame already has the final layout.
    private func requestInitialDisplayProfile(_ profile: RemoteDisplayProfile) {
        activeDisplayProfile = profile
        client.sendApplyDisplayProfile(profile.rawValue)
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
    }

    /// Stops everything that only makes sense while the link is up; the last frame and zoom stay.
    private func closeLinkState() {
        voiceKey.abort()
        audioEngine.stopAll()
        micAlwaysOn = false
        downlinkAudioEnabled = false
        liveStats.reset()
        displayProfileInFlight = false
        waitingForInitialDisplayProfile = false
        displayProfileFallbackWorkItem?.cancel()
        displayProfileFallbackWorkItem = nil
        keyboard.releaseAllHeld()
        keyboard.clearSticky()
        viewportCommands?.cancelGestures()
        rendererHub.resetDecoders()
        updateIdleTimer()
    }

    private func clearSessionState() {
        privacyCurtainEnabled = false
        activeDisplayProfile = nil
        sessionResume = nil
        sessionDisplayProfile = nil
        hasConnectedThisSession = false
        hasAppliedAutoPrivacyCurtainForSession = false
        hasAppliedAutoDisplayProfileForSession = false
        hasAppliedAutoDownlinkAudioForSession = false
        transformState.zoomScale = 1.0
        transformState.roiActive = false
        transformState.activeResolutionText = ""
        transformState.hasRenderedFrame = false
        rendererHub.resetAll()
        resetZoomTrigger += 1
    }

    private func handleConnectionLoss(message: String) {
        guard sessionActive, linkOpen else { return }
        linkOpen = false
        closeTunnel()
        guard hasConnectedThisSession, preferences.autoReconnect else {
            // Never reached the server, or retries are off: return to the host list with the reason.
            lastError = message
            endSession(reason: message)
            return
        }
        // Without a hello nothing was negotiated yet, so the next link starts like a first connection.
        if sessionResume == nil, serverInfo != nil {
            sessionResume = SessionResume(privacyCurtain: privacyCurtainEnabled, downlinkAudio: downlinkAudioEnabled)
        }
        closeLinkState()
        // In the background iOS may suspend us at any time; returning to the foreground retries at once.
        guard !isInBackground else { return }
        reconnect.schedule()
        reconnectAttempt = reconnect.attempt
    }

    private func openLink() {
        guard sessionActive, let profile = activeProfile else { return }
        reconnectAttempt = reconnect.attempt
        closeTunnel()
        linkOpen = true
        if let ssh = profile.ssh {
            openTunnel(to: profile, ssh: ssh)
        } else {
            client.connect(host: profile.host, port: profile.port)
        }
    }

    // MARK: - SSH tunnel

    private func openTunnel(to profile: HostProfile, ssh: SSHSettings) {
        client.abandon()
        handleStateChange(.connecting)
        guard let credential = SSHCredentialStore.load(for: profile.id) else {
            failPermanently("未找到「\(profile.name)」的 SSH 私钥，请编辑主机重新导入")
            return
        }
        connectingDetail = "正在建立 SSH 隧道"
        tunnel = SSHTunnel(SSHTunnelConfiguration(
            host: profile.host, port: ssh.port, username: ssh.username, privateKey: credential.privateKey,
            passphrase: credential.passphrase, remotePort: profile.port, expectedFingerprint: ssh.hostFingerprint
        )) { [weak self] event in
            self?.handleTunnelEvent(event)
        }
    }

    private func handleTunnelEvent(_ event: SSHTunnelEvent) {
        guard let profile = activeProfile else { return }
        switch event {
        case .hostFingerprint(let fingerprint):
            pinHostFingerprint(fingerprint, for: profile)
        case .ready(let localPort):
            connectingDetail = "SSH 已连接，正在连接 Mac 服务"
            client.connect(host: "127.0.0.1", port: localPort)
        case .forwardFailed(let detail):
            tunnelForwardError = SSHErrorText.describeForwardFailure(detail, servicePort: profile.port)
        case .closed(let reason, let permanent):
            client.abandon()
            let message = SSHErrorText.describe(reason)
            if permanent {
                failPermanently(message)
            } else {
                connectionState = .failed(message)
                handleConnectionLoss(message: message)
            }
        }
    }

    /// Trust on first use: later connections must present the same host key.
    private func pinHostFingerprint(_ fingerprint: String, for profile: HostProfile) {
        guard var saved = profiles.first(where: { $0.id == profile.id }), saved.ssh?.hostFingerprint.isEmpty == true else {
            return
        }
        saved.ssh?.hostFingerprint = fingerprint
        upsertProfile(saved)
        activeProfile = saved
    }

    // MARK: - SSH key authorization

    /// Offers newly generated keys to a Mac reached directly; the user approves them there.
    private func offerSSHKeys() {
        offeredKeys = [:]
        guard let active = activeProfile else { return }
        if active.ssh != nil {
            // The login just worked, so there is nothing left to ask for.
            finishAuthorizationRequest(for: active.id)
            return
        }
        for profile in profiles where profile.ssh?.requestsAuthorization == true {
            guard let publicKey = SSHCredentialStore.load(for: profile.id)?.barePublicKey else { continue }
            offeredKeys[publicKey] = profile.id
            client.sendAuthorizeKey(publicKey, device: UIDevice.current.name)
        }
    }

    private func handleKeyAuthorization(_ state: KeyAuthorizationState) {
        guard let id = offeredKeys[state.publicKey] else { return }
        if state.state == "authorized" || state.state == "rejected" {
            finishAuthorizationRequest(for: id)
        }
        if !state.message.isEmpty { showBanner(state.message) }
    }

    private func finishAuthorizationRequest(for id: UUID) {
        guard var saved = profiles.first(where: { $0.id == id }), saved.ssh?.requestsAuthorization == true else { return }
        saved.ssh?.requestsAuthorization = nil
        upsertProfile(saved)
        if activeProfile?.id == id { activeProfile = saved }
    }

    /// For failures that retrying cannot fix.
    private func failPermanently(_ message: String) {
        lastError = message
        endSession(reason: message)
    }

    private func closeTunnel(after delay: TimeInterval = 0) {
        tunnel?.stop(after: delay)
        tunnel = nil
        tunnelForwardError = nil
        connectingDetail = nil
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

    /// Saves a host from the editor together with its SSH key; nil removes a stored key.
    func saveProfile(_ profile: HostProfile, credential: SSHCredential?) {
        if let credential {
            do {
                try SSHCredentialStore.save(credential, for: profile.id)
            } catch {
                showBanner("SSH 私钥无法存入钥匙串：\(error.localizedDescription)")
                return
            }
        } else {
            SSHCredentialStore.delete(for: profile.id)
        }
        upsertProfile(profile)
    }

    func deleteProfile(_ profile: HostProfile) {
        profiles.removeAll { $0.id == profile.id }
        SSHCredentialStore.delete(for: profile.id)
        saveProfiles()
    }

    /// Validates `host[:port]` input; returns nil on success or an error message.
    static func validate(host: String, port: String) -> String? {
        let h = host.trimmingCharacters(in: .whitespacesAndNewlines)
        if h.isEmpty { return "请输入 Mac 的 IP 地址或主机名" }
        if h.contains(" ") || h.contains("/") || h.contains("@") { return "主机地址格式不正确" }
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
        reconnect.reset()
        clearSessionState()
        sessionActive = true
        openLink()
    }

    func disconnect() {
        endSession(reason: nil)
    }

    private func endSession(reason: String?) {
        reconnect.reset()
        let wasConnected = connectionState.isConnected
        sessionActive = false
        closeLinkState()
        if wasConnected {
            client.sendReleaseAll()
            if transformState.roiActive {
                client.sendSetRoi(active: false, displayIndex: 0, rect: CGRect(x: 0, y: 0, width: 1, height: 1))
            }
        }
        softKeyboardRequested = false
        linkOpen = false
        client.disconnect()
        // The release messages above still have to pass through the tunnel.
        closeTunnel(after: wasConnected ? 0.3 : 0)
        serverInfo = nil
        clearSessionState()
        reconnectAttempt = 0
        if let reason, !reason.isEmpty {
            showBanner(reason)
        }
        updateIdleTimer()
    }

    func retryNow() {
        guard sessionActive, !connectionState.isConnected else { return }
        reconnect.retryNow()
    }

    func handleScenePhase(_ phase: ScenePhase) {
        switch phase {
        case .active:
            let wasBackground = isInBackground
            isInBackground = false
            updateIdleTimer()
            guard sessionActive, wasBackground else { return }
            if connectionState.isConnected {
                client.probe(timeout: 3)
                applyStreamConfig()
                client.sendRequestKeyFrame(displayIndex: nil)
            } else if preferences.autoReconnect {
                retryNow()
            }
        case .inactive:
            // Control Center / app switcher: never leave keys or buttons stuck on the Mac.
            if sessionActive && connectionState.isConnected {
                voiceKey.abort()
                viewportCommands?.cancelGestures()
                keyboard.releaseAllHeld()
                client.sendReleaseAll()
            }
        case .background:
            isInBackground = true
            UIApplication.shared.isIdleTimerDisabled = false
            guard sessionActive, connectionState.isConnected else { return }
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
        updateStreamSettings {
            let showsCursor = $0.showsCursor
            $0 = preset.settings
            $0.showsCursor = showsCursor
        }
        showBanner("画质：\(preset.title)")
    }

    func updateStreamSettings(_ change: (inout StreamSettings) -> Void) {
        var next = streamSettings
        change(&next)
        guard next != streamSettings else { return }
        streamSettings = next
        applyStreamConfig()
    }

    func setShowsCursor(_ shows: Bool) {
        updateStreamSettings { $0.showsCursor = shows }
    }

    func applyDisplayProfile(_ profile: RemoteDisplayProfile) {
        guard connectionState.isConnected else { return }
        hasAppliedAutoDisplayProfileForSession = true
        activeDisplayProfile = profile
        sessionDisplayProfile = profile
        displayProfileInFlight = true
        client.sendApplyDisplayProfile(profile.rawValue)
        showBanner("正在切换 Mac 显示：\(profile.title)")
    }

    private static func inferDisplayProfile(from hello: ServerHelloInfo) -> RemoteDisplayProfile? {
        RemoteDisplayProfile.allCases.first { $0.matches(hello) }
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
            if !voiceKeyWantsMic {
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

    private func prepareVoiceKey() -> Bool {
        guard connectionState.isConnected else { return false }
        switch AVAudioApplication.shared.recordPermission {
        case .granted:
            return true
        case .denied:
            handleMicStartFailure(.permissionDenied)
        default:
            // The permission dialog swallows the release event, so this press only asks for access.
            AudioEngine.requestMicrophonePermission { [weak self] granted in
                if granted {
                    self?.showBanner("麦克风已授权，请再次按住语音键")
                } else {
                    self?.handleMicStartFailure(.permissionDenied)
                }
            }
        }
        return false
    }

    private func setVoiceKeyMic(_ on: Bool) {
        voiceKeyWantsMic = on
        guard !micAlwaysOn else { return }
        guard on else {
            audioEngine.stopUplinkCapture()
            return
        }
        audioEngine.startUplinkCapture { [weak self] result in
            guard let self else { return }
            if case .started = result {
                // Released before the engine finished starting.
                if !self.voiceKeyWantsMic && !self.micAlwaysOn {
                    self.audioEngine.stopUplinkCapture()
                }
                return
            }
            self.voiceKey.abort()
            self.handleMicStartFailure(result)
        }
    }

    // MARK: - Remote actions

    func togglePrivacyCurtain() {
        let next = !privacyCurtainEnabled
        // Wait for server-verified privacy_curtain_state instead of optimistically flipping local state.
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
