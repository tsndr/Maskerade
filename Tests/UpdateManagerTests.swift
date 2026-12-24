import AppKit
import Foundation
import os
import XCTest
@testable import Maskerade

private struct MockUpdateError: LocalizedError, Sendable {
    let message: String
    var errorDescription: String? { message }
}

private final class MockClock: @unchecked Sendable {
    private let lock: OSAllocatedUnfairLock<Date>

    init(_ initial: Date = Date(timeIntervalSince1970: 1_760_000_000)) {
        self.lock = OSAllocatedUnfairLock(initialState: initial)
    }

    var now: Date {
        lock.withLock { $0 }
    }

    func advance(by seconds: TimeInterval) {
        lock.withLock { $0 = $0.addingTimeInterval(seconds) }
    }
}

private final class MockUpdateFetcher: UpdateFetching, Sendable {
    private struct State: Sendable {
        var fetchCount = 0
        var downloadCount = 0
        var result: Result<UpdateManifest, Error>
        var downloadResults: [Result<URL, Error>]
        var fetchDelay: Duration?
        var downloadDelays: [Duration?]
    }

    private let state: OSAllocatedUnfairLock<State>

    init(
        manifest: UpdateManifest,
        downloadURL: URL = FileManager.default.temporaryDirectory.appendingPathComponent("mock.dmg")
    ) {
        self.state = OSAllocatedUnfairLock(
            initialState: State(
                result: .success(manifest),
                downloadResults: [.success(downloadURL)],
                downloadDelays: []
            )
        )
    }

    var fetchCount: Int {
        state.withLock { $0.fetchCount }
    }

    var downloadCount: Int {
        state.withLock { $0.downloadCount }
    }

    func setResult(_ result: Result<UpdateManifest, Error>) {
        state.withLock { $0.result = result }
    }

    func setDownloadResult(_ result: Result<URL, Error>) {
        state.withLock { $0.downloadResults = [result] }
    }

    func setDownloadSequence(results: [Result<URL, Error>], delays: [Duration?]) {
        state.withLock {
            $0.downloadResults = results
            $0.downloadDelays = delays
        }
    }

    func setDelays(fetch: Duration? = nil, download: Duration? = nil) {
        state.withLock {
            $0.fetchDelay = fetch
            $0.downloadDelays = download.map { [$0] } ?? []
        }
    }

    func fetchManifest() async throws -> UpdateManifest {
        let (result, delay) = state.withLock { state -> (Result<UpdateManifest, Error>, Duration?) in
            state.fetchCount += 1
            return (state.result, state.fetchDelay)
        }
        if let delay {
            try await Task.sleep(for: delay)
        }
        return try result.get()
    }

    func downloadDMG(
        from url: URL,
        onProgress: @Sendable @escaping (Double?) -> Void
    ) async throws -> URL {
        let (result, delay) = state.withLock { state -> (Result<URL, Error>, Duration?) in
            let idx = state.downloadCount
            state.downloadCount += 1
            let res = idx < state.downloadResults.count ? state.downloadResults[idx] : state.downloadResults.last!
            let del = idx < state.downloadDelays.count ? state.downloadDelays[idx] : state.downloadDelays.last ?? nil
            return (res, del)
        }
        onProgress(0.5)
        if let delay {
            try await Task.sleep(for: delay)
        }
        onProgress(1.0)
        return try result.get()
    }
}

private final class MockUpdateVerifier: UpdateVerifying, Sendable {
    private struct State: Sendable {
        var identity: UpdateIdentity?
        var identityCheckCount = 0
    }

    private let state: OSAllocatedUnfairLock<State>

    init(identity: UpdateIdentity? = UpdateIdentity(bundleIdentifier: "dev.tsndr.maskerade", teamIdentifier: "AB12CD34EF")) {
        self.state = OSAllocatedUnfairLock(initialState: State(identity: identity))
    }

    var identityCheckCount: Int {
        state.withLock { $0.identityCheckCount }
    }

    func currentAppIdentity() -> UpdateIdentity? {
        state.withLock { state in
            state.identityCheckCount += 1
            return state.identity
        }
    }

    func verifySHA256(fileURL: URL, expectedHex: String) throws {}

    func verifyDMGSignature(at dmgURL: URL, expectedIdentity: UpdateIdentity) throws {}

    func verifyAppBundle(
        at appURL: URL,
        expectedVersion: SemanticVersion,
        expectedBuild: Int,
        current: AppVersionInfo,
        expectedIdentity: UpdateIdentity
    ) throws {}
}

private final class MockUpdateInstaller: UpdateInstalling, Sendable {
    private struct State: Sendable {
        var installability: UpdateInstallability
        var pruneCount = 0
        var stageCount = 0
        var launchCount = 0
        var stageError: Error?
    }

