import SwiftUI

/// Always-visible draggable 2x6 floating control panel for macOS KVM sessions.
/// No collapse/expand backdrop is used so clicks outside the panel pass directly to the remote viewport.
struct FloatingHudView: View {
    @ObservedObject var viewModel: AppViewModel
    @ObservedObject var transformState: ViewportTransformState

    @State private var showStreamPopover: Bool = false
    @State private var anchorX: CGFloat = -1
    @State private var anchorY: CGFloat = 14
    @State private var dragStartAnchor: CGPoint?

    private let panelWidth: CGFloat = 338
    private let panelHeight: CGFloat = 144
    private let posXKey = "com.macminiclient.hud.x"
    private let posYKey = "com.macminiclient.hud.y"
    private let hudCoordinateSpace = "FloatingHudContainer"

    var body: some View {
        GeometryReader { geo in
            let containerW = max(geo.size.width, 1)
            let containerH = max(geo.size.height, 1)
            let maxX = max(8, containerW - panelWidth - 8)
            let maxY = max(8, containerH - panelHeight - 8)
            let posX = anchorX < 0 ? max(8, containerW - panelWidth - 16) : min(max(anchorX, 8), maxX)
            let posY = min(max(anchorY, 8), maxY)

            ZStack(alignment: .topLeading) {
                controlGrid(posX: posX, posY: posY, maxX: maxX, maxY: maxY)
                    .offset(x: posX, y: posY)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            .coordinateSpace(name: hudCoordinateSpace)
            .onAppear {
                restorePosition(containerW: containerW)
            }
        }
    }

    // MARK: - Always-Visible 2x6 Floating Control Grid

    private func controlGrid(posX: CGFloat, posY: CGFloat, maxX: CGFloat, maxY: CGFloat) -> some View {
        VStack(spacing: 8) {
            // Draggable header bar with live stats
            HStack(spacing: 6) {
                Circle()
                    .fill(viewModel.micSpeaking ? Color.green : (viewModel.isMicActive ? Color.red : (viewModel.kvmCaptureEnabled ? Color.green : Color.orange)))
                    .frame(width: 6, height: 6)
                Text(headerMetricsText)
                    .font(.system(size: 10, weight: .medium, design: .monospaced))
                    .foregroundColor(.white.opacity(0.85))
                    .lineLimit(1)
                if transformState.roiActive {
                    Text("HD")
                        .font(.system(size: 8.5, weight: .bold))
                        .foregroundColor(.green)
                }
                Spacer(minLength: 2)
                Image(systemName: "line.3.horizontal")
                    .font(.system(size: 9, weight: .semibold))
                    .foregroundColor(.white.opacity(0.45))
            }
            .padding(.horizontal, 4)
            .frame(height: 18)
            .contentShape(Rectangle())
            .gesture(
                DragGesture(minimumDistance: 3, coordinateSpace: .named(hudCoordinateSpace))
                    .onChanged { value in
                        if dragStartAnchor == nil {
                            dragStartAnchor = CGPoint(x: posX, y: posY)
                        }
                        if let start = dragStartAnchor {
                            anchorX = min(max(start.x + value.translation.width, 8), maxX)
                            anchorY = min(max(start.y + value.translation.height, 8), maxY)
                        }
                    }
                    .onEnded { _ in
                        savePosition()
                        dragStartAnchor = nil
                    }
            )
            .help("拖动调整悬浮控制盘位置（⌃⌥Esc 释放 KVM）")

            // 2x6 action grid
            LazyVGrid(columns: Array(repeating: GridItem(.fixed(48), spacing: 6), count: 6), spacing: 6) {
                // 1. KVM Capture
                hudTile(
                    icon: "keyboard",
                    label: viewModel.kvmCaptureEnabled ? "KVM开" : "KVM停",
                    tint: viewModel.kvmCaptureEnabled ? .accentColor : .orange,
                    active: viewModel.kvmCaptureEnabled
                ) {
                    viewModel.toggleKvmCapture()
                }
                .help("键鼠直通开关（⌃⌥Esc 随时释放）")

                // 2. System Shortcuts (⌘Tab / ⌘Space)
                hudTile(
                    icon: "command.square",
                    label: "系统键",
                    tint: .accentColor,
                    active: viewModel.systemShortcutInterceptEnabled
                ) {
                    viewModel.toggleSystemShortcutIntercept()
                }
                .help("拦截 ⌘Tab / ⌘Space 直通远端")

                // 3. Mic Always-On
                hudTile(
                    icon: viewModel.isMicActive ? "mic.fill" : "mic.slash",
                    label: viewModel.micAlwaysOn ? "麦常开" : "麦克风",
                    tint: viewModel.micSpeaking ? .green : .red,
                    active: viewModel.isMicActive
                ) {
                    viewModel.toggleMicAlwaysOn()
                }
                .help("麦克风转发至远端 BlackHole 2ch")

                // 4. Downlink Mac Audio
                hudTile(
                    icon: viewModel.downlinkAudioEnabled ? "speaker.wave.2.fill" : "speaker.slash",
                    label: "Mac声音",
                    tint: .accentColor,
                    active: viewModel.downlinkAudioEnabled
                ) {
                    viewModel.toggleDownlinkAudio()
                }
                .help("监听远端 Mac 系统声音")

                // 5. Stream Settings Popover
                hudTile(
                    icon: "slider.horizontal.3",
                    label: "画质",
                    tint: .accentColor,
                    active: showStreamPopover
                ) {
                    showStreamPopover.toggle()
                }
                .popover(isPresented: $showStreamPopover, arrowEdge: .bottom) {
                    streamSettingsPopover
                }
                .help("视频流分辨率、帧率与画质设置")

                // 6. Zoom / ROI Reset
                hudTile(
                    icon: transformState.roiActive ? "viewfinder.circle.fill" : "arrow.uturn.backward",
                    label: transformState.zoomScale > 1.03 ? String(format: "%.1fx", transformState.zoomScale) : "1.0x",
                    tint: transformState.roiActive ? .green : .secondary,
                    active: transformState.zoomScale > 1.03
                ) {
                    viewModel.resetZoom()
                }
                .help("重置缩放与 ROI（⌃⌥0）")

                // 7. Privacy Curtain
                hudTile(
                    icon: viewModel.privacyCurtainEnabled ? "eye.slash.fill" : "eye",
                    label: "黑屏",
                    tint: .purple,
                    active: viewModel.privacyCurtainEnabled
                ) {
                    viewModel.togglePrivacyCurtain()
                }
                .help("隐私黑屏（隐藏 Mac mini 显示器画面）")

                // 8. Fullscreen KVM
                hudTile(
                    icon: viewModel.isFullScreen ? "arrow.down.right.and.arrow.up.left" : "arrow.up.left.and.arrow.down.right",
                    label: viewModel.isFullScreen ? "退全屏" : "全屏",
                    tint: .accentColor,
                    active: viewModel.isFullScreen
                ) {
                    viewModel.toggleFullScreen()
                }
                .help("切换全屏沉浸式 KVM")

                // 9. More / Disconnect Menu
                Menu {
                    Toggle("连接时自动黑屏遮罩", isOn: Binding(
                        get: { viewModel.autoPrivacyCurtainOnConnect },
                        set: { viewModel.setAutoPrivacyCurtainOnConnect($0) }
                    ))
                    Toggle("连接自动切 1280×720 镜像 (断开恢复双竖屏)", isOn: Binding(
                        get: { viewModel.autoDisplayProfileOnConnect },
                        set: { viewModel.setAutoDisplayProfileOnConnect($0) }
                    ))
                    Button("切换 横屏 1280×720 镜像") {
                        viewModel.applyDisplayProfile("remote_mirrored_720p")
                    }
                    Button("恢复 本地双竖屏") {
                        viewModel.applyDisplayProfile("local_dual_portrait")
                    }
                    Divider()
                    Button("锁屏 Mac mini") {
                        viewModel.lockRemoteScreen()
                    }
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
                    VStack(spacing: 3) {
                        Image(systemName: "ellipsis.circle")
                            .font(.system(size: 14, weight: .medium))
                        Text("更多")
                            .font(.system(size: 9.5, weight: .medium))
                    }
                    .foregroundColor(.white.opacity(0.9))
                    .frame(width: 48, height: 46)
                    .background(Color.white.opacity(0.10), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                }
                .menuStyle(.borderlessButton)
                .menuIndicator(.hidden)
                .frame(width: 48, height: 46)

                // 10-12. Quick Remote Keys (F14 + Numpad 1/2)
                hudKeyTile(label: "F14", code: "f14")
                hudKeyTile(label: "KP1", code: "numpad1")
                hudKeyTile(label: "KP2", code: "numpad2")
            }
        }
        .padding(10)
        .frame(width: panelWidth, height: panelHeight)
        .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
        .background(Color.black.opacity(0.55), in: RoundedRectangle(cornerRadius: 16, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .stroke(Color.white.opacity(0.20), lineWidth: 1)
        )
        .shadow(color: .black.opacity(0.5), radius: 16, y: 6)
    }

    private func hudTile(
        icon: String,
        label: String,
        tint: Color,
        active: Bool,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            VStack(spacing: 3) {
                Image(systemName: icon)
                    .font(.system(size: 14, weight: .medium))
                Text(label)
                    .font(.system(size: 9.5, weight: .medium))
                    .lineLimit(1)
            }
            .foregroundColor(active ? .white : .white.opacity(0.82))
            .frame(width: 48, height: 46)
            .background(
                active ? tint.opacity(0.75) : Color.white.opacity(0.10),
                in: RoundedRectangle(cornerRadius: 10, style: .continuous)
            )
        }
        .buttonStyle(.plain)
    }

    private func hudKeyTile(label: String, code: String) -> some View {
        Button {
            viewModel.sendRemoteKey(code)
        } label: {
            Text(label)
                .font(.system(size: 13, weight: .semibold, design: .rounded))
                .foregroundColor(.white.opacity(0.9))
                .frame(width: 48, height: 46)
                .background(
                    Color.white.opacity(0.10),
                    in: RoundedRectangle(cornerRadius: 10, style: .continuous)
                )
        }
        .buttonStyle(.plain)
        .help("发送远端快捷键 \(label)")
    }

    private var compactRateText: String {
        if viewModel.bandwidthKBps >= 1000 {
            return String(format: "%.1fM", viewModel.bandwidthKBps / 1024.0)
        }
        return String(format: "%.0fK", viewModel.bandwidthKBps)
    }

    private var headerMetricsText: String {
        var parts: [String] = ["\(viewModel.currentFPS)f", compactRateText]
        if let rtt = viewModel.rttMs {
            parts.append("\(rtt)ms")
        }
        return parts.joined(separator: "·")
    }

    private var streamSettingsPopover: some View {
        VStack(alignment: .leading, spacing: 12) {
            VStack(alignment: .leading, spacing: 6) {
                Text("远端屏幕模式")
                    .font(.headline)
                HStack(spacing: 6) {
                    displayProfileButton("横屏 720p", profile: "remote_mirrored_720p")
                    displayProfileButton("双竖屏", profile: "local_dual_portrait")
                }
            }

            Divider()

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
                        set: { viewModel.streamSettings.width = min(max(Int(($0 / 20).rounded()) * 20, 760), 2940) }
                    ),
                    in: 760...2940,
                    step: 20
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
                    Text("\(info.host) (v\(info.serverVersion)) · \(info.displays.count)屏")
                        .font(.caption.bold())
                        .foregroundColor(.secondary)
                    if !transformState.activeResolutionText.isEmpty {
                        Text("当前帧: \(transformState.activeResolutionText)")
                            .font(.caption)
                            .foregroundColor(.secondary)
                    }
                    Text("音频路由: \(info.blackholeName)")
                        .font(.caption)
                        .foregroundColor(info.blackholeFound ? .secondary : .orange)
                }
            }

            HStack {
                Button("推荐 2560·5f·25%") {
                    viewModel.applyRecommendedStreamPreset()
                    showStreamPopover = false
                }
                .controlSize(.small)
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

    private func displayProfileButton(_ title: String, profile: String) -> some View {
        let isActive = viewModel.activeDisplayProfile == profile
        return Button(title) {
            viewModel.applyDisplayProfile(profile)
        }
        .font(.system(size: 11, weight: .medium))
        .frame(maxWidth: .infinity)
        .buttonStyle(.borderedProminent)
        .tint(isActive ? .accentColor : Color.secondary.opacity(0.35))
        .controlSize(.small)
    }

    // MARK: - Persistence

    private func restorePosition(containerW: CGFloat) {
        if UserDefaults.standard.object(forKey: posXKey) != nil {
            anchorX = CGFloat(UserDefaults.standard.double(forKey: posXKey))
            anchorY = CGFloat(UserDefaults.standard.double(forKey: posYKey))
        } else {
            anchorX = max(8, containerW - panelWidth - 16)
            anchorY = 14
        }
    }

    private func savePosition() {
        UserDefaults.standard.set(Double(anchorX), forKey: posXKey)
        UserDefaults.standard.set(Double(anchorY), forKey: posYKey)
    }
}
