import SwiftUI

struct SessionView: View {
    @EnvironmentObject private var model: AppViewModel
    @State private var showKeyBar = false
    @State private var showCompose = false
    @State private var toolbarCollapsed = false
    @State private var showingSettings = false

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()

            // The viewport ignores the container safe area but respects the keyboard, so the remote
            // desktop re-fits above the software keyboard instead of hiding behind it.
            RemoteViewportRepresentable(model: model)
                .ignoresSafeArea(.container)

            connectionOverlay

            VStack(spacing: 8) {
                topBar
                Spacer(minLength: 0)
                bottomControls
            }
            .padding(.bottom, 6)
        }
        .statusBarHidden(true)
        .persistentSystemOverlays(.hidden)
        .defersSystemGestures(on: .all)
        .animation(Theme.panelSpring, value: showKeyBar)
        .animation(Theme.panelSpring, value: showCompose)
        .animation(Theme.panelSpring, value: toolbarCollapsed)
        .animation(Theme.panelSpring, value: model.voiceKeyState)
        .animation(.spring(duration: 0.3), value: model.statusBanner)
        .sheet(isPresented: $showingSettings, onDismiss: { model.reclaimKeyboardFocus() }) {
            SettingsView()
        }
    }

    // MARK: - Top

    private var topBar: some View {
        VStack(spacing: 6) {
            if model.isReconnecting && model.transformState.hasRenderedFrame {
                reconnectPill
            } else if model.connectionState.isConnected {
                HStack(spacing: 6) {
                    if model.preferences.showStatsOverlay {
                        LiveStatsPill(stats: model.liveStats, transform: model.transformState)
                    }
                    activeFeatureIcons
                }
            }
            if model.voiceKeyState != .idle {
                VoicePill(stats: model.liveStats, latched: model.voiceKeyState == .latched)
                    .transition(.move(edge: .top).combined(with: .opacity))
            }
            if let banner = model.statusBanner {
                BannerView(message: banner)
            }
        }
        .padding(.top, 4)
    }

    /// The picture below is the last one received, so say so without covering it.
    private var reconnectPill: some View {
        HStack(spacing: 10) {
            ProgressView().tint(.white)
            Text(model.reconnectAttempt > 1 ? "重连中 · 第 \(model.reconnectAttempt) 次" : "重连中")
                .font(.footnote.weight(.semibold).monospacedDigit())
            Button("立即重试") { model.retryNow() }
            Button("断开", role: .destructive) { model.disconnect() }
        }
        .font(.footnote.weight(.semibold))
        .buttonStyle(.bordered)
        .controlSize(.small)
        .padding(.leading, 14)
        .padding(.trailing, 6)
        .padding(.vertical, 6)
        .floatingCapsule()
    }

    /// Keeps microphone, sound and curtain state visible while their switches live in the More menu.
    @ViewBuilder
    private var activeFeatureIcons: some View {
        if model.micAlwaysOn || model.downlinkAudioEnabled || model.privacyCurtainEnabled {
            HStack(spacing: 8) {
                if model.micAlwaysOn {
                    Image(systemName: "mic.fill").foregroundStyle(Theme.recording).accessibilityLabel("麦克风常开")
                }
                if model.downlinkAudioEnabled {
                    Image(systemName: "speaker.wave.2.fill").accessibilityLabel("正在播放 Mac 声音")
                }
                if model.privacyCurtainEnabled {
                    Image(systemName: "eye.slash.fill").accessibilityLabel("隐私幕布已开启")
                }
            }
            .font(.caption2)
            .foregroundStyle(.white.opacity(0.9))
            .padding(.horizontal, 10)
            .padding(.vertical, 5)
            .background(.black.opacity(0.45), in: Capsule())
            .allowsHitTesting(false)
        }
    }

    // MARK: - Bottom

    private var bottomControls: some View {
        VStack(spacing: 8) {
            HStack {
                Spacer(minLength: 0)
                ZoomResetChip(transform: model.transformState) { model.resetZoom() }
            }
            .frame(maxWidth: Theme.barMaxWidth)
            if showCompose {
                ComposeBar {
                    showCompose = false
                    model.reclaimKeyboardFocus()
                }
                .transition(.move(edge: .bottom).combined(with: .opacity))
            }
            if showKeyBar || model.softKeyboardVisible {
                KeyBarView(keyboard: model.keyboard)
                    .transition(.move(edge: .bottom).combined(with: .opacity))
            }
            if toolbarCollapsed {
                Button {
                    toolbarCollapsed = false
                } label: {
                    Image(systemName: "chevron.compact.up")
                        .font(.system(size: 22, weight: .bold))
                        .frame(width: 72, height: 28)
                        .foregroundStyle(.white.opacity(0.85))
                        .floatingCapsule()
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("展开工具栏")
            } else {
                toolbar
                    .transition(.move(edge: .bottom).combined(with: .opacity))
            }
        }
        .padding(.horizontal, 10)
    }

    /// Fixed set of controls: nothing appears or disappears here, so positions can be learned.
    private var toolbar: some View {
        ViewThatFits(in: .horizontal) {
            toolbarButtons
            ScrollView(.horizontal, showsIndicators: false) { toolbarButtons }
        }
        .fixedSize(horizontal: false, vertical: true)
        .floatingCapsule()
    }

    private var toolbarButtons: some View {
        HStack(spacing: 5) {
            ToolbarIconButton(systemName: "keyboard", active: model.softKeyboardVisible, label: "键盘") {
                showCompose = false
                model.toggleSoftKeyboard()
            }
            ToolbarIconButton(systemName: "character.cursor.ibeam", active: showCompose, label: "文本输入（支持中文和听写）") {
                if !showCompose { model.softKeyboardRequested = false }
                showCompose.toggle()
            }
            ToolbarIconButton(systemName: "command", active: showKeyBar, label: "快捷键") {
                showKeyBar.toggle()
            }

            VoiceKeyButton()

            ToolbarIconButton(
                systemName: model.preferences.inputMode.symbol,
                active: model.preferences.inputMode == .trackpad,
                label: "切换为\(model.preferences.inputMode == .direct ? TouchInputMode.trackpad.title : TouchInputMode.direct.title)"
            ) {
                model.preferences.inputMode = model.preferences.inputMode == .direct ? .trackpad : .direct
                model.showBanner("输入模式：\(model.preferences.inputMode.title)")
            }

            moreMenu

            ToolbarIconButton(systemName: "chevron.compact.down", label: "收起工具栏") {
                toolbarCollapsed = true
            }
        }
        .padding(5)
    }

    private var moreMenu: some View {
        Menu {
            Section("声音") {
                Toggle(isOn: Binding(get: { model.downlinkAudioEnabled }, set: { _ in model.toggleDownlinkAudio() })) {
                    Label("播放 Mac 声音", systemImage: "speaker.wave.2")
                }
                Toggle(isOn: Binding(get: { model.micAlwaysOn }, set: { _ in model.toggleMicAlwaysOn() })) {
                    Label("麦克风常开", systemImage: "mic")
                }
            }
            Section("显示") {
                Picker(selection: Binding(
                    get: { model.activeDisplayProfile },
                    set: { if let profile = $0 { model.applyDisplayProfile(profile) } }
                )) {
                    ForEach(RemoteDisplayProfile.allCases) { profile in
                        Label(profile.title, systemImage: profile.symbol).tag(Optional(profile))
                    }
                } label: {
                    Label("Mac 分辨率", systemImage: "display")
                }
                .pickerStyle(.menu)
                Picker(selection: Binding(
                    get: { StreamPreset.matching(model.streamSettings) },
                    set: { if let preset = $0 { model.applyPreset(preset) } }
                )) {
                    ForEach(StreamPreset.allCases) { preset in
                        Text(preset.title).tag(Optional(preset))
                    }
                } label: {
                    Label("画质", systemImage: "sparkles.tv")
                }
                .pickerStyle(.menu)
                Toggle(isOn: Binding(get: { model.privacyCurtainEnabled }, set: { _ in model.togglePrivacyCurtain() })) {
                    Label("隐私幕布", systemImage: "eye.slash")
                }
            }
            Section {
                Button {
                    model.requestKeyFrame()
                } label: {
                    Label("刷新画面", systemImage: "arrow.clockwise")
                }
                Button {
                    model.releaseAllInputs()
                } label: {
                    Label("重置卡住的按键", systemImage: "keyboard.badge.ellipsis")
                }
                Button {
                    model.lockRemoteScreen()
                } label: {
                    Label("锁定 Mac", systemImage: "lock")
                }
            }
            Section {
                Button {
                    model.softKeyboardRequested = false
                    showingSettings = true
                } label: {
                    Label("设置", systemImage: "gearshape")
                }
                Button(role: .destructive) {
                    model.disconnect()
                } label: {
                    Label("断开连接", systemImage: "xmark.circle")
                }
            }
        } label: {
            Image(systemName: "ellipsis")
                .font(.system(size: 17, weight: .semibold))
                .frame(width: Theme.controlSize, height: Theme.controlSize)
                .foregroundStyle(.white)
                .background(Theme.controlFill, in: Circle())
        }
        .menuOrder(.fixed)
        .accessibilityLabel("更多")
    }

    // MARK: - Connection overlay

    @ViewBuilder
    private var connectionOverlay: some View {
        if model.isReconnecting {
            if model.transformState.hasRenderedFrame {
                Color.black.opacity(0.35)
                    .ignoresSafeArea()
                    .allowsHitTesting(false)
            } else {
                overlayCard {
                    ProgressView().controlSize(.large).tint(.white)
                    Text("连接中断，正在重连…")
                        .font(.headline)
                    Text(model.activeProfile?.addressSummary ?? "")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                    HStack(spacing: 12) {
                        Button("断开") { model.disconnect() }
                            .buttonStyle(.bordered)
                        Button("立即重试") { model.retryNow() }
                            .buttonStyle(.borderedProminent)
                    }
                }
            }
        } else if !model.connectionState.isConnected {
            overlayCard {
                ProgressView().controlSize(.large).tint(.white)
                Text("正在连接 \(model.activeProfile?.name ?? "Mac")")
                    .font(.headline)
                Text(connectingDetail)
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                Button("取消") { model.disconnect() }
                    .buttonStyle(.bordered)
            }
        } else {
            FirstFrameWaitingView(transform: model.transformState, text: waitingFrameText)
        }
    }

    private var connectingDetail: String {
        if case .waiting(let msg) = model.connectionState {
            return msg
        }
        return model.connectingDetail ?? model.activeProfile?.addressSummary ?? ""
    }

    private var waitingFrameText: String {
        if let info = model.serverInfo, !info.screenRecordingGranted {
            return "Mac 端未授予「屏幕录制」权限\n请在 Mac 菜单栏面板中授权后重启服务"
        }
        if model.displayProfileInFlight {
            return "正在切换 Mac 显示配置…"
        }
        return "等待画面…"
    }

    private func overlayCard<Content: View>(@ViewBuilder content: () -> Content) -> some View {
        VStack(spacing: 12, content: content)
            .padding(24)
            .frame(maxWidth: 320)
            .floatingPanel()
            .padding()
    }
}

