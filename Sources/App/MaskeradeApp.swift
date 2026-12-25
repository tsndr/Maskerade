import AppKit

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    private static var isRunningTests: Bool {
        ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] != nil
    }

    private var _coordinator: WallpaperCoordinator?
    private var _updateManager: UpdateManager?
    private var menuBarPanelController: MenuBarPanelController?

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
        menuBarPanelController = MenuBarPanelController(
            coordinator: coordinator,
            updateManager: updateManager
        )
    }

    func applicationWillTerminate(_ notification: Notification) {
        menuBarPanelController?.stop()
        menuBarPanelController = nil
        _updateManager?.stop()
        _coordinator?.stop()
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        guard let coordinator, let updateManager else {
            return false
        }
        coordinator.handleAppReopen()
        updateManager.checkIfInvokedIntervalElapsed()
        menuBarPanelController?.openPanel()
        return true
    }

    private static func wasLaunchedAsLoginItem() -> Bool {
        NSAppleEventManager.shared().currentAppleEvent?
            .paramDescriptor(forKeyword: keyAEPropData)?
            .enumCodeValue == keyAELaunchedAsLogInItem
    }
}

@main
enum MaskeradeApp {
    @MainActor
    static func main() {
        let app = NSApplication.shared
        let delegate = AppDelegate()
        app.delegate = delegate
        withExtendedLifetime(delegate) {
            app.run()
        }
    }
}
