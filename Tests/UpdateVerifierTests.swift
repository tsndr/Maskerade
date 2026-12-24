import CryptoKit
import Foundation
import Security
import XCTest
@testable import Maskerade

final class UpdateVerifierTests: XCTestCase {
    private var tempDir: URL!
    private static let supportedOS = OperatingSystemVersion(majorVersion: 26, minorVersion: 0, patchVersion: 0)
    private let validIdentity = UpdateIdentity(bundleIdentifier: "dev.tsndr.maskerade", teamIdentifier: "AB12CD34EF")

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

        let expectedHex = SHA256.hash(data: payload).hexString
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

    func testVerifySHA256MultiChunkFile() throws {
        let verifier = UpdateVerifier()
        let fileURL = tempDir.appendingPathComponent("large.dmg")
        var payload = Data(count: 2_200_000)
        for i in stride(from: 0, to: payload.count, by: 4096) {
            payload[i] = UInt8(truncatingIfNeeded: i / 4096)
        }
        try payload.write(to: fileURL)

        let expectedHex = SHA256.hash(data: payload).hexString
        XCTAssertNoThrow(try verifier.verifySHA256(fileURL: fileURL, expectedHex: expectedHex))

        // Flip a single byte past the 1 MiB chunk boundary.
        payload[1_500_000] ^= 0xFF
        try payload.write(to: fileURL)
        XCTAssertThrowsError(try verifier.verifySHA256(fileURL: fileURL, expectedHex: expectedHex)) { error in
            if case .checksumMismatch = error as? UpdateVerificationError {
                // Expected
            } else {
                XCTFail("Expected checksumMismatch, got \(error)")
            }
        }
    }

