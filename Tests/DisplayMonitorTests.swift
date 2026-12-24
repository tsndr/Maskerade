import AppKit
import CoreGraphics
import Foundation
import os
import XCTest
@testable import Maskerade

private final class ManualSleepController: Sendable {
    private struct PendingSleep {
        let id: UUID
        let duration: Duration
        let continuation: CheckedContinuation<Void, any Error>
    }

    private struct State {
        var pending: [PendingSleep] = []
        var preCancelledIDs: Set<UUID> = []
        var requestedDurations: [Duration] = []
        var cancelledCount: Int = 0
        var sleepWaiters: [CheckedContinuation<Void, Never>] = []
    }

    private let state = OSAllocatedUnfairLock(uncheckedState: State())

    var requestedDurations: [Duration] {
        state.withLockUnchecked { $0.requestedDurations }
    }

    var pendingCount: Int {
        state.withLockUnchecked { $0.pending.count }
    }

    var cancelledCount: Int {
        state.withLockUnchecked { $0.cancelledCount }
    }

    func sleep(_ duration: Duration) async throws {
        if Task.isCancelled {
            state.withLockUnchecked { $0.cancelledCount += 1 }
            throw CancellationError()
        }

        let id = UUID()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
                enum Action {
                    case resumeCancelled
                    case parked([CheckedContinuation<Void, Never>])
                }

                let action = state.withLockUnchecked { state -> Action in
                    if state.preCancelledIDs.remove(id) != nil {
                        state.cancelledCount += 1
                        return .resumeCancelled
                    }
                    state.requestedDurations.append(duration)
                    state.pending.append(PendingSleep(id: id, duration: duration, continuation: continuation))
                    let waiters = state.sleepWaiters
                    state.sleepWaiters.removeAll()
                    return .parked(waiters)
                }

                switch action {
                case .resumeCancelled:
                    continuation.resume(throwing: CancellationError())
                case let .parked(waiters):
                    for waiter in waiters {
                        waiter.resume()
                    }
                }
            }
        } onCancel: {
            let continuation = state.withLockUnchecked { state -> CheckedContinuation<Void, any Error>? in
                if let index = state.pending.firstIndex(where: { $0.id == id }) {
                    state.cancelledCount += 1
                    return state.pending.remove(at: index).continuation
                }
                state.preCancelledIDs.insert(id)
                return nil
            }
            continuation?.resume(throwing: CancellationError())
        }
    }

    func waitForSleepCount(_ count: Int) async {
        while true {
            let reached = state.withLockUnchecked { $0.requestedDurations.count >= count }
            if reached { return }
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                let alreadyReached = state.withLockUnchecked { state -> Bool in
                    if state.requestedDurations.count >= count {
                        return true
                    }
                    state.sleepWaiters.append(continuation)
                    return false
                }
                if alreadyReached {
                    continuation.resume()
                }
            }
        }
    }

    @discardableResult
    func resumeNext() -> Duration? {
        let next = state.withLockUnchecked { state -> PendingSleep? in
            guard !state.pending.isEmpty else { return nil }
            return state.pending.removeFirst()
        }
        next?.continuation.resume()
        return next?.duration
    }

    func cancelAll() {
        let remaining = state.withLockUnchecked { state -> [PendingSleep] in
            let current = state.pending
            state.pending.removeAll()
            return current
        }
        for item in remaining {
            item.continuation.resume(throwing: CancellationError())
        }
    }
}

@MainActor
private final class DisplayMonitorTestState {
    var locked: Bool
    var remainingLockedChecks: Int = 0
    var lockCheckCount: Int = 0
    var displayChangesCount: Int = 0
    var spaceChangesCount: Int = 0
    var wakeCount: Int = 0
    var onDisplaysChangedHook: (@MainActor () async -> Void)?

    init(locked: Bool = false) {
        self.locked = locked
    }

    func checkIsLocked() -> Bool {
        lockCheckCount += 1
        if remainingLockedChecks > 0 {
            remainingLockedChecks -= 1
            return true
        }
        return locked
    }
}

