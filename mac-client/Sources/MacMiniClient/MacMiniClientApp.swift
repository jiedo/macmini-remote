import SwiftUI
import AppKit

final class AppDelegate: NSObject, NSApplicationDelegate {
    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.regular)
        NSApp.activate(ignoringOtherApps: true)
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        true
    }
}

@main
struct MacMiniClientApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) var appDelegate
    @StateObject private var viewModel = AppViewModel()

    var body: some Scene {
        WindowGroup("Mac mini Remote") {
            ContentView(viewModel: viewModel)
        }
        .windowStyle(.hiddenTitleBar)
        .defaultSize(width: 1200, height: 760)
        .commands {
            CommandGroup(replacing: .newItem) {}
            CommandMenu("远程控制") {
                Button("刷新关键帧") {
                    viewModel.requestKeyFrame()
                }
                .disabled(!viewModel.connectionState.isConnected)

                Button("重置缩放 (1.0x)") {
                    viewModel.resetZoom()
                }
                .disabled(!viewModel.connectionState.isConnected)

                Button("释放所有远端按键") {
                    viewModel.releaseAllInputs()
                }
                .disabled(!viewModel.connectionState.isConnected)

                Divider()

                Button("断开连接") {
                    viewModel.disconnect()
                }
                .disabled(!viewModel.connectionState.isConnected)
            }
        }
    }
}
