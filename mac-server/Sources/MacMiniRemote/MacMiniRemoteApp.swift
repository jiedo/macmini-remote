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
    @Published var uplinkActive = false
    @Published var streamWidth: Int = 1280
    @Published var streamFPS: Int = 1
    @Published var streamQuality: Double = 0.45

    static let widthOptions: [Int] = [480, 640, 800, 960, 1280]
    static let fpsOptions: [Int] = [1, 2, 3, 4, 6, 10, 15]
    static let qualityOptions: [(label: String, value: Double)] = [
        ("极省 (25%)", 0.25),
        ("4G (35%)", 0.35),
        ("均衡 (45%)", 0.45),
        ("清晰 (55%)", 0.55),
        ("高清 (75%)", 0.75)
    ]

    private let server = RemoteServer()
    private var uplinkResetWorkItem: DispatchWorkItem?

    init() {
        self.port = Self.resolveInitialPort()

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

        refreshEnvironment()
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

    func applyStreamPreset(width: Int, fps: Int, quality: Double) {
        streamWidth = width
        streamFPS = fps
        streamQuality = quality
        applyStreamSettings()
    }

    func requestAccessibility() {
        _ = InputController.isAccessibilityGranted(prompt: true)
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility") {
            NSWorkspace.shared.open(url)
        }
    }

    func requestScreenRecording() {
        ScreenAudioStreamer.requestScreenRecordingPermission()
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture") {
            NSWorkspace.shared.open(url)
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

                // Stream bandwidth controls (4G / low-bandwidth friendly)
                VStack(alignment: .leading, spacing: 6) {
                    HStack {
                        Text("投屏画质与带宽")
                            .font(.caption2)
                            .foregroundColor(.secondary)
                        Spacer()
                        HStack(spacing: 4) {
                            Button("1FPS清晰") {
                                model.applyStreamPreset(width: 1280, fps: 1, quality: 0.45)
                            }
                            Button("极省流") {
                                model.applyStreamPreset(width: 640, fps: 1, quality: 0.35)
                            }
                            Button("流畅") {
                                model.applyStreamPreset(width: 1280, fps: 15, quality: 0.55)
                            }
                        }
                        .controlSize(.mini)
                    }

                    HStack(spacing: 8) {
                        Picker("分辨率", selection: Binding(
                            get: { model.streamWidth },
                            set: {
                                model.streamWidth = $0
                                model.applyStreamSettings()
                            }
                        )) {
                            ForEach(AppModel.widthOptions, id: \.self) { w in
                                Text("\(w)px").tag(w)
                            }
                        }
                        .labelsHidden()

                        Picker("FPS", selection: Binding(
                            get: { model.streamFPS },
                            set: {
                                model.streamFPS = $0
                                model.applyStreamSettings()
                            }
                        )) {
                            ForEach(AppModel.fpsOptions, id: \.self) { f in
                                Text("\(f) FPS").tag(f)
                            }
                        }
                        .labelsHidden()

                        Picker("画质", selection: Binding(
                            get: { model.streamQuality },
                            set: {
                                model.streamQuality = $0
                                model.applyStreamSettings()
                            }
                        )) {
                            ForEach(AppModel.qualityOptions, id: \.value) { opt in
                                Text(opt.label).tag(opt.value)
                            }
                        }
                        .labelsHidden()
                    }
                    .controlSize(.small)
                }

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
                }

                Divider()

                HStack {
                    if model.isRunning {
                        Button("停止服务") { model.stopServer() }
                    } else {
                        Button("启动服务") { model.startServer() }
                    }
                    Button("刷新状态") { model.refreshEnvironment() }
                    Spacer()
                    Button("退出") {
                        model.stopServer()
                        NSApplication.shared.terminate(nil)
                    }
                }
                .controlSize(.small)
            }
            .padding(14)
            .frame(width: 340)
        } label: {
            HStack(spacing: 4) {
                Image(systemName: model.isClientConnected ? "desktopcomputer.and.arrow.down" : "desktopcomputer")
                Text(model.port)
            }
        }
        .menuBarExtraStyle(.window)
    }
}