    private let state: OSAllocatedUnfairLock<State>
    private let stagingDir: URL

    init(
        installability: UpdateInstallability = .installable(appURL: URL(fileURLWithPath: "/Applications/Maskerade.app")),
        stagingDir: URL = FileManager.default.temporaryDirectory.appendingPathComponent("mock-stage")
    ) {
        self.state = OSAllocatedUnfairLock(initialState: State(installability: installability))
        self.stagingDir = stagingDir
    }

    var pruneCount: Int { state.withLock { $0.pruneCount } }
    var stageCount: Int { state.withLock { $0.stageCount } }
    var launchCount: Int { state.withLock { $0.launchCount } }

    func setInstallability(_ value: UpdateInstallability) {
        state.withLock { $0.installability = value }
    }

    func setStageError(_ error: Error?) {
        state.withLock { $0.stageError = error }
    }

    func checkInstallability() -> UpdateInstallability {
        state.withLock { $0.installability }
    }

    func pruneStaleStagingDirectories() async {
        state.withLock { $0.pruneCount += 1 }
    }

    func stageAndVerifyUpdate(
        dmgURL: URL,
        manifest: UpdateManifest,
        current: AppVersionInfo,
        expectedIdentity: UpdateIdentity
    ) async throws -> StagedUpdate {
        let error = state.withLock { state -> Error? in
            state.stageCount += 1
            return state.stageError
        }
        if let error {
            throw error
        }
        return StagedUpdate(
            stagingDirectory: stagingDir,
            stagedAppURL: stagingDir.appendingPathComponent("Maskerade.app"),
            targetAppURL: URL(fileURLWithPath: "/Applications/Maskerade.app")
        )
    }

    func launchReplacementAndTerminate(
        stagedUpdate: StagedUpdate,
        terminateApp: @MainActor @escaping () -> Void
    ) async throws {
        state.withLock { $0.launchCount += 1 }
        await terminateApp()
    }
}

@MainActor
final class UpdateManagerTests: XCTestCase {
    private var defaultsSuite: String!
    private var defaults: UserDefaults!

    override func setUp() async throws {
        defaultsSuite = "dev.tsndr.maskerade.update-manager-tests.\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: defaultsSuite)!
        defaults.removePersistentDomain(forName: defaultsSuite)
    }

    override func tearDown() async throws {
        defaults.removePersistentDomain(forName: defaultsSuite)
    }

    func testChecksOnStartThenThrottlesInvokedChecksToOneHour() async throws {
        let manifest = makeManifest(version: "1.2.0", build: 20)
        let fetcher = MockUpdateFetcher(manifest: manifest)
        let installer = MockUpdateInstaller()
        let clock = MockClock()
        let center = NotificationCenter()

        let manager = UpdateManager(
            fetcher: fetcher,
            verifier: MockUpdateVerifier(),
            installer: installer,
            currentVersionProvider: { AppVersionInfo(version: SemanticVersion(major: 1, minor: 0, patch: 0), build: 10) },
            autoUpdateEnabledProvider: { true },
            isManagedByHomebrewProvider: { false },
            osVersionProvider: { OperatingSystemVersion(majorVersion: 26, minorVersion: 0, patchVersion: 0) },
            now: { clock.now },
            userDefaults: defaults,
            workspaceCenter: center,
            sleep: { _ in try await Task.sleep(for: .seconds(3600)) }
        )
        defer { manager.stop() }

        manager.start()
        try await waitUntil { fetcher.fetchCount == 1 && manager.state == .available(manifest) }
        XCTAssertEqual(installer.pruneCount, 1)

        // Opening popover 30 minutes later must not re-check.
        clock.advance(by: 30 * 60)
        manager.checkIfInvokedIntervalElapsed()
        try await Task.sleep(for: .milliseconds(50))
        XCTAssertEqual(fetcher.fetchCount, 1)

        // Opening popover after 1 hour total triggers another check.
        clock.advance(by: 30 * 60)
        manager.checkIfInvokedIntervalElapsed()
        try await waitUntil { fetcher.fetchCount == 2 }
    }

