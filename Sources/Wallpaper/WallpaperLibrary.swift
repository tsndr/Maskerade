import Foundation

enum ShuffleInterval: String, Codable, CaseIterable, Equatable, Hashable, Sendable {
    case every5Minutes
    case every15Minutes
    case every30Minutes
    case everyHour
    case everyDay
    case onWake
    case onLogin

    init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        let rawValue = try container.decode(String.self)
        if let parsed = ShuffleInterval(rawValue: rawValue) {
            self = parsed
        } else {
            Log.wallpaper.warning("Unknown ShuffleInterval '\(rawValue, privacy: .public)', defaulting to every30Minutes")
            self = .every30Minutes
        }
    }

    var displayName: String {
        switch self {
        case .every5Minutes:
            return "Every 5 minutes"
        case .every15Minutes:
            return "Every 15 minutes"
        case .every30Minutes:
            return "Every 30 minutes"
        case .everyHour:
            return "Every hour"
        case .everyDay:
            return "Every day"
        case .onWake:
            return "When waking from sleep"
        case .onLogin:
            return "When logging in"
        }
    }

    var shortLabel: String {
        switch self {
        case .every5Minutes:
            return "5 min"
        case .every15Minutes:
            return "15 min"
        case .every30Minutes:
            return "30 min"
        case .everyHour:
            return "1 hour"
        case .everyDay:
            return "1 day"
        case .onWake:
            return "On wake"
        case .onLogin:
            return "On login"
        }
    }

    var durationSeconds: TimeInterval? {
        switch self {
        case .every5Minutes:
            return 5 * 60
        case .every15Minutes:
            return 15 * 60
        case .every30Minutes:
            return 30 * 60
        case .everyHour:
            return 60 * 60
        case .everyDay:
            return 24 * 60 * 60
        case .onWake, .onLogin:
            return nil
        }
    }

    /// 128-bit attoseconds representation matching Swift `Duration`'s Codable plist encoding.
    var attosecondComponents: (high: Int64, low: UInt64)? {
        guard let seconds = durationSeconds, seconds > 0 else { return nil }
        let attosecondsPerSecond: UInt64 = 1_000_000_000_000_000_000
        let product = UInt64(seconds).multipliedFullWidth(by: attosecondsPerSecond)
        return (high: Int64(bitPattern: product.high), low: product.low)
    }

    var nativeShuffleType: String {
        switch self {
        case .every5Minutes, .every15Minutes, .every30Minutes, .everyHour, .everyDay:
            return "afterDuration"
        case .onWake:
            return "onWake"
        case .onLogin:
            return "onLogin"
        }
    }
}

enum ShuffleOrder: String, Codable, CaseIterable, Equatable, Hashable, Sendable {
    case random
    case sequential

    init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        let rawValue = try container.decode(String.self)
        if let parsed = ShuffleOrder(rawValue: rawValue) {
            self = parsed
        } else {
            Log.wallpaper.warning("Unknown ShuffleOrder '\(rawValue, privacy: .public)', defaulting to random")
            self = .random
        }
    }

    var displayName: String {
        switch self {
        case .random:
            return "Random"
        case .sequential:
            return "In Order"
        }
    }
}

struct ShuffleSettings: Codable, Equatable, Hashable, Sendable {
    var interval: ShuffleInterval
    var order: ShuffleOrder

    init(
        interval: ShuffleInterval = .every30Minutes,
        order: ShuffleOrder = .random
    ) {
        self.interval = interval
        self.order = order
    }
}

struct WallpaperPlaylist: Codable, Equatable, Hashable, Sendable {
    static let defaultMaxPlaylistAssets = 200
    static let empty = WallpaperPlaylist(assetIDs: [], shuffle: ShuffleSettings())

    var assetIDs: [String]
    var shuffle: ShuffleSettings

    init(assetIDs: [String] = [], shuffle: ShuffleSettings = ShuffleSettings()) {
        self.assetIDs = Self.deduplicated(assetIDs)
        self.shuffle = shuffle
    }

    private enum CodingKeys: String, CodingKey {
        case assetIDs
        case shuffle
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let rawIDs = try container.decode([String].self, forKey: .assetIDs)
        self.assetIDs = Self.deduplicated(rawIDs)
        self.shuffle = try container.decodeIfPresent(ShuffleSettings.self, forKey: .shuffle) ?? ShuffleSettings()
    }

    var isEmpty: Bool {
        assetIDs.isEmpty
    }

    var isShuffling: Bool {
        assetIDs.count > 1
    }

    mutating func appendAssetIDs(_ newIDs: [String], maxCount: Int = WallpaperPlaylist.defaultMaxPlaylistAssets) {
        var seen = Set(assetIDs)
        for id in newIDs where !id.isEmpty && seen.insert(id).inserted {
            guard assetIDs.count < maxCount else { break }
            assetIDs.append(id)
        }
    }

    mutating func removeAssetID(_ id: String) {
        assetIDs.removeAll { $0 == id }
    }

