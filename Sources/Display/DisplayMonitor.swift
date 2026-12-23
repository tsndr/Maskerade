import AppKit
import CoreGraphics
import Foundation
import os

private final class MonitorCleanupState: @unchecked Sendable {
    private struct Entry {
        let center: NotificationCenter
        let token: NSObjectProtocol
    }

    private struct Storage {
        var entries: [Entry] = []
        var displayTask: Task<Void, Never>?
        var spaceTask: Task<Void, Never>?
    }

    private let lock = OSAllocatedUnfairLock(uncheckedState: Storage())

    var isEmpty: Bool {
        lock.withLockUnchecked { $0.entries.isEmpty }
    }

    func append(center: NotificationCenter, token: NSObjectProtocol) {
        lock.withLockUnchecked { $0.entries.append(Entry(center: center, token: token)) }
    }

    func setDisplayTask(_ task: Task<Void, Never>?) {
        let previous = lock.withLockUnchecked { storage -> Task<Void, Never>? in
            let old = storage.displayTask
            storage.displayTask = task
            return old
        }
        previous?.cancel()
    }

    func setSpaceTask(_ task: Task<Void, Never>?) {
        let previous = lock.withLockUnchecked { storage -> Task<Void, Never>? in
            let old = storage.spaceTask
            storage.spaceTask = task
            return old
        }
        previous?.cancel()
    }

    func cancelAndRemoveAll() {
        let snapshot = lock.withLockUnchecked { storage -> Storage in
            let current = storage
            storage = Storage()
            return current
        }
        snapshot.displayTask?.cancel()
        snapshot.spaceTask?.cancel()
        for entry in snapshot.entries {
            entry.center.removeObserver(entry.token)
        }
    }
}

@MainActor
final class DisplayMonitor {
    static let screenIsUnlockedNotification = Notification.Name("com.apple.screenIsUnlocked")
    private static let unlockGraceDelay: Duration = .milliseconds(250)

    private let displayDebounce: Duration
    private let spaceDebounce: Duration
    private let defaultCenter: NotificationCenter
    private let workspaceCenter: NotificationCenter
    private let distributedCenter: NotificationCenter
    private let isScreenLocked: @MainActor () -> Bool
    private let onDisplaysChanged: @MainActor () async -> Void
    private let onActiveSpaceChanged: @MainActor () async -> Void
    private let onWake: (@MainActor () async -> Void)?

    private let cleanup = MonitorCleanupState()
    private var pendingDisplaysChangedAfterUnlock: Bool = false
    private var pendingSpaceChangedAfterUnlock: Bool = false
    private var pendingWakeAfterUnlock: Bool = false

    init(
        displayDebounce: Duration = .milliseconds(750),
        spaceDebounce: Duration = .milliseconds(100),
        defaultCenter: NotificationCenter = .default,
        workspaceCenter: NotificationCenter = NSWorkspace.shared.notificationCenter,
        distributedCenter: NotificationCenter = DistributedNotificationCenter.default(),
        isScreenLocked: @escaping @MainActor () -> Bool = DisplayMonitor.isCurrentSessionScreenLocked,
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
        self.onDisplaysChanged = onDisplaysChanged
        self.onActiveSpaceChanged = onActiveSpaceChanged
        self.onWake = onWake
    }

    deinit {
        cleanup.cancelAndRemoveAll()
    }

