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

struct SealedBundleInfo: Equatable, Sendable {
    let bundleIdentifier: String?
    let shortVersionString: String?
    let buildString: String?
    let minimumSystemVersion: String?

    init(
        bundleIdentifier: String?,
        shortVersionString: String?,
        buildString: String?,
        minimumSystemVersion: String?
    ) {
        self.bundleIdentifier = bundleIdentifier
        self.shortVersionString = shortVersionString
        self.buildString = buildString
        self.minimumSystemVersion = minimumSystemVersion
    }

    init(plist: [String: Any]) {
        self.bundleIdentifier = plist["CFBundleIdentifier"] as? String
        self.shortVersionString = plist["CFBundleShortVersionString"] as? String
        self.buildString = plist["CFBundleVersion"] as? String
        self.minimumSystemVersion = plist["LSMinimumSystemVersion"] as? String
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
    case unsupportedSystemVersion(required: String, current: String)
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
            return "The downloaded update contains a disallowed entitlement."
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
        case let .unsupportedSystemVersion(required, current):
            return "Update requires macOS \(required) or newer (current: \(current))."
        case .downgradeBlocked:
            return "The downloaded update is not newer than the installed version."
        }
    }
}

protocol UpdateVerifying: Sendable {
    func currentAppIdentity() -> UpdateIdentity?
    func verifySHA256(fileURL: URL, expectedHex: String) throws
    func verifyDMGSignature(at dmgURL: URL, expectedIdentity: UpdateIdentity) throws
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

    static let disallowedEntitlements: Set<String> = [
        "com.apple.security.get-task-allow",
        "com.apple.security.cs.allow-dyld-environment-variables",
        "com.apple.security.cs.disable-library-validation",
        "com.apple.security.cs.allow-unsigned-executable-memory",
        "com.apple.security.cs.allow-jit",
        "com.apple.security.cs.debugger",
    ]

    private let expectedBundleIdentifier: String
    private let osVersionProvider: @Sendable () -> OperatingSystemVersion
    private let codeSignatureVerifier: (@Sendable (URL, UpdateIdentity) throws -> SealedBundleInfo)?
    private let gatekeeperAssessor: @Sendable (URL) throws -> Void

    init(
        expectedBundleIdentifier: String = Bundle.main.bundleIdentifier ?? AppPaths.defaultBundleIdentifier,
        osVersionProvider: @escaping @Sendable () -> OperatingSystemVersion = {
            ProcessInfo.processInfo.operatingSystemVersion
        },
        codeSignatureVerifier: (@Sendable (URL, UpdateIdentity) throws -> SealedBundleInfo)? = nil,
        gatekeeperAssessor: @escaping @Sendable (URL) throws -> Void = UpdateVerifier.assessWithSpctl
    ) {
        self.expectedBundleIdentifier = expectedBundleIdentifier
        self.osVersionProvider = osVersionProvider
        self.codeSignatureVerifier = codeSignatureVerifier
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
            Log.updates.error("Update verification rejected invalid expected SHA-256 format")
            throw UpdateVerificationError.checksumMismatch(expected: expectedHex, actual: "")
        }