final class DisplayMonitorTests: XCTestCase {
    @MainActor
    private func makeMonitor(
        displayDebounce: Duration = .milliseconds(750),
        spaceDebounce: Duration = .milliseconds(100),
        locked: Bool = false
    ) -> (
        monitor: DisplayMonitor,
        state: DisplayMonitorTestState,
        sleeper: ManualSleepController,
        defaultCenter: NotificationCenter,
        workspaceCenter: NotificationCenter,
        distributedCenter: NotificationCenter
    ) {
        let defaultCenter = NotificationCenter()
        let workspaceCenter = NotificationCenter()
        let distributedCenter = NotificationCenter()
        let state = DisplayMonitorTestState(locked: locked)
        let sleeper = ManualSleepController()

        let monitor = DisplayMonitor(
            displayDebounce: displayDebounce,
            spaceDebounce: spaceDebounce,
            defaultCenter: defaultCenter,
            workspaceCenter: workspaceCenter,
            distributedCenter: distributedCenter,
            isScreenLocked: { state.checkIsLocked() },
            sleep: { duration in try await sleeper.sleep(duration) },
            onDisplaysChanged: {
                state.displayChangesCount += 1
                await state.onDisplaysChangedHook?()
            },
            onActiveSpaceChanged: {
                state.spaceChangesCount += 1
            },
            onWake: {
                state.wakeCount += 1
            }
        )

        return (monitor, state, sleeper, defaultCenter, workspaceCenter, distributedCenter)
    }

    @MainActor
    private func drainMainActorTasks() async {
        for _ in 0..<6 {
            await Task.yield()
        }
    }

    @MainActor
    func testCoalescesRapidScreenParameterChangesWhenUnlocked() async {
        let harness = makeMonitor(locked: false)
        harness.monitor.start()
        defer {
            harness.monitor.stop()
            harness.sleeper.cancelAll()
        }

        for index in 1...5 {
            harness.defaultCenter.post(name: NSApplication.didChangeScreenParametersNotification, object: nil)
            await harness.sleeper.waitForSleepCount(index)
        }

        XCTAssertEqual(harness.sleeper.pendingCount, 1)
        XCTAssertEqual(harness.sleeper.cancelledCount, 4)
        XCTAssertEqual(harness.state.displayChangesCount, 0)

        XCTAssertEqual(harness.sleeper.resumeNext(), .milliseconds(750))
        await drainMainActorTasks()

        XCTAssertEqual(harness.state.displayChangesCount, 1)
        XCTAssertEqual(harness.state.spaceChangesCount, 0)
        XCTAssertEqual(harness.state.wakeCount, 0)
    }

    @MainActor
    func testDefersWakeReconcileWhileLockedUntilUnlockedAndDeliversWakeOnce() async {
        let harness = makeMonitor(locked: true)
        harness.monitor.start()
        defer {
            harness.monitor.stop()
            harness.sleeper.cancelAll()
        }

        harness.workspaceCenter.post(name: NSWorkspace.didWakeNotification, object: nil)
        harness.workspaceCenter.post(name: NSWorkspace.screensDidWakeNotification, object: nil)
        harness.workspaceCenter.post(name: NSWorkspace.activeSpaceDidChangeNotification, object: nil)
        await drainMainActorTasks()

        XCTAssertEqual(harness.sleeper.requestedDurations.count, 0)
        XCTAssertEqual(harness.state.displayChangesCount, 0)
        XCTAssertEqual(harness.state.spaceChangesCount, 0)
        XCTAssertEqual(harness.state.wakeCount, 0)

        harness.state.locked = false
        harness.distributedCenter.post(name: DisplayMonitor.screenIsUnlockedNotification, object: nil)
        await harness.sleeper.waitForSleepCount(1)

        XCTAssertEqual(harness.sleeper.resumeNext(), .milliseconds(750))
        await drainMainActorTasks()

        XCTAssertEqual(harness.state.displayChangesCount, 1)
        XCTAssertEqual(harness.state.wakeCount, 1)
        XCTAssertEqual(harness.state.spaceChangesCount, 0)

        // Duplicate unlock notification with nothing pending does not schedule again.
        harness.distributedCenter.post(name: DisplayMonitor.screenIsUnlockedNotification, object: nil)
        await drainMainActorTasks()
        XCTAssertEqual(harness.sleeper.requestedDurations.count, 1)
        XCTAssertEqual(harness.state.displayChangesCount, 1)
        XCTAssertEqual(harness.state.wakeCount, 1)
    }

