import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers

struct RenderResult: Sendable {
    let outputURL: URL
    let pixelWidth: Int
    let pixelHeight: Int
    let wasUpscaled: Bool
}

enum WallpaperRendererError: LocalizedError, Sendable {
    case unreadableSource(URL)
    case missingImageDimensions(URL)
    case thumbnailCreationFailed(URL)
    case bitmapContextCreationFailed
    case imageExtractionFailed
    case destinationCreationFailed(URL)
    case destinationFinalizationFailed(URL)

    var errorDescription: String? {
        switch self {
        case let .unreadableSource(url):
            return "Cannot read source image at \(url.lastPathComponent)."
        case let .missingImageDimensions(url):
            return "Source image \(url.lastPathComponent) has invalid dimensions."
        case let .thumbnailCreationFailed(url):
            return "Failed to decode source image \(url.lastPathComponent)."
        case .bitmapContextCreationFailed:
            return "Failed to create bitmap context for rendering."
        case .imageExtractionFailed:
            return "Failed to extract rendered wallpaper image."
        case let .destinationCreationFailed(url):
            return "Failed to create output file at \(url.lastPathComponent)."
        case let .destinationFinalizationFailed(url):
            return "Failed to write rendered wallpaper to \(url.lastPathComponent)."
        }
    }
}

struct WallpaperRenderer: Sendable {
    let cornerRadiusPoints: CGFloat
    let compressionQuality: Double

    init(
        cornerRadiusPoints: CGFloat = DisplayProfile.defaultCornerRadiusPoints,
        compressionQuality: Double = 0.95
    ) {
        self.cornerRadiusPoints = cornerRadiusPoints
        self.compressionQuality = compressionQuality
    }

    static func preferredOutputFormat(for sourceURL: URL) -> (uti: CFString, fileExtension: String) {
        let supportedTypes = Set((CGImageDestinationCopyTypeIdentifiers() as? [String]) ?? [])

        if let source = CGImageSourceCreateWithURL(sourceURL as CFURL, nil),
           let sourceType = CGImageSourceGetType(source) as String?,
           supportedTypes.contains(sourceType)
        {
            let ext = UTType(sourceType)?.preferredFilenameExtension
                ?? sourceURL.pathExtension.lowercased()
            let cleanExt = ext.isEmpty ? "png" : ext
            return (sourceType as CFString, cleanExt)
        }

        return (UTType.png.identifier as CFString, "png")
    }

    func render(
        sourceURL: URL,
        for display: DisplayProfile,
        to destinationURL: URL
    ) throws -> RenderResult {
        guard let source = CGImageSourceCreateWithURL(sourceURL as CFURL, nil),
              let props = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any]
        else {
            throw WallpaperRendererError.unreadableSource(sourceURL)
        }

        guard var sourceWidth = (props[kCGImagePropertyPixelWidth] as? NSNumber)?.intValue,
              var sourceHeight = (props[kCGImagePropertyPixelHeight] as? NSNumber)?.intValue,
              sourceWidth > 0,
              sourceHeight > 0
        else {
            throw WallpaperRendererError.missingImageDimensions(sourceURL)
        }

        let orientation = (props[kCGImagePropertyOrientation] as? NSNumber)?.intValue ?? 1
        if orientation > 4 {
            swap(&sourceWidth, &sourceHeight)
        }

        let width = max(1, display.pixelWidth)
        let height = max(1, display.pixelHeight)
        let menuBarPx = max(0, min(display.menuBarHeightPx, height - 1))
        let contentHeight = height - menuBarPx
        let radiusPx = cornerRadiusPoints * display.backingScaleFactor

        let scale = max(
            Double(width) / Double(sourceWidth),
            Double(contentHeight) / Double(sourceHeight)
        )
        let drawWidth = max(1, Int((Double(sourceWidth) * scale).rounded()))
        let drawHeight = max(1, Int((Double(sourceHeight) * scale).rounded()))
        let wasUpscaled = scale > 1.0

