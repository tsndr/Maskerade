import Foundation
import XCTest
@testable import Maskerade

final class FallbackShuffleSchedulerTests: XCTestCase {
    @MainActor
    private final class FakeSleepDriver {
        struct PendingSleep {
            let id: UUID
            let duration: TimeInterval
            let continuation: CheckedContinuation<Void, Error>
        }

        private(set) var recordedSleeps: [TimeInterval] = []
        private(set) var cancelledCount: Int = 0
        private var pending: [PendingSleep] = []
        private var sleepArrivedWaiters: [CheckedContinuation<Void, Never>] = []
        private var cancelWaiters: [CheckedContinuation<Void, Never>] = []

        func sleep(_ seconds: TimeInterval) async throws {
            recordedSleeps.append(seconds)
            let id = UUID()
            try await withTaskCancellationHandler {
                try await self.suspendSleep(id: id, duration: seconds)
            } onCancel: {
                Task { @MainActor [weak self] in
                    self?.cancelPending(id: id)
                }
            }
        }

        private func suspendSleep(id: UUID, duration: TimeInterval) async throws {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                if Task.isCancelled {
                    self.recordCancellation()
                    continuation.resume(throwing: CancellationError())
                    return
                }
                let entry = PendingSleep(id: id, duration: duration, continuation: continuation)
                self.pending.append(entry)
                let waiters = self.sleepArrivedWaiters
                self.sleepArrivedWaiters.removeAll()
                for waiter in waiters {
                    waiter.resume()
                }
            }
        }

        func waitForNextSleep() async {
            while pending.isEmpty {
                await withCheckedContinuation { continuation in
                    sleepArrivedWaiters.append(continuation)
                }
            }
        }

        func waitForSleepCount(_ count: Int) async {
            while recordedSleeps.count < count || pending.isEmpty {
                await withCheckedContinuation { continuation in
                    sleepArrivedWaiters.append(continuation)
                }
            }
        }

        func waitForCancellationCount(_ count: Int) async {
            while cancelledCount < count {
                await withCheckedContinuation { continuation in
                    cancelWaiters.append(continuation)
                }
            }
        }

        func resumeLatest() {
            precondition(!pending.isEmpty, "No pending sleep to resume")
            let latest = pending.removeLast()
            latest.continuation.resume()
        }

        func cancelPending(id: UUID) {
            guard let index = pending.firstIndex(where: { $0.id == id }) else { return }
            let item = pending.remove(at: index)
            recordCancellation()
            item.continuation.resume(throwing: CancellationError())
        }

        func cancelAllPending() {
            let current = pending
            pending.removeAll()
            for item in current {
                recordCancellation()
                item.continuation.resume(throwing: CancellationError())
            }
        }

