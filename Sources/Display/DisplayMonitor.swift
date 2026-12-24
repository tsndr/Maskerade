import AppKit
import CoreGraphics
import Foundation

@MainActor
final class DisplayMonitor {
    static let screenIsUnlockedNotification = Notification.Name("com.apple.screenIsUnlocked")
    static let unlockGraceDelay: Duration = .milliseconds(250)
    static let maxUnlockRetries: Int = 8

    private enum TaskKey {
        static let display = "display"
        static let space = "space"
    }

    private enum EventKind: Equatable {
        case display
        case space

        var taskKey: String {
            switch self {
            case .display: TaskKey.display
            case .space: TaskKey.space
            }
        }
    }

    private let displayDebounce: Duration
    private let spaceDebounce: Duration
    private let defaultCenter: NotificationCenter
    private let workspaceCenter: NotificationCenter
    private let distributedCenter: NotificationCenter
    private let isScreenLocked: @MainActor () -> Bool
    private let sleep: @Sendable (Duration) async throws -> Void
    private let onDisplaysChanged: @MainActor () async -> Void
    private let onActiveSpaceChanged: @MainActor () async -> Void
    private let onWake: (@MainActor () async -> Void)?

    private let cleanup = CleanupBag()
    private var pendingDisplaysChangedAfterUnlock: Bool = false
    private var pendingSpaceChangedAfterUnlock: Bool = false
    private var pendingWakeAfterUnlock: Bool = false
    private var activeUnlockRecovery: EventKind?
    private var isSleeping: Bool = false

    init(
        displayDebounce: Duration = .milliseconds(750),
        spaceDebounce: Duration = .milliseconds(100),
        defaultCenter: NotificationCenter = .default,
        workspaceCenter: NotificationCenter = NSWorkspace.shared.notificationCenter,
        distributedCenter: NotificationCenter = DistributedNotificationCenter.default(),
        isScreenLocked: @escaping @MainActor () -> Bool = DisplayMonitor.isCurrentSessionScreenLocked,
        sleep: @escaping @Sendable (Duration) async throws -> Void = { try await Task.sleep(for: $0) },
        onDisplaysChanged: @escaping @MainActor () async -> Void,
        onActiveSpaceChanged: @escaping @MainActor () async -> Void,
        onWake: (@MainActor () async -> Void)? = nil
    ) {
        self.displayDebounce = displayDebounce
        self.spaceDebounce = spaceDebounce
        self.defaultCenter = defaultCenter
        self.workspaceCenter = workspaceCenter
        self.distributedCenter = distributedCenter
        self.isScreenLocked = isScreenLocked
        self.sleep = sleep
        self.onDisplaysChanged = onDisplaysChanged
        self.onActiveSpaceChanged = onActiveSpaceChanged
        self.onWake = onWake
    }

    deinit {
        cleanup.cancelAndRemoveAll()
    }

    func start() {
        guard !cleanup.hasObservers else { return }

        cleanup.addObserver(
            center: defaultCenter,
            token: defaultCenter.addObserver(
                forName: NSApplication.didChangeScreenParametersNotification,
                object: nil,
                queue: .main
            ) { [weak self] _ in
                MainActor.assumeIsolated {
                    self?.scheduleDebounced(kind: .display)
                }
            }
        )

        let workspaceDisplayNotifications: [Notification.Name] = [
            NSWorkspace.screensDidWakeNotification,
            NSWorkspace.didWakeNotification,
            NSWorkspace.sessionDidBecomeActiveNotification,
        ]
        for name in workspaceDisplayNotifications {
            let isWakeNotification = name == NSWorkspace.screensDidWakeNotification
                || name == NSWorkspace.didWakeNotification
            cleanup.addObserver(
                center: workspaceCenter,
                token: workspaceCenter.addObserver(
                    forName: name,
                    object: nil,
                    queue: .main
                ) { [weak self] _ in
                    MainActor.assumeIsolated {
                        guard let self, self.cleanup.hasObservers else { return }
                        self.isSleeping = false
                        if isWakeNotification {
                            self.pendingWakeAfterUnlock = true
                        }
                        self.scheduleDebounced(kind: .display)
                    }
                }
            )
        }

        let workspaceSleepNotifications: [Notification.Name] = [
            NSWorkspace.willSleepNotification,
            NSWorkspace.screensDidSleepNotification,
        ]
        for name in workspaceSleepNotifications {
            cleanup.addObserver(
                center: workspaceCenter,
                token: workspaceCenter.addObserver(
                    forName: name,
                    object: nil,
                    queue: .main
                ) { [weak self] _ in
                    MainActor.assumeIsolated {
                        self?.handleWillSleep()
                    }
                }
            )
        }

        cleanup.addObserver(
            center: workspaceCenter,
            token: workspaceCenter.addObserver(
                forName: NSWorkspace.activeSpaceDidChangeNotification,
                object: nil,
                queue: .main
            ) { [weak self] _ in
                MainActor.assumeIsolated {
                    self?.scheduleDebounced(kind: .space)
                }
            }
        )

        cleanup.addObserver(
            center: distributedCenter,
            token: distributedCenter.addObserver(
                forName: Self.screenIsUnlockedNotification,
                object: nil,
                queue: .main
            ) { [weak self] _ in
                MainActor.assumeIsolated {
                    self?.handleScreenUnlocked()
                }
            }
        )
    }

