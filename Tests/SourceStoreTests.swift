import CoreGraphics
import ImageIO
import UniformTypeIdentifiers
import XCTest
@testable import Maskerade

final class SourceStoreTests: XCTestCase {
    private var tempDir: URL!

    override func setUpWithError() throws {
        tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("MaskeradeSourceStoreTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        if let tempDir {
            try? FileManager.default.removeItem(at: tempDir)
        }
    }

    func testSaveLoadAndPruneRenderedCache() throws {
        let externalURL = tempDir.appendingPathComponent("photo.png")
        try writeTinyPNG(to: externalURL)

        let storeDir = tempDir.appendingPathComponent("Store", isDirectory: true)
        let store = SourceStore(baseDirectory: storeDir)

        let saved = try store.saveSource(from: externalURL)
        XCTAssertEqual(saved.originalFileName, "photo.png")
        XCTAssertEqual(saved.outputExtension, "png")
        XCTAssertTrue(FileManager.default.fileExists(atPath: saved.storedURL.path))

        let loaded = store.loadCurrentSource()
        XCTAssertEqual(loaded, saved)

        // Populate Rendered/ with one active file and one stale file.
        let display = DisplayProfile(
            displayID: 1,
            uuid: "U1",
            localizedName: "Main",
            pixelWidth: 1920,
            pixelHeight: 1080,
            backingScaleFactor: 2.0,
            menuBarHeightPx: 48
        )
        let activeRendered = store.renderedURL(for: saved, display: display)
        let staleRendered = store.renderedDirectory.appendingPathComponent("deadbeef_1920x1080_s2_b48_r16.3.png")
        try Data("active".utf8).write(to: activeRendered)
        try Data("stale".utf8).write(to: staleRendered)

        store.pruneRenderedCache(keepingHashPrefix: saved.sha256Prefix)

        XCTAssertTrue(FileManager.default.fileExists(atPath: activeRendered.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: staleRendered.path))
    }

    func testSaveSourceRejectsInvalidInputsWithoutMutatingExistingStore() throws {
        let storeDir = tempDir.appendingPathComponent("Store", isDirectory: true)
        let store = SourceStore(baseDirectory: storeDir)

        let validURL = tempDir.appendingPathComponent("valid.png")
        try writeTinyPNG(to: validURL)
        let saved = try store.saveSource(from: validURL)
        let metadataURL = storeDir.appendingPathComponent("source.json")
        let originalMetadata = try Data(contentsOf: metadataURL)

        let directoryInput = tempDir.appendingPathComponent("not-a-file", isDirectory: true)
        try FileManager.default.createDirectory(at: directoryInput, withIntermediateDirectories: true)
        XCTAssertThrowsError(try store.saveSource(from: directoryInput)) { error in
            XCTAssertEqual(error as? SourceStoreError, .notARegularFile(directoryInput))
        }

        let oversizedURL = tempDir.appendingPathComponent("oversized.png")
        try writeTinyPNG(to: oversizedURL)
        XCTAssertThrowsError(try store.saveSource(from: oversizedURL, maxSourceFileBytes: 10)) { error in
            XCTAssertEqual(error as? SourceStoreError, .fileTooLarge(oversizedURL, 10))
        }

        let corruptURL = tempDir.appendingPathComponent("corrupt.png")
        try Data("not an image".utf8).write(to: corruptURL)
        XCTAssertThrowsError(try store.saveSource(from: corruptURL)) { error in
            XCTAssertEqual(error as? SourceStoreError, .unsupportedImage(corruptURL))
        }

        XCTAssertEqual(store.loadCurrentSource(), saved)
        XCTAssertEqual(try Data(contentsOf: metadataURL), originalMetadata)
        XCTAssertTrue(FileManager.default.fileExists(atPath: saved.storedURL.path))

        let sourceItems = try FileManager.default.contentsOfDirectory(
            at: store.sourceDirectory,
            includingPropertiesForKeys: nil
        )
        XCTAssertFalse(sourceItems.contains { $0.lastPathComponent.hasSuffix(".tmp") })
    }

    func testSaveSourceDereferencesSymlink() throws {
        let targetURL = tempDir.appendingPathComponent("real.png")
        try writeTinyPNG(to: targetURL)
        let symlinkURL = tempDir.appendingPathComponent("linked.png")
        try FileManager.default.createSymbolicLink(at: symlinkURL, withDestinationURL: targetURL)

        let store = SourceStore(baseDirectory: tempDir.appendingPathComponent("Store", isDirectory: true))
        let saved = try store.saveSource(from: symlinkURL)

        let values = try saved.storedURL.resourceValues(forKeys: [.isSymbolicLinkKey, .isRegularFileKey])
        XCTAssertEqual(values.isSymbolicLink, false)
        XCTAssertEqual(values.isRegularFile, true)

        try FileManager.default.removeItem(at: symlinkURL)
        try FileManager.default.removeItem(at: targetURL)

        XCTAssertEqual(store.loadCurrentSource(), saved)
        XCTAssertTrue(WallpaperRenderer.canDecodeImage(at: saved.storedURL))
    }

