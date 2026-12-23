import AppKit
import SwiftUI

enum MenuBarWindowPositioner {
    static func centeredOriginX(
        iconFrame: CGRect,
        windowWidth: CGFloat,
        screenFrame: CGRect,
        margin: CGFloat = 8
    ) -> CGFloat {
        let idealX = iconFrame.midX - windowWidth / 2
        let minX = screenFrame.minX + margin
        let maxX = screenFrame.maxX - windowWidth - margin

        if minX > maxX {
            return (screenFrame.minX + (screenFrame.width - windowWidth) / 2).rounded()
        }

        return min(max(idealX, minX), maxX).rounded()
    }

    static func matchingStatusItemFrame(
        from statusItemFrames: [CGRect],
        on screenFrame: CGRect,
        mouseLocation: CGPoint
    ) -> CGRect? {
        let candidates = statusItemFrames.filter { frame in
            frame.width > 0
                && frame.height > 0
                && frame.midX >= screenFrame.minX
                && frame.midX <= screenFrame.maxX
                && frame.maxY <= screenFrame.maxY + 2
                && frame.minY >= screenFrame.maxY - 120
        }

        return candidates.min { lhs, rhs in
            abs(lhs.midX - mouseLocation.x) < abs(rhs.midX - mouseLocation.x)
        }
    }
}

struct MenuBarWindowCenteringView: NSViewRepresentable {
    func makeNSView(context: Context) -> PositioningView {
        PositioningView()
    }

    func updateNSView(_ nsView: PositioningView, context: Context) {}

    @MainActor
    final class PositioningView: NSView {
        private var isRepositioning = false

        deinit {
            NotificationCenter.default.removeObserver(self)
        }

        override func viewWillMove(toWindow newWindow: NSWindow?) {
            NotificationCenter.default.removeObserver(self)
            super.viewWillMove(toWindow: newWindow)
        }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            guard let window else { return }

            observe(window)
            centerWindowIfNeeded(window)

            DispatchQueue.main.async { [weak self, weak window] in
                MainActor.assumeIsolated {
                    guard let self, let window, self.window === window else { return }
                    self.centerWindowIfNeeded(window)
                }
            }
        }

        private func observe(_ window: NSWindow) {
            let center = NotificationCenter.default
            center.removeObserver(self)
            let names: [Notification.Name] = [
                NSWindow.didBecomeKeyNotification,
                NSWindow.didMoveNotification,
                NSWindow.didResizeNotification,
                NSWindow.didChangeScreenNotification,
            ]
            for name in names {
                center.addObserver(
                    self,
                    selector: #selector(handleWindowNotification(_:)),
                    name: name,
                    object: window
                )
            }
        }

        @objc private func handleWindowNotification(_ notification: Notification) {
            guard let window = notification.object as? NSWindow, window === self.window else {
                return
            }
            centerWindowIfNeeded(window)
        }

        private func centerWindowIfNeeded(_ window: NSWindow) {
            guard !isRepositioning, window.frame.width > 0 else { return }
            isRepositioning = true
            defer { isRepositioning = false }

            guard let targetScreen = window.screen
                ?? NSScreen.screens.first(where: {
                    $0.frame.contains(CGPoint(x: window.frame.midX, y: window.frame.midY))
                })
                ?? NSScreen.main
            else {
                return
            }

            let statusBarWindows = (NSApp?.windows ?? []).filter { candidate in
                candidate !== window
                    && NSStringFromClass(type(of: candidate)).contains("StatusBarWindow")
                    && candidate.frame.width > 0
                    && candidate.frame.height > 0
            }

            let sameScreenCandidates = statusBarWindows.filter { $0.screen == targetScreen }
            let candidates = sameScreenCandidates.isEmpty ? statusBarWindows : sameScreenCandidates

            guard let iconFrame = MenuBarWindowPositioner.matchingStatusItemFrame(
                from: candidates.map(\.frame),
                on: targetScreen.frame,
                mouseLocation: NSEvent.mouseLocation
            ) else {
                return
            }

            let targetX = MenuBarWindowPositioner.centeredOriginX(
                iconFrame: iconFrame,
                windowWidth: window.frame.width,
                screenFrame: targetScreen.frame
            )

            if abs(window.frame.origin.x - targetX) >= 0.5 {
                window.setFrameOrigin(NSPoint(x: targetX, y: window.frame.origin.y))
            }
        }
    }
}
