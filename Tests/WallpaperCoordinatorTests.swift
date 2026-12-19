import AppKit
import Foundation
import XCTest
@testable import Maskerade

final class WallpaperCoordinatorTests: XCTestCase {
    @MainActor
    func testHideMenuBarIconDefaultsToFalsePersistsAndTurnsBackOffAfterReopen() throws {
        let suiteName = "dev.tsndr.maskerade.tests.\(UUID().uuidString)"
        let userDefaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("MaskeradeCoordinatorTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer {
            UserDefaults.standard.removePersistentDomain(forName: suiteName)
            try? FileManager.default.removeItem(at: tempDir)
        }

        let store = SourceStore(baseDirectory: tempDir)
        let coordinator = WallpaperCoordinator(sourceStore: store, userDefaults: userDefaults)
        XCTAssertFalse(coordinator.hideMenuBarIcon)
        XCTAssertTrue(coordinator.isMenuBarIconVisible)

        coordinator.hideMenuBarIcon = true
        XCTAssertTrue(coordinator.hideMenuBarIcon)
        XCTAssertFalse(coordinator.isMenuBarIconVisible)
        XCTAssertEqual(userDefaults.object(forKey: WallpaperCoordinator.hideMenuBarIconKey) as? Bool, true)

        // A newly created coordinator restores the hidden setting from UserDefaults.
        let reloaded = WallpaperCoordinator(sourceStore: store, userDefaults: userDefaults)
        XCTAssertTrue(reloaded.hideMenuBarIcon)
        XCTAssertFalse(reloaded.isMenuBarIconVisible)

        // Reopening the app while running turns Hide menubar icon back off and persists it.
        reloaded.handleAppReopen()
        XCTAssertFalse(reloaded.hideMenuBarIcon)
        XCTAssertTrue(reloaded.isMenuBarIconVisible)
        XCTAssertEqual(userDefaults.object(forKey: WallpaperCoordinator.hideMenuBarIconKey) as? Bool, false)
    }

    @MainActor
    func testDisplayMonitorDefersWakeReconcileWhileScreenIsLockedUntilUnlocked() async throws {
        let defaultCenter = NotificationCenter()
        let workspaceCenter = NotificationCenter()
        let distributedCenter = NotificationCenter()

        var locked = true
        var displayChangesCount = 0
        var spaceChangesCount = 0

        let monitor = DisplayMonitor(
            displayDebounce: .milliseconds(20),
            spaceDebounce: .milliseconds(20),
            defaultCenter: defaultCenter,
            workspaceCenter: workspaceCenter,
            distributedCenter: distributedCenter,
            isScreenLocked: { locked },
            onDisplaysChanged: { displayChangesCount += 1 },
            onActiveSpaceChanged: { spaceChangesCount += 1 }
        )
        monitor.start()
        defer { monitor.stop() }

        // Wake and space notifications while locked must not trigger callbacks.
        workspaceCenter.post(name: NSWorkspace.didWakeNotification, object: nil)
        workspaceCenter.post(name: NSWorkspace.screensDidWakeNotification, object: nil)
        workspaceCenter.post(name: NSWorkspace.activeSpaceDidChangeNotification, object: nil)

        try await Task.sleep(for: .milliseconds(80))
        XCTAssertEqual(displayChangesCount, 0)
        XCTAssertEqual(spaceChangesCount, 0)

        // Unlocking replays the deferred display reconcile once.
        locked = false
        distributedCenter.post(name: DisplayMonitor.screenIsUnlockedNotification, object: nil)

        try await Task.sleep(for: .milliseconds(80))
        XCTAssertEqual(displayChangesCount, 1)
        XCTAssertEqual(spaceChangesCount, 0)

        // Unlocking again without a pending wake/display change is a no-op.
        distributedCenter.post(name: DisplayMonitor.screenIsUnlockedNotification, object: nil)
        try await Task.sleep(for: .milliseconds(80))
        XCTAssertEqual(displayChangesCount, 1)
    }
}
