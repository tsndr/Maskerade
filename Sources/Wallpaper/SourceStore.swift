import Foundation

enum SourceStoreError: LocalizedError, Equatable, Sendable {
    case notARegularFile(URL)
    case fileTooLarge(URL, Int64)
    case unsupportedImage(URL)

    var errorDescription: String? {
        switch self {
        case let .notARegularFile(url):
            return "Selected item \(url.lastPathComponent) is not a regular file."
        case let .fileTooLarge(url, limit):
            let formattedLimit = ByteCountFormatter.string(fromByteCount: limit, countStyle: .file)
            return "Image \(url.lastPathComponent) exceeds the maximum allowed size of \(formattedLimit)."
        case let .unsupportedImage(url):
            return "File \(url.lastPathComponent) is not a supported image."
        }
    }
}

struct SourceWallpaper: Codable, Equatable, Sendable {
    let storedURL: URL
    let storedFileName: String
    let originalFileName: String
    let originalPath: String
    let sha256Prefix: String
    let outputExtension: String
    let schemaVersion: Int

    init(
        storedURL: URL,
        storedFileName: String? = nil,
        originalFileName: String,
        originalPath: String,
        sha256Prefix: String,
        outputExtension: String,
        schemaVersion: Int = 1
    ) {
        self.storedURL = storedURL
        self.storedFileName = storedFileName ?? storedURL.lastPathComponent
        self.originalFileName = originalFileName
        self.originalPath = originalPath
        self.sha256Prefix = sha256Prefix
        self.outputExtension = outputExtension
        self.schemaVersion = schemaVersion
    }

    private enum CodingKeys: String, CodingKey {
        case storedURL
        case storedFileName
        case originalFileName
        case originalPath
        case sha256Prefix
        case outputExtension
        case schemaVersion
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let storedURL = try container.decode(URL.self, forKey: .storedURL)
        self.storedURL = storedURL
        self.storedFileName = try container.decodeIfPresent(String.self, forKey: .storedFileName)
            ?? storedURL.lastPathComponent
        self.originalFileName = try container.decode(String.self, forKey: .originalFileName)
        self.originalPath = try container.decode(String.self, forKey: .originalPath)
        self.sha256Prefix = try container.decode(String.self, forKey: .sha256Prefix)
        self.outputExtension = try container.decode(String.self, forKey: .outputExtension)
        self.schemaVersion = try container.decodeIfPresent(Int.self, forKey: .schemaVersion) ?? 1
    }
}

struct SourceStore: Sendable {
    static let defaultMaxSourceFileBytes: Int64 = 250 * 1024 * 1024
    static let defaultMaxPlaylistAssets: Int = WallpaperPlaylist.defaultMaxPlaylistAssets

    struct ImportResult: Equatable, Sendable {
        let imported: [SourceWallpaper]
        let skippedCount: Int
        let firstErrorDescription: String?
    }

    let baseDirectory: URL
    private let inspectOutputFormat: SourceImporter.OutputExtensionInspector

    var sourceDirectory: URL {
        baseDirectory.appendingPathComponent("Source", isDirectory: true)
    }

    var renderedDirectory: URL {
        baseDirectory.appendingPathComponent("Rendered", isDirectory: true)
    }

    private var metadataURL: URL {
        baseDirectory.appendingPathComponent("source.json", isDirectory: false)
    }

    private var corruptMetadataBackupURL: URL {
        baseDirectory.appendingPathComponent("source.json.corrupt", isDirectory: false)
    }

    private var importer: SourceImporter {
        SourceImporter(
            sourceDirectory: sourceDirectory,
            renderedDirectory: renderedDirectory,
            inspectOutputFormat: inspectOutputFormat
        )
    }

    init(
        baseDirectory: URL? = nil,
        inspectOutputFormat: @escaping SourceImporter.OutputExtensionInspector = SourceImporter.defaultInspectOutputFormat
    ) {
        self.baseDirectory = baseDirectory ?? AppPaths.applicationSupportDirectory()
        self.inspectOutputFormat = inspectOutputFormat
    }

