import Foundation
import XCTest
@testable import Maskerade

final class WallpaperLibraryTests: XCTestCase {
    func testAllShuffleIntervalAttosecondComponentsAndMetadata() {
        XCTAssertEqual(ShuffleInterval.allCases.count, 7)

        let expectedDurations: [(ShuffleInterval, TimeInterval?, String)] = [
            (.every5Minutes, 300, "afterDuration"),
            (.every15Minutes, 900, "afterDuration"),
            (.every30Minutes, 1_800, "afterDuration"),
            (.everyHour, 3_600, "afterDuration"),
            (.everyDay, 86_400, "afterDuration"),
            (.onWake, nil, "onWake"),
            (.onLogin, nil, "onLogin"),
        ]

        let attosecondsPerSecond: UInt64 = 1_000_000_000_000_000_000
        for (interval, expectedSeconds, expectedNativeType) in expectedDurations {
            XCTAssertEqual(interval.durationSeconds, expectedSeconds, "Duration mismatch for \(interval)")
            XCTAssertEqual(interval.nativeShuffleType, expectedNativeType, "Native type mismatch for \(interval)")

            if let seconds = expectedSeconds {
                let expected = UInt64(seconds).multipliedFullWidth(by: attosecondsPerSecond)
                let actual = interval.attosecondComponents
                XCTAssertEqual(actual?.high, Int64(bitPattern: expected.high), "High mismatch for \(interval)")
                XCTAssertEqual(actual?.low, expected.low, "Low mismatch for \(interval)")
            } else {
                XCTAssertNil(interval.attosecondComponents, "Expected nil attoseconds for \(interval)")
            }
        }

        // Cross-check the known 30-minute plist encoding vector.
        let thirtyMin = ShuffleInterval.every30Minutes.attosecondComponents
        XCTAssertEqual(thirtyMin?.high, 97)
        XCTAssertEqual(thirtyMin?.low, 10_665_824_850_173_493_248)
    }

    func testWallpaperPlaylistDeduplicatesAndDropsEmptyStringsOnInitAndCodable() throws {
        let fromInit = WallpaperPlaylist(
            assetIDs: ["a", "", "b", "a", "", "c", "b"],
            shuffle: ShuffleSettings(interval: .everyHour, order: .sequential)
        )
        XCTAssertEqual(fromInit.assetIDs, ["a", "b", "c"])
        XCTAssertTrue(fromInit.isShuffling)

        let rawJSON = """
        {
            "assetIDs": ["", "a", "b", "a", "", "c", "b", ""],
            "shuffle": {
                "interval": "every15Minutes",
                "order": "sequential"
            }
        }
        """
        let decoded = try JSONDecoder().decode(WallpaperPlaylist.self, from: Data(rawJSON.utf8))
        XCTAssertEqual(decoded.assetIDs, ["a", "b", "c"])
        XCTAssertEqual(decoded.shuffle.interval, .every15Minutes)
        XCTAssertEqual(decoded.shuffle.order, .sequential)
    }

    func testWallpaperPlaylistEnforcesMaxCount200() throws {
        XCTAssertEqual(WallpaperPlaylist.defaultMaxPlaylistAssets, 200)
        XCTAssertEqual(SourceStore.defaultMaxPlaylistAssets, WallpaperPlaylist.defaultMaxPlaylistAssets)

        let ids250 = (0..<250).map { String(format: "%08x", $0) }

        let fromInit = WallpaperPlaylist(assetIDs: ids250)
        XCTAssertEqual(fromInit.assetIDs.count, 200)
        XCTAssertEqual(fromInit.assetIDs.first, ids250[0])
        XCTAssertEqual(fromInit.assetIDs.last, ids250[199])

        let payload: [String: Any] = [
            "assetIDs": ids250,
            "shuffle": [
                "interval": "every30Minutes",
                "order": "random",
            ],
        ]
        let data = try JSONSerialization.data(withJSONObject: payload)
        let decoded = try JSONDecoder().decode(WallpaperPlaylist.self, from: data)
        XCTAssertEqual(decoded.assetIDs.count, 200)

        var appended = WallpaperPlaylist.empty
        appended.appendAssetIDs(ids250)
        XCTAssertEqual(appended.assetIDs.count, 200)

        var customCapped = WallpaperPlaylist(assetIDs: ["a"])
        customCapped.appendAssetIDs(["a", "", "b", "c", "d"], maxCount: 3)
        XCTAssertEqual(customCapped.assetIDs, ["a", "b", "c"])
    }

