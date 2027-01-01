import Foundation
import XCTest
@testable import Maskerade

final class UpdateManifestTests: XCTestCase {
    private let validSHA = String(repeating: "a", count: 64)

    func testSemanticVersionStrictParsingAndOrdering() {
        XCTAssertEqual(SemanticVersion(strict: "1.2.3"), SemanticVersion(major: 1, minor: 2, patch: 3))
        XCTAssertEqual(SemanticVersion(strict: "0.0.0"), SemanticVersion(major: 0, minor: 0, patch: 0))

        XCTAssertNil(SemanticVersion(strict: "v1.2.3"))
        XCTAssertNil(SemanticVersion(strict: "1.2"))
        XCTAssertNil(SemanticVersion(strict: "1.2.3.4"))
        XCTAssertNil(SemanticVersion(strict: "01.2.3"))
        XCTAssertNil(SemanticVersion(strict: "1.2.3-beta.1"))
        XCTAssertNil(SemanticVersion(strict: " 1.2.3 "))
        XCTAssertNil(SemanticVersion(strict: "-1.0.0"))

        XCTAssertLessThan(SemanticVersion(major: 1, minor: 0, patch: 0), SemanticVersion(major: 1, minor: 0, patch: 1))
        XCTAssertLessThan(SemanticVersion(major: 1, minor: 9, patch: 9), SemanticVersion(major: 1, minor: 10, patch: 0))
        XCTAssertLessThan(SemanticVersion(major: 1, minor: 9, patch: 9), SemanticVersion(major: 2, minor: 0, patch: 0))
    }

    func testAppVersionInfoDisplayVersion() throws {
        let placeholder = AppVersionInfo(version: SemanticVersion(major: 0, minor: 0, patch: 0), build: 1)
        XCTAssertNil(placeholder.displayVersion)

        let release = AppVersionInfo(version: SemanticVersion(major: 1, minor: 4, patch: 5), build: 42)
        XCTAssertEqual(release.displayVersion, "v1.4.5")

        // Local dev and `make install` builds use placeholder 0.0.0.
        XCTAssertNil(AppVersionInfo.displayVersion(from: .main))

        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent("version-bundle-\(UUID().uuidString)", isDirectory: true)
        defer { try? fm.removeItem(at: root) }

        func makeBundle(name: String, shortVersion: String?, build: String?) throws -> Bundle {
            let bundleURL = root.appendingPathComponent("\(name).bundle", isDirectory: true)
            let contentsURL = bundleURL.appendingPathComponent("Contents", isDirectory: true)
            try fm.createDirectory(at: contentsURL, withIntermediateDirectories: true)
            var plist: [String: Any] = [
                "CFBundleIdentifier": "dev.tsndr.maskerade.test.\(name)",
                "CFBundleInfoDictionaryVersion": "6.0",
            ]
            if let shortVersion {
                plist["CFBundleShortVersionString"] = shortVersion
            }
            if let build {
                plist["CFBundleVersion"] = build
            }
            let data = try PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0)
            try data.write(to: contentsURL.appendingPathComponent("Info.plist"))
            return try XCTUnwrap(Bundle(url: bundleURL))
        }

