import SwiftUI

@main
struct VarCamApp: App {
    @StateObject private var model = AppModel()
    @Environment(\.scenePhase) private var phase

    var body: some Scene {
        WindowGroup {
            ContentView()
                .environmentObject(model)
                .onAppear { model.start() }
                .onOpenURL { model.live.handleOpenURL($0) }
        }
        .onChange(of: phase) { p in
            switch p {
            case .active: model.start()
            case .background: model.pause()
            default: break
            }
        }
    }
}
