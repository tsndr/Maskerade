import CryptoKit
import Darwin
import Foundation

enum AppPaths {
    static let defaultBundleIdentifier = "dev.tsndr.maskerade"
    static let appFolderName = "Maskerade"

    static func applicationSupportDirectory(fileManager: FileManager = .default) -> URL {
        let base = fileManager.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? fileManager.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support", isDirectory: true)
        return base.appendingPathComponent(appFolderName, isDirectory: true)
    }

    static func cachesDirectory(
        bundleIdentifier: String? = Bundle.main.bundleIdentifier,
        fileManager: FileManager = .default
    ) -> URL {
        let base = fileManager.urls(for: .cachesDirectory, in: .userDomainMask).first
            ?? fileManager.homeDirectoryForCurrentUser.appendingPathComponent("Library/Caches", isDirectory: true)
        let id = bundleIdentifier ?? defaultBundleIdentifier
        return base.appendingPathComponent(id, isDirectory: true)
    }

    static func isTranslocatedOrDiskImage(bundleURL: URL) -> Bool {
        let resolvedPath = resolveExistingAncestorSymlinks(bundleURL).standardizedFileURL.path(percentEncoded: false)
        let standardizedPath = bundleURL.standardizedFileURL.path(percentEncoded: false)
        return isTranslocatedOrDiskImagePath(resolvedPath) || isTranslocatedOrDiskImagePath(standardizedPath)
    }

    private static func resolveExistingAncestorSymlinks(_ url: URL) -> URL {
        let fm = FileManager.default
        var current = url.standardizedFileURL
        var trailingComponents: [String] = []

        while !fm.fileExists(atPath: current.path(percentEncoded: false)) {
            let parent = current.deletingLastPathComponent()
            if parent.path(percentEncoded: false) == current.path(percentEncoded: false) {
                break
            }
            trailingComponents.append(current.lastPathComponent)
            current = parent
        }

        var resolved = current.resolvingSymlinksInPath()
        for component in trailingComponents.reversed() {
            resolved.appendPathComponent(component)
        }
        return resolved
    }

    private static func isTranslocatedOrDiskImagePath(_ path: String) -> Bool {
        path.hasPrefix("/Volumes/") || path.contains("/AppTranslocation/")
    }
}

enum FileSystemError: Error, Equatable {
    case sizeLimitExceeded(Int64)
}

enum FileSystem {
    static func atomicReplace(from sourceURL: URL, to destinationURL: URL) throws {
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
            let err = errno
            if err == EXDEV {
                _ = try FileManager.default.replaceItemAt(destinationURL, withItemAt: sourceURL)
            } else {
                throw POSIXError(POSIXErrorCode(rawValue: err) ?? .EIO)
            }
        }
    }

    static func canonicalFileURL(_ url: URL) -> URL {
        url.resolvingSymlinksInPath().standardizedFileURL
    }

    static func createExclusiveFileHandle(at url: URL, mode: mode_t = 0o600) throws -> FileHandle {
        let fd: Int32 = url.withUnsafeFileSystemRepresentation { ptr in
            guard let ptr else {
                errno = EINVAL
                return -1
            }
            return Darwin.open(ptr, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW, mode)
        }
        if fd < 0 {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        return FileHandle(fileDescriptor: fd, closeOnDealloc: true)
    }

    static func sha256(
        of sourceURL: URL,
        maxBytes: Int64? = nil,
        copyTo destinationURL: URL? = nil,
        checkCancellation: Bool = false
    ) throws -> (digestHex: String, byteCount: Int64) {
        let readHandle = try FileHandle(forReadingFrom: sourceURL)
        defer { try? readHandle.close() }

        let writeHandle: FileHandle?
        if let destinationURL {
            writeHandle = try createExclusiveFileHandle(at: destinationURL, mode: 0o644)
        } else {
            writeHandle = nil
        }
        var writeClosed = false
        defer {
            if let writeHandle, !writeClosed {
                try? writeHandle.close()
            }
        }

        var hasher = SHA256()
        var totalBytes: Int64 = 0

        while true {
            if checkCancellation && Task.isCancelled {
                throw CancellationError()
            }
            let shouldContinue: Bool = try autoreleasepool {
                guard let chunk = try readHandle.read(upToCount: 1_048_576), !chunk.isEmpty else {
                    return false
                }
                totalBytes += Int64(chunk.count)
                if let maxBytes, totalBytes > maxBytes {
                    throw FileSystemError.sizeLimitExceeded(maxBytes)
                }
                hasher.update(data: chunk)
                if let writeHandle {
                    try writeHandle.write(contentsOf: chunk)
                }
                return true
            }
            if !shouldContinue {
                break
            }
        }

        if let writeHandle {
            try writeHandle.close()
            writeClosed = true
        }

        let digest = hasher.finalize()
        return (digest.hexString, totalBytes)
    }
}

extension SHA256.Digest {
    var hexString: String {
        map { String(format: "%02x", $0) }.joined()
    }
}
