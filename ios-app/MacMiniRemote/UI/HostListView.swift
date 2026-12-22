import SwiftUI

struct HostListView: View {
    @EnvironmentObject private var model: AppViewModel
    @State private var editingProfile: HostProfile?
    @State private var showingSettings = false
    @State private var pendingDelete: HostProfile?

    var body: some View {
        NavigationStack {
            Group {
                if model.profiles.isEmpty {
                    emptyState
                } else {
                    hostList
                }
            }
            .navigationTitle("Mac Remote")
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button {
                        showingSettings = true
                    } label: {
                        Image(systemName: "gearshape")
                    }
                    .accessibilityLabel("设置")
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button {
                        editingProfile = HostProfile(name: "", host: "", port: 8765)
                    } label: {
                        Image(systemName: "plus")
                    }
                    .accessibilityLabel("添加 Mac")
                }
            }
            .overlay(alignment: .top) {
                if let banner = model.statusBanner, !model.sessionActive {
                    BannerView(message: banner)
                        .padding(.top, 4)
                }
            }
            .animation(.spring(duration: 0.3), value: model.statusBanner)
            .sheet(item: $editingProfile) { profile in
                HostEditorView(profile: profile) { saved, credential in
                    model.saveProfile(saved, credential: credential)
                }
            }
            .sheet(isPresented: $showingSettings) {
                SettingsView()
            }
            .confirmationDialog(
                "删除「\(pendingDelete?.name ?? "")」？",
                isPresented: Binding(get: { pendingDelete != nil }, set: { if !$0 { pendingDelete = nil } }),
                titleVisibility: .visible
            ) {
                Button("删除", role: .destructive) {
                    if let p = pendingDelete { model.deleteProfile(p) }
                    pendingDelete = nil
                }
            }
        }
    }

    private var hostList: some View {
        List {
            if let error = model.lastError {
                Section {
                    Label(error, systemImage: "exclamationmark.triangle.fill")
                        .font(.footnote)
                        .foregroundStyle(.orange)
                }
            }
            Section {
                ForEach(model.sortedProfiles) { profile in
                    Button {
                        model.connect(to: profile)
                    } label: {
                        HostRow(profile: profile)
                    }
                    .swipeActions(edge: .trailing) {
                        Button(role: .destructive) {
                            pendingDelete = profile
                        } label: {
                            Label("删除", systemImage: "trash")
                        }
                        Button {
                            editingProfile = profile
                        } label: {
                            Label("编辑", systemImage: "pencil")
                        }
                        .tint(.gray)
                    }
                    .contextMenu {
                        Button {
                            model.connect(to: profile)
                        } label: {
                            Label("连接", systemImage: "play.fill")
                        }
                        Button {
                            editingProfile = profile
                        } label: {
                            Label("编辑", systemImage: "pencil")
                        }
                        Button(role: .destructive) {
                            pendingDelete = profile
                        } label: {
                            Label("删除", systemImage: "trash")
                        }
                    }
                }
            } header: {
                Text("我的 Mac")
            } footer: {
                Text("在 Mac 菜单栏面板中复制「IP:8765」。不在同一局域网时，可编辑主机改用 SSH 连接。")
            }
        }
    }

    private var emptyState: some View {
        ContentUnavailableView {
            Label("还没有 Mac", systemImage: "macmini")
        } description: {
            Text("在 Mac 上启动 MacMiniRemote 菜单栏服务，然后添加它的局域网地址或 SSH 登录信息。")
        } actions: {
            Button {
                editingProfile = HostProfile(name: "", host: "", port: 8765)
            } label: {
                Text("添加 Mac")
                    .frame(minWidth: 160)
            }
            .buttonStyle(.borderedProminent)
        }
    }
}

private struct HostRow: View {
    let profile: HostProfile

    var body: some View {
        HStack(spacing: 14) {
            Image(systemName: "macmini.fill")
                .font(.title2)
                .foregroundStyle(.tint)
                .frame(width: 44, height: 44)
                .background(Color.accentColor.opacity(0.15), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
            VStack(alignment: .leading, spacing: 3) {
                Text(profile.name.isEmpty ? profile.host : profile.name)
                    .font(.body.weight(.semibold))
                    .foregroundStyle(.primary)
                HStack(spacing: 6) {
                    if profile.ssh != nil {
                        Text("SSH")
                            .font(.caption2.weight(.semibold))
                            .padding(.horizontal, 5)
                            .padding(.vertical, 1)
                            .background(Color.accentColor.opacity(0.15), in: Capsule())
                    }
                    Text(profile.addressSummary)
                        .font(.footnote.monospaced())
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
                .foregroundStyle(.secondary)
                if let last = profile.lastConnectedAt {
                    Text("上次连接 \(last.formatted(.relative(presentation: .named)))")
                        .font(.caption2)
                        .foregroundStyle(.tertiary)
                }
            }
            Spacer()
            Image(systemName: "chevron.right")
                .font(.footnote.weight(.semibold))
                .foregroundStyle(.tertiary)
        }
        .padding(.vertical, 4)
        .contentShape(Rectangle())
    }
}
