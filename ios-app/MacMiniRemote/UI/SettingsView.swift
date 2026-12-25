import SwiftUI

struct SettingsView: View {
    @EnvironmentObject private var model: AppViewModel
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            List {
                Section {
                    NavigationLink {
                        DisplaySettingsPage()
                    } label: {
                        row("显示", symbol: "display", value: StreamPreset.matching(model.streamSettings)?.title ?? "自定义")
                    }
                    NavigationLink {
                        InputSettingsPage()
                    } label: {
                        row("操作", symbol: "hand.tap", value: model.preferences.inputMode.title)
                    }
                    NavigationLink {
                        VoiceSettingsPage()
                    } label: {
                        row("语音与声音", symbol: "waveform", value: nil)
                    }
                    NavigationLink {
                        ConnectionSettingsPage()
                    } label: {
                        row("连接", symbol: "network", value: nil)
                    }
                }
                if let info = model.serverInfo, model.connectionState.isConnected {
                    serverSection(info)
                }
                Section {
                    NavigationLink {
                        GestureHelpPage()
                    } label: {
                        Label("手势说明", systemImage: "hand.draw")
                    }
                    LabeledContent("版本", value: "v\(ClientProtocol.appVersion)")
                }
            }
            .navigationTitle("设置")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("完成") { dismiss() }
                }
            }
        }
    }

    private func row(_ title: String, symbol: String, value: String?) -> some View {
        LabeledContent {
            if let value { Text(value) }
        } label: {
            Label(title, systemImage: symbol)
        }
    }

    private func serverSection(_ info: ServerHelloInfo) -> some View {
        Section("当前 Mac") {
            LabeledContent("主机", value: info.host)
            LabeledContent("服务端版本", value: "v\(info.serverVersion)")
            LabeledContent("桌面", value: "\(info.desktopWidth)×\(info.desktopHeight) · \(info.displays.count) 屏")
            statusRow("辅助功能权限", ready: info.accessibilityGranted)
            statusRow("屏幕录制权限", ready: info.screenRecordingGranted)
            statusRow("语音输入设备", ready: info.blackholeFound)
        }
    }

    private func statusRow(_ title: String, ready: Bool) -> some View {
        LabeledContent(title) {
            Label(ready ? "正常" : "未就绪", systemImage: ready ? "checkmark.circle.fill" : "exclamationmark.triangle.fill")
                .foregroundStyle(ready ? .green : .orange)
        }
    }
}

// MARK: - Display

private struct DisplaySettingsPage: View {
    @EnvironmentObject private var model: AppViewModel

    /// Frame rate choice: nil means automatic.
    private var fpsSelection: Binding<Int?> {
        Binding(
            get: { model.streamSettings.isAdaptive ? nil : model.streamSettings.fps },
            set: { fps in
                model.updateStreamSettings {
                    $0.fps = fps ?? StreamSettings.adaptiveBaseFps
                    $0.adaptiveFps = fps == nil
                }
            }
        )
    }

