import SwiftUI
import AppKit

struct ContentView: View {
    @ObservedObject var viewModel: AppViewModel
    @ObservedObject var transformState: ViewportTransformState

    @State private var showStreamPopover = false

    init(viewModel: AppViewModel) {
        self.viewModel = viewModel
        self.transformState = viewModel.transformState
    }

    var body: some View {
        ZStack {
            if viewModel.connectionState.isConnected {
                connectedWorkspace
            } else {
                connectionSetupView
            }

            if let banner = viewModel.statusBanner {
                VStack {
                    Spacer()
                    Text(banner)
                        .font(.system(size: 12, weight: .medium))
                        .foregroundColor(.white)
                        .padding(.horizontal, 14)
                        .padding(.vertical, 8)
                        .background(.ultraThinMaterial, in: Capsule())
                        .overlay(Capsule().stroke(Color.white.opacity(0.18), lineWidth: 1))
                        .shadow(color: .black.opacity(0.35), radius: 12, y: 4)
                        .padding(.bottom, 22)
                }
                .transition(.move(edge: .bottom).combined(with: .opacity))
                .animation(.easeInOut(duration: 0.2), value: viewModel.statusBanner)
                .allowsHitTesting(false)
            }
        }
        .frame(minWidth: 860, minHeight: 540)
    }

    // MARK: - Connection Setup View

