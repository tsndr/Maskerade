import CryptoKit
import Foundation
import Security

struct UpdateIdentity: Equatable, Sendable {
    let bundleIdentifier: String
    let teamIdentifier: String

    static func isValidTeamIdentifier(_ value: String) -> Bool {
        guard value.utf8.count == 10 else { return false }
        return value.utf8.allSatisfy { byte in
            (byte >= 48 && byte <= 57) || (byte >= 65 && byte <= 90)
        }
    }
}

enum UpdateVerificationError: LocalizedError, Equatable, Sendable {
    case unreadableFile
    case checksumMismatch(expected: String, actual: String)
    case invalidBundleStructure
    case invalidTeamIdentifier
    case codeSignatureInvalid(String)
    case missingHardenedRuntime
    case disallowedEntitlement
    case gatekeeperRejected(String)
    case bundleInfoUnreadable
    case bundleIdentifierMismatch(expected: String, actual: String)
    case versionMismatch(expected: String, actual: String)
    case buildMismatch(expected: Int, actual: Int)
    case downgradeBlocked

    var errorDescription: String? {
        switch self {
        case .unreadableFile:
            return "Could not read the downloaded update file."
        case .checksumMismatch:
            return "The downloaded update failed SHA-256 integrity verification."
        case .invalidBundleStructure:
            return "The downloaded update did not contain a valid application bundle."
        case .invalidTeamIdentifier:
            return "Could not verify the signing team identifier."
        case let .codeSignatureInvalid(detail):
            return "Code signature verification failed: \(detail)"
        case .missingHardenedRuntime:
            return "The downloaded update is missing Hardened Runtime protection."
        case .disallowedEntitlement:
            return "The downloaded update contains a disallowed debug entitlement."
        case let .gatekeeperRejected(detail):
            return "Apple notarization verification failed: \(detail)"
        case .bundleInfoUnreadable:
            return "Could not read version metadata from the downloaded update."
        case let .bundleIdentifierMismatch(expected, actual):
            return "Bundle identifier mismatch (expected \(expected), got \(actual))."
        case let .versionMismatch(expected, actual):
            return "Signed version mismatch (expected \(expected), got \(actual))."
        case let .buildMismatch(expected, actual):
            return "Signed build mismatch (expected \(expected), got \(actual))."
        case .downgradeBlocked:
            return "The downloaded update is not newer than the installed version."
        }
    }
}

protocol UpdateVerifying: Sendable {
    func currentAppIdentity() -> UpdateIdentity?
    func verifySHA256(fileURL: URL, expectedHex: String) throws
    func verifyAppBundle(
        at appURL: URL,
        expectedVersion: SemanticVersion,
        expectedBuild: Int,
        current: AppVersionInfo,
        expectedIdentity: UpdateIdentity
    ) throws
}

struct UpdateVerifier: UpdateVerifying {
    private static let developerIDBaseRequirement =
        "anchor apple generic and certificate 1[field.1.2.840.113635.100.6.2.6] and certificate leaf[field.1.2.840.113635.100.6.1.13]"

    private let expectedBundleIdentifier: String
    private let gatekeeperAssessor: @Sendable (URL) throws -> Void

    init(
        expectedBundleIdentifier: String = Bundle.main.bundleIdentifier ?? "dev.tsndr.maskerade",
        gatekeeperAssessor: @escaping @Sendable (URL) throws -> Void = UpdateVerifier.assessWithSpctl
    ) {
        self.expectedBundleIdentifier = expectedBundleIdentifier
        self.gatekeeperAssessor = gatekeeperAssessor
    }

    func currentAppIdentity() -> UpdateIdentity? {
        var selfCode: SecCode?
        guard SecCodeCopySelf([], &selfCode) == errSecSuccess, let selfCode else {
            return nil
        }

        var staticCode: SecStaticCode?
        guard SecCodeCopyStaticCode(selfCode, [], &staticCode) == errSecSuccess, let staticCode else {
            return nil
        }

        var rawInfo: CFDictionary?
        let infoFlags = SecCSFlags(rawValue: kSecCSSigningInformation)
        guard SecCodeCopySigningInformation(staticCode, infoFlags, &rawInfo) == errSecSuccess,
              let info = rawInfo as? [String: Any],
              let bundleID = info[kSecCodeInfoIdentifier as String] as? String,
              bundleID == expectedBundleIdentifier,
              let teamID = info[kSecCodeInfoTeamIdentifier as String] as? String,
              UpdateIdentity.isValidTeamIdentifier(teamID)
        else {
            return nil
        }

        guard let requirement = try? makeDeveloperIDRequirement(
            bundleIdentifier: bundleID,
            teamIdentifier: teamID
        ) else {
            return nil
        }

        let checkStatus = SecStaticCodeCheckValidity(
            staticCode,
            SecCSFlags(rawValue: kSecCSStrictValidate),
            requirement
        )
        guard checkStatus == errSecSuccess else {
            return nil
        }

        return UpdateIdentity(bundleIdentifier: bundleID, teamIdentifier: teamID)
    }

