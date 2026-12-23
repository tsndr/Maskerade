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
        return fm.fileExists(atPath: backupURL.path) || fm.fileExists(atPath: legacyBackupURL.path)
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

    func isInSync(assignments: [String: URL]) throws -> Bool {
        guard !assignments.isEmpty else { return true }
        let root = try loadRootDictionary()
        return try isInSync(root: root, assignments: assignments)
    }

    func apply(assignments: [String: URL], force: Bool = false) throws -> IndexPlistApplyOutcome {
        guard !assignments.isEmpty else { return .alreadyInSync }

        let root = try loadRootDictionary()

        if !force, try isInSync(root: root, assignments: assignments) {
            return .alreadyInSync
        }

        guard let systemDefault = root["SystemDefault"] as? NSDictionary,
              let displaysDict = root["Displays"] as? NSMutableDictionary,
              let spacesDict = root["Spaces"] as? NSMutableDictionary
        else {
            throw IndexPlistStoreError.invalidSchema("Missing SystemDefault, Displays, or Spaces")
        }

        createOneTimeBackupIfNeeded()

        let now = Date()
        for (uuid, targetURL) in assignments {
            let desktopPayload = try Self.makeDesktopDictionary(for: targetURL, timestamp: now)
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

                let perSpaceDesktop = try Self.makeDesktopDictionary(for: targetURL, timestamp: now)
                try Self.setDesktop(perSpaceDesktop, forKey: uuid, in: spaceDisplays, template: systemDefault)

                if spaceDisplays.count == 1, assignments.count == 1 {
                    let defaultDesktop = try Self.makeDesktopDictionary(for: targetURL, timestamp: now)
                    try Self.setDesktop(defaultDesktop, forKey: "Default", in: space, template: systemDefault)
                }
            }
        }

        if root["AllSpacesAndDisplays"] is NSMutableDictionary {
            if assignments.count == 1, let targetURL = assignments.values.first {
                let allSpacesDesktop = try Self.makeDesktopDictionary(for: targetURL, timestamp: now)
                try Self.setDesktop(
                    allSpacesDesktop,
                    forKey: "AllSpacesAndDisplays",
                    in: root,
                    template: systemDefault
                )
            } else if assignments.count > 1 {
                // Demote global desktop override so per-display entries take effect immediately.
                try Self.demoteAllSpacesToIdleOnly(in: root, template: systemDefault)
            }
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
        if fm.fileExists(atPath: backupURL.path) {
            sourceBackupURL = backupURL
        } else if fm.fileExists(atPath: legacyBackupURL.path) {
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

    private func isInSync(root: NSDictionary, assignments: [String: URL]) throws -> Bool {
        guard let displaysDict = root["Displays"] as? NSDictionary,
              let spacesDict = root["Spaces"] as? NSDictionary
        else {
            throw IndexPlistStoreError.invalidSchema("Missing top-level Displays or Spaces dictionary")
        }

        for (uuid, targetURL) in assignments {
            guard let displayEntry = displaysDict[uuid] as? NSDictionary,
                  Self.urlsMatch(Self.extractImageURLString(from: displayEntry), targetURL: targetURL)
            else {
                return false
            }

            for spaceValue in spacesDict.allValues {
                guard let space = spaceValue as? NSDictionary else { continue }
                guard let spaceDisplays = space["Displays"] as? NSDictionary,
                      let spaceDisplayEntry = spaceDisplays[uuid] as? NSDictionary,
                      Self.urlsMatch(Self.extractImageURLString(from: spaceDisplayEntry), targetURL: targetURL)
                else {
                    return false
                }

                if spaceDisplays.count == 1,
                   assignments.count == 1,
                   let defaultEntry = space["Default"] as? NSDictionary,
                   !Self.urlsMatch(Self.extractImageURLString(from: defaultEntry), targetURL: targetURL)
                {
                    return false
                }
            }
        }

        if let allSpacesEntry = root["AllSpacesAndDisplays"] as? NSDictionary {
            if assignments.count == 1, let targetURL = assignments.values.first {
                if !Self.urlsMatch(Self.extractImageURLString(from: allSpacesEntry), targetURL: targetURL) {
                    return false
                }
            } else if assignments.count > 1 {
                if (allSpacesEntry["Type"] as? String) != "idle"
                    || allSpacesEntry["Desktop"] != nil
                    || allSpacesEntry["Linked"] != nil
                {
                    return false
                }
            }
        }

        return true
    }

    private func loadRootDictionary() throws -> NSMutableDictionary {
        guard FileManager.default.fileExists(atPath: plistURL.path) else {
            throw IndexPlistStoreError.plistNotFound(plistURL)
        }

        let data: Data
        do {
            data = try Data(contentsOf: plistURL)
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

        return root
    }

    private func createOneTimeBackupIfNeeded() {
        guard !hasBackup else { return }
        let fm = FileManager.default
        try? fm.createDirectory(
            at: backupURL.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        try? fm.copyItem(at: plistURL, to: backupURL)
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

    private static func makeDesktopDictionary(
        for targetURL: URL,
        timestamp: Date
    ) throws -> NSMutableDictionary {
        let configPayload: [String: Any] = [
            "type": "imageFile",
            "url": [
                "relative": targetURL.absoluteString,
            ],
        ]

        let configData = try PropertyListSerialization.data(
            fromPropertyList: configPayload,
            format: .binary,
            options: 0
        )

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
    }

    static func extractImageURLString(from entry: NSDictionary) -> String? {
        if let type = entry["Type"] as? String, type != "individual" {
            return nil
        }

        guard let desktop = entry["Desktop"] as? NSDictionary,
              let content = desktop["Content"] as? NSDictionary,
              let choices = content["Choices"] as? [NSDictionary],
              let firstChoice = choices.first,
              let provider = firstChoice["Provider"] as? String,
              provider == imageProviderID,
              let configData = firstChoice["Configuration"] as? Data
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

        return relative
    }

    private static func urlsMatch(_ extractedURLString: String?, targetURL: URL) -> Bool {
        guard let extractedURLString else { return false }
        if extractedURLString == targetURL.absoluteString {
            return true
        }
        guard let extractedURL = URL(string: extractedURLString) else {
            return false
        }
        return extractedURL.resolvingSymlinksInPath().standardizedFileURL
            == targetURL.resolvingSymlinksInPath().standardizedFileURL
    }
}
