import AppKit
import SwiftUI

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    private static var isRunningTests: Bool {
        ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] != nil
    }

    private var _coordinator: WallpaperCoordinator?
    private var _updateManager: UpdateManager?

    var coordinator: WallpaperCoordinator? {
        guard !Self.isRunningTests else { return nil }
        if let existing = _coordinator {
            return existing
        }
        let created = WallpaperCoordinator()
        _coordinator = created
        return created
    }

    var updateManager: UpdateManager? {
        guard !Self.isRunningTests else { return nil }
        if let existing = _updateManager {
            return existing
        }
        let created = UpdateManager()
        _updateManager = created
        return created
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        guard let coordinator, let updateManager else {
            return
        }
        coordinator.start()
        updateManager.start()
        if coordinator.hideMenuBarIcon && !Self.wasLaunchedAsLoginItem() {
            coordinator.handleAppReopen()
        }
    }

    func applicationWillTerminate(_ notification: Notification) {
        _updateManager?.stop()
        _coordinator?.stop()
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        guard let coordinator, let updateManager else {
            return false
        }
        coordinator.handleAppReopen()
        updateManager.checkIfInvokedIntervalElapsed()
        return true
    }

    private static func wasLaunchedAsLoginItem() -> Bool {
        NSAppleEventManager.shared().currentAppleEvent?
            .paramDescriptor(forKeyword: keyAEPropData)?
            .enumCodeValue == keyAELaunchedAsLogInItem
    }
}

@main
struct MaskeradeApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate

    var body: some Scene {
        MenuBarExtra(
            "Maskerade",
            systemImage: "rectangle.topthird.inset.filled",
            isInserted: menuBarIconVisibilityBinding
        ) {
            if let coordinator = appDelegate.coordinator,
               let updateManager = appDelegate.updateManager
            {
                MenuBarView(coordinator: coordinator, updateManager: updateManager)
            }
        }
        .menuBarExtraStyle(.window)
    }

    @MainActor
    private var menuBarIconVisibilityBinding: Binding<Bool> {
        Binding(
            get: { appDelegate.coordinator?.isMenuBarIconVisible ?? false },
            set: { appDelegate.coordinator?.isMenuBarIconVisible = $0 }
        )
    }
}
