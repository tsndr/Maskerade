import CryptoKit
import Foundation

struct SourceWallpaper: Codable, Equatable, Sendable {
    let storedURL: URL
    let originalFileName: String
    let originalPath: String
    let sha256Prefix: String
    let outputExtension: String
}

struct SourceStore: Sendable {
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

    func loadCurrentSource() -> SourceWallpaper? {
        guard let data = try? Data(contentsOf: metadataURL),
              let source = try? JSONDecoder().decode(SourceWallpaper.self, from: data),
              FileManager.default.fileExists(atPath: source.storedURL.path)
        else {
            return nil
        }
        return source
    }

    func saveSource(from externalURL: URL) throws -> SourceWallpaper {
        let fm = FileManager.default
        try fm.createDirectory(at: sourceDirectory, withIntermediateDirectories: true)
        try fm.createDirectory(at: renderedDirectory, withIntermediateDirectories: true)

        let hashPrefix = try Self.sha256Prefix(of: externalURL)
        let originalExt = externalURL.pathExtension.lowercased()
        let storedFileName = originalExt.isEmpty ? "source_\(hashPrefix)" : "source_\(hashPrefix).\(originalExt)"
        let storedURL = sourceDirectory.appendingPathComponent(storedFileName, isDirectory: false)

        if !fm.fileExists(atPath: storedURL.path) {
            let tempURL = sourceDirectory.appendingPathComponent(".\(storedFileName).\(UUID().uuidString).tmp")
            defer { try? fm.removeItem(at: tempURL) }
            try fm.copyItem(at: externalURL, to: tempURL)
            try fm.moveItem(at: tempURL, to: storedURL)
        }

        // Clean up older source copies so Source/ only retains the active wallpaper.
        if let existing = try? fm.contentsOfDirectory(at: sourceDirectory, includingPropertiesForKeys: nil) {
            for item in existing where item.lastPathComponent != storedFileName {
                try? fm.removeItem(at: item)
            }
        }

        let (_, outputExtension) = WallpaperRenderer.preferredOutputFormat(for: storedURL)
        let metadata = SourceWallpaper(
            storedURL: storedURL,
            originalFileName: externalURL.lastPathComponent,
            originalPath: externalURL.path,
            sha256Prefix: hashPrefix,
            outputExtension: outputExtension
        )

        let encoded = try JSONEncoder().encode(metadata)
        try encoded.write(to: metadataURL, options: .atomic)
        return metadata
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
        let fm = FileManager.default
        guard let items = try? fm.contentsOfDirectory(
            at: renderedDirectory,
            includingPropertiesForKeys: nil
        ) else {
            return
        }

        let expectedPrefix = "\(activePrefix)_"
        for item in items where !item.lastPathComponent.hasPrefix(expectedPrefix) {
            try? fm.removeItem(at: item)
        }
    }

    private static func sha256Prefix(of fileURL: URL) throws -> String {
        let handle = try FileHandle(forReadingFrom: fileURL)
        defer { try? handle.close() }

        var hasher = SHA256()
        while autoreleasepool(invoking: {
            let chunk = handle.readData(ofLength: 1_048_576)
            guard !chunk.isEmpty else { return false }
            hasher.update(data: chunk)
            return true
        }) {}

        let digest = hasher.finalize()
        return digest.prefix(8).map { String(format: "%02x", $0) }.joined()
    }
}
