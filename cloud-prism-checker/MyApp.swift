import SwiftUI

@main
struct ImmichPhotoVerifierApp: App {
    @Environment(\.scenePhase) private var scenePhase
    @StateObject private var viewModel = VerifierViewModel()

    var body: some Scene {
        WindowGroup {
            ContentView(viewModel: viewModel)
        }
        .onChange(of: scenePhase) { _, newPhase in
            viewModel.handleScenePhaseChange(newPhase)
        }
    }
}
