import CoreGraphics
import XCTest
@testable import Maskerade

final class MenuBarDismissPolicyTests: XCTestCase {
    private let panelFrame = CGRect(x: 1000, y: 650, width: 304, height: 420)
    private let statusItemFrame = CGRect(x: 1138, y: 1080, width: 28, height: 37)
    private let outsidePoint = CGPoint(x: 400, y: 500)
    private let insidePanelPoint = CGPoint(x: 1150, y: 820)
    private let insideStatusItemPoint = CGPoint(x: 1152, y: 1098)

    func testNormalOutsideClickDefersOnDownAndDismissesOnRelease() {
        var policy = MenuBarDismissPolicy()
        policy.panelDidOpen()

        XCTAssertEqual(
            policy.handleLeftMouseDown(
                at: outsidePoint,
                panelFrame: panelFrame,
                statusItemFrame: statusItemFrame
            ),
            .none
        )
        XCTAssertTrue(policy.hasPendingOutsidePress)

        // Finder activating while mouse is still held down must not dismiss.
        XCTAssertEqual(policy.handleFocusLost(isLeftMouseButtonDown: true), .none)

        // Releasing outside dismisses the panel.
        XCTAssertEqual(
            policy.handleLeftMouseReleased(at: outsidePoint, panelFrame: panelFrame),
            .dismiss
        )
        XCTAssertFalse(policy.hasPendingOutsidePress)
    }

    func testDragFromOutsideIntoPanelStaysOpenOnDrop() {
        var policy = MenuBarDismissPolicy()
        policy.panelDidOpen()

        XCTAssertEqual(
            policy.handleLeftMouseDown(
                at: outsidePoint,
                panelFrame: panelFrame,
                statusItemFrame: statusItemFrame
            ),
            .none
        )
        XCTAssertEqual(policy.handleFocusLost(isLeftMouseButtonDown: true), .none)

        // Dropping inside the panel keeps it open.
        XCTAssertEqual(
            policy.handleLeftMouseReleased(at: insidePanelPoint, panelFrame: panelFrame),
            .none
        )
        XCTAssertFalse(policy.hasPendingOutsidePress)

        // A subsequent normal outside click still dismisses the panel.
        XCTAssertEqual(
            policy.handleLeftMouseDown(
                at: outsidePoint,
                panelFrame: panelFrame,
                statusItemFrame: statusItemFrame
            ),
            .none
        )
        XCTAssertEqual(
            policy.handleLeftMouseReleased(at: outsidePoint, panelFrame: panelFrame),
            .dismiss
        )
    }

    func testFocusLostBeforeGlobalMouseDownStillDefersDrag() {
        var policy = MenuBarDismissPolicy()
        policy.panelDidOpen()

        // macOS can deliver didResignKey before the global leftMouseDown monitor.
        XCTAssertEqual(policy.handleFocusLost(isLeftMouseButtonDown: true), .none)
        XCTAssertTrue(policy.hasPendingOutsidePress)

        XCTAssertEqual(
            policy.handleLeftMouseReleased(at: insidePanelPoint, panelFrame: panelFrame),
            .none
        )
    }

    func testFocusLostWithoutMouseDownDismissesImmediately() {
        var policy = MenuBarDismissPolicy()
        policy.panelDidOpen()

        // e.g. Cmd+Tab or another app activating programmatically.
        XCTAssertEqual(policy.handleFocusLost(isLeftMouseButtonDown: false), .dismiss)
    }

    func testRightClickOutsideDismissesImmediately() {
        var policy = MenuBarDismissPolicy()
        policy.panelDidOpen()

        XCTAssertEqual(
            policy.handleRightMouseDown(
                at: outsidePoint,
                panelFrame: panelFrame,
                statusItemFrame: statusItemFrame
            ),
            .dismiss
        )
    }

    func testClicksInsidePanelOrStatusItemDoNotDismiss() {
        var policy = MenuBarDismissPolicy()
        policy.panelDidOpen()

        XCTAssertEqual(
            policy.handleLeftMouseDown(
                at: insidePanelPoint,
                panelFrame: panelFrame,
                statusItemFrame: statusItemFrame
            ),
            .none
        )
        XCTAssertFalse(policy.hasPendingOutsidePress)

        XCTAssertEqual(
            policy.handleLeftMouseDown(
                at: insideStatusItemPoint,
                panelFrame: panelFrame,
                statusItemFrame: statusItemFrame
            ),
            .none
        )
        XCTAssertFalse(policy.hasPendingOutsidePress)

        XCTAssertEqual(
            policy.handleRightMouseDown(
                at: insidePanelPoint,
                panelFrame: panelFrame,
                statusItemFrame: statusItemFrame
            ),
            .none
        )
    }

    func testEscapeDismissesWhenOpenAndNotTrackingMenu() {
        var policy = MenuBarDismissPolicy()
        XCTAssertEqual(policy.handleEscapeKey(), .none)

        policy.panelDidOpen()
        XCTAssertEqual(policy.handleEscapeKey(), .dismiss)
    }

    func testMenuTrackingSuppressesDismissalUntilMenuEnds() {
        var policy = MenuBarDismissPolicy()
        policy.panelDidOpen()
        policy.menuDidBeginTracking()

        XCTAssertEqual(policy.handleFocusLost(isLeftMouseButtonDown: false), .none)
        XCTAssertEqual(
            policy.handleLeftMouseDown(
                at: outsidePoint,
                panelFrame: panelFrame,
                statusItemFrame: statusItemFrame
            ),
            .none
        )
        XCTAssertEqual(
            policy.handleLeftMouseReleased(at: outsidePoint, panelFrame: panelFrame),
            .none
        )
        XCTAssertEqual(policy.handleEscapeKey(), .none)

        policy.menuDidEndTracking()
        XCTAssertEqual(policy.handleFocusLost(isLeftMouseButtonDown: false), .dismiss)
    }

    func testEventsIgnoredWhenPanelClosed() {
        var policy = MenuBarDismissPolicy()
        policy.panelDidOpen()
        policy.panelDidClose()

        XCTAssertEqual(policy.handleFocusLost(isLeftMouseButtonDown: false), .none)
        XCTAssertEqual(
            policy.handleLeftMouseDown(
                at: outsidePoint,
                panelFrame: panelFrame,
                statusItemFrame: statusItemFrame
            ),
            .none
        )
        XCTAssertEqual(
            policy.handleLeftMouseReleased(at: outsidePoint, panelFrame: panelFrame),
            .none
        )
        XCTAssertEqual(policy.handleEscapeKey(), .none)
    }
}
