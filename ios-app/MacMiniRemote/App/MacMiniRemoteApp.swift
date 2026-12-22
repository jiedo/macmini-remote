import SwiftUI

@main
struct MacMiniRemoteApp: App {
    @StateObject private var model = AppViewModel()
    @Environment(\.scenePhase) private var scenePhase

    var body: some Scene {
        WindowGroup {
            HostListView()
                .environmentObject(model)
                .fullScreenCover(isPresented: Binding(
                    get: { model.sessionActive },
                    set: { presented in
                        if !presented && model.sessionActive { model.disconnect() }
                    }
                )) {
                    SessionView()
                        .environmentObject(model)
                }
                .preferredColorScheme(.dark)
                .tint(.accentColor)
        }
        .onChange(of: scenePhase) { _, phase in
            model.handleScenePhase(phase)
        }
    }
}
