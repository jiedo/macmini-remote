import SwiftUI
import AppKit
import CoreAudio

@MainActor
final class AppModel: ObservableObject {
    @Published var isRunning = false
    @Published var isClientConnected = false
    @Published var statusText = "未启动"
    @Published var port: String = "8765"
    @Published var localIP: String = NetworkUtils.primaryIP
    @Published var outputDevices: [AudioOutputDevice] = []
    @Published var selectedDeviceID: AudioDeviceID = 0
    @Published var accessibilityGranted = false
    @Published var screenRecordingGranted = false
    @Published var permissionCleanupHint: String? = nil
    @Published var uplinkActive = false
    @Published var streamWidth: Int = 1280
    @Published var streamFPS: Int = 1
    @Published var streamQuality: Double = 0.45
    @Published var privacyCurtainEnabled: Bool = false
    @Published var privacyCurtainVerified: Bool = false

    static let widthOptions: [Int] = [640, 960, 1280, 1600, 1920, 2560, 2940]
    static let fpsOptions: [Int] = [1, 2, 3, 4, 6, 10, 15]
    static let qualityOptions: [(label: String, value: Double)] = [
        ("极省 (25%)", 0.25),
        ("4G (35%)", 0.35),
        ("均衡 (45%)", 0.45),
        ("清晰 (55%)", 0.55),
        ("高清 (75%)", 0.75)
    ]

    let keyApprovals = SSHKeyApprovals()
    private let server = RemoteServer()
    private var uplinkResetWorkItem: DispatchWorkItem?

    init() {
        self.port = Self.resolveInitialPort()
        ServerLogger.shared.configure(port: self.port)
        ServerLogger.info(
            "App",
            "Launching MacMiniRemote v\(RemoteServer.appVersion) (port=\(self.port), pid=\(ProcessInfo.processInfo.processIdentifier), bundle=\(Bundle.main.bundleURL.path))"
        )

        NotificationCenter.default.addObserver(
            forName: NSApplication.willTerminateNotification,
            object: nil,
            queue: .main
        ) { _ in
            ServerLogger.info("App", "Application will terminate")
            ServerLogger.shared.flush()
        }

        server.onStateChange = { [weak self] running, connected, text in
            Task { @MainActor in
                self?.isRunning = running
                self?.isClientConnected = connected
                self?.statusText = text
            }
        }
        server.onUplinkActivity = { [weak self] in
            Task { @MainActor in
                guard let self else { return }
                self.uplinkActive = true
                self.uplinkResetWorkItem?.cancel()
                let item = DispatchWorkItem { [weak self] in
                    self?.uplinkActive = false
                }
                self.uplinkResetWorkItem = item
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.4, execute: item)
            }
        }
        server.onStreamSettingsChange = { [weak self] width, fps, quality in
            Task { @MainActor in
                guard let self else { return }
                self.streamWidth = width
                self.streamFPS = fps
                self.streamQuality = quality
            }
        }
        server.onPrivacyCurtainChange = { [weak self] enabled, verified in
            Task { @MainActor in
                self?.privacyCurtainEnabled = enabled
                self?.privacyCurtainVerified = verified
            }
        }

        server.onAuthorizeKeyRequest = { [weak self] publicKey, device in
            Task { @MainActor in
                self?.keyApprovals.submit(publicKey: publicKey, device: device)
            }
        }
        keyApprovals.onStateChange = { [weak self] publicKey, state, message in
            self?.server.sendAuthorizeKeyState(publicKey: publicKey, state: state.rawValue, message: message)
        }