    func testWakeNotificationChecksOnlyAfterDailyInterval() async throws {
        let manifest = makeManifest(version: "1.2.0", build: 20)
        let fetcher = MockUpdateFetcher(manifest: manifest)
        let clock = MockClock()
        let center = NotificationCenter()

        let manager = UpdateManager(
            fetcher: fetcher,
            verifier: MockUpdateVerifier(),
            installer: MockUpdateInstaller(),
            currentVersionProvider: { AppVersionInfo(version: SemanticVersion(major: 1, minor: 0, patch: 0), build: 10) },
            autoUpdateEnabledProvider: { true },
            isManagedByHomebrewProvider: { false },
            osVersionProvider: { OperatingSystemVersion(majorVersion: 26, minorVersion: 0, patchVersion: 0) },
            now: { clock.now },
            userDefaults: defaults,
            workspaceCenter: center,
            sleep: { _ in try await Task.sleep(for: .seconds(3600)) }
        )
        defer { manager.stop() }

        manager.start()
        try await waitUntil { fetcher.fetchCount == 1 }

        // Wake after 12 hours does not trigger daily background check.
        clock.advance(by: 12 * 60 * 60)
        center.post(name: NSWorkspace.didWakeNotification, object: nil)
        try await Task.sleep(for: .milliseconds(50))
        XCTAssertEqual(fetcher.fetchCount, 1)

        // Wake after 24+ hours triggers daily background check.
        clock.advance(by: 12 * 60 * 60)
        center.post(name: NSWorkspace.didWakeNotification, object: nil)
        try await waitUntil { fetcher.fetchCount == 2 }
    }

    func testDailyCheckLoopRunsDeterministicallyAndDoesNotSpin() async throws {
        let manifest = makeManifest(version: "1.2.0", build: 20)
        let fetcher = MockUpdateFetcher(manifest: manifest)
        let clock = MockClock()
        let sleepDurations = OSAllocatedUnfairLock(initialState: [Int64]())

        let manager = UpdateManager(
            fetcher: fetcher,
            verifier: MockUpdateVerifier(),
            installer: MockUpdateInstaller(),
            currentVersionProvider: { AppVersionInfo(version: SemanticVersion(major: 1, minor: 0, patch: 0), build: 10) },
            autoUpdateEnabledProvider: { true },
            isManagedByHomebrewProvider: { false },
            osVersionProvider: { OperatingSystemVersion(majorVersion: 26, minorVersion: 0, patchVersion: 0) },
            now: { clock.now },
            userDefaults: defaults,
            sleep: { duration in
                let seconds = duration.components.seconds
                let count = sleepDurations.withLock { list -> Int in
                    list.append(seconds)
                    return list.count
                }
                if count <= 2 {
                    clock.advance(by: TimeInterval(seconds))
                    await Task.yield()
                } else {
                    throw CancellationError()
                }
            },
            dailyInterval: 3600
        )
        defer { manager.stop() }

        manager.start()
        try await waitUntil { fetcher.fetchCount == 3 }

        let recorded = sleepDurations.withLock { $0 }
        XCTAssertGreaterThanOrEqual(recorded.count, 2)
        XCTAssertEqual(recorded[0], 3600)
        XCTAssertEqual(recorded[1], 3600)
    }

    func testFailedCheckDoesNotPersistLastCheckDateAndUsesShortBackoff() async throws {
        let manifest = makeManifest(version: "1.2.0", build: 20)
        let fetcher = MockUpdateFetcher(manifest: manifest)
        fetcher.setResult(.failure(MockUpdateError(message: "Offline")))
        let clock = MockClock()

        let manager = UpdateManager(
            fetcher: fetcher,
            verifier: MockUpdateVerifier(),
            installer: MockUpdateInstaller(),
            currentVersionProvider: { AppVersionInfo(version: SemanticVersion(major: 1, minor: 0, patch: 0), build: 10) },
            autoUpdateEnabledProvider: { true },
            isManagedByHomebrewProvider: { false },
            osVersionProvider: { OperatingSystemVersion(majorVersion: 26, minorVersion: 0, patchVersion: 0) },
            now: { clock.now },
            userDefaults: defaults,
            sleep: { _ in try await Task.sleep(for: .seconds(3600)) },
            failureBackoffInterval: 600
        )
        defer { manager.stop() }

        manager.start()
        try await waitUntil { fetcher.fetchCount == 1 }
        XCTAssertNil(defaults.object(forKey: UpdateManager.lastCheckDateKey))

        // Within failure backoff (2 min < 10 min): must not retry yet.
        clock.advance(by: 120)
        manager.checkIfInvokedIntervalElapsed()
        try await Task.sleep(for: .milliseconds(50))
        XCTAssertEqual(fetcher.fetchCount, 1)

        // After failure backoff (10+ min total): retries and persists lastCheckDate on success.
        fetcher.setResult(.success(manifest))
        clock.advance(by: 480)
        manager.checkIfInvokedIntervalElapsed()
        try await waitUntil { fetcher.fetchCount == 2 && manager.state == .available(manifest) }
        XCTAssertNotNil(defaults.object(forKey: UpdateManager.lastCheckDateKey))
    }

