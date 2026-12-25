import CoreGraphics

/// Pure state machine governing drag-aware dismissal of the menu bar panel.
///
/// Outside left-clicks defer dismissal until mouse-up so dragging files from Finder or
/// the Desktop into the open panel does not dismiss it on mouse-down.
struct MenuBarDismissPolicy: Equatable, Sendable {
    enum Action: Equatable, Sendable {
        case none
        case dismiss
    }

    private(set) var isOpen: Bool = false
    private(set) var isMenuTracking: Bool = false
    private(set) var hasPendingOutsidePress: Bool = false

    mutating func panelDidOpen() {
        isOpen = true
        isMenuTracking = false
        hasPendingOutsidePress = false
    }

    mutating func panelDidClose() {
        isOpen = false
        isMenuTracking = false
        hasPendingOutsidePress = false
    }

    mutating func menuDidBeginTracking() {
        guard isOpen else { return }
        isMenuTracking = true
        hasPendingOutsidePress = false
    }

    mutating func menuDidEndTracking() {
        isMenuTracking = false
    }

    mutating func handleLeftMouseDown(
        at point: CGPoint,
        panelFrame: CGRect,
        statusItemFrame: CGRect?
    ) -> Action {
        guard isOpen, !isMenuTracking else { return .none }
        if panelFrame.contains(point) {
            hasPendingOutsidePress = false
            return .none
        }
        if let statusItemFrame, statusItemFrame.contains(point) {
            // Let the status bar button action toggle the panel without double-toggling.
            hasPendingOutsidePress = false
            return .none
        }

        hasPendingOutsidePress = true
        return .none
    }

    mutating func handleRightMouseDown(
        at point: CGPoint,
        panelFrame: CGRect,
        statusItemFrame: CGRect?
    ) -> Action {
        guard isOpen, !isMenuTracking else { return .none }
        if panelFrame.contains(point) {
            return .none
        }
        if let statusItemFrame, statusItemFrame.contains(point) {
            return .none
        }
        hasPendingOutsidePress = false
        return .dismiss
    }

    mutating func handleLeftMouseReleased(
        at point: CGPoint,
        panelFrame: CGRect
    ) -> Action {
        guard isOpen, !isMenuTracking else { return .none }
        guard hasPendingOutsidePress else { return .none }

        hasPendingOutsidePress = false
        if panelFrame.contains(point) {
            return .none
        }
        return .dismiss
    }

    mutating func handleFocusLost(isLeftMouseButtonDown: Bool) -> Action {
        guard isOpen, !isMenuTracking else { return .none }
        if isLeftMouseButtonDown || hasPendingOutsidePress {
            // Defer dismissal while the left mouse button is held so drags can start.
            hasPendingOutsidePress = true
            return .none
        }
        return .dismiss
    }

    mutating func handleEscapeKey() -> Action {
        guard isOpen, !isMenuTracking else { return .none }
        return .dismiss
    }
}
