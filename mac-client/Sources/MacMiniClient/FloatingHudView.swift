import SwiftUI

/// Always-visible draggable single-row floating control bar for macOS KVM sessions.
/// Automatically docks in the bottom-center letterbox black bar at minimum zoom,
/// while remaining freely draggable anywhere inside the window.
struct FloatingHudView: View {
    @ObservedObject var viewModel: AppViewModel
    @ObservedObject var transformState: ViewportTransformState

    @State private var showStreamPopover: Bool = false
    @State private var hasManualPosition: Bool = false
    @State private var anchorX: CGFloat = -1
    @State private var anchorY: CGFloat = -1
    @State private var dragStartAnchor: CGPoint?

    static let panelHeight: CGFloat = 54
    static let dockedTopGap: CGFloat = 4
    static let dockedBottomMargin: CGFloat = 4
    static let dockedVerticalClearance: CGFloat = dockedTopGap + dockedBottomMargin

    private let panelWidth: CGFloat = 724
    private let panelHeight: CGFloat = FloatingHudView.panelHeight
    private let tileWidth: CGFloat = 46
    private let tileHeight: CGFloat = 42
    private let hudCoordinateSpace = "FloatingHudContainer"

    var body: some View {
        GeometryReader { geo in
            let containerW = max(geo.size.width, 1)
            let containerH = max(geo.size.height, 1)
            let maxX = max(8, containerW - panelWidth - 8)
            let maxY = max(8, containerH - panelHeight - 8)
            let docked = dockedPosition(containerW: containerW, containerH: containerH)
            let posX = hasManualPosition && anchorX >= 0 ? min(max(anchorX, 8), maxX) : docked.x
            let posY = hasManualPosition && anchorY >= 0 ? min(max(anchorY, 8), maxY) : docked.y

            ZStack(alignment: .topLeading) {
                controlBar(posX: posX, posY: posY, maxX: maxX, maxY: maxY)
                    .offset(x: posX, y: posY)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            .coordinateSpace(name: hudCoordinateSpace)
            .onChange(of: transformState.zoomScale) { oldScale, newScale in
                if oldScale > 1.01 && newScale <= 1.01 {
                    withAnimation(.easeOut(duration: 0.18)) {
                        hasManualPosition = false
                    }
                }
            }
            .onChange(of: viewModel.resetZoomTrigger) { _, _ in
                withAnimation(.easeOut(duration: 0.18)) {
                    hasManualPosition = false
                }
            }
        }
    }

    // MARK: - Single-Row Floating Control Bar

    private func controlBar(posX: CGFloat, posY: CGFloat, maxX: CGFloat, maxY: CGFloat) -> some View {
        HStack(spacing: 5) {
            // Draggable status & live metrics handle
            HStack(spacing: 5) {
                Image(systemName: "line.3.horizontal")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundColor(.white.opacity(0.55))

                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 4) {
                        Circle()
                            .fill(statusDotColor)
                            .frame(width: 6, height: 6)
                        Text("\(viewModel.currentFPS)f·\(compactRateText)")
                            .font(.system(size: 9.5, weight: .medium, design: .monospaced))
                            .foregroundColor(.white.opacity(0.92))
                            .lineLimit(1)
                            .minimumScaleFactor(0.85)
                    }
                    HStack(spacing: 4) {
                        Text(viewModel.rttMs.map { "\($0)ms" } ?? "--ms")
                            .font(.system(size: 9, weight: .regular, design: .monospaced))
                            .foregroundColor(.white.opacity(viewModel.rttMs != nil ? 0.72 : 0.50))
                            .lineLimit(1)
                        if transformState.roiActive {
                            Text("HD")
                                .font(.system(size: 8.5, weight: .bold))
                                .foregroundColor(.green)
                        }
                    }
                }
            }
            .frame(width: 84, height: tileHeight, alignment: .leading)
            .contentShape(Rectangle())
            .gesture(hudDragGesture(posX: posX, posY: posY, maxX: maxX, maxY: maxY))
            .help("拖动调整悬浮控制条位置（⌃⌥Esc 释放 KVM）")

            barDivider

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
            .popover(isPresented: $showStreamPopover, arrowEdge: .top) {
                streamSettingsPopover
            }
            .help("视频流分辨率、帧率与画质设置")

            // 6. Zoom / ROI Reset
            hudTile(
                icon: transformState.roiActive ? "viewfinder.circle.fill" : "arrow.uturn.backward",
                label: transformState.zoomScale > 1.03 ? String(format: "%.1fx", transformState.zoomScale) : "1.0x",
                tint: transformState.roiActive ? .green : Color(white: 0.42),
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
                VStack(spacing: 2.5) {
                    Image(systemName: "ellipsis.circle")
                        .font(.system(size: 13.5, weight: .medium))
                    Text("更多")
                        .font(.system(size: 9, weight: .medium))
                }
                .foregroundColor(.white.opacity(0.92))
                .frame(width: tileWidth, height: tileHeight)
                .background(Color.white.opacity(0.12), in: RoundedRectangle(cornerRadius: 9, style: .continuous))
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .frame(width: tileWidth, height: tileHeight)

            barDivider

            // 10-12. Quick Remote Keys (F14 + Numpad 1/2)
            hudKeyTile(label: "F14", code: "f14")
            hudKeyTile(label: "KP1", code: "numpad1")
            hudKeyTile(label: "KP2", code: "numpad2")
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 6)
        .frame(width: panelWidth, height: panelHeight)
        .background(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .fill(Color(red: 0.08, green: 0.08, blue: 0.10).opacity(0.84))
        )
        .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .stroke(Color.white.opacity(0.22), lineWidth: 1)
        )
        .environment(\.colorScheme, .dark)
        .shadow(color: .black.opacity(0.5), radius: 14, y: 5)
        .gesture(hudDragGesture(posX: posX, posY: posY, maxX: maxX, maxY: maxY))
    }

    private var barDivider: some View {
        Rectangle()
            .fill(Color.white.opacity(0.16))
            .frame(width: 1, height: 24)
    }

    private var statusDotColor: Color {
        if viewModel.micSpeaking {
            return .green
        }
        if viewModel.isMicActive {
            return .red
        }
        return viewModel.kvmCaptureEnabled ? .green : .orange
    }

    private func hudDragGesture(posX: CGFloat, posY: CGFloat, maxX: CGFloat, maxY: CGFloat) -> some Gesture {
        DragGesture(minimumDistance: 3, coordinateSpace: .named(hudCoordinateSpace))
            .onChanged { value in
                if dragStartAnchor == nil {
                    dragStartAnchor = CGPoint(x: posX, y: posY)
                }
                if let start = dragStartAnchor {
                    hasManualPosition = true
                    anchorX = min(max(start.x + value.translation.width, 8), maxX)
                    anchorY = min(max(start.y + value.translation.height, 8), maxY)
                }
            }
            .onEnded { _ in
                dragStartAnchor = nil
            }
    }

    private func dockedPosition(containerW: CGFloat, containerH: CGFloat) -> CGPoint {
        let maxX = max(8, containerW - panelWidth - 8)
        let dockedMaxY = max(8, containerH - panelHeight - Self.dockedBottomMargin)
        let x = min(max((containerW - panelWidth) * 0.5, 8), maxX)
        let bottomBar = transformState.bottomBlackBarHeight
        let y: CGFloat
        if bottomBar >= panelHeight + Self.dockedVerticalClearance {
            y = containerH - bottomBar + (bottomBar - panelHeight) * 0.5
        } else {
            y = dockedMaxY
        }
        return CGPoint(x: x, y: min(max(y, 8), dockedMaxY))
    }

    private func hudTile(
        icon: String,
        label: String,
        tint: Color,
        active: Bool,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            VStack(spacing: 2.5) {
                Image(systemName: icon)
                    .font(.system(size: 13.5, weight: .medium))
                Text(label)
                    .font(.system(size: 9, weight: .medium))
                    .lineLimit(1)
            }
            .foregroundColor(active ? .white : .white.opacity(0.88))
            .frame(width: tileWidth, height: tileHeight)
            .background(
                active ? tint.opacity(0.82) : Color.white.opacity(0.12),
                in: RoundedRectangle(cornerRadius: 9, style: .continuous)
            )
        }
        .buttonStyle(.plain)
    }

    private func hudKeyTile(label: String, code: String) -> some View {
        Button {
            viewModel.sendRemoteKey(code)
        } label: {
            Text(label)
                .font(.system(size: 12.5, weight: .semibold, design: .rounded))
                .foregroundColor(.white.opacity(0.92))
                .frame(width: tileWidth, height: tileHeight)
                .background(
                    Color.white.opacity(0.12),
                    in: RoundedRectangle(cornerRadius: 9, style: .continuous)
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

    @ViewBuilder
    private func displayProfileButton(_ title: String, profile: String) -> some View {
        let isActive = viewModel.activeDisplayProfile == profile
        if isActive {
            Button(title) {
                viewModel.applyDisplayProfile(profile)
            }
            .font(.system(size: 11, weight: .medium))
            .frame(maxWidth: .infinity)
            .buttonStyle(.borderedProminent)
            .tint(.accentColor)
            .controlSize(.small)
        } else {
            Button(title) {
                viewModel.applyDisplayProfile(profile)
            }
            .font(.system(size: 11, weight: .medium))
            .frame(maxWidth: .infinity)
            .buttonStyle(.bordered)
            .controlSize(.small)
        }
    }
}