    func testVerifySignedBundleMetadataEnforcesVersionBuildMinOSAndNoDowngrade() throws {
        let verifier = UpdateVerifier(osVersionProvider: { Self.supportedOS })
        let appURL = try makeFakeAppBundle(
            bundleID: "dev.tsndr.maskerade",
            version: "1.2.0",
            build: "42",
            minimumSystemVersion: "26.0"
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

        let olderOS = OperatingSystemVersion(majorVersion: 25, minorVersion: 4, patchVersion: 0)
        XCTAssertThrowsError(
            try verifier.verifySignedBundleMetadata(
                at: appURL,
                expectedBundleIdentifier: "dev.tsndr.maskerade",
                expectedVersion: SemanticVersion(major: 1, minor: 2, patch: 0),
                expectedBuild: 42,
                current: current,
                osVersion: olderOS
            )
        ) { error in
            XCTAssertEqual(
                error as? UpdateVerificationError,
                .unsupportedSystemVersion(required: "26.0", current: "25.4")
            )
        }
    }

    func testVerifySignedBundleMetadataRejectsCorruptAndIncompleteInfoPlist() throws {
        let verifier = UpdateVerifier(osVersionProvider: { Self.supportedOS })
        let current = AppVersionInfo(version: SemanticVersion(major: 1, minor: 0, patch: 0), build: 1)

        let corruptApp = tempDir.appendingPathComponent("Corrupt.app", isDirectory: true)
        let contentsDir = corruptApp.appendingPathComponent("Contents", isDirectory: true)
        try FileManager.default.createDirectory(at: contentsDir, withIntermediateDirectories: true)
        try Data("not a valid plist".utf8).write(to: contentsDir.appendingPathComponent("Info.plist"))

        XCTAssertThrowsError(
            try verifier.verifySignedBundleMetadata(
                at: corruptApp,
                expectedBundleIdentifier: "dev.tsndr.maskerade",
                expectedVersion: SemanticVersion(major: 1, minor: 2, patch: 0),
                expectedBuild: 42,
                current: current
            )
        ) { error in
            XCTAssertEqual(error as? UpdateVerificationError, .bundleInfoUnreadable)
        }

        let missingMinOSInfo = SealedBundleInfo(
            bundleIdentifier: "dev.tsndr.maskerade",
            shortVersionString: "1.2.0",
            buildString: "42",
            minimumSystemVersion: nil
        )
        XCTAssertThrowsError(
            try verifier.verifySignedBundleMetadata(
                info: missingMinOSInfo,
                expectedBundleIdentifier: "dev.tsndr.maskerade",
                expectedVersion: SemanticVersion(major: 1, minor: 2, patch: 0),
                expectedBuild: 42,
                current: current,
                osVersion: Self.supportedOS
            )
        ) { error in
            XCTAssertEqual(error as? UpdateVerificationError, .bundleInfoUnreadable)
        }
    }

    func testVerifyAppBundleRejectsSymlinkAndNonDirectory() throws {
        let verifier = UpdateVerifier(
            osVersionProvider: { Self.supportedOS },
            codeSignatureVerifier: { _, _ in
                SealedBundleInfo(
                    bundleIdentifier: "dev.tsndr.maskerade",
                    shortVersionString: "1.2.0",
                    buildString: "42",
                    minimumSystemVersion: "26.0"
                )
            },
            gatekeeperAssessor: { _ in }
        )
        let current = AppVersionInfo(version: SemanticVersion(major: 1, minor: 0, patch: 0), build: 1)

        let realApp = try makeFakeAppBundle(bundleID: "dev.tsndr.maskerade", version: "1.2.0", build: "42", minimumSystemVersion: "26.0")
        let symlinkApp = tempDir.appendingPathComponent("Linked.app")
        try FileManager.default.createSymbolicLink(at: symlinkApp, withDestinationURL: realApp)

        XCTAssertThrowsError(
            try verifier.verifyAppBundle(
                at: symlinkApp,
                expectedVersion: SemanticVersion(major: 1, minor: 2, patch: 0),
                expectedBuild: 42,
                current: current,
                expectedIdentity: validIdentity
            )
        ) { error in
            XCTAssertEqual(error as? UpdateVerificationError, .invalidBundleStructure)
        }

        let fileApp = tempDir.appendingPathComponent("NotADir.app")
        try Data("not a bundle".utf8).write(to: fileApp)
        XCTAssertThrowsError(
            try verifier.verifyAppBundle(
                at: fileApp,
                expectedVersion: SemanticVersion(major: 1, minor: 2, patch: 0),
                expectedBuild: 42,
                current: current,
                expectedIdentity: validIdentity
            )
        ) { error in
            XCTAssertEqual(error as? UpdateVerificationError, .invalidBundleStructure)
        }
    }

    func testVerifyAppBundleEnforcesGatekeeperAndUsesSealedPlist() throws {
        let current = AppVersionInfo(version: SemanticVersion(major: 1, minor: 0, patch: 0), build: 1)
        let emptyAppDir = tempDir.appendingPathComponent("EmptyOnDisk.app", isDirectory: true)
        try FileManager.default.createDirectory(at: emptyAppDir, withIntermediateDirectories: true)

        let validSealed = SealedBundleInfo(
            bundleIdentifier: "dev.tsndr.maskerade",
            shortVersionString: "1.2.0",
            buildString: "42",
            minimumSystemVersion: "26.0"
        )

        // Gatekeeper failure is surfaced even when code signature succeeds.
        let rejectingVerifier = UpdateVerifier(
            osVersionProvider: { Self.supportedOS },
            codeSignatureVerifier: { _, _ in validSealed },
            gatekeeperAssessor: { _ in
                throw UpdateVerificationError.gatekeeperRejected("unnotarized")
            }
        )
        XCTAssertThrowsError(
            try rejectingVerifier.verifyAppBundle(
                at: emptyAppDir,
                expectedVersion: SemanticVersion(major: 1, minor: 2, patch: 0),
                expectedBuild: 42,
                current: current,
                expectedIdentity: validIdentity
            )
        ) { error in
            XCTAssertEqual(error as? UpdateVerificationError, .gatekeeperRejected("unnotarized"))
        }

        // Succeeds from sealed Info.plist even when no on-disk Info.plist exists (proves TOCTOU closure).
        let acceptingVerifier = UpdateVerifier(
            osVersionProvider: { Self.supportedOS },
            codeSignatureVerifier: { _, _ in validSealed },
            gatekeeperAssessor: { _ in }
        )
        XCTAssertNoThrow(
            try acceptingVerifier.verifyAppBundle(
                at: emptyAppDir,
                expectedVersion: SemanticVersion(major: 1, minor: 2, patch: 0),
                expectedBuild: 42,
                current: current,
                expectedIdentity: validIdentity
            )
        )
    }

    func testValidateSigningFlagsAndEntitlements() throws {
        let verifier = UpdateVerifier()
        let runtimeFlag = SecCodeSignatureFlags.runtime.rawValue

        XCTAssertThrowsError(
            try verifier.validateSigningFlagsAndEntitlements(codeFlags: 0, entitlements: nil)
        ) { error in
            XCTAssertEqual(error as? UpdateVerificationError, .missingHardenedRuntime)
        }

        XCTAssertNoThrow(
            try verifier.validateSigningFlagsAndEntitlements(codeFlags: runtimeFlag, entitlements: nil)
        )
        XCTAssertNoThrow(
            try verifier.validateSigningFlagsAndEntitlements(
                codeFlags: runtimeFlag,
                entitlements: ["com.apple.security.get-task-allow": false]
            )
        )

        for key in UpdateVerifier.disallowedEntitlements {
            XCTAssertThrowsError(
                try verifier.validateSigningFlagsAndEntitlements(
                    codeFlags: runtimeFlag,
                    entitlements: [key: true]
                ),
                "Expected disallowedEntitlement for \(key)"
            ) { error in
                XCTAssertEqual(error as? UpdateVerificationError, .disallowedEntitlement)
            }
        }
    }

    func testMakeDeveloperIDRequirementRejectsInjection() throws {
        let verifier = UpdateVerifier()

        XCTAssertNoThrow(
            try verifier.makeDeveloperIDRequirement(
                bundleIdentifier: "dev.tsndr.maskerade",
                teamIdentifier: "AB12CD34EF"
            )
        )
        XCTAssertNoThrow(
            try verifier.makeDeveloperIDDMGRequirement(teamIdentifier: "AB12CD34EF")
        )

        let badBundleIDs = [
            "",
            "dev.tsndr.maskerade\" or always",
            "dev.tsndr maskerade",
            "dev.tsndr/maskerade",
        ]
        for badID in badBundleIDs {
            XCTAssertThrowsError(
                try verifier.makeDeveloperIDRequirement(
                    bundleIdentifier: badID,
                    teamIdentifier: "AB12CD34EF"
                )
            ) { error in
                XCTAssertEqual(error as? UpdateVerificationError, .invalidTeamIdentifier)
            }
        }

        let badTeamIDs = [
            "AB12\"D34EF",
            "AB12CD34E",
            "ab12cd34ef",
        ]
        for badTeam in badTeamIDs {
            XCTAssertThrowsError(
                try verifier.makeDeveloperIDRequirement(
                    bundleIdentifier: "dev.tsndr.maskerade",
                    teamIdentifier: badTeam
                )
            ) { error in
                XCTAssertEqual(error as? UpdateVerificationError, .invalidTeamIdentifier)
            }
            XCTAssertThrowsError(
                try verifier.makeDeveloperIDDMGRequirement(teamIdentifier: badTeam)
            ) { error in
                XCTAssertEqual(error as? UpdateVerificationError, .invalidTeamIdentifier)
            }
        }
    }

    func testValidateSpctlOutputRequiresNotarizedDeveloperID() {
        let validOutput = ProcessOutput(
            terminationStatus: 0,
            stdout: Data(),
            stderr: Data("/tmp/Maskerade.app: accepted\nsource=Notarized Developer ID\norigin=Developer ID Application: Test\n".utf8),
            timedOut: false
        )
        XCTAssertNoThrow(try UpdateVerifier.validateSpctlOutput(validOutput))

        let unnotarizedOutput = ProcessOutput(
            terminationStatus: 0,
            stdout: Data(),
            stderr: Data("/tmp/Maskerade.app: accepted\nsource=Developer ID\n".utf8),
            timedOut: false
        )
        XCTAssertThrowsError(try UpdateVerifier.validateSpctlOutput(unnotarizedOutput)) { error in
            if case .gatekeeperRejected = error as? UpdateVerificationError {
                // Expected
            } else {
                XCTFail("Expected gatekeeperRejected")
            }
        }

        let rejectedOutput = ProcessOutput(
            terminationStatus: 3,
            stdout: Data(),
            stderr: Data("/tmp/Maskerade.app: rejected\n".utf8),
            timedOut: false
        )
        XCTAssertThrowsError(try UpdateVerifier.validateSpctlOutput(rejectedOutput)) { error in
            XCTAssertEqual(error as? UpdateVerificationError, .gatekeeperRejected("/tmp/Maskerade.app: rejected"))
        }
    }

    func testVerifyDMGSignatureRejectsUnsignedFileAndSymlink() throws {
        let verifier = UpdateVerifier()
        let unsignedDMG = tempDir.appendingPathComponent("unsigned.dmg")
        try Data("not a signed dmg".utf8).write(to: unsignedDMG)

        XCTAssertThrowsError(
            try verifier.verifyDMGSignature(at: unsignedDMG, expectedIdentity: validIdentity)
        ) { error in
            if case .codeSignatureInvalid = error as? UpdateVerificationError {
                // Expected
            } else {
                XCTFail("Expected codeSignatureInvalid, got \(error)")
            }
        }

        let symlinkDMG = tempDir.appendingPathComponent("link.dmg")
        try FileManager.default.createSymbolicLink(at: symlinkDMG, withDestinationURL: unsignedDMG)
        XCTAssertThrowsError(
            try verifier.verifyDMGSignature(at: symlinkDMG, expectedIdentity: validIdentity)
        ) { error in
            XCTAssertEqual(error as? UpdateVerificationError, .unreadableFile)
        }
    }

    private func makeFakeAppBundle(
        bundleID: String,
        version: String,
        build: String,
        minimumSystemVersion: String
    ) throws -> URL {
        let appURL = tempDir.appendingPathComponent("Maskerade-\(UUID().uuidString).app", isDirectory: true)
        let contentsURL = appURL.appendingPathComponent("Contents", isDirectory: true)
        try FileManager.default.createDirectory(at: contentsURL, withIntermediateDirectories: true)

        let plist: [String: Any] = [
            "CFBundleIdentifier": bundleID,
            "CFBundleShortVersionString": version,
            "CFBundleVersion": build,
            "LSMinimumSystemVersion": minimumSystemVersion,
        ]
        let data = try PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0)
        try data.write(to: contentsURL.appendingPathComponent("Info.plist"))
        return appURL
    }
}
