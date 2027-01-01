import AppKit
import XCTest
@testable import Maskerade

final class MenuBarPanelControllerTests: XCTestCase {
    @MainActor
    func testPanelClipsGlassContentToContinuousRoundedCorners() throws {
        let suiteName = "dev.tsndr.maskerade.panel-controller.\(UUID().uuidString)"
        let userDefaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        userDefaults.removePersistentDomain(forName: suiteName)
        defer { userDefaults.removePersistentDomain(forName: suiteName) }

        let coordinator = WallpaperCoordinator(userDefaults: userDefaults)
        let controller = MenuBarPanelController(
            coordinator: coordinator,
            updateManager: .makePreview()
        )
        defer { controller.stop() }

        let panel = controller.panelWindow
        XCTAssertFalse(panel.isOpaque)
        XCTAssertEqual(panel.backgroundColor, .clear)
        XCTAssertTrue(panel.hasShadow)

        let containerView = try XCTUnwrap(panel.contentView)
        XCTAssertTrue(containerView.wantsLayer)
        XCTAssertFalse(containerView is NSGlassEffectView)

        let containerLayer = try XCTUnwrap(containerView.layer)
        XCTAssertEqual(containerLayer.cornerRadius, MenuBarPanelController.panelCornerRadius)
        XCTAssertEqual(containerLayer.cornerCurve, .continuous)
        XCTAssertTrue(containerLayer.masksToBounds)

        let glassView = try XCTUnwrap(containerView.subviews.first as? NSGlassEffectView)
        XCTAssertEqual(glassView.cornerRadius, MenuBarPanelController.panelCornerRadius)
        XCTAssertEqual(glassView.frame, containerView.bounds)
        XCTAssertNotNil(glassView.contentView)
    }

    @MainActor
    func testPanelResizingPreservesContainerCornerMaskAndGlassBounds() throws {
        let suiteName = "dev.tsndr.maskerade.panel-controller.\(UUID().uuidString)"
        let userDefaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        userDefaults.removePersistentDomain(forName: suiteName)
        defer { userDefaults.removePersistentDomain(forName: suiteName) }

        let coordinator = WallpaperCoordinator(userDefaults: userDefaults)
        let controller = MenuBarPanelController(
            coordinator: coordinator,
            updateManager: .makePreview()
        )
        defer { controller.stop() }

        let panel = controller.panelWindow
        panel.setFrame(NSRect(x: 100, y: 100, width: 304, height: 480), display: true)
        panel.layoutIfNeeded()

        let containerView = try XCTUnwrap(panel.contentView)
        containerView.updateLayer()

        let containerLayer = try XCTUnwrap(containerView.layer)
        XCTAssertEqual(containerLayer.cornerRadius, MenuBarPanelController.panelCornerRadius)
        XCTAssertEqual(containerLayer.cornerCurve, .continuous)
        XCTAssertTrue(containerLayer.masksToBounds)

        let glassView = try XCTUnwrap(containerView.subviews.first as? NSGlassEffectView)
        XCTAssertEqual(glassView.frame, containerView.bounds)
    }
}
