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

    // MARK: - Helpers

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
        let config = try PropertyListSerialization.data(
            fromPropertyList: [
                "type": "imageFile",
                "url": ["relative": url.absoluteString],
            ],
            format: .binary,
            options: 0
        )
        return [
            "Desktop": [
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
            ],
        ]
    }

    private func readRawPlist() throws -> NSDictionary {
        let data = try Data(contentsOf: plistURL)
        var format = PropertyListSerialization.PropertyListFormat.binary
        let plist = try PropertyListSerialization.propertyList(from: data, options: [], format: &format)
        return try XCTUnwrap(plist as? NSDictionary)
    }
}