    func testSkipsChecksOnPlaceholderUnsignedOrLocalInstallBuilds() async throws {
        XCTAssertFalse(UpdateManager.isAutoUpdateEnabled())

        let manifest = makeManifest(version: "1.2.0", build: 20)

        let disabledFlagFetcher = MockUpdateFetcher(manifest: manifest)
        let disabledFlagManager = UpdateManager(
            fetcher: disabledFlagFetcher,
            verifier: MockUpdateVerifier(),
            installer: MockUpdateInstaller(),
            currentVersionProvider: { AppVersionInfo(version: SemanticVersion(major: 1, minor: 0, patch: 0), build: 10) },
            autoUpdateEnabledProvider: { false },
            isManagedByHomebrewProvider: { false },
            userDefaults: defaults,
            sleep: { _ in try await Task.sleep(for: .seconds(3600)) }
        )
        defer { disabledFlagManager.stop() }
        disabledFlagManager.start()
        disabledFlagManager.checkIfInvokedIntervalElapsed()
        try await Task.sleep(for: .milliseconds(50))
        XCTAssertEqual(disabledFlagFetcher.fetchCount, 0)

        let homebrewFetcher = MockUpdateFetcher(manifest: manifest)
        let homebrewManager = UpdateManager(
            fetcher: homebrewFetcher,
            verifier: MockUpdateVerifier(),
            installer: MockUpdateInstaller(),
            currentVersionProvider: { AppVersionInfo(version: SemanticVersion(major: 1, minor: 0, patch: 0), build: 10) },
            autoUpdateEnabledProvider: { true },
            isManagedByHomebrewProvider: { true },
            userDefaults: defaults,
            sleep: { _ in try await Task.sleep(for: .seconds(3600)) }
        )
        defer { homebrewManager.stop() }
        homebrewManager.start()
        homebrewManager.checkIfInvokedIntervalElapsed()
        try await Task.sleep(for: .milliseconds(50))
        XCTAssertEqual(homebrewFetcher.fetchCount, 0)

        let placeholderFetcher = MockUpdateFetcher(manifest: manifest)
        let placeholderManager = UpdateManager(
            fetcher: placeholderFetcher,
            verifier: MockUpdateVerifier(),
            installer: MockUpdateInstaller(),
            currentVersionProvider: { AppVersionInfo(version: SemanticVersion(major: 0, minor: 0, patch: 0), build: 1) },
            autoUpdateEnabledProvider: { true },
            isManagedByHomebrewProvider: { false },
            userDefaults: defaults,
            sleep: { _ in try await Task.sleep(for: .seconds(3600)) }
        )
        defer { placeholderManager.stop() }
        placeholderManager.start()
        placeholderManager.checkIfInvokedIntervalElapsed()
        try await Task.sleep(for: .milliseconds(50))
        XCTAssertEqual(placeholderFetcher.fetchCount, 0)

        let unsignedFetcher = MockUpdateFetcher(manifest: manifest)
        let unsignedManager = UpdateManager(
            fetcher: unsignedFetcher,
            verifier: MockUpdateVerifier(identity: nil),
            installer: MockUpdateInstaller(),
            currentVersionProvider: { AppVersionInfo(version: SemanticVersion(major: 1, minor: 0, patch: 0), build: 10) },
            autoUpdateEnabledProvider: { true },
            isManagedByHomebrewProvider: { false },
            userDefaults: defaults,
            sleep: { _ in try await Task.sleep(for: .seconds(3600)) }
        )
        defer { unsignedManager.stop() }
        unsignedManager.start()
        unsignedManager.checkIfInvokedIntervalElapsed()
        try await Task.sleep(for: .milliseconds(50))
        XCTAssertEqual(unsignedFetcher.fetchCount, 0)
    }

