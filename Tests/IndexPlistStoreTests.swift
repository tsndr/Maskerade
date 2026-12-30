import Foundation
import XCTest
@testable import Maskerade

final class IndexPlistStoreTests: XCTestCase {
    private var tempDir: URL!
    private var plistURL: URL!

    override func setUpWithError() throws {
        tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("MaskeradePlistTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        plistURL = tempDir.appendingPathComponent("Index.plist", isDirectory: false)
    }

    override func tearDownWithError() throws {
        if let tempDir {
            try? FileManager.default.removeItem(at: tempDir)
        }
    }

    func testApplyUpdatesAllDisplaysAndSpacesAndIsIdempotent() throws {
        let systemDefaultURL = URL(fileURLWithPath: "/System/Library/Default.heic")
        try writeFixturePlist(
            systemDefaultURL: systemDefaultURL,
            displayUUIDs: ["UUID-INTERNAL"],
            spaces: [
                "SPACE-1": ["UUID-INTERNAL"],
                "SPACE-2": ["UUID-INTERNAL", "UUID-EXTERNAL"],
            ]
        )

        let store = IndexPlistStore(plistURL: plistURL)
        let assignments: [String: URL] = [
            "UUID-INTERNAL": URL(fileURLWithPath: "/tmp/internal_masked.png"),
            "UUID-EXTERNAL": URL(fileURLWithPath: "/tmp/external_masked.png"),
        ]

        XCTAssertFalse(try store.isInSync(assignments: assignments))

        let firstOutcome = try store.apply(assignments: assignments, force: false)
        XCTAssertEqual(firstOutcome, .updated)

        // One-time backup should have been created.
        let backupURL = tempDir.appendingPathComponent("Index.plist.maskerade.bak")
        XCTAssertTrue(FileManager.default.fileExists(atPath: backupURL.path))

        // Verify all Displays and all Spaces entries were updated, while SystemDefault stayed intact.
        let root = try readRawPlist()
        let systemDefault = try XCTUnwrap(root["SystemDefault"] as? NSDictionary)
        XCTAssertEqual(
            IndexPlistStore.extractImageURLString(from: systemDefault),
            systemDefaultURL.absoluteString
        )

        let displays = try XCTUnwrap(root["Displays"] as? NSDictionary)
        XCTAssertEqual(
            IndexPlistStore.extractImageURLString(from: try XCTUnwrap(displays["UUID-INTERNAL"] as? NSDictionary)),
            assignments["UUID-INTERNAL"]?.absoluteString
        )
        XCTAssertEqual(
            IndexPlistStore.extractImageURLString(from: try XCTUnwrap(displays["UUID-EXTERNAL"] as? NSDictionary)),
            assignments["UUID-EXTERNAL"]?.absoluteString
        )

        let spaces = try XCTUnwrap(root["Spaces"] as? NSDictionary)
        for spaceKey in ["SPACE-1", "SPACE-2"] {
            let space = try XCTUnwrap(spaces[spaceKey] as? NSDictionary)
            let spaceDisplays = try XCTUnwrap(space["Displays"] as? NSDictionary)
            for (uuid, expectedURL) in assignments {
                let entry = try XCTUnwrap(spaceDisplays[uuid] as? NSDictionary)
                XCTAssertEqual(
                    IndexPlistStore.extractImageURLString(from: entry),
                    expectedURL.absoluteString,
                    "Mismatch in \(spaceKey) for \(uuid)"
                )
            }
        }

        // Second apply without force must be a no-op (idempotent).
        XCTAssertTrue(try store.isInSync(assignments: assignments))
        let secondOutcome = try store.apply(assignments: assignments, force: false)
        XCTAssertEqual(secondOutcome, .alreadyInSync)

        // Forced apply writes again.
        let forcedOutcome = try store.apply(assignments: assignments, force: true)
        XCTAssertEqual(forcedOutcome, .updated)
    }

    func testApplyConvertsLinkedEntriesToIndividualPreservingIdleAndStaysInSync() throws {
        let idleURL = URL(fileURLWithPath: "/Users/test/Pictures/lockscreen.jpg")
        let linkedEntry = try makeLinkedEntry(url: idleURL)
        var linkedWithStaleDesktop = linkedEntry
        linkedWithStaleDesktop["Desktop"] = try makeDesktopPayload(
            url: URL(fileURLWithPath: "/tmp/internal_masked.png")
        )

        let rootFixture: [String: Any] = [
            "SystemDefault": linkedEntry,
            "Displays": [
                "UUID-INTERNAL": linkedEntry,
            ],
            "Spaces": [
                "SPACE-LINKED": [
                    "Default": linkedEntry,
                    "Displays": [
                        "UUID-INTERNAL": linkedEntry,
                        "UUID-EXTERNAL": linkedEntry,
                    ],
                ],
                "SPACE-STALE-DESKTOP": [
                    "Default": linkedEntry,
                    "Displays": [
                        "UUID-INTERNAL": linkedWithStaleDesktop,
                        "UUID-EXTERNAL": linkedEntry,
                    ],
                ],
            ],
        ]
        let fixtureData = try PropertyListSerialization.data(
            fromPropertyList: rootFixture,
            format: .binary,
            options: 0
        )
        try fixtureData.write(to: plistURL)

        let store = IndexPlistStore(plistURL: plistURL)
        let assignments: [String: URL] = [
            "UUID-INTERNAL": URL(fileURLWithPath: "/tmp/internal_masked.png"),
        ]

        // Linked entries (even one carrying a stale Desktop key) must NOT be considered in sync.
        XCTAssertFalse(try store.isInSync(assignments: assignments))

        let outcome = try store.apply(assignments: assignments, force: false)
        XCTAssertEqual(outcome, .updated)

        let root = try readRawPlist()

        // SystemDefault must remain untouched.
        let systemDefault = try XCTUnwrap(root["SystemDefault"] as? NSDictionary)
        XCTAssertEqual(systemDefault["Type"] as? String, "linked")
        XCTAssertNotNil(systemDefault["Linked"])

        // Displays and every Space entry for UUID-INTERNAL must be converted to "individual"
        // with "Linked" removed and "Idle" preserved from the previous linked payload.
        let displays = try XCTUnwrap(root["Displays"] as? NSDictionary)
        let displayEntry = try XCTUnwrap(displays["UUID-INTERNAL"] as? NSDictionary)
        XCTAssertEqual(displayEntry["Type"] as? String, "individual")
        XCTAssertNil(displayEntry["Linked"])
        XCTAssertEqual(
            IndexPlistStore.extractImageURLString(from: displayEntry),
            assignments["UUID-INTERNAL"]?.absoluteString
        )
        let displayIdle = try XCTUnwrap(displayEntry["Idle"] as? NSDictionary)
        XCTAssertEqual(extractURL(fromSection: displayIdle), idleURL.absoluteString)

        let spaces = try XCTUnwrap(root["Spaces"] as? NSDictionary)
        for spaceKey in ["SPACE-LINKED", "SPACE-STALE-DESKTOP"] {
            let space = try XCTUnwrap(spaces[spaceKey] as? NSDictionary)
            let spaceDisplays = try XCTUnwrap(space["Displays"] as? NSDictionary)
            let entry = try XCTUnwrap(spaceDisplays["UUID-INTERNAL"] as? NSDictionary)
            XCTAssertEqual(entry["Type"] as? String, "individual")
            XCTAssertNil(entry["Linked"])
            XCTAssertEqual(
                IndexPlistStore.extractImageURLString(from: entry),
                assignments["UUID-INTERNAL"]?.absoluteString
            )
            let idle = try XCTUnwrap(entry["Idle"] as? NSDictionary)
            XCTAssertEqual(extractURL(fromSection: idle), idleURL.absoluteString)
        }

        // Subsequent checks must be a clean no-op.
        XCTAssertTrue(try store.isInSync(assignments: assignments))
        XCTAssertEqual(try store.apply(assignments: assignments, force: false), .alreadyInSync)
    }

    func testInvalidSchemaThrowsErrorForFallback() throws {
        let badData = try PropertyListSerialization.data(
            fromPropertyList: ["Unexpected": true],
            format: .binary,
            options: 0
        )
        try badData.write(to: plistURL)

        let store = IndexPlistStore(plistURL: plistURL)
        XCTAssertThrowsError(
            try store.apply(assignments: ["UUID-A": URL(fileURLWithPath: "/tmp/a.png")])
        )
    }

    func testSingleDisplayUpdatesAndSyncsSpaceDefault() throws {
        let oldURL = URL(fileURLWithPath: "/System/Library/Old.heic")
        let targetURL = URL(fileURLWithPath: "/tmp/single_masked.png")
        let oldEntry = try makeEntry(url: oldURL)
        let targetEntry = try makeEntry(url: targetURL)

        let rootFixture: [String: Any] = [
            "SystemDefault": oldEntry,
            "Displays": [
                "UUID-ONLY": targetEntry,
            ],
            "Spaces": [
                "SPACE-1": [
                    "Default": oldEntry,
                    "Displays": [
                        "UUID-ONLY": targetEntry,
                    ],
                ],
            ],
        ]
        try writeRawPlist(rootFixture)

        let store = IndexPlistStore(plistURL: plistURL)
        let assignments = ["UUID-ONLY": targetURL]

        XCTAssertFalse(try store.isInSync(assignments: assignments))
        XCTAssertEqual(try store.apply(assignments: assignments, force: false), .updated)

        let root = try readRawPlist()
        let spaces = try XCTUnwrap(root["Spaces"] as? NSDictionary)
        let space1 = try XCTUnwrap(spaces["SPACE-1"] as? NSDictionary)
        let spaceDefault = try XCTUnwrap(space1["Default"] as? NSDictionary)
        XCTAssertEqual(
            IndexPlistStore.extractImageURLString(from: spaceDefault),
            targetURL.absoluteString
        )

        XCTAssertTrue(try store.isInSync(assignments: assignments))
        XCTAssertEqual(try store.apply(assignments: assignments, force: false), .alreadyInSync)
    }

    func testSingleDisplayDemotesAllSpacesAndDisplaysToIdleOnly() throws {
        let lockScreenURL = URL(fileURLWithPath: "/System/Library/LockScreen.heic")
        let targetURL = URL(fileURLWithPath: "/tmp/all_spaces_masked.png")
        let linkedEntry = try makeLinkedEntry(url: lockScreenURL)
        let targetEntry = try makeEntry(url: targetURL)

        let rootFixture: [String: Any] = [
            "SystemDefault": linkedEntry,
            "AllSpacesAndDisplays": linkedEntry,
            "Displays": [
                "UUID-ONLY": targetEntry,
            ],
            "Spaces": [
                "SPACE-1": [
                    "Default": targetEntry,
                    "Displays": [
                        "UUID-ONLY": targetEntry,
                    ],
                ],
            ],
        ]
        try writeRawPlist(rootFixture)

        let store = IndexPlistStore(plistURL: plistURL)
        let assignments = ["UUID-ONLY": targetURL]

        XCTAssertFalse(try store.isInSync(assignments: assignments))
        XCTAssertEqual(try store.apply(assignments: assignments, force: false), .updated)

        let root = try readRawPlist()
        let allSpaces = try XCTUnwrap(root["AllSpacesAndDisplays"] as? NSDictionary)
        XCTAssertEqual(allSpaces["Type"] as? String, "idle")
        XCTAssertNil(allSpaces["Desktop"])
        XCTAssertNil(allSpaces["Linked"])
        let preservedIdle = try XCTUnwrap(allSpaces["Idle"] as? NSDictionary)
        XCTAssertEqual(extractURL(fromSection: preservedIdle), lockScreenURL.absoluteString)

        XCTAssertTrue(try store.isInSync(assignments: assignments))
        XCTAssertEqual(try store.apply(assignments: assignments, force: false), .alreadyInSync)
    }

    func testMultiDisplayDemotesLinkedAllSpacesAndDisplaysToIdleOnly() throws {
        let originalURL = URL(fileURLWithPath: "/Users/test/Pictures/original.jpg")
        let linkedEntry = try makeLinkedEntry(url: originalURL)

        let rootFixture: [String: Any] = [
            "AllSpacesAndDisplays": linkedEntry,
            "SystemDefault": linkedEntry,
            "Spaces": [String: Any](),
            "Displays": [String: Any](),
        ]
        try writeRawPlist(rootFixture)

        let store = IndexPlistStore(plistURL: plistURL)
        let assignments: [String: URL] = [
            "UUID-A": URL(fileURLWithPath: "/tmp/display_a.jpeg"),
            "UUID-B": URL(fileURLWithPath: "/tmp/display_b.jpeg"),
        ]

        XCTAssertFalse(try store.isInSync(assignments: assignments))
        XCTAssertEqual(try store.apply(assignments: assignments, force: false), .updated)

        let root = try readRawPlist()
        let allSpaces = try XCTUnwrap(root["AllSpacesAndDisplays"] as? NSDictionary)
        XCTAssertEqual(allSpaces["Type"] as? String, "idle")
        XCTAssertNil(allSpaces["Linked"])
        XCTAssertNil(allSpaces["Desktop"])
        let allSpacesIdle = try XCTUnwrap(allSpaces["Idle"] as? NSDictionary)
        XCTAssertEqual(extractURL(fromSection: allSpacesIdle), originalURL.absoluteString)

        let displays = try XCTUnwrap(root["Displays"] as? NSDictionary)
        for (uuid, expectedURL) in assignments {
            let entry = try XCTUnwrap(displays[uuid] as? NSDictionary)
            XCTAssertEqual(entry["Type"] as? String, "individual")
            XCTAssertEqual(
                IndexPlistStore.extractImageURLString(from: entry),
                expectedURL.absoluteString
            )
        }

        XCTAssertTrue(try store.isInSync(assignments: assignments))
        XCTAssertEqual(try store.apply(assignments: assignments, force: false), .alreadyInSync)
    }

    func testClamshellAndReopenRoundTripStaysInSyncWithoutRewrites() throws {
        let lockScreenURL = URL(fileURLWithPath: "/Users/test/Pictures/lock.jpg")
        let builtInURL = URL(fileURLWithPath: "/tmp/builtin_74px.jpeg")
        let externalURL = URL(fileURLWithPath: "/tmp/external_50px.jpeg")
        let linkedEntry = try makeLinkedEntry(url: lockScreenURL)

        let rootFixture: [String: Any] = [
            "AllSpacesAndDisplays": linkedEntry,
            "SystemDefault": linkedEntry,
            "Spaces": [
                "SPACE-1": [
                    "Default": linkedEntry,
                    "Displays": [
                        "UUID-BUILTIN": linkedEntry,
                        "UUID-EXTERNAL": linkedEntry,
                    ],
                ],
            ],
            "Displays": [
                "UUID-BUILTIN": linkedEntry,
                "UUID-EXTERNAL": linkedEntry,
            ],
        ]
        try writeRawPlist(rootFixture)

        let store = IndexPlistStore(plistURL: plistURL)
        let dualAssignments: [String: URL] = [
            "UUID-BUILTIN": builtInURL,
            "UUID-EXTERNAL": externalURL,
        ]
        XCTAssertEqual(try store.apply(assignments: dualAssignments, force: false), .updated)

        // Closing the lid leaves only the external display; plist is already in sync.
        let clamshellAssignments: [String: URL] = [
            "UUID-EXTERNAL": externalURL,
        ]
        XCTAssertTrue(try store.isInSync(assignments: clamshellAssignments))
        XCTAssertEqual(try store.apply(assignments: clamshellAssignments, force: false), .alreadyInSync)

        // Re-opening the lid restores both displays; plist is still in sync with zero rewrites.
        XCTAssertTrue(try store.isInSync(assignments: dualAssignments))
        XCTAssertEqual(try store.apply(assignments: dualAssignments, force: false), .alreadyInSync)

        let root = try readRawPlist()
        let allSpaces = try XCTUnwrap(root["AllSpacesAndDisplays"] as? NSDictionary)
        XCTAssertEqual(allSpaces["Type"] as? String, "idle")
        XCTAssertNil(allSpaces["Desktop"])
        XCTAssertNil(allSpaces["Linked"])
        let preservedIdle = try XCTUnwrap(allSpaces["Idle"] as? NSDictionary)
        XCTAssertEqual(extractURL(fromSection: preservedIdle), lockScreenURL.absoluteString)

        let displays = try XCTUnwrap(root["Displays"] as? NSDictionary)
        XCTAssertEqual(
            IndexPlistStore.extractImageURLString(from: try XCTUnwrap(displays["UUID-BUILTIN"] as? NSDictionary)),
            builtInURL.absoluteString
        )
        XCTAssertEqual(
            IndexPlistStore.extractImageURLString(from: try XCTUnwrap(displays["UUID-EXTERNAL"] as? NSDictionary)),
            externalURL.absoluteString
        )
    }

    func testLinkedConversionOverwritesStaleIdleWithActiveLinkedPayload() throws {
        let staleIdleURL = URL(fileURLWithPath: "/Users/test/Pictures/stale_idle.jpg")
        let activeLinkedURL = URL(fileURLWithPath: "/Users/test/Pictures/active_linked.jpg")
        let targetURL = URL(fileURLWithPath: "/tmp/desktop_masked.png")

        var linkedWithStaleIdle = try makeLinkedEntry(url: activeLinkedURL)
        linkedWithStaleIdle["Idle"] = try makeDesktopPayload(url: staleIdleURL)

        let rootFixture: [String: Any] = [
            "SystemDefault": linkedWithStaleIdle,
            "Displays": [
                "UUID-A": linkedWithStaleIdle,
            ],
            "Spaces": [
                "SPACE-1": [
                    "Default": linkedWithStaleIdle,
                    "Displays": [
                        "UUID-A": linkedWithStaleIdle,
                    ],
                ],
            ],
        ]
        try writeRawPlist(rootFixture)

        let store = IndexPlistStore(plistURL: plistURL)
        XCTAssertEqual(try store.apply(assignments: ["UUID-A": targetURL], force: false), .updated)

        let root = try readRawPlist()
        let displays = try XCTUnwrap(root["Displays"] as? NSDictionary)
        let entry = try XCTUnwrap(displays["UUID-A"] as? NSDictionary)
        XCTAssertEqual(entry["Type"] as? String, "individual")
        XCTAssertNil(entry["Linked"])
        let idle = try XCTUnwrap(entry["Idle"] as? NSDictionary)
        XCTAssertEqual(extractURL(fromSection: idle), activeLinkedURL.absoluteString)
    }

    func testNonDictionarySpaceEntriesAreSkippedConsistentlyWithoutRewriteLoop() throws {
        let oldURL = URL(fileURLWithPath: "/System/Library/Old.heic")
        let targetURL = URL(fileURLWithPath: "/tmp/masked.png")
        let oldEntry = try makeEntry(url: oldURL)

        let rootFixture: [String: Any] = [
            "SystemDefault": oldEntry,
            "Displays": [
                "UUID-A": oldEntry,
            ],
            "Spaces": [
                "NON-DICT-STRING": "$null",
                "NON-DICT-NUMBER": 42,
                "SPACE-1": [
                    "Default": oldEntry,
                    "Displays": [
                        "UUID-A": oldEntry,
                    ],
                ],
            ],
        ]
        try writeRawPlist(rootFixture)

        let store = IndexPlistStore(plistURL: plistURL)
        let assignments = ["UUID-A": targetURL]

        XCTAssertFalse(try store.isInSync(assignments: assignments))
        XCTAssertEqual(try store.apply(assignments: assignments, force: false), .updated)
        XCTAssertTrue(try store.isInSync(assignments: assignments))
        XCTAssertEqual(try store.apply(assignments: assignments, force: false), .alreadyInSync)
    }

    func testErrorPathsBackupProtectionAndAtomicRestore() throws {
        let store = IndexPlistStore(plistURL: plistURL)
        let targetURL = URL(fileURLWithPath: "/tmp/first.png")

        XCTAssertFalse(store.hasBackup)
        XCTAssertThrowsError(try store.isInSync(assignments: ["UUID-A": targetURL])) { error in
            XCTAssertEqual(error as? IndexPlistStoreError, .plistNotFound(plistURL))
        }
        XCTAssertThrowsError(try store.apply(assignments: ["UUID-A": targetURL])) { error in
            XCTAssertEqual(error as? IndexPlistStoreError, .plistNotFound(plistURL))
        }
        XCTAssertThrowsError(try store.restoreBackup()) { error in
            XCTAssertEqual(error as? IndexPlistStoreError, .backupNotFound)
        }

        try Data("not valid binary plist".utf8).write(to: plistURL)
        XCTAssertThrowsError(try store.apply(assignments: ["UUID-A": targetURL])) { error in
            XCTAssertEqual(error as? IndexPlistStoreError, .unreadablePlist(plistURL))
        }

        let originalURL = URL(fileURLWithPath: "/System/Library/Original.heic")
        try writeFixturePlist(
            systemDefaultURL: originalURL,
            displayUUIDs: ["UUID-A"],
            spaces: ["SPACE-1": ["UUID-A"]]
        )

        XCTAssertEqual(try store.apply(assignments: ["UUID-A": targetURL], force: false), .updated)
        XCTAssertTrue(store.hasBackup)
        let backupSnapshot = try Data(contentsOf: store.backupURL)

        let secondURL = URL(fileURLWithPath: "/tmp/second.png")
        XCTAssertEqual(try store.apply(assignments: ["UUID-A": secondURL], force: false), .updated)
        XCTAssertEqual(try Data(contentsOf: store.backupURL), backupSnapshot)

        try store.restoreBackup()
        XCTAssertFalse(store.hasBackup)
        let restoredRoot = try readRawPlist()
        let displays = try XCTUnwrap(restoredRoot["Displays"] as? NSDictionary)
        let restoredEntry = try XCTUnwrap(displays["UUID-A"] as? NSDictionary)
        XCTAssertEqual(
            IndexPlistStore.extractImageURLString(from: restoredEntry),
            originalURL.absoluteString
        )

        // After restoring, a subsequent apply captures a fresh backup of the updated store.
        let userUpdatedURL = URL(fileURLWithPath: "/System/Library/UserUpdated.heic")
        try writeFixturePlist(
            systemDefaultURL: userUpdatedURL,
            displayUUIDs: ["UUID-A"],
            spaces: ["SPACE-1": ["UUID-A"]]
        )
        XCTAssertEqual(try store.apply(assignments: ["UUID-A": targetURL], force: false), .updated)
        XCTAssertTrue(store.hasBackup)

        try store.restoreBackup()
        XCTAssertFalse(store.hasBackup)
        let reRestoredRoot = try readRawPlist()
        let reRestoredDisplays = try XCTUnwrap(reRestoredRoot["Displays"] as? NSDictionary)
        let reRestoredEntry = try XCTUnwrap(reRestoredDisplays["UUID-A"] as? NSDictionary)
        XCTAssertEqual(
            IndexPlistStore.extractImageURLString(from: reRestoredEntry),
            userUpdatedURL.absoluteString
        )
    }

    func testApplyThrowsAndLeavesPlistUntouchedWhenBackupWriteFails() throws {
        let originalURL = URL(fileURLWithPath: "/System/Library/Original.heic")
        try writeFixturePlist(
            systemDefaultURL: originalURL,
            displayUUIDs: ["UUID-A"],
            spaces: ["SPACE-1": ["UUID-A"]]
        )
        let originalData = try Data(contentsOf: plistURL)
        let targetURL = URL(fileURLWithPath: "/tmp/masked.png")

        // Case 1: Backup parent path is a regular file so directory creation fails.
        let blockingFile = tempDir.appendingPathComponent("not-a-directory", isDirectory: false)
        try Data("blocker".utf8).write(to: blockingFile)
        let unreachableBackupURL = blockingFile.appendingPathComponent("Index.plist.bak", isDirectory: false)
        let blockedParentStore = IndexPlistStore(plistURL: plistURL, backupURL: unreachableBackupURL)

        XCTAssertFalse(blockedParentStore.hasBackup)
        XCTAssertThrowsError(try blockedParentStore.apply(assignments: ["UUID-A": targetURL], force: false)) { error in
            guard case let .backupFailed(url, detail) = error as? IndexPlistStoreError else {
                XCTFail("Expected backupFailed error, got \(error)")
                return
            }
            XCTAssertEqual(url, unreachableBackupURL)
            XCTAssertFalse(detail.isEmpty)
        }
        XCTAssertFalse(blockedParentStore.hasBackup)
        XCTAssertEqual(try Data(contentsOf: plistURL), originalData)

        // Case 2: Backup path itself is a directory so hasBackup is false and atomic write fails.
        let directoryAtBackupPath = tempDir.appendingPathComponent("BackupDirCollision", isDirectory: true)
        try FileManager.default.createDirectory(at: directoryAtBackupPath, withIntermediateDirectories: true)
        let collidingStore = IndexPlistStore(plistURL: plistURL, backupURL: directoryAtBackupPath)

        XCTAssertFalse(collidingStore.hasBackup)
        XCTAssertThrowsError(try collidingStore.apply(assignments: ["UUID-A": targetURL], force: false)) { error in
            guard case let .backupFailed(url, _) = error as? IndexPlistStoreError else {
                XCTFail("Expected backupFailed error, got \(error)")
                return
            }
            XCTAssertEqual(url, directoryAtBackupPath)
        }
        XCTAssertFalse(collidingStore.hasBackup)
        XCTAssertEqual(try Data(contentsOf: plistURL), originalData)
    }

    func testSymlinkedURLComparisonAndMissingSpaceDisplaysDictCreation() throws {
        let realImageURL = tempDir.appendingPathComponent("real_wallpaper.png")
        try Data("img".utf8).write(to: realImageURL)
        let symlinkImageURL = tempDir.appendingPathComponent("link_wallpaper.png")
        try FileManager.default.createSymbolicLink(at: symlinkImageURL, withDestinationURL: realImageURL)

        let oldEntry = try makeEntry(url: URL(fileURLWithPath: "/System/Library/Old.heic"))
        let rootFixture: [String: Any] = [
            "SystemDefault": oldEntry,
            "Displays": [
                "UUID-A": oldEntry,
            ],
            "Spaces": [
                "SPACE-NO-DISPLAYS": [
                    "Default": oldEntry,
                ],
            ],
        ]
        try writeRawPlist(rootFixture)

        let store = IndexPlistStore(plistURL: plistURL)
        XCTAssertFalse(try store.isInSync(assignments: ["UUID-A": realImageURL]))
        XCTAssertEqual(try store.apply(assignments: ["UUID-A": realImageURL], force: false), .updated)

        let root = try readRawPlist()
        let spaces = try XCTUnwrap(root["Spaces"] as? NSDictionary)
        let space = try XCTUnwrap(spaces["SPACE-NO-DISPLAYS"] as? NSDictionary)
        let spaceDisplays = try XCTUnwrap(space["Displays"] as? NSDictionary)
        let entry = try XCTUnwrap(spaceDisplays["UUID-A"] as? NSDictionary)
        XCTAssertEqual(
            IndexPlistStore.extractImageURLString(from: entry),
            realImageURL.absoluteString
        )

        XCTAssertTrue(try store.isInSync(assignments: ["UUID-A": symlinkImageURL]))
        XCTAssertEqual(try store.apply(assignments: ["UUID-A": symlinkImageURL], force: false), .alreadyInSync)
    }

    func testNativeShuffleWritesMultiChoiceAndSwiftDurationAndDetectsChanges() throws {
        let oldURL = URL(fileURLWithPath: "/System/Library/Old.heic")
        try writeFixturePlist(
            systemDefaultURL: oldURL,
            displayUUIDs: ["UUID-BUILTIN", "UUID-EXTERNAL"],
            spaces: [
                "SPACE-1": ["UUID-BUILTIN", "UUID-EXTERNAL"],
                "SPACE-2": ["UUID-BUILTIN", "UUID-EXTERNAL"],
            ]
        )

        let builtInSingle = URL(fileURLWithPath: "/tmp/builtin_single.png")
        let extA = URL(fileURLWithPath: "/tmp/ext_a.png")
        let extB = URL(fileURLWithPath: "/tmp/ext_b.png")
        let extC = URL(fileURLWithPath: "/tmp/ext_c.png")

        let store = IndexPlistStore(plistURL: plistURL)
        let mixedAssignments: [String: DisplayWallpaperAssignment] = [
            "UUID-BUILTIN": .single(builtInSingle),
            "UUID-EXTERNAL": .shuffle(
                urls: [extA, extB],
                settings: ShuffleSettings(interval: .every30Minutes, order: .sequential)
            ),
        ]

        XCTAssertFalse(try store.isInSync(assignments: mixedAssignments))
        XCTAssertEqual(try store.apply(assignments: mixedAssignments, force: false), .updated)

        // Verify exact binary plist round-trip for Shuffle Type and 1800s Swift Duration attoseconds.
        let root = try readRawPlist()
        let displays = try XCTUnwrap(root["Displays"] as? NSDictionary)
        let extEntry = try XCTUnwrap(displays["UUID-EXTERNAL"] as? NSDictionary)
        let extracted = try XCTUnwrap(IndexPlistStore.extractDesktopState(from: extEntry))
        XCTAssertEqual(extracted.imageURLStrings, [extA.absoluteString, extB.absoluteString])
        XCTAssertEqual(extracted.shuffleType, "afterDuration")
        XCTAssertEqual(extracted.durationHigh, 97)
        XCTAssertEqual(extracted.durationLow, 10_665_824_850_173_493_248)

        // Single-image extractor returns nil for shuffle entries so legacy checks never false-positive.
        XCTAssertNil(IndexPlistStore.extractImageURLString(from: extEntry))

        let builtInEntry = try XCTUnwrap(displays["UUID-BUILTIN"] as? NSDictionary)
        XCTAssertEqual(IndexPlistStore.extractImageURLString(from: builtInEntry), builtInSingle.absoluteString)

        // Idempotent when unchanged.
        XCTAssertTrue(try store.isInSync(assignments: mixedAssignments))
        XCTAssertEqual(try store.apply(assignments: mixedAssignments, force: false), .alreadyInSync)

        // Changing interval marks out-of-sync and updates cleanly.
        let hourlyAssignments: [String: DisplayWallpaperAssignment] = [
            "UUID-BUILTIN": .single(builtInSingle),
            "UUID-EXTERNAL": .shuffle(
                urls: [extA, extB],
                settings: ShuffleSettings(interval: .everyHour, order: .sequential)
            ),
        ]
        XCTAssertFalse(try store.isInSync(assignments: hourlyAssignments))
        XCTAssertEqual(try store.apply(assignments: hourlyAssignments, force: false), .updated)
        XCTAssertTrue(try store.isInSync(assignments: hourlyAssignments))

        // Adding a third image or switching to onWake triggers an update.
        let wakeAssignments: [String: DisplayWallpaperAssignment] = [
            "UUID-BUILTIN": .single(builtInSingle),
            "UUID-EXTERNAL": .shuffle(
                urls: [extA, extB, extC],
                settings: ShuffleSettings(interval: .onWake, order: .random)
            ),
        ]
        XCTAssertFalse(try store.isInSync(assignments: wakeAssignments))
        XCTAssertEqual(try store.apply(assignments: wakeAssignments, force: false), .updated)
        XCTAssertTrue(try store.isInSync(assignments: wakeAssignments))
        XCTAssertEqual(try store.apply(assignments: wakeAssignments, force: false), .alreadyInSync)

        let wakeRoot = try readRawPlist()
        let wakeDisplays = try XCTUnwrap(wakeRoot["Displays"] as? NSDictionary)
        let wakeExtEntry = try XCTUnwrap(wakeDisplays["UUID-EXTERNAL"] as? NSDictionary)
        let wakeState = try XCTUnwrap(IndexPlistStore.extractDesktopState(from: wakeExtEntry))
        XCTAssertEqual(wakeState.shuffleType, "onWake")
        XCTAssertNil(wakeState.durationHigh)
        XCTAssertNil(wakeState.durationLow)
        XCTAssertEqual(Set(wakeState.imageURLStrings), Set([extA.absoluteString, extB.absoluteString, extC.absoluteString]))
    }

    func testLargeRandomShuffleMultisetMatchingAndConsistentOrderAcrossSpaces() throws {
        try writeFixturePlist(
            systemDefaultURL: URL(fileURLWithPath: "/System/Library/Default.heic"),
            displayUUIDs: ["UUID-A"],
            spaces: [
                "SPACE-1": ["UUID-A"],
                "SPACE-2": ["UUID-A"],
                "SPACE-3": ["UUID-A"],
                "SPACE-4": ["UUID-A"],
                "SPACE-5": ["UUID-A"],
            ]
        )

        let realFile = tempDir.appendingPathComponent("symlink_target.png")
        try Data("x".utf8).write(to: realFile)
        let symlinkFile = tempDir.appendingPathComponent("symlink_alias.png")
        try FileManager.default.createSymbolicLink(at: symlinkFile, withDestinationURL: realFile)

        var urls = (0..<119).map { URL(fileURLWithPath: "/tmp/shuffle_\($0).png") }
        urls.append(realFile)

        let store = IndexPlistStore(plistURL: plistURL)
        let settings = ShuffleSettings(interval: .every15Minutes, order: .random)
        let assignment: [String: DisplayWallpaperAssignment] = [
            "UUID-A": .shuffle(urls: urls, settings: settings),
        ]

        XCTAssertEqual(try store.apply(assignments: assignment, force: false), .updated)
        XCTAssertTrue(try store.isInSync(assignments: assignment))
        XCTAssertEqual(try store.apply(assignments: assignment, force: false), .alreadyInSync)

        // All Spaces and Displays must share the exact same randomized choice order.
        let root = try readRawPlist()
        let displays = try XCTUnwrap(root["Displays"] as? NSDictionary)
        let displayState = try XCTUnwrap(
            IndexPlistStore.extractDesktopState(from: try XCTUnwrap(displays["UUID-A"] as? NSDictionary))
        )
        let spaces = try XCTUnwrap(root["Spaces"] as? NSDictionary)
        for key in ["SPACE-1", "SPACE-2", "SPACE-3", "SPACE-4", "SPACE-5"] {
            let space = try XCTUnwrap(spaces[key] as? NSDictionary)
            let spaceDisplays = try XCTUnwrap(space["Displays"] as? NSDictionary)
            let spaceEntry = try XCTUnwrap(spaceDisplays["UUID-A"] as? NSDictionary)
            let spaceState = try XCTUnwrap(IndexPlistStore.extractDesktopState(from: spaceEntry))
            XCTAssertEqual(spaceState.imageURLStrings, displayState.imageURLStrings, "Order diverged in \(key)")
        }

        // Lazy symlink canonical matching succeeds when target uses a symlink alias.
        var symlinkedURLs = urls
        symlinkedURLs[symlinkedURLs.count - 1] = symlinkFile
        XCTAssertTrue(try store.isInSync(assignments: ["UUID-A": .shuffle(urls: symlinkedURLs, settings: settings)]))

        // Swapping one URL breaks multiset equality.
        var mutatedURLs = urls
        mutatedURLs[0] = URL(fileURLWithPath: "/tmp/different.png")
        XCTAssertFalse(try store.isInSync(assignments: ["UUID-A": .shuffle(urls: mutatedURLs, settings: settings)]))
    }

    func testRestoreBackupDoesNotDeleteDirectoryAtBackupURL() throws {
        let originalURL = URL(fileURLWithPath: "/System/Library/Original.heic")
        try writeFixturePlist(
            systemDefaultURL: originalURL,
            displayUUIDs: ["UUID-A"],
            spaces: ["SPACE-1": ["UUID-A"]]
        )
        let originalData = try Data(contentsOf: plistURL)

        let directoryAtBackupURL = tempDir.appendingPathComponent("NotABackupFile", isDirectory: true)
        try FileManager.default.createDirectory(at: directoryAtBackupURL, withIntermediateDirectories: true)
        let sentinelFile = directoryAtBackupURL.appendingPathComponent("keep.txt")
        try Data("important".utf8).write(to: sentinelFile)

        // Place valid backup at legacyBackupURL alongside the directory at backupURL.
        let legacyBackupURL = tempDir.appendingPathComponent("Index.plist.maskerade.bak", isDirectory: false)
        try originalData.write(to: legacyBackupURL)

        // Mutate Index.plist so we can verify restore actually overwrote it.
        let modifiedURL = URL(fileURLWithPath: "/tmp/modified.png")
        try writeFixturePlist(
            systemDefaultURL: modifiedURL,
            displayUUIDs: ["UUID-A"],
            spaces: ["SPACE-1": ["UUID-A"]]
        )

        let store = IndexPlistStore(plistURL: plistURL, backupURL: directoryAtBackupURL)
        XCTAssertTrue(store.hasBackup)
        try store.restoreBackup()

        XCTAssertFalse(FileManager.default.fileExists(atPath: legacyBackupURL.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: directoryAtBackupURL.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: sentinelFile.path))

        let restoredRoot = try readRawPlist()
        let displays = try XCTUnwrap(restoredRoot["Displays"] as? NSDictionary)
        XCTAssertEqual(
            IndexPlistStore.extractImageURLString(from: try XCTUnwrap(displays["UUID-A"] as? NSDictionary)),
            originalURL.absoluteString
        )
    }

    func testRestoreBackupRejectsInvalidSchemaAndPreservesPosixPermissions() throws {
        let originalURL = URL(fileURLWithPath: "/System/Library/Original.heic")
        try writeFixturePlist(
            systemDefaultURL: originalURL,
            displayUUIDs: ["UUID-A"],
            spaces: ["SPACE-1": ["UUID-A"]]
        )
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: plistURL.path)
        let originalData = try Data(contentsOf: plistURL)

        // Invalid schema backup must throw without touching Index.plist or removing the backup.
        let badBackupURL = tempDir.appendingPathComponent("bad.bak")
        let badBackupData = try PropertyListSerialization.data(
            fromPropertyList: ["Unexpected": true],
            format: .binary,
            options: 0
        )
        try badBackupData.write(to: badBackupURL)

        let badStore = IndexPlistStore(plistURL: plistURL, backupURL: badBackupURL)
        XCTAssertThrowsError(try badStore.restoreBackup()) { error in
            guard case .invalidSchema = error as? IndexPlistStoreError else {
                XCTFail("Expected invalidSchema error, got \(error)")
                return
            }
        }
        XCTAssertEqual(try Data(contentsOf: plistURL), originalData)
        XCTAssertTrue(FileManager.default.fileExists(atPath: badBackupURL.path))

        // Valid apply and restore must preserve existing 0o600 POSIX permissions on Index.plist.
        let store = IndexPlistStore(plistURL: plistURL)
        let targetURL = URL(fileURLWithPath: "/tmp/masked.png")
        XCTAssertEqual(try store.apply(assignments: ["UUID-A": targetURL], force: false), .updated)

        let permsAfterApply = try XCTUnwrap(
            FileManager.default.attributesOfItem(atPath: plistURL.path)[.posixPermissions] as? NSNumber
        ).uint16Value & 0o777
        XCTAssertEqual(permsAfterApply, 0o600)

        try store.restoreBackup()
        let permsAfterRestore = try XCTUnwrap(
            FileManager.default.attributesOfItem(atPath: plistURL.path)[.posixPermissions] as? NSNumber
        ).uint16Value & 0o777
        XCTAssertEqual(permsAfterRestore, 0o600)
    }

