import CoreGraphics
import Foundation

struct DisplayProfile: Identifiable, Hashable, Sendable {
    static let defaultCornerRadiusPoints: CGFloat = 16.3

    let displayID: CGDirectDisplayID
    let uuid: String
    let localizedName: String
    let pixelWidth: Int
    let pixelHeight: Int
    let backingScaleFactor: CGFloat
    let menuBarHeightPx: Int

    var id: String { uuid }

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
        // Quartz global window coordinates have their origin at the top-left of the primary screen.
        let screenTop = mainScreenHeight - frame.origin.y - frame.size.height
        let tolerance: CGFloat = 1.0

        let matchingMenuBarHeight = menuBarWindowBounds
            .filter { bounds in
                abs(bounds.origin.x - frame.origin.x) <= tolerance
                    && abs(bounds.origin.y - screenTop) <= tolerance
                    && abs(bounds.size.width - frame.size.width) <= tolerance
            }
            .map(\.size.height)
            .max() ?? 0

        let visibleFrameTopInset = max(0, frame.maxY - visibleFrame.maxY)
        let barPoints = max(safeAreaTop, visibleFrameTopInset, matchingMenuBarHeight)
        return Int(ceil(barPoints * backingScaleFactor))
    }

    private static func formatDecimal(_ value: CGFloat) -> String {
        let rounded = (Double(value) * 100).rounded() / 100
        if rounded.truncatingRemainder(dividingBy: 1) == 0 {
            return String(Int(rounded))
        }
        return String(format: "%g", rounded)
    }
}
