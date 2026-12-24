import CoreGraphics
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

enum WallpaperRendererError: LocalizedError, Equatable, Sendable {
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
    typealias OutputFormat = (uti: CFString, fileExtension: String)

    private struct DecodedImage {
        let image: CGImage
        let sourceScale: Double
        let outputUTI: CFString
    }

    private struct CompositeOutput {
        let image: CGImage
        let wasUpscaled: Bool
    }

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

    private static let linearColorSpaceNames: Set<String> = [
        CGColorSpace.linearSRGB as String,
        CGColorSpace.genericRGBLinear as String,
        CGColorSpace.linearDisplayP3 as String,
        CGColorSpace.linearITUR_2020 as String,
        CGColorSpace.acescgLinear as String,
        CGColorSpace.extendedLinearSRGB as String,
        CGColorSpace.extendedLinearDisplayP3 as String,
        CGColorSpace.extendedLinearITUR_2020 as String,
    ]

    private static let wideGamutLinearColorSpaceNames: Set<String> = [
        CGColorSpace.linearDisplayP3 as String,
        CGColorSpace.linearITUR_2020 as String,
        CGColorSpace.acescgLinear as String,
        CGColorSpace.extendedLinearDisplayP3 as String,
        CGColorSpace.extendedLinearITUR_2020 as String,
    ]

    private static let ultraWideColorSpaceNames: Set<String> = [
        CGColorSpace.rommrgb as String,
        CGColorSpace.itur_2020 as String,
        CGColorSpace.itur_2020_sRGBGamma as String,
    ]

    // Immutable CGPath initialized once; safe to share across threads.
    private nonisolated(unsafe) static let unitCornerPath: CGPath = {
        let path = CGMutablePath()
        path.move(to: CGPoint(x: 0, y: 0))
        path.addLine(to: CGPoint(x: cornerCurveExtent, y: 0))
        path.addCurve(
            to: CGPoint(x: 0.63149379, y: 0.07491139),
            control1: CGPoint(x: 1.08849296, y: 0),
            control2: CGPoint(x: 0.86840694, y: 0)
        )
        path.addCurve(
            to: CGPoint(x: 0.07491139, y: 0.63149379),
            control1: CGPoint(x: 0.37282383, y: 0.16905956),
            control2: CGPoint(x: 0.16905956, y: 0.37282383)
        )
        path.addCurve(
            to: CGPoint(x: 0, y: cornerCurveExtent),
            control1: CGPoint(x: 0, y: 0.86840694),
            control2: CGPoint(x: 0, y: 1.08849296)
        )
        path.closeSubpath()
        return path.copy() ?? path
    }()

    let cornerRadiusPoints: CGFloat
    let compressionQuality: Double

    init(
        cornerRadiusPoints: CGFloat = DisplayProfile.defaultCornerRadiusPoints,
        compressionQuality: Double = 0.94
    ) {
        self.cornerRadiusPoints = cornerRadiusPoints
        self.compressionQuality = compressionQuality
    }

    static func preferredOutputFormat(
        for imageSource: CGImageSource,
        fallbackExtension: String = ""
    ) -> OutputFormat {
        if let sourceType = CGImageSourceGetType(imageSource) as String?,
           supportedOutputTypes.contains(sourceType)
        {
            let ext = UTType(sourceType)?.preferredFilenameExtension
                ?? fallbackExtension.lowercased()
            let cleanExt = ext.isEmpty ? "png" : ext
            return (sourceType as CFString, cleanExt)
        }

        if supportedOutputTypes.contains(UTType.heic.identifier) {
            let ext = UTType.heic.preferredFilenameExtension ?? "heic"
            return (UTType.heic.identifier as CFString, ext)
        }

        if supportedOutputTypes.contains(UTType.jpeg.identifier) {
            let ext = UTType.jpeg.preferredFilenameExtension ?? "jpg"
            return (UTType.jpeg.identifier as CFString, ext)
        }

        return (UTType.png.identifier as CFString, "png")
    }

