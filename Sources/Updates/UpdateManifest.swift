import Foundation

private func parseVersionComponents(_ raw: String, allowedCounts: ClosedRange<Int>) -> [Int]? {
    let parts = raw.split(separator: ".", omittingEmptySubsequences: false)
    guard allowedCounts.contains(parts.count) else { return nil }

    var values: [Int] = []
    values.reserveCapacity(parts.count)

    for part in parts {
        guard !part.isEmpty, part.allSatisfy(\.isASCII), part.allSatisfy(\.isNumber) else {
            return nil
        }
        if part.count > 1, part.first == "0" {
            return nil
        }
        guard let value = Int(part), value >= 0 else {
            return nil
        }
        values.append(value)
    }

    return values
}

struct SemanticVersion: Comparable, Equatable, Hashable, Sendable, CustomStringConvertible {
    let major: Int
    let minor: Int
    let patch: Int

    var description: String {
        "\(major).\(minor).\(patch)"
    }

    init(major: Int, minor: Int, patch: Int) {
        self.major = major
        self.minor = minor
        self.patch = patch
    }

    init?(strict raw: String) {
        guard let values = parseVersionComponents(raw, allowedCounts: 3...3) else {
            return nil
        }
        self.major = values[0]
        self.minor = values[1]
        self.patch = values[2]
    }

    static func < (lhs: SemanticVersion, rhs: SemanticVersion) -> Bool {
        if lhs.major != rhs.major { return lhs.major < rhs.major }
        if lhs.minor != rhs.minor { return lhs.minor < rhs.minor }
        return lhs.patch < rhs.patch
    }
}

struct SystemVersion: Comparable, Equatable, Hashable, Sendable, CustomStringConvertible {
    let major: Int
    let minor: Int
    let patch: Int

    var description: String {
        patch == 0 ? "\(major).\(minor)" : "\(major).\(minor).\(patch)"
    }

    init(major: Int, minor: Int, patch: Int = 0) {
        self.major = major
        self.minor = minor
        self.patch = patch
    }

    init(operatingSystemVersion: OperatingSystemVersion) {
        self.major = operatingSystemVersion.majorVersion
        self.minor = operatingSystemVersion.minorVersion
        self.patch = operatingSystemVersion.patchVersion
    }

    init?(raw: String) {
        guard let values = parseVersionComponents(raw, allowedCounts: 2...3) else {
            return nil
        }
        self.major = values[0]
        self.minor = values[1]
        self.patch = values.count == 3 ? values[2] : 0
    }

    static func < (lhs: SystemVersion, rhs: SystemVersion) -> Bool {
        if lhs.major != rhs.major { return lhs.major < rhs.major }
        if lhs.minor != rhs.minor { return lhs.minor < rhs.minor }
        return lhs.patch < rhs.patch
    }
}

struct AppVersionInfo: Equatable, Hashable, Sendable {
    let version: SemanticVersion
    let build: Int

    var isPlaceholder: Bool {
        version == SemanticVersion(major: 0, minor: 0, patch: 0)
    }

    var displayVersion: String? {
        isPlaceholder ? nil : "v\(version.description)"
    }

    static func current(from bundle: Bundle = .main) -> AppVersionInfo? {
        guard let versionString = bundle.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String,
              let version = SemanticVersion(strict: versionString),
              let buildString = bundle.object(forInfoDictionaryKey: "CFBundleVersion") as? String,
              let build = Int(buildString),
              build > 0
        else {
            return nil
        }
        return AppVersionInfo(version: version, build: build)
    }

    static func displayVersion(from bundle: Bundle = .main) -> String? {
        current(from: bundle)?.displayVersion
    }
}

struct UpdateManifest: Equatable, Sendable {
    let version: SemanticVersion
    let build: Int
    let minimumSystemVersion: SystemVersion
    let dmgURL: URL
    let sha256: String
    let releaseNotesURL: URL
    let publishedAt: String?
}

enum UpdateManifestError: LocalizedError, Equatable, Sendable {
    case payloadTooLarge
    case invalidJSON
    case invalidVersion(String)
    case invalidBuildNumber(Int)
    case invalidMinimumSystemVersion(String)
    case invalidSHA256
    case untrustedDownloadURL(String)
    case untrustedReleaseNotesURL(String)

    var errorDescription: String? {
        switch self {
        case .payloadTooLarge:
            return "Update metadata response exceeded the maximum allowed size."
        case .invalidJSON:
            return "Update metadata could not be decoded."
        case let .invalidVersion(value):
            return "Update metadata contained an invalid version: \(value)."
        case let .invalidBuildNumber(value):
            return "Update metadata contained an invalid build number: \(value)."
        case let .invalidMinimumSystemVersion(value):
            return "Update metadata contained an invalid minimum macOS version: \(value)."
        case .invalidSHA256:
            return "Update metadata contained an invalid SHA-256 checksum."
        case let .untrustedDownloadURL(value):
            return "Update metadata contained an untrusted download URL: \(value)."
        case let .untrustedReleaseNotesURL(value):
            return "Update metadata contained an untrusted release notes URL: \(value)."
        }
    }
}

