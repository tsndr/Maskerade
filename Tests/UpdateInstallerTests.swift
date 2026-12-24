import Foundation
import os
import XCTest
@testable import Maskerade

private final class RecordingUpdateVerifier: UpdateVerifying, Sendable {
    private struct State: Sendable {
        var shaError: Error?
        var dmgSignatureError: Error?
        var bundleErrors: [Error?] = []
        var shaCount = 0
        var dmgSignatureCount = 0
        var bundleVerifyCount = 0
    }

    private let state = OSAllocatedUnfairLock(initialState: State())

    init(
        shaError: Error? = nil,
        dmgSignatureError: Error? = nil,
        bundleErrors: [Error?] = []
    ) {
        self.state.withLock {
            $0.shaError = shaError
            $0.dmgSignatureError = dmgSignatureError
            $0.bundleErrors = bundleErrors
        }
    }

    var shaCount: Int { state.withLock { $0.shaCount } }
    var dmgSignatureCount: Int { state.withLock { $0.dmgSignatureCount } }
    var bundleVerifyCount: Int { state.withLock { $0.bundleVerifyCount } }

    func currentAppIdentity() -> UpdateIdentity? {
        UpdateIdentity(bundleIdentifier: "dev.tsndr.maskerade", teamIdentifier: "AB12CD34EF")
    }

    func verifySHA256(fileURL: URL, expectedHex: String) throws {
        let error = state.withLock { state -> Error? in
            state.shaCount += 1
            return state.shaError
        }
        if let error { throw error }
    }

    func verifyDMGSignature(at dmgURL: URL, expectedIdentity: UpdateIdentity) throws {
        let error = state.withLock { state -> Error? in
            state.dmgSignatureCount += 1
            return state.dmgSignatureError
        }
        if let error { throw error }
    }

    func verifyAppBundle(
        at appURL: URL,
        expectedVersion: SemanticVersion,
        expectedBuild: Int,
        current: AppVersionInfo,
        expectedIdentity: UpdateIdentity
    ) throws {
        let error = state.withLock { state -> Error? in
            let index = state.bundleVerifyCount
            state.bundleVerifyCount += 1
            guard index < state.bundleErrors.count else { return nil }
            return state.bundleErrors[index]
        }
        if let error { throw error }
    }
}

final class UpdateInstallerTests: XCTestCase {
    private var tempDir: URL!
    private let validIdentity = UpdateIdentity(bundleIdentifier: "dev.tsndr.maskerade", teamIdentifier: "AB12CD34EF")
    private let currentVersion = AppVersionInfo(version: SemanticVersion(major: 1, minor: 0, patch: 0), build: 10)

    override func setUpWithError() throws {
        tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("maskerade-update-installer-tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        if let tempDir {
            try? FileManager.default.removeItem(at: tempDir)
        }
    }

    private func makeManifest() -> UpdateManifest {
        UpdateManifest(
            version: SemanticVersion(major: 1, minor: 2, patch: 0),
            build: 20,
            minimumSystemVersion: SystemVersion(major: 26, minor: 0, patch: 0),
            dmgURL: URL(string: "https://github.com/tsndr/Maskerade/releases/download/v1.2.0/Maskerade-1.2.0.dmg")!,
            sha256: String(repeating: "a", count: 64),
            releaseNotesURL: URL(string: "https://github.com/tsndr/Maskerade/releases/tag/v1.2.0")!,
            publishedAt: "2026-12-23T12:00:00Z"
        )
    }