    func loadLibrary() -> WallpaperLibrary {
        let data: Data
        do {
            data = try Data(contentsOf: metadataURL)
        } catch let error as NSError
            where error.domain == NSCocoaErrorDomain && error.code == NSFileReadNoSuchFileError
        {
            return .empty
        } catch {
            Log.wallpaper.error(
                "Failed to read source metadata at \(self.metadataURL.path, privacy: .public): \(error.localizedDescription, privacy: .public)"
            )
            return .empty
        }

        if let decodedV2 = try? JSONDecoder().decode(WallpaperLibrary.self, from: data) {
            var normalized = decodedV2
            var resolvedAssets: [String: SourceWallpaper] = [:]
            for (id, asset) in decodedV2.assets {
                if let resolved = resolveExistingAsset(asset),
                   resolved.sha256Prefix == id
                {
                    resolvedAssets[id] = resolved
                }
            }
            normalized.assets = resolvedAssets
            normalized.pruneUnreferencedAssets()
            return normalized
        }

        if let legacy = decodeAndResolveLegacySource(from: data) {
            return WallpaperLibrary(
                schemaVersion: WallpaperLibrary.currentSchemaVersion,
                assets: [legacy.sha256Prefix: legacy],
                defaultPlaylist: WallpaperPlaylist(
                    assetIDs: [legacy.sha256Prefix],
                    shuffle: ShuffleSettings()
                ),
                displayOverrides: [:]
            )
        }

        // Valid v1 metadata whose underlying file was removed is orphaned, not corrupt JSON.
        if (try? JSONDecoder().decode(SourceWallpaper.self, from: data)) != nil {
            return .empty
        }

        preserveCorruptMetadata()
        return .empty
    }

    func saveLibrary(_ library: WallpaperLibrary) throws {
        var normalized = library
        normalized.schemaVersion = WallpaperLibrary.currentSchemaVersion
        normalized.pruneUnreferencedAssets()

        let fm = FileManager.default
        if normalized.isEmpty {
            if fm.fileExists(atPath: metadataURL.path) {
                try fm.removeItem(at: metadataURL)
            }
            pruneSourceFiles(keepingFileNames: [])
            return
        }

        try fm.createDirectory(at: baseDirectory, withIntermediateDirectories: true)
        try fm.createDirectory(at: sourceDirectory, withIntermediateDirectories: true)
        try fm.createDirectory(at: renderedDirectory, withIntermediateDirectories: true)

        let existingLibrary = (try? Data(contentsOf: metadataURL))
            .flatMap { try? JSONDecoder().decode(WallpaperLibrary.self, from: $0) }
        if existingLibrary != normalized {
            let encoded = try JSONEncoder().encode(normalized)
            try writeDataAtomically(encoded, to: metadataURL)
        }

        let activeFileNames = Set(normalized.assets.values.map(\.storedFileName))
        pruneSourceFiles(keepingFileNames: activeFileNames)
    }

    func importAsset(
        from externalURL: URL,
        maxSourceFileBytes: Int64 = SourceStore.defaultMaxSourceFileBytes
    ) throws -> SourceWallpaper {
        try importer.importAsset(from: externalURL, maxSourceFileBytes: maxSourceFileBytes)
    }

    func importAssets(
        from inputURLs: [URL],
        maxSourceFileBytes: Int64 = SourceStore.defaultMaxSourceFileBytes,
        maxFiles: Int = WallpaperPlaylist.defaultMaxPlaylistAssets
    ) -> ImportResult {
        importer.importAssets(
            from: inputURLs,
            maxSourceFileBytes: maxSourceFileBytes,
            maxFiles: maxFiles
        )
    }

    func loadCurrentSource() -> SourceWallpaper? {
        let data: Data
        do {
            data = try Data(contentsOf: metadataURL)
        } catch {
            return nil
        }

        if let legacy = decodeAndResolveLegacySource(from: data) {
            return legacy
        }

        let library = loadLibrary()
        return library.defaultPlaylist.assetIDs.first.flatMap { library.assets[$0] }
    }

