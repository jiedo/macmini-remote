import SwiftUI
import AppKit

struct ContentView: View {
    @ObservedObject var viewModel: AppViewModel
    @ObservedObject var transformState: ViewportTransformState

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
                        .background(
                            Capsule()
                                .fill(Color(red: 0.08, green: 0.08, blue: 0.10).opacity(0.86))
                        )
                        .background(.ultraThinMaterial, in: Capsule())
                        .overlay(Capsule().stroke(Color.white.opacity(0.22), lineWidth: 1))
                        .environment(\.colorScheme, .dark)
                        .shadow(color: .black.opacity(0.35), radius: 12, y: 4)
                        .padding(.bottom, viewModel.connectionState.isConnected ? 74 : 22)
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
                        presetButton("推荐 2560@5", width: 2560, fps: 5, quality: 0.25)
                        presetButton("超清 2940@30", width: 2940, fps: 30, quality: 0.85)
                        presetButton("高清 1920@30", width: 1920, fps: 30, quality: 0.78)
                        presetButton("均衡 1600@30", width: 1600, fps: 30, quality: 0.65)
                    }

                    VStack(alignment: .leading, spacing: 6) {
                        Toggle("连接后自动开启远程黑屏遮罩", isOn: Binding(
                            get: { viewModel.autoPrivacyCurtainOnConnect },
                            set: { viewModel.setAutoPrivacyCurtainOnConnect($0) }
                        ))
                        .toggleStyle(.switch)
                        .controlSize(.small)
                        .font(.caption)

                        Toggle("连接自动切 1280×720 镜像（断开恢复双竖屏）", isOn: Binding(
                            get: { viewModel.autoDisplayProfileOnConnect },
                            set: { viewModel.setAutoDisplayProfileOnConnect($0) }
                        ))
                        .toggleStyle(.switch)
                        .controlSize(.small)
                        .font(.caption)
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
                    Text("快捷键提示：双指捏合放大自动启用局部高清 ROI · 放大后鼠标移至窗口边缘自动滚屏 · Option + 双指滑动平移 · ⌃⌥0 重置缩放 · ⌃⌥Esc 释放 KVM")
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
        ZStack {
            Color.black.ignoresSafeArea()

            KVMViewportRepresentable(
                client: viewModel.client,
                rendererHub: viewModel.rendererHub,
                transformState: viewModel.transformState,
                displays: viewModel.renderDisplays,
                desktopBounds: viewModel.desktopBounds,
                kvmCaptureEnabled: viewModel.kvmCaptureEnabled,
                resetZoomTrigger: viewModel.resetZoomTrigger,
                onEscapeHatch: {
                    viewModel.handleEscapeHatch()
                }
            )
            .ignoresSafeArea()

            FloatingHudView(viewModel: viewModel, transformState: transformState)
        }
    }
}