    @MainActor
    func testMidUnlockDisplayAndWakeNotificationsDoNotCancelUnlockRecovery() async {
        let harness = makeMonitor(locked: true)
        harness.monitor.start()
        defer {
            harness.monitor.stop()
            harness.sleeper.cancelAll()
        }

        harness.workspaceCenter.post(name: NSWorkspace.didWakeNotification, object: nil)
        await drainMainActorTasks()
        XCTAssertEqual(harness.sleeper.requestedDurations.count, 0)

        // Screen unlock fires, but CGSession still reports locked while settling.
        harness.distributedCenter.post(name: DisplayMonitor.screenIsUnlockedNotification, object: nil)
        await harness.sleeper.waitForSleepCount(1)
        XCTAssertEqual(harness.sleeper.resumeNext(), .milliseconds(750))

        // First retry grace sleep begins.
        await harness.sleeper.waitForSleepCount(2)
        XCTAssertEqual(harness.sleeper.requestedDurations.last, DisplayMonitor.unlockGraceDelay)

        // Display/wake/space notifications arriving mid-unlock must NOT cancel the unlock task.
        harness.defaultCenter.post(name: NSApplication.didChangeScreenParametersNotification, object: nil)
        harness.workspaceCenter.post(name: NSWorkspace.screensDidWakeNotification, object: nil)
        harness.workspaceCenter.post(name: NSWorkspace.activeSpaceDidChangeNotification, object: nil)
        await drainMainActorTasks()

        XCTAssertEqual(harness.sleeper.cancelledCount, 0)
        XCTAssertEqual(harness.sleeper.pendingCount, 1)

        // Still locked after retry 1 -> enters retry 2.
        XCTAssertEqual(harness.sleeper.resumeNext(), DisplayMonitor.unlockGraceDelay)
        await harness.sleeper.waitForSleepCount(3)

        // Session finally settles as unlocked before retry 2 completes.
        harness.state.locked = false
        XCTAssertEqual(harness.sleeper.resumeNext(), DisplayMonitor.unlockGraceDelay)
        await drainMainActorTasks()

        XCTAssertEqual(harness.state.displayChangesCount, 1)
        XCTAssertEqual(harness.state.wakeCount, 1)
        XCTAssertEqual(harness.state.spaceChangesCount, 0)
    }

    @MainActor
    func testUnlockRecoveryExhaustsBoundedRetriesAndRequeuesForNextUnlock() async {
        let harness = makeMonitor(locked: true)
        harness.monitor.start()
        defer {
            harness.monitor.stop()
            harness.sleeper.cancelAll()
        }

        harness.workspaceCenter.post(name: NSWorkspace.didWakeNotification, object: nil)
        harness.distributedCenter.post(name: DisplayMonitor.screenIsUnlockedNotification, object: nil)

        // Initial debounce + maxUnlockRetries grace sleeps while staying locked.
        let totalExpectedSleeps = 1 + DisplayMonitor.maxUnlockRetries
        for step in 1...totalExpectedSleeps {
            await harness.sleeper.waitForSleepCount(step)
            _ = harness.sleeper.resumeNext()
        }
        await drainMainActorTasks()

        XCTAssertEqual(harness.sleeper.requestedDurations.count, totalExpectedSleeps)
        XCTAssertEqual(harness.sleeper.pendingCount, 0)
        XCTAssertEqual(harness.state.displayChangesCount, 0)
        XCTAssertEqual(harness.state.wakeCount, 0)

        // Subsequent unlock after session actually unlocks delivers both callbacks.
        harness.state.locked = false
        harness.distributedCenter.post(name: DisplayMonitor.screenIsUnlockedNotification, object: nil)
        await harness.sleeper.waitForSleepCount(totalExpectedSleeps + 1)
        _ = harness.sleeper.resumeNext()
        await drainMainActorTasks()

        XCTAssertEqual(harness.state.displayChangesCount, 1)
        XCTAssertEqual(harness.state.wakeCount, 1)
    }