    func testDismissSnoozesExactBuildButSurfacesHotfixOrNewerVersion() async throws {
        let v120b20 = makeManifest(version: "1.2.0", build: 20)
        let v120b21 = makeManifest(version: "1.2.0", build: 21)
        let v130 = makeManifest(version: "1.3.0", build: 25)
        let fetcher = MockUpdateFetcher(manifest: v120b20)
        let clock = MockClock()

        let manager = UpdateManager(
            fetcher: fetcher,
            verifier: MockUpdateVerifier(),
            installer: MockUpdateInstaller(),
            currentVersionProvider: { AppVersionInfo(version: SemanticVersion(major: 1, minor: 0, patch: 0), build: 10) },
            autoUpdateEnabledProvider: { true },
            isManagedByHomebrewProvider: { false },
            osVersionProvider: { OperatingSystemVersion(majorVersion: 26, minorVersion: 0, patchVersion: 0) },
            now: { clock.now },
            userDefaults: defaults,
            sleep: { _ in try await Task.sleep(for: .seconds(3600)) }
        )
        defer { manager.stop() }

        await manager.performCheckNow()
        XCTAssertEqual(manager.state, .available(v120b20))

        manager.dismissAvailableUpdate()
        XCTAssertEqual(manager.state, .idle)

        // Same version and build stays dismissed in this session.
        await manager.performCheckNow()
        XCTAssertEqual(manager.state, .idle)

        // Build-number hotfix for the same semantic version surfaces immediately.
        fetcher.setResult(.success(v120b21))
        await manager.performCheckNow()
        XCTAssertEqual(manager.state, .available(v120b21))

        manager.dismissAvailableUpdate()
        XCTAssertEqual(manager.state, .idle)

        // Newer version surfaces immediately.
        fetcher.setResult(.success(v130))
        await manager.performCheckNow()
        XCTAssertEqual(manager.state, .available(v130))
    }

    func testPerformCheckNowClearsAvailableStateWhenNoLongerEligible() async {
        let newerManifest = makeManifest(version: "1.2.0", build: 20)
        let sameManifest = makeManifest(version: "1.0.0", build: 10)
        let fetcher = MockUpdateFetcher(manifest: newerManifest)

        let manager = UpdateManager(
            fetcher: fetcher,
            verifier: MockUpdateVerifier(),
            installer: MockUpdateInstaller(),
            currentVersionProvider: { AppVersionInfo(version: SemanticVersion(major: 1, minor: 0, patch: 0), build: 10) },
            autoUpdateEnabledProvider: { true },
            isManagedByHomebrewProvider: { false },
            osVersionProvider: { OperatingSystemVersion(majorVersion: 26, minorVersion: 0, patchVersion: 0) },
            userDefaults: defaults
        )

        await manager.performCheckNow()
        XCTAssertEqual(manager.state, .available(newerManifest))

        fetcher.setResult(.success(sameManifest))
        await manager.performCheckNow()
        XCTAssertEqual(manager.state, .idle)
    }

    func testBackgroundCheckFailureIsSilent() async {
        let manifest = makeManifest(version: "1.2.0", build: 20)
        let fetcher = MockUpdateFetcher(manifest: manifest)
        fetcher.setResult(.failure(MockUpdateError(message: "Offline")))

        let manager = UpdateManager(
            fetcher: fetcher,
            verifier: MockUpdateVerifier(),
            installer: MockUpdateInstaller(),
            currentVersionProvider: { AppVersionInfo(version: SemanticVersion(major: 1, minor: 0, patch: 0), build: 10) },
            autoUpdateEnabledProvider: { true },
            isManagedByHomebrewProvider: { false },
            osVersionProvider: { OperatingSystemVersion(majorVersion: 26, minorVersion: 0, patchVersion: 0) },
            userDefaults: defaults
        )

        await manager.performCheckNow()
        XCTAssertEqual(manager.state, .idle)
    }

    func testInstallFlowDownloadsVerifiesLaunchesAndTerminates() async throws {
        let manifest = makeManifest(version: "1.2.0", build: 20)
        let downloadedDMG = FileManager.default.temporaryDirectory.appendingPathComponent("test-\(UUID().uuidString).dmg")
        try Data("dmg".utf8).write(to: downloadedDMG)
        defer { try? FileManager.default.removeItem(at: downloadedDMG) }

        let fetcher = MockUpdateFetcher(manifest: manifest, downloadURL: downloadedDMG)
        let installer = MockUpdateInstaller()
        var terminated = false

        let manager = UpdateManager(
            fetcher: fetcher,
            verifier: MockUpdateVerifier(),
            installer: installer,
            currentVersionProvider: { AppVersionInfo(version: SemanticVersion(major: 1, minor: 0, patch: 0), build: 10) },
            autoUpdateEnabledProvider: { true },
            isManagedByHomebrewProvider: { false },
            osVersionProvider: { OperatingSystemVersion(majorVersion: 26, minorVersion: 0, patchVersion: 0) },
            userDefaults: defaults,
            terminateApp: { terminated = true }
        )

        await manager.performCheckNow()
        XCTAssertEqual(manager.state, .available(manifest))

        manager.installAvailableUpdate()
        try await waitUntil { terminated }

        XCTAssertEqual(installer.stageCount, 1)
        XCTAssertEqual(installer.launchCount, 1)
        XCTAssertFalse(FileManager.default.fileExists(atPath: downloadedDMG.path))
    }

