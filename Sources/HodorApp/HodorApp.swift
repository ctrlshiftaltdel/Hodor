import AppKit
import SwiftUI

@main
struct HodorMenuBarApp: App {
    private let viewModel = HodorViewModel()

    init() {
        // Ensure accessory policy (no Dock icon) even if launched outside `.app` bundle.
        NSApplication.shared.setActivationPolicy(.accessory)
    }

    var body: some Scene {
        MenuBarExtra {
            HodorPopoverView(vm: viewModel)
        } label: {
            Image(systemName: viewModel.menuBarSymbolName)
                .accessibilityLabel(viewModel.statusTitle)
        }
        .menuBarExtraStyle(.window)
        .windowResizability(.contentSize)
    }
}