    func testIsInSyncIgnoresDeadHistoricalAndOtherDisplaySpacesWhenActiveSpacesProvided() throws {
        let builtInURL = URL(fileURLWithPath: "/tmp/builtin.png")
        let externalURL = URL(fileURLWithPath: "/tmp/external.png")
        let staleURL = URL(fileURLWithPath: "/System/Library/Old.heic")

        let builtInEntry = try makeEntry(url: builtInURL)
        let externalEntry = try makeEntry(url: externalURL)
        let staleEntry = try makeEntry(url: staleURL)

        let rootFixture: [String: Any] = [
            "SystemDefault": staleEntry,
            "AllSpacesAndDisplays": [
                "Type": "idle",
                "Idle": try makeDesktopPayload(url: staleURL),
            ],
            "Displays": [
                "UUID-BUILTIN": builtInEntry,
                "UUID-EXTERNAL": externalEntry,
            ],
            "Spaces": [
                "SPACE-BUILTIN-LIVE": [
                    "Default": builtInEntry,
                    "Displays": [
                        "UUID-BUILTIN": builtInEntry,
                    ],
                ],
                "SPACE-EXTERNAL-LIVE": [
                    "Default": externalEntry,
                    "Displays": [
                        "UUID-EXTERNAL": externalEntry,
                    ],
                ],
                // Dead fullscreen space that was never populated for UUID-EXTERNAL or UUID-BUILTIN.
                "SPACE-DEAD-FULLSCREEN": [
                    "Default": staleEntry,
                    "Displays": [
                        "UUID-OTHER": staleEntry,
                    ],
                ],
            ],
        ]
        try writeRawPlist(rootFixture)

        let store = IndexPlistStore(plistURL: plistURL)
        let assignments: [String: URL] = [
            "UUID-BUILTIN": builtInURL,
            "UUID-EXTERNAL": externalURL,
        ]

        // Without activeSpaces, dead spaces cause isInSync to return false.
        XCTAssertFalse(try store.isInSync(assignments: assignments))

        // With activeSpaces scoped per display, dead and other-display spaces are ignored.
        let activeSpaces = ActiveSpaceSnapshot(
            allSpaceUUIDs: ["SPACE-BUILTIN-LIVE", "SPACE-EXTERNAL-LIVE", "SPACE-NOT-IN-PLIST"],
            spaceUUIDsByDisplay: [
                "UUID-BUILTIN": ["SPACE-BUILTIN-LIVE"],
                "UUID-EXTERNAL": ["SPACE-EXTERNAL-LIVE", "SPACE-NOT-IN-PLIST"],
            ],
            screensHaveSeparateSpaces: true
        )
        XCTAssertTrue(try store.isInSync(assignments: assignments, activeSpaces: activeSpaces))
        XCTAssertEqual(
            try store.apply(assignments: assignments, force: false, activeSpaces: activeSpaces),
            .alreadyInSync
        )
    }

