import CoreGraphics

enum MenuBarWindowPositioner {
    static let defaultScreenMargin: CGFloat = 8
    static let defaultMenuBarGap: CGFloat = 6

    static func centeredOriginX(
        iconFrame: CGRect,
        windowWidth: CGFloat,
        screenFrame: CGRect,
        margin: CGFloat = defaultScreenMargin
    ) -> CGFloat {
        let idealX = iconFrame.midX - windowWidth / 2
        let minX = screenFrame.minX + margin
        let maxX = screenFrame.maxX - windowWidth - margin

        if minX > maxX {
            return (screenFrame.minX + (screenFrame.width - windowWidth) / 2).rounded()
        }

        return min(max(idealX, minX), maxX).rounded()
    }

    static func clampedOriginY(
        currentY: CGFloat,
        visibleFrame: CGRect,
        margin: CGFloat = defaultScreenMargin
    ) -> CGFloat {
        let minY = (visibleFrame.minY + margin).rounded()
        return currentY < minY ? minY : currentY
    }

    static func anchoredFrame(
        iconFrame: CGRect,
        windowSize: CGSize,
        visibleFrame: CGRect,
        margin: CGFloat = defaultScreenMargin,
        menuBarGap: CGFloat = defaultMenuBarGap
    ) -> CGRect {
        let width = windowSize.width.rounded()
        let height = windowSize.height.rounded()
        let originX = centeredOriginX(
            iconFrame: iconFrame,
            windowWidth: width,
            screenFrame: visibleFrame,
            margin: margin
        )
        let idealTopY = min(iconFrame.minY, visibleFrame.maxY) - menuBarGap
        let idealOriginY = (idealTopY - height).rounded()
        let originY = clampedOriginY(
            currentY: idealOriginY,
            visibleFrame: visibleFrame,
            margin: margin
        )
        return CGRect(
            origin: CGPoint(x: originX, y: originY),
            size: CGSize(width: width, height: height)
        )
    }

    static func fallbackFrame(
        windowSize: CGSize,
        visibleFrame: CGRect,
        margin: CGFloat = defaultScreenMargin,
        menuBarGap: CGFloat = defaultMenuBarGap
    ) -> CGRect {
        let width = windowSize.width.rounded()
        let height = windowSize.height.rounded()
        let maxX = visibleFrame.maxX - width - margin
        let minX = visibleFrame.minX + margin
        let originX: CGFloat
        if minX > maxX {
            originX = (visibleFrame.minX + (visibleFrame.width - width) / 2).rounded()
        } else {
            originX = maxX.rounded()
        }
        let idealOriginY = (visibleFrame.maxY - menuBarGap - height).rounded()
        let originY = clampedOriginY(
            currentY: idealOriginY,
            visibleFrame: visibleFrame,
            margin: margin
        )
        return CGRect(
            origin: CGPoint(x: originX, y: originY),
            size: CGSize(width: width, height: height)
        )
    }
}