    func testInstallStageFailureTransitionsToFailedAndCleansUpTempDMG() async throws {
        let manifest = makeManifest(version: "1.2.0", build: 20)
        let downloadedDMG = FileManager.default.temporaryDirectory.appendingPathComponent("stage-fail-\(UUID().uuidString).dmg")
        try Data("dmg".utf8).write(to: downloadedDMG)
        defer { try? FileManager.default.removeItem(at: downloadedDMG) }

        let fetcher = MockUpdateFetcher(manifest: manifest, downloadURL: downloadedDMG)
        let installer = MockUpdateInstaller()
        installer.setStageError(UpdateInstallerError.mountFailed("corrupt image"))

        let manager = UpdateManager(
            fetcher: fetcher,
            verifier: MockUpdateVerifier(),
            installer: installer,
            currentVersionProvider: { AppVersionInfo(version: SemanticVersion(major: 1, minor: 0, patch: 0), build: 10) },
            autoUpdateEnabledProvider: { true },
            isManagedByHomebrewProvider: { false },
            osVersionProvider: { OperatingSystemVersion(majorVersion: 26, minorVersion: 0, patchVersion: 0) },
            userDefaults: defaults
        )

        await manager.performCheckNow()
        manager.installAvailableUpdate()

        try await waitUntil {
            if case .failed = manager.state { return true }
            return false
        }

        XCTAssertEqual(
            manager.state,
            .failed(
                message: UpdateInstallerError.mountFailed("corrupt image").localizedDescription,
                fallbackURL: manifest.releaseNotesURL
            )
        )
        XCTAssertFalse(FileManager.default.fileExists(atPath: downloadedDMG.path))
    }

    func testCancelThenRestartInstallRaceCompletesSecondInstallCleanly() async throws {
        let manifest = makeManifest(version: "1.2.0", build: 20)
        let firstDMG = FileManager.default.temporaryDirectory.appendingPathComponent("race-1-\(UUID().uuidString).dmg")
        let secondDMG = FileManager.default.temporaryDirectory.appendingPathComponent("race-2-\(UUID().uuidString).dmg")
        try Data("dmg1".utf8).write(to: firstDMG)
        try Data("dmg2".utf8).write(to: secondDMG)
        defer {
            try? FileManager.default.removeItem(at: firstDMG)
            try? FileManager.default.removeItem(at: secondDMG)
        }

        let fetcher = MockUpdateFetcher(manifest: manifest, downloadURL: firstDMG)
        fetcher.setDownloadSequence(
            results: [.success(firstDMG), .success(secondDMG)],
            delays: [.seconds(5), .milliseconds(30)]
        )

        let installer = MockUpdateInstaller()
        var terminated = false

        let manager = UpdateManager(
            fetcher: fetcher,
            verifier: MockUpdateVerifier(),
            installer: installer,
            currentVersionProvider: { AppVersionInfo(version: SemanticVersion(major: 1, minor: 0, patch: 0), build: 10) },
            autoUpdateEnabledProvider: { true },
            isManagedByHomebrewProvider: { false },
            osVersionProvider: { OperatingSystemVersion(majorVersion: 26, minorVersion: 0, patchVersion: 0) },
            userDefaults: defaults,
            terminateApp: { terminated = true }
        )

        await manager.performCheckNow()

        // Start install #1, wait until download #1 is in flight, cancel, and immediately restart install #2.
        manager.installAvailableUpdate()
        try await waitUntil { fetcher.downloadCount == 1 }
        manager.cancelInstall()
        XCTAssertEqual(manager.state, .available(manifest))

        manager.installAvailableUpdate()
        try await waitUntil { terminated }

        XCTAssertEqual(installer.stageCount, 1)
        XCTAssertEqual(installer.launchCount, 1)
        XCTAssertFalse(FileManager.default.fileExists(atPath: secondDMG.path))
    }

    func testInstallFallsBackWhenNotInstallableOrCancelled() async throws {
        let manifest = makeManifest(version: "1.2.0", build: 20)
        let fetcher = MockUpdateFetcher(manifest: manifest)
        fetcher.setDelays(download: .seconds(5))

        let installer = MockUpdateInstaller(
            installability: .requiresManualInstall(reason: "Move Maskerade to Applications.")
        )

        let manager = UpdateManager(
            fetcher: fetcher,
            verifier: MockUpdateVerifier(),
            installer: installer,
            currentVersionProvider: { AppVersionInfo(version: SemanticVersion(major: 1, minor: 0, patch: 0), build: 10) },
            autoUpdateEnabledProvider: { true },
            isManagedByHomebrewProvider: { false },
            osVersionProvider: { OperatingSystemVersion(majorVersion: 26, minorVersion: 0, patchVersion: 0) },
            userDefaults: defaults
        )

        await manager.performCheckNow()
        manager.installAvailableUpdate()
        XCTAssertEqual(
            manager.state,
            .failed(message: "Move Maskerade to Applications.", fallbackURL: manifest.releaseNotesURL)
        )

        // Now make installable and test cancelling mid-download.
        installer.setInstallability(.installable(appURL: URL(fileURLWithPath: "/Applications/Maskerade.app")))
        manager.dismissAvailableUpdate()
        await manager.performCheckNow()
        manager.installAvailableUpdate()
        if case .downloading = manager.state {
            manager.cancelInstall()
            XCTAssertEqual(manager.state, .available(manifest))
        } else {
            XCTFail("Expected downloading state")
        }
    }