    func saveSource(
        from externalURL: URL,
        maxSourceFileBytes: Int64 = SourceStore.defaultMaxSourceFileBytes
    ) throws -> SourceWallpaper {
        let metadata = try importAsset(from: externalURL, maxSourceFileBytes: maxSourceFileBytes)

        let existingMetadata = (try? Data(contentsOf: metadataURL))
            .flatMap { try? JSONDecoder().decode(SourceWallpaper.self, from: $0) }
        if existingMetadata != metadata {
            let encoded = try JSONEncoder().encode(metadata)
            try writeDataAtomically(encoded, to: metadataURL)
        }

        pruneSourceFiles(keepingFileNames: [metadata.storedFileName])

        return metadata
    }

    func clearSource() throws {
        let fm = FileManager.default
        if fm.fileExists(atPath: metadataURL.path) {
            try fm.removeItem(at: metadataURL)
        }
        for directory in [sourceDirectory, renderedDirectory] {
            guard fm.fileExists(atPath: directory.path) else { continue }
            let items = try fm.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
            for item in items {
                try fm.removeItem(at: item)
            }
        }
    }

    func renderedURL(
        for source: SourceWallpaper,
        display: DisplayProfile,
        cornerRadiusPoints: CGFloat = DisplayProfile.defaultCornerRadiusPoints
    ) -> URL {
        let safePrefix: String
        if Self.isValidSHA256Prefix(source.sha256Prefix) {
            safePrefix = source.sha256Prefix
        } else {
            let filtered = String(
                source.sha256Prefix.lowercased().filter { ch in
                    (ch >= "0" && ch <= "9") || (ch >= "a" && ch <= "f")
                }.prefix(64)
            )
            safePrefix = filtered.isEmpty ? "invalid" : filtered
        }

        let safeExtension: String
        if Self.isValidOutputExtension(source.outputExtension) {
            safeExtension = source.outputExtension
        } else {
            let filtered = String(
                source.outputExtension.filter { ch in
                    ch.isASCII && (ch.isLetter || ch.isNumber)
                }.prefix(16)
            )
            safeExtension = filtered.isEmpty ? "png" : filtered
        }

        let key = display.geometryKey(cornerRadiusPoints: cornerRadiusPoints)
        let fileName = "\(safePrefix)_\(key).\(safeExtension)"
        return renderedDirectory.appendingPathComponent(fileName, isDirectory: false)
    }

    func pruneRenderedCache(keepingHashPrefix activePrefix: String) {
        pruneRenderedCache(keepingHashPrefixes: [activePrefix])
    }

    func pruneRenderedCache(keepingHashPrefixes activePrefixes: Set<String>) {
        let fm = FileManager.default
        guard let items = try? fm.contentsOfDirectory(
            at: renderedDirectory,
            includingPropertiesForKeys: nil
        ) else {
            return
        }

        let expectedPrefixes = activePrefixes.map { "\($0)_" }
        for item in items {
            if Task.isCancelled {
                return
            }
            let name = item.lastPathComponent
            if name.hasPrefix(".reload-") {
                try? fm.removeItem(at: item)
                continue
            }
            if name.hasPrefix(".") || name.hasSuffix(".tmp") {
                continue
            }
            if !expectedPrefixes.contains(where: { name.hasPrefix($0) }) {
                try? fm.removeItem(at: item)
            }
        }
    }

    func pruneSourceFiles(keepingFileNames activeFileNames: Set<String>) {
        let fm = FileManager.default
        guard let existing = try? fm.contentsOfDirectory(
            at: sourceDirectory,
            includingPropertiesForKeys: nil
        ) else {
            return
        }

        for item in existing {
            let name = item.lastPathComponent
            if name.hasPrefix("source_"), !activeFileNames.contains(name) {
                try? fm.removeItem(at: item)
            }
        }
    }

    static func isValidSHA256Prefix(_ value: String) -> Bool {
        guard !value.isEmpty, value.count <= 64 else { return false }
        return value.utf8.allSatisfy { byte in
            (byte >= 0x30 && byte <= 0x39) || (byte >= 0x61 && byte <= 0x66)
        }
    }

