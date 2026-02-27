import SwiftUI

@main
struct UnityDriverApp: App {
    @StateObject private var viewModel = AppViewModel()

    var body: some Scene {
        WindowGroup {
            MainWindow(viewModel: viewModel)
        }
        .defaultSize(width: 480, height: 640)
    }
}