        refreshEnvironment()
        ServerLogger.info(
            "App",
            "Environment ready (ip=\(localIP), accessibility=\(accessibilityGranted), screenRecording=\(screenRecordingGranted))"
        )
        cleanupStalePermissionsOnLaunch()
        applyStreamSettings()
        startServer()
    }

    func refreshEnvironment() {
        localIP = NetworkUtils.primaryIP
        outputDevices = AudioRouter.listOutputDevices()
        if selectedDeviceID == 0 {
            if let bh = AudioRouter.findBlackHoleDevice() {
                selectedDeviceID = bh.id
            } else if let first = outputDevices.first {
                selectedDeviceID = first.id
            }
        }
        accessibilityGranted = InputController.isAccessibilityGranted(prompt: false)
        screenRecordingGranted = ScreenAudioStreamer.hasScreenRecordingPermission()
        if accessibilityGranted && screenRecordingGranted {
            permissionCleanupHint = nil
        }
    }

    private func cleanupStalePermissionsOnLaunch() {
        PermissionManager.shared.cleanupStalePermissionsOnLaunch { [weak self] cleaned in
            guard !cleaned.isEmpty else { return }
            let names = cleaned.map(\.displayName).joined(separator: "、")
            Task { @MainActor [weak self] in
                guard let self else { return }
                if !self.accessibilityGranted || !self.screenRecordingGranted {
                    self.permissionCleanupHint = "已自动清理残留授权记录（\(names)），请重新授权后重启应用"
                }
            }
        }
    }

    func startServer() {
        refreshEnvironment()
        let portNum = UInt16(port) ?? 8765
        let device = outputDevices.first(where: { $0.id == selectedDeviceID })
        server.start(port: portNum, audioDevice: device)
    }

    func stopServer() {
        server.stop()
    }

    func selectAudioDevice(_ id: AudioDeviceID) {
        selectedDeviceID = id
        let device = outputDevices.first(where: { $0.id == id })
        _ = server.audioRouter.configure(device: device)
    }

    func applyStreamSettings() {
        server.updateStreamSettings(width: streamWidth, fps: streamFPS, quality: streamQuality)
    }

    func setPrivacyCurtain(_ enabled: Bool) {
        server.setPrivacyCurtain(enabled: enabled)
    }

    func applyStreamPreset(width: Int, fps: Int, quality: Double) {
        streamWidth = width
        streamFPS = fps
        streamQuality = quality
        applyStreamSettings()
    }

    func requestAccessibility() {
        PermissionManager.shared.requestPermission(.accessibility) { [weak self] didClean in
            if didClean {
                Task { @MainActor [weak self] in
                    self?.permissionCleanupHint = "已自动清理残留的辅助功能记录，请重新勾选授权"
                }
            }
        }
    }

    func requestScreenRecording() {
        PermissionManager.shared.requestPermission(.screenCapture) { [weak self] didClean in
            if didClean {
                Task { @MainActor [weak self] in
                    self?.permissionCleanupHint = "已自动清理残留的屏幕录制记录，请重新勾选并重启应用"
                }
            }
        }
    }

    func restartApp() {
        ServerLogger.info("App", "Restarting application (pid=\(ProcessInfo.processInfo.processIdentifier))")
        stopServer()
        ServerLogger.shared.flush()

        let pid = ProcessInfo.processInfo.processIdentifier
        let bundleURL = Bundle.main.bundleURL
        let isAppBundle = bundleURL.pathExtension.lowercased() == "app"
        let extraArgs = Array(CommandLine.arguments.dropFirst())

        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/sh")
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice

        if isAppBundle {
            var script = """
            i=0
            while kill -0 "$1" 2>/dev/null && [ "$i" -lt 50 ]; do
                sleep 0.1
                i=$((i + 1))
            done
            """
            if extraArgs.isEmpty {
                script += "\nopen -n \"$2\"\n"
                process.arguments = ["-c", script, "relaunch", String(pid), bundleURL.path]
            } else {
                script += "\ntarget=\"$2\"\nshift 2\nopen -n \"$target\" --args \"$@\"\n"
                process.arguments = ["-c", script, "relaunch", String(pid), bundleURL.path] + extraArgs
            }
        } else {
            let execPath = CommandLine.arguments[0]
            let script = """
            i=0
            while kill -0 "$1" 2>/dev/null && [ "$i" -lt 50 ]; do
                sleep 0.1
                i=$((i + 1))
            done
            target="$2"
            shift 2
            "$target" "$@" >/dev/null 2>&1 &
            """
            process.arguments = ["-c", script, "relaunch", String(pid), execPath] + extraArgs
        }

        do {
            try process.run()
            NSApplication.shared.terminate(nil)
        } catch {
            statusText = "重启失败: \(error.localizedDescription)"
        }
    }

    private static func resolveInitialPort() -> String {
        let args = CommandLine.arguments
        for idx in args.indices {
            if args[idx] == "--port", idx + 1 < args.count, let parsed = UInt16(args[idx + 1]) {
                return String(parsed)
            }
            if args[idx].hasPrefix("--port="),
               let parsed = UInt16(args[idx].dropFirst("--port=".count)) {
                return String(parsed)
            }
        }
        if let raw = Bundle.main.object(forInfoDictionaryKey: "RemoteServerPort") {
            if let num = raw as? NSNumber, let parsed = UInt16(exactly: num.intValue) {
                return String(parsed)
            }
            if let str = raw as? String, let parsed = UInt16(str.trimmingCharacters(in: .whitespacesAndNewlines)) {
                return String(parsed)
            }
        }
        return "8765"
    }

    func openLogFile() {
        let url = ServerLogger.shared.logFileURL
        ServerLogger.shared.flush()
        if FileManager.default.fileExists(atPath: url.path) {
            NSWorkspace.shared.activateFileViewerSelecting([url])
        } else {
            NSWorkspace.shared.open(ServerLogger.shared.logDirectoryURL)
        }
    }

    func copyAddress() {
        let addr = "\(localIP):\(port)"
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(addr, forType: .string)
    }
}

