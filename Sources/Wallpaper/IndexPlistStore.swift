import Darwin
import Foundation

enum IndexPlistApplyOutcome: Equatable, Sendable {
    case alreadyInSync
    case updated
}

enum IndexPlistSyncState: Equatable, Sendable {
    case alreadyInSync
    case smoothApplyEligible(outOfSyncDisplayUUIDs: Set<String>)
    case requiresIndexUpdate
}

enum IndexPlistStoreError: LocalizedError, Equatable, Sendable {
    case plistNotFound(URL)
    case unreadablePlist(URL)
    case invalidSchema(String)
    case serializationFailed
    case backupFailed(URL, String)
    case backupNotFound

    var errorDescription: String? {
        switch self {
        case let .plistNotFound(url):
            return "Wallpaper store not found at \(url.path)."
        case let .unreadablePlist(url):
            return "Unable to parse wallpaper store at \(url.path)."
        case let .invalidSchema(detail):
            return "Unexpected wallpaper store schema: \(detail)."
        case .serializationFailed:
            return "Failed to serialize updated wallpaper store."
        case let .backupFailed(url, detail):
            return "Failed to create wallpaper store backup at \(url.path): \(detail)"
        case .backupNotFound:
            return "No wallpaper store backup was found to restore."
        }
    }
}

struct IndexPlistStore: Sendable {
    static let imageProviderID = IndexPlistCodec.imageProviderID

    let plistURL: URL
    let backupURL: URL

    private var legacyBackupURL: URL {
        plistURL
            .deletingLastPathComponent()
            .appendingPathComponent("Index.plist.maskerade.bak", isDirectory: false)
    }

    var hasBackup: Bool {
        let fm = FileManager.default
        return Self.regularFileExists(at: backupURL, fileManager: fm)
            || Self.regularFileExists(at: legacyBackupURL, fileManager: fm)
    }

    init(plistURL: URL? = nil, backupURL: URL? = nil) {
        let appSupportRoot = AppPaths.applicationSupportDirectory().deletingLastPathComponent()

        if let plistURL {
            self.plistURL = plistURL
            self.backupURL = backupURL ?? plistURL
                .deletingLastPathComponent()
                .appendingPathComponent("Index.plist.maskerade.bak", isDirectory: false)
        } else {
            self.plistURL = appSupportRoot
                .appendingPathComponent("com.apple.wallpaper/Store/Index.plist", isDirectory: false)
            self.backupURL = backupURL ?? AppPaths.applicationSupportDirectory()
                .appendingPathComponent("Backups/Index.plist.bak", isDirectory: false)
        }
    }

    struct ExtractedDesktopState: Equatable, Sendable {
        let imageURLStrings: [String]
        let shuffleType: String?
        let durationHigh: Int64?
        let durationLow: UInt64?
    }

    func isInSync(
        assignments: [String: URL],
        activeSpaces: ActiveSpaceSnapshot? = nil
    ) throws -> Bool {
        try isInSync(assignments: assignments.mapValues { .single($0) }, activeSpaces: activeSpaces)
    }

    func isInSync(
        assignments: [String: DisplayWallpaperAssignment],
        activeSpaces: ActiveSpaceSnapshot? = nil
    ) throws -> Bool {
        let normalized = IndexPlistCodec.normalizeAssignments(assignments)
        guard !normalized.isEmpty else { return true }
        let (root, _) = try loadRootDictionary()
        return try IndexPlistCodec.isInSync(
            root: root,
            normalizedAssignments: normalized,
            activeSpaces: activeSpaces
        )
    }