    func testReplacingSourceCleansUpPreviousSourceFilesAndSupportsExtensionlessImages() throws {
        let store = SourceStore(baseDirectory: tempDir.appendingPathComponent("Store", isDirectory: true))

        let firstURL = tempDir.appendingPathComponent("first.png")
        try writeTinyPNG(to: firstURL, r: 220, g: 20, b: 20)
        let firstSaved = try store.saveSource(from: firstURL)

        let secondURL = tempDir.appendingPathComponent("extensionless_image")
        try writeTinyPNG(to: secondURL, r: 20, g: 20, b: 220)
        let secondSaved = try store.saveSource(from: secondURL)

        XCTAssertNotEqual(firstSaved.sha256Prefix, secondSaved.sha256Prefix)
        XCTAssertEqual(secondSaved.storedFileName, "source_\(secondSaved.sha256Prefix)")
        XCTAssertEqual(secondSaved.outputExtension, "png")
        XCTAssertFalse(FileManager.default.fileExists(atPath: firstSaved.storedURL.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: secondSaved.storedURL.path))
        XCTAssertEqual(store.loadCurrentSource(), secondSaved)

        let sourceNames = try FileManager.default.contentsOfDirectory(
            at: store.sourceDirectory,
            includingPropertiesForKeys: nil
        ).map(\.lastPathComponent)
        XCTAssertEqual(sourceNames, [secondSaved.storedFileName])
    }

    func testLoadCurrentSourceSupportsLegacyMetadataAndRelativeFallback() throws {
        let storeDir = tempDir.appendingPathComponent("Store", isDirectory: true)
        let store = SourceStore(baseDirectory: storeDir)
        try FileManager.default.createDirectory(at: store.sourceDirectory, withIntermediateDirectories: true)

        let fileName = "source_1234abcd.png"
        let actualFileURL = store.sourceDirectory.appendingPathComponent(fileName)
        try writeTinyPNG(to: actualFileURL)

        let movedURL = URL(fileURLWithPath: "/nonexistent/moved/Source/\(fileName)")
        let legacyJSON: [String: Any] = [
            "storedURL": movedURL.absoluteString,
            "originalFileName": "wallpaper.png",
            "originalPath": "/Users/example/Pictures/wallpaper.png",
            "sha256Prefix": "1234abcd",
            "outputExtension": "png",
        ]
        let jsonData = try JSONSerialization.data(withJSONObject: legacyJSON)
        try jsonData.write(to: storeDir.appendingPathComponent("source.json"))

        let loaded = try XCTUnwrap(store.loadCurrentSource())
        XCTAssertEqual(loaded.storedFileName, fileName)
        XCTAssertEqual(loaded.schemaVersion, 1)
        XCTAssertEqual(loaded.storedURL.standardizedFileURL, actualFileURL.standardizedFileURL)
        XCTAssertEqual(loaded.originalFileName, "wallpaper.png")
        XCTAssertEqual(loaded.sha256Prefix, "1234abcd")
    }

    func testLoadCurrentSourceReturnsNilOnMissingCorruptOrOrphanedMetadata() throws {
        let storeDir = tempDir.appendingPathComponent("Store", isDirectory: true)
        let store = SourceStore(baseDirectory: storeDir)

        XCTAssertNil(store.loadCurrentSource())

        try FileManager.default.createDirectory(at: storeDir, withIntermediateDirectories: true)
        let metadataURL = storeDir.appendingPathComponent("source.json")
        try Data("{corrupt json".utf8).write(to: metadataURL)
        XCTAssertNil(store.loadCurrentSource())

        let validURL = tempDir.appendingPathComponent("valid.png")
        try writeTinyPNG(to: validURL)
        let saved = try store.saveSource(from: validURL)
        try FileManager.default.removeItem(at: saved.storedURL)
        XCTAssertNil(store.loadCurrentSource())
    }

    func testPruneRenderedCacheKeepingHashPrefixRemovesOldHashesAndPreservesGeometriesAndTempFiles() throws {
        let store = SourceStore(baseDirectory: tempDir.appendingPathComponent("Store", isDirectory: true))
        let externalURL = tempDir.appendingPathComponent("photo.png")
        try writeTinyPNG(to: externalURL)
        let saved = try store.saveSource(from: externalURL)

        let activeDisplay = DisplayProfile(
            displayID: 1,
            uuid: "U1",
            localizedName: "Main",
            pixelWidth: 1920,
            pixelHeight: 1080,
            backingScaleFactor: 2.0,
            menuBarHeightPx: 48
        )
        let disconnectedDisplay = DisplayProfile(
            displayID: 2,
            uuid: "U2",
            localizedName: "External",
            pixelWidth: 2560,
            pixelHeight: 1440,
            backingScaleFactor: 2.0,
            menuBarHeightPx: 50
        )

        let activeURL = store.renderedURL(for: saved, display: activeDisplay)
        let disconnectedURL = store.renderedURL(for: saved, display: disconnectedDisplay)
        let staleHashURL = store.renderedDirectory.appendingPathComponent("deadbeef_1920x1080_s2_b48_r16.3.png")
        let dotFileURL = store.renderedDirectory.appendingPathComponent(".keep")
        let tempFileURL = store.renderedDirectory.appendingPathComponent("deadbeef_pending.png.tmp")

        for url in [activeURL, disconnectedURL, staleHashURL, dotFileURL, tempFileURL] {
            try Data("x".utf8).write(to: url)
        }

        store.pruneRenderedCache(keepingHashPrefix: saved.sha256Prefix)

        XCTAssertTrue(FileManager.default.fileExists(atPath: activeURL.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: disconnectedURL.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: dotFileURL.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: tempFileURL.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: staleHashURL.path))
    }