@main
struct MacMiniRemoteApp: App {
    @StateObject private var model = AppModel()

    var body: some Scene {
        MenuBarExtra {
            VStack(alignment: .leading, spacing: 12) {
                HStack {
                    Circle()
                        .fill(model.isClientConnected ? Color.green : (model.isRunning ? Color.orange : Color.gray))
                        .frame(width: 9, height: 9)
                    Text("Mac mini Remote :\(model.port)")
                        .font(.headline)
                    Text("v\(RemoteServer.appVersion)")
                        .font(.caption)
                        .foregroundColor(.secondary)
                    Spacer()
                    if model.uplinkActive {
                        Label("语音输入中", systemImage: "mic.fill")
                            .font(.caption)
                            .foregroundColor(.green)
                    }
                }

                Text(model.statusText)
                    .font(.caption)
                    .foregroundColor(.secondary)

                KeyApprovalSection(approvals: model.keyApprovals)

                Divider()

                // Address block
                HStack {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Pad 连接地址")
                            .font(.caption2)
                            .foregroundColor(.secondary)
                        Text("\(model.localIP):\(model.port)")
                            .font(.system(.body, design: .monospaced))
                            .fontWeight(.semibold)
                    }
                    Spacer()
                    Button("复制") {
                        model.copyAddress()
                    }
                    .controlSize(.small)
                }

                // Audio output device picker (BlackHole 2ch)
                VStack(alignment: .leading, spacing: 4) {
                    Text("Pad 语音转发目标设备 (推荐 BlackHole 2ch)")
                        .font(.caption2)
                        .foregroundColor(.secondary)
                    Picker("", selection: Binding(
                        get: { model.selectedDeviceID },
                        set: { model.selectAudioDevice($0) }
                    )) {
                        ForEach(model.outputDevices) { dev in
                            Text(dev.name).tag(dev.id)
                        }
                    }
                    .labelsHidden()
                }

                Divider()

                // Active stream parameters (controlled by Pad client)
                VStack(alignment: .leading, spacing: 4) {
                    Text("当前投屏参数（由 Pad 端控制）")
                        .font(.caption2)
                        .foregroundColor(.secondary)
                    Text("\(model.streamWidth)px · \(model.streamFPS) FPS · 画质 \(Int(round(model.streamQuality * 100)))%")
                        .font(.system(.caption, design: .monospaced))
                        .foregroundColor(.primary)
                }

                Toggle(model.privacyCurtainEnabled ? (model.privacyCurtainVerified ? "隐私遮罩（已校验）" : "隐私遮罩（校验中…）") : "隐私遮罩（本地黑屏）", isOn: Binding(
                    get: { model.privacyCurtainEnabled },
                    set: { model.setPrivacyCurtain($0) }
                ))
                .toggleStyle(.switch)
                .controlSize(.small)
                .font(.caption)
                .disabled(!model.isClientConnected && !model.privacyCurtainEnabled)

                Divider()

                // Permissions
                VStack(alignment: .leading, spacing: 6) {
                    Text("系统权限")
                        .font(.caption2)
                        .foregroundColor(.secondary)
                    HStack {
                        Image(systemName: model.accessibilityGranted ? "checkmark.circle.fill" : "exclamationmark.triangle.fill")
                            .foregroundColor(model.accessibilityGranted ? .green : .orange)
                        Text("辅助功能（键鼠控制）")
                            .font(.caption)
                        Spacer()
                        if !model.accessibilityGranted {
                            Button("授权") { model.requestAccessibility() }
                                .controlSize(.mini)
                        }
                    }
                    HStack {
                        Image(systemName: model.screenRecordingGranted ? "checkmark.circle.fill" : "exclamationmark.triangle.fill")
                            .foregroundColor(model.screenRecordingGranted ? .green : .orange)
                        Text("屏幕录制（投屏与系统音频）")
                            .font(.caption)
                        Spacer()
                        if !model.screenRecordingGranted {
                            Button("授权") { model.requestScreenRecording() }
                                .controlSize(.mini)
                        }
                    }
                    if let hint = model.permissionCleanupHint {
                        Text(hint)
                            .font(.caption2)
                            .foregroundColor(.secondary)
                    }
                }

                Divider()

                HStack(spacing: 8) {
                    if model.isRunning {
                        Button("停止服务") { model.stopServer() }
                    } else {
                        Button("启动服务") { model.startServer() }
                    }
                    Button("刷新状态") { model.refreshEnvironment() }
                    Button("日志") { model.openLogFile() }
                    Button("重启应用") { model.restartApp() }
                    Spacer()
                    Button("退出") {
                        ServerLogger.info("App", "User clicked quit")
                        model.stopServer()
                        ServerLogger.shared.flush()
                        NSApplication.shared.terminate(nil)
                    }
                }
                .controlSize(.small)
            }
            .padding(14)
            .frame(width: 340)
        } label: {
            MenuBarLabel(model: model, approvals: model.keyApprovals)
        }
        .menuBarExtraStyle(.window)
    }
}

