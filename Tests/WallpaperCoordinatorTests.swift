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
}