    func testShuffleEnumsDecodeUnknownFutureRawValuesGracefully() throws {
        let json = """
        {
            "interval": "every2Hours",
            "order": "smartAdaptive"
        }
        """
        let settings = try JSONDecoder().decode(ShuffleSettings.self, from: Data(json.utf8))
        XCTAssertEqual(settings.interval, .every30Minutes)
        XCTAssertEqual(settings.order, .random)

        let encoded = try JSONEncoder().encode(settings)
        let roundTripped = try JSONDecoder().decode(ShuffleSettings.self, from: encoded)
        XCTAssertEqual(roundTripped, settings)
    }

    func testWallpaperLibraryEmptyOverridePruningAndPruneUnreferencedAssets() throws {
        let assetA = makeAsset(id: "aaaaaaaa11111111")
        let assetB = makeAsset(id: "bbbbbbbb22222222")
        let assetC = makeAsset(id: "cccccccc33333333")

        var library = WallpaperLibrary(
            assets: [
                assetA.sha256Prefix: assetA,
                assetB.sha256Prefix: assetB,
                assetC.sha256Prefix: assetC,
            ],
            defaultPlaylist: WallpaperPlaylist(assetIDs: [assetA.sha256Prefix, "missing_id"]),
            displayOverrides: [
                "DISP-EMPTY": .empty,
                "DISP-DANGLING": WallpaperPlaylist(assetIDs: ["nonexistent"]),
                "DISP-VALID": WallpaperPlaylist(assetIDs: [assetB.sha256Prefix, "also_missing"]),
            ]
        )

        // Init immediately strips empty overrides.
        XCTAssertFalse(library.hasOverride(for: "DISP-EMPTY"))
        XCTAssertTrue(library.hasOverride(for: "DISP-VALID"))

        // Pruning drops dangling references, removes now-empty overrides, and removes unreferenced assets (assetC).
        library.pruneUnreferencedAssets()
        XCTAssertEqual(library.defaultPlaylist.assetIDs, [assetA.sha256Prefix])
        XCTAssertFalse(library.hasOverride(for: "DISP-DANGLING"))
        XCTAssertEqual(library.displayOverrides["DISP-VALID"]?.assetIDs, [assetB.sha256Prefix])
        XCTAssertEqual(Set(library.assets.keys), Set([assetA.sha256Prefix, assetB.sha256Prefix]))

        // Decoding a library whose override contains only empty strings drops that override cleanly.
        let encoded = try JSONEncoder().encode(library)
        var rawDict = try XCTUnwrap(JSONSerialization.jsonObject(with: encoded) as? [String: Any])
        var overrides = try XCTUnwrap(rawDict["displayOverrides"] as? [String: Any])
        overrides["DISP-BLANK"] = [
            "assetIDs": ["", ""],
            "shuffle": ["interval": "futureInterval", "order": "futureOrder"],
        ]
        rawDict["displayOverrides"] = overrides
        let modifiedData = try JSONSerialization.data(withJSONObject: rawDict)

        let decoded = try JSONDecoder().decode(WallpaperLibrary.self, from: modifiedData)
        XCTAssertFalse(decoded.hasOverride(for: "DISP-BLANK"))
        XCTAssertTrue(decoded.hasOverride(for: "DISP-VALID"))
    }

    private func makeAsset(id: String) -> SourceWallpaper {
        SourceWallpaper(
            storedURL: URL(fileURLWithPath: "/tmp/source_\(id).png"),
            storedFileName: "source_\(id).png",
            originalFileName: "\(id).png",
            originalPath: "/tmp/\(id).png",
            sha256Prefix: id,
            outputExtension: "png"
        )
    }
}