    func testCheckInstallabilityRules() throws {
        let fm = FileManager.default
        let cachesDir = tempDir.appendingPathComponent("Caches", isDirectory: true)

        let writableApp = tempDir.appendingPathComponent("Maskerade.app", isDirectory: true)
        try fm.createDirectory(at: writableApp, withIntermediateDirectories: true)

        let installer = UpdateInstaller(appBundleURL: writableApp, cachesRootURL: cachesDir)
        XCTAssertEqual(
            installer.checkInstallability(),
            .installable(appURL: FileSystem.canonicalFileURL(writableApp))
        )

        // Symlinked target bundle must be rejected.
        let symlinkApp = tempDir.appendingPathComponent("SymlinkMaskerade.app")
        try fm.createSymbolicLink(at: symlinkApp, withDestinationURL: writableApp)
        let symlinkInstaller = UpdateInstaller(appBundleURL: symlinkApp, cachesRootURL: cachesDir)
        if case .requiresManualInstall = symlinkInstaller.checkInstallability() {
            // Expected
        } else {
            XCTFail("Expected symlinked app to require manual install")
        }

        // Read-only parent directory must be rejected.
        let roParent = tempDir.appendingPathComponent("ReadOnlyParent", isDirectory: true)
        let roApp = roParent.appendingPathComponent("Maskerade.app", isDirectory: true)
        try fm.createDirectory(at: roApp, withIntermediateDirectories: true)
        try fm.setAttributes([.posixPermissions: 0o555], ofItemAtPath: roParent.path)
        defer { try? fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: roParent.path) }

        let roInstaller = UpdateInstaller(appBundleURL: roApp, cachesRootURL: cachesDir)
        if case .requiresManualInstall = roInstaller.checkInstallability() {
            // Expected
        } else {
            XCTFail("Expected read-only parent directory to require manual install")
        }

        // Mounted DMG and AppTranslocation paths must be rejected.
        let dmgApp = URL(fileURLWithPath: "/Volumes/Maskerade/Maskerade.app")
        if case .requiresManualInstall = UpdateInstaller(appBundleURL: dmgApp, cachesRootURL: cachesDir).checkInstallability() {
            // Expected
        } else {
            XCTFail("Expected mounted DMG path to require manual install")
        }

        let translocatedApp = URL(fileURLWithPath: "/private/var/folders/xx/T/AppTranslocation/ABC/d/Maskerade.app")
        if case .requiresManualInstall = UpdateInstaller(appBundleURL: translocatedApp, cachesRootURL: cachesDir).checkInstallability() {
            // Expected
        } else {
            XCTFail("Expected translocated app path to require manual install")
        }

