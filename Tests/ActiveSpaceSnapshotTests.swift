import Foundation
import XCTest
@testable import Maskerade

final class ActiveSpaceSnapshotTests: XCTestCase {
    func testParseResolvesMainDisplayMonitorsCollapsedSpacesAndSpaceProperties() throws {
        let configuration: [String: Any] = [
            "Management Data": [
                "Monitors": [
                    [
                        "Display Identifier": "Main",
                        "Current Space": [
                            "Display Identifier": "UUID-MAIN",
                            "uuid": "SPACE-MAIN-2",
                        ],
                        "Spaces": [
                            ["uuid": ""],
                            ["uuid": "SPACE-MAIN-1"],
                            ["uuid": "SPACE-MAIN-2"],
                        ],
                    ],
                    [
                        "Display Identifier": "UUID-EXT",
                        "Current Space": [
                            "uuid": "SPACE-EXT-1",
                        ],
                        "Spaces": [
                            ["uuid": "SPACE-EXT-1"],
                        ],
                    ],
                    [
                        "Display Identifier": "UUID-COLLAPSED",
                        "Collapsed Space": [
                            "uuid": "SPACE-COLLAPSED-1",
                        ],
                    ],
                    [
                        "Display Identifier": "UUID-COLLAPSED",
                        "Collapsed Space": [
                            "uuid": "SPACE-COLLAPSED-2",
                        ],
                    ],
                ],
            ],
            "Space Properties": [
                ["name": ""],
                ["name": "SPACE-MAIN-1"],
                ["name": "SPACE-MAIN-2"],
                ["name": "SPACE-EXT-1"],
                ["name": "SPACE-EXTRA"],
            ],
        ]

        let separateSnapshot = try XCTUnwrap(
            ActiveSpaceSnapshot.parse(
                configuration: configuration,
                primaryDisplayUUID: "UUID-PRIMARY-OVERRIDE",
                screensHaveSeparateSpaces: true
            )
        )

        XCTAssertEqual(
            separateSnapshot.allSpaceUUIDs,
            ["", "SPACE-MAIN-1", "SPACE-MAIN-2", "SPACE-EXT-1", "SPACE-COLLAPSED-1", "SPACE-COLLAPSED-2", "SPACE-EXTRA"]
        )
        XCTAssertEqual(
            separateSnapshot.relevantSpaceUUIDs(for: "UUID-PRIMARY-OVERRIDE"),
            ["", "SPACE-MAIN-1", "SPACE-MAIN-2"]
        )
        XCTAssertEqual(
            separateSnapshot.relevantSpaceUUIDs(for: "UUID-EXT"),
            ["SPACE-EXT-1"]
        )
        XCTAssertEqual(
            separateSnapshot.relevantSpaceUUIDs(for: "UUID-COLLAPSED"),
            ["SPACE-COLLAPSED-1", "SPACE-COLLAPSED-2"]
        )
        // Unknown newly connected display falls back to all live space UUIDs.
        XCTAssertEqual(
            separateSnapshot.relevantSpaceUUIDs(for: "UUID-BRAND-NEW"),
            separateSnapshot.allSpaceUUIDs
        )

        // When displays share Spaces, every display checks all live space UUIDs.
        let sharedSnapshot = try XCTUnwrap(
            ActiveSpaceSnapshot.parse(
                configuration: configuration,
                primaryDisplayUUID: "UUID-PRIMARY-OVERRIDE",
                screensHaveSeparateSpaces: false
            )
        )
        XCTAssertEqual(
            sharedSnapshot.relevantSpaceUUIDs(for: "UUID-EXT"),
            sharedSnapshot.allSpaceUUIDs
        )
    }

    func testParseReturnsNilWhenNoSpacesPresent() {
        XCTAssertNil(
            ActiveSpaceSnapshot.parse(
                configuration: [:],
                primaryDisplayUUID: "UUID-MAIN",
                screensHaveSeparateSpaces: true
            )
        )
    }
}