enum UpdateManifestValidator {
    static let repoOwner = "tsndr"
    static let repoName = "Maskerade"
    static let manifestURL = URL(
        string: "https://github.com/\(repoOwner)/\(repoName)/releases/latest/download/update.json"
    )!
    static let maxManifestBytes = 64 * 1024
    static let maxDownloadBytes: Int64 = 100 * 1024 * 1024

    private static let allowedGitHubPathPrefix = "/\(repoOwner.lowercased())/\(repoName.lowercased())/releases/"
    private static let allowedReleaseAssetHosts: Set<String> = [
        "objects.githubusercontent.com",
        "release-assets.githubusercontent.com",
        "github-releases.githubusercontent.com",
    ]

    private struct RawManifest: Decodable {
        let version: String
        let build: Int
        let minimumSystemVersion: String
        let dmgURL: String
        let sha256: String
        let releaseNotesURL: String
        let publishedAt: String?
    }

    static func decodeAndValidate(_ data: Data) throws -> UpdateManifest {
        guard data.count <= maxManifestBytes else {
            throw UpdateManifestError.payloadTooLarge
        }

        let raw: RawManifest
        do {
            raw = try JSONDecoder().decode(RawManifest.self, from: data)
        } catch {
            throw UpdateManifestError.invalidJSON
        }

        guard let version = SemanticVersion(strict: raw.version),
              version != SemanticVersion(major: 0, minor: 0, patch: 0)
        else {
            throw UpdateManifestError.invalidVersion(raw.version)
        }

        guard raw.build > 0 else {
            throw UpdateManifestError.invalidBuildNumber(raw.build)
        }

        guard let minOS = SystemVersion(raw: raw.minimumSystemVersion) else {
            throw UpdateManifestError.invalidMinimumSystemVersion(raw.minimumSystemVersion)
        }

        guard isValidLowercaseSHA256(raw.sha256) else {
            throw UpdateManifestError.invalidSHA256
        }

        let expectedDmgURL = "https://github.com/\(repoOwner)/\(repoName)/releases/download/v\(version)/Maskerade-\(version).dmg"
        guard raw.dmgURL == expectedDmgURL, let dmgURL = URL(string: raw.dmgURL) else {
            throw UpdateManifestError.untrustedDownloadURL(raw.dmgURL)
        }

        let expectedNotesURL = "https://github.com/\(repoOwner)/\(repoName)/releases/tag/v\(version)"
        guard raw.releaseNotesURL == expectedNotesURL, let releaseNotesURL = URL(string: raw.releaseNotesURL) else {
            throw UpdateManifestError.untrustedReleaseNotesURL(raw.releaseNotesURL)
        }

        return UpdateManifest(
            version: version,
            build: raw.build,
            minimumSystemVersion: minOS,
            dmgURL: dmgURL,
            sha256: raw.sha256,
            releaseNotesURL: releaseNotesURL,
            publishedAt: raw.publishedAt
        )
    }

    static func isEligibleUpdate(
        manifest: UpdateManifest,
        current: AppVersionInfo,
        osVersion: OperatingSystemVersion = ProcessInfo.processInfo.operatingSystemVersion
    ) -> Bool {
        guard !current.isPlaceholder else { return false }

        let currentOS = SystemVersion(operatingSystemVersion: osVersion)
        guard currentOS >= manifest.minimumSystemVersion else { return false }

        return isNewer(
            candidateVersion: manifest.version,
            candidateBuild: manifest.build,
            than: current
        )
    }

    static func isNewer(
        candidateVersion: SemanticVersion,
        candidateBuild: Int,
        than current: AppVersionInfo
    ) -> Bool {
        if candidateVersion != current.version {
            return candidateVersion > current.version
        }
        return candidateBuild > current.build
    }

    static func isValidLowercaseSHA256(_ value: String) -> Bool {
        guard value.utf8.count == 64 else { return false }
        for byte in value.utf8 {
            let isDigit = byte >= 48 && byte <= 57
            let isLowerHex = byte >= 97 && byte <= 102
            if !isDigit && !isLowerHex {
                return false
            }
        }
        return true
    }

    static func isAllowedRedirectURL(_ url: URL) -> Bool {
        guard url.scheme?.lowercased() == "https",
              url.user == nil,
              url.password == nil,
              url.port == nil,
              let host = url.host?.lowercased(),
              !host.isEmpty
        else {
            return false
        }

        if host == "github.com" {
            let rawPath = url.path(percentEncoded: true).lowercased()
            let standardizedPath = url.standardized.path(percentEncoded: false).lowercased()
            guard !rawPath.contains(".."),
                  !rawPath.contains("%2e"),
                  standardizedPath.hasPrefix(allowedGitHubPathPrefix)
            else {
                return false
            }
            return true
        }

        return allowedReleaseAssetHosts.contains(host)
    }
}