        // Insufficient disk space must be rejected.
        let lowSpaceInstaller = UpdateInstaller(
            appBundleURL: writableApp,
            cachesRootURL: cachesDir,
            minimumFreeDiskBytes: Int64.max
        )
        if case .requiresManualInstall = lowSpaceInstaller.checkInstallability() {
            // Expected
        } else {
            XCTFail("Expected insufficient disk space to require manual install")
        }
    }

    func testPruneStaleStagingDirectoriesDetachesLeftoverMountAndPreservesDownloads() async throws {
        let fm = FileManager.default
        let cachesDir = tempDir.appendingPathComponent("Caches", isDirectory: true)
        let staleMount = cachesDir.appendingPathComponent("Updates/Staging/old-attempt/mnt", isDirectory: true)
        let activeDownload = cachesDir.appendingPathComponent("Updates/Downloads/active.dmg", isDirectory: false)

        try fm.createDirectory(at: staleMount, withIntermediateDirectories: true)
        try fm.createDirectory(at: activeDownload.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("active-dmg".utf8).write(to: activeDownload)
        let expectedMountPath = staleMount.resolvingSymlinksInPath().path

        let commands = OSAllocatedUnfairLock(initialState: [(String, [String])]())
        let installer = UpdateInstaller(
            appBundleURL: tempDir.appendingPathComponent("Maskerade.app"),
            cachesRootURL: cachesDir,
            subprocessRunner: { executable, args, _ in
                commands.withLock { $0.append((executable, args)) }
                return ProcessOutput(terminationStatus: 0, stdout: Data(), stderr: Data(), timedOut: false)
            },
            sleep: { _ in }
        )

        await installer.pruneStaleStagingDirectories()

        XCTAssertFalse(fm.fileExists(atPath: staleMount.deletingLastPathComponent().path))
        XCTAssertTrue(fm.fileExists(atPath: activeDownload.path))

        let recorded = commands.withLock { $0 }
        XCTAssertEqual(recorded.count, 1)
        XCTAssertEqual(recorded[0].0, "/usr/bin/hdiutil")
        XCTAssertEqual(recorded[0].1.count, 4)
        XCTAssertEqual(recorded[0].1[0], "detach")
        let normalizePrivateVar: (String) -> String = { path in
            path.hasPrefix("/private/var/") ? String(path.dropFirst("/private".count)) : path
        }
        XCTAssertEqual(
            normalizePrivateVar(recorded[0].1[1]),
            normalizePrivateVar(expectedMountPath)
        )
        XCTAssertEqual(recorded[0].1[2], "-force")
        XCTAssertEqual(recorded[0].1[3], "-quiet")
    }

    func testStageAndVerifyRejectsSHA256AndDMGSignatureBeforeMounting() async throws {
        let fm = FileManager.default
        let appURL = tempDir.appendingPathComponent("Maskerade.app", isDirectory: true)
        try fm.createDirectory(at: appURL, withIntermediateDirectories: true)
        let dmgURL = tempDir.appendingPathComponent("Maskerade-1.2.0.dmg")
        try Data("dmg".utf8).write(to: dmgURL)

        let commands = OSAllocatedUnfairLock(initialState: [(String, [String])]())
        let runner: UpdateInstaller.SubprocessRunner = { executable, args, _ in
            commands.withLock { $0.append((executable, args)) }
            return ProcessOutput(terminationStatus: 0, stdout: Data(), stderr: Data(), timedOut: false)
        }

        // SHA-256 failure must happen before DMG signature or hdiutil attach.
        let shaFailVerifier = RecordingUpdateVerifier(
            shaError: UpdateVerificationError.checksumMismatch(expected: "a", actual: "b")
        )
        let shaInstaller = UpdateInstaller(
            appBundleURL: appURL,
            cachesRootURL: tempDir.appendingPathComponent("Caches-SHA", isDirectory: true),
            verifier: shaFailVerifier,
            subprocessRunner: runner,
            sleep: { _ in }
        )
        do {
            _ = try await shaInstaller.stageAndVerifyUpdate(
                dmgURL: dmgURL,
                manifest: makeManifest(),
                current: currentVersion,
                expectedIdentity: validIdentity
            )
            XCTFail("Expected checksumMismatch")
        } catch {
            XCTAssertEqual(error as? UpdateVerificationError, .checksumMismatch(expected: "a", actual: "b"))
        }
        XCTAssertEqual(shaFailVerifier.dmgSignatureCount, 0)
        XCTAssertTrue(commands.withLock { $0 }.isEmpty)

        // DMG signature failure must happen BEFORE hdiutil attach.
        let sigFailVerifier = RecordingUpdateVerifier(
            dmgSignatureError: UpdateVerificationError.codeSignatureInvalid("unsigned dmg")
        )
        let sigInstaller = UpdateInstaller(
            appBundleURL: appURL,
            cachesRootURL: tempDir.appendingPathComponent("Caches-Sig", isDirectory: true),
            verifier: sigFailVerifier,
            subprocessRunner: runner,
            sleep: { _ in }
        )
        do {
            _ = try await sigInstaller.stageAndVerifyUpdate(
                dmgURL: dmgURL,
                manifest: makeManifest(),
                current: currentVersion,
                expectedIdentity: validIdentity
            )
            XCTFail("Expected codeSignatureInvalid")
        } catch {
            XCTAssertEqual(error as? UpdateVerificationError, .codeSignatureInvalid("unsigned dmg"))
        }
        XCTAssertEqual(sigFailVerifier.shaCount, 1)
        XCTAssertEqual(sigFailVerifier.dmgSignatureCount, 1)
        XCTAssertTrue(commands.withLock { $0 }.isEmpty)
    }

    func testStageAndVerifyMountDittoAndVerifyFailureCleanupAndDetach() async throws {
        let fm = FileManager.default
        let appURL = tempDir.appendingPathComponent("Maskerade.app", isDirectory: true)
        try fm.createDirectory(at: appURL, withIntermediateDirectories: true)
        let dmgURL = tempDir.appendingPathComponent("Maskerade-1.2.0.dmg")
        try Data("dmg".utf8).write(to: dmgURL)

        // 1. Mount failure cleans up staging.
        let cachesMountFail = tempDir.appendingPathComponent("Caches-MountFail", isDirectory: true)
        let mountFailInstaller = UpdateInstaller(
            appBundleURL: appURL,
            cachesRootURL: cachesMountFail,
            verifier: RecordingUpdateVerifier(),
            subprocessRunner: { _, _, _ in
                ProcessOutput(terminationStatus: 1, stdout: Data(), stderr: Data("attach error".utf8), timedOut: false)
            },
            sleep: { _ in }
        )
        do {
            _ = try await mountFailInstaller.stageAndVerifyUpdate(
                dmgURL: dmgURL,
                manifest: makeManifest(),
                current: currentVersion,
                expectedIdentity: validIdentity
            )
            XCTFail("Expected mountFailed")
        } catch {
            XCTAssertEqual(error as? UpdateInstallerError, .mountFailed("attach error"))
        }
        let mountFailLeftovers = (try? fm.contentsOfDirectory(atPath: mountFailInstaller.stagingRootURL.path)) ?? []
        XCTAssertTrue(mountFailLeftovers.isEmpty)

        // 2. Ditto failure detaches DMG and cleans up staging.
        let dittoCommands = OSAllocatedUnfairLock(initialState: [(String, [String])]())
        let cachesDittoFail = tempDir.appendingPathComponent("Caches-DittoFail", isDirectory: true)
        let dittoFailInstaller = UpdateInstaller(
            appBundleURL: appURL,
            cachesRootURL: cachesDittoFail,
            verifier: RecordingUpdateVerifier(),
            subprocessRunner: { executable, args, _ in
                dittoCommands.withLock { $0.append((executable, args)) }
                if executable == "/usr/bin/ditto" {
                    return ProcessOutput(terminationStatus: 1, stdout: Data(), stderr: Data("ditto error".utf8), timedOut: false)
                }
                return ProcessOutput(terminationStatus: 0, stdout: Data(), stderr: Data(), timedOut: false)
            },
            sleep: { _ in }
        )
        do {
            _ = try await dittoFailInstaller.stageAndVerifyUpdate(
                dmgURL: dmgURL,
                manifest: makeManifest(),
                current: currentVersion,
                expectedIdentity: validIdentity
            )
            XCTFail("Expected copyFailed")
        } catch {
            XCTAssertEqual(error as? UpdateInstallerError, .copyFailed("ditto error"))
        }
        let recordedDitto = dittoCommands.withLock { $0 }
        XCTAssertTrue(recordedDitto.contains(where: { $0.0 == "/usr/bin/hdiutil" && $0.1.first == "detach" }))
        let dittoLeftovers = (try? fm.contentsOfDirectory(atPath: dittoFailInstaller.stagingRootURL.path)) ?? []
        XCTAssertTrue(dittoLeftovers.isEmpty)

        // 3. First verifyAppBundle failure detaches DMG and cleans up.
        let verifyCommands = OSAllocatedUnfairLock(initialState: [(String, [String])]())
        let verifyFailInstaller = UpdateInstaller(
            appBundleURL: appURL,
            cachesRootURL: tempDir.appendingPathComponent("Caches-VerifyFail", isDirectory: true),
            verifier: RecordingUpdateVerifier(bundleErrors: [UpdateVerificationError.gatekeeperRejected("bad")]),
            subprocessRunner: { executable, args, _ in
                verifyCommands.withLock { $0.append((executable, args)) }
                return ProcessOutput(terminationStatus: 0, stdout: Data(), stderr: Data(), timedOut: false)
            },
            sleep: { _ in }
        )
        do {
            _ = try await verifyFailInstaller.stageAndVerifyUpdate(
                dmgURL: dmgURL,
                manifest: makeManifest(),
                current: currentVersion,
                expectedIdentity: validIdentity
            )
            XCTFail("Expected gatekeeperRejected")
        } catch {
            XCTAssertEqual(error as? UpdateVerificationError, .gatekeeperRejected("bad"))
        }
        let recordedVerify = verifyCommands.withLock { $0 }
        XCTAssertTrue(recordedVerify.contains(where: { $0.0 == "/usr/bin/hdiutil" && $0.1.first == "detach" }))
        XCTAssertFalse(recordedVerify.contains(where: { $0.0 == "/usr/bin/ditto" }))
    }

    func testStageAndVerifySuccessVerifiesTwiceAndApplies0700Permissions() async throws {
        let fm = FileManager.default
        let appURL = tempDir.appendingPathComponent("Maskerade.app", isDirectory: true)
        try fm.createDirectory(at: appURL, withIntermediateDirectories: true)
        let dmgURL = tempDir.appendingPathComponent("Maskerade-1.2.0.dmg")
        try Data("dmg".utf8).write(to: dmgURL)

        let verifier = RecordingUpdateVerifier()
        let installer = UpdateInstaller(
            appBundleURL: appURL,
            cachesRootURL: tempDir.appendingPathComponent("Caches-OK", isDirectory: true),
            verifier: verifier,
            subprocessRunner: { executable, args, _ in
                if executable == "/usr/bin/ditto", args.count == 2 {
                    try FileManager.default.createDirectory(atPath: args[1], withIntermediateDirectories: true)
                }
                return ProcessOutput(terminationStatus: 0, stdout: Data(), stderr: Data(), timedOut: false)
            },
            sleep: { _ in }
        )

        let staged = try await installer.stageAndVerifyUpdate(
            dmgURL: dmgURL,
            manifest: makeManifest(),
            current: currentVersion,
            expectedIdentity: validIdentity
        )
        defer { try? fm.removeItem(at: staged.stagingDirectory) }

        XCTAssertEqual(verifier.shaCount, 1)
        XCTAssertEqual(verifier.dmgSignatureCount, 1)
        XCTAssertEqual(verifier.bundleVerifyCount, 2)
        XCTAssertTrue(fm.fileExists(atPath: staged.stagedAppURL.path))

        let attrs = try fm.attributesOfItem(atPath: staged.stagingDirectory.path)
        XCTAssertEqual((attrs[.posixPermissions] as? NSNumber)?.intValue, 0o700)

        let mountLeftovers = (try? fm.contentsOfDirectory(atPath: installer.stagingRootURL.path)) ?? []
        XCTAssertTrue(mountLeftovers.isEmpty)
    }

    func testReplacementScriptSwapsAppAfterProcessExitsAndCleansStaging() async throws {
        let fm = FileManager.default
        let appParent = tempDir.appendingPathComponent("Apps", isDirectory: true)
        let targetApp = appParent.appendingPathComponent("Maskerade.app", isDirectory: true)
        let stagingDir = tempDir.appendingPathComponent("Staging", isDirectory: true)
        let stagedApp = stagingDir.appendingPathComponent("Maskerade.app", isDirectory: true)
        let backupApp = stagingDir.appendingPathComponent("Maskerade.backup.app", isDirectory: true)

        try fm.createDirectory(at: targetApp, withIntermediateDirectories: true)
        try fm.createDirectory(at: stagedApp, withIntermediateDirectories: true)
        try Data("old-version".utf8).write(to: targetApp.appendingPathComponent("version.txt"))
        try Data("new-version".utf8).write(to: stagedApp.appendingPathComponent("version.txt"))

        let sleeper = Process()
        sleeper.executableURL = URL(fileURLWithPath: "/bin/sleep")
        sleeper.arguments = ["0.2"]
        // Set terminationHandler so Foundation reaps the child immediately on exit (avoiding a zombie PID).
        sleeper.terminationHandler = { _ in }
        try sleeper.run()

        let output = try await ProcessRunner.run(
            executablePath: "/bin/sh",
            arguments: [
                "-c",
                UpdateInstaller.replacementScript,
                "_",
                String(sleeper.processIdentifier),
                targetApp.path,
                stagedApp.path,
                backupApp.path,
                stagingDir.path,
                "skip-open",
            ],
            captureStdout: false,
            captureStderr: true,
            timeout: 10
        )

        XCTAssertEqual(output.terminationStatus, 0, "Script stderr: \(output.stderrString)")
        let installedMarker = try String(contentsOf: targetApp.appendingPathComponent("version.txt"), encoding: .utf8)
        XCTAssertEqual(installedMarker, "new-version")
        XCTAssertFalse(fm.fileExists(atPath: stagingDir.path))
    }

    func testReplacementScriptRollsBackOnSwapFailureAndRejectsSymlinkStaged() async throws {
        let fm = FileManager.default

        // 1. Force mv "$staged" "$target" to fail by making staged's parent read-only.
        let appParent = tempDir.appendingPathComponent("RollbackApps", isDirectory: true)
        let targetApp = appParent.appendingPathComponent("Maskerade.app", isDirectory: true)
        let stagingDir = tempDir.appendingPathComponent("RollbackStaging", isDirectory: true)
        let backupApp = stagingDir.appendingPathComponent("Maskerade.backup.app", isDirectory: true)
        let roStagedParent = tempDir.appendingPathComponent("ReadOnlyStaged", isDirectory: true)
        let stagedApp = roStagedParent.appendingPathComponent("Maskerade.app", isDirectory: true)

        try fm.createDirectory(at: targetApp, withIntermediateDirectories: true)
        try fm.createDirectory(at: stagingDir, withIntermediateDirectories: true)
        try fm.createDirectory(at: stagedApp, withIntermediateDirectories: true)
        try Data("original-app".utf8).write(to: targetApp.appendingPathComponent("version.txt"))
        try Data("replacement-app".utf8).write(to: stagedApp.appendingPathComponent("version.txt"))

        try fm.setAttributes([.posixPermissions: 0o555], ofItemAtPath: roStagedParent.path)
        defer { try? fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: roStagedParent.path) }

        let sleeper = Process()
        sleeper.executableURL = URL(fileURLWithPath: "/bin/sleep")
        sleeper.arguments = ["0.1"]
        sleeper.terminationHandler = { _ in }
        try sleeper.run()

        let rollbackOutput = try await ProcessRunner.run(
            executablePath: "/bin/sh",
            arguments: [
                "-c",
                UpdateInstaller.replacementScript,
                "_",
                String(sleeper.processIdentifier),
                targetApp.path,
                stagedApp.path,
                backupApp.path,
                stagingDir.path,
                "skip-open",
            ],
            captureStdout: false,
            captureStderr: true,
            timeout: 10
        )

        XCTAssertNotEqual(rollbackOutput.terminationStatus, 0)
        let restoredMarker = try String(contentsOf: targetApp.appendingPathComponent("version.txt"), encoding: .utf8)
        XCTAssertEqual(restoredMarker, "original-app")
        XCTAssertFalse(fm.fileExists(atPath: stagingDir.path))

        // 2. Reject symlinked $staged and clean up stagingDir without touching $target.
        let symStagingDir = tempDir.appendingPathComponent("SymlinkStaging", isDirectory: true)
        let symStagedApp = symStagingDir.appendingPathComponent("Maskerade.app")
        let symBackupApp = symStagingDir.appendingPathComponent("Maskerade.backup.app", isDirectory: true)
        try fm.createDirectory(at: symStagingDir, withIntermediateDirectories: true)
        try fm.createSymbolicLink(at: symStagedApp, withDestinationURL: targetApp)

        let symlinkOutput = try await ProcessRunner.run(
            executablePath: "/bin/sh",
            arguments: [
                "-c",
                UpdateInstaller.replacementScript,
                "_",
                "999999",
                targetApp.path,
                symStagedApp.path,
                symBackupApp.path,
                symStagingDir.path,
                "skip-open",
            ],
            captureStdout: false,
            captureStderr: true,
            timeout: 10
        )

        XCTAssertNotEqual(symlinkOutput.terminationStatus, 0)
        XCTAssertTrue(fm.fileExists(atPath: targetApp.path))
        XCTAssertFalse(fm.fileExists(atPath: symStagingDir.path))
    }
}
