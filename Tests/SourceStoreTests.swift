import CoreGraphics
import Darwin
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

    func testPruneRenderedCacheKeepingHashPrefixRemovesOldHashesAndLegacyReloadHops() throws {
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
        let staleReloadURL = store.renderedDirectory.appendingPathComponent(".reload-1234.png")
        let dotFileURL = store.renderedDirectory.appendingPathComponent(".keep")
        let tempFileURL = store.renderedDirectory.appendingPathComponent("deadbeef_pending.png.tmp")

        for url in [activeURL, disconnectedURL, staleHashURL, staleReloadURL, dotFileURL, tempFileURL] {
            try Data("x".utf8).write(to: url)
        }

        store.pruneRenderedCache(keepingHashPrefix: saved.sha256Prefix)

        XCTAssertTrue(FileManager.default.fileExists(atPath: activeURL.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: disconnectedURL.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: dotFileURL.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: tempFileURL.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: staleHashURL.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: staleReloadURL.path))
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

    func testLoadLibraryMigratesLegacyV1SourceAndSavesV2WithOverridesAndPruning() throws {
        let storeDir = tempDir.appendingPathComponent("Store", isDirectory: true)
        let store = SourceStore(baseDirectory: storeDir)

        let v1Image = tempDir.appendingPathComponent("legacy.png")
        try writeTinyPNG(to: v1Image, r: 10, g: 100, b: 200)
        let savedV1 = try store.saveSource(from: v1Image)

        // Loading via v2 API migrates the single v1 source into defaultPlaylist.
        let migrated = store.loadLibrary()
        XCTAssertEqual(migrated.schemaVersion, WallpaperLibrary.currentSchemaVersion)
        XCTAssertEqual(migrated.defaultPlaylist.assetIDs, [savedV1.sha256Prefix])
        XCTAssertEqual(migrated.assets[savedV1.sha256Prefix], savedV1)
        XCTAssertTrue(migrated.displayOverrides.isEmpty)

        // Import a folder containing 2 valid images, 1 hidden file, and 1 non-image file.
        let folderURL = tempDir.appendingPathComponent("Folder", isDirectory: true)
        try FileManager.default.createDirectory(at: folderURL, withIntermediateDirectories: true)
        let imgA = folderURL.appendingPathComponent("01_alpha.png")
        let imgB = folderURL.appendingPathComponent("02_beta.png")
        let hidden = folderURL.appendingPathComponent(".hidden.png")
        let badFile = folderURL.appendingPathComponent("notes.txt")
        try writeTinyPNG(to: imgA, r: 200, g: 10, b: 10)
        try writeTinyPNG(to: imgB, r: 10, g: 200, b: 10)
        try writeTinyPNG(to: hidden, r: 50, g: 50, b: 50)
        try Data("not an image".utf8).write(to: badFile)

        let importResult = store.importAssets(from: [folderURL])
        XCTAssertEqual(importResult.imported.map(\.originalFileName), ["01_alpha.png", "02_beta.png"])
        XCTAssertEqual(importResult.skippedCount, 1)
        XCTAssertNotNil(importResult.firstErrorDescription)

        // Save v2 library with shared default and a display override.
        var library = migrated
        library.registerAssets(importResult.imported)
        let overridePlaylist = WallpaperPlaylist(
            assetIDs: importResult.imported.map(\.sha256Prefix),
            shuffle: ShuffleSettings(interval: .every15Minutes, order: .sequential)
        )
        library.setPlaylist(overridePlaylist, for: .display(uuid: "DISP-EXT"))
        try store.saveLibrary(library)

        let reloaded = store.loadLibrary()
        XCTAssertEqual(reloaded.defaultPlaylist.assetIDs, [savedV1.sha256Prefix])
        XCTAssertEqual(reloaded.displayOverrides["DISP-EXT"], overridePlaylist)
        XCTAssertEqual(reloaded.effectiveAssets(for: "DISP-BUILTIN").map(\.sha256Prefix), [savedV1.sha256Prefix])
        XCTAssertEqual(reloaded.effectiveAssets(for: "DISP-EXT").map(\.sha256Prefix), importResult.imported.map(\.sha256Prefix))

        // Multi-hash pruning preserves renders for both default and disconnected display overrides.
        let display = DisplayProfile(
            displayID: 1,
            uuid: "U1",
            localizedName: "Main",
            pixelWidth: 1920,
            pixelHeight: 1080,
            backingScaleFactor: 2.0,
            menuBarHeightPx: 48
        )
        let defaultRender = store.renderedURL(for: savedV1, display: display)
        let overrideRender = store.renderedURL(for: importResult.imported[0], display: display)
        let staleRender = store.renderedDirectory.appendingPathComponent("deadbeef_1920x1080_s2_b48_r16.3.png")
        for url in [defaultRender, overrideRender, staleRender] {
            try Data("render".utf8).write(to: url)
        }

        store.pruneRenderedCache(keepingHashPrefixes: reloaded.allReferencedAssetIDs)
        XCTAssertTrue(FileManager.default.fileExists(atPath: defaultRender.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: overrideRender.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: staleRender.path))

        // Removing the override prunes unreferenced source files from Source/.
        var afterRemoval = reloaded
        afterRemoval.removeOverride(for: "DISP-EXT")
        try store.saveLibrary(afterRemoval)
        XCTAssertFalse(afterRemoval.hasOverride(for: "DISP-EXT"))
        XCTAssertTrue(FileManager.default.fileExists(atPath: savedV1.storedURL.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: importResult.imported[0].storedURL.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: importResult.imported[1].storedURL.path))
    }

    func testPathTraversalRejectedInMetadataAndConfinedInRenderedURL() throws {
        let storeDir = tempDir.appendingPathComponent("Store", isDirectory: true)
        let store = SourceStore(baseDirectory: storeDir)
        try FileManager.default.createDirectory(at: store.sourceDirectory, withIntermediateDirectories: true)

        let outsideFile = tempDir.appendingPathComponent("outside.png")
        try writeTinyPNG(to: outsideFile)
        let insideFile = store.sourceDirectory.appendingPathComponent("source_1234abcd.png")
        try writeTinyPNG(to: insideFile)

        let badPrefix = SourceWallpaper(
            storedURL: insideFile,
            storedFileName: "source_1234abcd.png",
            originalFileName: "evil.png",
            originalPath: "/tmp/evil.png",
            sha256Prefix: "../1234abcd",
            outputExtension: "png"
        )
        let badExt = SourceWallpaper(
            storedURL: insideFile,
            storedFileName: "source_1234abcd.png",
            originalFileName: "evil.png",
            originalPath: "/tmp/evil.png",
            sha256Prefix: "1234abcd",
            outputExtension: "../png"
        )
        let badFileName = SourceWallpaper(
            storedURL: outsideFile,
            storedFileName: "..",
            originalFileName: "evil.png",
            originalPath: "/tmp/evil.png",
            sha256Prefix: "1234abcd",
            outputExtension: "png"
        )
        let outsideStoredURL = SourceWallpaper(
            storedURL: outsideFile,
            storedFileName: "outside.png",
            originalFileName: "outside.png",
            originalPath: outsideFile.path,
            sha256Prefix: "1234abcd",
            outputExtension: "png"
        )

        let metadataURL = storeDir.appendingPathComponent("source.json")
        for malicious in [badPrefix, badExt, badFileName, outsideStoredURL] {
            let library = WallpaperLibrary(
                assets: [malicious.sha256Prefix: malicious],
                defaultPlaylist: WallpaperPlaylist(assetIDs: [malicious.sha256Prefix])
            )
            try JSONEncoder().encode(library).write(to: metadataURL)
            let loaded = store.loadLibrary()
            XCTAssertTrue(loaded.isEmpty, "Expected malicious asset to be rejected: \(malicious)")
        }

        // Symlink inside Source/ pointing outside Source/ must also be rejected.
        let escapeSymlink = store.sourceDirectory.appendingPathComponent("source_abcdef01.png")
        try FileManager.default.createSymbolicLink(at: escapeSymlink, withDestinationURL: outsideFile)
        let symlinkAsset = SourceWallpaper(
            storedURL: escapeSymlink,
            storedFileName: "source_abcdef01.png",
            originalFileName: "escape.png",
            originalPath: "/tmp/escape.png",
            sha256Prefix: "abcdef01",
            outputExtension: "png"
        )
        let symlinkLibrary = WallpaperLibrary(
            assets: [symlinkAsset.sha256Prefix: symlinkAsset],
            defaultPlaylist: WallpaperPlaylist(assetIDs: [symlinkAsset.sha256Prefix])
        )
        try JSONEncoder().encode(symlinkLibrary).write(to: metadataURL)
        XCTAssertTrue(store.loadLibrary().isEmpty)

        // renderedURL sanitizes untrusted sha256Prefix/outputExtension so it never escapes renderedDirectory.
        let display = DisplayProfile(
            displayID: 1,
            uuid: "U1",
            localizedName: "Main",
            pixelWidth: 1920,
            pixelHeight: 1080,
            backingScaleFactor: 2.0,
            menuBarHeightPx: 48
        )
        let traversalSource = SourceWallpaper(
            storedURL: insideFile,
            storedFileName: "source_1234abcd.png",
            originalFileName: "evil.png",
            originalPath: "/tmp/evil.png",
            sha256Prefix: "../../etc/passwd",
            outputExtension: "png/../../escape"
        )
        let rendered = store.renderedURL(for: traversalSource, display: display)
        XCTAssertEqual(
            rendered.standardizedFileURL.deletingLastPathComponent(),
            store.renderedDirectory.standardizedFileURL
        )
        XCTAssertFalse(rendered.lastPathComponent.contains("/"))
        XCTAssertFalse(rendered.lastPathComponent.contains(".."))
    }

    func testImportFinderLockedImageClearsImmutableFlagAndAllowsCleanup() throws {
        let lockedURL = tempDir.appendingPathComponent("locked.png")
        try writeTinyPNG(to: lockedURL, r: 90, g: 140, b: 210)

        let setStatus: Int32 = lockedURL.withUnsafeFileSystemRepresentation { ptr in
            guard let ptr else { return -1 }
            return Darwin.chflags(ptr, UInt32(UF_IMMUTABLE))
        }
        XCTAssertEqual(setStatus, 0)
        defer {
            lockedURL.withUnsafeFileSystemRepresentation { ptr in
                if let ptr {
                    _ = Darwin.chflags(ptr, 0)
                }
            }
        }

        let store = SourceStore(baseDirectory: tempDir.appendingPathComponent("Store", isDirectory: true))
        let saved = try store.saveSource(from: lockedURL)
        XCTAssertTrue(FileManager.default.fileExists(atPath: saved.storedURL.path))

        var st = stat()
        let statResult: Int32 = saved.storedURL.withUnsafeFileSystemRepresentation { ptr in
            guard let ptr else { return -1 }
            return Darwin.lstat(ptr, &st)
        }
        XCTAssertEqual(statResult, 0)
        XCTAssertEqual(st.st_flags & UInt32(UF_IMMUTABLE), 0)

        // Clearing the store must succeed cleanly without hitting EPERM from inherited UF_IMMUTABLE.
        XCTAssertNoThrow(try store.clearSource())
        XCTAssertFalse(FileManager.default.fileExists(atPath: saved.storedURL.path))
    }

    func testCorruptSourceJSONPreservesCorruptBackupWithoutOverwritingExistingBackup() throws {
        let storeDir = tempDir.appendingPathComponent("Store", isDirectory: true)
        let store = SourceStore(baseDirectory: storeDir)
        try FileManager.default.createDirectory(at: storeDir, withIntermediateDirectories: true)

        let metadataURL = storeDir.appendingPathComponent("source.json")
        let corruptBackupURL = storeDir.appendingPathComponent("source.json.corrupt")
        let firstCorruptData = Data("{not valid json 1".utf8)
        try firstCorruptData.write(to: metadataURL)

        XCTAssertTrue(store.loadLibrary().isEmpty)
        XCTAssertTrue(FileManager.default.fileExists(atPath: corruptBackupURL.path))
        XCTAssertEqual(try Data(contentsOf: corruptBackupURL), firstCorruptData)

        // A second corrupt load must not overwrite the original .corrupt backup.
        let secondCorruptData = Data("{not valid json 2".utf8)
        try secondCorruptData.write(to: metadataURL)
        XCTAssertTrue(store.loadLibrary().isEmpty)
        XCTAssertEqual(try Data(contentsOf: corruptBackupURL), firstCorruptData)
    }

    func testImportAssetsEnforcesMaxFilesCapAndContentDeduplication() throws {
        let folderURL = tempDir.appendingPathComponent("Batch", isDirectory: true)
        try FileManager.default.createDirectory(at: folderURL, withIntermediateDirectories: true)

        let img1 = folderURL.appendingPathComponent("01.png")
        let img1Dup = folderURL.appendingPathComponent("02_dup.png")
        let img2 = folderURL.appendingPathComponent("03.png")
        let img3 = folderURL.appendingPathComponent("04.png")
        let img4 = folderURL.appendingPathComponent("05.png")

        try writeTinyPNG(to: img1, r: 255, g: 0, b: 0)
        try FileManager.default.copyItem(at: img1, to: img1Dup)
        try writeTinyPNG(to: img2, r: 0, g: 255, b: 0)
        try writeTinyPNG(to: img3, r: 0, g: 0, b: 255)
        try writeTinyPNG(to: img4, r: 255, g: 255, b: 0)

        let store = SourceStore(baseDirectory: tempDir.appendingPathComponent("Store", isDirectory: true))
        let result = store.importAssets(from: [folderURL], maxFiles: 2)

        XCTAssertEqual(result.imported.count, 2)
        XCTAssertEqual(result.imported.map(\.originalFileName), ["01.png", "03.png"])
        XCTAssertEqual(result.skippedCount, 2)
        XCTAssertEqual(result.firstErrorDescription, "Reached the maximum of 2 wallpapers per list.")
    }

    func testImportAssetsRespectsTaskCancellationAndCustomInspector() async throws {
        let folderURL = tempDir.appendingPathComponent("CancelFolder", isDirectory: true)
        try FileManager.default.createDirectory(at: folderURL, withIntermediateDirectories: true)
        for i in 0..<4 {
            try writeTinyPNG(
                to: folderURL.appendingPathComponent("img_\(i).png"),
                r: UInt8(i * 50),
                g: 100,
                b: 150
            )
        }

        let store = SourceStore(baseDirectory: tempDir.appendingPathComponent("Store", isDirectory: true))
        let cancelledTask = Task { () -> SourceStore.ImportResult in
            withUnsafeCurrentTask { $0?.cancel() }
            return store.importAssets(from: [folderURL])
        }
        let cancelledResult = await cancelledTask.value
        XCTAssertTrue(cancelledResult.imported.isEmpty)

        // Verify injected inspectOutputFormat closure is used on the private temp copy.
        let fakeImage = tempDir.appendingPathComponent("custom.raw")
        try Data("custom-bytes".utf8).write(to: fakeImage)
        let customStore = SourceStore(
            baseDirectory: tempDir.appendingPathComponent("CustomStore", isDirectory: true),
            inspectOutputFormat: { url in
                XCTAssertTrue(url.lastPathComponent.hasPrefix(".source."))
                return "png"
            }
        )
        let imported = try customStore.importAsset(from: fakeImage)
        XCTAssertEqual(imported.outputExtension, "png")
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
