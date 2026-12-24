import Foundation

enum IndexPlistApplyOutcome: Equatable, Sendable {
    case alreadyInSync
    case updated
}

enum IndexPlistStoreError: LocalizedError, Equatable, Sendable {
    case plistNotFound(URL)
    case unreadablePlist(URL)
    case invalidSchema(String)
    case serializationFailed
    case backupFailed(URL, String)
    case backupNotFound

    var errorDescription: String? {
        switch self {
        case let .plistNotFound(url):
            return "Wallpaper store not found at \(url.path)."
        case let .unreadablePlist(url):
            return "Unable to parse wallpaper store at \(url.path)."
        case let .invalidSchema(detail):
            return "Unexpected wallpaper store schema: \(detail)."
        case .serializationFailed:
            return "Failed to serialize updated wallpaper store."
        case let .backupFailed(url, detail):
            return "Failed to create wallpaper store backup at \(url.path): \(detail)"
        case .backupNotFound:
            return "No wallpaper store backup was found to restore."
        }
    }
}

struct IndexPlistStore: Sendable {
    static let imageProviderID = "com.apple.wallpaper.choice.image"

    let plistURL: URL
    let backupURL: URL

    private var legacyBackupURL: URL {
        plistURL
            .deletingLastPathComponent()
            .appendingPathComponent("Index.plist.maskerade.bak", isDirectory: false)
    }

    var hasBackup: Bool {
        let fm = FileManager.default
        return Self.regularFileExists(at: backupURL, fileManager: fm)
            || Self.regularFileExists(at: legacyBackupURL, fileManager: fm)
    }

    init(plistURL: URL? = nil, backupURL: URL? = nil) {
        let appSupport = FileManager.default.urls(
            for: .applicationSupportDirectory,
            in: .userDomainMask
        ).first ?? URL(fileURLWithPath: NSHomeDirectory())
            .appendingPathComponent("Library/Application Support", isDirectory: true)

        if let plistURL {
            self.plistURL = plistURL
            self.backupURL = backupURL ?? plistURL
                .deletingLastPathComponent()
                .appendingPathComponent("Index.plist.maskerade.bak", isDirectory: false)
        } else {
            self.plistURL = appSupport
                .appendingPathComponent("com.apple.wallpaper/Store/Index.plist", isDirectory: false)
            self.backupURL = backupURL ?? appSupport
                .appendingPathComponent("Maskerade/Backups/Index.plist.bak", isDirectory: false)
        }
    }

    struct ExtractedDesktopState: Equatable, Sendable {
        let imageURLStrings: [String]
        let shuffleType: String?
        let durationHigh: Int64?
        let durationLow: UInt64?
    }

    func isInSync(assignments: [String: URL]) throws -> Bool {
        try isInSync(assignments: assignments.mapValues { .single($0) })
    }

    func isInSync(assignments: [String: DisplayWallpaperAssignment]) throws -> Bool {
        guard !assignments.isEmpty else { return true }
        let (root, _) = try loadRootDictionary()
        return try isInSync(root: root, assignments: assignments)
    }

    func apply(assignments: [String: URL], force: Bool = false) throws -> IndexPlistApplyOutcome {
        try apply(assignments: assignments.mapValues { .single($0) }, force: force)
    }

    func apply(
        assignments: [String: DisplayWallpaperAssignment],
        force: Bool = false
    ) throws -> IndexPlistApplyOutcome {
        let normalized = Self.normalizeAssignments(assignments)
        guard !normalized.isEmpty else { return .alreadyInSync }

        let (root, rawData) = try loadRootDictionary()

        if !force, try isInSync(root: root, assignments: normalized) {
            return .alreadyInSync
        }

        guard let systemDefault = root["SystemDefault"] as? NSDictionary,
              let displaysDict = root["Displays"] as? NSMutableDictionary,
              let spacesDict = root["Spaces"] as? NSMutableDictionary
        else {
            throw IndexPlistStoreError.invalidSchema("Missing SystemDefault, Displays, or Spaces")
        }

        try createOneTimeBackupIfNeeded(rawData: rawData)

        let now = Date()
        for (uuid, assignment) in normalized {
            let desktopPayload = try Self.makeDesktopDictionary(for: assignment, timestamp: now)
            try Self.setDesktop(desktopPayload, forKey: uuid, in: displaysDict, template: systemDefault)

            for spaceValue in spacesDict.allValues {
                guard let space = spaceValue as? NSMutableDictionary else { continue }
                let spaceDisplays: NSMutableDictionary
                if let existing = space["Displays"] as? NSMutableDictionary {
                    spaceDisplays = existing
                } else {
                    spaceDisplays = NSMutableDictionary()
                    space["Displays"] = spaceDisplays
                }

                let perSpaceDesktop = try Self.makeDesktopDictionary(for: assignment, timestamp: now)
                try Self.setDesktop(perSpaceDesktop, forKey: uuid, in: spaceDisplays, template: systemDefault)

                if spaceDisplays.count == 1, normalized.count == 1 {
                    let defaultDesktop = try Self.makeDesktopDictionary(for: assignment, timestamp: now)
                    try Self.setDesktop(defaultDesktop, forKey: "Default", in: space, template: systemDefault)
                }
            }
        }

        if root["AllSpacesAndDisplays"] is NSMutableDictionary {
            // Always demote global desktop override so per-display entries apply independently
            // and clamshell or disconnect transitions cannot leak one display's mask onto another.
            try Self.demoteAllSpacesToIdleOnly(in: root, template: systemDefault)
        }

        let outputData: Data
        do {
            outputData = try PropertyListSerialization.data(
                fromPropertyList: root,
                format: .binary,
                options: 0
            )
        } catch {
            throw IndexPlistStoreError.serializationFailed
        }

        try outputData.write(to: plistURL, options: .atomic)
        return .updated
    }

