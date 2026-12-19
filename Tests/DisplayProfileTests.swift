import CoreGraphics
import XCTest
@testable import Maskerade

final class DisplayProfileTests: XCTestCase {
    func testNotchedPrimaryDisplayUsesSafeAreaTop() {
        let frame = CGRect(x: 0, y: 0, width: 1728, height: 1117)
        let visibleFrame = CGRect(x: 0, y: 0, width: 1728, height: 1080)
        let menuBarPx = DisplayProfile.computeMenuBarHeightPx(
            frame: frame,
            visibleFrame: visibleFrame,
            safeAreaTop: 38,
            backingScaleFactor: 2.0,
            mainScreenHeight: 1117,
            menuBarWindowBounds: [CGRect(x: 0, y: 0, width: 1728, height: 37)]
        )
        XCTAssertEqual(menuBarPx, 76)
    }

    func testInactiveExternalDisplayMeasuresMenuBarFromWindowBounds() {
        // Primary display is 1728x1117. External 2560x1440 sits to the right, bottom-aligned at y = 0.
        // In Quartz top-left coordinates, external screen top = 1117 - 0 - 1440 = -323.
        let externalFrame = CGRect(x: 1728, y: 0, width: 2560, height: 1440)
        // Simulate inactive screen where AppKit visibleFrame does not subtract the menu bar.
        let visibleFrame = externalFrame
        let menuBarWindow = CGRect(x: 1728, y: -323, width: 2560, height: 25)

        let menuBarPx = DisplayProfile.computeMenuBarHeightPx(
            frame: externalFrame,
            visibleFrame: visibleFrame,
            safeAreaTop: 0,
            backingScaleFactor: 2.0,
            mainScreenHeight: 1117,
            menuBarWindowBounds: [
                CGRect(x: 0, y: 0, width: 1728, height: 37),
                menuBarWindow,
            ]
        )
        XCTAssertEqual(menuBarPx, 50)
    }

    func testAutoHiddenMenuBarWithNoNotchReturnsZero() {
        let frame = CGRect(x: 0, y: 0, width: 2560, height: 1440)
        let menuBarPx = DisplayProfile.computeMenuBarHeightPx(
            frame: frame,
            visibleFrame: frame,
            safeAreaTop: 0,
            backingScaleFactor: 2.0,
            mainScreenHeight: 1440,
            menuBarWindowBounds: []
        )
        XCTAssertEqual(menuBarPx, 0)
    }

    func testGeometryKeysDifferentiateAllRelevantDimensions() {
        let base = DisplayProfile(
            displayID: 1,
            uuid: "A",
            localizedName: "Display A",
            pixelWidth: 3840,
            pixelHeight: 2160,
            backingScaleFactor: 2.0,
            menuBarHeightPx: 50
        )
        let wider = DisplayProfile(
            displayID: 2,
            uuid: "B",
            localizedName: "Display B",
            pixelWidth: 5120,
            pixelHeight: 2160,
            backingScaleFactor: 2.0,
            menuBarHeightPx: 50
        )
        let differentScale = DisplayProfile(
            displayID: 3,
            uuid: "C",
            localizedName: "Display C",
            pixelWidth: 3840,
            pixelHeight: 2160,
            backingScaleFactor: 1.0,
            menuBarHeightPx: 50
        )
        let differentBar = DisplayProfile(
            displayID: 4,
            uuid: "D",
            localizedName: "Display D",
            pixelWidth: 3840,
            pixelHeight: 2160,
            backingScaleFactor: 2.0,
            menuBarHeightPx: 74
        )

        let keys = Set([
            base.geometryKey(),
            wider.geometryKey(),
            differentScale.geometryKey(),
            differentBar.geometryKey(),
        ])
        XCTAssertEqual(keys.count, 4)
        XCTAssertEqual(base.geometryKey(), "3840x2160_s2_b50_r16.3")
    }
}
