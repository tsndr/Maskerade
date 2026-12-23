import Foundation
import XCTest
@testable import Maskerade

final class FallbackShuffleSchedulerTests: XCTestCase {
    @MainActor
    func testSequentialTimerAdvancesAndWrapsAround() async throws {
        var currentDate = Date(timeIntervalSince1970: 1_000)
        let img1 = URL(fileURLWithPath: "/tmp/img1.png")
        let img2 = URL(fileURLWithPath: "/tmp/img2.png")
        let img3 = URL(fileURLWithPath: "/tmp/img3.png")

        var sleepContinuations: [CheckedContinuation<Void, Error>] = []
        var recordedSleeps: [TimeInterval] = []
        var advances: [[String: URL]] = []

        let scheduler = FallbackShuffleScheduler(
            now: { currentDate },
            sleep: { seconds in
                recordedSleeps.append(seconds)
                try await withCheckedThrowingContinuation { continuation in
                    sleepContinuations.append(continuation)
                }
            },
            onAdvance: { updates in
                advances.append(updates)
            }
        )
        defer {
            scheduler.stop()
            for continuation in sleepContinuations {
                continuation.resume(throwing: CancellationError())
            }
            sleepContinuations.removeAll()
        }

        let settings = ShuffleSettings(interval: .every5Minutes, order: .sequential)
        scheduler.configure(
            assignments: ["DISP-A": .shuffle(urls: [img1, img2, img3], settings: settings)],
            active: true
        )

        XCTAssertEqual(scheduler.currentURL(for: "DISP-A"), img1)
        for _ in 0..<20 where sleepContinuations.isEmpty {
            try await Task.sleep(for: .milliseconds(5))
        }
        XCTAssertEqual(recordedSleeps.count, 1)
        XCTAssertEqual(recordedSleeps[0], 300, accuracy: 0.1)

        // Advance 3 times: img1 -> img2 -> img3 -> img1
        for expected in [img2, img3, img1] {
            for _ in 0..<20 where sleepContinuations.isEmpty {
                try await Task.sleep(for: .milliseconds(5))
            }
            XCTAssertFalse(sleepContinuations.isEmpty)
            currentDate = currentDate.addingTimeInterval(300)
            let cont = sleepContinuations.removeFirst()
            cont.resume()
            for _ in 0..<20 where scheduler.currentURL(for: "DISP-A") != expected {
                try await Task.sleep(for: .milliseconds(5))
            }
            XCTAssertEqual(advances.last, ["DISP-A": expected])
            XCTAssertEqual(scheduler.currentURL(for: "DISP-A"), expected)
        }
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