        XCTAssertEqual(
            AppVersionInfo.displayVersion(from: try makeBundle(name: "release", shortVersion: "1.4.6", build: "12")),
            "v1.4.6"
        )
        XCTAssertNil(
            AppVersionInfo.displayVersion(from: try makeBundle(name: "placeholder", shortVersion: "0.0.0", build: "1"))
        )
        XCTAssertNil(
            AppVersionInfo.displayVersion(from: try makeBundle(name: "invalidVersion", shortVersion: "v1.4.6", build: "12"))
        )
        XCTAssertNil(
            AppVersionInfo.displayVersion(from: try makeBundle(name: "invalidBuild", shortVersion: "1.4.6", build: "0"))
        )
        XCTAssertNil(
            AppVersionInfo.displayVersion(from: try makeBundle(name: "missing", shortVersion: nil, build: nil))
        )
    }

    func testSystemVersionParsingAndComparison() {
        XCTAssertEqual(SystemVersion(raw: "26.0"), SystemVersion(major: 26, minor: 0, patch: 0))
        XCTAssertEqual(SystemVersion(raw: "26.1.2"), SystemVersion(major: 26, minor: 1, patch: 2))
        XCTAssertNil(SystemVersion(raw: "26"))
        XCTAssertNil(SystemVersion(raw: "26.01"))
        XCTAssertNil(SystemVersion(raw: "26.0.0.1"))

        let os = SystemVersion(operatingSystemVersion: OperatingSystemVersion(majorVersion: 26, minorVersion: 1, patchVersion: 0))
        XCTAssertGreaterThanOrEqual(os, SystemVersion(major: 26, minor: 0, patch: 0))
        XCTAssertLessThan(os, SystemVersion(major: 26, minor: 2, patch: 0))
    }

    func testDecodeAndValidateAcceptsValidManifest() throws {
        let data = makeManifestData()
        let manifest = try UpdateManifestValidator.decodeAndValidate(data)

        XCTAssertEqual(manifest.version, SemanticVersion(major: 1, minor: 2, patch: 0))
        XCTAssertEqual(manifest.build, 42)
        XCTAssertEqual(manifest.minimumSystemVersion, SystemVersion(major: 26, minor: 0, patch: 0))
        XCTAssertEqual(
            manifest.dmgURL.absoluteString,
            "https://github.com/tsndr/Maskerade/releases/download/v1.2.0/Maskerade-1.2.0.dmg"
        )
        XCTAssertEqual(manifest.sha256, validSHA)
        XCTAssertEqual(
            manifest.releaseNotesURL.absoluteString,
            "https://github.com/tsndr/Maskerade/releases/tag/v1.2.0"
        )
        XCTAssertEqual(manifest.publishedAt, "2026-12-23T12:00:00Z")
    }

    func testDecodeAndValidateRejectsOversizedPayload() {
        let huge = Data(repeating: 0x20, count: UpdateManifestValidator.maxManifestBytes + 1)
        XCTAssertThrowsError(try UpdateManifestValidator.decodeAndValidate(huge)) { error in
            XCTAssertEqual(error as? UpdateManifestError, .payloadTooLarge)
        }
    }

    func testDecodeAndValidateRejectsInvalidFields() {
        assertManifestError(makeManifestData(version: "0.0.0"), expected: .invalidVersion("0.0.0"))
        assertManifestError(makeManifestData(version: "v1.2.0"), expected: .invalidVersion("v1.2.0"))
        assertManifestError(makeManifestData(build: 0), expected: .invalidBuildNumber(0))
        assertManifestError(makeManifestData(minOS: "26"), expected: .invalidMinimumSystemVersion("26"))
        assertManifestError(makeManifestData(sha256: validSHA.uppercased()), expected: .invalidSHA256)
        assertManifestError(makeManifestData(sha256: "abc"), expected: .invalidSHA256)
    }

    func testDecodeAndValidateRejectsUntrustedURLs() {
        let badDownloadURLs = [
            "http://github.com/tsndr/Maskerade/releases/download/v1.2.0/Maskerade-1.2.0.dmg",
            "https://evil.example.com/tsndr/Maskerade/releases/download/v1.2.0/Maskerade-1.2.0.dmg",
            "https://github.com/other/Maskerade/releases/download/v1.2.0/Maskerade-1.2.0.dmg",
            "https://github.com/tsndr/Maskerade/releases/download/v1.1.0/Maskerade-1.1.0.dmg",
            "https://github.com/tsndr/Maskerade/releases/download/v1.2.0/Maskerade-1.2.0.dmg?foo=1",
            "https://github.com/tsndr/Maskerade/releases/download/v1.2.0/../Maskerade-1.2.0.dmg",
        ]
        for url in badDownloadURLs {
            assertManifestError(makeManifestData(dmgURL: url), expected: .untrustedDownloadURL(url))
        }

        let badNotesURL = "https://evil.example.com/tsndr/Maskerade/releases/tag/v1.2.0"
        assertManifestError(
            makeManifestData(releaseNotesURL: badNotesURL),
            expected: .untrustedReleaseNotesURL(badNotesURL)
        )
    }

    func testIsEligibleUpdateRules() throws {
        let manifest = try UpdateManifestValidator.decodeAndValidate(makeManifestData(version: "1.2.0", build: 42))
        let supportedOS = OperatingSystemVersion(majorVersion: 26, minorVersion: 0, patchVersion: 0)
        let olderOS = OperatingSystemVersion(majorVersion: 15, minorVersion: 5, patchVersion: 0)

        let placeholder = AppVersionInfo(version: SemanticVersion(major: 0, minor: 0, patch: 0), build: 1)
        XCTAssertFalse(UpdateManifestValidator.isEligibleUpdate(manifest: manifest, current: placeholder, osVersion: supportedOS))

        let older = AppVersionInfo(version: SemanticVersion(major: 1, minor: 1, patch: 0), build: 10)
        XCTAssertTrue(UpdateManifestValidator.isEligibleUpdate(manifest: manifest, current: older, osVersion: supportedOS))
        XCTAssertFalse(UpdateManifestValidator.isEligibleUpdate(manifest: manifest, current: older, osVersion: olderOS))

        let sameVersionLowerBuild = AppVersionInfo(version: SemanticVersion(major: 1, minor: 2, patch: 0), build: 41)
        XCTAssertTrue(UpdateManifestValidator.isEligibleUpdate(manifest: manifest, current: sameVersionLowerBuild, osVersion: supportedOS))

        let sameVersionSameBuild = AppVersionInfo(version: SemanticVersion(major: 1, minor: 2, patch: 0), build: 42)
        XCTAssertFalse(UpdateManifestValidator.isEligibleUpdate(manifest: manifest, current: sameVersionSameBuild, osVersion: supportedOS))

        let newer = AppVersionInfo(version: SemanticVersion(major: 1, minor: 3, patch: 0), build: 1)
        XCTAssertFalse(UpdateManifestValidator.isEligibleUpdate(manifest: manifest, current: newer, osVersion: supportedOS))
    }

    func testRedirectAllowlist() {
        XCTAssertTrue(UpdateManifestValidator.isAllowedRedirectURL(URL(string: "https://github.com/tsndr/Maskerade/releases/download/v1.0.0/Maskerade-1.0.0.dmg")!))
        XCTAssertTrue(UpdateManifestValidator.isAllowedRedirectURL(URL(string: "https://github.com/TSNDR/maskerade/releases/latest/download/update.json")!))
        XCTAssertTrue(UpdateManifestValidator.isAllowedRedirectURL(URL(string: "https://objects.githubusercontent.com/github-production-release-asset-123/asset")!))
        XCTAssertTrue(UpdateManifestValidator.isAllowedRedirectURL(URL(string: "https://release-assets.githubusercontent.com/file")!))
        XCTAssertTrue(UpdateManifestValidator.isAllowedRedirectURL(URL(string: "https://github-releases.githubusercontent.com/file")!))

        XCTAssertFalse(UpdateManifestValidator.isAllowedRedirectURL(URL(string: "http://github.com/tsndr/Maskerade/releases/latest")!))
        XCTAssertFalse(UpdateManifestValidator.isAllowedRedirectURL(URL(string: "https://github.com/other/Maskerade/releases/download/v1.0.0/file.dmg")!))
        XCTAssertFalse(UpdateManifestValidator.isAllowedRedirectURL(URL(string: "https://github.com/tsndr/Maskerade/blob/main/README.md")!))
        XCTAssertFalse(UpdateManifestValidator.isAllowedRedirectURL(URL(string: "https://github.com/tsndr/Maskerade/releases/../../other/repo/file")!))
        XCTAssertFalse(UpdateManifestValidator.isAllowedRedirectURL(URL(string: "https://github.com/tsndr/Maskerade/releases/%2e%2e/blob/main/file")!))
        XCTAssertFalse(UpdateManifestValidator.isAllowedRedirectURL(URL(string: "https://raw.githubusercontent.com/tsndr/Maskerade/main/file")!))
        XCTAssertFalse(UpdateManifestValidator.isAllowedRedirectURL(URL(string: "https://user-images.githubusercontent.com/file")!))
        XCTAssertFalse(UpdateManifestValidator.isAllowedRedirectURL(URL(string: "https://evil.com/asset")!))
        XCTAssertFalse(UpdateManifestValidator.isAllowedRedirectURL(URL(string: "https://notgithubusercontent.com/asset")!))
        XCTAssertFalse(UpdateManifestValidator.isAllowedRedirectURL(URL(string: "https://github.com:8443/tsndr/Maskerade/releases/file")!))
        XCTAssertFalse(UpdateManifestValidator.isAllowedRedirectURL(URL(string: "https://user:pass@github.com/tsndr/Maskerade/releases/file")!))
    }

    private func makeManifestData(
        version: String = "1.2.0",
        build: Int = 42,
        minOS: String = "26.0",
        dmgURL: String? = nil,
        sha256: String? = nil,
        releaseNotesURL: String? = nil
    ) -> Data {
        let resolvedDmg = dmgURL ?? "https://github.com/tsndr/Maskerade/releases/download/v\(version)/Maskerade-\(version).dmg"
        let resolvedNotes = releaseNotesURL ?? "https://github.com/tsndr/Maskerade/releases/tag/v\(version)"
        let resolvedSHA = sha256 ?? validSHA

        let json = """
        {
          "version": "\(version)",
          "build": \(build),
          "minimumSystemVersion": "\(minOS)",
          "dmgURL": "\(resolvedDmg)",
          "sha256": "\(resolvedSHA)",
          "releaseNotesURL": "\(resolvedNotes)",
          "publishedAt": "2026-12-23T12:00:00Z"
        }
        """
        return Data(json.utf8)
    }

    private func assertManifestError(
        _ data: Data,
        expected: UpdateManifestError,
        file: StaticString = #filePath,
        line: UInt = #line
    ) {
        XCTAssertThrowsError(try UpdateManifestValidator.decodeAndValidate(data), file: file, line: line) { error in
            XCTAssertEqual(error as? UpdateManifestError, expected, file: file, line: line)
        }
    }
}