    @MainActor
    func testActiveSpaceChangedFiresWhenUnlockedAndDefersWhenLocked() async {
        let harness = makeMonitor(locked: false)
        harness.monitor.start()
        defer {
            harness.monitor.stop()
            harness.sleeper.cancelAll()
        }

        harness.workspaceCenter.post(name: NSWorkspace.activeSpaceDidChangeNotification, object: nil)
        await harness.sleeper.waitForSleepCount(1)
        XCTAssertEqual(harness.sleeper.resumeNext(), .milliseconds(100))
        await drainMainActorTasks()
        XCTAssertEqual(harness.state.spaceChangesCount, 1)
        XCTAssertEqual(harness.state.displayChangesCount, 0)

        harness.state.locked = true
        harness.workspaceCenter.post(name: NSWorkspace.activeSpaceDidChangeNotification, object: nil)
        await drainMainActorTasks()
        XCTAssertEqual(harness.sleeper.requestedDurations.count, 1)
        XCTAssertEqual(harness.state.spaceChangesCount, 1)

        harness.state.locked = false
        harness.distributedCenter.post(name: DisplayMonitor.screenIsUnlockedNotification, object: nil)
        await harness.sleeper.waitForSleepCount(2)
        XCTAssertEqual(harness.sleeper.resumeNext(), .milliseconds(100))
        await drainMainActorTasks()
        XCTAssertEqual(harness.state.spaceChangesCount, 2)
        XCTAssertEqual(harness.state.displayChangesCount, 0)
    }

    @MainActor
    func testStopDuringOnDisplaysChangedPreventsOnWake() async {
        let harness = makeMonitor(locked: false)
        harness.state.onDisplaysChangedHook = {
            harness.monitor.stop()
        }
        harness.monitor.start()
        defer {
            harness.monitor.stop()
            harness.sleeper.cancelAll()
        }

        harness.workspaceCenter.post(name: NSWorkspace.didWakeNotification, object: nil)
        await harness.sleeper.waitForSleepCount(1)
        _ = harness.sleeper.resumeNext()
        await drainMainActorTasks()

        XCTAssertEqual(harness.state.displayChangesCount, 1)
        XCTAssertEqual(harness.state.wakeCount, 0)
    }

    @MainActor
    func testWillSleepAndScreensDidSleepCancelPendingTasksAndDeferUntilWake() async {
        let harness = makeMonitor(locked: false)
        harness.monitor.start()
        defer {
            harness.monitor.stop()
            harness.sleeper.cancelAll()
        }

        harness.defaultCenter.post(name: NSApplication.didChangeScreenParametersNotification, object: nil)
        harness.workspaceCenter.post(name: NSWorkspace.activeSpaceDidChangeNotification, object: nil)
        await harness.sleeper.waitForSleepCount(2)
        XCTAssertEqual(harness.sleeper.pendingCount, 2)

        harness.workspaceCenter.post(name: NSWorkspace.willSleepNotification, object: nil)
        await drainMainActorTasks()

        XCTAssertEqual(harness.sleeper.pendingCount, 0)
        XCTAssertEqual(harness.sleeper.cancelledCount, 2)
        XCTAssertEqual(harness.state.displayChangesCount, 0)
        XCTAssertEqual(harness.state.spaceChangesCount, 0)

        // Notifications arriving during sleep do not schedule work until wake.
        harness.defaultCenter.post(name: NSApplication.didChangeScreenParametersNotification, object: nil)
        harness.workspaceCenter.post(name: NSWorkspace.activeSpaceDidChangeNotification, object: nil)
        await drainMainActorTasks()
        XCTAssertEqual(harness.sleeper.requestedDurations.count, 2)

        // Wake resumes normal operation and reconciles displays + wake hook.
        harness.workspaceCenter.post(name: NSWorkspace.didWakeNotification, object: nil)
        await harness.sleeper.waitForSleepCount(3)
        _ = harness.sleeper.resumeNext()
        await drainMainActorTasks()

        XCTAssertEqual(harness.state.displayChangesCount, 1)
        XCTAssertEqual(harness.state.wakeCount, 1)

        // screensDidSleep also cancels pending tasks and defers until screensDidWake.
        harness.defaultCenter.post(name: NSApplication.didChangeScreenParametersNotification, object: nil)
        await harness.sleeper.waitForSleepCount(4)
        harness.workspaceCenter.post(name: NSWorkspace.screensDidSleepNotification, object: nil)
        await drainMainActorTasks()
        XCTAssertEqual(harness.sleeper.pendingCount, 0)
        XCTAssertEqual(harness.state.displayChangesCount, 1)

        harness.workspaceCenter.post(name: NSWorkspace.screensDidWakeNotification, object: nil)
        await harness.sleeper.waitForSleepCount(5)
        _ = harness.sleeper.resumeNext()
        await drainMainActorTasks()
        XCTAssertEqual(harness.state.displayChangesCount, 2)
        XCTAssertEqual(harness.state.wakeCount, 2)
    }