    func stop() {
        pendingDisplaysChangedAfterUnlock = false
        pendingSpaceChangedAfterUnlock = false
        pendingWakeAfterUnlock = false
        activeUnlockRecovery = nil
        isSleeping = false
        cleanup.cancelAndRemoveAll()
    }

    private func handleWillSleep() {
        guard cleanup.hasObservers else { return }
        isSleeping = true
        activeUnlockRecovery = nil
        cleanup.clearTask(forKey: TaskKey.display)
        cleanup.clearTask(forKey: TaskKey.space)
    }

    private func handleScreenUnlocked() {
        guard cleanup.hasObservers else { return }
        isSleeping = false

        let needsDisplayReconcile = pendingDisplaysChangedAfterUnlock || activeUnlockRecovery == .display
        let needsSpaceReconcile = pendingSpaceChangedAfterUnlock || activeUnlockRecovery == .space
        guard needsDisplayReconcile || needsSpaceReconcile else { return }

        pendingDisplaysChangedAfterUnlock = false
        pendingSpaceChangedAfterUnlock = false

        if needsDisplayReconcile {
            scheduleDebounced(kind: .display, fromUnlock: true)
        } else if needsSpaceReconcile {
            scheduleDebounced(kind: .space, fromUnlock: true)
        }
    }

    private func scheduleDebounced(kind: EventKind, fromUnlock: Bool = false) {
        guard cleanup.hasObservers else { return }

        if isSleeping {
            markPendingAfterUnlock(kind)
            cleanup.clearTask(forKey: kind.taskKey)
            return
        }

        if !fromUnlock, let inFlightRecovery = activeUnlockRecovery {
            if kind == .space && inFlightRecovery == .display {
                // Full display reconcile already covers active-space catch-up.
                return
            }
            if inFlightRecovery == kind && isScreenLocked() {
                // Preserve the active unlock grace-retry task instead of cancelling it mid-unlock.
                return
            }
        }

        let effectiveFromUnlock = fromUnlock || activeUnlockRecovery != nil

        if !effectiveFromUnlock && isScreenLocked() {
            markPendingAfterUnlock(kind)
            cleanup.clearTask(forKey: kind.taskKey)
            return
        }

        if effectiveFromUnlock {
            activeUnlockRecovery = kind
            if kind == .display {
                cleanup.clearTask(forKey: TaskKey.space)
            }
        }

        let delay = kind == .display ? displayDebounce : spaceDebounce
        let sleepFn = sleep
        let task = Task { @MainActor [weak self] in
            do {
                try await sleepFn(delay)
            } catch {
                return
            }
            guard !Task.isCancelled, let self, self.cleanup.hasObservers, !self.isSleeping else {
                return
            }

            if self.isScreenLocked() {
                if effectiveFromUnlock {
                    var remainingRetries = Self.maxUnlockRetries
                    while self.isScreenLocked() && remainingRetries > 0 {
                        remainingRetries -= 1
                        do {
                            try await sleepFn(Self.unlockGraceDelay)
                        } catch {
                            return
                        }
                        guard !Task.isCancelled, self.cleanup.hasObservers, !self.isSleeping else {
                            return
                        }
                    }
                }
                if self.isScreenLocked() {
                    if self.activeUnlockRecovery == kind {
                        self.activeUnlockRecovery = nil
                    }
                    self.markPendingAfterUnlock(kind)
                    return
                }
            }

            if self.activeUnlockRecovery == kind {
                self.activeUnlockRecovery = nil
            }

            switch kind {
            case .display:
                self.pendingDisplaysChangedAfterUnlock = false
                self.pendingSpaceChangedAfterUnlock = false
                let shouldNotifyWake = self.pendingWakeAfterUnlock
                self.pendingWakeAfterUnlock = false
                await self.onDisplaysChanged()
                guard !Task.isCancelled else { return }
                if shouldNotifyWake {
                    await self.onWake?()
                }
            case .space:
                self.pendingSpaceChangedAfterUnlock = false
                await self.onActiveSpaceChanged()
            }
        }

        cleanup.setTask(task, forKey: kind.taskKey)
    }

    private func markPendingAfterUnlock(_ kind: EventKind) {
        switch kind {
        case .display:
            pendingDisplaysChangedAfterUnlock = true
        case .space:
            pendingSpaceChangedAfterUnlock = true
        }
    }

    static func isCurrentSessionScreenLocked() -> Bool {
        guard let session = CGSessionCopyCurrentDictionary() as NSDictionary? else {
            return false
        }
        return isSessionLockedOrInactive(session)
    }

    nonisolated static func isSessionLockedOrInactive(_ session: NSDictionary) -> Bool {
        if (session["CGSSessionScreenIsLocked"] as? Bool) == true {
            return true
        }
        if (session[kCGSessionOnConsoleKey] as? Bool) == false {
            return true
        }
        return false
    }
}