    static func inspectDecodableOutputFormat(at url: URL) -> OutputFormat? {
        autoreleasepool {
            guard let source = CGImageSourceCreateWithURL(url as CFURL, nil) else {
                return nil
            }
            let primaryIndex = CGImageSourceGetPrimaryImageIndex(source)
            guard let props = CGImageSourceCopyPropertiesAtIndex(source, primaryIndex, nil) as? [CFString: Any],
                  let width = (props[kCGImagePropertyPixelWidth] as? NSNumber)?.intValue,
                  let height = (props[kCGImagePropertyPixelHeight] as? NSNumber)?.intValue,
                  width > 0,
                  height > 0
            else {
                return nil
            }

            let options: [CFString: Any] = [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceCreateThumbnailWithTransform: false,
                kCGImageSourceThumbnailMaxPixelSize: 64,
                kCGImageSourceShouldCache: false,
            ]
            guard CGImageSourceCreateThumbnailAtIndex(source, primaryIndex, options as CFDictionary) != nil else {
                return nil
            }

            return preferredOutputFormat(for: source, fallbackExtension: url.pathExtension)
        }
    }

    static func canDecodeImage(at url: URL) -> Bool {
        inspectDecodableOutputFormat(at: url) != nil
    }

    func render(
        sourceURL: URL,
        for display: DisplayProfile,
        to destinationURL: URL
    ) throws -> RenderResult {
        let width = max(1, display.pixelWidth)
        let height = max(1, display.pixelHeight)
        let menuBarPx = max(0, min(display.menuBarHeightPx, height - 1))
        let contentHeight = height - menuBarPx

        // Release the decoded source image and CGContext before encoding so peak memory stays bounded.
        let rendered: (image: CGImage, outputUTI: CFString, wasUpscaled: Bool) = try {
            let decoded = try autoreleasepool {
                try Self.decodeImage(
                    sourceURL: sourceURL,
                    width: width,
                    contentHeight: contentHeight
                )
            }
            let composite = try autoreleasepool {
                try renderComposite(
                    decodedImage: decoded.image,
                    width: width,
                    height: height,
                    contentHeight: contentHeight,
                    backingScaleFactor: display.backingScaleFactor,
                    sourceScale: decoded.sourceScale
                )
            }
            return (composite.image, decoded.outputUTI, composite.wasUpscaled)
        }()

        try autoreleasepool {
            try encodeAtomically(
                image: rendered.image,
                outputUTI: rendered.outputUTI,
                to: destinationURL
            )
        }

        return RenderResult(
            outputURL: destinationURL,
            pixelWidth: width,
            pixelHeight: height,
            wasUpscaled: rendered.wasUpscaled
        )
    }

    private static func decodeImage(
        sourceURL: URL,
        width: Int,
        contentHeight: Int
    ) throws -> DecodedImage {
        guard let source = CGImageSourceCreateWithURL(sourceURL as CFURL, nil) else {
            throw WallpaperRendererError.unreadableSource(sourceURL)
        }

        let primaryIndex = CGImageSourceGetPrimaryImageIndex(source)
        guard let props = CGImageSourceCopyPropertiesAtIndex(source, primaryIndex, nil) as? [CFString: Any] else {
            throw WallpaperRendererError.unreadableSource(sourceURL)
        }

        guard var sourceWidth = (props[kCGImagePropertyPixelWidth] as? NSNumber)?.intValue,
              var sourceHeight = (props[kCGImagePropertyPixelHeight] as? NSNumber)?.intValue,
              sourceWidth > 0,
              sourceHeight > 0
        else {
            throw WallpaperRendererError.missingImageDimensions(sourceURL)
        }

        let orientation = imageOrientation(from: props)
        if (5...8).contains(orientation) {
            swap(&sourceWidth, &sourceHeight)
        }

        let sourceScale = max(
            Double(width) / Double(sourceWidth),
            Double(contentHeight) / Double(sourceHeight)
        )
        let estimatedDrawWidth = max(1, Int(ceil(Double(sourceWidth) * sourceScale)))
        let estimatedDrawHeight = max(1, Int(ceil(Double(sourceHeight) * sourceScale)))
        // Add 2 px headroom so ImageIO minor-axis rounding does not trigger redundant upscaling.
        let desiredMaxPixelSize = max(estimatedDrawWidth, estimatedDrawHeight) + 2
        let maxPixelSize = max(
            max(width, contentHeight),
            min(desiredMaxPixelSize, Self.maxDecodePixelCap)
        )

        let thumbnailOptions: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: maxPixelSize,
            kCGImageSourceShouldCache: false,
            kCGImageSourceDecodeRequest: kCGImageSourceDecodeToSDR,
        ]

        guard let image = CGImageSourceCreateThumbnailAtIndex(source, primaryIndex, thumbnailOptions as CFDictionary) else {
            throw WallpaperRendererError.thumbnailCreationFailed(sourceURL)
        }