    @MainActor
    func testStartIsIdempotentAndStopPreventsPostStopRearming() async {
        let harness = makeMonitor(locked: false)
        harness.monitor.start()
        harness.monitor.start()
        defer {
            harness.monitor.stop()
            harness.sleeper.cancelAll()
        }

        harness.defaultCenter.post(name: NSApplication.didChangeScreenParametersNotification, object: nil)
        await harness.sleeper.waitForSleepCount(1)
        await drainMainActorTasks()
        XCTAssertEqual(harness.sleeper.requestedDurations.count, 1)

        harness.monitor.stop()
        await drainMainActorTasks()
        XCTAssertEqual(harness.sleeper.pendingCount, 0)
        XCTAssertEqual(harness.sleeper.cancelledCount, 1)

        harness.defaultCenter.post(name: NSApplication.didChangeScreenParametersNotification, object: nil)
        harness.workspaceCenter.post(name: NSWorkspace.didWakeNotification, object: nil)
        harness.workspaceCenter.post(name: NSWorkspace.screensDidWakeNotification, object: nil)
        harness.workspaceCenter.post(name: NSWorkspace.sessionDidBecomeActiveNotification, object: nil)
        harness.workspaceCenter.post(name: NSWorkspace.activeSpaceDidChangeNotification, object: nil)
        harness.distributedCenter.post(name: DisplayMonitor.screenIsUnlockedNotification, object: nil)
        await drainMainActorTasks()

        XCTAssertEqual(harness.sleeper.requestedDurations.count, 1)
        XCTAssertEqual(harness.state.displayChangesCount, 0)
        XCTAssertEqual(harness.state.spaceChangesCount, 0)
        XCTAssertEqual(harness.state.wakeCount, 0)
    }

    @MainActor
    func testSessionDidBecomeActiveTriggersDisplayReconcileWithoutWake() async {
        let harness = makeMonitor(locked: false)
        harness.monitor.start()
        defer {
            harness.monitor.stop()
            harness.sleeper.cancelAll()
        }

        harness.workspaceCenter.post(name: NSWorkspace.sessionDidBecomeActiveNotification, object: nil)
        await harness.sleeper.waitForSleepCount(1)
        _ = harness.sleeper.resumeNext()
        await drainMainActorTasks()

        XCTAssertEqual(harness.state.displayChangesCount, 1)
        XCTAssertEqual(harness.state.wakeCount, 0)
        XCTAssertEqual(harness.state.spaceChangesCount, 0)
    }

    func testIsSessionLockedOrInactiveHonorsLockFlagAndOnConsoleKey() {
        XCTAssertTrue(DisplayMonitor.isSessionLockedOrInactive(["CGSSessionScreenIsLocked": true]))
        XCTAssertTrue(
            DisplayMonitor.isSessionLockedOrInactive([
                "CGSSessionScreenIsLocked": false,
                kCGSessionOnConsoleKey: false,
            ])
        )
        XCTAssertFalse(
            DisplayMonitor.isSessionLockedOrInactive([
                "CGSSessionScreenIsLocked": false,
                kCGSessionOnConsoleKey: true,
            ])
        )
        XCTAssertFalse(DisplayMonitor.isSessionLockedOrInactive([:]))
    }
}