    func testInspectSyncStateDistinguishesAlreadyInSyncSmoothEligibleAndRequiresUpdate() throws {
        let lockURL = URL(fileURLWithPath: "/System/Library/Lock.heic")
        let builtInURL = URL(fileURLWithPath: "/tmp/builtin.png")
        let externalURL = URL(fileURLWithPath: "/tmp/external.png")
        let shuffleA = URL(fileURLWithPath: "/tmp/shuffle_a.png")
        let shuffleB = URL(fileURLWithPath: "/tmp/shuffle_b.png")
        let linkedEntry = try makeLinkedEntry(url: lockURL)

        let rootFixture: [String: Any] = [
            "AllSpacesAndDisplays": linkedEntry,
            "SystemDefault": linkedEntry,
            "Displays": [
                "UUID-BUILTIN": linkedEntry,
            ],
            "Spaces": [
                "SPACE-1": [
                    "Default": linkedEntry,
                    "Displays": [
                        "UUID-BUILTIN": linkedEntry,
                    ],
                ],
            ],
        ]
        try writeRawPlist(rootFixture)

        let store = IndexPlistStore(plistURL: plistURL)
        let builtInOnly: [String: DisplayWallpaperAssignment] = [
            "UUID-BUILTIN": .single(builtInURL),
        ]

        // Before first apply (no backup + AllSpacesAndDisplays linked): requiresIndexUpdate.
        XCTAssertEqual(try store.inspectSyncState(assignments: builtInOnly), .requiresIndexUpdate)

        // Apply once to create backup and demote AllSpacesAndDisplays.
        XCTAssertEqual(try store.apply(assignments: builtInOnly, force: false), .updated)
        XCTAssertEqual(try store.inspectSyncState(assignments: builtInOnly), .alreadyInSync)

        // Connecting a new single-image external display is smoothApplyEligible.
        let dualSingle: [String: DisplayWallpaperAssignment] = [
            "UUID-BUILTIN": .single(builtInURL),
            "UUID-EXTERNAL": .single(externalURL),
        ]
        XCTAssertEqual(
            try store.inspectSyncState(assignments: dualSingle),
            .smoothApplyEligible(outOfSyncDisplayUUIDs: ["UUID-EXTERNAL"])
        )

        // Connecting a new display with native shuffle requiresIndexUpdate.
        let externalShuffle: [String: DisplayWallpaperAssignment] = [
            "UUID-BUILTIN": .single(builtInURL),
            "UUID-EXTERNAL": .shuffle(
                urls: [shuffleA, shuffleB],
                settings: ShuffleSettings(interval: .every30Minutes, order: .sequential)
            ),
        ]
        XCTAssertEqual(try store.inspectSyncState(assignments: externalShuffle), .requiresIndexUpdate)

        // Once external shuffle is synced, an out-of-sync single display is still smoothApplyEligible.
        XCTAssertEqual(try store.apply(assignments: externalShuffle, force: false), .updated)
        let mixedOutOfSync: [String: DisplayWallpaperAssignment] = [
            "UUID-BUILTIN": .single(URL(fileURLWithPath: "/tmp/builtin_new_res.png")),
            "UUID-EXTERNAL": .shuffle(
                urls: [shuffleA, shuffleB],
                settings: ShuffleSettings(interval: .every30Minutes, order: .sequential)
            ),
        ]
        XCTAssertEqual(
            try store.inspectSyncState(assignments: mixedOutOfSync),
            .smoothApplyEligible(outOfSyncDisplayUUIDs: ["UUID-BUILTIN"])
        )
    }

