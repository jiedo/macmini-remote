import SwiftUI

struct SessionView: View {
    @EnvironmentObject private var model: AppViewModel
    @State private var showKeyBar = false
    @State private var showCompose = false
    @State private var toolbarCollapsed = false
    @State private var showingSettings = false

    var body: some View {
        GeometryReader { geo in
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
            .onAppear { model.interfaceIsPortrait = geo.size.height > geo.size.width }
            .onChange(of: geo.size) { _, size in
                model.interfaceIsPortrait = size.height > size.width
            }
        }
        .statusBarHidden(true)
        .persistentSystemOverlays(.hidden)
        .defersSystemGestures(on: .all)
        .animation(.spring(duration: 0.28), value: showKeyBar)
        .animation(.spring(duration: 0.28), value: showCompose)
        .animation(.spring(duration: 0.28), value: toolbarCollapsed)
        .animation(.spring(duration: 0.3), value: model.statusBanner)
        .sheet(isPresented: $showingSettings, onDismiss: { model.reclaimKeyboardFocus() }) {
            SettingsView()
        }
    }

    // MARK: - Top

    private var topBar: some View {
        VStack(spacing: 6) {
            if model.preferences.showStatsOverlay && model.connectionState.isConnected {
                LiveStatsPill(stats: model.liveStats, transform: model.transformState)
            }
            if let banner = model.statusBanner {
                BannerView(message: banner)
            }
        }
        .padding(.top, 4)
    }

    // MARK: - Bottom

    private var bottomControls: some View {
        VStack(spacing: 8) {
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
                        .frame(width: 64, height: 26)
                        .foregroundStyle(.white.opacity(0.85))
                        .background(.ultraThinMaterial, in: Capsule())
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

    private var toolbar: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                ToolbarIconButton(systemName: "keyboard", active: model.softKeyboardVisible, label: "键盘") {
                    showCompose = false
                    model.toggleSoftKeyboard()
                }
                ToolbarIconButton(systemName: "character.cursor.ibeam", active: showCompose, label: "文本输入（支持中文/听写）") {
                    if !showCompose { model.softKeyboardRequested = false }
                    showCompose.toggle()
                }
                ToolbarIconButton(systemName: "command", active: showKeyBar, label: "快捷键") {
                    showKeyBar.toggle()
                }
                ToolbarIconButton(
                    systemName: model.preferences.inputMode.symbol,
                    active: model.preferences.inputMode == .trackpad,
                    label: "切换为\(model.preferences.inputMode == .direct ? TouchInputMode.trackpad.title : TouchInputMode.direct.title)"
                ) {
                    model.preferences.inputMode = model.preferences.inputMode == .direct ? .trackpad : .direct
                    model.showBanner("输入模式：\(model.preferences.inputMode.title)")
                }

                PushToTalkButton()

                audioMenu

                ZoomResetButton(transform: model.transformState) {
                    model.resetZoom()
                }

                moreMenu

                ToolbarIconButton(systemName: "chevron.compact.down", label: "收起工具栏") {
                    toolbarCollapsed = true
                }
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 6)
        }
        .fixedSize(horizontal: false, vertical: true)
        .frame(maxWidth: 640)
        .background(.ultraThinMaterial, in: Capsule())
        .overlay(Capsule().strokeBorder(.white.opacity(0.1)))
        .shadow(color: .black.opacity(0.4), radius: 12, y: 4)
    }

    private var audioMenu: some View {
        Menu {
            Toggle(isOn: Binding(get: { model.downlinkAudioEnabled }, set: { _ in model.toggleDownlinkAudio() })) {
                Label("播放 Mac 声音", systemImage: "speaker.wave.2")
            }
            Toggle(isOn: Binding(get: { model.micAlwaysOn }, set: { _ in model.toggleMicAlwaysOn() })) {
                Label("麦克风常开", systemImage: "mic")
            }
            if let info = model.serverInfo {
                Divider()
                Text(info.blackholeFound ? "Mac 语音输入设备：\(info.blackholeName)" : "Mac 未检测到 BlackHole 2ch")
            }
        } label: {
            Image(systemName: model.downlinkAudioEnabled ? "speaker.wave.2.fill" : "speaker.slash")
                .font(.system(size: 17, weight: .semibold))
                .frame(width: 42, height: 42)
                .foregroundStyle(model.downlinkAudioEnabled || model.micAlwaysOn ? Color.black : Color.white)
                .background(
                    model.downlinkAudioEnabled || model.micAlwaysOn ? AnyShapeStyle(Color.accentColor) : AnyShapeStyle(Color.white.opacity(0.12)),
                    in: Circle()
                )
        }
        .accessibilityLabel("音频")
    }

    private var moreMenu: some View {
        Menu {
            Section("Mac 显示") {
                ForEach(RemoteDisplayProfile.allCases) { profile in
                    Button {
                        model.applyDisplayProfile(profile)
                    } label: {
                        if model.activeDisplayProfile == profile {
                            Label(profile.title, systemImage: "checkmark")
                        } else {
                            Label(profile.title, systemImage: profile.symbol)
                        }
                    }
                }
            }
            Menu {
                ForEach(StreamPreset.allCases) { preset in
                    Button {
                        model.applyPreset(preset)
                    } label: {
                        if StreamPreset.matching(model.streamSettings) == preset {
                            Label("\(preset.title)  \(preset.detail)", systemImage: "checkmark")
                        } else {
                            Text("\(preset.title)  \(preset.detail)")
                        }
                    }
                }
            } label: {
                Label("画质", systemImage: "sparkles.tv")
            }
            Toggle(isOn: Binding(get: { model.privacyCurtainEnabled }, set: { _ in model.togglePrivacyCurtain() })) {
                Label("隐私幕布（Mac 本地黑屏）", systemImage: "eye.slash")
            }
            Toggle(isOn: Binding(get: { model.streamSettings.showsCursor }, set: { model.setShowsCursor($0) })) {
                Label("显示 Mac 光标", systemImage: "cursorarrow")
            }
            Divider()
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
            Button {
                model.softKeyboardRequested = false
                showingSettings = true
            } label: {
                Label("设置", systemImage: "gearshape")
            }
            Divider()
            Button(role: .destructive) {
                model.disconnect()
            } label: {
                Label("断开连接", systemImage: "xmark.circle")
            }
        } label: {
            Image(systemName: "ellipsis")
                .font(.system(size: 17, weight: .semibold))
                .frame(width: 42, height: 42)
                .foregroundStyle(.white)
                .background(Color.white.opacity(0.12), in: Circle())
        }
        .accessibilityLabel("更多")
    }

    // MARK: - Connection overlay

    @ViewBuilder
    private var connectionOverlay: some View {
        if model.isReconnecting {
            overlayCard {
                ProgressView().controlSize(.large).tint(.white)
                Text("连接中断，正在重连…")
                    .font(.headline)
                Text("第 \(model.reconnectAttempt) 次尝试 · \(model.activeProfile?.addressSummary ?? "")")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                HStack(spacing: 12) {
                    Button("断开") { model.disconnect() }
                        .buttonStyle(.bordered)
                    Button("立即重试") { model.retryNow() }
                        .buttonStyle(.borderedProminent)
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
        return model.activeProfile?.addressSummary ?? ""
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
            .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 20, style: .continuous))
            .padding()
    }
}