/// Hold to talk, or tap to latch and tap again to finish.
private struct VoiceKeyButton: View {
    @EnvironmentObject private var model: AppViewModel
    @GestureState private var isPressing = false

    var body: some View {
        let state = model.voiceKeyState
        let active = state != .idle
        Image(systemName: state == .latched ? "stop.fill" : (active ? "mic.fill" : "mic"))
            .font(.system(size: 19, weight: .semibold))
            .frame(width: 56, height: Theme.controlSize)
            .foregroundStyle(active ? Color.white : Color.black)
            .background(active ? Theme.recording : Color.accentColor, in: Capsule())
            .contentShape(Capsule())
            .scaleEffect(isPressing ? 1.08 : 1)
            .animation(.spring(duration: 0.2), value: isPressing)
            .gesture(
                DragGesture(minimumDistance: 0)
                    .updating($isPressing) { _, pressing, _ in pressing = true }
            )
            .onChange(of: isPressing) { _, pressing in
                if pressing {
                    if model.preferences.hapticsEnabled {
                        UIImpactFeedbackGenerator(style: .medium).impactOccurred()
                    }
                    model.voiceKey.press()
                } else {
                    model.voiceKey.release()
                }
            }
            .onDisappear {
                // Removed mid-press (toolbar collapsed): no release event will follow.
                if model.voiceKeyState == .holding { model.voiceKey.abort() }
            }
            .accessibilityLabel(active ? "结束语音" : "语音")
            .accessibilityHint("按住说话，轻点可锁定")
            .accessibilityAddTraits(.isButton)
            .accessibilityAction {
                // A press and release in the same instant latches or finishes.
                model.voiceKey.press()
                model.voiceKey.release()
            }
    }
}