    func inspectSyncState(
        assignments: [String: DisplayWallpaperAssignment],
        activeSpaces: ActiveSpaceSnapshot? = nil
    ) throws -> IndexPlistSyncState {
        let normalized = IndexPlistCodec.normalizeAssignments(assignments)
        guard !normalized.isEmpty else { return .alreadyInSync }

        let (root, _) = try loadRootDictionary()
        let outOfSync = try IndexPlistCodec.outOfSyncDisplayUUIDs(
            root: root,
            normalizedAssignments: normalized,
            activeSpaces: activeSpaces
        )
        let allSpacesDemoted = IndexPlistCodec.isAllSpacesDemoted(root: root)

        if allSpacesDemoted && outOfSync.isEmpty {
            return .alreadyInSync
        }

        guard IndexPlistCodec.hasValidRootSchema(root) else {
            throw IndexPlistStoreError.invalidSchema("Missing SystemDefault, Displays, or Spaces")
        }

        if hasBackup,
           allSpacesDemoted,
           outOfSync.allSatisfy({ normalized[$0]?.isShuffle == false })
        {
            return .smoothApplyEligible(outOfSyncDisplayUUIDs: outOfSync)
        }

        return .requiresIndexUpdate
    }

    func apply(
        assignments: [String: URL],
        force: Bool = false,
        activeSpaces: ActiveSpaceSnapshot? = nil
    ) throws -> IndexPlistApplyOutcome {
        try apply(
            assignments: assignments.mapValues { .single($0) },
            force: force,
            activeSpaces: activeSpaces
        )
    }

    func apply(
        assignments: [String: DisplayWallpaperAssignment],
        force: Bool = false,
        activeSpaces: ActiveSpaceSnapshot? = nil
    ) throws -> IndexPlistApplyOutcome {
        let normalized = IndexPlistCodec.normalizeAssignments(assignments)
        guard !normalized.isEmpty else { return .alreadyInSync }

        let (root, rawData) = try loadRootDictionary()

        if !force, try IndexPlistCodec.isInSync(
            root: root,
            normalizedAssignments: normalized,
            activeSpaces: activeSpaces
        ) {
            return .alreadyInSync
        }

        guard IndexPlistCodec.hasValidRootSchema(root) else {
            throw IndexPlistStoreError.invalidSchema("Missing SystemDefault, Displays, or Spaces")
        }

        try createOneTimeBackupIfNeeded(rawData: rawData)
        try IndexPlistCodec.apply(normalizedAssignments: normalized, to: root, timestamp: Date())

        let outputData: Data
        do {
            outputData = try PropertyListSerialization.data(
                fromPropertyList: root,
                format: .binary,
                options: 0
            )
        } catch {
            Log.wallpaper.error("Failed to serialize Index.plist: \(error.localizedDescription, privacy: .public)")
            throw IndexPlistStoreError.serializationFailed
        }

        try writePlistAtomically(outputData, to: plistURL)
        return .updated
    }

    func restoreBackup() throws {
        let fm = FileManager.default
        let sourceBackupURL: URL
        if Self.regularFileExists(at: backupURL, fileManager: fm) {
            sourceBackupURL = backupURL
        } else if Self.regularFileExists(at: legacyBackupURL, fileManager: fm) {
            sourceBackupURL = legacyBackupURL
        } else {
            throw IndexPlistStoreError.backupNotFound
        }

        let data: Data
        do {
            data = try Data(contentsOf: sourceBackupURL)
        } catch {
            Log.wallpaper.error("Failed to read backup at \(sourceBackupURL.path, privacy: .public): \(error.localizedDescription, privacy: .public)")
            throw IndexPlistStoreError.unreadablePlist(sourceBackupURL)
        }

        var format = PropertyListSerialization.PropertyListFormat.binary
        guard let plist = try? PropertyListSerialization.propertyList(
            from: data,
            options: [],
            format: &format
        ) as? NSDictionary else {
            Log.wallpaper.error("Backup plist at \(sourceBackupURL.path, privacy: .public) is not a valid dictionary")
            throw IndexPlistStoreError.unreadablePlist(sourceBackupURL)
        }

        guard IndexPlistCodec.hasValidRootSchema(plist) else {
            Log.wallpaper.error("Backup plist at \(sourceBackupURL.path, privacy: .public) failed root schema validation")
            throw IndexPlistStoreError.invalidSchema("Backup missing SystemDefault, Displays, or Spaces")
        }

        try writePlistAtomically(data, to: plistURL)

        // Remove only regular backup files so a colliding directory at backupURL is never deleted.
        for candidate in [backupURL, legacyBackupURL] where Self.regularFileExists(at: candidate, fileManager: fm) {
            do {
                try fm.removeItem(at: candidate)
            } catch {
                Log.wallpaper.warning(
                    "Failed to remove restored backup at \(candidate.path, privacy: .public): \(error.localizedDescription, privacy: .public)"
                )
            }
        }
    }

