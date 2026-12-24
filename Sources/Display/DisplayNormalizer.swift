import CoreGraphics
import Foundation

struct DisplayGeometryKey: Hashable, Sendable {
    let uuid: String
    let pixelWidth: Int
    let pixelHeight: Int
    let backingScaleFactor: CGFloat

    init(
        uuid: String,
        pixelWidth: Int,
        pixelHeight: Int,
        backingScaleFactor: CGFloat
    ) {
        self.uuid = uuid
        self.pixelWidth = pixelWidth
        self.pixelHeight = pixelHeight
        self.backingScaleFactor = backingScaleFactor
    }

    init(display: DisplayProfile) {
        self.uuid = display.uuid
        self.pixelWidth = display.pixelWidth
        self.pixelHeight = display.pixelHeight
        self.backingScaleFactor = display.backingScaleFactor
    }
}

struct NormalizedDisplays: Equatable, Sendable {
    let uiDisplays: [DisplayProfile]
    let reconcilableDisplays: [DisplayProfile]
    let skippedCount: Int
}

struct DisplayNormalizer: Sendable {
    private(set) var cachedMenuBarHeights: [DisplayGeometryKey: Int] = [:]

    init(cachedMenuBarHeights: [DisplayGeometryKey: Int] = [:]) {
        self.cachedMenuBarHeights = cachedMenuBarHeights
    }

    mutating func clearCache() {
        cachedMenuBarHeights.removeAll()
    }

    mutating func normalize(
        _ rawDisplays: [DisplayProfile],
        isMenuBarAutoHidden: Bool,
        screensHaveSeparateSpaces: Bool = true
    ) -> NormalizedDisplays {
        var seenUUIDs: Set<String> = []
        let uniqueDisplays = rawDisplays.filter { seenUUIDs.insert($0.uuid).inserted }

        if isMenuBarAutoHidden {
            cachedMenuBarHeights.removeAll()
            return NormalizedDisplays(
                uiDisplays: uniqueDisplays,
                reconcilableDisplays: uniqueDisplays,
                skippedCount: 0
            )
        }

        var uiDisplays: [DisplayProfile] = []
        var reconcilableDisplays: [DisplayProfile] = []
        var skippedCount = 0

        for display in uniqueDisplays {
            let key = DisplayGeometryKey(display: display)

            if display.menuBarHeightPx > 0 {
                cachedMenuBarHeights[key] = display.menuBarHeightPx
                uiDisplays.append(display)
                reconcilableDisplays.append(display)
            } else if !screensHaveSeparateSpaces && !display.isPrimary {
                // Secondary displays intentionally have no menu bar when separate Spaces are disabled.
                cachedMenuBarHeights.removeValue(forKey: key)
                uiDisplays.append(display)
                reconcilableDisplays.append(display)
            } else if let cachedHeight = cachedMenuBarHeights[key] {
                let normalized = display.withMenuBarHeightPx(cachedHeight)
                uiDisplays.append(normalized)
                reconcilableDisplays.append(normalized)
            } else {
                uiDisplays.append(display)
                skippedCount += 1
            }
        }

        return NormalizedDisplays(
            uiDisplays: uiDisplays,
            reconcilableDisplays: reconcilableDisplays,
            skippedCount: skippedCount
        )
    }
}