    var body: some View {
        Form {
            Section {
                ForEach(StreamPreset.allCases) { preset in
                    Button {
                        model.applyPreset(preset)
                    } label: {
                        HStack {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(preset.title).foregroundStyle(.primary)
                                Text(preset.purpose).font(.caption).foregroundStyle(.secondary)
                            }
                            Spacer()
                            if StreamPreset.matching(model.streamSettings) == preset {
                                Image(systemName: "checkmark").foregroundStyle(.tint)
                            }
                        }
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityAddTraits(StreamPreset.matching(model.streamSettings) == preset ? .isSelected : [])
                }
            } header: {
                Text("画质")
            } footer: {
                Text("当前：\(model.streamSettings.summary)")
            }

            Section {
                Toggle("放大时局部高清", isOn: $model.preferences.hdZoomEnabled)
                Toggle("显示 Mac 光标", isOn: Binding(
                    get: { model.streamSettings.showsCursor },
                    set: { model.setShowsCursor($0) }
                ))
                Toggle("显示连接状态", isOn: $model.preferences.showStatsOverlay)
            } footer: {
                Text("使用 iPad 鼠标或触控板时，可关闭 Mac 光标，避免出现两个指针。")
            }

            Section {
                Picker("画面宽度", selection: Binding(
                    get: { model.streamSettings.width },
                    set: { width in model.updateStreamSettings { $0.width = width } }
                )) {
                    ForEach(options(StreamSettings.widthOptions, including: model.streamSettings.width), id: \.self) {
                        Text("\(String($0)) px").tag($0)
                    }
                }
                Picker("帧率", selection: fpsSelection) {
                    Text("自动").tag(Int?.none)
                    ForEach(StreamSettings.fpsOptions, id: \.self) {
                        Text("\($0) fps").tag(Optional($0))
                    }
                }
                Picker("压缩质量", selection: Binding(
                    get: { model.streamSettings.quality },
                    set: { quality in model.updateStreamSettings { $0.quality = quality } }
                )) {
                    ForEach(options(StreamSettings.qualityOptions, including: model.streamSettings.quality), id: \.self) {
                        Text("\(Int(($0 * 100).rounded()))%").tag($0)
                    }
                }
            } header: {
                Text("高级")
            } footer: {
                Text("自动帧率：静止时 \(StreamSettings.adaptiveBaseFps) fps，操作时升到 30 fps，停手 1 秒后回落。")
            }
        }
        .navigationTitle("显示")
        .navigationBarTitleDisplayMode(.inline)
    }

    /// A picker without a matching tag shows nothing, so keep the current value selectable.
    private func options<T: Comparable & Hashable>(_ values: [T], including current: T) -> [T] {
        values.contains(current) ? values : (values + [current]).sorted()
    }
}

// MARK: - Input

private struct InputSettingsPage: View {
    @EnvironmentObject private var model: AppViewModel

    var body: some View {
        Form {
            Section {
                Picker("触摸方式", selection: $model.preferences.inputMode) {
                    ForEach(TouchInputMode.allCases) { Text($0.title).tag($0) }
                }
                .pickerStyle(.segmented)
                if model.preferences.inputMode == .trackpad {
                    slider("指针速度", value: $model.preferences.trackpadSensitivity, range: 0.6...4.0)
                }
            } header: {
                Text("触摸方式")
            } footer: {
                Text(model.preferences.inputMode == .direct
                     ? "点哪里，Mac 就在哪里单击。"
                     : "整个屏幕当作触控板，手指移动 Mac 的光标。")
            }

            Section("滚动") {
                slider("滚动速度", value: $model.preferences.scrollSpeed, range: 0.8...5.0)
                Toggle("反向滚动", isOn: $model.preferences.invertScroll)
            }

            Section {
                Toggle("三指切换桌面", isOn: $model.preferences.threeFingerGestures)
                Toggle("触感反馈", isOn: $model.preferences.hapticsEnabled)
            } footer: {
                Text("三指左右滑切换桌面，三指上滑打开调度中心。")
            }

            Section("文本输入") {
                Toggle("发送后自动回车", isOn: $model.preferences.sendEnterAfterCompose)
            }

            Section("外接键盘") {
                Text("按键原样传给 Mac，由 Mac 输入法处理。⌘Tab、⌘Space 等组合会被系统占用，请用快捷键栏发送。")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
        }
        .navigationTitle("操作")
        .navigationBarTitleDisplayMode(.inline)
    }

    private func slider(_ title: String, value: Binding<Double>, range: ClosedRange<Double>) -> some View {
        VStack(alignment: .leading) {
            LabeledContent(title) {
                Text("\(value.wrappedValue, specifier: "%.1f")×").monospacedDigit()
            }
            Slider(value: value, in: range, step: 0.1) { Text(title) }
        }
    }
}

// MARK: - Voice

private struct VoiceSettingsPage: View {
    @EnvironmentObject private var model: AppViewModel

