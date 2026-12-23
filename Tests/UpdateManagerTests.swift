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
        var result: Result<UpdateManifest, Error>
        var downloadResult: Result<URL, Error>
        var fetchDelay: Duration?
        var downloadDelay: Duration?
    }

    private let state: OSAllocatedUnfairLock<State>

    init(
        manifest: UpdateManifest,
        downloadURL: URL = FileManager.default.temporaryDirectory.appendingPathComponent("mock.dmg")
    ) {
        self.state = OSAllocatedUnfairLock(
            initialState: State(
                result: .success(manifest),
                downloadResult: .success(downloadURL)
            )
        )
    }

    var fetchCount: Int {
        state.withLock { $0.fetchCount }
    }

    func setResult(_ result: Result<UpdateManifest, Error>) {
        state.withLock { $0.result = result }
    }

    func setDownloadResult(_ result: Result<URL, Error>) {
        state.withLock { $0.downloadResult = result }
    }

    func setDelays(fetch: Duration? = nil, download: Duration? = nil) {
        state.withLock {
            $0.fetchDelay = fetch
            $0.downloadDelay = download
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
        let (result, delay) = state.withLock { ($0.downloadResult, $0.downloadDelay) }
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

    func pruneStaleStagingDirectories() {
        state.withLock { $0.pruneCount += 1 }
    }

    func stageAndVerifyUpdate(
        dmgURL: URL,
        manifest: UpdateManifest,
        current: AppVersionInfo,
        expectedIdentity: UpdateIdentity
    ) throws -> StagedUpdate {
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

    func testDismissSnoozesCurrentVersionButSurfacesNewerVersion() async throws {
        let v120 = makeManifest(version: "1.2.0", build: 20)
        let v130 = makeManifest(version: "1.3.0", build: 25)
        let fetcher = MockUpdateFetcher(manifest: v120)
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
        XCTAssertEqual(manager.state, .available(v120))

        manager.dismissAvailableUpdate()
        XCTAssertEqual(manager.state, .idle)

        // Same version stays dismissed in this session.
        await manager.performCheckNow()
        XCTAssertEqual(manager.state, .idle)

        // Newer version surfaces immediately.
        fetcher.setResult(.success(v130))
        await manager.performCheckNow()
        XCTAssertEqual(manager.state, .available(v130))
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

    func testIsManagedByHomebrewCaskDetection() throws {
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