        let thumbnailOptions: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: max(drawWidth, drawHeight),
        ]

        guard let image = CGImageSourceCreateThumbnailAtIndex(source, 0, thumbnailOptions as CFDictionary) else {
            throw WallpaperRendererError.thumbnailCreationFailed(sourceURL)
        }

        let sRGB = CGColorSpace(name: CGColorSpace.sRGB)!
        let colorSpace: CGColorSpace
        if let imageSpace = image.colorSpace, imageSpace.model == .rgb {
            colorSpace = imageSpace
        } else {
            colorSpace = sRGB
        }

        guard let ctx = CGContext(
            data: nil,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
        ) else {
            throw WallpaperRendererError.bitmapContextCreationFailed
        }

        let blackColor = CGColor(colorSpace: colorSpace, components: [0, 0, 0, 1])
            ?? CGColor(red: 0, green: 0, blue: 0, alpha: 1)

        // Ensure full canvas (including the top menu bar strip) is pure black.
        ctx.setFillColor(blackColor)
        ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))

        // Draw aspect-filled source image clipped to the region below the menu bar.
        ctx.saveGState()
        ctx.interpolationQuality = .high
        ctx.clip(to: CGRect(x: 0, y: 0, width: width, height: contentHeight))
        let drawX = (Double(width - drawWidth) / 2.0).rounded()
        let drawY = (Double(contentHeight - drawHeight) / 2.0).rounded()
        ctx.draw(
            image,
            in: CGRect(
                x: drawX,
                y: drawY,
                width: Double(drawWidth),
                height: Double(drawHeight)
            )
        )
        ctx.restoreGState()

        // Fill Apple's continuous corner cutouts outside the curve at all four corners.
        ctx.setFillColor(blackColor)
        let corners: [(CGFloat, CGFloat, CGFloat, CGFloat)] = [
            (0, 0, 1, 1),
            (CGFloat(width), 0, -1, 1),
            (0, CGFloat(contentHeight), 1, -1),
            (CGFloat(width), CGFloat(contentHeight), -1, -1),
        ]

        for (x, y, sx, sy) in corners {
            ctx.saveGState()
            ctx.translateBy(x: x, y: y)
            ctx.scaleBy(x: sx * radiusPx, y: sy * radiusPx)
            ctx.move(to: CGPoint(x: 0, y: 0))
            ctx.addLine(to: CGPoint(x: 1.528665, y: 0))
            ctx.addCurve(
                to: CGPoint(x: 0.63149379, y: 0.07491139),
                control1: CGPoint(x: 1.08849296, y: 0),
                control2: CGPoint(x: 0.86840694, y: 0)
            )
            ctx.addCurve(
                to: CGPoint(x: 0.07491139, y: 0.63149379),
                control1: CGPoint(x: 0.37282383, y: 0.16905956),
                control2: CGPoint(x: 0.16905956, y: 0.37282383)
            )
            ctx.addCurve(
                to: CGPoint(x: 0, y: 1.528665),
                control1: CGPoint(x: 0, y: 0.86840694),
                control2: CGPoint(x: 0, y: 1.08849296)
            )
            ctx.closePath()
            ctx.fillPath()
            ctx.restoreGState()
        }

        guard let outputImage = ctx.makeImage() else {
            throw WallpaperRendererError.imageExtractionFailed
        }

        let (outputUTI, _) = Self.preferredOutputFormat(for: sourceURL)
        let parentDir = destinationURL.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: parentDir, withIntermediateDirectories: true)

        let tempURL = parentDir.appendingPathComponent(
            ".\(destinationURL.lastPathComponent).\(UUID().uuidString).tmp"
        )
        defer {
            try? FileManager.default.removeItem(at: tempURL)
        }

        guard let destination = CGImageDestinationCreateWithURL(tempURL as CFURL, outputUTI, 1, nil) else {
            throw WallpaperRendererError.destinationCreationFailed(destinationURL)
        }

        let destinationProperties: [CFString: Any] = [
            kCGImageDestinationLossyCompressionQuality: compressionQuality,
        ]
        CGImageDestinationAddImage(destination, outputImage, destinationProperties as CFDictionary)

        guard CGImageDestinationFinalize(destination) else {
            throw WallpaperRendererError.destinationFinalizationFailed(destinationURL)
        }

        if FileManager.default.fileExists(atPath: destinationURL.path) {
            _ = try FileManager.default.replaceItemAt(destinationURL, withItemAt: tempURL)
        } else {
            try FileManager.default.moveItem(at: tempURL, to: destinationURL)
        }

        return RenderResult(
            outputURL: destinationURL,
            pixelWidth: width,
            pixelHeight: height,
            wasUpscaled: wasUpscaled
        )
    }
}
