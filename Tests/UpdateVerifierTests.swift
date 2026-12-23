import CryptoKit
import Foundation
import XCTest
@testable import Maskerade

final class UpdateVerifierTests: XCTestCase {
    private var tempDir: URL!

    override func setUpWithError() throws {
        tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("maskerade-update-verifier-tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        if let tempDir {
            try? FileManager.default.removeItem(at: tempDir)
        }
    }

    func testTeamIdentifierValidation() {
        XCTAssertTrue(UpdateIdentity.isValidTeamIdentifier("AB12CD34EF"))
        XCTAssertTrue(UpdateIdentity.isValidTeamIdentifier("0123456789"))

        XCTAssertFalse(UpdateIdentity.isValidTeamIdentifier("ab12cd34ef"))
        XCTAssertFalse(UpdateIdentity.isValidTeamIdentifier("AB12CD34E"))
        XCTAssertFalse(UpdateIdentity.isValidTeamIdentifier("AB12CD34EFG"))
        XCTAssertFalse(UpdateIdentity.isValidTeamIdentifier("AB12\"D34EF"))
    }

    func testVerifySHA256SucceedsAndRejectsTampering() throws {
        let verifier = UpdateVerifier()
        let fileURL = tempDir.appendingPathComponent("sample.dmg")
        let payload = Data("Maskerade release DMG bytes".utf8)
        try payload.write(to: fileURL)

        let expectedHex = SHA256.hash(data: payload).map { String(format: "%02x", $0) }.joined()
        XCTAssertNoThrow(try verifier.verifySHA256(fileURL: fileURL, expectedHex: expectedHex))

        let wrongHex = String(repeating: "0", count: 64)
        XCTAssertThrowsError(try verifier.verifySHA256(fileURL: fileURL, expectedHex: wrongHex)) { error in
            XCTAssertEqual(
                error as? UpdateVerificationError,
                .checksumMismatch(expected: wrongHex, actual: expectedHex)
            )
        }

        let missingURL = tempDir.appendingPathComponent("missing.dmg")
        XCTAssertThrowsError(try verifier.verifySHA256(fileURL: missingURL, expectedHex: expectedHex)) { error in
            XCTAssertEqual(error as? UpdateVerificationError, .unreadableFile)
        }
    }

    func testVerifySignedBundleMetadataEnforcesVersionBuildAndNoDowngrade() throws {
        let verifier = UpdateVerifier()
        let appURL = try makeFakeAppBundle(
            bundleID: "dev.tsndr.maskerade",
            version: "1.2.0",
            build: "42"
        )
        let current = AppVersionInfo(version: SemanticVersion(major: 1, minor: 1, patch: 0), build: 40)

        XCTAssertNoThrow(
            try verifier.verifySignedBundleMetadata(
                at: appURL,
                expectedBundleIdentifier: "dev.tsndr.maskerade",
                expectedVersion: SemanticVersion(major: 1, minor: 2, patch: 0),
                expectedBuild: 42,
                current: current
            )
        )

        XCTAssertThrowsError(
            try verifier.verifySignedBundleMetadata(
                at: appURL,
                expectedBundleIdentifier: "dev.tsndr.other",
                expectedVersion: SemanticVersion(major: 1, minor: 2, patch: 0),
                expectedBuild: 42,
                current: current
            )
        ) { error in
            XCTAssertEqual(
                error as? UpdateVerificationError,
                .bundleIdentifierMismatch(expected: "dev.tsndr.other", actual: "dev.tsndr.maskerade")
            )
        }

        XCTAssertThrowsError(
            try verifier.verifySignedBundleMetadata(
                at: appURL,
                expectedBundleIdentifier: "dev.tsndr.maskerade",
                expectedVersion: SemanticVersion(major: 1, minor: 3, patch: 0),
                expectedBuild: 42,
                current: current
            )
        ) { error in
            XCTAssertEqual(
                error as? UpdateVerificationError,
                .versionMismatch(expected: "1.3.0", actual: "1.2.0")
            )
        }

        XCTAssertThrowsError(
            try verifier.verifySignedBundleMetadata(
                at: appURL,
                expectedBundleIdentifier: "dev.tsndr.maskerade",
                expectedVersion: SemanticVersion(major: 1, minor: 2, patch: 0),
                expectedBuild: 43,
                current: current
            )
        ) { error in
            XCTAssertEqual(
                error as? UpdateVerificationError,
                .buildMismatch(expected: 43, actual: 42)
            )
        }

        let newerCurrent = AppVersionInfo(version: SemanticVersion(major: 1, minor: 2, patch: 0), build: 42)
        XCTAssertThrowsError(
            try verifier.verifySignedBundleMetadata(
                at: appURL,
                expectedBundleIdentifier: "dev.tsndr.maskerade",
                expectedVersion: SemanticVersion(major: 1, minor: 2, patch: 0),
                expectedBuild: 42,
                current: newerCurrent
            )
        ) { error in
            XCTAssertEqual(error as? UpdateVerificationError, .downgradeBlocked)
        }
    }

    func testInstallerInstallabilityAndPruning() throws {
        let writableApp = tempDir.appendingPathComponent("Maskerade.app", isDirectory: true)
        try FileManager.default.createDirectory(at: writableApp, withIntermediateDirectories: true)

        let cachesDir = tempDir.appendingPathComponent("Caches", isDirectory: true)
        let installer = UpdateInstaller(appBundleURL: writableApp, cachesRootURL: cachesDir)
        XCTAssertEqual(installer.checkInstallability(), .installable(appURL: writableApp.standardizedFileURL))

        let staleDir = cachesDir.appendingPathComponent("Updates/old-attempt", isDirectory: true)
        try FileManager.default.createDirectory(at: staleDir, withIntermediateDirectories: true)
        XCTAssertTrue(FileManager.default.fileExists(atPath: staleDir.path))
        installer.pruneStaleStagingDirectories()
        XCTAssertFalse(FileManager.default.fileExists(atPath: staleDir.path))

        let dmgApp = URL(fileURLWithPath: "/Volumes/Maskerade/Maskerade.app")
        let dmgInstaller = UpdateInstaller(appBundleURL: dmgApp, cachesRootURL: cachesDir)
        if case .requiresManualInstall = dmgInstaller.checkInstallability() {
            // Expected
        } else {
            XCTFail("Expected mounted DMG path to require manual install")
        }

        let translocatedApp = URL(fileURLWithPath: "/private/var/folders/xx/T/AppTranslocation/ABC/d/Maskerade.app")
        let translocatedInstaller = UpdateInstaller(appBundleURL: translocatedApp, cachesRootURL: cachesDir)
        if case .requiresManualInstall = translocatedInstaller.checkInstallability() {
            // Expected
        } else {
            XCTFail("Expected translocated app path to require manual install")
        }
    }

    private func makeFakeAppBundle(bundleID: String, version: String, build: String) throws -> URL {
        let appURL = tempDir.appendingPathComponent("Maskerade-\(UUID().uuidString).app", isDirectory: true)
        let contentsURL = appURL.appendingPathComponent("Contents", isDirectory: true)
        try FileManager.default.createDirectory(at: contentsURL, withIntermediateDirectories: true)

        let plist: [String: Any] = [
            "CFBundleIdentifier": bundleID,
            "CFBundleShortVersionString": version,
            "CFBundleVersion": build,
        ]
        let data = try PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0)
        try data.write(to: contentsURL.appendingPathComponent("Info.plist"))
        return appURL
    }
}