    var body: some View {
        Form {
            Section {
                Toggle("同时按住 Mac 的 Fn 键", isOn: $model.preferences.voiceKeyHoldsFn)
            } header: {
                Text("语音键")
            } footer: {
                Text("按住说话、松开结束；轻点锁定，再点一次结束。开启后可直接触发 Mac 上用 Fn 唤起的语音输入。")
            }

            Section {
                Toggle("连接时自动播放 Mac 声音", isOn: $model.preferences.autoPlayMacAudioOnConnect)
            } header: {
                Text("默认声音")
            } footer: {
                Text("使用 16kHz 单声道 IMA-ADPCM 压缩与静音门控：Mac 静音时 0 KB/s，有声音时约 8 KB/s，支持 AirPods 与后台播放。")
            }

            Section {
                Toggle("播放 Mac 声音", isOn: Binding(
                    get: { model.downlinkAudioEnabled },
                    set: { _ in model.toggleDownlinkAudio() }
                ))
                Toggle("麦克风常开", isOn: Binding(
                    get: { model.micAlwaysOn },
                    set: { _ in model.toggleMicAlwaysOn() }
                ))
            } header: {
                Text("本次会话")
            } footer: {
                if let info = model.serverInfo {
                    Text(info.blackholeFound
                         ? "手机语音会送到 Mac 的「\(info.blackholeName)」，请在 Mac 上把它选为麦克风。"
                         : "Mac 未安装 BlackHole 2ch，手机语音无法作为麦克风使用。")
                } else {
                    Text("连接 Mac 后可用。")
                }
            }
            .disabled(!model.connectionState.isConnected)
        }
        .navigationTitle("语音与声音")
        .navigationBarTitleDisplayMode(.inline)
    }
}

// MARK: - Connection

private struct ConnectionSettingsPage: View {
    @EnvironmentObject private var model: AppViewModel

    var body: some View {
        Form {
            Section {
                Toggle("SSH 连接时自动开启隐私幕布", isOn: $model.preferences.autoPrivacyCurtainOnConnect)
                Toggle("自动切换 Mac 分辨率", isOn: $model.preferences.autoDisplayProfileOnConnect)
            } header: {
                Text("连接时")
            } footer: {
                Text("隐私幕布会让 Mac 本地屏幕变黑。分辨率按手机横竖屏选择，使画面铺满屏幕。")
            }

            Section {
                Toggle("断线自动重连", isOn: $model.preferences.autoReconnect)
                Toggle("保持屏幕常亮", isOn: $model.preferences.keepScreenAwake)
                Toggle("后台暂停视频", isOn: $model.preferences.pauseVideoInBackground)
            } header: {
                Text("会话中")
            } footer: {
                Text("被其他设备接管或版本不兼容时不会自动重连。")
            }
        }
        .navigationTitle("连接")
        .navigationBarTitleDisplayMode(.inline)
    }
}

// MARK: - Gesture help

private struct GestureHelpPage: View {
    var body: some View {
        List {
            Section("单指") {
                row("hand.tap", "轻点 / 双击", "左键单击 / 双击")
                row("hand.point.up.left", "长按后松开", "右键")
                row("hand.point.up.left.and.text", "长按后移动", "左键拖拽，用于选中文字、移动窗口")
                row("hand.tap.fill", "双击后按住移动", "左键拖拽")
                row("hand.draw", "拖动", "触屏直点：滚动，放大后平移画面；触控板：移动光标")
            }
            Section("多指") {
                row("hand.raised.fingers.spread", "双指轻点", "右键")
                row("arrow.up.and.down", "双指拖动", "滚动")
                row("arrow.up.left.and.arrow.down.right", "双指捏合", "缩放，最大 5×")
                row("rectangle.split.3x1", "三指左右滑", "切换桌面")
                row("rectangle.3.group", "三指上滑", "调度中心")
            }
            Section("鼠标与触控板") {
                row("computermouse", "外接设备", "移动、左右键、中键、拖拽和滚动直接作用于 Mac")
            }
        }
        .navigationTitle("手势说明")
        .navigationBarTitleDisplayMode(.inline)
    }

    private func row(_ symbol: String, _ title: String, _ detail: String) -> some View {
        HStack(spacing: 12) {
            Image(systemName: symbol)
                .frame(width: 28)
                .foregroundStyle(.tint)
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                Text(detail).font(.caption).foregroundStyle(.secondary)
            }
        }
        .accessibilityElement(children: .combine)
    }
}