    private static func deduplicated(
        _ ids: [String],
        maxCount: Int = WallpaperPlaylist.defaultMaxPlaylistAssets
    ) -> [String] {
        var seen: Set<String> = []
        var result: [String] = []
        result.reserveCapacity(min(ids.count, maxCount))
        for id in ids where !id.isEmpty && seen.insert(id).inserted {
            guard result.count < maxCount else { break }
            result.append(id)
        }
        return result
    }
}

enum WallpaperScope: Equatable, Hashable, Sendable {
    case allDisplays
    case display(uuid: String)
}

struct WallpaperLibrary: Codable, Equatable, Sendable {
    static let currentSchemaVersion = 2
    static let empty = WallpaperLibrary()

    var schemaVersion: Int
    var assets: [String: SourceWallpaper]
    var defaultPlaylist: WallpaperPlaylist
    var displayOverrides: [String: WallpaperPlaylist]

    init(
        schemaVersion: Int = WallpaperLibrary.currentSchemaVersion,
        assets: [String: SourceWallpaper] = [:],
        defaultPlaylist: WallpaperPlaylist = .empty,
        displayOverrides: [String: WallpaperPlaylist] = [:]
    ) {
        self.schemaVersion = schemaVersion
        self.assets = assets
        self.defaultPlaylist = defaultPlaylist
        self.displayOverrides = displayOverrides.filter { !$0.value.isEmpty }
    }

    private enum CodingKeys: String, CodingKey {
        case schemaVersion
        case assets
        case defaultPlaylist
        case displayOverrides
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.schemaVersion = try container.decode(Int.self, forKey: .schemaVersion)
        self.assets = try container.decode([String: SourceWallpaper].self, forKey: .assets)
        self.defaultPlaylist = try container.decode(WallpaperPlaylist.self, forKey: .defaultPlaylist)
        let rawOverrides = try container.decode([String: WallpaperPlaylist].self, forKey: .displayOverrides)
        self.displayOverrides = rawOverrides.filter { !$0.value.isEmpty }
    }

    var isEmpty: Bool {
        defaultPlaylist.isEmpty && displayOverrides.values.allSatisfy(\.isEmpty)
    }

    var allReferencedAssetIDs: Set<String> {
        var ids = Set(defaultPlaylist.assetIDs)
        for playlist in displayOverrides.values {
            ids.formUnion(playlist.assetIDs)
        }
        return ids
    }

    func hasOverride(for displayUUID: String) -> Bool {
        guard let override = displayOverrides[displayUUID] else { return false }
        return !override.isEmpty
    }

    func effectivePlaylist(for displayUUID: String) -> WallpaperPlaylist {
        if let override = displayOverrides[displayUUID], !override.isEmpty {
            return override
        }
        return defaultPlaylist
    }

    func effectiveAssets(for displayUUID: String) -> [SourceWallpaper] {
        resolveAssets(for: effectivePlaylist(for: displayUUID))
    }

    func playlist(for scope: WallpaperScope) -> WallpaperPlaylist {
        switch scope {
        case .allDisplays:
            return defaultPlaylist
        case let .display(uuid):
            return effectivePlaylist(for: uuid)
        }
    }

    func assets(for scope: WallpaperScope) -> [SourceWallpaper] {
        resolveAssets(for: playlist(for: scope))
    }

    func resolveAssets(for playlist: WallpaperPlaylist) -> [SourceWallpaper] {
        playlist.assetIDs.compactMap { assets[$0] }
    }

    mutating func registerAssets(_ newAssets: [SourceWallpaper]) {
        for asset in newAssets {
            assets[asset.sha256Prefix] = asset
        }
    }

    mutating func setPlaylist(_ playlist: WallpaperPlaylist, for scope: WallpaperScope) {
        switch scope {
        case .allDisplays:
            defaultPlaylist = playlist
        case let .display(uuid):
            if playlist.isEmpty {
                displayOverrides.removeValue(forKey: uuid)
            } else {
                displayOverrides[uuid] = playlist
            }
        }
        pruneUnreferencedAssets()
    }

    mutating func removeOverride(for displayUUID: String) {
        displayOverrides.removeValue(forKey: displayUUID)
        pruneUnreferencedAssets()
    }

    mutating func pruneUnreferencedAssets() {
        displayOverrides = displayOverrides.filter { !$0.value.isEmpty }

        let validIDs = Set(assets.keys)
        defaultPlaylist.assetIDs.removeAll { !validIDs.contains($0) }
        for uuid in Array(displayOverrides.keys) {
            displayOverrides[uuid]?.assetIDs.removeAll { !validIDs.contains($0) }
            if displayOverrides[uuid]?.isEmpty == true {
                displayOverrides.removeValue(forKey: uuid)
            }
        }

        let referenced = allReferencedAssetIDs
        assets = assets.filter { referenced.contains($0.key) }
    }
}

enum DisplayWallpaperAssignment: Equatable, Sendable {
    case single(URL)
    case shuffle(urls: [URL], settings: ShuffleSettings)

    var urls: [URL] {
        switch self {
        case let .single(url):
            return [url]
        case let .shuffle(urls, _):
            return urls
        }
    }

    var primaryURL: URL? {
        urls.first
    }

    var isShuffle: Bool {
        if case .shuffle = self {
            return true
        }
        return false
    }
}