    // MARK: - Helpers

    private func writeRawPlist(_ root: [String: Any]) throws {
        let data = try PropertyListSerialization.data(fromPropertyList: root, format: .binary, options: 0)
        try data.write(to: plistURL)
    }

    private func writeFixturePlist(
        systemDefaultURL: URL,
        displayUUIDs: [String],
        spaces: [String: [String]]
    ) throws {
        let defaultEntry = try makeEntry(url: systemDefaultURL)
        var displaysDict: [String: Any] = [:]
        for uuid in displayUUIDs {
            displaysDict[uuid] = defaultEntry
        }

        var spacesDict: [String: Any] = [:]
        for (spaceID, uuids) in spaces {
            var spaceDisplays: [String: Any] = [:]
            for uuid in uuids {
                spaceDisplays[uuid] = defaultEntry
            }
            spacesDict[spaceID] = [
                "Default": defaultEntry,
                "Displays": spaceDisplays,
            ]
        }

        let root: [String: Any] = [
            "SystemDefault": defaultEntry,
            "Displays": displaysDict,
            "Spaces": spacesDict,
        ]
        let data = try PropertyListSerialization.data(fromPropertyList: root, format: .binary, options: 0)
        try data.write(to: plistURL)
    }

    private func makeEntry(url: URL) throws -> [String: Any] {
        [
            "Type": "individual",
            "Desktop": try makeDesktopPayload(url: url),
        ]
    }

