import SSHTunnelKit
import SwiftUI
import UniformTypeIdentifiers

struct HostEditorView: View {
    @Environment(\.dismiss) private var dismiss
    @State private var draft: HostProfile
    @State private var portText: String
    @State private var usesSSH: Bool
    @State private var ssh: SSHSettings
    @State private var sshPortText: String
    @State private var credential: SSHCredential
    @State private var keyError: String?
    @State private var showingImporter = false
    @State private var confirmingGenerate = false
    @State private var copiedText: String?
    @FocusState private var focusedField: Field?
    private let original: HostProfile
    private let isNew: Bool
    let onSave: (HostProfile, SSHCredential?) -> Void

    private enum Field { case name, host, port, sshPort, username, passphrase }

    init(profile: HostProfile, onSave: @escaping (HostProfile, SSHCredential?) -> Void) {
        original = profile
        isNew = profile.host.isEmpty
        _draft = State(initialValue: profile)
        _portText = State(initialValue: String(profile.port))
        _usesSSH = State(initialValue: profile.ssh != nil)
        _ssh = State(initialValue: profile.ssh ?? SSHSettings())
        _sshPortText = State(initialValue: String(profile.ssh?.port ?? SSHSettings.defaultPort))
        _credential = State(initialValue: SSHCredentialStore.load(for: profile.id)
            ?? SSHCredential(privateKey: "", passphrase: ""))
        self.onSave = onSave
    }

    private var addressError: String? {
        let address = parsedAddress
        let servicePort = usesSSH ? portText : address.port ?? portText
        if let error = AppViewModel.validate(host: address.host, port: servicePort) { return error }
        return usesSSH ? AppViewModel.validate(host: address.host, port: address.port ?? sshPortText) : nil
    }