        let (outputUTI, _) = preferredOutputFormat(
            for: source,
            fallbackExtension: sourceURL.pathExtension
        )

        return DecodedImage(
            image: image,
            sourceScale: sourceScale,
            outputUTI: outputUTI
        )
    }

    private func renderComposite(
        decodedImage: CGImage,
        width: Int,
        height: Int,
        contentHeight: Int,
        backingScaleFactor: CGFloat,
        sourceScale: Double
    ) throws -> CompositeOutput {
        let validScale = backingScaleFactor.isFinite && backingScaleFactor > 0 ? backingScaleFactor : 1.0
        let validCornerRadius = cornerRadiusPoints.isFinite && cornerRadiusPoints > 0 ? cornerRadiusPoints : 0
        let maxRadiusPx = min(CGFloat(width), CGFloat(contentHeight)) / (2.0 * Self.cornerCurveExtent)
        let radiusPx = max(0, min(validCornerRadius * validScale, maxRadiusPx))

        let imageWidth = max(1, decodedImage.width)
        let imageHeight = max(1, decodedImage.height)
        let drawScale = max(
            Double(width) / Double(imageWidth),
            Double(contentHeight) / Double(imageHeight)
        )
        let wasUpscaled = sourceScale > 1.0 || drawScale > 1.01
        let drawWidth = max(width, Int(ceil(Double(imageWidth) * drawScale)))
        let drawHeight = max(contentHeight, Int(ceil(Double(imageHeight) * drawScale)))

        guard let (ctx, colorSpace) = Self.makeBitmapContext(
            width: width,
            height: height,
            preferredSpace: decodedImage.colorSpace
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
            decodedImage,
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
                ctx.addPath(Self.unitCornerPath)
                ctx.fillPath()
                ctx.restoreGState()
            }
        }

        guard let outputImage = ctx.makeImage() else {
            throw WallpaperRendererError.imageExtractionFailed
        }

        return CompositeOutput(image: outputImage, wasUpscaled: wasUpscaled)
    }

    private func encodeAtomically(
        image: CGImage,
        outputUTI: CFString,
        to destinationURL: URL
    ) throws {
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

        let outputUTIString = outputUTI as String
        let destinationProperties: CFDictionary?
        if outputUTIString == UTType.heic.identifier || outputUTIString == UTType.jpeg.identifier {
            destinationProperties = [
                kCGImageDestinationLossyCompressionQuality: compressionQuality,
            ] as CFDictionary
        } else {
            destinationProperties = nil
        }

        CGImageDestinationAddImage(destination, image, destinationProperties)

        guard CGImageDestinationFinalize(destination) else {
            throw WallpaperRendererError.destinationFinalizationFailed(destinationURL)
        }

        try FileSystem.atomicReplace(from: tempURL, to: destinationURL)
        movedTemp = true
    }

    static func imageOrientation(from properties: [CFString: Any]) -> Int {
        if let topLevel = (properties[kCGImagePropertyOrientation] as? NSNumber)?.intValue {
            return topLevel
        }
        if let tiff = properties[kCGImagePropertyTIFFDictionary] as? [CFString: Any],
           let tiffOrientation = (tiff[kCGImagePropertyTIFFOrientation] as? NSNumber)?.intValue
        {
            return tiffOrientation
        }
        return 1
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
            let spaceName = imageSpace.name as String?
            let isExtended = CGColorSpaceUsesExtendedRange(imageSpace)
            let isHDRTransfer = CGColorSpaceUsesITUR_2100TF(imageSpace)
            let isLinear = spaceName.map { linearColorSpaceNames.contains($0) } == true
                || (spaceName?.localizedCaseInsensitiveContains("linear") == true)
            let isUltraWide = spaceName.map { ultraWideColorSpaceNames.contains($0) } == true
                || (spaceName?.localizedCaseInsensitiveContains("prophoto") == true)
                || (spaceName?.localizedCaseInsensitiveContains("romm") == true)

            if imageSpace.model == .rgb,
               imageSpace.supportsOutput,
               !isExtended,
               !isHDRTransfer,
               !isLinear,
               !isUltraWide
            {
                candidates.append(imageSpace)
            }

            let prefersWideGamut = imageSpace.isWideGamutRGB
                || isExtended
                || isHDRTransfer
                || isUltraWide
                || spaceName.map { wideGamutLinearColorSpaceNames.contains($0) } == true
            if prefersWideGamut,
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
}
