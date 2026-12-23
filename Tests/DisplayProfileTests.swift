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

    func testGeometrySummaryAndResolutionSummary() {
        let withBar = DisplayProfile(
            displayID: 1,
            uuid: "WITH-BAR",
            localizedName: "Built-in",
            pixelWidth: 3456,
            pixelHeight: 2234,
            backingScaleFactor: 2.0,
            menuBarHeightPx: 74,
            isBuiltIn: true
        )
        let noBar = withBar.withMenuBarHeightPx(0)

        XCTAssertEqual(withBar.id, "WITH-BAR")
        XCTAssertEqual(withBar.resolutionSummary, "3456×2234")
        XCTAssertEqual(withBar.geometrySummary, "3456×2234 · 74 px bar")
        XCTAssertEqual(noBar.geometrySummary, "3456×2234 · no bar")
    }

    func testGeometryKeyFormatsFractionalBackingScaleFactor() {
        let onePointFive = DisplayProfile(
            displayID: 1,
            uuid: "S15",
            localizedName: "Scaled 1.5x",
            pixelWidth: 2560,
            pixelHeight: 1440,
            backingScaleFactor: 1.5,
            menuBarHeightPx: 38
        )
        let onePointTwoFive = DisplayProfile(
            displayID: 2,
            uuid: "S125",
            localizedName: "Scaled 1.25x",
            pixelWidth: 2560,
            pixelHeight: 1440,
            backingScaleFactor: 1.25,
            menuBarHeightPx: 32
        )

        XCTAssertEqual(onePointFive.geometryKey(), "2560x1440_s1.5_b38_r16.3")
        XCTAssertEqual(onePointFive.geometryKey(cornerRadiusPoints: 16.0), "2560x1440_s1.5_b38_r16")
        XCTAssertEqual(onePointTwoFive.geometryKey(), "2560x1440_s1.25_b32_r16.3")
    }

    func testWithMenuBarHeightPxPreservesPropertiesAndClampsNegative() {
        let original = DisplayProfile(
            displayID: 7,
            uuid: "BUILTIN-1",
            localizedName: "Built-in Retina",
            pixelWidth: 3024,
            pixelHeight: 1964,
            backingScaleFactor: 2.0,
            menuBarHeightPx: 74,
            isBuiltIn: true
        )

        let updated = original.withMenuBarHeightPx(48)
        XCTAssertEqual(updated.displayID, original.displayID)
        XCTAssertEqual(updated.uuid, original.uuid)
        XCTAssertEqual(updated.localizedName, original.localizedName)
        XCTAssertEqual(updated.pixelWidth, original.pixelWidth)
        XCTAssertEqual(updated.pixelHeight, original.pixelHeight)
        XCTAssertEqual(updated.backingScaleFactor, original.backingScaleFactor)
        XCTAssertEqual(updated.isBuiltIn, true)
        XCTAssertEqual(updated.menuBarHeightPx, 48)

        let clamped = original.withMenuBarHeightPx(-20)
        XCTAssertEqual(clamped.menuBarHeightPx, 0)
        XCTAssertEqual(clamped.isBuiltIn, true)
    }

    func testVisibleFrameTopInsetWinsOverSafeAreaTop() {
        let frame = CGRect(x: 0, y: 0, width: 1728, height: 1117)
        let visibleFrame = CGRect(x: 0, y: 0, width: 1728, height: 1070)
        let menuBarPx = DisplayProfile.computeMenuBarHeightPx(
            frame: frame,
            visibleFrame: visibleFrame,
            safeAreaTop: 38,
            backingScaleFactor: 2.0,
            mainScreenHeight: 1117,
            menuBarWindowBounds: [CGRect(x: 0, y: 0, width: 1728, height: 37)]
        )
        XCTAssertEqual(menuBarPx, 94)
    }

    func testVerticallyStackedDisplayUsesNegativeQuartzY() {
        // Primary display is 1728x1117 at y = 0. External 2560x1440 is stacked directly above it
        // in AppKit coordinates (y = 1117), so its Quartz top-left Y is 1117 - 1117 - 1440 = -1440.
        let topExternalFrame = CGRect(x: 0, y: 1117, width: 2560, height: 1440)
        let menuBarPx = DisplayProfile.computeMenuBarHeightPx(
            frame: topExternalFrame,
            visibleFrame: topExternalFrame,
            safeAreaTop: 0,
            backingScaleFactor: 2.0,
            mainScreenHeight: 1117,
            menuBarWindowBounds: [
                CGRect(x: 0, y: 0, width: 1728, height: 37),
                CGRect(x: 0, y: -1440, width: 2560, height: 25),
            ]
        )
        XCTAssertEqual(menuBarPx, 50)
    }

    func testComputeMenuBarHeightPxRejectsOutOfRangeOverlayBounds() {
        let frame = CGRect(x: 0, y: 0, width: 2560, height: 1440)

        let rejected = DisplayProfile.computeMenuBarHeightPx(
            frame: frame,
            visibleFrame: frame,
            safeAreaTop: 0,
            backingScaleFactor: 2.0,
            mainScreenHeight: 1440,
            menuBarWindowBounds: [
                CGRect(x: 0, y: 0, width: 2560, height: 0),
                CGRect(x: 0, y: 0, width: 2560, height: -24),
                CGRect(x: 0, y: 0, width: 2560, height: 121),
                CGRect(x: 0, y: 0, width: 2560, height: 1440),
            ]
        )
        XCTAssertEqual(rejected, 0)

        let acceptedBoundary = DisplayProfile.computeMenuBarHeightPx(
            frame: frame,
            visibleFrame: frame,
            safeAreaTop: 0,
            backingScaleFactor: 2.0,
            mainScreenHeight: 1440,
            menuBarWindowBounds: [
                CGRect(x: 0, y: 0, width: 2560, height: 120),
                CGRect(x: 0, y: 0, width: 2560, height: 121),
            ]
        )
        XCTAssertEqual(acceptedBoundary, 240)
    }

    @MainActor
    func testFilterMenuBarWindowBoundsAcceptsWindowServerAndRejectsInvalidEntries() {
        let menuLevel = 24
        let validWindowServer = CGRect(x: 0, y: 0, width: 1728, height: 37)
        let validCompactName = CGRect(x: 1728, y: -323, width: 2560, height: 25)
        let validMaxHeight = CGRect(x: 0, y: -1440, width: 2560, height: 120)
        let validNilOwner = CGRect(x: 2560, y: 0, width: 1920, height: 24)

        let entries: [[String: Any]] = [
            makeWindowInfo(layer: menuLevel, owner: "Window Server", bounds: validWindowServer),
            makeWindowInfo(layer: menuLevel, owner: "WindowServer", bounds: validCompactName),
            makeWindowInfo(layer: menuLevel, owner: "Window Server", bounds: validMaxHeight),
            makeWindowInfo(layer: menuLevel, owner: nil, bounds: validNilOwner),
            makeWindowInfo(layer: menuLevel, owner: "Dock", bounds: CGRect(x: 0, y: 0, width: 1728, height: 37)),
            makeWindowInfo(layer: menuLevel, owner: "Finder", bounds: CGRect(x: 0, y: 0, width: 1728, height: 25)),
            makeWindowInfo(layer: menuLevel, owner: "Window Server", bounds: CGRect(x: 0, y: 0, width: 1728, height: 121)),
            makeWindowInfo(layer: menuLevel, owner: "Window Server", bounds: CGRect(x: 0, y: 0, width: 1728, height: 0)),
            makeWindowInfo(layer: menuLevel, owner: "Window Server", bounds: CGRect(x: 0, y: 0, width: 1728, height: -5)),
            makeWindowInfo(layer: menuLevel + 1, owner: "Window Server", bounds: CGRect(x: 0, y: 0, width: 1728, height: 37)),
        ]

        let filtered = DisplayInspector.filterMenuBarWindowBounds(from: entries, menuLevel: menuLevel)
        XCTAssertEqual(filtered, [validWindowServer, validCompactName, validMaxHeight, validNilOwner])
    }

    private func makeWindowInfo(layer: Int, owner: String?, bounds: CGRect) -> [String: Any] {
        var info: [String: Any] = [
            kCGWindowLayer as String: layer,
            kCGWindowBounds as String: bounds.dictionaryRepresentation as NSDictionary,
        ]
        if let owner {
            info[kCGWindowOwnerName as String] = owner
        }
        return info
    }
}
