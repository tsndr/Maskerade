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

    func testSingleDisplayUpdatesAndSyncsAllSpacesAndDisplays() throws {
        let oldURL = URL(fileURLWithPath: "/System/Library/Old.heic")
        let targetURL = URL(fileURLWithPath: "/tmp/all_spaces_masked.png")
        let oldEntry = try makeEntry(url: oldURL)
        let targetEntry = try makeEntry(url: targetURL)

        let rootFixture: [String: Any] = [
            "SystemDefault": oldEntry,
            "AllSpacesAndDisplays": oldEntry,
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
        XCTAssertEqual(
            IndexPlistStore.extractImageURLString(from: allSpaces),
            targetURL.absoluteString
        )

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

    func testTransitionFromSingleToMultiDisplayDemotesIndividualAllSpacesAndDisplays() throws {
        let lockScreenURL = URL(fileURLWithPath: "/Users/test/Pictures/lock.jpg")
        let firstDisplayURL = URL(fileURLWithPath: "/tmp/display_a.jpeg")
        let secondDisplayURL = URL(fileURLWithPath: "/tmp/display_b.jpeg")
        let linkedEntry = try makeLinkedEntry(url: lockScreenURL)

        let rootFixture: [String: Any] = [
            "AllSpacesAndDisplays": linkedEntry,
            "SystemDefault": linkedEntry,
            "Spaces": [String: Any](),
            "Displays": [String: Any](),
        ]
        try writeRawPlist(rootFixture)

        let store = IndexPlistStore(plistURL: plistURL)
        XCTAssertEqual(try store.apply(assignments: ["UUID-A": firstDisplayURL], force: false), .updated)

        let singleRoot = try readRawPlist()
        let singleAllSpaces = try XCTUnwrap(singleRoot["AllSpacesAndDisplays"] as? NSDictionary)
        XCTAssertEqual(singleAllSpaces["Type"] as? String, "individual")

        let multiAssignments: [String: URL] = [
            "UUID-A": firstDisplayURL,
            "UUID-B": secondDisplayURL,
        ]
        XCTAssertFalse(try store.isInSync(assignments: multiAssignments))
        XCTAssertEqual(try store.apply(assignments: multiAssignments, force: false), .updated)

        let multiRoot = try readRawPlist()
        let multiAllSpaces = try XCTUnwrap(multiRoot["AllSpacesAndDisplays"] as? NSDictionary)
        XCTAssertEqual(multiAllSpaces["Type"] as? String, "idle")
        XCTAssertNil(multiAllSpaces["Desktop"])
        XCTAssertNil(multiAllSpaces["Linked"])
        let preservedIdle = try XCTUnwrap(multiAllSpaces["Idle"] as? NSDictionary)
        XCTAssertEqual(extractURL(fromSection: preservedIdle), lockScreenURL.absoluteString)

        XCTAssertTrue(try store.isInSync(assignments: multiAssignments))
        XCTAssertEqual(try store.apply(assignments: multiAssignments, force: false), .alreadyInSync)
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
