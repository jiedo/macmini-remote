import SwiftUI

struct SettingsView: View {
    @EnvironmentObject private var model: AppViewModel
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            Form {
                inputSection
                streamSection
                sessionSection
                if let info = model.serverInfo, model.connectionState.isConnected {
                    serverSection(info)
                }
                gestureHelpSection
                aboutSection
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

    private var inputSection: some View {
        Section {
            Picker("触摸方式", selection: $model.preferences.inputMode) {
                ForEach(TouchInputMode.allCases) { mode in
                    Label(mode.title, systemImage: mode.symbol).tag(mode)
                }
            }
            if model.preferences.inputMode == .trackpad {
                VStack(alignment: .leading) {
                    Text("指针速度 \(model.preferences.trackpadSensitivity, specifier: "%.1f")×")
                    Slider(value: $model.preferences.trackpadSensitivity, in: 0.6...4.0, step: 0.1)
                }
            }
            VStack(alignment: .leading) {
                Text("滚动速度 \(model.preferences.scrollSpeed, specifier: "%.1f")×")
                Slider(value: $model.preferences.scrollSpeed, in: 0.8...5.0, step: 0.1)
            }
            Toggle("反向滚动", isOn: $model.preferences.invertScroll)
            Toggle("触感反馈", isOn: $model.preferences.hapticsEnabled)
        } header: {
            Text("输入")
        } footer: {
            Text("外接蓝牙键盘的按键会原样透传到 Mac（由 Mac 输入法处理）。⌘Tab、⌘Space 等少数组合会被 iOS 系统占用，可使用快捷键栏发送。")
        }
    }

    private var streamSection: some View {
        Section {
            ForEach(StreamPreset.allCases) { preset in
                Button {
                    model.applyPreset(preset)
                } label: {
                    HStack {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(preset.title).foregroundStyle(.primary)
                            Text(preset.detail).font(.caption).foregroundStyle(.secondary)
                        }
                        Spacer()
                        if StreamPreset.matching(model.streamSettings) == preset {
                            Image(systemName: "checkmark").foregroundStyle(.tint)
                        }
                    }
                }
            }
            Toggle("显示 Mac 光标", isOn: Binding(
                get: { model.streamSettings.showsCursor },
                set: { model.setShowsCursor($0) }
            ))
            Toggle("后台时暂停视频", isOn: $model.preferences.pauseVideoInBackground)
            Toggle("显示连接状态浮层", isOn: $model.preferences.showStatsOverlay)
        } header: {
            Text("画面")
        } footer: {
            Text("双指放大后，Mac 只传输可见区域的 1:1 Retina 高清画面（ROI）。蜂窝网络下建议使用「省流」。")
        }
    }

    private var sessionSection: some View {
        Section {
            Toggle("连接时自动开启隐私幕布", isOn: $model.preferences.autoPrivacyCurtainOnConnect)
            Toggle("连接时自动切换 Mac 显示配置", isOn: $model.preferences.autoDisplayProfileOnConnect)
            Toggle("断线自动重连", isOn: $model.preferences.autoReconnect)
            Toggle("会话中保持屏幕常亮", isOn: $model.preferences.keepScreenAwake)
        } header: {
            Text("会话")
        } footer: {
            Text("自动切换会根据手机横竖屏选择 Mac 的 720p 横屏或竖屏镜像，使画面铺满手机屏幕。")
        }
    }

    private func serverSection(_ info: ServerHelloInfo) -> some View {
        Section("当前 Mac") {
            LabeledContent("主机", value: info.host)
            LabeledContent("服务端版本", value: "v\(info.serverVersion)")
            LabeledContent("桌面", value: "\(info.desktopWidth)×\(info.desktopHeight) · \(info.displays.count) 屏")
            permissionRow("辅助功能", granted: info.accessibilityGranted)
            permissionRow("屏幕录制", granted: info.screenRecordingGranted)
            permissionRow(info.blackholeFound ? info.blackholeName : "BlackHole 2ch", granted: info.blackholeFound)
        }
    }

    private func permissionRow(_ title: String, granted: Bool) -> some View {
        LabeledContent(title) {
            Label(granted ? "正常" : "未就绪", systemImage: granted ? "checkmark.circle.fill" : "exclamationmark.triangle.fill")
                .foregroundStyle(granted ? .green : .orange)
        }
    }

    private var gestureHelpSection: some View {
        Section("手势") {
            gestureRow("hand.tap", "轻点 / 双击", "左键单击 / 双击")
            gestureRow("hand.tap.fill", "双击后按住拖动", "左键拖拽（选中文本、移动窗口）")
            gestureRow("hand.point.up.left", "长按 / 双指轻点", "右键")
            gestureRow("hand.draw", "单指拖动", "触屏：滚动或平移放大画面；触控板：移动指针")
            gestureRow("arrow.up.and.down", "双指拖动", "滚动")
            gestureRow("arrow.up.left.and.arrow.down.right", "双指捏合", "缩放（最大 5×），缩小到底自动还原")
        }
    }

    private func gestureRow(_ symbol: String, _ title: String, _ detail: String) -> some View {
        HStack(spacing: 12) {
            Image(systemName: symbol)
                .frame(width: 28)
                .foregroundStyle(.tint)
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                Text(detail).font(.caption).foregroundStyle(.secondary)
            }
        }
    }

    private var aboutSection: some View {
        Section {
            LabeledContent("版本", value: "v\(ClientProtocol.appVersion)")
            LabeledContent("协议", value: "v\(ClientProtocol.protocolMajor) · H.264 + IMA-ADPCM")
        } header: {
            Text("关于")
        }
    }
}
