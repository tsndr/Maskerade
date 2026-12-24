import CoreGraphics
import Foundation

struct DisplayProfile: Identifiable, Hashable, Sendable {
    static let defaultCornerRadiusPoints: CGFloat = 16.3
    static let maxMenuBarHeightPoints: CGFloat = 120
    private static let posixLocale = Locale(identifier: "en_US_POSIX")

    let displayID: CGDirectDisplayID
    let uuid: String
    let localizedName: String
    let pixelWidth: Int
    let pixelHeight: Int
    let backingScaleFactor: CGFloat
    let menuBarHeightPx: Int
    let isBuiltIn: Bool
    let isPrimary: Bool

    init(
        displayID: CGDirectDisplayID,
        uuid: String,
        localizedName: String,
        pixelWidth: Int,
        pixelHeight: Int,
        backingScaleFactor: CGFloat,
        menuBarHeightPx: Int,
        isBuiltIn: Bool = false,
        isPrimary: Bool = false
    ) {
        self.displayID = displayID
        self.uuid = uuid
        self.localizedName = localizedName
        self.pixelWidth = pixelWidth
        self.pixelHeight = pixelHeight
        self.backingScaleFactor = backingScaleFactor
        self.menuBarHeightPx = max(0, menuBarHeightPx)
        self.isBuiltIn = isBuiltIn
        self.isPrimary = isPrimary
    }

    var id: String { uuid }

    func withMenuBarHeightPx(_ heightPx: Int) -> DisplayProfile {
        DisplayProfile(
            displayID: displayID,
            uuid: uuid,
            localizedName: localizedName,
            pixelWidth: pixelWidth,
            pixelHeight: pixelHeight,
            backingScaleFactor: backingScaleFactor,
            menuBarHeightPx: max(0, heightPx),
            isBuiltIn: isBuiltIn,
            isPrimary: isPrimary
        )
    }

    var resolutionSummary: String {
        "\(pixelWidth)×\(pixelHeight)"
    }

    var geometrySummary: String {
        if menuBarHeightPx > 0 {
            return "\(resolutionSummary) · \(menuBarHeightPx) px bar"
        }
        return "\(resolutionSummary) · no bar"
    }

    func geometryKey(cornerRadiusPoints: CGFloat = defaultCornerRadiusPoints) -> String {
        let scaleStr = Self.formatDecimal(backingScaleFactor)
        let radiusStr = Self.formatDecimal(cornerRadiusPoints)
        return "\(pixelWidth)x\(pixelHeight)_s\(scaleStr)_b\(menuBarHeightPx)_r\(radiusStr)"
    }

    static func computeMenuBarHeightPx(
        frame: CGRect,
        visibleFrame: CGRect,
        safeAreaTop: CGFloat,
        backingScaleFactor: CGFloat,
        mainScreenHeight: CGFloat,
        menuBarWindowBounds: [CGRect]
    ) -> Int {
        guard backingScaleFactor.isFinite, backingScaleFactor > 0 else {
            return 0
        }

        let matchingMenuBarHeight: CGFloat
        if mainScreenHeight.isFinite,
           frame.origin.x.isFinite,
           frame.origin.y.isFinite,
           frame.size.width.isFinite,
           frame.size.height.isFinite
        {
            // Quartz global window coordinates have their origin at the top-left of the primary screen.
            let screenTop = mainScreenHeight - frame.origin.y - frame.size.height
            let tolerance: CGFloat = 1.0

            matchingMenuBarHeight = menuBarWindowBounds
                .filter { bounds in
                    bounds.origin.x.isFinite
                        && bounds.origin.y.isFinite
                        && bounds.size.width.isFinite
                        && bounds.size.height.isFinite
                        && bounds.size.height > 0
                        && bounds.size.height <= Self.maxMenuBarHeightPoints
                        && abs(bounds.origin.x - frame.origin.x) <= tolerance
                        && abs(bounds.origin.y - screenTop) <= tolerance
                        && abs(bounds.size.width - frame.size.width) <= tolerance
                }
                .map(\.size.height)
                .max() ?? 0
        } else {
            matchingMenuBarHeight = 0
        }

        let validSafeAreaTop = safeAreaTop.isFinite ? max(0, safeAreaTop) : 0
        let rawVisibleInset = frame.maxY - visibleFrame.maxY
        let visibleFrameTopInset = rawVisibleInset.isFinite ? max(0, rawVisibleInset) : 0
        let barPoints = max(validSafeAreaTop, visibleFrameTopInset, matchingMenuBarHeight)
        guard barPoints.isFinite, barPoints > 0 else {
            return 0
        }

        let scaled = barPoints * backingScaleFactor
        guard scaled.isFinite, scaled > 0 else {
            return 0
        }

        return Int(ceil(max(0, scaled - 1e-6)))
    }

    private static func formatDecimal(_ value: CGFloat) -> String {
        guard value.isFinite else { return "0" }
        let rounded = (Double(value) * 100).rounded() / 100
        guard rounded.isFinite else { return "0" }
        let normalized = rounded == 0 ? 0 : rounded
        if normalized.truncatingRemainder(dividingBy: 1) == 0,
           normalized >= Double(Int.min),
           normalized <= Double(Int.max)
        {
            return String(Int(normalized))
        }
        return String(format: "%g", locale: posixLocale, normalized)
    }
}
