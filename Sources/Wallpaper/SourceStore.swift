import CryptoKit
import Darwin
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
    static let defaultMaxPlaylistAssets: Int = 200

    struct ImportResult: Equatable, Sendable {
        let imported: [SourceWallpaper]
        let skippedCount: Int
        let firstErrorDescription: String?
    }

    let baseDirectory: URL

    var sourceDirectory: URL {
        baseDirectory.appendingPathComponent("Source", isDirectory: true)
    }

    var renderedDirectory: URL {
        baseDirectory.appendingPathComponent("Rendered", isDirectory: true)
    }

    private var metadataURL: URL {
        baseDirectory.appendingPathComponent("source.json", isDirectory: false)
    }

    init(baseDirectory: URL? = nil) {
        if let baseDirectory {
            self.baseDirectory = baseDirectory
        } else {
            let appSupport = FileManager.default.urls(
                for: .applicationSupportDirectory,
                in: .userDomainMask
            ).first ?? URL(fileURLWithPath: NSHomeDirectory())
                .appendingPathComponent("Library/Application Support", isDirectory: true)
            self.baseDirectory = appSupport.appendingPathComponent("Maskerade", isDirectory: true)
        }
    }

    func loadLibrary() -> WallpaperLibrary {
        guard let data = try? Data(contentsOf: metadataURL) else {
            return .empty
        }

        if let decodedV2 = try? JSONDecoder().decode(WallpaperLibrary.self, from: data) {
            var normalized = decodedV2
            var resolvedAssets: [String: SourceWallpaper] = [:]
            for (id, asset) in decodedV2.assets {
                if let resolved = resolveExistingAsset(asset) {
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
            try encoded.write(to: metadataURL, options: .atomic)
        }

        let activeFileNames = Set(normalized.assets.values.map(\.storedFileName))
        pruneSourceFiles(keepingFileNames: activeFileNames)
    }

    func importAsset(
        from externalURL: URL,
        maxSourceFileBytes: Int64 = SourceStore.defaultMaxSourceFileBytes
    ) throws -> SourceWallpaper {
        let resolvedURL = externalURL.resolvingSymlinksInPath()

        let resourceValues = try resolvedURL.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey])
        guard resourceValues.isRegularFile == true else {
            throw SourceStoreError.notARegularFile(externalURL)
        }
        if let fileSize = resourceValues.fileSize, Int64(fileSize) > maxSourceFileBytes {
            throw SourceStoreError.fileTooLarge(externalURL, maxSourceFileBytes)
        }
        guard let (_, outputExtension) = WallpaperRenderer.inspectDecodableOutputFormat(at: resolvedURL) else {
            throw SourceStoreError.unsupportedImage(externalURL)
        }

        let fm = FileManager.default
        try fm.createDirectory(at: sourceDirectory, withIntermediateDirectories: true)
        try fm.createDirectory(at: renderedDirectory, withIntermediateDirectories: true)

        let tempURL = sourceDirectory.appendingPathComponent(
            ".source.\(UUID().uuidString).tmp",
            isDirectory: false
        )
        var tempRemoved = false
        defer {
            if !tempRemoved {
                try? fm.removeItem(at: tempURL)
            }
        }

        let hashPrefix: String
        let byteCount: Int64
        if Self.cloneFile(from: resolvedURL, to: tempURL) {
            (hashPrefix, byteCount) = try Self.hashFile(
                at: tempURL,
                externalURL: externalURL,
                maxBytes: maxSourceFileBytes
            )
        } else {
            (hashPrefix, byteCount) = try Self.streamAndHash(
                from: resolvedURL,
                to: tempURL,
                externalURL: externalURL,
                maxBytes: maxSourceFileBytes
            )
        }

        let originalExt = externalURL.pathExtension.isEmpty
            ? resolvedURL.pathExtension.lowercased()
            : externalURL.pathExtension.lowercased()
        let storedFileName = originalExt.isEmpty ? "source_\(hashPrefix)" : "source_\(hashPrefix).\(originalExt)"
        let storedURL = sourceDirectory.appendingPathComponent(storedFileName, isDirectory: false)

        let existingValues = try? storedURL.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey])
        let storedAlreadyMatches = existingValues?.isRegularFile == true
            && existingValues?.fileSize.map(Int64.init) == byteCount
        if !storedAlreadyMatches {
            try Self.atomicRename(from: tempURL, to: storedURL)
            tempRemoved = true
        }

        return SourceWallpaper(
            storedURL: storedURL,
            storedFileName: storedFileName,
            originalFileName: externalURL.lastPathComponent,
            originalPath: externalURL.path,
            sha256Prefix: hashPrefix,
            outputExtension: outputExtension
        )
    }

    func importAssets(
        from inputURLs: [URL],
        maxSourceFileBytes: Int64 = SourceStore.defaultMaxSourceFileBytes,
        maxFiles: Int = SourceStore.defaultMaxPlaylistAssets
    ) -> ImportResult {
        let candidateFiles = expandInputURLs(inputURLs)
        guard !candidateFiles.isEmpty else {
            return ImportResult(
                imported: [],
                skippedCount: 0,
                firstErrorDescription: "No supported images were found."
            )
        }

        var imported: [SourceWallpaper] = []
        var seenHashes: Set<String> = []
        var skippedCount = 0
        var firstError: String?

        for fileURL in candidateFiles {
            if imported.count >= maxFiles {
                skippedCount += 1
                if firstError == nil {
                    firstError = "Reached the maximum of \(maxFiles) wallpapers per list."
                }
                continue
            }

            do {
                let asset = try importAsset(from: fileURL, maxSourceFileBytes: maxSourceFileBytes)
                if seenHashes.insert(asset.sha256Prefix).inserted {
                    imported.append(asset)
                }
            } catch {
                skippedCount += 1
                if firstError == nil {
                    firstError = error.localizedDescription
                }
            }
        }

        return ImportResult(
            imported: imported,
            skippedCount: skippedCount,
            firstErrorDescription: firstError
        )
    }

    func loadCurrentSource() -> SourceWallpaper? {
        guard let data = try? Data(contentsOf: metadataURL) else {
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
            try encoded.write(to: metadataURL, options: .atomic)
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
        let key = display.geometryKey(cornerRadiusPoints: cornerRadiusPoints)
        let fileName = "\(source.sha256Prefix)_\(key).\(source.outputExtension)"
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
            let name = item.lastPathComponent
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

    private func decodeAndResolveLegacySource(from data: Data) -> SourceWallpaper? {
        guard let source = try? JSONDecoder().decode(SourceWallpaper.self, from: data) else {
            return nil
        }
        return resolveExistingAsset(source)
    }

    private func resolveExistingAsset(_ source: SourceWallpaper) -> SourceWallpaper? {
        let fm = FileManager.default
        if fm.fileExists(atPath: source.storedURL.path) {
            return source
        }

        guard !source.storedFileName.isEmpty, !source.storedFileName.contains("/") else {
            return nil
        }

        let fallbackURL = sourceDirectory.appendingPathComponent(source.storedFileName, isDirectory: false)
        guard fm.fileExists(atPath: fallbackURL.path) else {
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

    private func expandInputURLs(_ inputURLs: [URL]) -> [URL] {
        let fm = FileManager.default
        var expanded: [URL] = []

        for url in inputURLs {
            let values = try? url.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
            if values?.isDirectory == true && values?.isSymbolicLink != true {
                guard let entries = try? fm.contentsOfDirectory(
                    at: url,
                    includingPropertiesForKeys: [.isRegularFileKey, .isDirectoryKey, .isSymbolicLinkKey, .isHiddenKey],
                    options: [.skipsHiddenFiles]
                ) else {
                    continue
                }
                let sortedFiles = entries
                    .filter { entry in
                        let entryValues = try? entry.resourceValues(
                            forKeys: [.isRegularFileKey, .isDirectoryKey, .isSymbolicLinkKey]
                        )
                        if entryValues?.isDirectory == true {
                            return false
                        }
                        if entryValues?.isSymbolicLink == true {
                            let resolved = entry.resolvingSymlinksInPath()
                            let resolvedValues = try? resolved.resourceValues(forKeys: [.isRegularFileKey])
                            return resolvedValues?.isRegularFile == true
                        }
                        return entryValues?.isRegularFile == true
                    }
                    .sorted {
                        $0.lastPathComponent.localizedStandardCompare($1.lastPathComponent) == .orderedAscending
                    }
                expanded.append(contentsOf: sortedFiles)
            } else {
                expanded.append(url)
            }
        }

        return expanded
    }

    private static func cloneFile(from sourceURL: URL, to destinationURL: URL) -> Bool {
        let status: Int32 = sourceURL.withUnsafeFileSystemRepresentation { src in
            destinationURL.withUnsafeFileSystemRepresentation { dst in
                guard let src, let dst else { return -1 }
                return Darwin.clonefile(src, dst, 0)
            }
        }
        return status == 0
    }

    private static func hashFile(
        at fileURL: URL,
        externalURL: URL,
        maxBytes: Int64
    ) throws -> (hashPrefix: String, byteCount: Int64) {
        let readHandle = try FileHandle(forReadingFrom: fileURL)
        defer { try? readHandle.close() }

        var hasher = SHA256()
        var totalBytes: Int64 = 0

        while true {
            let shouldContinue: Bool = try autoreleasepool {
                guard let chunk = try readHandle.read(upToCount: 1_048_576), !chunk.isEmpty else {
                    return false
                }
                totalBytes += Int64(chunk.count)
                if totalBytes > maxBytes {
                    throw SourceStoreError.fileTooLarge(externalURL, maxBytes)
                }
                hasher.update(data: chunk)
                return true
            }
            if !shouldContinue {
                break
            }
        }

        let digest = hasher.finalize()
        let prefix = digest.prefix(8).map { String(format: "%02x", $0) }.joined()
        return (prefix, totalBytes)
    }

    private static func streamAndHash(
        from sourceURL: URL,
        to destinationURL: URL,
        externalURL: URL,
        maxBytes: Int64
    ) throws -> (hashPrefix: String, byteCount: Int64) {
        let readHandle = try FileHandle(forReadingFrom: sourceURL)
        defer { try? readHandle.close() }

        guard FileManager.default.createFile(atPath: destinationURL.path, contents: nil) else {
            throw CocoaError(.fileWriteUnknown)
        }
        let writeHandle = try FileHandle(forWritingTo: destinationURL)
        var writeClosed = false
        defer {
            if !writeClosed {
                try? writeHandle.close()
            }
        }

        var hasher = SHA256()
        var totalBytes: Int64 = 0

        while true {
            let shouldContinue: Bool = try autoreleasepool {
                guard let chunk = try readHandle.read(upToCount: 1_048_576), !chunk.isEmpty else {
                    return false
                }
                totalBytes += Int64(chunk.count)
                if totalBytes > maxBytes {
                    throw SourceStoreError.fileTooLarge(externalURL, maxBytes)
                }
                hasher.update(data: chunk)
                try writeHandle.write(contentsOf: chunk)
                return true
            }
            if !shouldContinue {
                break
            }
        }

        try writeHandle.close()
        writeClosed = true

        let digest = hasher.finalize()
        let prefix = digest.prefix(8).map { String(format: "%02x", $0) }.joined()
        return (prefix, totalBytes)
    }

    private static func atomicRename(from sourceURL: URL, to destinationURL: URL) throws {
        let status: Int32 = sourceURL.withUnsafeFileSystemRepresentation { src in
            destinationURL.withUnsafeFileSystemRepresentation { dst in
                guard let src, let dst else {
                    errno = EINVAL
                    return -1
                }
                return Darwin.rename(src, dst)
            }
        }
        if status != 0 {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
    }
}