/// Hold-to-talk microphone button with live voice-activity glow.
private struct PushToTalkButton: View {
    @EnvironmentObject private var model: AppViewModel

    var body: some View {
        PushToTalkContent(stats: model.liveStats)
    }
}

private struct PushToTalkContent: View {
    @EnvironmentObject private var model: AppViewModel
    @ObservedObject var stats: SessionLiveStats
    @GestureState private var isPressing = false

    var body: some View {
        let active = model.isMicActive
        Image(systemName: active ? "mic.fill" : "mic")
            .font(.system(size: 17, weight: .semibold))
            .frame(width: 42, height: 42)
            .foregroundStyle(active ? Color.black : Color.white)
            .background(active ? AnyShapeStyle(Color.red) : AnyShapeStyle(Color.white.opacity(0.12)), in: Circle())
            .overlay(
                Circle()
                    .stroke(Color.red.opacity(stats.micSpeaking ? 0.9 : 0), lineWidth: 3)
                    .scaleEffect(stats.micSpeaking ? 1.25 : 1)
                    .animation(.easeOut(duration: 0.2), value: stats.micSpeaking)
            )
            .scaleEffect(isPressing ? 1.12 : 1)
            .animation(.spring(duration: 0.2), value: isPressing)
            .gesture(
                DragGesture(minimumDistance: 0)
                    .updating($isPressing) { _, state, _ in state = true }
            )
            .onChange(of: isPressing) { _, pressing in
                model.setPushToTalk(pressed: pressing)
                if pressing {
                    UIImpactFeedbackGenerator(style: .medium).impactOccurred()
                }
            }
            .accessibilityLabel("按住说话")
            .accessibilityHint("按住时把手机麦克风语音发送到 Mac 的 BlackHole 2ch")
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
            roiActive: transform.roiActive
        )
    }
}

private struct ZoomResetButton: View {
    @ObservedObject var transform: ViewportTransformState
    let action: () -> Void

    var body: some View {
        if transform.zoomScale > 1.05 {
            ToolbarIconButton(systemName: "arrow.down.right.and.arrow.up.left", label: "还原缩放", action: action)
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