        let actualHex = try computeSHA256Hex(of: fileURL)
        guard constantTimeEquals(actualHex, expectedHex) else {
            Log.updates.error("Update SHA-256 mismatch")
            throw UpdateVerificationError.checksumMismatch(expected: expectedHex, actual: actualHex)
        }
    }

    func verifyDMGSignature(at dmgURL: URL, expectedIdentity: UpdateIdentity) throws {
        guard let values = try? dmgURL.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey]),
              values.isRegularFile == true,
              values.isSymbolicLink == false
        else {
            Log.updates.error("DMG signature check rejected non-regular file or symlink")
            throw UpdateVerificationError.unreadableFile
        }

        let requirement = try makeDeveloperIDDMGRequirement(teamIdentifier: expectedIdentity.teamIdentifier)

        var staticCode: SecStaticCode?
        let createStatus = SecStaticCodeCreateWithPath(dmgURL as CFURL, [], &staticCode)
        guard createStatus == errSecSuccess, let staticCode else {
            Log.updates.error("DMG SecStaticCodeCreateWithPath failed: \(createStatus, privacy: .public)")
            throw UpdateVerificationError.codeSignatureInvalid("status \(createStatus)")
        }

        var cfError: Unmanaged<CFError>?
        let validStatus = SecStaticCodeCheckValidityWithErrors(
            staticCode,
            SecCSFlags(rawValue: kSecCSStrictValidate),
            requirement,
            &cfError
        )
        guard validStatus == errSecSuccess else {
            let detail = (cfError?.takeRetainedValue() as Error?)?.localizedDescription ?? "status \(validStatus)"
            Log.updates.error("DMG signature verification failed: \(detail, privacy: .public)")
            throw UpdateVerificationError.codeSignatureInvalid(detail)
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
            Log.updates.error("Update app bundle structure invalid")
            throw UpdateVerificationError.invalidBundleStructure
        }

        let sealedInfo: SealedBundleInfo
        if let codeSignatureVerifier {
            sealedInfo = try codeSignatureVerifier(appURL, expectedIdentity)
        } else {
            sealedInfo = try verifyCodeSignature(at: appURL, expectedIdentity: expectedIdentity)
        }

        try gatekeeperAssessor(appURL)

        try verifySignedBundleMetadata(
            info: sealedInfo,
            expectedBundleIdentifier: expectedIdentity.bundleIdentifier,
            expectedVersion: expectedVersion,
            expectedBuild: expectedBuild,
            current: current,
            osVersion: osVersionProvider()
        )
    }

    func verifySignedBundleMetadata(
        at appURL: URL,
        expectedBundleIdentifier: String,
        expectedVersion: SemanticVersion,
        expectedBuild: Int,
        current: AppVersionInfo,
        osVersion: OperatingSystemVersion? = nil
    ) throws {
        let infoPlistURL = appURL.appendingPathComponent("Contents/Info.plist", isDirectory: false)
        guard let plistData = try? Data(contentsOf: infoPlistURL),
              let plist = try? PropertyListSerialization.propertyList(from: plistData, format: nil) as? [String: Any]
        else {
            Log.updates.error("Could not parse Info.plist from update bundle")
            throw UpdateVerificationError.bundleInfoUnreadable
        }

        try verifySignedBundleMetadata(
            info: SealedBundleInfo(plist: plist),
            expectedBundleIdentifier: expectedBundleIdentifier,
            expectedVersion: expectedVersion,
            expectedBuild: expectedBuild,
            current: current,
            osVersion: osVersion ?? osVersionProvider()
        )
    }

    func verifySignedBundleMetadata(
        info: SealedBundleInfo,
        expectedBundleIdentifier: String,
        expectedVersion: SemanticVersion,
        expectedBuild: Int,
        current: AppVersionInfo,
        osVersion: OperatingSystemVersion
    ) throws {
        guard let bundleID = info.bundleIdentifier,
              let versionString = info.shortVersionString,
              let buildString = info.buildString,
              let minOSString = info.minimumSystemVersion,
              let requiredOS = SystemVersion(raw: minOSString)
        else {
            Log.updates.error("Sealed Info.plist missing required fields")
            throw UpdateVerificationError.bundleInfoUnreadable
        }

        guard bundleID == expectedBundleIdentifier else {
            Log.updates.error("Bundle identifier mismatch: \(bundleID, privacy: .public)")
            throw UpdateVerificationError.bundleIdentifierMismatch(
                expected: expectedBundleIdentifier,
                actual: bundleID
            )
        }

        guard let actualVersion = SemanticVersion(strict: versionString) else {
            Log.updates.error("Invalid bundle version string: \(versionString, privacy: .public)")
            throw UpdateVerificationError.versionMismatch(
                expected: expectedVersion.description,
                actual: versionString
            )
        }
        guard actualVersion == expectedVersion else {
            Log.updates.error("Signed version mismatch: \(actualVersion.description, privacy: .public)")
            throw UpdateVerificationError.versionMismatch(
                expected: expectedVersion.description,
                actual: actualVersion.description
            )
        }

        guard let actualBuild = Int(buildString) else {
            Log.updates.error("Invalid bundle build string: \(buildString, privacy: .public)")
            throw UpdateVerificationError.bundleInfoUnreadable
        }
        guard actualBuild == expectedBuild else {
            Log.updates.error("Signed build mismatch: \(actualBuild, privacy: .public)")
            throw UpdateVerificationError.buildMismatch(expected: expectedBuild, actual: actualBuild)
        }

        let currentOS = SystemVersion(operatingSystemVersion: osVersion)
        guard currentOS >= requiredOS else {
            Log.updates.error("Update requires macOS \(requiredOS.description, privacy: .public), current is \(currentOS.description, privacy: .public)")
            throw UpdateVerificationError.unsupportedSystemVersion(
                required: requiredOS.description,
                current: currentOS.description
            )
        }

        guard UpdateManifestValidator.isNewer(
            candidateVersion: actualVersion,
            candidateBuild: actualBuild,
            than: current
        ) else {
            Log.updates.error("Blocked update downgrade attempt")
            throw UpdateVerificationError.downgradeBlocked
        }
    }

    func computeSHA256Hex(of fileURL: URL) throws -> String {
        do {
            return try FileSystem.sha256(of: fileURL).digestHex
        } catch {
            Log.updates.error("Failed reading file for SHA-256: \(error.localizedDescription, privacy: .public)")
            throw UpdateVerificationError.unreadableFile
        }
    }

    func validateSigningFlagsAndEntitlements(
        codeFlags: UInt32,
        entitlements: [String: Any]?
    ) throws {
        guard (codeFlags & SecCodeSignatureFlags.runtime.rawValue) != 0 else {
            Log.updates.error("Update missing Hardened Runtime flag")
            throw UpdateVerificationError.missingHardenedRuntime
        }

        if let entitlements {
            for key in Self.disallowedEntitlements {
                if let boolValue = entitlements[key] as? Bool, boolValue {
                    Log.updates.error("Update contains disallowed entitlement: \(key, privacy: .public)")
                    throw UpdateVerificationError.disallowedEntitlement
                }
                if let numberValue = entitlements[key] as? NSNumber, numberValue.boolValue {
                    Log.updates.error("Update contains disallowed entitlement: \(key, privacy: .public)")
                    throw UpdateVerificationError.disallowedEntitlement
                }
            }
        }
    }

    private func verifyCodeSignature(at appURL: URL, expectedIdentity: UpdateIdentity) throws -> SealedBundleInfo {
        let requirement = try makeDeveloperIDRequirement(
            bundleIdentifier: expectedIdentity.bundleIdentifier,
            teamIdentifier: expectedIdentity.teamIdentifier
        )

        var staticCode: SecStaticCode?
        let createStatus = SecStaticCodeCreateWithPath(appURL as CFURL, [], &staticCode)
        guard createStatus == errSecSuccess, let staticCode else {
            Log.updates.error("App SecStaticCodeCreateWithPath failed: \(createStatus, privacy: .public)")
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
            Log.updates.error("App code signature invalid: \(detail, privacy: .public)")
            throw UpdateVerificationError.codeSignatureInvalid(detail)
        }

        var rawInfo: CFDictionary?
        let infoFlags = SecCSFlags(rawValue: kSecCSSigningInformation)
        guard SecCodeCopySigningInformation(staticCode, infoFlags, &rawInfo) == errSecSuccess,
              let info = rawInfo as? [String: Any]
        else {
            Log.updates.error("Could not read signing metadata from app bundle")
            throw UpdateVerificationError.codeSignatureInvalid("could not inspect signing metadata")
        }

        let codeFlags = (info[kSecCodeInfoFlags as String] as? NSNumber)?.uint32Value ?? 0
        let entitlements = info[kSecCodeInfoEntitlementsDict as String] as? [String: Any]
        try validateSigningFlagsAndEntitlements(codeFlags: codeFlags, entitlements: entitlements)

        guard let sealedPlist = info[kSecCodeInfoPList as String] as? [String: Any] else {
            Log.updates.error("Signed app bundle did not expose sealed Info.plist")
            throw UpdateVerificationError.bundleInfoUnreadable
        }

        return SealedBundleInfo(plist: sealedPlist)
    }

    func makeDeveloperIDRequirement(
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
            Log.updates.error("Rejected invalid bundle or team identifier for requirement")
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

    func makeDeveloperIDDMGRequirement(teamIdentifier: String) throws -> SecRequirement {
        guard UpdateIdentity.isValidTeamIdentifier(teamIdentifier) else {
            Log.updates.error("Rejected invalid team identifier for DMG requirement")
            throw UpdateVerificationError.invalidTeamIdentifier
        }

        let requirementString =
            "\(Self.developerIDBaseRequirement) and certificate leaf[subject.OU] = \"\(teamIdentifier)\""

        var requirement: SecRequirement?
        let status = SecRequirementCreateWithString(requirementString as CFString, [], &requirement)
        guard status == errSecSuccess, let requirement else {
            throw UpdateVerificationError.codeSignatureInvalid("DMG requirement build failed (\(status))")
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
        let output: ProcessOutput
        do {
            output = try ProcessRunner.runSync(
                executablePath: "/usr/sbin/spctl",
                arguments: [
                    "--assess",
                    "--type",
                    "exec",
                    "--verbose=2",
                    "--ignore-cache",
                    "--no-cache",
                    "--",
                    appURL.path,
                ],
                captureStdout: false,
                captureStderr: true,
                timeout: 30
            )
        } catch {
            Log.updates.error("spctl launch failed: \(error.localizedDescription, privacy: .public)")
            throw UpdateVerificationError.gatekeeperRejected(error.localizedDescription)
        }

        try validateSpctlOutput(output)
    }

    static func validateSpctlOutput(_ output: ProcessOutput) throws {
        let errText = output.stderrString
        guard output.terminationStatus == 0 else {
            let detail = errText.isEmpty ? "exit \(output.terminationStatus)" : errText
            Log.updates.error("Gatekeeper rejected update: \(detail, privacy: .public)")
            throw UpdateVerificationError.gatekeeperRejected(detail)
        }

        guard errText.contains("accepted"),
              errText.contains("source=Notarized Developer ID")
        else {
            let detail = errText.isEmpty ? "missing Notarized Developer ID assessment" : errText
            Log.updates.error("Gatekeeper output lacked notarization proof: \(detail, privacy: .public)")
            throw UpdateVerificationError.gatekeeperRejected(detail)
        }
    }
}
