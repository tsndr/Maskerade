import Foundation

enum IndexPlistCodec {
    static let imageProviderID = "com.apple.wallpaper.choice.image"

    private struct PreparedDesktop: Sendable {
        let choiceConfigs: [Data]
        let shuffleSettings: ShuffleSettings?
        let timestamp: Date
    }

    private struct TargetMatcher {
        let assignment: DisplayWallpaperAssignment
        let standardizedTargets: [URL]
        let standardizedCounts: [URL: Int]
        var canonicalTargetCache: [URL: URL] = [:]
        var canonicalCounts: [URL: Int]?

        init(assignment: DisplayWallpaperAssignment) {
            self.assignment = assignment
            let urls = assignment.urls
            let standardized = urls.map(\.standardizedFileURL)
            self.standardizedTargets = standardized
            var counts: [URL: Int] = [:]
            counts.reserveCapacity(standardized.count)
            for url in standardized {
                counts[url, default: 0] += 1
            }
            self.standardizedCounts = counts
        }

        mutating func matches(_ extracted: IndexPlistStore.ExtractedDesktopState) -> Bool {
            switch assignment {
            case let .single(targetURL):
                guard extracted.shuffleType == nil,
                      extracted.durationHigh == nil,
                      extracted.durationLow == nil,
                      extracted.imageURLStrings.count == 1
                else {
                    return false
                }
                return urlsMatch(extracted.imageURLStrings[0], targetURL: targetURL)

            case let .shuffle(targetURLs, settings):
                guard extracted.shuffleType == settings.interval.nativeShuffleType,
                      extracted.imageURLStrings.count == targetURLs.count
                else {
                    return false
                }

                if let (expectedHigh, expectedLow) = settings.interval.attosecondComponents {
                    guard extracted.durationHigh == expectedHigh,
                          extracted.durationLow == expectedLow
                    else {
                        return false
                    }
                } else {
                    guard extracted.durationHigh == nil, extracted.durationLow == nil else {
                        return false
                    }
                }

                switch settings.order {
                case .sequential:
                    for (extractedString, targetURL) in zip(extracted.imageURLStrings, targetURLs) {
                        if !urlsMatch(extractedString, targetURL: targetURL) {
                            return false
                        }
                    }
                    return true

                case .random:
                    var extractedURLs: [URL] = []
                    extractedURLs.reserveCapacity(extracted.imageURLStrings.count)
                    var extractedStandardizedCounts: [URL: Int] = [:]
                    extractedStandardizedCounts.reserveCapacity(extracted.imageURLStrings.count)

                    for extractedString in extracted.imageURLStrings {
                        guard let parsed = URL(string: extractedString) else {
                            return false
                        }
                        extractedURLs.append(parsed)
                        extractedStandardizedCounts[parsed.standardizedFileURL, default: 0] += 1
                    }

                    if extractedStandardizedCounts == standardizedCounts {
                        return true
                    }

                    // Fall back to canonical symlink-resolved multiset only when standardized URLs disagree.
                    let expectedCanonical = resolvedCanonicalCounts()
                    var extractedCanonicalCounts: [URL: Int] = [:]
                    extractedCanonicalCounts.reserveCapacity(extractedURLs.count)
                    for url in extractedURLs {
                        extractedCanonicalCounts[FileSystem.canonicalFileURL(url), default: 0] += 1
                    }
                    return extractedCanonicalCounts == expectedCanonical
                }
            }
        }

        private mutating func resolvedCanonicalCounts() -> [URL: Int] {
            if let cached = canonicalCounts {
                return cached
            }
            var counts: [URL: Int] = [:]
            counts.reserveCapacity(standardizedTargets.count)
            for url in assignment.urls {
                let canonical = canonicalURL(for: url)
                counts[canonical, default: 0] += 1
            }
            canonicalCounts = counts
            return counts
        }

        private mutating func canonicalURL(for targetURL: URL) -> URL {
            if let cached = canonicalTargetCache[targetURL] {
                return cached
            }
            let resolved = FileSystem.canonicalFileURL(targetURL)
            canonicalTargetCache[targetURL] = resolved
            return resolved
        }

        private mutating func urlsMatch(_ extractedURLString: String, targetURL: URL) -> Bool {
            if extractedURLString == targetURL.absoluteString {
                return true
            }
            guard let extractedURL = URL(string: extractedURLString) else {
                return false
            }
            if extractedURL.standardizedFileURL == targetURL.standardizedFileURL {
                return true
            }
            return FileSystem.canonicalFileURL(extractedURL) == canonicalURL(for: targetURL)
        }
    }

