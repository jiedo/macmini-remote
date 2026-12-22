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
                HostEditorView(profile: profile) { saved in
                    model.upsertProfile(saved)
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
                Text("在 Mac 菜单栏面板中复制「IP:8765」。手机与 Mac 需处于同一局域网（或通过 VPN 可达）。")
            }
        }
    }

    private var emptyState: some View {
        ContentUnavailableView {
            Label("还没有 Mac", systemImage: "macmini")
        } description: {
            Text("在 Mac 上启动 MacMiniRemote 菜单栏服务，然后添加它的局域网地址。")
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
                Text(profile.addressSummary)
                    .font(.footnote.monospaced())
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

struct HostEditorView: View {
    @Environment(\.dismiss) private var dismiss
    @State private var draft: HostProfile
    @State private var portText: String
    @FocusState private var focusedField: Field?
    let onSave: (HostProfile) -> Void

    private enum Field { case name, host, port }

    init(profile: HostProfile, onSave: @escaping (HostProfile) -> Void) {
        _draft = State(initialValue: profile)
        _portText = State(initialValue: String(profile.port))
        self.onSave = onSave
    }

    private var validationError: String? {
        AppViewModel.validate(host: draft.host, port: portText)
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    TextField("名称（可选）", text: $draft.name)
                        .focused($focusedField, equals: .name)
                        .submitLabel(.next)
                        .onSubmit { focusedField = .host }
                    TextField("IP 地址或主机名，如 192.168.1.100", text: $draft.host)
                        .keyboardType(.URL)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .focused($focusedField, equals: .host)
                        .submitLabel(.next)
                        .onSubmit { focusedField = .port }
                        .onChange(of: draft.host) { _, newValue in
                            // Accept pasted "ip:port" and split it automatically.
                            let parts = AppViewModel.splitHostPort(newValue)
                            if let port = parts.port {
                                draft.host = parts.host
                                portText = port
                            }
                        }
                    TextField("端口", text: $portText)
                        .keyboardType(.numberPad)
                        .focused($focusedField, equals: .port)
                } header: {
                    Text("Mac 主机")
                } footer: {
                    if let error = validationError, !draft.host.isEmpty {
                        Text(error).foregroundStyle(.orange)
                    } else {
                        Text("默认端口 8765。支持直接粘贴「IP:端口」。")
                    }
                }
            }
            .navigationTitle(draft.host.isEmpty && draft.name.isEmpty ? "添加 Mac" : "编辑 Mac")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("保存") {
                        var saved = draft
                        saved.host = draft.host.trimmingCharacters(in: .whitespacesAndNewlines)
                        saved.name = draft.name.trimmingCharacters(in: .whitespacesAndNewlines)
                        if saved.name.isEmpty { saved.name = saved.host }
                        saved.port = Int(portText) ?? 8765
                        onSave(saved)
                        dismiss()
                    }
                    .disabled(validationError != nil)
                }
            }
            .onAppear {
                focusedField = draft.host.isEmpty ? .host : nil
            }
        }
        .presentationDetents([.medium, .large])
    }
}
