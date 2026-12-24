import AppKit
import Foundation
import os
import XCTest
@testable import Maskerade

final class WallpaperApplierTests: XCTestCase {
    private var tempDir: URL!
    private var plistURL: URL!
    private var cacheDir: URL!

    override func setUpWithError() throws {
        tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("MaskeradeApplierTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        plistURL = tempDir.appendingPathComponent("Index.plist", isDirectory: false)
        cacheDir = tempDir.appendingPathComponent("Cache", isDirectory: true)
        try FileManager.default.createDirectory(at: cacheDir, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        if let tempDir {
            try? FileManager.default.removeItem(at: tempDir)
        }
    }

    func testApplyAllSpacesUpdatedClearsCacheAndRestartsAgent() async throws {
        try writeFixturePlist(
            initialURL: URL(fileURLWithPath: "/System/Library/Default.heic"),
            displayUUIDs: ["UUID-A"]
        )

        let clearedDirs = OSAllocatedUnfairLock(initialState: [URL]())
        let restartCount = OSAllocatedUnfairLock(initialState: 0)

        let store = IndexPlistStore(plistURL: plistURL)
        let applier = WallpaperApplier(
            indexPlistStore: store,
            wallpaperCacheDirectory: cacheDir,
            restartAgent: {
                restartCount.withLock { $0 += 1 }
            },
            clearCache: { dir in
                clearedDirs.withLock { $0.append(dir) }
            }
        )

        let targetURL = tempDir.appendingPathComponent("masked.png")
        let mode = await applier.applyAllSpaces(assignments: ["UUID-A": targetURL], force: false)

        XCTAssertEqual(mode, .indexPlistUpdated)
        XCTAssertTrue(try store.isInSync(assignments: ["UUID-A": targetURL]))
        XCTAssertEqual(clearedDirs.withLock { $0 }, [cacheDir])
        XCTAssertEqual(restartCount.withLock { $0 }, 1)
    }

    @MainActor
    func testApplyAllSpacesAlreadyInSyncSkipsRestartAndCatchesUpActiveSpace() async throws {
        guard let screen = NSScreen.screens.first else {
            throw XCTSkip("No NSScreen available in test environment")
        }

        let targetURL = tempDir.appendingPathComponent("masked.png")
        try Data("img".utf8).write(to: targetURL)
        try writeFixturePlist(initialURL: targetURL, displayUUIDs: ["UUID-A"])

        let clearedCount = OSAllocatedUnfairLock(initialState: 0)
        let restartCount = OSAllocatedUnfairLock(initialState: 0)
        let recorder = DesktopApplyRecorder()
        let inspector = MockDisplayInspector(screensByUUID: ["UUID-A": screen])

        let staleURL = tempDir.appendingPathComponent("stale.png")
        let applier = WallpaperApplier(
            indexPlistStore: IndexPlistStore(plistURL: plistURL),
            wallpaperCacheDirectory: cacheDir,
            displayInspector: inspector,
            desktopImageURLForScreen: { _ in staleURL },
            setDesktopImage: { url, _, _ in
                recorder.appliedURLs.append(url)
            },
            restartAgent: {
                restartCount.withLock { $0 += 1 }
            },
            clearCache: { _ in
                clearedCount.withLock { $0 += 1 }
            }
        )

        let mode = await applier.applyAllSpaces(assignments: ["UUID-A": targetURL], force: false)

        XCTAssertEqual(mode, .alreadyInSync)
        XCTAssertEqual(clearedCount.withLock { $0 }, 0)
        XCTAssertEqual(restartCount.withLock { $0 }, 0)
        XCTAssertEqual(recorder.appliedURLs, [targetURL])

        // When active space already matches target URL and force is false, catch-up is a no-op.
        let matchingRecorder = DesktopApplyRecorder()
        let matchingApplier = WallpaperApplier(
            indexPlistStore: IndexPlistStore(plistURL: plistURL),
            wallpaperCacheDirectory: cacheDir,
            displayInspector: inspector,
            desktopImageURLForScreen: { _ in targetURL },
            setDesktopImage: { url, _, _ in
                matchingRecorder.appliedURLs.append(url)
            },
            restartAgent: {
                restartCount.withLock { $0 += 1 }
            },
            clearCache: { _ in
                clearedCount.withLock { $0 += 1 }
            }
        )

        let secondMode = await matchingApplier.applyAllSpaces(assignments: ["UUID-A": targetURL], force: false)
        XCTAssertEqual(secondMode, .alreadyInSync)
        XCTAssertTrue(matchingRecorder.appliedURLs.isEmpty)
        XCTAssertEqual(clearedCount.withLock { $0 }, 0)
        XCTAssertEqual(restartCount.withLock { $0 }, 0)
    }

    @MainActor
    func testApplyAllSpacesFallsBackToWorkspaceAndCapturesFailedDisplays() async throws {
        guard let screen = NSScreen.screens.first else {
            throw XCTSkip("No NSScreen available in test environment")
        }

        let okURL = tempDir.appendingPathComponent("ok.png")
        let failURL = tempDir.appendingPathComponent("fail.png")
        let missingURL = tempDir.appendingPathComponent("missing.png")

        let clearedCount = OSAllocatedUnfairLock(initialState: 0)
        let restartCount = OSAllocatedUnfairLock(initialState: 0)
        let recorder = DesktopApplyRecorder()
        let inspector = MockDisplayInspector(screensByUUID: [
            "UUID-OK": screen,
            "UUID-FAIL": screen,
        ])

        struct SimulatedWorkspaceError: Error {}

        // plistURL does not exist, forcing IndexPlistStore.apply to throw plistNotFound.
        let applier = WallpaperApplier(
            indexPlistStore: IndexPlistStore(plistURL: plistURL),
            wallpaperCacheDirectory: cacheDir,
            displayInspector: inspector,
            desktopImageURLForScreen: { _ in nil },
            setDesktopImage: { url, _, _ in
                recorder.appliedURLs.append(url)
                if url == failURL {
                    throw SimulatedWorkspaceError()
                }
            },
            restartAgent: {
                restartCount.withLock { $0 += 1 }
            },
            clearCache: { _ in
                clearedCount.withLock { $0 += 1 }
            }
        )

        let mode = await applier.applyAllSpaces(
            assignments: [
                "UUID-OK": okURL,
                "UUID-FAIL": failURL,
                "UUID-MISSING": missingURL,
            ],
            force: false
        )

        guard case let .workspaceFallback(reason, failedDisplayUUIDs) = mode else {
            XCTFail("Expected workspaceFallback, got \(mode)")
            return
        }
        XCTAssertFalse(reason.isEmpty)
        XCTAssertEqual(failedDisplayUUIDs, ["UUID-FAIL", "UUID-MISSING"])
        XCTAssertTrue(recorder.appliedURLs.contains(okURL))
        XCTAssertTrue(recorder.appliedURLs.contains(failURL))
        XCTAssertFalse(recorder.appliedURLs.contains(missingURL))
        XCTAssertEqual(clearedCount.withLock { $0 }, 0)
        XCTAssertEqual(restartCount.withLock { $0 }, 0)
    }

    @MainActor
    func testApplyAllSpacesAbortsWithoutWorkspaceFallbackWhenBackupFails() async throws {
        let originalURL = URL(fileURLWithPath: "/System/Library/Original.heic")
        try writeFixturePlist(initialURL: originalURL, displayUUIDs: ["UUID-A"])
        let originalData = try Data(contentsOf: plistURL)

        let blockingFile = tempDir.appendingPathComponent("backup-blocker", isDirectory: false)
        try Data("blocker".utf8).write(to: blockingFile)
        let unreachableBackupURL = blockingFile.appendingPathComponent("Index.plist.bak", isDirectory: false)

        let clearedCount = OSAllocatedUnfairLock(initialState: 0)
        let restartCount = OSAllocatedUnfairLock(initialState: 0)
        let recorder = DesktopApplyRecorder()
        let screensByUUID: [String: NSScreen] = NSScreen.screens.first.map { ["UUID-A": $0] } ?? [:]
        let inspector = MockDisplayInspector(screensByUUID: screensByUUID)

        let applier = WallpaperApplier(
            indexPlistStore: IndexPlistStore(plistURL: plistURL, backupURL: unreachableBackupURL),
            wallpaperCacheDirectory: cacheDir,
            displayInspector: inspector,
            desktopImageURLForScreen: { _ in originalURL },
            setDesktopImage: { url, _, _ in
                recorder.appliedURLs.append(url)
            },
            restartAgent: {
                restartCount.withLock { $0 += 1 }
            },
            clearCache: { _ in
                clearedCount.withLock { $0 += 1 }
            }
        )

        let targetURL = tempDir.appendingPathComponent("masked.png")
        let mode = await applier.applyAllSpaces(assignments: ["UUID-A": targetURL], force: false)

        guard case let .failed(reason) = mode else {
            XCTFail("Expected failed apply mode, got \(mode)")
            return
        }
        XCTAssertTrue(reason.contains(unreachableBackupURL.path))
        XCTAssertFalse(applier.hasBackup)
        XCTAssertEqual(try Data(contentsOf: plistURL), originalData)
        XCTAssertTrue(recorder.appliedURLs.isEmpty)
        XCTAssertEqual(clearedCount.withLock { $0 }, 0)
        XCTAssertEqual(restartCount.withLock { $0 }, 0)
    }

    func testRestoreBackupRestoresPlistClearsCacheAndRestartsAgent() async throws {
        let originalURL = URL(fileURLWithPath: "/System/Library/Original.heic")
        try writeFixturePlist(initialURL: originalURL, displayUUIDs: ["UUID-A"])

        let clearedDirs = OSAllocatedUnfairLock(initialState: [URL]())
        let restartCount = OSAllocatedUnfairLock(initialState: 0)

        let store = IndexPlistStore(plistURL: plistURL)
        let applier = WallpaperApplier(
            indexPlistStore: store,
            wallpaperCacheDirectory: cacheDir,
            restartAgent: {
                restartCount.withLock { $0 += 1 }
            },
            clearCache: { dir in
                clearedDirs.withLock { $0.append(dir) }
            }
        )

        let updatedURL = tempDir.appendingPathComponent("updated.png")
        let applyMode = await applier.applyAllSpaces(assignments: ["UUID-A": updatedURL], force: false)
        XCTAssertEqual(applyMode, .indexPlistUpdated)
        XCTAssertTrue(applier.hasBackup)

        clearedDirs.withLock { $0.removeAll() }
        restartCount.withLock { $0 = 0 }

        try await applier.restoreBackup()

        XCTAssertFalse(applier.hasBackup)
        XCTAssertTrue(try store.isInSync(assignments: ["UUID-A": originalURL]))
        XCTAssertEqual(clearedDirs.withLock { $0 }, [cacheDir])
        XCTAssertEqual(restartCount.withLock { $0 }, 1)
    }

    func testClearWallpaperAgentCacheRemovesFilesAndSubdirectoriesInCacheDirectory() async throws {
        try writeFixturePlist(
            initialURL: URL(fileURLWithPath: "/System/Library/Default.heic"),
            displayUUIDs: ["UUID-A"]
        )

        let cachedFile = cacheDir.appendingPathComponent("thumb.bin")
        let nestedDir = cacheDir.appendingPathComponent("nested", isDirectory: true)
        let nestedFile = nestedDir.appendingPathComponent("entry.dat")
        try FileManager.default.createDirectory(at: nestedDir, withIntermediateDirectories: true)
        try Data("a".utf8).write(to: cachedFile)
        try Data("b".utf8).write(to: nestedFile)

        let restartCount = OSAllocatedUnfairLock(initialState: 0)
        // Passing clearCache: nil exercises WallpaperApplier's built-in clearWallpaperAgentCache.
        let applier = WallpaperApplier(
            indexPlistStore: IndexPlistStore(plistURL: plistURL),
            wallpaperCacheDirectory: cacheDir,
            restartAgent: {
                restartCount.withLock { $0 += 1 }
            },
            clearCache: nil
        )

        let targetURL = tempDir.appendingPathComponent("masked.png")
        let mode = await applier.applyAllSpaces(assignments: ["UUID-A": targetURL], force: false)

        XCTAssertEqual(mode, .indexPlistUpdated)
        XCTAssertEqual(restartCount.withLock { $0 }, 1)
        XCTAssertTrue(FileManager.default.fileExists(atPath: cacheDir.path))
        let remaining = try FileManager.default.contentsOfDirectory(
            at: cacheDir,
            includingPropertiesForKeys: nil
        )
        XCTAssertTrue(remaining.isEmpty)
    }

    @MainActor
    func testCatchUpActiveSpacePreservesNativeShuffleAndDetectsUnmaskedNewSpace() throws {
        guard let screen = NSScreen.screens.first else {
            throw XCTSkip("No NSScreen available in test environment")
        }

        let img1 = tempDir.appendingPathComponent("shuffle1.png")
        let img2 = tempDir.appendingPathComponent("shuffle2.png")
        let unmasked = tempDir.appendingPathComponent("system_default.heic")
        try Data("1".utf8).write(to: img1)
        try Data("2".utf8).write(to: img2)

        let inspector = MockDisplayInspector(screensByUUID: ["UUID-A": screen])
        let shuffleAssignment: [String: DisplayWallpaperAssignment] = [
            "UUID-A": .shuffle(urls: [img1, img2], settings: ShuffleSettings(interval: .every30Minutes, order: .random)),
        ]

        // When current Space already shows img2 from the shuffle set, catch-up is a no-op.
        let matchingRecorder = DesktopApplyRecorder()
        let matchingApplier = WallpaperApplier(
            indexPlistStore: IndexPlistStore(plistURL: plistURL),
            wallpaperCacheDirectory: cacheDir,
            displayInspector: inspector,
            desktopImageURLForScreen: { _ in img2 },
            setDesktopImage: { url, _, _ in matchingRecorder.appliedURLs.append(url) }
        )

        let needingSyncWhenValid = matchingApplier.catchUpActiveSpace(assignments: shuffleAssignment, force: false)
        XCTAssertTrue(needingSyncWhenValid.isEmpty)
        XCTAssertTrue(matchingRecorder.appliedURLs.isEmpty)

        // When a newly created Space has an unrelated unmasked wallpaper, catch-up masks immediately
        // and reports the UUID as needing an Index.plist re-sync.
        let newSpaceRecorder = DesktopApplyRecorder()
        let newSpaceApplier = WallpaperApplier(
            indexPlistStore: IndexPlistStore(plistURL: plistURL),
            wallpaperCacheDirectory: cacheDir,
            displayInspector: inspector,
            desktopImageURLForScreen: { _ in unmasked },
            setDesktopImage: { url, _, _ in newSpaceRecorder.appliedURLs.append(url) }
        )

        let needingSyncWhenUnmasked = newSpaceApplier.catchUpActiveSpace(assignments: shuffleAssignment, force: false)
        XCTAssertEqual(needingSyncWhenUnmasked, ["UUID-A"])
        XCTAssertEqual(newSpaceRecorder.appliedURLs, [img1])
    }

    // MARK: - Helpers

    @MainActor
    private final class MockDisplayInspector: DisplayInspecting {
        let screensByUUID: [String: NSScreen]
        let isMenuBarAutoHiddenOnDesktop: Bool

        init(screensByUUID: [String: NSScreen], isMenuBarAutoHiddenOnDesktop: Bool = false) {
            self.screensByUUID = screensByUUID
            self.isMenuBarAutoHiddenOnDesktop = isMenuBarAutoHiddenOnDesktop
        }

        func connectedDisplays() -> [DisplayProfile] {
            []
        }

        func screen(for uuid: String) -> NSScreen? {
            screensByUUID[uuid]
        }
    }

    @MainActor
    private final class DesktopApplyRecorder {
        var appliedURLs: [URL] = []
    }

    private func writeFixturePlist(initialURL: URL, displayUUIDs: [String]) throws {
        let config = try PropertyListSerialization.data(
            fromPropertyList: [
                "type": "imageFile",
                "url": ["relative": initialURL.absoluteString],
            ],
            format: .binary,
            options: 0
        )
        let desktop: [String: Any] = [
            "LastSet": Date(),
            "LastUse": Date(),
            "Content": [
                "Choices": [[
                    "Configuration": config,
                    "Files": [Any](),
                    "Provider": IndexPlistStore.imageProviderID,
                ]],
                "EncodedOptionValues": "$null",
                "Shuffle": "$null",
            ],
        ]
        let entry: [String: Any] = [
            "Type": "individual",
            "Desktop": desktop,
        ]

        var displaysDict: [String: Any] = [:]
        var spaceDisplays: [String: Any] = [:]
        for uuid in displayUUIDs {
            displaysDict[uuid] = entry
            spaceDisplays[uuid] = entry
        }

        let root: [String: Any] = [
            "SystemDefault": entry,
            "Displays": displaysDict,
            "Spaces": [
                "SPACE-1": [
                    "Default": entry,
                    "Displays": spaceDisplays,
                ],
            ],
        ]
        let data = try PropertyListSerialization.data(fromPropertyList: root, format: .binary, options: 0)
        try data.write(to: plistURL)
    }
}