    static func hasValidRootSchema(_ root: NSDictionary) -> Bool {
        root["SystemDefault"] is NSDictionary
            && root["Displays"] is NSDictionary
            && root["Spaces"] is NSDictionary
    }

    static func normalizeAssignments(
        _ assignments: [String: DisplayWallpaperAssignment]
    ) -> [String: DisplayWallpaperAssignment] {
        var result: [String: DisplayWallpaperAssignment] = [:]
        result.reserveCapacity(assignments.count)
        for (uuid, assignment) in assignments {
            switch assignment {
            case let .single(url):
                result[uuid] = .single(url)
            case let .shuffle(urls, settings):
                if urls.count > 1 {
                    result[uuid] = .shuffle(urls: urls, settings: settings)
                } else if let first = urls.first {
                    result[uuid] = .single(first)
                }
            }
        }
        return result
    }

    static func isInSync(
        root: NSDictionary,
        normalizedAssignments: [String: DisplayWallpaperAssignment],
        activeSpaces: ActiveSpaceSnapshot? = nil
    ) throws -> Bool {
        guard !normalizedAssignments.isEmpty else { return true }
        let outOfSync = try outOfSyncDisplayUUIDs(
            root: root,
            normalizedAssignments: normalizedAssignments,
            activeSpaces: activeSpaces
        )
        return outOfSync.isEmpty && isAllSpacesDemoted(root: root)
    }

    static func outOfSyncDisplayUUIDs(
        root: NSDictionary,
        normalizedAssignments: [String: DisplayWallpaperAssignment],
        activeSpaces: ActiveSpaceSnapshot? = nil
    ) throws -> Set<String> {
        guard !normalizedAssignments.isEmpty else { return [] }

        guard let displaysDict = root["Displays"] as? NSDictionary,
              let spacesDict = root["Spaces"] as? NSDictionary
        else {
            throw IndexPlistStoreError.invalidSchema("Missing top-level Displays or Spaces dictionary")
        }

        var outOfSync: Set<String> = []

        for (uuid, targetAssignment) in normalizedAssignments {
            var matcher = TargetMatcher(assignment: targetAssignment)

            guard let displayEntry = displaysDict[uuid] as? NSDictionary,
                  let displayExtracted = extractDesktopState(from: displayEntry),
                  matcher.matches(displayExtracted)
            else {
                outOfSync.insert(uuid)
                continue
            }

            let relevantSpaceKeys = activeSpaces?.relevantSpaceUUIDs(for: uuid)
            var displayInSync = true

            for (rawSpaceKey, spaceValue) in spacesDict {
                if let relevantSpaceKeys {
                    guard let spaceKey = rawSpaceKey as? String,
                          relevantSpaceKeys.contains(spaceKey)
                    else {
                        continue
                    }
                }
                guard let space = spaceValue as? NSDictionary else { continue }
                guard let spaceDisplays = space["Displays"] as? NSDictionary,
                      let spaceDisplayEntry = spaceDisplays[uuid] as? NSDictionary,
                      let spaceExtracted = extractDesktopState(from: spaceDisplayEntry),
                      matcher.matches(spaceExtracted)
                else {
                    displayInSync = false
                    break
                }

                if spaceDisplays.count == 1,
                   normalizedAssignments.count == 1,
                   let defaultEntry = space["Default"] as? NSDictionary
                {
                    guard let defaultExtracted = extractDesktopState(from: defaultEntry),
                          matcher.matches(defaultExtracted)
                    else {
                        displayInSync = false
                        break
                    }
                }
            }

            if !displayInSync {
                outOfSync.insert(uuid)
            }
        }

        return outOfSync
    }

    static func isAllSpacesDemoted(root: NSDictionary) -> Bool {
        guard let allSpacesEntry = root["AllSpacesAndDisplays"] as? NSDictionary else {
            return true
        }
        return (allSpacesEntry["Type"] as? String) == "idle"
            && allSpacesEntry["Desktop"] == nil
            && allSpacesEntry["Linked"] == nil
    }

