import Foundation

enum IndexPlistApplyOutcome: Equatable, Sendable {
    case alreadyInSync
    case updated
}

enum IndexPlistStoreError: LocalizedError, Sendable {
    case plistNotFound(URL)
    case unreadablePlist(URL)
    case invalidSchema(String)
    case serializationFailed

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
        }
    }
}

struct IndexPlistStore: Sendable {
    static let imageProviderID = "com.apple.wallpaper.choice.image"

    let plistURL: URL

    init(plistURL: URL? = nil) {
        if let plistURL {
            self.plistURL = plistURL
        } else {
            let appSupport = FileManager.default.urls(
                for: .applicationSupportDirectory,
                in: .userDomainMask
            ).first ?? URL(fileURLWithPath: NSHomeDirectory())
                .appendingPathComponent("Library/Application Support", isDirectory: true)
            self.plistURL = appSupport
                .appendingPathComponent("com.apple.wallpaper/Store/Index.plist", isDirectory: false)
        }
    }

    func isInSync(assignments: [String: URL]) throws -> Bool {
        guard !assignments.isEmpty else { return true }
        let root = try loadRootDictionary()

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
                guard let space = spaceValue as? NSDictionary,
                      let spaceDisplays = space["Displays"] as? NSDictionary,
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

        return true
    }

    func apply(assignments: [String: URL], force: Bool = false) throws -> IndexPlistApplyOutcome {
        guard !assignments.isEmpty else { return .alreadyInSync }

        if !force, try isInSync(assignments: assignments) {
            return .alreadyInSync
        }

        let root = try loadRootDictionary()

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

                // Match set.sh when a Space only contains this single display, while never bleeding
                // into SystemDefault so newly connected displays don't inherit another screen's mask.
                if spaceDisplays.count == 1, assignments.count == 1 {
                    let defaultDesktop = try Self.makeDesktopDictionary(for: targetURL, timestamp: now)
                    try Self.setDesktop(defaultDesktop, forKey: "Default", in: space, template: systemDefault)
                }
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
        let backupURL = plistURL
            .deletingLastPathComponent()
            .appendingPathComponent("Index.plist.maskerade.bak", isDirectory: false)
        guard !FileManager.default.fileExists(atPath: backupURL.path) else { return }
        try? FileManager.default.copyItem(at: plistURL, to: backupURL)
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

        // macOS WallpaperAgent ignores and strips "Desktop" unless "Type" is "individual".
        // Convert "linked" entries to "individual" while preserving the linked Idle/lock-screen payload.
        if entry["Idle"] == nil {
            if let linked = entry["Linked"] as? NSDictionary {
                entry["Idle"] = try deepMutableCopy(of: linked)
            } else if let templateIdle = template["Idle"] as? NSDictionary {
                entry["Idle"] = try deepMutableCopy(of: templateIdle)
            } else if let templateLinked = template["Linked"] as? NSDictionary {
                entry["Idle"] = try deepMutableCopy(of: templateLinked)
            }
        }
        entry.removeObject(forKey: "Linked")
        entry["Type"] = "individual"
        entry["Desktop"] = desktop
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
