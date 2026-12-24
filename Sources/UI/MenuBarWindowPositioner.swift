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

    static func clampedOriginY(
        currentY: CGFloat,
        visibleFrame: CGRect,
        margin: CGFloat = 8
    ) -> CGFloat {
        let minY = (visibleFrame.minY + margin).rounded()
        return currentY < minY ? minY : currentY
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
                && frame.minY <= screenFrame.maxY + 4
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
        private static let deferredPositionTaskKey = "deferredPosition"

        private let cleanup = CleanupBag()
        private var isRepositioning = false
        private var anchoredIconFrame: CGRect?
        private var anchoredScreenFrame: CGRect?

        deinit {
            cleanup.cancelAndRemoveAll()
        }

        override func viewWillMove(toWindow newWindow: NSWindow?) {
            stopObserving()
            super.viewWillMove(toWindow: newWindow)
        }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            guard let window else {
                stopObserving()
                return
            }

            observe(window)
            centerWindowIfNeeded(window, refreshAnchor: true)

            let task = Task { @MainActor [weak self, weak window] in
                await Task.yield()
                guard !Task.isCancelled, let self, let window, self.window === window else { return }
                self.centerWindowIfNeeded(window, refreshAnchor: self.anchoredIconFrame == nil)
            }
            cleanup.setTask(task, forKey: Self.deferredPositionTaskKey)
        }

        private func stopObserving() {
            cleanup.cancelAndRemoveAll()
            anchoredIconFrame = nil
            anchoredScreenFrame = nil
        }

        private func observe(_ window: NSWindow) {
            stopObserving()
            let center = NotificationCenter.default

            let anchorRefreshNames: [Notification.Name] = [
                NSWindow.didBecomeKeyNotification,
                NSWindow.didChangeScreenNotification,
            ]
            for name in anchorRefreshNames {
                let token = center.addObserver(
                    forName: name,
                    object: window,
                    queue: .main
                ) { [weak self, weak window] _ in
                    Task { @MainActor [weak self, weak window] in
                        guard let self, let window, self.window === window else { return }
                        self.centerWindowIfNeeded(window, refreshAnchor: true)
                    }
                }
                cleanup.addObserver(center: center, token: token)
            }

            let repositionOnlyNames: [Notification.Name] = [
                NSWindow.didMoveNotification,
                NSWindow.didResizeNotification,
            ]
            for name in repositionOnlyNames {
                let token = center.addObserver(
                    forName: name,
                    object: window,
                    queue: .main
                ) { [weak self, weak window] _ in
                    Task { @MainActor [weak self, weak window] in
                        guard let self, let window, self.window === window else { return }
                        self.centerWindowIfNeeded(window, refreshAnchor: false)
                    }
                }
                cleanup.addObserver(center: center, token: token)
            }
        }

        private func centerWindowIfNeeded(_ window: NSWindow, refreshAnchor: Bool) {
            guard !isRepositioning, window.level != .normal, window.frame.width > 0 else { return }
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

            let iconFrame: CGRect
            if !refreshAnchor,
               let cachedFrame = anchoredIconFrame,
               anchoredScreenFrame == targetScreen.frame
            {
                iconFrame = cachedFrame
            } else {
                guard let resolvedFrame = resolveStatusItemFrame(for: window, on: targetScreen) else {
                    Log.ui.debug("No matching status bar window found for screen \(targetScreen.localizedName, privacy: .public)")
                    return
                }
                anchoredIconFrame = resolvedFrame
                anchoredScreenFrame = targetScreen.frame
                iconFrame = resolvedFrame
            }

            let visibleFrame = targetScreen.visibleFrame
            let targetX = MenuBarWindowPositioner.centeredOriginX(
                iconFrame: iconFrame,
                windowWidth: window.frame.width,
                screenFrame: visibleFrame
            )
            let targetY = MenuBarWindowPositioner.clampedOriginY(
                currentY: window.frame.origin.y,
                visibleFrame: visibleFrame
            )

            if abs(window.frame.origin.x - targetX) >= 0.5 || abs(window.frame.origin.y - targetY) >= 0.5 {
                window.setFrameOrigin(NSPoint(x: targetX, y: targetY))
            }
        }

        private func resolveStatusItemFrame(for window: NSWindow, on targetScreen: NSScreen) -> CGRect? {
            let statusBarWindows = (NSApp?.windows ?? []).filter { candidate in
                candidate !== window
                    && candidate.isVisible
                    && candidate.isOnActiveSpace
                    && candidate.alphaValue > 0
                    && NSStringFromClass(type(of: candidate)).contains("StatusBarWindow")
                    && candidate.frame.width > 0
                    && candidate.frame.height > 0
            }

            let sameScreenCandidates = statusBarWindows.filter { $0.screen == targetScreen }
            let candidates = sameScreenCandidates.isEmpty ? statusBarWindows : sameScreenCandidates

            return MenuBarWindowPositioner.matchingStatusItemFrame(
                from: candidates.map(\.frame),
                on: targetScreen.frame,
                mouseLocation: NSEvent.mouseLocation
            )
        }
    }
}