    func testCachesAppIdentityAcrossInvokedChecksAndInstall() async throws {
        let manifest = makeManifest(version: "1.2.0", build: 20)
        let downloadedDMG = FileManager.default.temporaryDirectory.appendingPathComponent("cache-test-\(UUID().uuidString).dmg")
        try Data("dmg".utf8).write(to: downloadedDMG)
        defer { try? FileManager.default.removeItem(at: downloadedDMG) }

        let fetcher = MockUpdateFetcher(manifest: manifest, downloadURL: downloadedDMG)
        let verifier = MockUpdateVerifier()
        let installer = MockUpdateInstaller()
        let clock = MockClock()
        var terminated = false

        let manager = UpdateManager(
            fetcher: fetcher,
            verifier: verifier,
            installer: installer,
            currentVersionProvider: { AppVersionInfo(version: SemanticVersion(major: 1, minor: 0, patch: 0), build: 10) },
            autoUpdateEnabledProvider: { true },
            isManagedByHomebrewProvider: { false },
            osVersionProvider: { OperatingSystemVersion(majorVersion: 26, minorVersion: 0, patchVersion: 0) },
            now: { clock.now },
            userDefaults: defaults,
            terminateApp: { terminated = true },
            sleep: { _ in try await Task.sleep(for: .seconds(3600)) }
        )
        defer { manager.stop() }

        manager.start()
        try await waitUntil { fetcher.fetchCount == 1 && manager.state == .available(manifest) }
        XCTAssertEqual(verifier.identityCheckCount, 1)

        // Repeated popover opens within the interval must not re-check identity or fetch.
        for _ in 0..<5 {
            manager.checkIfInvokedIntervalElapsed()
        }
        try await Task.sleep(for: .milliseconds(30))
        XCTAssertEqual(fetcher.fetchCount, 1)
        XCTAssertEqual(verifier.identityCheckCount, 1)

        // Elapsed check and subsequent install must reuse the cached identity.
        clock.advance(by: 61 * 60)
        manager.checkIfInvokedIntervalElapsed()
        try await waitUntil { fetcher.fetchCount == 2 }
        XCTAssertEqual(verifier.identityCheckCount, 1)

        manager.installAvailableUpdate()
        try await waitUntil { terminated }
        XCTAssertEqual(verifier.identityCheckCount, 1)
    }

    func testIsAutoUpdateEnabledReadsInfoPlistValues() throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent("bundle-flag-\(UUID().uuidString)", isDirectory: true)
        defer { try? fm.removeItem(at: root) }