private struct MenuBarLabel: View {
    @ObservedObject var model: AppModel
    @ObservedObject var approvals: SSHKeyApprovals

    private var symbol: String {
        if !approvals.requests.isEmpty { return "key.fill" }
        return model.isClientConnected ? "desktopcomputer.and.arrow.down" : "desktopcomputer"
    }

    var body: some View {
        HStack(spacing: 4) {
            Image(systemName: symbol)
            Text(approvals.requests.isEmpty ? model.port : "待授权")
        }
    }
}

private struct KeyApprovalSection: View {
    @ObservedObject var approvals: SSHKeyApprovals

    var body: some View {
        ForEach(approvals.requests) { request in
            VStack(alignment: .leading, spacing: 6) {
                Label("「\(request.device)」请求 SSH 登录授权", systemImage: "key.fill")
                    .font(.caption)
                    .fontWeight(.semibold)
                Text(request.key.fingerprint)
                    .font(.system(.caption2, design: .monospaced))
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
                Text("请核对设备上显示的指纹。批准后，该设备可随时以用户 \(NSUserName()) 登录这台 Mac。")
                    .font(.caption2)
                    .foregroundColor(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                HStack {
                    Spacer()
                    Button("拒绝") { approvals.reject(request) }
                    Button("批准") { approvals.approve(request) }
                }
                .controlSize(.small)
            }
            .padding(8)
            .background(Color.orange.opacity(0.15), in: RoundedRectangle(cornerRadius: 8))
        }
        if let error = approvals.errorText {
            Text(error)
                .font(.caption2)
                .foregroundColor(.red)
        }
    }
}