    func verifySHA256(fileURL: URL, expectedHex: String) throws {
        guard UpdateManifestValidator.isValidLowercaseSHA256(expectedHex) else {
            throw UpdateVerificationError.checksumMismatch(expected: expectedHex, actual: "")
        }

        let actualHex = try computeSHA256Hex(of: fileURL)
        guard constantTimeEquals(actualHex, expectedHex) else {
            throw UpdateVerificationError.checksumMismatch(expected: expectedHex, actual: actualHex)
        }
    }

    func verifyAppBundle(
        at appURL: URL,
        expectedVersion: SemanticVersion,
        expectedBuild: Int,
        current: AppVersionInfo,
        expectedIdentity: UpdateIdentity
    ) throws {
        guard let values = try? appURL.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey]),
              values.isDirectory == true,
              values.isSymbolicLink == false
        else {
            throw UpdateVerificationError.invalidBundleStructure
        }

        try verifyCodeSignature(at: appURL, expectedIdentity: expectedIdentity)
        try gatekeeperAssessor(appURL)
        try verifySignedBundleMetadata(
            at: appURL,
            expectedBundleIdentifier: expectedIdentity.bundleIdentifier,
            expectedVersion: expectedVersion,
            expectedBuild: expectedBuild,
            current: current
        )
    }

    func verifySignedBundleMetadata(
        at appURL: URL,
        expectedBundleIdentifier: String,
        expectedVersion: SemanticVersion,
        expectedBuild: Int,
        current: AppVersionInfo
    ) throws {
        let infoPlistURL = appURL.appendingPathComponent("Contents/Info.plist", isDirectory: false)
        guard let plistData = try? Data(contentsOf: infoPlistURL),
              let plist = try? PropertyListSerialization.propertyList(from: plistData, format: nil) as? [String: Any],
              let bundleID = plist["CFBundleIdentifier"] as? String,
              let versionString = plist["CFBundleShortVersionString"] as? String,
              let buildString = plist["CFBundleVersion"] as? String
        else {
            throw UpdateVerificationError.bundleInfoUnreadable
        }

        guard bundleID == expectedBundleIdentifier else {
            throw UpdateVerificationError.bundleIdentifierMismatch(
                expected: expectedBundleIdentifier,
                actual: bundleID
            )
        }

        guard let actualVersion = SemanticVersion(strict: versionString) else {
            throw UpdateVerificationError.versionMismatch(
                expected: expectedVersion.description,
                actual: versionString
            )
        }
        guard actualVersion == expectedVersion else {
            throw UpdateVerificationError.versionMismatch(
                expected: expectedVersion.description,
                actual: actualVersion.description
            )
        }

        guard let actualBuild = Int(buildString) else {
            throw UpdateVerificationError.bundleInfoUnreadable
        }
        guard actualBuild == expectedBuild else {
            throw UpdateVerificationError.buildMismatch(expected: expectedBuild, actual: actualBuild)
        }

        guard UpdateManifestValidator.isNewer(
            candidateVersion: actualVersion,
            candidateBuild: actualBuild,
            than: current
        ) else {
            throw UpdateVerificationError.downgradeBlocked
        }
    }

    func computeSHA256Hex(of fileURL: URL) throws -> String {
        let handle: FileHandle
        do {
            handle = try FileHandle(forReadingFrom: fileURL)
        } catch {
            throw UpdateVerificationError.unreadableFile
        }
        defer {
            try? handle.close()
        }

        var hasher = SHA256()
        while true {
            let shouldContinue: Bool = try autoreleasepool {
                let chunk: Data?
                do {
                    chunk = try handle.read(upToCount: 1_048_576)
                } catch {
                    throw UpdateVerificationError.unreadableFile
                }
                guard let chunk, !chunk.isEmpty else {
                    return false
                }
                hasher.update(data: chunk)
                return true
            }
            if !shouldContinue {
                break
            }
        }

        let digest = hasher.finalize()
        return digest.map { String(format: "%02x", $0) }.joined()
    }

    private func verifyCodeSignature(at appURL: URL, expectedIdentity: UpdateIdentity) throws {
        let requirement = try makeDeveloperIDRequirement(
            bundleIdentifier: expectedIdentity.bundleIdentifier,
            teamIdentifier: expectedIdentity.teamIdentifier
        )

        var staticCode: SecStaticCode?
        let createStatus = SecStaticCodeCreateWithPath(appURL as CFURL, [], &staticCode)
        guard createStatus == errSecSuccess, let staticCode else {
            throw UpdateVerificationError.codeSignatureInvalid("status \(createStatus)")
        }

        var cfError: Unmanaged<CFError>?
        let validationFlags = SecCSFlags(
            rawValue: kSecCSCheckAllArchitectures | kSecCSCheckNestedCode | kSecCSStrictValidate
        )
        let validStatus = SecStaticCodeCheckValidityWithErrors(
            staticCode,
            validationFlags,
            requirement,
            &cfError
        )
        guard validStatus == errSecSuccess else {
            let detail = (cfError?.takeRetainedValue() as Error?)?.localizedDescription ?? "status \(validStatus)"
            throw UpdateVerificationError.codeSignatureInvalid(detail)
        }

        var rawInfo: CFDictionary?
        let infoFlags = SecCSFlags(rawValue: kSecCSSigningInformation)
        guard SecCodeCopySigningInformation(staticCode, infoFlags, &rawInfo) == errSecSuccess,
              let info = rawInfo as? [String: Any]
        else {
            throw UpdateVerificationError.codeSignatureInvalid("could not inspect signing metadata")
        }

        let codeFlags = (info[kSecCodeInfoFlags as String] as? NSNumber)?.uint32Value ?? 0
        guard (codeFlags & SecCodeSignatureFlags.runtime.rawValue) != 0 else {
            throw UpdateVerificationError.missingHardenedRuntime
        }

        if let entitlements = info[kSecCodeInfoEntitlementsDict as String] as? [String: Any],
           let getTaskAllow = entitlements["com.apple.security.get-task-allow"] as? Bool,
           getTaskAllow
        {
            throw UpdateVerificationError.disallowedEntitlement
        }
    }

    private func makeDeveloperIDRequirement(
        bundleIdentifier: String,
        teamIdentifier: String
    ) throws -> SecRequirement {
        guard UpdateIdentity.isValidTeamIdentifier(teamIdentifier),
              !bundleIdentifier.isEmpty,
              bundleIdentifier.utf8.allSatisfy({ byte in
                  (byte >= 48 && byte <= 57)
                      || (byte >= 65 && byte <= 90)
                      || (byte >= 97 && byte <= 122)
                      || byte == 46 || byte == 45
              })
        else {
            throw UpdateVerificationError.invalidTeamIdentifier
        }

        let requirementString =
            "identifier \"\(bundleIdentifier)\" and \(Self.developerIDBaseRequirement) and certificate leaf[subject.OU] = \"\(teamIdentifier)\""

        var requirement: SecRequirement?
        let status = SecRequirementCreateWithString(requirementString as CFString, [], &requirement)
        guard status == errSecSuccess, let requirement else {
            throw UpdateVerificationError.codeSignatureInvalid("requirement build failed (\(status))")
        }
        return requirement
    }

    private func constantTimeEquals(_ lhs: String, _ rhs: String) -> Bool {
        let lhsBytes = Array(lhs.utf8)
        let rhsBytes = Array(rhs.utf8)
        guard lhsBytes.count == rhsBytes.count else { return false }
        var diff: UInt8 = 0
        for (a, b) in zip(lhsBytes, rhsBytes) {
            diff |= a ^ b
        }
        return diff == 0
    }

    static func assessWithSpctl(appURL: URL) throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/sbin/spctl")
        process.arguments = ["--assess", "--type", "exec", appURL.path]

        let errPipe = Pipe()
        process.standardOutput = FileHandle.nullDevice
        process.standardError = errPipe

        do {
            try process.run()
        } catch {
            throw UpdateVerificationError.gatekeeperRejected(error.localizedDescription)
        }
        process.waitUntilExit()

        guard process.terminationStatus == 0 else {
            let errData = errPipe.fileHandleForReading.readDataToEndOfFile()
            let errText = String(data: errData, encoding: .utf8)?
                .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            throw UpdateVerificationError.gatekeeperRejected(
                errText.isEmpty ? "exit \(process.terminationStatus)" : errText
            )
        }
    }
}
