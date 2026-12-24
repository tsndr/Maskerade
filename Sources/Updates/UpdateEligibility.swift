import Foundation

enum UpdateEligibility {
    static let autoUpdateEnabledInfoKey = "MaskeradeAutoUpdateEnabled"

    static let defaultHomebrewCaskroomDirectories: [URL] = [
        URL(fileURLWithPath: "/opt/homebrew/Caskroom/maskerade", isDirectory: true),
        URL(fileURLWithPath: "/usr/local/Caskroom/maskerade", isDirectory: true),
    ]

    static func isManagedByHomebrewCask(
        appBundleURL: URL = Bundle.main.bundleURL,
        caskroomDirectories: [URL] = UpdateEligibility.defaultHomebrewCaskroomDirectories,
        homeDirectoryURL: URL = FileManager.default.homeDirectoryForCurrentUser,
        fileManager: FileManager = .default
    ) -> Bool {
        let resolvedAppPath = FileSystem.canonicalFileURL(appBundleURL).path
        let appName = appBundleURL.lastPathComponent
        let standardAppPaths: Set<String> = [
            FileSystem.canonicalFileURL(
                URL(fileURLWithPath: "/Applications", isDirectory: true)
                    .appendingPathComponent(appName, isDirectory: true)
            ).path,
            FileSystem.canonicalFileURL(
                homeDirectoryURL
                    .appendingPathComponent("Applications", isDirectory: true)
                    .appendingPathComponent(appName, isDirectory: true)
            ).path,
        ]
        let isInStandardApplications = standardAppPaths.contains(resolvedAppPath)

        for caskroomDir in caskroomDirectories {
            let metadataDir = caskroomDir.appendingPathComponent(".metadata", isDirectory: true)
            var isDir: ObjCBool = false
            guard fileManager.fileExists(atPath: metadataDir.path, isDirectory: &isDir),
                  isDir.boolValue
            else {
                continue
            }

            let metadataEntries = (try? fileManager.contentsOfDirectory(
                at: metadataDir,
                includingPropertiesForKeys: nil,
                options: [.skipsHiddenFiles]
            )) ?? []
            guard !metadataEntries.isEmpty else {
                continue
            }

            if isInStandardApplications {
                return true
            }

            // Detect custom --appdir installs if a Caskroom version entry symlinks to this bundle.
            let versionEntries = (try? fileManager.contentsOfDirectory(
                at: caskroomDir,
                includingPropertiesForKeys: nil,
                options: [.skipsHiddenFiles]
            )) ?? []
            for entry in versionEntries {
                let candidate = entry.appendingPathComponent(appName, isDirectory: true)
                if FileSystem.canonicalFileURL(candidate).path == resolvedAppPath {
                    return true
                }
            }
        }

        return false
    }

    static func isAutoUpdateEnabled(in bundle: Bundle = .main) -> Bool {
        if let boolValue = bundle.object(forInfoDictionaryKey: autoUpdateEnabledInfoKey) as? Bool {
            return boolValue
        }
        if let stringValue = bundle.object(forInfoDictionaryKey: autoUpdateEnabledInfoKey) as? String {
            switch stringValue.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
            case "yes", "true", "1":
                return true
            default:
                return false
            }
        }
        return false
    }
}

@MainActor
final class UpdateEligibilityCache {
    private let currentVersionProvider: @Sendable () -> AppVersionInfo?
    private let autoUpdateEnabledProvider: @Sendable () -> Bool
    private let isManagedByHomebrewProvider: @Sendable () -> Bool
    private let enforceSigningIdentity: Bool

    private var hasResolvedAppIdentity = false
    private var cachedAppIdentity: UpdateIdentity?

    init(
        currentVersionProvider: @Sendable @escaping () -> AppVersionInfo?,
        autoUpdateEnabledProvider: @Sendable @escaping () -> Bool,
        isManagedByHomebrewProvider: @Sendable @escaping () -> Bool,
        enforceSigningIdentity: Bool
    ) {
        self.currentVersionProvider = currentVersionProvider
        self.autoUpdateEnabledProvider = autoUpdateEnabledProvider
        self.isManagedByHomebrewProvider = isManagedByHomebrewProvider
        self.enforceSigningIdentity = enforceSigningIdentity
    }

    var currentVersion: AppVersionInfo? {
        currentVersionProvider()
    }

    var hasBasicEligibility: Bool {
        guard autoUpdateEnabledProvider(), !isManagedByHomebrewProvider() else {
            return false
        }
        guard let currentVersion = currentVersionProvider(), !currentVersion.isPlaceholder else {
            return false
        }
        if enforceSigningIdentity, hasResolvedAppIdentity, cachedAppIdentity == nil {
            return false
        }
        return true
    }

    func resolveAppIdentityIfNeeded(using verifier: any UpdateVerifying) async -> UpdateIdentity? {
        if hasResolvedAppIdentity {
            return cachedAppIdentity
        }
        let identity = await Task.detached(priority: .utility) {
            verifier.currentAppIdentity()
        }.value
        cachedAppIdentity = identity
        hasResolvedAppIdentity = true
        return identity
    }
}