    private var canSave: Bool {
        guard addressError == nil else { return false }
        return !usesSSH || (!(parsedAddress.user ?? trimmed(ssh.username)).isEmpty && !credential.privateKey.isEmpty)
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    Picker("连接方式", selection: $usesSSH) {
                        Text("局域网直连").tag(false)
                        Text("SSH").tag(true)
                    }
                    .pickerStyle(.segmented)
                } footer: {
                    Text(usesSSH
                         ? "全部数据经 SSH 加密传输，只需 Mac 的 SSH 端口可达。需在 Mac「系统设置 → 通用 → 共享」中开启「远程登录」。"
                         : "手机与 Mac 需处于同一局域网，或通过 VPN 可达。")
                }
                hostSection
                if usesSSH {
                    loginSection
                    keySection
                    if let publicKey = credential.publicKey { publicKeySection(publicKey) }
                    if !ssh.hostFingerprint.isEmpty { fingerprintSection }
                }
            }
            .navigationTitle(isNew ? "添加 Mac" : "编辑 Mac")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("保存", action: save)
                        .disabled(!canSave)
                }
            }
            .fileImporter(isPresented: $showingImporter, allowedContentTypes: [.item]) { result in
                importKey(from: result)
            }
            .onChange(of: focusedField) { oldValue, _ in
                if oldValue == .host { splitAddress() }
            }
            .onAppear {
                focusedField = isNew ? .host : nil
            }
        }
        .presentationDetents([.large])
    }

    private var hostSection: some View {
        Section {
            TextField("名称（可选）", text: $draft.name)
                .focused($focusedField, equals: .name)
                .submitLabel(.next)
                .onSubmit { focusedField = .host }
            TextField(usesSSH ? "公网 IP 或域名" : "IP 地址或主机名，如 192.168.1.100", text: $draft.host)
                .keyboardType(.URL)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .focused($focusedField, equals: .host)
                .submitLabel(.next)
                .onSubmit { focusedField = usesSSH ? .username : .port }
            if usesSSH {
                portField("SSH 端口", text: $sshPortText, field: .sshPort)
            }
            portField(usesSSH ? "Mac 服务端口" : "端口", text: $portText, field: .port)
        } header: {
            Text("Mac 主机")
        } footer: {
            if let addressError, !draft.host.isEmpty {
                Text(addressError).foregroundStyle(.orange)
            } else if usesSSH {
                Text("服务端口指 MacMiniRemote 在 Mac 上监听的端口，默认 8765，无需对外开放。")
            } else {
                Text("默认端口 8765。支持直接粘贴「IP:端口」。")
            }
        }
    }

    private var loginSection: some View {
        Section("SSH 登录") {
            TextField("Mac 用户名", text: $ssh.username)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .focused($focusedField, equals: .username)
        }
    }

    private var keySection: some View {
        Section {
            if !credential.privateKey.isEmpty {
                LabeledContent {
                    Button("移除", role: .destructive) {
                        credential = SSHCredential(privateKey: "", passphrase: "")
                        ssh.requestsAuthorization = nil
                    }
                } label: {
                    Label("已设置私钥", systemImage: "key.fill")
                }
                if credential.isEncrypted {
                    SecureField("私钥口令", text: $credential.passphrase)
                        // Keeps iOS from offering to save the passphrase as a website password in iCloud.
                        .textContentType(.oneTimeCode)
                        .focused($focusedField, equals: .passphrase)
                }
            }
            Button(credential.privateKey.isEmpty ? "生成新密钥" : "重新生成密钥…") {
                if credential.privateKey.isEmpty { generateKey() } else { confirmingGenerate = true }
            }
            .confirmationDialog("替换现有私钥？", isPresented: $confirmingGenerate, titleVisibility: .visible) {
                Button("重新生成", role: .destructive, action: generateKey)
            } message: {
                Text("保存后旧私钥无法恢复，需要在 Mac 上重新授权新公钥。")
            }
            HStack {
                Text(credential.privateKey.isEmpty ? "从剪贴板导入" : "从剪贴板替换")
                Spacer()
                PasteButton(payloadType: String.self) { strings in
                    let text = strings.first ?? ""
                    DispatchQueue.main.async { setKey(text) }
                }
                .labelStyle(.titleAndIcon)
                .buttonBorderShape(.capsule)
            }
            Button("从文件导入…") { showingImporter = true }
        } header: {
            Text("私钥")
        } footer: {
            if let keyError {
                Text(keyError).foregroundStyle(.orange)
            } else {
                Text("可在本机生成 Ed25519 密钥，或导入已有的 Ed25519、ECDSA、RSA 私钥。私钥与口令只保存在本机钥匙串中。")
            }
        }
    }

    private func publicKeySection(_ publicKey: String) -> some View {
        let command = SSHCredential.authorizeCommand(for: publicKey)
        return Section {
            Text(publicKey)
                .font(.footnote.monospaced())
                .textSelection(.enabled)
            if let fingerprint = SSHKey.fingerprint(ofPublicKey: publicKey) {
                LabeledContent("指纹") {
                    Text(fingerprint).font(.footnote.monospaced()).textSelection(.enabled)
                }
            }
            Toggle("直连时请求 Mac 授权", isOn: Binding(
                get: { ssh.requestsAuthorization == true },
                set: { ssh.requestsAuthorization = $0 ? true : nil }
            ))
            copyButton("复制授权命令", text: command)
            copyButton("复制公钥", text: publicKey)
            ShareLink("分享授权命令", item: command)
        } header: {
            Text("公钥")
        } footer: {
            Text("开启后，下次用「局域网直连」的主机连接时会把公钥发给 Mac；在 Mac 菜单栏核对指纹并批准即可。也可以在 Mac 上以登录用户的身份打开「终端」，执行一次授权命令。密钥在保存主机后才会存入本机。")
        }
    }

    private func copyButton(_ title: String, text: String) -> some View {
        Button {
            UIPasteboard.general.string = text
            copiedText = text
        } label: {
            Label(copiedText == text ? "已复制" : title, systemImage: copiedText == text ? "checkmark" : "doc.on.doc")
        }
    }

    private var fingerprintSection: some View {
        Section {
            Text(ssh.hostFingerprint)
                .font(.footnote.monospaced())
                .textSelection(.enabled)
            Button("清除已信任的指纹", role: .destructive) { ssh.hostFingerprint = "" }
        } header: {
            Text("主机指纹")
        } footer: {
            Text("首次连接时自动记录，之后不一致会拒绝连接。重装系统或更换 Mac 后才需要清除。")
        }
    }

    private func portField(_ title: String, text: Binding<String>, field: Field) -> some View {
        LabeledContent(title) {
            TextField(title, text: text)
                .keyboardType(.numberPad)
                .multilineTextAlignment(.trailing)
                .focused($focusedField, equals: field)
        }
    }

    /// Accepts "ip:port", and "user@host" or "user@host:port" for SSH.
    private var parsedAddress: (user: String?, host: String, port: String?) {
        var text = trimmed(draft.host)
        var user: String?
        if usesSSH, let at = text.lastIndex(of: "@") {
            user = trimmed(String(text[..<at]))
            text = String(text[text.index(after: at)...])
        }
        let parts = AppViewModel.splitHostPort(text)
        return (user, parts.host, parts.port)
    }

    /// Moves the parts into their own fields. Runs when the host field is left, not while typing:
    /// "host:22" already looks complete after its first port digit.
    private func splitAddress() {
        let address = parsedAddress
        if let user = address.user, !user.isEmpty { ssh.username = user }
        if let port = address.port {
            if usesSSH { sshPortText = port } else { portText = port }
        }
        draft.host = address.host
    }

    private func generateKey() {
        credential = .generate()
        ssh.requestsAuthorization = true
        keyError = nil
    }

    private func setKey(_ raw: String) {
        do {
            credential = SSHCredential(privateKey: try SSHCredential.normalizeKey(raw), passphrase: "")
            ssh.requestsAuthorization = nil
            keyError = nil
            if credential.isEncrypted { focusedField = .passphrase }
        } catch {
            keyError = error.localizedDescription
        }
    }

    private func importKey(from result: Result<URL, Error>) {
        do {
            let url = try result.get()
            let scoped = url.startAccessingSecurityScopedResource()
            defer { if scoped { url.stopAccessingSecurityScopedResource() } }
            // Keys are a few KB; do not load whatever else was picked by mistake.
            let handle = try FileHandle(forReadingFrom: url)
            defer { try? handle.close() }
            setKey(String(decoding: try handle.read(upToCount: 64 * 1024) ?? Data(), as: UTF8.self))
        } catch {
            keyError = "读取文件失败：\(error.localizedDescription)"
        }
    }

    private func save() {
        splitAddress()
        guard canSave else { return }
        var saved = draft
        saved.host = trimmed(draft.host)
        saved.name = trimmed(draft.name)
        if saved.name.isEmpty { saved.name = saved.host }
        saved.port = Int(trimmed(portText)) ?? 8765
        saved.ssh = nil
        if usesSSH {
            var settings = ssh
            settings.username = trimmed(ssh.username)
            settings.port = Int(trimmed(sshPortText)) ?? SSHSettings.defaultPort
            // The pinned key belongs to the old address.
            if saved.host != original.host || settings.port != original.ssh?.port { settings.hostFingerprint = "" }
            saved.ssh = settings
        }
        onSave(saved, usesSSH ? credential : nil)
        dismiss()
    }

    private func trimmed(_ text: String) -> String {
        text.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}
