import Foundation
import SwiftUI
import AppKit
import Combine

@MainActor
final class AppViewModel: ObservableObject {
    // Connection & Profiles
    @Published var profiles: [HostProfile] = []
    @Published var selectedProfileID: UUID?
    @Published var draftName: String = "Mac mini"
    @Published var draftHost: String = "192.168.1.100"
    @Published var draftPort: String = "8765"

    @Published var connectionState: ConnectionState = .disconnected
    @Published var serverInfo: ServerHelloInfo?
    @Published var statusBanner: String?

    // Display & Stream
    @Published var streamSettings: StreamSettings = StreamSettings()
    @Published var bandwidthKBps: Double = 0
    @Published var currentFPS: Int = 0
    @Published var rttMs: Int?
    @Published var privacyCurtainEnabled: Bool = false
    @Published var autoPrivacyCurtainOnConnect: Bool = true
    @Published var autoDisplayProfileOnConnect: Bool = true
    @Published var activeDisplayProfile: String = "remote_mirrored_720p"

    // Audio
    @Published var downlinkAudioEnabled: Bool = false
    @Published var micAlwaysOn: Bool = false
    @Published var micPttPressed: Bool = false
    @Published var micSpeaking: Bool = false

    // KVM & UI
    @Published var kvmCaptureEnabled: Bool = true
    @Published var systemShortcutInterceptEnabled: Bool = false
    @Published var accessibilityGranted: Bool = false
    @Published var isFullScreen: Bool = false
    @Published var resetZoomTrigger: Int = 0

    let client = RemoteClient()
    let rendererHub = VideoRendererHub()
    let audioEngine = AudioEngine()
    let transformState = ViewportTransformState()
    private let shortcutInterceptor = SystemShortcutInterceptor()

    private let profilesKey = "com.macminiclient.profiles.v1"
    private let settingsKey = "com.macminiclient.streamSettings.v1"
    private let autoPrivacyCurtainKey = "com.macminiclient.autoPrivacyCurtainOnConnect.v1"
    private let autoDisplayProfileKey = "com.macminiclient.autoDisplayProfileOnConnect.v1"
    private var hasAppliedAutoPrivacyCurtainForSession: Bool = false
    private var hasAppliedAutoDisplayProfileForSession: Bool = false
    private var waitingForInitialDisplayProfile: Bool = false
    private var displayProfileFallbackWorkItem: DispatchWorkItem?
    private var cancellables = Set<AnyCancellable>()
    private var bannerClearWorkItem: DispatchWorkItem?

    var renderDisplays: [RemoteDisplayInfo] {
        if let displays = serverInfo?.displays, !displays.isEmpty {
            return displays
        }
        let bounds = desktopBounds
        return [
            RemoteDisplayInfo(
                index: 0,
                name: "主屏",
                x: Int(bounds.origin.x),
                y: Int(bounds.origin.y),
                width: Int(bounds.width),
                height: Int(bounds.height)
            )
        ]
    }

    var desktopBounds: CGRect {
        serverInfo?.desktopBounds ?? CGRect(x: 0, y: 0, width: 1920, height: 1080)
    }

    var isMicActive: Bool {
        micAlwaysOn || micPttPressed
    }

    init() {
        loadSavedState()
        accessibilityGranted = SystemShortcutInterceptor.isAccessibilityGranted(prompt: false)
        wireCallbacks()
        observeAppLifecycle()
    }

    // MARK: - Setup

