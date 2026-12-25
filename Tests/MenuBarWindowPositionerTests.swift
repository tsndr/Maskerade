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

    func testCenteredOriginXClampsAgainstVisibleFrameForSideDock() {
        let leftDockVisibleFrame = CGRect(x: 72, y: 0, width: 1656, height: 1080)
        let leftEdgeIcon = CGRect(x: 80, y: 1080, width: 28, height: 37)
        XCTAssertEqual(
            MenuBarWindowPositioner.centeredOriginX(
                iconFrame: leftEdgeIcon,
                windowWidth: 288,
                screenFrame: leftDockVisibleFrame
            ),
            80
        )

        let rightDockVisibleFrame = CGRect(x: 0, y: 0, width: 1656, height: 1080)
        let rightEdgeIcon = CGRect(x: 1640, y: 1080, width: 28, height: 37)
        XCTAssertEqual(
            MenuBarWindowPositioner.centeredOriginX(
                iconFrame: rightEdgeIcon,
                windowWidth: 288,
                screenFrame: rightDockVisibleFrame
            ),
            1360
        )
    }

    func testClampedOriginYPreventsClippingBelowVisibleFrame() {
        let visibleFrame = CGRect(x: 0, y: 70, width: 1728, height: 1010)

        XCTAssertEqual(
            MenuBarWindowPositioner.clampedOriginY(currentY: 40, visibleFrame: visibleFrame),
            78
        )
        XCTAssertEqual(
            MenuBarWindowPositioner.clampedOriginY(currentY: 400, visibleFrame: visibleFrame),
            400
        )
    }

    func testAnchoredFrameCentersBelowStatusItemAndKeepsTopEdgeAnchoredOnResize() {
        let visibleFrame = CGRect(x: 0, y: 70, width: 1728, height: 1010)
        let iconFrame = CGRect(x: 1180, y: 1080, width: 28, height: 37)

        let compact = MenuBarWindowPositioner.anchoredFrame(
            iconFrame: iconFrame,
            windowSize: CGSize(width: 304, height: 340),
            visibleFrame: visibleFrame
        )
        let expanded = MenuBarWindowPositioner.anchoredFrame(
            iconFrame: iconFrame,
            windowSize: CGSize(width: 304, height: 460),
            visibleFrame: visibleFrame
        )

        XCTAssertEqual(compact, CGRect(x: 1042, y: 734, width: 304, height: 340))
        XCTAssertEqual(expanded, CGRect(x: 1042, y: 614, width: 304, height: 460))
        XCTAssertEqual(compact.maxY, expanded.maxY)
    }

    func testAnchoredFrameRespectsAutoHiddenSlidDownMenuBarAndClampsTallPanel() {
        let autoHiddenVisibleFrame = CGRect(x: 0, y: 0, width: 1728, height: 1117)
        let slidDownIcon = CGRect(x: 1300, y: 1080, width: 28, height: 37)

        let frame = MenuBarWindowPositioner.anchoredFrame(
            iconFrame: slidDownIcon,
            windowSize: CGSize(width: 304, height: 400),
            visibleFrame: autoHiddenVisibleFrame
        )
        XCTAssertEqual(frame.maxY, 1074)

        let shortVisibleFrame = CGRect(x: 0, y: 70, width: 1728, height: 400)
        let clamped = MenuBarWindowPositioner.anchoredFrame(
            iconFrame: CGRect(x: 1300, y: 470, width: 28, height: 30),
            windowSize: CGSize(width: 304, height: 420),
            visibleFrame: shortVisibleFrame
        )
        XCTAssertEqual(clamped.origin.y, 78)
    }

    func testFallbackFrameAnchorsToTopRightOfVisibleFrame() {
        let visibleFrame = CGRect(x: 0, y: 70, width: 1728, height: 1010)
        let frame = MenuBarWindowPositioner.fallbackFrame(
            windowSize: CGSize(width: 304, height: 360),
            visibleFrame: visibleFrame
        )

        XCTAssertEqual(frame, CGRect(x: 1416, y: 714, width: 304, height: 360))
    }
}