// MARK: - Isolated observers
// These subviews observe high-frequency objects directly so their updates never invalidate
// SessionView's body (which would rebuild an open Menu and reset its scroll position).

private struct LiveStatsPill: View {
    @ObservedObject var stats: SessionLiveStats
    @ObservedObject var transform: ViewportTransformState

    var body: some View {
        StatsPill(
            rttMs: stats.rttMs,
            fps: stats.currentFPS,
            kbps: stats.bandwidthKBps,
            resolution: transform.activeResolutionText,
            hdActive: transform.roiActive
        )
    }
}

/// Shows that voice is live and whether the microphone actually hears something.
private struct VoicePill: View {
    @ObservedObject var stats: SessionLiveStats
    let latched: Bool

    var body: some View {
        HStack(spacing: 8) {
            Circle()
                .fill(Theme.recording)
                .frame(width: 9, height: 9)
                .scaleEffect(stats.micSpeaking ? 1.4 : 1)
                .opacity(stats.micSpeaking ? 1 : 0.5)
                .animation(.easeOut(duration: 0.2), value: stats.micSpeaking)
            Text(latched ? "正在听 · 再点语音键结束" : "正在听 · 松开结束")
                .font(.footnote.weight(.semibold))
                .foregroundStyle(.white)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 8)
        .floatingCapsule()
        .allowsHitTesting(false)
    }
}

private struct ZoomResetChip: View {
    @ObservedObject var transform: ViewportTransformState
    let action: () -> Void

    var body: some View {
        if transform.zoomScale > 1.05 {
            Button(action: action) {
                Label("\(transform.zoomScale, specifier: "%.1f")×", systemImage: "arrow.down.right.and.arrow.up.left")
                    .font(.footnote.weight(.semibold).monospacedDigit())
                    .foregroundStyle(.white)
                    .padding(.horizontal, 12)
                    .frame(height: 34)
                    .floatingCapsule()
            }
            .buttonStyle(.plain)
            .accessibilityLabel("还原缩放")
        }
    }
}

private struct FirstFrameWaitingView: View {
    @ObservedObject var transform: ViewportTransformState
    let text: String

    var body: some View {
        if !transform.hasRenderedFrame {
            VStack(spacing: 10) {
                ProgressView().tint(.white)
                Text(text)
                    .font(.footnote)
                    .foregroundStyle(.white.opacity(0.8))
                    .multilineTextAlignment(.center)
            }
            .padding(20)
            .allowsHitTesting(false)
        }
    }
}