    static func isValidOutputExtension(_ value: String) -> Bool {
        guard !value.isEmpty, value.count <= 16 else { return false }
        return value.utf8.allSatisfy { byte in
            (byte >= 0x30 && byte <= 0x39)
                || (byte >= 0x41 && byte <= 0x5A)
                || (byte >= 0x61 && byte <= 0x7A)
        }
    }

    static func isValidStoredFileName(_ value: String) -> Bool {
        guard !value.isEmpty,
              value != ".",
              value != "..",
              !value.contains("/"),
              !value.contains("\0")
        else {
            return false
        }
        return true
    }

    private func decodeAndResolveLegacySource(from data: Data) -> SourceWallpaper? {
        guard let source = try? JSONDecoder().decode(SourceWallpaper.self, from: data) else {
            return nil
        }
        return resolveExistingAsset(source)
    }

    private func resolveExistingAsset(_ source: SourceWallpaper) -> SourceWallpaper? {
        guard Self.isValidSHA256Prefix(source.sha256Prefix),
              Self.isValidOutputExtension(source.outputExtension),
              Self.isValidStoredFileName(source.storedFileName)
        else {
            return nil
        }

        let canonicalSourceDir = FileSystem.canonicalFileURL(sourceDirectory)
        let sourceDirPrefix = canonicalSourceDir.path.hasSuffix("/")
            ? canonicalSourceDir.path
            : canonicalSourceDir.path + "/"

        if isRegularFileInsideSourceDirectory(source.storedURL, sourceDirPrefix: sourceDirPrefix) {
            return source
        }

        let fallbackURL = sourceDirectory.appendingPathComponent(source.storedFileName, isDirectory: false)
        guard isRegularFileInsideSourceDirectory(fallbackURL, sourceDirPrefix: sourceDirPrefix) else {
            return nil
        }

        return SourceWallpaper(
            storedURL: fallbackURL,
            storedFileName: source.storedFileName,
            originalFileName: source.originalFileName,
            originalPath: source.originalPath,
            sha256Prefix: source.sha256Prefix,
            outputExtension: source.outputExtension,
            schemaVersion: source.schemaVersion
        )
    }

    private func isRegularFileInsideSourceDirectory(_ candidateURL: URL, sourceDirPrefix: String) -> Bool {
        guard candidateURL.isFileURL else { return false }
        let canonical = FileSystem.canonicalFileURL(candidateURL)
        guard canonical.path.hasPrefix(sourceDirPrefix) else { return false }
        guard let values = try? canonical.resourceValues(forKeys: [.isRegularFileKey]),
              values.isRegularFile == true
        else {
            return false
        }
        return true
    }

    private func preserveCorruptMetadata() {
        let fm = FileManager.default
        let backupURL = corruptMetadataBackupURL
        Log.wallpaper.error("Corrupt wallpaper metadata detected at \(self.metadataURL.path, privacy: .public)")

        guard !fm.fileExists(atPath: backupURL.path) else {
            Log.wallpaper.warning(
                "Corrupt metadata backup already exists at \(backupURL.path, privacy: .public); preserving existing backup"
            )
            return
        }

        do {
            try fm.copyItem(at: metadataURL, to: backupURL)
            Log.wallpaper.notice("Backed up corrupt metadata to \(backupURL.path, privacy: .public)")
        } catch {
            Log.wallpaper.error(
                "Failed to back up corrupt metadata to \(backupURL.path, privacy: .public): \(error.localizedDescription, privacy: .public)"
            )
        }
    }

    private func writeDataAtomically(_ data: Data, to destinationURL: URL) throws {
        let fm = FileManager.default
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

        let handle = try FileSystem.createExclusiveFileHandle(at: tempURL, mode: 0o644)
        do {
            try handle.write(contentsOf: data)
            try handle.close()
        } catch {
            try? handle.close()
            throw error
        }

        try FileSystem.atomicReplace(from: tempURL, to: destinationURL)
        moved = true
    }
}
