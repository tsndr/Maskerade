import Darwin
import Foundation
import UniformTypeIdentifiers

struct SourceImporter: Sendable {
    typealias OutputExtensionInspector = @Sendable (URL) -> String?

    struct ExpandedInput: Sendable {
        let candidates: [URL]
        let preSkippedCount: Int
        let firstPreSkippedError: String?
    }

    let sourceDirectory: URL
    let renderedDirectory: URL
    private let inspectOutputFormat: OutputExtensionInspector

    init(
        sourceDirectory: URL,
        renderedDirectory: URL,
        inspectOutputFormat: @escaping OutputExtensionInspector = SourceImporter.defaultInspectOutputFormat
    ) {
        self.sourceDirectory = sourceDirectory
        self.renderedDirectory = renderedDirectory
        self.inspectOutputFormat = inspectOutputFormat
    }

    static func defaultInspectOutputFormat(at url: URL) -> String? {
        WallpaperRenderer.inspectDecodableOutputFormat(at: url)?.fileExtension
    }

    func importAsset(
        from externalURL: URL,
        maxSourceFileBytes: Int64 = SourceStore.defaultMaxSourceFileBytes
    ) throws -> SourceWallpaper {
        if Task.isCancelled {
            throw CancellationError()
        }

        let resolvedURL = externalURL.resolvingSymlinksInPath()

        let resourceValues = try resolvedURL.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey])
        guard resourceValues.isRegularFile == true else {
            throw SourceStoreError.notARegularFile(externalURL)
        }
        if let fileSize = resourceValues.fileSize, Int64(fileSize) > maxSourceFileBytes {
            throw SourceStoreError.fileTooLarge(externalURL, maxSourceFileBytes)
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
                Self.clearBSDFlags(at: tempURL)
                try? fm.removeItem(at: tempURL)
            }
        }

        // Copy or clone into our private temp file first, then inspect image format to avoid TOCTOU.
        let digestHex: String
        let byteCount: Int64
        do {
            if Self.cloneAndSanitizeFile(from: resolvedURL, to: tempURL) {
                (digestHex, byteCount) = try FileSystem.sha256(
                    of: tempURL,
                    maxBytes: maxSourceFileBytes,
                    copyTo: nil,
                    checkCancellation: true
                )
            } else {
                (digestHex, byteCount) = try FileSystem.sha256(
                    of: resolvedURL,
                    maxBytes: maxSourceFileBytes,
                    copyTo: tempURL,
                    checkCancellation: true
                )
            }
        } catch FileSystemError.sizeLimitExceeded(let limit) {
            throw SourceStoreError.fileTooLarge(externalURL, limit)
        }

        if Task.isCancelled {
            throw CancellationError()
        }

        guard let outputExtension = inspectOutputFormat(tempURL),
              SourceStore.isValidOutputExtension(outputExtension)
        else {
            throw SourceStoreError.unsupportedImage(externalURL)
        }

        let hashPrefix = String(digestHex.prefix(16))
        let originalExt = externalURL.pathExtension.isEmpty
            ? resolvedURL.pathExtension.lowercased()
            : externalURL.pathExtension.lowercased()
        let safeOriginalExt = SourceStore.isValidOutputExtension(originalExt) ? originalExt : ""
        let storedFileName = safeOriginalExt.isEmpty ? "source_\(hashPrefix)" : "source_\(hashPrefix).\(safeOriginalExt)"
        let storedURL = sourceDirectory.appendingPathComponent(storedFileName, isDirectory: false)

        let existingValues = try? storedURL.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey])
        let storedAlreadyMatches = existingValues?.isRegularFile == true
            && existingValues?.fileSize.map(Int64.init) == byteCount
        if !storedAlreadyMatches {
            try FileSystem.atomicReplace(from: tempURL, to: storedURL)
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
        maxFiles: Int = WallpaperPlaylist.defaultMaxPlaylistAssets
    ) -> SourceStore.ImportResult {
        if Task.isCancelled {
            return SourceStore.ImportResult(imported: [], skippedCount: 0, firstErrorDescription: nil)
        }

        let expanded = expandInputURLs(inputURLs)
        if Task.isCancelled {
            return SourceStore.ImportResult(imported: [], skippedCount: 0, firstErrorDescription: nil)
        }

        guard !expanded.candidates.isEmpty else {
            return SourceStore.ImportResult(
                imported: [],
                skippedCount: expanded.preSkippedCount,
                firstErrorDescription: expanded.firstPreSkippedError ?? "No supported images were found."
            )
        }

        var imported: [SourceWallpaper] = []
        var seenHashes: Set<String> = []
        var skippedCount = expanded.preSkippedCount
        var firstError: String? = expanded.firstPreSkippedError

        for fileURL in expanded.candidates {
            if Task.isCancelled {
                break
            }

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
            } catch is CancellationError {
                break
            } catch {
                skippedCount += 1
                if firstError == nil {
                    firstError = error.localizedDescription
                }
            }
        }

        return SourceStore.ImportResult(
            imported: imported,
            skippedCount: skippedCount,
            firstErrorDescription: firstError
        )
    }

    func expandInputURLs(_ inputURLs: [URL]) -> ExpandedInput {
        let fm = FileManager.default
        var candidates: [URL] = []
        var preSkippedCount = 0
        var firstPreSkippedError: String?

        for url in inputURLs {
            if Task.isCancelled {
                break
            }

            let resolvedInput = url.resolvingSymlinksInPath()
            let resolvedValues = try? resolvedInput.resourceValues(forKeys: [.isDirectoryKey])
            if resolvedValues?.isDirectory == true {
                guard let enumerator = fm.enumerator(
                    at: resolvedInput,
                    includingPropertiesForKeys: [.isRegularFileKey, .isDirectoryKey, .isSymbolicLinkKey, .isHiddenKey],
                    options: [.skipsSubdirectoryDescendants, .skipsHiddenFiles]
                ) else {
                    continue
                }

                var directoryFiles: [URL] = []
                while let entry = enumerator.nextObject() as? URL {
                    if Task.isCancelled {
                        break
                    }

                    let entryValues = try? entry.resourceValues(
                        forKeys: [.isRegularFileKey, .isDirectoryKey, .isSymbolicLinkKey]
                    )
                    if entryValues?.isDirectory == true {
                        continue
                    }

                    let isRegular: Bool
                    if entryValues?.isSymbolicLink == true {
                        let resolvedEntry = entry.resolvingSymlinksInPath()
                        let resolvedEntryValues = try? resolvedEntry.resourceValues(forKeys: [.isRegularFileKey])
                        isRegular = resolvedEntryValues?.isRegularFile == true
                    } else {
                        isRegular = entryValues?.isRegularFile == true
                    }
                    guard isRegular else { continue }

                    if Self.isKnownNonImageExtension(entry) {
                        preSkippedCount += 1
                        if firstPreSkippedError == nil {
                            firstPreSkippedError = SourceStoreError.unsupportedImage(entry).localizedDescription
                        }
                        continue
                    }

                    directoryFiles.append(entry)
                }

                directoryFiles.sort {
                    $0.lastPathComponent.localizedStandardCompare($1.lastPathComponent) == .orderedAscending
                }
                candidates.append(contentsOf: directoryFiles)
            } else {
                candidates.append(url)
            }
        }

        return ExpandedInput(
            candidates: candidates,
            preSkippedCount: preSkippedCount,
            firstPreSkippedError: firstPreSkippedError
        )
    }

    private static func isKnownNonImageExtension(_ url: URL) -> Bool {
        let ext = url.pathExtension
        guard !ext.isEmpty else { return false }
        guard let type = UTType(filenameExtension: ext) else { return false }
        if type.conforms(to: .image) {
            return false
        }
        return !type.isDynamic
    }

    private static func cloneAndSanitizeFile(from sourceURL: URL, to destinationURL: URL) -> Bool {
        let cloneStatus: Int32 = sourceURL.withUnsafeFileSystemRepresentation { src in
            destinationURL.withUnsafeFileSystemRepresentation { dst in
                guard let src, let dst else { return -1 }
                return Darwin.clonefile(src, dst, 0)
            }
        }
        guard cloneStatus == 0 else {
            return false
        }

        // Cloned APFS files inherit BSD flags (such as Finder's UF_IMMUTABLE lock), permissions, and quarantine xattrs.
        let sanitized: Bool = destinationURL.withUnsafeFileSystemRepresentation { dst in
            guard let dst else { return false }
            guard Darwin.chflags(dst, 0) == 0 else { return false }
            guard Darwin.chmod(dst, 0o644) == 0 else { return false }
            _ = Darwin.removexattr(dst, "com.apple.quarantine", XATTR_NOFOLLOW)
            return true
        }

        if !sanitized {
            clearBSDFlags(at: destinationURL)
            try? FileManager.default.removeItem(at: destinationURL)
            return false
        }

        return true
    }

    private static func clearBSDFlags(at url: URL) {
        url.withUnsafeFileSystemRepresentation { ptr in
            if let ptr {
                _ = Darwin.chflags(ptr, 0)
            }
        }
    }
}
