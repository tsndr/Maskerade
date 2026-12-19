import AppKit
import CoreGraphics
import Foundation

@MainActor
final class DisplayMonitor {
    static let screenIsUnlockedNotification = Notification.Name("com.apple.screenIsUnlocked")

    private let displayDebounce: Duration
    private let spaceDebounce: Duration
    private let defaultCenter: NotificationCenter
    private let workspaceCenter: NotificationCenter
    private let distributedCenter: NotificationCenter
    private let isScreenLocked: @MainActor () -> Bool
    private let onDisplaysChanged: @MainActor () async -> Void
    private let onActiveSpaceChanged: @MainActor () async -> Void

    private var defaultObservers: [NSObjectProtocol] = []
    private var workspaceObservers: [NSObjectProtocol] = []
    private var distributedObservers: [NSObjectProtocol] = []
    private var displayDebounceTask: Task<Void, Never>?
    private var spaceDebounceTask: Task<Void, Never>?
    private var pendingDisplaysChangedAfterUnlock: Bool = false

    init(
        displayDebounce: Duration = .milliseconds(750),
        spaceDebounce: Duration = .milliseconds(100),
        defaultCenter: NotificationCenter = .default,
        workspaceCenter: NotificationCenter = NSWorkspace.shared.notificationCenter,
        distributedCenter: NotificationCenter = DistributedNotificationCenter.default(),
        isScreenLocked: @escaping @MainActor () -> Bool = DisplayMonitor.isCurrentSessionScreenLocked,
        onDisplaysChanged: @escaping @MainActor () async -> Void,
        onActiveSpaceChanged: @escaping @MainActor () async -> Void
    ) {
        self.displayDebounce = displayDebounce
        self.spaceDebounce = spaceDebounce
        self.defaultCenter = defaultCenter
        self.workspaceCenter = workspaceCenter
        self.distributedCenter = distributedCenter
        self.isScreenLocked = isScreenLocked
        self.onDisplaysChanged = onDisplaysChanged
        self.onActiveSpaceChanged = onActiveSpaceChanged
    }

    func start() {
        guard defaultObservers.isEmpty && workspaceObservers.isEmpty && distributedObservers.isEmpty else {
            return
        }

        defaultObservers.append(
            defaultCenter.addObserver(
                forName: NSApplication.didChangeScreenParametersNotification,
                object: nil,
                queue: .main
            ) { [weak self] _ in
                Task { @MainActor [weak self] in
                    self?.scheduleDisplaysChanged()
                }
            }
        )

        for name in [NSWorkspace.screensDidWakeNotification, NSWorkspace.didWakeNotification] {
            workspaceObservers.append(
                workspaceCenter.addObserver(
                    forName: name,
                    object: nil,
                    queue: .main
                ) { [weak self] _ in
                    Task { @MainActor [weak self] in
                        self?.scheduleDisplaysChanged()
                    }
                }
            )
        }

        workspaceObservers.append(
            workspaceCenter.addObserver(
                forName: NSWorkspace.activeSpaceDidChangeNotification,
                object: nil,
                queue: .main
            ) { [weak self] _ in
                Task { @MainActor [weak self] in
                    self?.scheduleSpaceChanged()
                }
            }
        )

        distributedObservers.append(
            distributedCenter.addObserver(
                forName: Self.screenIsUnlockedNotification,
                object: nil,
                queue: .main
            ) { [weak self] _ in
                Task { @MainActor [weak self] in
                    self?.handleScreenUnlocked()
                }
            }
        )
    }

    func stop() {
        displayDebounceTask?.cancel()
        displayDebounceTask = nil
        spaceDebounceTask?.cancel()
        spaceDebounceTask = nil
        pendingDisplaysChangedAfterUnlock = false

        for token in defaultObservers {
            defaultCenter.removeObserver(token)
        }
        defaultObservers.removeAll()

        for token in workspaceObservers {
            workspaceCenter.removeObserver(token)
        }
        workspaceObservers.removeAll()

        for token in distributedObservers {
            distributedCenter.removeObserver(token)
        }
        distributedObservers.removeAll()
    }

    private func scheduleDisplaysChanged() {
        if isScreenLocked() {
            pendingDisplaysChangedAfterUnlock = true
            displayDebounceTask?.cancel()
            displayDebounceTask = nil
            return
        }

        displayDebounceTask?.cancel()
        let delay = displayDebounce
        displayDebounceTask = Task { @MainActor [weak self] in
            do {
                try await Task.sleep(for: delay)
            } catch {
                return
            }
            guard !Task.isCancelled, let self else { return }
            if self.isScreenLocked() {
                self.pendingDisplaysChangedAfterUnlock = true
                return
            }
            self.pendingDisplaysChangedAfterUnlock = false
            await self.onDisplaysChanged()
        }
    }

    private func handleScreenUnlocked() {
        guard pendingDisplaysChangedAfterUnlock else { return }
        pendingDisplaysChangedAfterUnlock = false
        scheduleDisplaysChanged()
    }

    private func scheduleSpaceChanged() {
        guard !isScreenLocked() else { return }

        spaceDebounceTask?.cancel()
        let delay = spaceDebounce
        spaceDebounceTask = Task { @MainActor [weak self] in
            do {
                try await Task.sleep(for: delay)
            } catch {
                return
            }
            guard !Task.isCancelled, let self, !self.isScreenLocked() else { return }
            await self.onActiveSpaceChanged()
        }
    }

    static func isCurrentSessionScreenLocked() -> Bool {
        guard let session = CGSessionCopyCurrentDictionary() as NSDictionary? else {
            return false
        }
        return (session["CGSSessionScreenIsLocked"] as? Bool) == true
    }
}
