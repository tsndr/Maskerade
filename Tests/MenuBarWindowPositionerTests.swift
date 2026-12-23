import CoreGraphics
import XCTest
@testable import Maskerade

final class MenuBarWindowPositionerTests: XCTestCase {
    func testCenteredOriginXCentersUnderIconWhenSpaceAllows() {
        let screen = CGRect(x: 0, y: 0, width: 1728, height: 1117)
        let icon = CGRect(x: 1180, y: 1080, width: 28, height: 37)

        let originX = MenuBarWindowPositioner.centeredOriginX(
            iconFrame: icon,
            windowWidth: 288,
            screenFrame: screen
        )

        XCTAssertEqual(originX, 1050)
    }

    func testCenteredOriginXClampsToRightEdgeWithMargin() {
        let screen = CGRect(x: 0, y: 0, width: 1728, height: 1117)
        let icon = CGRect(x: 1690, y: 1080, width: 28, height: 37)

        let originX = MenuBarWindowPositioner.centeredOriginX(
            iconFrame: icon,
            windowWidth: 288,
            screenFrame: screen
        )

        XCTAssertEqual(originX, 1432)
    }

    func testCenteredOriginXClampsToLeftEdgeWithMargin() {
        let screen = CGRect(x: 0, y: 0, width: 1728, height: 1117)
        let icon = CGRect(x: 20, y: 1080, width: 28, height: 37)

        let originX = MenuBarWindowPositioner.centeredOriginX(
            iconFrame: icon,
            windowWidth: 288,
            screenFrame: screen
        )

        XCTAssertEqual(originX, 8)
    }

    func testCenteredOriginXNarrowScreenFallsBackToScreenCenter() {
        let screen = CGRect(x: 100, y: 0, width: 296, height: 800)
        let icon = CGRect(x: 350, y: 763, width: 28, height: 37)

        let originX = MenuBarWindowPositioner.centeredOriginX(
            iconFrame: icon,
            windowWidth: 288,
            screenFrame: screen
        )

        XCTAssertEqual(originX, 104)
    }

    func testCenteredOriginXSupportsNegativeAndPositiveSecondaryDisplays() {
        let leftScreen = CGRect(x: -2560, y: 0, width: 2560, height: 1440)
        let leftIcon = CGRect(x: -400, y: 1415, width: 28, height: 25)
        XCTAssertEqual(
            MenuBarWindowPositioner.centeredOriginX(
                iconFrame: leftIcon,
                windowWidth: 288,
                screenFrame: leftScreen
            ),
            -530
        )

        let leftEdgeIcon = CGRect(x: -2550, y: 1415, width: 28, height: 25)
        XCTAssertEqual(
            MenuBarWindowPositioner.centeredOriginX(
                iconFrame: leftEdgeIcon,
                windowWidth: 288,
                screenFrame: leftScreen
            ),
            -2552
        )

        let rightScreen = CGRect(x: 1728, y: 0, width: 2560, height: 1440)
        let rightIcon = CGRect(x: 4250, y: 1415, width: 28, height: 25)
        XCTAssertEqual(
            MenuBarWindowPositioner.centeredOriginX(
                iconFrame: rightIcon,
                windowWidth: 288,
                screenFrame: rightScreen
            ),
            3992
        )
    }

    func testMatchingStatusItemFrameSelectsActiveDisplayAndIgnoresNonMenuBarFrames() {
        let primaryScreen = CGRect(x: 0, y: 0, width: 1728, height: 1117)
        let secondaryScreen = CGRect(x: 1728, y: 0, width: 2560, height: 1440)

        let primaryIcon = CGRect(x: 1300, y: 1080, width: 28, height: 37)
        let secondaryIcon = CGRect(x: 3800, y: 1415, width: 28, height: 25)
        let nonMenuBarFrame = CGRect(x: 3790, y: 900, width: 28, height: 25)
        let zeroSizeFrame = CGRect(x: 3810, y: 1415, width: 0, height: 25)

        let matchedOnSecondary = MenuBarWindowPositioner.matchingStatusItemFrame(
            from: [primaryIcon, nonMenuBarFrame, zeroSizeFrame, secondaryIcon],
            on: secondaryScreen,
            mouseLocation: CGPoint(x: 3805, y: 1425)
        )
        XCTAssertEqual(matchedOnSecondary, secondaryIcon)

        let matchedOnPrimary = MenuBarWindowPositioner.matchingStatusItemFrame(
            from: [primaryIcon, secondaryIcon],
            on: primaryScreen,
            mouseLocation: CGPoint(x: 1310, y: 1100)
        )
        XCTAssertEqual(matchedOnPrimary, primaryIcon)
    }

    func testMatchingStatusItemFramePicksClosestToMouseLocationX() {
        let screen = CGRect(x: 0, y: 0, width: 1728, height: 1117)
        let leftIcon = CGRect(x: 1200, y: 1080, width: 28, height: 37)
        let rightIcon = CGRect(x: 1420, y: 1080, width: 28, height: 37)

        let matched = MenuBarWindowPositioner.matchingStatusItemFrame(
            from: [leftIcon, rightIcon],
            on: screen,
            mouseLocation: CGPoint(x: 1430, y: 1095)
        )

        XCTAssertEqual(matched, rightIcon)
    }

    func testMatchingStatusItemFrameReturnsNilWhenNoValidCandidatesExist() {
        let screen = CGRect(x: 0, y: 0, width: 1728, height: 1117)
        let tooLow = CGRect(x: 1200, y: 900, width: 28, height: 37)
        let offScreen = CGRect(x: 2000, y: 1080, width: 28, height: 37)

        let matched = MenuBarWindowPositioner.matchingStatusItemFrame(
            from: [tooLow, offScreen],
            on: screen,
            mouseLocation: CGPoint(x: 1214, y: 1095)
        )

        XCTAssertNil(matched)
    }
}
