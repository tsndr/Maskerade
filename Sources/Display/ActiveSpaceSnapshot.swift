import CoreFoundation
import Foundation

struct ActiveSpaceSnapshot: Equatable, Sendable {
    static let spacesDomain = "com.apple.spaces"
    static let configurationKey = "SpacesDisplayConfiguration"

    let allSpaceUUIDs: Set<String>
    let spaceUUIDsByDisplay: [String: Set<String>]
    let screensHaveSeparateSpaces: Bool

    init(
        allSpaceUUIDs: Set<String>,
        spaceUUIDsByDisplay: [String: Set<String>] = [:],
        screensHaveSeparateSpaces: Bool = true
    ) {
        self.allSpaceUUIDs = allSpaceUUIDs
        self.spaceUUIDsByDisplay = spaceUUIDsByDisplay
        self.screensHaveSeparateSpaces = screensHaveSeparateSpaces
    }

    func relevantSpaceUUIDs(for displayUUID: String) -> Set<String>? {
        if screensHaveSeparateSpaces,
           let perDisplay = spaceUUIDsByDisplay[displayUUID],
           !perDisplay.isEmpty
        {
            return perDisplay
        }
        return allSpaceUUIDs.isEmpty ? nil : allSpaceUUIDs
    }

    static func current(
        primaryDisplayUUID: String?,
        screensHaveSeparateSpaces: Bool
    ) -> ActiveSpaceSnapshot? {
        let domain = spacesDomain as CFString
        CFPreferencesAppSynchronize(domain)
        guard let config = CFPreferencesCopyAppValue(configurationKey as CFString, domain) as? [String: Any] else {
            return nil
        }
        return parse(
            configuration: config,
            primaryDisplayUUID: primaryDisplayUUID,
            screensHaveSeparateSpaces: screensHaveSeparateSpaces
        )
    }

    static func parse(
        configuration: [String: Any],
        primaryDisplayUUID: String?,
        screensHaveSeparateSpaces: Bool
    ) -> ActiveSpaceSnapshot? {
        var allSpaceUUIDs: Set<String> = []
        var spaceUUIDsByDisplay: [String: Set<String>] = [:]

        if let managementData = configuration["Management Data"] as? [String: Any],
           let monitors = managementData["Monitors"] as? [[String: Any]]
        {
            for monitor in monitors {
                let rawDisplayID = monitor["Display Identifier"] as? String
                let currentSpace = monitor["Current Space"] as? [String: Any]
                let nestedDisplayID = currentSpace?["Display Identifier"] as? String

                let resolvedDisplayUUID: String?
                if rawDisplayID == "Main" {
                    resolvedDisplayUUID = primaryDisplayUUID ?? nestedDisplayID
                } else {
                    resolvedDisplayUUID = rawDisplayID
                }

                var monitorSpaceUUIDs: Set<String> = []
                if let uuid = currentSpace?["uuid"] as? String {
                    monitorSpaceUUIDs.insert(uuid)
                }
                if let spaces = monitor["Spaces"] as? [[String: Any]] {
                    for space in spaces {
                        if let uuid = space["uuid"] as? String {
                            monitorSpaceUUIDs.insert(uuid)
                        }
                    }
                }
                if let collapsedSpace = monitor["Collapsed Space"] as? [String: Any],
                   let uuid = collapsedSpace["uuid"] as? String
                {
                    monitorSpaceUUIDs.insert(uuid)
                }

                guard !monitorSpaceUUIDs.isEmpty else { continue }
                allSpaceUUIDs.formUnion(monitorSpaceUUIDs)
                if let resolvedDisplayUUID, !resolvedDisplayUUID.isEmpty {
                    spaceUUIDsByDisplay[resolvedDisplayUUID, default: []].formUnion(monitorSpaceUUIDs)
                }
            }
        }

        if let spaceProperties = configuration["Space Properties"] as? [[String: Any]] {
            for property in spaceProperties {
                if let uuid = property["name"] as? String {
                    allSpaceUUIDs.insert(uuid)
                }
            }
        }

        guard !allSpaceUUIDs.isEmpty else {
            return nil
        }

        return ActiveSpaceSnapshot(
            allSpaceUUIDs: allSpaceUUIDs,
            spaceUUIDsByDisplay: spaceUUIDsByDisplay,
            screensHaveSeparateSpaces: screensHaveSeparateSpaces
        )
    }
}
