import CoreGraphics
import Darwin
import Foundation
import ImageIO
import UniformTypeIdentifiers

protocol WallpaperRendering: Sendable {
    var cornerRadiusPoints: CGFloat { get }
    func render(sourceURL: URL, for display: DisplayProfile, to destinationURL: URL) throws -> RenderResult
}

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

struct WallpaperRenderer: WallpaperRendering {
    private static let cornerCurveExtent: CGFloat = 1.528665
    private static let maxDecodePixelCap: Int = 12288
    private static let allowedOutputTypes: Set<String> = [
        UTType.heic.identifier,
        UTType.jpeg.identifier,
        UTType.png.identifier,
    ]
    private static let supportedOutputTypes: Set<String> = Set(
        (CGImageDestinationCopyTypeIdentifiers() as? [String]) ?? []
    ).intersection(allowedOutputTypes)

    let cornerRadiusPoints: CGFloat
    let compressionQuality: Double

    init(
        cornerRadiusPoints: CGFloat = DisplayProfile.defaultCornerRadiusPoints,
        compressionQuality: Double = 0.95
    ) {
        self.cornerRadiusPoints = cornerRadiusPoints
        self.compressionQuality = compressionQuality
    }

    static func preferredOutputFormat(
        for imageSource: CGImageSource,
        fallbackExtension: String = ""
    ) -> (uti: CFString, fileExtension: String) {
        if let sourceType = CGImageSourceGetType(imageSource) as String?,
           supportedOutputTypes.contains(sourceType)
        {
            let ext = UTType(sourceType)?.preferredFilenameExtension
                ?? fallbackExtension.lowercased()
            let cleanExt = ext.isEmpty ? "png" : ext
            return (sourceType as CFString, cleanExt)
        }

        return (UTType.png.identifier as CFString, "png")
    }

    static func preferredOutputFormat(for sourceURL: URL) -> (uti: CFString, fileExtension: String) {
        guard let source = CGImageSourceCreateWithURL(sourceURL as CFURL, nil) else {
            return (UTType.png.identifier as CFString, "png")
        }
        return preferredOutputFormat(for: source, fallbackExtension: sourceURL.pathExtension)
    }