    private func makeLinkedEntry(url: URL) throws -> [String: Any] {
        [
            "Type": "linked",
            "Linked": try makeDesktopPayload(url: url),
        ]
    }

    private func makeDesktopPayload(url: URL) throws -> [String: Any] {
        let config = try PropertyListSerialization.data(
            fromPropertyList: [
                "type": "imageFile",
                "url": ["relative": url.absoluteString],
            ],
            format: .binary,
            options: 0
        )
        return [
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
    }

    private func extractURL(fromSection section: NSDictionary) -> String? {
        guard let content = section["Content"] as? NSDictionary,
              let choices = content["Choices"] as? [NSDictionary],
              let configData = choices.first?["Configuration"] as? Data
        else {
            return nil
        }
        var format = PropertyListSerialization.PropertyListFormat.binary
        guard let config = try? PropertyListSerialization.propertyList(
            from: configData,
            options: [],
            format: &format
        ) as? [String: Any],
            let urlDict = config["url"] as? [String: Any]
        else {
            return nil
        }
        return urlDict["relative"] as? String
    }

    private func readRawPlist() throws -> NSDictionary {
        let data = try Data(contentsOf: plistURL)
        var format = PropertyListSerialization.PropertyListFormat.binary
        let plist = try PropertyListSerialization.propertyList(from: data, options: [], format: &format)
        return try XCTUnwrap(plist as? NSDictionary)
    }
}