    private func wireCallbacks() {
        client.onStateChange = { [weak self] state in
            DispatchQueue.main.async {
                guard let self else { return }
                self.connectionState = state
                switch state {
                case .disconnected:
                    self.cleanupSessionState()
                case .failed(let msg):
                    self.cleanupSessionState()
                    self.showBanner(msg)
                case .connecting:
                    self.statusBanner = nil
                    self.hasAppliedAutoPrivacyCurtainForSession = false
                    self.hasAppliedAutoDisplayProfileForSession = false
                    self.waitingForInitialDisplayProfile = false
                    self.displayProfileFallbackWorkItem?.cancel()
                    self.displayProfileFallbackWorkItem = nil
                case .connected:
                    break
                }
            }
        }

        client.onHello = { [weak self] hello in
            DispatchQueue.main.async {
                guard let self else { return }
                let prevInfo = self.serverInfo
                let topologyChanged = prevInfo != nil && (
                    prevInfo?.displays != hello.displays ||
                    prevInfo?.desktopBounds != hello.desktopBounds
                )
                self.serverInfo = hello
                self.activeDisplayProfile = Self.inferDisplayProfile(from: hello)

                let serverCurtainVerified = hello.privacyCurtain && hello.privacyCurtainVerified
                self.privacyCurtainEnabled = serverCurtainVerified
                if hello.isSSHConnection && self.autoPrivacyCurtainOnConnect && !self.hasAppliedAutoPrivacyCurtainForSession {
                    self.hasAppliedAutoPrivacyCurtainForSession = true
                    if !serverCurtainVerified {
                        self.client.sendPrivacyCurtain(enabled: true)
                    }
                }

                if self.autoDisplayProfileOnConnect && !self.hasAppliedAutoDisplayProfileForSession {
                    self.hasAppliedAutoDisplayProfileForSession = true
                    if self.streamSettings.width != 2560 || self.streamSettings.fps != 5 || abs(self.streamSettings.quality - 0.25) > 0.001 {
                        self.streamSettings.width = 2560
                        self.streamSettings.fps = 5
                        self.streamSettings.quality = 0.25
                    }
                    let alreadyMirrored720p = (hello.displays.count == 1 && hello.desktopWidth == 1280 && hello.desktopHeight == 720)
                    self.client.sendApplyDisplayProfile("remote_mirrored_720p")
                    if !alreadyMirrored720p {
                        self.waitingForInitialDisplayProfile = true
                        self.displayProfileFallbackWorkItem?.cancel()
                        let fallback = DispatchWorkItem { [weak self] in
                            guard let self, self.waitingForInitialDisplayProfile else { return }
                            self.waitingForInitialDisplayProfile = false
                            self.displayProfileFallbackWorkItem = nil
                            self.applyStreamConfig()
                        }
                        self.displayProfileFallbackWorkItem = fallback
                        DispatchQueue.main.asyncAfter(deadline: .now() + 2.5, execute: fallback)
                        return
                    }
                }

                if topologyChanged {
                    self.waitingForInitialDisplayProfile = false
                    self.displayProfileFallbackWorkItem?.cancel()
                    self.displayProfileFallbackWorkItem = nil
                    self.rendererHub.flushActiveLayers()
                    self.applyStreamConfig()
                    self.client.sendRequestKeyFrame(displayIndex: nil)
                } else if !self.waitingForInitialDisplayProfile {
                    self.applyStreamConfig()
                }
            }
        }

        client.onPrivacyCurtainState = { [weak self] enabled, verified in
            DispatchQueue.main.async {
                self?.privacyCurtainEnabled = enabled && verified
            }
        }

        client.onDisplayProfileState = { [weak self] ok, message in
            DispatchQueue.main.async {
                guard let self else { return }
                let wasWaiting = self.waitingForInitialDisplayProfile
                self.waitingForInitialDisplayProfile = false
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
                self?.showBanner(msg)
            }
        }

        client.onSessionReplaced = { [weak self] msg in
            DispatchQueue.main.async {
                self?.showBanner(msg)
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
            guard let self else { return }
            if self.transformState.activeResolutionText != summary {
                self.transformState.activeResolutionText = summary
            }
        }

        audioEngine.onUplinkADPCM = { [weak self] adpcm in
            self?.client.sendUplinkAudio(adpcmPayload: adpcm)
        }

        audioEngine.onMicLevelChange = { [weak self] speaking in
            DispatchQueue.main.async {
                if self?.micSpeaking != speaking {
                    self?.micSpeaking = speaking
                }
            }
        }

        shortcutInterceptor.shouldIntercept = { [weak self] in
            guard let self else { return false }
            guard self.connectionState.isConnected,
                  self.kvmCaptureEnabled,
                  self.systemShortcutInterceptEnabled,
                  NSApp.isActive,
                  let keyWin = NSApp.keyWindow,
                  !(keyWin.firstResponder is NSTextView) else {
                return false
            }
            return true
        }

        shortcutInterceptor.onForwardKeyEvent = { [weak self] code, down, mods in
            self?.client.sendKeyEvent(code: code, down: down, modifiers: mods)
        }

        shortcutInterceptor.onEscapeHatch = { [weak self] in
            self?.handleEscapeHatch()
        }
    }

    private func observeAppLifecycle() {
        NotificationCenter.default.publisher(for: NSApplication.didResignActiveNotification)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                guard let self, self.connectionState.isConnected else { return }
                self.client.sendReleaseAll()
            }
            .store(in: &cancellables)

        NotificationCenter.default.publisher(for: NSWindow.didResignKeyNotification)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                guard let self, self.connectionState.isConnected else { return }
                self.client.sendReleaseAll()
            }
            .store(in: &cancellables)