    private var connectionSetupView: some View {
        HStack(spacing: 0) {
            // Left sidebar: Saved hosts
            VStack(alignment: .leading, spacing: 0) {
                HStack {
                    Text("已保存主机")
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundColor(.secondary)
                    Spacer()
                    Button {
                        viewModel.addNewProfile()
                    } label: {
                        Image(systemName: "plus")
                            .font(.system(size: 12, weight: .semibold))
                    }
                    .buttonStyle(.borderless)
                    .help("添加主机配置")
                }
                .padding(.horizontal, 16)
                .padding(.top, 16)
                .padding(.bottom, 10)

                Divider()

                List(selection: Binding(
                    get: { viewModel.selectedProfileID },
                    set: { newId in
                        if let id = newId, let p = viewModel.profiles.first(where: { $0.id == id }) {
                            viewModel.selectProfile(p)
                        }
                    }
                )) {
                    ForEach(viewModel.profiles) { profile in
                        HStack(spacing: 10) {
                            Image(systemName: "macmini.fill")
                                .font(.system(size: 16))
                                .foregroundColor(.accentColor)
                                .frame(width: 24)
                            VStack(alignment: .leading, spacing: 2) {
                                Text(profile.name)
                                    .font(.system(size: 13, weight: .medium))
                                    .lineLimit(1)
                                Text(profile.addressSummary)
                                    .font(.system(size: 11, design: .monospaced))
                                    .foregroundColor(.secondary)
                                    .lineLimit(1)
                            }
                            Spacer()
                        }
                        .padding(.vertical, 4)
                        .contentShape(Rectangle())
                        .tag(profile.id)
                        .onTapGesture(count: 2) {
                            viewModel.connect(profile: profile)
                        }
                        .contextMenu {
                            Button("连接") {
                                viewModel.connect(profile: profile)
                            }
                            Divider()
                            Button("删除", role: .destructive) {
                                viewModel.deleteProfile(profile)
                            }
                        }
                    }
                }
                .listStyle(.sidebar)
            }
            .frame(width: 240)
            .background(Color(nsColor: .windowBackgroundColor))

            Divider()

            // Right detail pane
            VStack(spacing: 24) {
                Spacer()

                VStack(spacing: 8) {
                    Image(systemName: "desktopcomputer")
                        .font(.system(size: 42, weight: .light))
                        .foregroundStyle(.tint)
                    Text("Mac mini Remote")
                        .font(.system(size: 24, weight: .semibold))
                    Text("低延迟硬件 H.264 投屏 · 触控板捏合 ROI · 双向语音 · 全屏 KVM")
                        .font(.system(size: 12))
                        .foregroundColor(.secondary)
                }

                VStack(alignment: .leading, spacing: 14) {
                    HStack(spacing: 12) {
                        VStack(alignment: .leading, spacing: 4) {
                            Text("备注名称")
                                .font(.caption)
                                .foregroundColor(.secondary)
                            TextField("Mac mini", text: $viewModel.draftName)
                                .textFieldStyle(.roundedBorder)
                        }
                        .frame(width: 160)

                        VStack(alignment: .leading, spacing: 4) {
                            Text("主机 IP / 域名")
                                .font(.caption)
                                .foregroundColor(.secondary)
                            TextField("192.168.1.100", text: $viewModel.draftHost)
                                .textFieldStyle(.roundedBorder)
                                .font(.system(.body, design: .monospaced))
                        }

                        VStack(alignment: .leading, spacing: 4) {
                            Text("端口")
                                .font(.caption)
                                .foregroundColor(.secondary)
                            TextField("8765", text: $viewModel.draftPort)
                                .textFieldStyle(.roundedBorder)
                                .font(.system(.body, design: .monospaced))
                        }
                        .frame(width: 78)
                    }

                    Divider()

                    // Quick stream presets
                    HStack {
                        Text("初始画质预设")
                            .font(.caption)
                            .foregroundColor(.secondary)
                        Spacer()
                        presetButton("高清晰 1920@30", width: 1920, fps: 30, quality: 0.78)
                        presetButton("均衡 1600@30", width: 1600, fps: 30, quality: 0.65)
                        presetButton("省电 1280@15", width: 1280, fps: 15, quality: 0.55)
                    }

                    HStack {
                        Button("保存配置") {
                            viewModel.saveDraftProfile()
                            viewModel.showBanner("已保存主机配置")
                        }
                        .buttonStyle(.bordered)

                        Spacer()

                        if case .connecting = viewModel.connectionState {
                            ProgressView()
                                .controlSize(.small)
                                .padding(.trailing, 6)
                            Button("取消") {
                                viewModel.disconnect()
                            }
                            .buttonStyle(.bordered)
                        } else {
                            Button {
                                viewModel.connectCurrentDraft()
                            } label: {
                                Label("连接 Mac mini", systemImage: "bolt.horizontal.fill")
                                    .frame(minWidth: 130)
                            }
                            .buttonStyle(.borderedProminent)
                            .keyboardShortcut(.defaultAction)
                        }
                    }
                    .padding(.top, 4)
                }
                .padding(22)
                .frame(maxWidth: 520)
                .background(
                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                        .fill(Color(nsColor: .controlBackgroundColor))
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                        .stroke(Color.primary.opacity(0.08), lineWidth: 1)
                )

                VStack(spacing: 4) {
                    Text("快捷键提示：双指捏合放大自动启用局部高清 ROI · Option + 双指滑动平移放大画面 · ⌃⌥0 重置缩放 · ⌃⌥Esc 释放 KVM")
                        .font(.system(size: 11))
                        .foregroundColor(.secondary)
                }

                Spacer()
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .padding(24)
        }
    }

    private func presetButton(_ title: String, width: Int, fps: Int, quality: Double) -> some View {
        let isSelected = viewModel.streamSettings.width == width && viewModel.streamSettings.fps == fps
        return Button(title) {
            viewModel.streamSettings.width = width
            viewModel.streamSettings.fps = fps
            viewModel.streamSettings.quality = quality
            viewModel.saveStreamSettings()
        }
        .font(.system(size: 11))
        .buttonStyle(.bordered)
        .tint(isSelected ? .accentColor : .secondary)
    }

    // MARK: - Connected KVM Workspace

    private var connectedWorkspace: some View {
        ZStack(alignment: .top) {
            Color.black.ignoresSafeArea()

            KVMViewportRepresentable(
                client: viewModel.client,
                rendererHub: viewModel.rendererHub,
                transformState: viewModel.transformState,
                display: viewModel.currentDisplay,
                desktopBounds: viewModel.desktopBounds,
                kvmCaptureEnabled: viewModel.kvmCaptureEnabled,
                resetZoomTrigger: viewModel.resetZoomTrigger,
                onEscapeHatch: {
                    viewModel.handleEscapeHatch()
                },
                onTopEdgeHover: { hovering in
                    if viewModel.isFullScreen {
                        withAnimation(.easeInOut(duration: 0.18)) {
                            viewModel.showTopToolbarInFullScreen = hovering
                        }
                    }
                }
            )
            .padding(.top, viewModel.isFullScreen ? 0 : 40)

            // Floating / Top Control Bar
            if !viewModel.isFullScreen || viewModel.showTopToolbarInFullScreen {
                controlToolbar
                    .transition(.move(edge: .top).combined(with: .opacity))
            }
        }
    }

    private var controlToolbar: some View {
        HStack(spacing: 10) {
            // Connection status + host + metrics
            HStack(spacing: 6) {
                Circle()
                    .fill(Color.green)
                    .frame(width: 7, height: 7)
                Text(viewModel.serverInfo?.host ?? viewModel.draftHost)
                    .font(.system(size: 12, weight: .semibold))
                    .lineLimit(1)

                Text(metricsSummary)
                    .font(.system(size: 10.5, design: .monospaced))
                    .foregroundColor(.secondary)
                    .lineLimit(1)
            }

            // Multi-display switcher
            if let displays = viewModel.serverInfo?.displays, displays.count > 1 {
                Divider().frame(height: 16)
                HStack(spacing: 4) {
                    ForEach(displays) { disp in
                        let selected = disp.index == viewModel.activeDisplayIndex
                        Button {
                            viewModel.selectDisplay(disp.index)
                        } label: {
                            HStack(spacing: 3) {
                                Image(systemName: disp.height > disp.width ? "rectangle.portrait" : "display")
                                    .font(.system(size: 10))
                                Text("\(disp.index + 1)")
                                    .font(.system(size: 11, weight: .medium))
                            }
                            .padding(.horizontal, 7)
                            .padding(.vertical, 3)
                            .background(selected ? Color.accentColor.opacity(0.25) : Color.primary.opacity(0.06), in: RoundedRectangle(cornerRadius: 5))
                            .foregroundColor(selected ? .accentColor : .primary)
                        }
                        .buttonStyle(.plain)
                        .help("\(disp.name) (\(disp.width)×\(disp.height))")
                    }
                }
            }

            // Zoom & ROI badge
            if transformState.zoomScale > 1.03 {
                Divider().frame(height: 16)
                Button {
                    viewModel.resetZoom()
                } label: {
                    HStack(spacing: 4) {
                        Text(String(format: "%.1fx", transformState.zoomScale))
                            .font(.system(size: 11, weight: .semibold, design: .monospaced))
                        if transformState.roiActive {
                            Text("ROI")
                                .font(.system(size: 9, weight: .bold))
                                .padding(.horizontal, 4)
                                .padding(.vertical, 1)
                                .background(Color.green.opacity(0.25), in: Capsule())
                                .foregroundColor(.green)
                        }
                        Image(systemName: "arrow.uturn.backward")
                            .font(.system(size: 9))
                    }
                    .padding(.horizontal, 7)
                    .padding(.vertical, 3)
                    .background(Color.primary.opacity(0.08), in: Capsule())
                }
                .buttonStyle(.plain)
                .help("点击重置缩放 (⌃⌥0)；放大时可按住 Option + 双指滑动平移")
            }

            Spacer(minLength: 8)

            // KVM Capture toggle
            Button {
                viewModel.toggleKvmCapture()
            } label: {
                Label(viewModel.kvmCaptureEnabled ? "KVM" : "KVM 暂停", systemImage: "keyboard")
                    .font(.system(size: 11, weight: .medium))
                    .padding(.horizontal, 8)
                    .padding(.vertical, 4)
                    .background(viewModel.kvmCaptureEnabled ? Color.accentColor.opacity(0.22) : Color.orange.opacity(0.22), in: RoundedRectangle(cornerRadius: 6))
                    .foregroundColor(viewModel.kvmCaptureEnabled ? .accentColor : .orange)
            }
            .buttonStyle(.plain)
            .help("键鼠直通开关（按 ⌃⌥Esc 可随时本地释放）")

            // System shortcuts (⌘Tab / ⌘Space) toggle
            Button {
                viewModel.toggleSystemShortcutIntercept()
            } label: {
                Image(systemName: viewModel.systemShortcutInterceptEnabled ? "command.square.fill" : "command.square")
                    .font(.system(size: 13))
                    .foregroundColor(viewModel.systemShortcutInterceptEnabled ? .accentColor : .secondary)
                    .frame(width: 24, height: 24)
            }
            .buttonStyle(.plain)
            .help(viewModel.systemShortcutInterceptEnabled ? "已拦截 ⌘Tab / ⌘Space 直通远端（点击关闭）" : "开启 ⌘Tab / ⌘Space 系统快捷键直通（需辅助功能权限）")

            Divider().frame(height: 16)

            // Audio Controls: PTT + Mic Always-On + Mac Speaker
            HStack(spacing: 4) {
                // Push-to-talk capsule
                Text(viewModel.micPttPressed ? "松开结束" : "按住说话")
                    .font(.system(size: 11, weight: .medium))
                    .padding(.horizontal, 8)
                    .padding(.vertical, 4)
                    .background(viewModel.micPttPressed ? Color.red.opacity(0.32) : Color.primary.opacity(0.08), in: Capsule())
                    .foregroundColor(viewModel.micPttPressed ? .red : .primary)
                    .gesture(
                        DragGesture(minimumDistance: 0)
                            .onChanged { _ in viewModel.setPushToTalk(pressed: true) }
                            .onEnded { _ in viewModel.setPushToTalk(pressed: false) }
                    )
                    .help("按住对 Mac mini 说话（转发到 BlackHole 2ch）")

                Button {
                    viewModel.toggleMicAlwaysOn()
                } label: {
                    Image(systemName: viewModel.isMicActive ? "mic.fill" : "mic.slash")
                        .font(.system(size: 12))
                        .foregroundColor(viewModel.micSpeaking ? .green : (viewModel.isMicActive ? .red : .secondary))
                        .frame(width: 24, height: 24)
                }
                .buttonStyle(.plain)
                .help(viewModel.micAlwaysOn ? "麦克风常开中（点击关闭）" : "开启麦克风常开（带 VAD 静音门控）")

                Button {
                    viewModel.toggleDownlinkAudio()
                } label: {
                    Image(systemName: viewModel.downlinkAudioEnabled ? "speaker.wave.2.fill" : "speaker.slash")
                        .font(.system(size: 12))
                        .foregroundColor(viewModel.downlinkAudioEnabled ? .accentColor : .secondary)
                        .frame(width: 24, height: 24)
                }
                .buttonStyle(.plain)
                .help(viewModel.downlinkAudioEnabled ? "关闭 Mac mini 系统声音" : "监听 Mac mini 系统声音")
            }

            Divider().frame(height: 16)

            // Stream settings popover
            Button {
                showStreamPopover.toggle()
            } label: {
                Image(systemName: "slider.horizontal.3")
                    .font(.system(size: 12))
                    .frame(width: 24, height: 24)
            }
            .buttonStyle(.plain)
            .help("画面与流设置")
            .popover(isPresented: $showStreamPopover, arrowEdge: .bottom) {
                streamSettingsPopover
            }

            // Fullscreen toggle
            Button {
                viewModel.toggleFullScreen()
            } label: {
                Image(systemName: viewModel.isFullScreen ? "arrow.down.right.and.arrow.up.left" : "arrow.up.left.and.arrow.down.right")
                    .font(.system(size: 12))
                    .frame(width: 24, height: 24)
            }
            .buttonStyle(.plain)
            .help(viewModel.isFullScreen ? "退出全屏 KVM" : "进入全屏沉浸式 KVM")

            // More actions menu
            Menu {
                Toggle("隐私黑屏（隐藏 Mac mini 显示器画面）", isOn: Binding(
                    get: { viewModel.privacyCurtainEnabled },
                    set: { _ in viewModel.togglePrivacyCurtain() }
                ))
                Button("锁屏 Mac mini") {
                    viewModel.lockRemoteScreen()
                }
                Divider()
                Button("刷新关键帧 (IDR)") {
                    viewModel.requestKeyFrame()
                }
                Button("释放所有按键 (防卡键)") {
                    viewModel.releaseAllInputs()
                }
                Divider()
                Button("断开连接", role: .destructive) {
                    viewModel.disconnect()
                }
            } label: {
                Image(systemName: "ellipsis.circle")
                    .font(.system(size: 13))
                    .frame(width: 24, height: 24)
            }
            .menuStyle(.borderlessButton)
            .frame(width: 26)
        }
        .padding(.horizontal, 12)
        .frame(height: 40)
        .background(.ultraThinMaterial)
        .overlay(alignment: .bottom) {
            Divider().opacity(0.4)
        }
        .onHover { hovering in
            if viewModel.isFullScreen && hovering {
                viewModel.showTopToolbarInFullScreen = true
            }
        }
    }

    private var metricsSummary: String {
        var parts: [String] = []
        if !transformState.activeResolutionText.isEmpty {
            parts.append(transformState.activeResolutionText)
        }
        parts.append("\(viewModel.currentFPS)fps")
        parts.append(String(format: "%.0fKB/s", viewModel.bandwidthKBps))
        if let rtt = viewModel.rttMs {
            parts.append("\(rtt)ms")
        }
        return parts.joined(separator: " · ")
    }

    private var streamSettingsPopover: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("视频流设置")
                .font(.headline)

            VStack(alignment: .leading, spacing: 4) {
                HStack {
                    Text("基准宽度")
                    Spacer()
                    Text("\(viewModel.streamSettings.width) px")
                        .font(.system(.caption, design: .monospaced))
                        .foregroundColor(.secondary)
                }
                Slider(
                    value: Binding(
                        get: { Double(viewModel.streamSettings.width) },
                        set: { viewModel.streamSettings.width = Int(($0 / 64).rounded()) * 64 }
                    ),
                    in: 768...1920,
                    step: 64
                )
            }

            VStack(alignment: .leading, spacing: 4) {
                HStack {
                    Text("最大帧率")
                    Spacer()
                    Text("\(viewModel.streamSettings.fps) FPS")
                        .font(.system(.caption, design: .monospaced))
                        .foregroundColor(.secondary)
                }
                Slider(
                    value: Binding(
                        get: { Double(viewModel.streamSettings.fps) },
                        set: { viewModel.streamSettings.fps = Int($0.rounded()) }
                    ),
                    in: 5...30,
                    step: 5
                )
            }

            VStack(alignment: .leading, spacing: 4) {
                HStack {
                    Text("编码画质")
                    Spacer()
                    Text(String(format: "%.0f%%", viewModel.streamSettings.quality * 100))
                        .font(.system(.caption, design: .monospaced))
                        .foregroundColor(.secondary)
                }
                Slider(value: $viewModel.streamSettings.quality, in: 0.25...0.90, step: 0.05)
            }

            Toggle("显示远端系统光标", isOn: $viewModel.streamSettings.showsCursor)

            if let info = viewModel.serverInfo {
                Divider()
                VStack(alignment: .leading, spacing: 3) {
                    Text("服务端状态 (v\(info.serverVersion))")
                        .font(.caption.bold())
                        .foregroundColor(.secondary)
                    Text("音频路由: \(info.blackholeName)")
                        .font(.caption)
                        .foregroundColor(info.blackholeFound ? .secondary : .orange)
                }
            }

            HStack {
                Spacer()
                Button("应用设置") {
                    viewModel.applyStreamConfig()
                    showStreamPopover = false
                }
                .buttonStyle(.borderedProminent)
            }
        }
        .padding(16)
        .frame(width: 280)
    }
}