        func makeTestBundle(name: String, flagValue: Any?) throws -> Bundle {
            let bundleURL = root.appendingPathComponent("\(name).bundle", isDirectory: true)
            let contentsURL = bundleURL.appendingPathComponent("Contents", isDirectory: true)
            try fm.createDirectory(at: contentsURL, withIntermediateDirectories: true)
            var plist: [String: Any] = [
                "CFBundleIdentifier": "dev.tsndr.maskerade.test.\(name)",
                "CFBundleInfoDictionaryVersion": "6.0",
            ]
            if let flagValue {
                plist[UpdateManager.autoUpdateEnabledInfoKey] = flagValue
            }
            let data = try PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0)
            try data.write(to: contentsURL.appendingPathComponent("Info.plist"))
            return try XCTUnwrap(Bundle(url: bundleURL))
        }

        XCTAssertTrue(UpdateManager.isAutoUpdateEnabled(in: try makeTestBundle(name: "boolTrue", flagValue: true)))
        XCTAssertFalse(UpdateManager.isAutoUpdateEnabled(in: try makeTestBundle(name: "boolFalse", flagValue: false)))
        XCTAssertTrue(UpdateManager.isAutoUpdateEnabled(in: try makeTestBundle(name: "strYes", flagValue: "YES")))
        XCTAssertTrue(UpdateManager.isAutoUpdateEnabled(in: try makeTestBundle(name: "strTrue", flagValue: " true ")))
        XCTAssertTrue(UpdateManager.isAutoUpdateEnabled(in: try makeTestBundle(name: "strOne", flagValue: "1")))
        XCTAssertFalse(UpdateManager.isAutoUpdateEnabled(in: try makeTestBundle(name: "strNo", flagValue: "NO")))
        XCTAssertFalse(UpdateManager.isAutoUpdateEnabled(in: try makeTestBundle(name: "missing", flagValue: nil)))
    }

    func testIsManagedByHomebrewCaskDetectionIncludingCustomAppdirSymlink() throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent("homebrew-detect-\(UUID().uuidString)", isDirectory: true)
        defer { try? fm.removeItem(at: root) }

        let caskroom = root.appendingPathComponent("Caskroom/maskerade", isDirectory: true)
        let fakeHome = root.appendingPathComponent("Home", isDirectory: true)
        let systemApp = URL(fileURLWithPath: "/Applications/Maskerade.app", isDirectory: true)
        let userApp = fakeHome.appendingPathComponent("Applications/Maskerade.app", isDirectory: true)
        let desktopApp = fakeHome.appendingPathComponent("Desktop/Maskerade.app", isDirectory: true)

        // No Caskroom metadata yet -> false.
        XCTAssertFalse(
            UpdateManager.isManagedByHomebrewCask(
                appBundleURL: systemApp,
                caskroomDirectories: [caskroom],
                homeDirectoryURL: fakeHome
            )
        )

        // Empty .metadata directory -> false.
        let metadataDir = caskroom.appendingPathComponent(".metadata", isDirectory: true)
        try fm.createDirectory(at: metadataDir, withIntermediateDirectories: true)
        XCTAssertFalse(
            UpdateManager.isManagedByHomebrewCask(
                appBundleURL: systemApp,
                caskroomDirectories: [caskroom],
                homeDirectoryURL: fakeHome
            )
        )

        // Populated .metadata/<version> -> true for /Applications and ~/Applications, false for ~/Desktop.
        try fm.createDirectory(at: metadataDir.appendingPathComponent("1.3.0", isDirectory: true), withIntermediateDirectories: true)
        XCTAssertTrue(
            UpdateManager.isManagedByHomebrewCask(
                appBundleURL: systemApp,
                caskroomDirectories: [caskroom],
                homeDirectoryURL: fakeHome
            )
        )
        XCTAssertTrue(
            UpdateManager.isManagedByHomebrewCask(
                appBundleURL: userApp,
                caskroomDirectories: [caskroom],
                homeDirectoryURL: fakeHome
            )
        )
        XCTAssertFalse(
            UpdateManager.isManagedByHomebrewCask(
                appBundleURL: desktopApp,
                caskroomDirectories: [caskroom],
                homeDirectoryURL: fakeHome
            )
        )

        // Custom --appdir install symlinked from Caskroom/<version>/Maskerade.app -> true.
        let customApp = root.appendingPathComponent("CustomApps/Maskerade.app", isDirectory: true)
        let versionDir = caskroom.appendingPathComponent("1.3.0", isDirectory: true)
        try fm.createDirectory(at: customApp, withIntermediateDirectories: true)
        try fm.createDirectory(at: versionDir, withIntermediateDirectories: true)
        try fm.createSymbolicLink(
            at: versionDir.appendingPathComponent("Maskerade.app"),
            withDestinationURL: customApp
        )
        XCTAssertTrue(
            UpdateManager.isManagedByHomebrewCask(
                appBundleURL: customApp,
                caskroomDirectories: [caskroom],
                homeDirectoryURL: fakeHome
            )
        )
    }

    private func makeManifest(version: String, build: Int) -> UpdateManifest {
        UpdateManifest(
            version: SemanticVersion(strict: version)!,
            build: build,
            minimumSystemVersion: SystemVersion(major: 26, minor: 0, patch: 0),
            dmgURL: URL(string: "https://github.com/tsndr/Maskerade/releases/download/v\(version)/Maskerade-\(version).dmg")!,
            sha256: String(repeating: "a", count: 64),
            releaseNotesURL: URL(string: "https://github.com/tsndr/Maskerade/releases/tag/v\(version)")!,
            publishedAt: "2026-12-23T12:00:00Z"
        )
    }

    private func waitUntil(
        timeout: Duration = .seconds(2),
        condition: @MainActor () -> Bool
    ) async throws {
        let deadline = ContinuousClock.now + timeout
        while ContinuousClock.now < deadline {
            if condition() {
                return
            }
            try await Task.sleep(for: .milliseconds(15))
        }
        XCTFail("Timed out waiting for condition")
    }
}
