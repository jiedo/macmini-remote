import SwiftUI

/// Draggable floating HUD button mirroring pad-app's FloatingHud:
/// - Collapsed: compact 46x46 translucent pill/orb showing live status & bandwidth, draggable anywhere.
/// - Expanded: compact 3x3 floating control grid with KVM, audio, stream settings, privacy curtain, fullscreen & disconnect.
struct FloatingHudView: View {
    @ObservedObject var viewModel: AppViewModel
    @ObservedObject var transformState: ViewportTransformState

    @State private var isExpanded: Bool = false
    @State private var showStreamPopover: Bool = false
    @State private var anchorX: CGFloat = -1
    @State private var anchorY: CGFloat = 14
    @State private var dragStartAnchor: CGPoint?
    @State private var isDragging: Bool = false

    private let compactSize: CGFloat = 46
    private let expandedWidth: CGFloat = 176
    private let expandedHeight: CGFloat = 204
    private let posXKey = "com.macminiclient.hud.x"
    private let posYKey = "com.macminiclient.hud.y"
    private let hudCoordinateSpace = "FloatingHudContainer"

    var body: some View {
        GeometryReader { geo in
            let containerW = max(geo.size.width, 1)
            let containerH = max(geo.size.height, 1)
            let safeAnchorX = anchorX < 0 ? (containerW - compactSize - 16) : min(max(anchorX, 8), max(8, containerW - compactSize - 8))
            let safeAnchorY = min(max(anchorY, 8), max(8, containerH - compactSize - 8))

            let currentW = isExpanded ? expandedWidth : compactSize
            let currentH = isExpanded ? expandedHeight : compactSize
            let centerOffsetX = isExpanded ? (expandedWidth - compactSize) * 0.5 : 0
            let centerOffsetY = isExpanded ? (expandedHeight - compactSize) * 0.5 : 0
            let posX = min(max(safeAnchorX - centerOffsetX, 8), max(8, containerW - currentW - 8))
            let posY = min(max(safeAnchorY - centerOffsetY, 8), max(8, containerH - currentH - 8))

            ZStack(alignment: .topLeading) {
                if isExpanded {
                    // Tap outside to collapse
                    Color.black.opacity(0.001)
                        .ignoresSafeArea()
                        .onTapGesture {
                            withAnimation(.spring(response: 0.22, dampingFraction: 0.85)) {
                                isExpanded = false
                            }
                        }
                }

                Group {
                    if isExpanded {
                        expandedGrid(containerW: containerW, containerH: containerH, safeAnchorX: safeAnchorX, safeAnchorY: safeAnchorY)
                    } else {
                        collapsedButton(containerW: containerW, containerH: containerH, safeAnchorX: safeAnchorX, safeAnchorY: safeAnchorY)
                    }
                }
                .offset(x: posX, y: posY)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            .coordinateSpace(name: hudCoordinateSpace)
            .onAppear {
                restorePosition(containerW: containerW)
            }
        }
    }

    // MARK: - Collapsed Floating Orb

    private func collapsedButton(containerW: CGFloat, containerH: CGFloat, safeAnchorX: CGFloat, safeAnchorY: CGFloat) -> some View {
        VStack(spacing: 2) {
            HStack(spacing: 3) {
                Circle()
                    .fill(viewModel.micSpeaking ? Color.green : (viewModel.isMicActive ? Color.red : (viewModel.kvmCaptureEnabled ? Color.green : Color.orange)))
                    .frame(width: 6, height: 6)
                if transformState.roiActive {
                    Text("HD")
                        .font(.system(size: 8, weight: .bold))
                        .foregroundColor(.green)
                }
            }
            Text(compactRateText)
                .font(.system(size: 9.5, weight: .semibold, design: .monospaced))
                .foregroundColor(.white.opacity(0.92))
                .lineLimit(1)
        }
        .frame(width: compactSize, height: compactSize)
        .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        .background(Color.black.opacity(0.45), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .stroke(Color.white.opacity(0.22), lineWidth: 1)
        )
        .shadow(color: .black.opacity(0.45), radius: 10, y: 4)
        .contentShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
        .gesture(
            DragGesture(minimumDistance: 0, coordinateSpace: .named(hudCoordinateSpace))
                .onChanged { value in
                    if dragStartAnchor == nil {
                        dragStartAnchor = CGPoint(x: safeAnchorX, y: safeAnchorY)
                    }
                    let dist = hypot(value.translation.width, value.translation.height)
                    if dist > 4 {
                        isDragging = true
                    }
                    if isDragging, let start = dragStartAnchor {
                        anchorX = min(max(start.x + value.translation.width, 8), max(8, containerW - compactSize - 8))
                        anchorY = min(max(start.y + value.translation.height, 8), max(8, containerH - compactSize - 8))
                    }
                }
                .onEnded { _ in
                    if isDragging {
                        savePosition()
                    } else {
                        withAnimation(.spring(response: 0.22, dampingFraction: 0.85)) {
                            isExpanded = true
                        }
                    }
                    dragStartAnchor = nil
                    isDragging = false
                }
        )
        .help("点击展开悬浮控制盘，拖动可调整位置（⌃⌥Esc 释放 KVM）")
    }

    // MARK: - Expanded 3x3 Floating Control Grid

    private func expandedGrid(containerW: CGFloat, containerH: CGFloat, safeAnchorX: CGFloat, safeAnchorY: CGFloat) -> some View {
        VStack(spacing: 8) {
            // Draggable header bar with live stats + collapse button
            HStack(spacing: 6) {
                Circle()
                    .fill(Color.green)
                    .frame(width: 6, height: 6)
                Text(headerMetricsText)
                    .font(.system(size: 10, weight: .medium, design: .monospaced))
                    .foregroundColor(.white.opacity(0.85))
                    .lineLimit(1)
                Spacer(minLength: 2)
                Button {
                    withAnimation(.spring(response: 0.22, dampingFraction: 0.85)) {
                        isExpanded = false
                    }
                } label: {
                    Image(systemName: "xmark")
                        .font(.system(size: 9, weight: .bold))
                        .foregroundColor(.white.opacity(0.75))
                        .frame(width: 18, height: 18)
                        .background(Color.white.opacity(0.12), in: Circle())
                }
                .buttonStyle(.plain)
            }
            .padding(.horizontal, 4)
            .contentShape(Rectangle())
            .gesture(
                DragGesture(minimumDistance: 3, coordinateSpace: .named(hudCoordinateSpace))
                    .onChanged { value in
                        if dragStartAnchor == nil {
                            dragStartAnchor = CGPoint(x: safeAnchorX, y: safeAnchorY)
                        }
                        if let start = dragStartAnchor {
                            anchorX = min(max(start.x + value.translation.width, 8), max(8, containerW - compactSize - 8))
                            anchorY = min(max(start.y + value.translation.height, 8), max(8, containerH - compactSize - 8))
                        }
                    }
                    .onEnded { _ in
                        savePosition()
                        dragStartAnchor = nil
                    }
            )

            // 3x3 action grid
            LazyVGrid(columns: Array(repeating: GridItem(.fixed(48), spacing: 6), count: 3), spacing: 6) {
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
            }
        }
        .padding(10)
        .frame(width: expandedWidth, height: expandedHeight)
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

    // MARK: - Persistence

    private func restorePosition(containerW: CGFloat) {
        if UserDefaults.standard.object(forKey: posXKey) != nil {
            anchorX = CGFloat(UserDefaults.standard.double(forKey: posXKey))
            anchorY = CGFloat(UserDefaults.standard.double(forKey: posYKey))
        } else {
            anchorX = max(8, containerW - compactSize - 16)
            anchorY = 14
        }
    }

    private func savePosition() {
        UserDefaults.standard.set(Double(anchorX), forKey: posXKey)
        UserDefaults.standard.set(Double(anchorY), forKey: posYKey)
    }
}