    func restoreBackup() throws {
        let fm = FileManager.default
        let sourceBackupURL: URL
        if Self.regularFileExists(at: backupURL, fileManager: fm) {
            sourceBackupURL = backupURL
        } else if Self.regularFileExists(at: legacyBackupURL, fileManager: fm) {
            sourceBackupURL = legacyBackupURL
        } else {
            throw IndexPlistStoreError.backupNotFound
        }

        let data: Data
        do {
            data = try Data(contentsOf: sourceBackupURL)
        } catch {
            throw IndexPlistStoreError.unreadablePlist(sourceBackupURL)
        }

        var format = PropertyListSerialization.PropertyListFormat.binary
        guard let plist = try? PropertyListSerialization.propertyList(
            from: data,
            options: [],
            format: &format
        ),
            plist is NSDictionary
        else {
            throw IndexPlistStoreError.unreadablePlist(sourceBackupURL)
        }

        try fm.createDirectory(
            at: plistURL.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        try data.write(to: plistURL, options: .atomic)

        // Remove backup only after restoring succeeds so a future apply captures fresh state.
        for candidate in [backupURL, legacyBackupURL] where fm.fileExists(atPath: candidate.path) {
            try? fm.removeItem(at: candidate)
        }
    }

    private func isInSync(
        root: NSDictionary,
        assignments: [String: DisplayWallpaperAssignment]
    ) throws -> Bool {
        let normalized = Self.normalizeAssignments(assignments)
        guard !normalized.isEmpty else { return true }

        guard let displaysDict = root["Displays"] as? NSDictionary,
              let spacesDict = root["Spaces"] as? NSDictionary
        else {
            throw IndexPlistStoreError.invalidSchema("Missing top-level Displays or Spaces dictionary")
        }

        for (uuid, targetAssignment) in normalized {
            var resolvedTargetCache: [URL: URL] = [:]

            let matchesTarget: (NSDictionary) -> Bool = { entry in
                guard let extracted = Self.extractDesktopState(from: entry) else {
                    return false
                }
                return Self.desktopStateMatches(
                    extracted,
                    target: targetAssignment,
                    resolvedTargetCache: &resolvedTargetCache
                )
            }

            guard let displayEntry = displaysDict[uuid] as? NSDictionary,
                  matchesTarget(displayEntry)
            else {
                return false
            }

            for spaceValue in spacesDict.allValues {
                guard let space = spaceValue as? NSDictionary else { continue }
                guard let spaceDisplays = space["Displays"] as? NSDictionary,
                      let spaceDisplayEntry = spaceDisplays[uuid] as? NSDictionary,
                      matchesTarget(spaceDisplayEntry)
                else {
                    return false
                }

                if spaceDisplays.count == 1,
                   normalized.count == 1,
                   let defaultEntry = space["Default"] as? NSDictionary,
                   !matchesTarget(defaultEntry)
                {
                    return false
                }
            }
        }

        if let allSpacesEntry = root["AllSpacesAndDisplays"] as? NSDictionary {
            if (allSpacesEntry["Type"] as? String) != "idle"
                || allSpacesEntry["Desktop"] != nil
                || allSpacesEntry["Linked"] != nil
            {
                return false
            }
        }

        return true
    }

    private func loadRootDictionary() throws -> (root: NSMutableDictionary, rawData: Data) {
        let data: Data
        do {
            data = try Data(contentsOf: plistURL)
        } catch let error as NSError
            where error.domain == NSCocoaErrorDomain && error.code == NSFileReadNoSuchFileError
        {
            throw IndexPlistStoreError.plistNotFound(plistURL)
        } catch {
            throw IndexPlistStoreError.unreadablePlist(plistURL)
        }

        var format = PropertyListSerialization.PropertyListFormat.binary
        guard let plist = try? PropertyListSerialization.propertyList(
            from: data,
            options: [.mutableContainers],
            format: &format
        ),
            let root = plist as? NSMutableDictionary
        else {
            throw IndexPlistStoreError.unreadablePlist(plistURL)
        }

        return (root, data)
    }

    private func createOneTimeBackupIfNeeded(rawData: Data) throws {
        guard !hasBackup else { return }
        let fm = FileManager.default
        do {
            try fm.createDirectory(
                at: backupURL.deletingLastPathComponent(),
                withIntermediateDirectories: true
            )
            try rawData.write(to: backupURL, options: .atomic)
        } catch {
            throw IndexPlistStoreError.backupFailed(backupURL, error.localizedDescription)
        }
    }

    private static func regularFileExists(at url: URL, fileManager: FileManager) -> Bool {
        var isDirectory: ObjCBool = false
        return fileManager.fileExists(atPath: url.path, isDirectory: &isDirectory) && !isDirectory.boolValue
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

    private static func normalizeAssignments(
        _ assignments: [String: DisplayWallpaperAssignment]
    ) -> [String: DisplayWallpaperAssignment] {
        var result: [String: DisplayWallpaperAssignment] = [:]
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

    private static func makeDesktopDictionary(
        for assignment: DisplayWallpaperAssignment,
        timestamp: Date
    ) throws -> NSMutableDictionary {
        switch assignment {
        case let .single(targetURL):
            let configData = try makeImageConfigData(for: targetURL)
            let choice: NSMutableDictionary = [
                "Configuration": configData,
                "Files": NSMutableArray(),
                "Provider": imageProviderID,
            ]
            let content: NSMutableDictionary = [
                "Choices": NSMutableArray(object: choice),
                "EncodedOptionValues": "$null",
                "Shuffle": "$null",
            ]
            return [
                "LastSet": timestamp,
                "LastUse": timestamp,
                "Content": content,
            ]

        case let .shuffle(urls, settings):
            let orderedURLs = settings.order == .random ? urls.shuffled() : urls
            let choices = NSMutableArray(capacity: orderedURLs.count)
            for url in orderedURLs {
                let configData = try makeImageConfigData(for: url)
                let choice: NSMutableDictionary = [
                    "Configuration": configData,
                    "Files": NSMutableArray(),
                    "Provider": imageProviderID,
                ]
                choices.add(choice)
            }

            let shuffleDict = NSMutableDictionary()
            shuffleDict["Type"] = settings.interval.nativeShuffleType
            if let (high, low) = settings.interval.attosecondComponents {
                shuffleDict["Duration"] = NSMutableArray(array: [
                    NSNumber(value: high),
                    NSNumber(value: low),
                ])
            }

            let content: NSMutableDictionary = [
                "Choices": choices,
                "EncodedOptionValues": "$null",
                "Shuffle": shuffleDict,
            ]
            return [
                "LastSet": timestamp,
                "LastUse": timestamp,
                "Content": content,
            ]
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

    static func extractDesktopState(from entry: NSDictionary) -> ExtractedDesktopState? {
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

        return ExtractedDesktopState(
            imageURLStrings: urlStrings,
            shuffleType: shuffleType,
            durationHigh: durationHigh,
            durationLow: durationLow
        )
    }

    private static func desktopStateMatches(
        _ extracted: ExtractedDesktopState,
        target: DisplayWallpaperAssignment,
        resolvedTargetCache: inout [URL: URL]
    ) -> Bool {
        switch target {
        case let .single(targetURL):
            guard extracted.shuffleType == nil,
                  extracted.durationHigh == nil,
                  extracted.durationLow == nil,
                  extracted.imageURLStrings.count == 1
            else {
                return false
            }
            return urlsMatch(
                extracted.imageURLStrings[0],
                targetURL: targetURL,
                resolvedTargetCache: &resolvedTargetCache
            )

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
                    if !urlsMatch(
                        extractedString,
                        targetURL: targetURL,
                        resolvedTargetCache: &resolvedTargetCache
                    ) {
                        return false
                    }
                }
                return true

            case .random:
                var remainingTargets = targetURLs
                for extractedString in extracted.imageURLStrings {
                    guard let matchIndex = remainingTargets.firstIndex(where: { targetURL in
                        urlsMatch(
                            extractedString,
                            targetURL: targetURL,
                            resolvedTargetCache: &resolvedTargetCache
                        )
                    }) else {
                        return false
                    }
                    remainingTargets.remove(at: matchIndex)
                }
                return remainingTargets.isEmpty
            }
        }
    }

    private static func urlsMatch(
        _ extractedURLString: String?,
        targetURL: URL,
        resolvedTargetCache: inout [URL: URL]
    ) -> Bool {
        guard let extractedURLString else { return false }
        if extractedURLString == targetURL.absoluteString {
            return true
        }
        guard let extractedURL = URL(string: extractedURLString) else {
            return false
        }
        if extractedURL.standardizedFileURL == targetURL.standardizedFileURL {
            return true
        }
        let resolvedTarget: URL
        if let cached = resolvedTargetCache[targetURL] {
            resolvedTarget = cached
        } else {
            resolvedTarget = targetURL.resolvingSymlinksInPath().standardizedFileURL
            resolvedTargetCache[targetURL] = resolvedTarget
        }
        return extractedURL.resolvingSymlinksInPath().standardizedFileURL == resolvedTarget
    }
}