    static func apply(
        normalizedAssignments: [String: DisplayWallpaperAssignment],
        to root: NSMutableDictionary,
        timestamp: Date = Date()
    ) throws {
        guard let systemDefault = root["SystemDefault"] as? NSDictionary,
              let displaysDict = root["Displays"] as? NSMutableDictionary,
              let spacesDict = root["Spaces"] as? NSMutableDictionary
        else {
            throw IndexPlistStoreError.invalidSchema("Missing SystemDefault, Displays, or Spaces")
        }

        for (uuid, assignment) in normalizedAssignments {
            // Pre-serialize choices once per display so all Spaces share one consistent order and skip redundant plist encoding.
            let prepared = try prepareDesktop(for: assignment, timestamp: timestamp)
            let displayDesktop = instantiateDesktopDictionary(from: prepared)
            try setDesktop(displayDesktop, forKey: uuid, in: displaysDict, template: systemDefault)

            for spaceValue in spacesDict.allValues {
                guard let space = spaceValue as? NSMutableDictionary else { continue }
                let spaceDisplays: NSMutableDictionary
                if let existing = space["Displays"] as? NSMutableDictionary {
                    spaceDisplays = existing
                } else {
                    spaceDisplays = NSMutableDictionary()
                    space["Displays"] = spaceDisplays
                }

                let perSpaceDesktop = instantiateDesktopDictionary(from: prepared)
                try setDesktop(perSpaceDesktop, forKey: uuid, in: spaceDisplays, template: systemDefault)

                if spaceDisplays.count == 1, normalizedAssignments.count == 1 {
                    let defaultDesktop = instantiateDesktopDictionary(from: prepared)
                    try setDesktop(defaultDesktop, forKey: "Default", in: space, template: systemDefault)
                }
            }
        }

        if root["AllSpacesAndDisplays"] is NSMutableDictionary {
            // Always demote global desktop override so per-display entries apply independently
            // and clamshell or disconnect transitions cannot leak one display's mask onto another.
            try demoteAllSpacesToIdleOnly(in: root, template: systemDefault)
        }
    }

    static func extractImageURLString(from entry: NSDictionary) -> String? {
        guard let state = extractDesktopState(from: entry),
              state.shuffleType == nil,
              state.imageURLStrings.count == 1
        else {
            return nil
        }
        return state.imageURLStrings.first
    }

    static func extractDesktopState(from entry: NSDictionary) -> IndexPlistStore.ExtractedDesktopState? {
        if let type = entry["Type"] as? String, type != "individual" {
            return nil
        }

        guard let desktop = entry["Desktop"] as? NSDictionary,
              let content = desktop["Content"] as? NSDictionary,
              let choices = content["Choices"] as? [NSDictionary],
              !choices.isEmpty
        else {
            return nil
        }

        var urlStrings: [String] = []
        urlStrings.reserveCapacity(choices.count)

        for choice in choices {
            guard let provider = choice["Provider"] as? String,
                  provider == imageProviderID,
                  let configData = choice["Configuration"] as? Data
            else {
                return nil
            }

            var format = PropertyListSerialization.PropertyListFormat.binary
            guard let config = try? PropertyListSerialization.propertyList(
                from: configData,
                options: [],
                format: &format
            ) as? [String: Any],
                (config["type"] as? String) == "imageFile",
                let urlDict = config["url"] as? [String: Any],
                let relative = urlDict["relative"] as? String
            else {
                return nil
            }

            urlStrings.append(relative)
        }

        var shuffleType: String?
        var durationHigh: Int64?
        var durationLow: UInt64?

        if let shuffleDict = content["Shuffle"] as? NSDictionary {
            guard let parsedType = shuffleDict["Type"] as? String else {
                return nil
            }
            shuffleType = parsedType
            if let durationArray = shuffleDict["Duration"] as? [NSNumber] {
                guard durationArray.count == 2 else {
                    return nil
                }
                durationHigh = durationArray[0].int64Value
                durationLow = durationArray[1].uint64Value
            }
        } else if let shuffleMarker = content["Shuffle"] as? String {
            guard shuffleMarker == "$null" else {
                return nil
            }
        } else if content["Shuffle"] != nil {
            return nil
        }

        return IndexPlistStore.ExtractedDesktopState(
            imageURLStrings: urlStrings,
            shuffleType: shuffleType,
            durationHigh: durationHigh,
            durationLow: durationLow
        )
    }