    func start() {
        guard cleanup.isEmpty else { return }

        cleanup.append(
            center: defaultCenter,
            token: defaultCenter.addObserver(
                forName: NSApplication.didChangeScreenParametersNotification,
                object: nil,
                queue: .main
            ) { [weak self] _ in
                Task { @MainActor [weak self] in
                    self?.scheduleDisplaysChanged()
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
            cleanup.append(
                center: workspaceCenter,
                token: workspaceCenter.addObserver(
                    forName: name,
                    object: nil,
                    queue: .main
                ) { [weak self] _ in
                    Task { @MainActor [weak self] in
                        if isWakeNotification {
                            self?.pendingWakeAfterUnlock = true
                        }
                        self?.scheduleDisplaysChanged()
                    }
                }
            )
        }

        cleanup.append(
            center: workspaceCenter,
            token: workspaceCenter.addObserver(
                forName: NSWorkspace.activeSpaceDidChangeNotification,
                object: nil,
                queue: .main
            ) { [weak self] _ in
                Task { @MainActor [weak self] in
                    self?.scheduleSpaceChanged()
                }
            }
        )

        cleanup.append(
            center: distributedCenter,
            token: distributedCenter.addObserver(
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
        pendingDisplaysChangedAfterUnlock = false
        pendingSpaceChangedAfterUnlock = false
        pendingWakeAfterUnlock = false
        cleanup.cancelAndRemoveAll()
    }

    private func scheduleDisplaysChanged(fromUnlock: Bool = false) {
        if !fromUnlock && isScreenLocked() {
            pendingDisplaysChangedAfterUnlock = true
            cleanup.setDisplayTask(nil)
            return
        }

        let delay = displayDebounce
        let task = Task { @MainActor [weak self] in
            do {
                try await Task.sleep(for: delay)
            } catch {
                return
            }
            guard !Task.isCancelled, let self else { return }
            if self.isScreenLocked() {
                if fromUnlock {
                    do {
                        try await Task.sleep(for: max(delay, Self.unlockGraceDelay))
                    } catch {
                        return
                    }
                    guard !Task.isCancelled else { return }
                }
                if self.isScreenLocked() {
                    self.pendingDisplaysChangedAfterUnlock = true
                    return
                }
            }
            self.pendingDisplaysChangedAfterUnlock = false
            self.pendingSpaceChangedAfterUnlock = false
            let shouldNotifyWake = self.pendingWakeAfterUnlock
            self.pendingWakeAfterUnlock = false
            await self.onDisplaysChanged()
            if shouldNotifyWake {
                await self.onWake?()
            }
        }
        cleanup.setDisplayTask(task)
    }

    private func handleScreenUnlocked() {
        let needsDisplayReconcile = pendingDisplaysChangedAfterUnlock
        let needsSpaceReconcile = pendingSpaceChangedAfterUnlock
        guard needsDisplayReconcile || needsSpaceReconcile else { return }

        pendingDisplaysChangedAfterUnlock = false
        pendingSpaceChangedAfterUnlock = false

        if needsDisplayReconcile {
            scheduleDisplaysChanged(fromUnlock: true)
        } else if needsSpaceReconcile {
            scheduleSpaceChanged(fromUnlock: true)
        }
    }

    private func scheduleSpaceChanged(fromUnlock: Bool = false) {
        if !fromUnlock && isScreenLocked() {
            pendingSpaceChangedAfterUnlock = true
            cleanup.setSpaceTask(nil)
            return
        }

        let delay = spaceDebounce
        let task = Task { @MainActor [weak self] in
            do {
                try await Task.sleep(for: delay)
            } catch {
                return
            }
            guard !Task.isCancelled, let self else { return }
            if self.isScreenLocked() {
                if fromUnlock {
                    do {
                        try await Task.sleep(for: max(delay, Self.unlockGraceDelay))
                    } catch {
                        return
                    }
                    guard !Task.isCancelled else { return }
                }
                if self.isScreenLocked() {
                    self.pendingSpaceChangedAfterUnlock = true
                    return
                }
            }
            self.pendingSpaceChangedAfterUnlock = false
            await self.onActiveSpaceChanged()
        }
        cleanup.setSpaceTask(task)
    }

    static func isCurrentSessionScreenLocked() -> Bool {
        guard let session = CGSessionCopyCurrentDictionary() as NSDictionary? else {
            return false
        }
        return (session["CGSSessionScreenIsLocked"] as? Bool) == true
    }
}