        private func recordCancellation() {
            cancelledCount += 1
            let waiters = cancelWaiters
            cancelWaiters.removeAll()
            for waiter in waiters {
                waiter.resume()
            }
        }
    }

    @MainActor
    func testSequentialTimerAdvancesAndWrapsAround() async throws {
        var currentDate = Date(timeIntervalSince1970: 1_000)
        let img1 = URL(fileURLWithPath: "/tmp/img1.png")
        let img2 = URL(fileURLWithPath: "/tmp/img2.png")
        let img3 = URL(fileURLWithPath: "/tmp/img3.png")

        let driver = FakeSleepDriver()
        var advances: [[String: URL]] = []
        var advanceWaiter: CheckedContinuation<Void, Never>?

        let scheduler = FallbackShuffleScheduler(
            now: { currentDate },
            sleep: { try await driver.sleep($0) },
            onAdvance: { updates in
                advances.append(updates)
                advanceWaiter?.resume()
                advanceWaiter = nil
            }
        )
        defer {
            scheduler.stop()
            driver.cancelAllPending()
        }

        let settings = ShuffleSettings(interval: .every5Minutes, order: .sequential)
        scheduler.configure(
            assignments: ["DISP-A": .shuffle(urls: [img1, img2, img3], settings: settings)],
            active: true
        )

        XCTAssertEqual(scheduler.currentURL(for: "DISP-A"), img1)
        await driver.waitForNextSleep()
        XCTAssertEqual(driver.recordedSleeps.count, 1)
        XCTAssertEqual(driver.recordedSleeps[0], 300, accuracy: 0.1)

        // Advance 3 times: img1 -> img2 -> img3 -> img1
        for expected in [img2, img3, img1] {
            await driver.waitForNextSleep()
            currentDate = currentDate.addingTimeInterval(300)
            let expectedCount = advances.count + 1
            driver.resumeLatest()
            while advances.count < expectedCount {
                await withCheckedContinuation { advanceWaiter = $0 }
            }
            XCTAssertEqual(advances.last, ["DISP-A": expected])
            XCTAssertEqual(scheduler.currentURL(for: "DISP-A"), expected)
        }
    }

    @MainActor
    func testMultiDisplayStaggeredSchedules() async throws {
        var currentDate = Date(timeIntervalSince1970: 10_000)
        let a1 = URL(fileURLWithPath: "/tmp/a1.png")
        let a2 = URL(fileURLWithPath: "/tmp/a2.png")
        let b1 = URL(fileURLWithPath: "/tmp/b1.png")
        let b2 = URL(fileURLWithPath: "/tmp/b2.png")

        let driver = FakeSleepDriver()
        var advances: [[String: URL]] = []
        var advanceWaiter: CheckedContinuation<Void, Never>?

        let scheduler = FallbackShuffleScheduler(
            now: { currentDate },
            sleep: { try await driver.sleep($0) },
            onAdvance: { updates in
                advances.append(updates)
                advanceWaiter?.resume()
                advanceWaiter = nil
            }
        )
        defer {
            scheduler.stop()
            driver.cancelAllPending()
        }

        scheduler.configure(
            assignments: [
                "DISP-A": .shuffle(urls: [a1, a2], settings: ShuffleSettings(interval: .every5Minutes, order: .sequential)),
                "DISP-B": .shuffle(urls: [b1, b2], settings: ShuffleSettings(interval: .every15Minutes, order: .sequential)),
            ],
            active: true
        )

        // At +300s: only DISP-A fires.
        await driver.waitForNextSleep()
        XCTAssertEqual(driver.recordedSleeps.last ?? 0, 300, accuracy: 0.1)
        currentDate = currentDate.addingTimeInterval(300)
        driver.resumeLatest()
        while advances.count < 1 {
            await withCheckedContinuation { advanceWaiter = $0 }
        }
        XCTAssertEqual(advances[0], ["DISP-A": a2])
        XCTAssertEqual(scheduler.currentURL(for: "DISP-B"), b1)

        // At +600s: only DISP-A fires again (wrapping back to a1).
        await driver.waitForNextSleep()
        XCTAssertEqual(driver.recordedSleeps.last ?? 0, 300, accuracy: 0.1)
        currentDate = currentDate.addingTimeInterval(300)
        driver.resumeLatest()
        while advances.count < 2 {
            await withCheckedContinuation { advanceWaiter = $0 }
        }
        XCTAssertEqual(advances[1], ["DISP-A": a1])
        XCTAssertEqual(scheduler.currentURL(for: "DISP-B"), b1)

        // At +900s: both DISP-A and DISP-B fire together.
        await driver.waitForNextSleep()
        XCTAssertEqual(driver.recordedSleeps.last ?? 0, 300, accuracy: 0.1)
        currentDate = currentDate.addingTimeInterval(300)
        driver.resumeLatest()
        while advances.count < 3 {
            await withCheckedContinuation { advanceWaiter = $0 }
        }
        XCTAssertEqual(advances[2], ["DISP-A": a2, "DISP-B": b2])
    }

    @MainActor
    func testHandleWakeFiresOverdueDurationTimers() async {
        var currentDate = Date(timeIntervalSince1970: 5_000)
        let img1 = URL(fileURLWithPath: "/tmp/w1.png")
        let img2 = URL(fileURLWithPath: "/tmp/w2.png")

        let driver = FakeSleepDriver()
        var advances: [[String: URL]] = []

        let scheduler = FallbackShuffleScheduler(
            now: { currentDate },
            sleep: { try await driver.sleep($0) },
            onAdvance: { advances.append($0) }
        )
        defer {
            scheduler.stop()
            driver.cancelAllPending()
        }

        scheduler.configure(
            assignments: [
                "DISP-DUR": .shuffle(urls: [img1, img2], settings: ShuffleSettings(interval: .every5Minutes, order: .sequential)),
            ],
            active: true
        )
        await driver.waitForNextSleep()

        // Sleep past the 300s deadline, then wake up.
        currentDate = currentDate.addingTimeInterval(450)
        scheduler.handleWake()

        XCTAssertEqual(advances, [["DISP-DUR": img2]])
        XCTAssertEqual(scheduler.currentURL(for: "DISP-DUR"), img2)
    }

    @MainActor
    func testInitialRandomAlignsFirstURLAndMutationPreservesCurrentAtIndex0() {
        let currentDate = Date(timeIntervalSince1970: 3_000)
        let a = URL(fileURLWithPath: "/tmp/a.png")
        let b = URL(fileURLWithPath: "/tmp/b.png")
        let c = URL(fileURLWithPath: "/tmp/c.png")
        let d = URL(fileURLWithPath: "/tmp/d.png")

        var shuffleAvoidCalls: [URL?] = []
        var advances: [[String: URL]] = []
        let scheduler = FallbackShuffleScheduler(
            now: { currentDate },
            sleep: { _ in try await Task.sleep(for: .seconds(3600)) },
            shuffleURLs: { urls, avoidFirst in
                shuffleAvoidCalls.append(avoidFirst)
                // Reverse deterministically so without alignment, queue[0] would NOT be urls.first.
                var reversed = Array(urls.reversed())
                if let avoidFirst, reversed.first == avoidFirst, reversed.count > 1 {
                    reversed.swapAt(0, 1)
                }
                return reversed
            },
            onAdvance: { advances.append($0) }
        )
        defer { scheduler.stop() }

        let settings = ShuffleSettings(interval: .onWake, order: .random)
        scheduler.configure(assignments: ["DISP-A": .shuffle(urls: [a, b, c], settings: settings)], active: true)

        // Initial .random aligns queue[0] to urls.first (a) to match WallpaperApplier's first image.
        XCTAssertEqual(scheduler.currentURL(for: "DISP-A"), a)

        // Advance once -> moves to second item in queue (b).
        scheduler.handleWake()
        let preserved = scheduler.currentURL(for: "DISP-A")
        XCTAssertNotEqual(preserved, a)

        // Mutate playlist by adding d: preserved currentURL stays current and moves to index 0,
        // so the next 3 advances visit all 3 other URLs without skipping any item in the cycle.
        scheduler.configure(assignments: ["DISP-A": .shuffle(urls: [a, b, c, d], settings: settings)], active: true)
        XCTAssertEqual(scheduler.currentURL(for: "DISP-A"), preserved)

        var visited: [URL] = [preserved!]
        for _ in 0..<3 {
            scheduler.handleWake()
            visited.append(scheduler.currentURL(for: "DISP-A")!)
        }
        XCTAssertEqual(Set(visited), Set([a, b, c, d]))

        // One more wake wraps around and invokes shuffleURLs with avoidingFirst == previousURL.
        let lastBeforeWrap = visited.last
        scheduler.handleWake()
        XCTAssertEqual(shuffleAvoidCalls.last ?? nil, lastBeforeWrap)
        XCTAssertNotEqual(scheduler.currentURL(for: "DISP-A"), lastBeforeWrap)
    }

    @MainActor
    func testConfigureDeduplicatesURLsBeforeEnablingSchedule() {
        let a = URL(fileURLWithPath: "/tmp/dup_a.png")
        let b = URL(fileURLWithPath: "/tmp/dup_b.png")
        let c = URL(fileURLWithPath: "/tmp/dup_c.png")

        let scheduler = FallbackShuffleScheduler(
            now: { Date(timeIntervalSince1970: 1_000) },
            sleep: { _ in try await Task.sleep(for: .seconds(3600)) },
            onAdvance: { _ in }
        )
        defer { scheduler.stop() }

        let settings = ShuffleSettings(interval: .onWake, order: .sequential)

        // Duplicates collapsing to 1 unique URL must not schedule a shuffle.
        scheduler.configure(assignments: ["DISP-SINGLE": .shuffle(urls: [a, a, a], settings: settings)], active: true)
        XCTAssertTrue(scheduler.activeDisplayUUIDs.isEmpty)

        // Duplicates among multiple unique URLs are stripped cleanly.
        scheduler.configure(assignments: ["DISP-MULTI": .shuffle(urls: [a, b, a, c, b], settings: settings)], active: true)
        XCTAssertEqual(scheduler.currentURL(for: "DISP-MULTI"), a)
        scheduler.handleWake()
        XCTAssertEqual(scheduler.currentURL(for: "DISP-MULTI"), b)
        scheduler.handleWake()
        XCTAssertEqual(scheduler.currentURL(for: "DISP-MULTI"), c)
        scheduler.handleWake()
        XCTAssertEqual(scheduler.currentURL(for: "DISP-MULTI"), a)
    }

    @MainActor
    func testDeallocationStopsTimerWithoutRetainCycle() async {
        let driver = FakeSleepDriver()
        let img1 = URL(fileURLWithPath: "/tmp/deinit1.png")
        let img2 = URL(fileURLWithPath: "/tmp/deinit2.png")

        weak var weakScheduler: FallbackShuffleScheduler?
        do {
            let scheduler = FallbackShuffleScheduler(
                now: { Date(timeIntervalSince1970: 1_000) },
                sleep: { try await driver.sleep($0) },
                onAdvance: { _ in }
            )
            weakScheduler = scheduler
            scheduler.configure(
                assignments: [
                    "DISP-A": .shuffle(urls: [img1, img2], settings: ShuffleSettings(interval: .everyHour, order: .sequential)),
                ],
                active: true
            )
            await driver.waitForNextSleep()
        }

        // Scheduler must deallocate immediately even while its timer task is suspended in sleep.
        XCTAssertNil(weakScheduler)

        await driver.waitForCancellationCount(1)
        XCTAssertGreaterThanOrEqual(driver.cancelledCount, 1)
    }

    @MainActor
    func testClockChangeReschedulesAndScreenLockDefersAdvance() async {
        @MainActor
        final class LockBox {
            var isLocked = true
        }
        var currentDate = Date(timeIntervalSince1970: 1_000)
        let lockBox = LockBox()
        let img1 = URL(fileURLWithPath: "/tmp/lock1.png")
        let img2 = URL(fileURLWithPath: "/tmp/lock2.png")
        let center = NotificationCenter()
        let driver = FakeSleepDriver()
        var advances: [[String: URL]] = []

        let scheduler = FallbackShuffleScheduler(
            now: { currentDate },
            sleep: { try await driver.sleep($0) },
            notificationCenter: center,
            isScreenLocked: { lockBox.isLocked },
            onAdvance: { advances.append($0) }
        )
        defer {
            scheduler.stop()
            driver.cancelAllPending()
        }

        scheduler.configure(
            assignments: [
                "DISP-A": .shuffle(urls: [img1, img2], settings: ShuffleSettings(interval: .every5Minutes, order: .sequential)),
            ],
            active: true
        )
        await driver.waitForNextSleep()
        XCTAssertEqual(driver.recordedSleeps.last ?? 0, 300, accuracy: 0.1)

        // System clock jumps forward by 200s: observer triggers reschedule for remaining 100s.
        currentDate = currentDate.addingTimeInterval(200)
        let afterClockChangeCount = driver.recordedSleeps.count + 1
        center.post(name: .NSSystemClockDidChange, object: nil)
        await driver.waitForSleepCount(afterClockChangeCount)
        XCTAssertEqual(driver.recordedSleeps.last ?? 0, 100, accuracy: 0.1)

        // Timer fires while screen is locked -> must NOT advance, reschedules retry delay instead.
        currentDate = currentDate.addingTimeInterval(100)
        let afterLockedFireCount = driver.recordedSleeps.count + 1
        driver.resumeLatest()
        await driver.waitForSleepCount(afterLockedFireCount)
        XCTAssertTrue(advances.isEmpty)
        XCTAssertEqual(scheduler.currentURL(for: "DISP-A"), img1)
        XCTAssertEqual(driver.recordedSleeps.last ?? 0, 30, accuracy: 0.1)

        // Unlocking and calling handleWake immediately advances the overdue timer.
        lockBox.isLocked = false
        scheduler.handleWake()
        XCTAssertEqual(advances, [["DISP-A": img2]])
        XCTAssertEqual(scheduler.currentURL(for: "DISP-A"), img2)
    }

    @MainActor
    func testRandomShuffleAvoidsRepeatingBoundaryImage() {
        let img1 = URL(fileURLWithPath: "/tmp/r1.png")
        let img2 = URL(fileURLWithPath: "/tmp/r2.png")
        let img3 = URL(fileURLWithPath: "/tmp/r3.png")

        for _ in 0..<25 {
            let shuffled = FallbackShuffleScheduler.defaultShuffle([img1, img2, img3], avoidingFirst: img1)
            XCTAssertEqual(Set(shuffled), Set([img1, img2, img3]))
            XCTAssertNotEqual(shuffled.first, img1)
        }
    }

    @MainActor
    func testOnWakeAndOnLoginTriggersOnlyAdvanceMatchingDisplays() {
        let currentDate = Date(timeIntervalSince1970: 2_000)
        let a1 = URL(fileURLWithPath: "/tmp/a1.png")
        let a2 = URL(fileURLWithPath: "/tmp/a2.png")
        let b1 = URL(fileURLWithPath: "/tmp/b1.png")
        let b2 = URL(fileURLWithPath: "/tmp/b2.png")

        var advances: [[String: URL]] = []
        let scheduler = FallbackShuffleScheduler(
            now: { currentDate },
            sleep: { _ in try await Task.sleep(for: .seconds(3600)) },
            onAdvance: { updates in
                advances.append(updates)
            }
        )
        defer { scheduler.stop() }

        let assignments: [String: DisplayWallpaperAssignment] = [
            "DISP-WAKE": .shuffle(urls: [a1, a2], settings: ShuffleSettings(interval: .onWake, order: .sequential)),
            "DISP-LOGIN": .shuffle(urls: [b1, b2], settings: ShuffleSettings(interval: .onLogin, order: .sequential)),
        ]
        scheduler.configure(assignments: assignments, active: true)

        scheduler.handleWake()
        XCTAssertEqual(advances.count, 1)
        XCTAssertEqual(advances[0], ["DISP-WAKE": a2])
        XCTAssertEqual(scheduler.currentURL(for: "DISP-WAKE"), a2)
        XCTAssertEqual(scheduler.currentURL(for: "DISP-LOGIN"), b1)

        scheduler.handleLogin()
        XCTAssertEqual(advances.count, 2)
        XCTAssertEqual(advances[1], ["DISP-LOGIN": b2])
        XCTAssertEqual(scheduler.currentURL(for: "DISP-LOGIN"), b2)

        let resolved = scheduler.resolvedActiveAssignments(from: assignments)
        XCTAssertEqual(resolved, ["DISP-WAKE": a2, "DISP-LOGIN": b2])

        // Disabling clears active state.
        scheduler.configure(assignments: assignments, active: false)
        XCTAssertTrue(scheduler.activeDisplayUUIDs.isEmpty)
        XCTAssertNil(scheduler.currentURL(for: "DISP-WAKE"))
    }
}