    static func inspectDecodableOutputFormat(at url: URL) -> (uti: CFString, fileExtension: String)? {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
              let props = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = (props[kCGImagePropertyPixelWidth] as? NSNumber)?.intValue,
              let height = (props[kCGImagePropertyPixelHeight] as? NSNumber)?.intValue,
              width > 0,
              height > 0
        else {
            return nil
        }

        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: 64,
            kCGImageSourceShouldCache: false,
        ]
        guard CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) != nil else {
            return nil
        }

        return preferredOutputFormat(for: source, fallbackExtension: url.pathExtension)
    }

    static func canDecodeImage(at url: URL) -> Bool {
        inspectDecodableOutputFormat(at: url) != nil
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
        if (5...8).contains(orientation) {
            swap(&sourceWidth, &sourceHeight)
        }

        let width = max(1, display.pixelWidth)
        let height = max(1, display.pixelHeight)
        let menuBarPx = max(0, min(display.menuBarHeightPx, height - 1))
        let contentHeight = height - menuBarPx
        let maxRadiusPx = min(CGFloat(width), CGFloat(contentHeight)) / (2.0 * Self.cornerCurveExtent)
        let radiusPx = max(0, min(cornerRadiusPoints * display.backingScaleFactor, maxRadiusPx))

        let sourceScale = max(
            Double(width) / Double(sourceWidth),
            Double(contentHeight) / Double(sourceHeight)
        )
        let wasUpscaled = sourceScale > 1.0
        let estimatedDrawWidth = max(1, Int(ceil(Double(sourceWidth) * sourceScale)))
        let estimatedDrawHeight = max(1, Int(ceil(Double(sourceHeight) * sourceScale)))
        let maxPixelSize = max(
            max(width, contentHeight),
            min(max(estimatedDrawWidth, estimatedDrawHeight), Self.maxDecodePixelCap)
        )

        let thumbnailOptions: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: maxPixelSize,
            kCGImageSourceShouldCache: false,
        ]

        guard let image = CGImageSourceCreateThumbnailAtIndex(source, 0, thumbnailOptions as CFDictionary) else {
            throw WallpaperRendererError.thumbnailCreationFailed(sourceURL)
        }

        let imageWidth = max(1, image.width)
        let imageHeight = max(1, image.height)
        let drawScale = max(
            Double(width) / Double(imageWidth),
            Double(contentHeight) / Double(imageHeight)
        )
        let drawWidth = max(width, Int(ceil(Double(imageWidth) * drawScale)))
        let drawHeight = max(contentHeight, Int(ceil(Double(imageHeight) * drawScale)))

        guard let (ctx, colorSpace) = Self.makeBitmapContext(
            width: width,
            height: height,
            preferredSpace: image.colorSpace
        ) else {
            throw WallpaperRendererError.bitmapContextCreationFailed
        }

        let blackColor = CGColor(colorSpace: colorSpace, components: [0, 0, 0, 1])
            ?? CGColor(red: 0, green: 0, blue: 0, alpha: 1)

        ctx.setFillColor(blackColor)
        ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))

        ctx.saveGState()
        ctx.interpolationQuality = .high
        ctx.clip(to: CGRect(x: 0, y: 0, width: width, height: contentHeight))
        let drawX = floor(Double(width - drawWidth) / 2.0)
        let drawY = floor(Double(contentHeight - drawHeight) / 2.0)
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

        if radiusPx > 0 {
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
                ctx.addLine(to: CGPoint(x: Self.cornerCurveExtent, y: 0))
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
                    to: CGPoint(x: 0, y: Self.cornerCurveExtent),
                    control1: CGPoint(x: 0, y: 0.86840694),
                    control2: CGPoint(x: 0, y: 1.08849296)
                )
                ctx.closePath()
                ctx.fillPath()
                ctx.restoreGState()
            }
        }

        guard let outputImage = ctx.makeImage() else {
            throw WallpaperRendererError.imageExtractionFailed
        }

        let (outputUTI, _) = Self.preferredOutputFormat(
            for: source,
            fallbackExtension: sourceURL.pathExtension
        )
        let parentDir = destinationURL.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: parentDir, withIntermediateDirectories: true)

        let tempURL = parentDir.appendingPathComponent(
            ".\(destinationURL.lastPathComponent).\(UUID().uuidString).tmp"
        )
        var movedTemp = false
        defer {
            if !movedTemp {
                try? FileManager.default.removeItem(at: tempURL)
            }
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

        try Self.atomicMove(from: tempURL, to: destinationURL)
        movedTemp = true

        return RenderResult(
            outputURL: destinationURL,
            pixelWidth: width,
            pixelHeight: height,
            wasUpscaled: wasUpscaled
        )
    }

    private static func makeBitmapContext(
        width: Int,
        height: Int,
        preferredSpace: CGColorSpace?
    ) -> (CGContext, CGColorSpace)? {
        for candidate in candidateColorSpaces(for: preferredSpace) {
            if let ctx = CGContext(
                data: nil,
                width: width,
                height: height,
                bitsPerComponent: 8,
                bytesPerRow: 0,
                space: candidate,
                bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
            ) {
                return (ctx, candidate)
            }
        }
        return nil
    }

    private static func candidateColorSpaces(for imageSpace: CGColorSpace?) -> [CGColorSpace] {
        var candidates: [CGColorSpace] = []
        if let imageSpace {
            let isExtended = CGColorSpaceUsesExtendedRange(imageSpace)
            let isHDRTransfer = CGColorSpaceUsesITUR_2100TF(imageSpace)
            if imageSpace.model == .rgb,
               imageSpace.supportsOutput,
               !isExtended,
               !isHDRTransfer
            {
                candidates.append(imageSpace)
            }
            if (imageSpace.isWideGamutRGB || isExtended || isHDRTransfer),
               let displayP3 = CGColorSpace(name: CGColorSpace.displayP3)
            {
                candidates.append(displayP3)
            }
        }
        if let sRGB = CGColorSpace(name: CGColorSpace.sRGB) {
            candidates.append(sRGB)
        }
        return candidates
    }

    private static func atomicMove(from tempURL: URL, to destinationURL: URL) throws {
        let result: Int32 = tempURL.withUnsafeFileSystemRepresentation { src in
            destinationURL.withUnsafeFileSystemRepresentation { dst in
                guard let src, let dst else {
                    errno = EINVAL
                    return -1
                }
                return Darwin.rename(src, dst)
            }
        }
        if result != 0 {
            let err = errno
            if err == EXDEV {
                _ = try FileManager.default.replaceItemAt(destinationURL, withItemAt: tempURL)
            } else {
                throw NSError(domain: NSPOSIXErrorDomain, code: Int(err))
            }
        }
    }
}