    static func extractImageURLString(from entry: NSDictionary) -> String? {
        IndexPlistCodec.extractImageURLString(from: entry)
    }

    static func extractDesktopState(from entry: NSDictionary) -> ExtractedDesktopState? {
        IndexPlistCodec.extractDesktopState(from: entry)
    }

    private func loadRootDictionary() throws -> (root: NSMutableDictionary, rawData: Data) {
        let data: Data
        do {
            data = try Data(contentsOf: plistURL)
        } catch let error as NSError
            where error.domain == NSCocoaErrorDomain && error.code == NSFileReadNoSuchFileError
        {
            throw IndexPlistStoreError.plistNotFound(plistURL)
        } catch {
            Log.wallpaper.error("Failed to read Index.plist at \(self.plistURL.path, privacy: .public): \(error.localizedDescription, privacy: .public)")
            throw IndexPlistStoreError.unreadablePlist(plistURL)
        }

        var format = PropertyListSerialization.PropertyListFormat.binary
        guard let plist = try? PropertyListSerialization.propertyList(
            from: data,
            options: [.mutableContainers],
            format: &format
        ),
            let root = plist as? NSMutableDictionary
        else {
            Log.wallpaper.error("Failed to parse Index.plist at \(self.plistURL.path, privacy: .public)")
            throw IndexPlistStoreError.unreadablePlist(plistURL)
        }

        return (root, data)
    }

    private func createOneTimeBackupIfNeeded(rawData: Data) throws {
        guard !hasBackup else { return }
        let fm = FileManager.default
        do {
            try fm.createDirectory(
                at: backupURL.deletingLastPathComponent(),
                withIntermediateDirectories: true
            )
            try rawData.write(to: backupURL, options: .atomic)
        } catch {
            Log.wallpaper.error("Failed to create backup at \(self.backupURL.path, privacy: .public): \(error.localizedDescription, privacy: .public)")
            throw IndexPlistStoreError.backupFailed(backupURL, error.localizedDescription)
        }
    }

    private func writePlistAtomically(_ data: Data, to destinationURL: URL) throws {
        let fm = FileManager.default
        let existingPermissions = (try? fm.attributesOfItem(atPath: destinationURL.path)[.posixPermissions]) as? NSNumber
        let parentDir = destinationURL.deletingLastPathComponent()
        try fm.createDirectory(at: parentDir, withIntermediateDirectories: true)

        let tempURL = parentDir.appendingPathComponent(
            ".\(destinationURL.lastPathComponent).\(UUID().uuidString).tmp",
            isDirectory: false
        )
        var moved = false
        defer {
            if !moved {
                try? fm.removeItem(at: tempURL)
            }
        }

        let mode = existingPermissions.map { mode_t($0.uint16Value & 0o777) } ?? 0o644
        let handle = try FileSystem.createExclusiveFileHandle(at: tempURL, mode: mode)
        do {
            try handle.write(contentsOf: data)
            try handle.close()
        } catch {
            try? handle.close()
            throw error
        }

        // Apply exact mode regardless of process umask so existing Index.plist permissions are preserved.
        tempURL.withUnsafeFileSystemRepresentation { ptr in
            if let ptr {
                _ = Darwin.chmod(ptr, mode)
            }
        }

        try FileSystem.atomicReplace(from: tempURL, to: destinationURL)
        moved = true
    }

    private static func regularFileExists(at url: URL, fileManager: FileManager) -> Bool {
        var isDirectory: ObjCBool = false
        return fileManager.fileExists(atPath: url.path, isDirectory: &isDirectory) && !isDirectory.boolValue
    }
}