    func testClearSourceRemovesMetadataSourceAndRenderedFiles() throws {
        let storeDir = tempDir.appendingPathComponent("Store", isDirectory: true)
        let store = SourceStore(baseDirectory: storeDir)
        let externalURL = tempDir.appendingPathComponent("photo.png")
        try writeTinyPNG(to: externalURL)

        let saved = try store.saveSource(from: externalURL)
        let renderedFile = store.renderedDirectory.appendingPathComponent("\(saved.sha256Prefix)_test.png")
        try Data("rendered".utf8).write(to: renderedFile)

        try store.clearSource()

        XCTAssertFalse(FileManager.default.fileExists(atPath: storeDir.appendingPathComponent("source.json").path))
        XCTAssertNil(store.loadCurrentSource())
        XCTAssertTrue(
            try FileManager.default.contentsOfDirectory(
                at: store.sourceDirectory,
                includingPropertiesForKeys: nil
            ).isEmpty
        )
        XCTAssertTrue(
            try FileManager.default.contentsOfDirectory(
                at: store.renderedDirectory,
                includingPropertiesForKeys: nil
            ).isEmpty
        )
    }

    func testSaveSourceReusesExistingFileAndSkipsMetadataRewriteWhenUnchanged() throws {
        let storeDir = tempDir.appendingPathComponent("Store", isDirectory: true)
        let store = SourceStore(baseDirectory: storeDir)
        let metadataURL = storeDir.appendingPathComponent("source.json")

        let externalURL = tempDir.appendingPathComponent("photo.png")
        try writeTinyPNG(to: externalURL)

        let firstSaved = try store.saveSource(from: externalURL)
        let initialStoredID = try firstSaved.storedURL.resourceValues(forKeys: [.fileResourceIdentifierKey]).fileResourceIdentifier as? NSObject
        let initialMetaID = try metadataURL.resourceValues(forKeys: [.fileResourceIdentifierKey]).fileResourceIdentifier as? NSObject

        // Re-saving the exact same path and content should not rewrite stored file or source.json.
        let secondSaved = try store.saveSource(from: externalURL)
        XCTAssertEqual(secondSaved, firstSaved)
        let secondStoredID = try secondSaved.storedURL.resourceValues(forKeys: [.fileResourceIdentifierKey]).fileResourceIdentifier as? NSObject
        let secondMetaID = try metadataURL.resourceValues(forKeys: [.fileResourceIdentifierKey]).fileResourceIdentifier as? NSObject
        XCTAssertEqual(secondStoredID, initialStoredID)
        XCTAssertEqual(secondMetaID, initialMetaID)

        // Saving an identical copy from a different path reuses storedURL but updates source.json.
        let copyURL = tempDir.appendingPathComponent("photo-copy.png")
        try FileManager.default.copyItem(at: externalURL, to: copyURL)
        let thirdSaved = try store.saveSource(from: copyURL)
        XCTAssertEqual(thirdSaved.storedURL, firstSaved.storedURL)
        XCTAssertEqual(thirdSaved.originalFileName, "photo-copy.png")
        let thirdStoredID = try thirdSaved.storedURL.resourceValues(forKeys: [.fileResourceIdentifierKey]).fileResourceIdentifier as? NSObject
        XCTAssertEqual(thirdStoredID, initialStoredID)
        XCTAssertEqual(store.loadCurrentSource()?.originalFileName, "photo-copy.png")
    }

    private func writeTinyPNG(to url: URL, r: UInt8 = 128, g: UInt8 = 128, b: UInt8 = 128) throws {
        let space = CGColorSpace(name: CGColorSpace.sRGB)!
        let ctx = try XCTUnwrap(
            CGContext(
                data: nil,
                width: 4,
                height: 4,
                bitsPerComponent: 8,
                bytesPerRow: 16,
                space: space,
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
            )
        )
        ctx.setFillColor(red: CGFloat(r) / 255.0, green: CGFloat(g) / 255.0, blue: CGFloat(b) / 255.0, alpha: 1)
        ctx.fill(CGRect(x: 0, y: 0, width: 4, height: 4))
        let image = try XCTUnwrap(ctx.makeImage())
        let dest = try XCTUnwrap(CGImageDestinationCreateWithURL(url as CFURL, UTType.png.identifier as CFString, 1, nil))
        CGImageDestinationAddImage(dest, image, nil)
        XCTAssertTrue(CGImageDestinationFinalize(dest))
    }
}