        NotificationCenter.default.publisher(for: NSWindow.didEnterFullScreenNotification)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                self?.isFullScreen = true
            }
            .store(in: &cancellables)

        NotificationCenter.default.publisher(for: NSWindow.didExitFullScreenNotification)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                self?.isFullScreen = false
            }
            .store(in: &cancellables)
    }

    private func cleanupSessionState() {
        audioEngine.stopAll()
        micAlwaysOn = false
        micPttPressed = false
        micSpeaking = false
        downlinkAudioEnabled = false
        bandwidthKBps = 0
        currentFPS = 0
        rttMs = nil
        privacyCurtainEnabled = false
        hasAppliedAutoPrivacyCurtainForSession = false
        hasAppliedAutoDisplayProfileForSession = false
        waitingForInitialDisplayProfile = false
        displayProfileFallbackWorkItem?.cancel()
        displayProfileFallbackWorkItem = nil
        transformState.zoomScale = 1.0
        transformState.roiActive = false
        transformState.activeResolutionText = ""
        rendererHub.resetAll()
    }

    // MARK: - Profile Persistence

    private func loadSavedState() {
        if let data = UserDefaults.standard.data(forKey: profilesKey),
           let decoded = try? JSONDecoder().decode([HostProfile].self, from: data),
           !decoded.isEmpty {
            profiles = decoded
            if let first = decoded.first {
                selectProfile(first)
            }
        } else {
            let sample = HostProfile(name: "Mac mini", host: "192.168.1.100", port: 8765)
            profiles = [sample]
            selectProfile(sample)
        }

        if let data = UserDefaults.standard.data(forKey: settingsKey),
           let decoded = try? JSONDecoder().decode(StreamSettings.self, from: data) {
            streamSettings = decoded
        }

        if UserDefaults.standard.object(forKey: autoPrivacyCurtainKey) != nil {
            autoPrivacyCurtainOnConnect = UserDefaults.standard.bool(forKey: autoPrivacyCurtainKey)
        } else {
            autoPrivacyCurtainOnConnect = true
        }

        if UserDefaults.standard.object(forKey: autoDisplayProfileKey) != nil {
            autoDisplayProfileOnConnect = UserDefaults.standard.bool(forKey: autoDisplayProfileKey)
        } else {
            autoDisplayProfileOnConnect = true
        }
    }

    private func saveProfiles() {
        if let data = try? JSONEncoder().encode(profiles) {
            UserDefaults.standard.set(data, forKey: profilesKey)
        }
    }

    func saveStreamSettings() {
        if let data = try? JSONEncoder().encode(streamSettings) {
            UserDefaults.standard.set(data, forKey: settingsKey)
        }
    }

    func selectProfile(_ profile: HostProfile) {
        selectedProfileID = profile.id
        draftName = profile.name
        draftHost = profile.host
        draftPort = String(profile.port)
    }

    func saveDraftProfile() {
        let host = draftHost.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !host.isEmpty else { return }
        let port = Int(draftPort.trimmingCharacters(in: .whitespacesAndNewlines)) ?? 8765
        let name = draftName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? host : draftName.trimmingCharacters(in: .whitespacesAndNewlines)

        if let id = selectedProfileID, let idx = profiles.firstIndex(where: { $0.id == id }) {
            profiles[idx].name = name
            profiles[idx].host = host
            profiles[idx].port = port
        } else {
            let profile = HostProfile(name: name, host: host, port: port)
            profiles.insert(profile, at: 0)
            selectedProfileID = profile.id
        }
        saveProfiles()
    }

    func addNewProfile() {
        let profile = HostProfile(name: "新 Mac 主机", host: "192.168.1.", port: 8765)
        profiles.insert(profile, at: 0)
        selectProfile(profile)
        saveProfiles()
    }

    func deleteProfile(_ profile: HostProfile) {
        profiles.removeAll { $0.id == profile.id }
        if selectedProfileID == profile.id {
            if let first = profiles.first {
                selectProfile(first)
            } else {
                selectedProfileID = nil
            }
        }
        saveProfiles()
    }

    // MARK: - Connection Actions

    func connectCurrentDraft() {
        saveDraftProfile()
        let host = draftHost.trimmingCharacters(in: .whitespacesAndNewlines)
        let port = Int(draftPort.trimmingCharacters(in: .whitespacesAndNewlines)) ?? 8765
        if let id = selectedProfileID, let idx = profiles.firstIndex(where: { $0.id == id }) {
            profiles[idx].lastConnectedAt = Date()
            saveProfiles()
        }
        connect(host: host, port: port)
    }

    func connect(profile: HostProfile) {
        selectProfile(profile)
        if let idx = profiles.firstIndex(where: { $0.id == profile.id }) {
            profiles[idx].lastConnectedAt = Date()
            saveProfiles()
        }
        connect(host: profile.host, port: profile.port)
    }

    private func connect(host: String, port: Int) {
        rendererHub.resetAll()
        client.connect(host: host, port: port)
    }

    func disconnect() {
        if connectionState.isConnected {
            client.sendReleaseAll()
            if transformState.roiActive {
                client.sendSetRoi(active: false, displayIndex: 0, rect: CGRect(x: 0, y: 0, width: 1, height: 1))
            }
        }
        shortcutInterceptor.stop()
        client.disconnect()
        serverInfo = nil
    }

    // MARK: - Stream & Display

    func applyStreamConfig() {
        saveStreamSettings()
        guard connectionState.isConnected else { return }
        client.sendStreamConfig(screen: true, downlinkAudio: downlinkAudioEnabled, settings: streamSettings)
    }

    func resetZoom() {
        resetZoomTrigger += 1
    }

    func requestKeyFrame() {
        client.sendRequestKeyFrame(displayIndex: nil)
    }

    // MARK: - Audio Controls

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
        case .missingUsageDescription:
            showBanner("请通过 MacMiniClient.app 启动以请求麦克风权限")
        case .permissionDenied(let status):
            showBanner("麦克风权限未授予（\(status)），请在系统设置 → 隐私与安全性 → 麦克风 中开启")
            if status == "denied",
               let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Microphone") {
                NSWorkspace.shared.open(url)
            }
        case .noInputDevice:
            showBanner("未检测到可用的麦克风输入设备")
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
        } else {
            audioEngine.startUplinkCapture { [weak self] result in
                guard let self else { return }
                if case .started = result {
                    self.micAlwaysOn = true
                } else {
                    self.handleMicStartFailure(result)
                }
            }
        }
    }

    func setPushToTalk(pressed: Bool) {
        guard pressed != micPttPressed else { return }
        micPttPressed = pressed
        if pressed {
            if !micAlwaysOn {
                audioEngine.startUplinkCapture { [weak self] result in
                    guard let self else { return }
                    if case .started = result {
                        return
                    }
                    self.micPttPressed = false
                    self.handleMicStartFailure(result)
                }
            }
        } else {
            if !micAlwaysOn {
                audioEngine.stopUplinkCapture()
            }
        }
    }

    // MARK: - KVM & Remote Actions

    func toggleKvmCapture() {
        kvmCaptureEnabled.toggle()
        if !kvmCaptureEnabled {
            client.sendReleaseAll()
        }
    }

    func toggleSystemShortcutIntercept() {
        if systemShortcutInterceptEnabled {
            systemShortcutInterceptEnabled = false
            shortcutInterceptor.stop()
            return
        }

        let granted = SystemShortcutInterceptor.isAccessibilityGranted(prompt: true)
        accessibilityGranted = granted
        if granted {
            if shortcutInterceptor.start() {
                systemShortcutInterceptEnabled = true
                showBanner("已开启系统热键直通（⌘Tab / ⌘Space），按 ⌃⌥Esc 可随时释放")
            } else {
                showBanner("无法启动系统热键拦截，请重启 App 后重试")
            }
        } else {
            showBanner("请在系统设置 → 辅助功能 中勾选 MacMiniClient 后再开启系统热键直通")
        }
    }

    func handleEscapeHatch() {
        client.sendReleaseAll()
        if kvmCaptureEnabled {
            kvmCaptureEnabled = false
            showBanner("已通过 ⌃⌥Esc 释放 KVM 键盘捕获（点击悬浮球恢复）")
        }
    }

    func togglePrivacyCurtain() {
        let next = !privacyCurtainEnabled
        client.sendPrivacyCurtain(enabled: next)
    }

    func setAutoPrivacyCurtainOnConnect(_ enabled: Bool) {
        autoPrivacyCurtainOnConnect = enabled
        UserDefaults.standard.set(enabled, forKey: autoPrivacyCurtainKey)
    }

    func setAutoDisplayProfileOnConnect(_ enabled: Bool) {
        autoDisplayProfileOnConnect = enabled
        UserDefaults.standard.set(enabled, forKey: autoDisplayProfileKey)
        if enabled && connectionState.isConnected {
            applyDisplayProfile("remote_mirrored_720p")
        }
    }

    func applyDisplayProfile(_ profile: String) {
        guard connectionState.isConnected else { return }
        hasAppliedAutoDisplayProfileForSession = true
        activeDisplayProfile = profile
        if profile == "remote_mirrored_720p" || profile == "remote_mirrored_720p_portrait" {
            streamSettings.width = 2560
            streamSettings.fps = 5
            streamSettings.quality = 0.25
            applyStreamConfig()
        }
        client.sendApplyDisplayProfile(profile)
    }

    private static func inferDisplayProfile(from hello: ServerHelloInfo) -> String {
        if hello.displays.count <= 1 {
            return hello.desktopWidth >= hello.desktopHeight ? "remote_mirrored_720p" : "remote_mirrored_720p_portrait"
        }
        return "local_dual_portrait"
    }

    func applyRecommendedStreamPreset() {
        streamSettings.width = 2560
        streamSettings.fps = 5
        streamSettings.quality = 0.25
        applyStreamConfig()
    }

    func lockRemoteScreen() {
        client.sendLockScreen()
    }

    func sendRemoteKey(_ code: String, modifiers: [String] = []) {
        client.sendKey(code: code, modifiers: modifiers)
    }

    func releaseAllInputs() {
        client.sendReleaseAll()
        showBanner("已重置远端所有按键状态")
    }

    func toggleFullScreen() {
        NSApp.keyWindow?.toggleFullScreen(nil)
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
