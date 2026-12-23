import AppKit
import SwiftUI

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    let coordinator = WallpaperCoordinator()

    func applicationDidFinishLaunching(_ notification: Notification) {
        guard ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] == nil else {
            return
        }
        coordinator.start()
        if coordinator.hideMenuBarIcon && !coordinator.launchAtLogin {
            coordinator.handleAppReopen()
        }
    }

    func applicationWillTerminate(_ notification: Notification) {
        coordinator.stop()
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        coordinator.handleAppReopen()
        return true
    }
}

@main
struct MaskeradeApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate

    var body: some Scene {
        @Bindable var coordinator = appDelegate.coordinator

        MenuBarExtra(
            "Maskerade",
            systemImage: "rectangle.topthird.inset.filled",
            isInserted: $coordinator.isMenuBarIconVisible
        ) {
            MenuBarView(coordinator: coordinator)
        }
        .menuBarExtraStyle(.window)
    }
}