    private static func prepareDesktop(
        for assignment: DisplayWallpaperAssignment,
        timestamp: Date
    ) throws -> PreparedDesktop {
        switch assignment {
        case let .single(targetURL):
            return PreparedDesktop(
                choiceConfigs: [try makeImageConfigData(for: targetURL)],
                shuffleSettings: nil,
                timestamp: timestamp
            )

        case let .shuffle(urls, settings):
            let orderedURLs = settings.order == .random ? urls.shuffled() : urls
            let configs = try orderedURLs.map { try makeImageConfigData(for: $0) }
            return PreparedDesktop(
                choiceConfigs: configs,
                shuffleSettings: settings,
                timestamp: timestamp
            )
        }
    }

    private static func instantiateDesktopDictionary(from prepared: PreparedDesktop) -> NSMutableDictionary {
        let choices = NSMutableArray(capacity: prepared.choiceConfigs.count)
        for configData in prepared.choiceConfigs {
            let choice: NSMutableDictionary = [
                "Configuration": configData,
                "Files": NSMutableArray(),
                "Provider": imageProviderID,
            ]
            choices.add(choice)
        }

        let shuffleValue: Any
        if let settings = prepared.shuffleSettings {
            let shuffleDict = NSMutableDictionary()
            shuffleDict["Type"] = settings.interval.nativeShuffleType
            if let (high, low) = settings.interval.attosecondComponents {
                shuffleDict["Duration"] = NSMutableArray(array: [
                    NSNumber(value: high),
                    NSNumber(value: low),
                ])
            }
            shuffleValue = shuffleDict
        } else {
            shuffleValue = "$null"
        }

        let content: NSMutableDictionary = [
            "Choices": choices,
            "EncodedOptionValues": "$null",
            "Shuffle": shuffleValue,
        ]
        return [
            "LastSet": prepared.timestamp,
            "LastUse": prepared.timestamp,
            "Content": content,
        ]
    }

    private static func makeImageConfigData(for targetURL: URL) throws -> Data {
        let configPayload: [String: Any] = [
            "type": "imageFile",
            "url": [
                "relative": targetURL.absoluteString,
            ],
        ]

        return try PropertyListSerialization.data(
            fromPropertyList: configPayload,
            format: .binary,
            options: 0
        )
    }

    private static func setDesktop(
        _ desktop: NSMutableDictionary,
        forKey key: String,
        in container: NSMutableDictionary,
        template: NSDictionary
    ) throws {
        let entry: NSMutableDictionary
        if let existing = container[key] as? NSMutableDictionary {
            entry = existing
        } else {
            entry = try deepMutableCopy(of: template)
            container[key] = entry
        }

        // Convert "linked" entries to "individual" while preserving the active linked lock screen.
        try preserveIdlePayload(in: entry, template: template)
        entry.removeObject(forKey: "Linked")
        entry["Type"] = "individual"
        entry["Desktop"] = desktop
    }

    private static func demoteAllSpacesToIdleOnly(
        in root: NSMutableDictionary,
        template: NSDictionary
    ) throws {
        guard let entry = root["AllSpacesAndDisplays"] as? NSMutableDictionary else {
            return
        }

        try preserveIdlePayload(in: entry, template: template)
        entry.removeObject(forKey: "Linked")
        entry.removeObject(forKey: "Desktop")

        if entry["Idle"] != nil {
            entry["Type"] = "idle"
        } else {
            root.removeObject(forKey: "AllSpacesAndDisplays")
        }
    }

    private static func preserveIdlePayload(
        in entry: NSMutableDictionary,
        template: NSDictionary
    ) throws {
        if (entry["Type"] as? String) == "linked",
           let linked = entry["Linked"] as? NSDictionary
        {
            entry["Idle"] = try deepMutableCopy(of: linked)
        } else if entry["Idle"] == nil {
            if let linked = entry["Linked"] as? NSDictionary {
                entry["Idle"] = try deepMutableCopy(of: linked)
            } else if let templateIdle = template["Idle"] as? NSDictionary {
                entry["Idle"] = try deepMutableCopy(of: templateIdle)
            } else if let templateLinked = template["Linked"] as? NSDictionary {
                entry["Idle"] = try deepMutableCopy(of: templateLinked)
            }
        }
    }

    private static func deepMutableCopy(of dict: NSDictionary) throws -> NSMutableDictionary {
        let data = try PropertyListSerialization.data(
            fromPropertyList: dict,
            format: .binary,
            options: 0
        )
        var format = PropertyListSerialization.PropertyListFormat.binary
        guard let copy = try PropertyListSerialization.propertyList(
            from: data,
            options: [.mutableContainers],
            format: &format
        ) as? NSMutableDictionary else {
            throw IndexPlistStoreError.serializationFailed
        }
        return copy
    }
}
