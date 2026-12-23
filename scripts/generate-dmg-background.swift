#!/usr/bin/env swift
import AppKit
import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers

let canvasWidthPt: CGFloat = 600
let canvasHeightPt: CGFloat = 400
let topBarHeightPt: CGFloat = 24
let iconCenterYFromTopPt: CGFloat = 228
let labelCenterYFromTopPt: CGFloat = 302.5
let leftIconCenterXPt: CGFloat = 165
let rightIconCenterXPt: CGFloat = 435

func parseArguments() -> (outputPath: String, previewPNGPath: String?) {
    var outputPath: String?
    var previewPNGPath: String?

    var index = 1
    let args = CommandLine.arguments
    while index < args.count {
        switch args[index] {
        case "--output", "-o":
            index += 1
            guard index < args.count else {
                fputs("Error: --output requires a value\n", stderr)
                exit(2)
            }
            outputPath = args[index]
        case "--preview-png":
            index += 1
            guard index < args.count else {
                fputs("Error: --preview-png requires a value\n", stderr)
                exit(2)
            }
            previewPNGPath = args[index]
        case "-h", "--help":
            print("Usage: generate-dmg-background.swift --output <path.tiff> [--preview-png <path.png>]")
            exit(0)
        default:
            fputs("Error: unknown argument '\(args[index])'\n", stderr)
            exit(2)
        }
        index += 1
    }

    guard let outputPath else {
        fputs("Error: --output is required\n", stderr)
        exit(2)
    }
    return (outputPath, previewPNGPath)
}

func color(_ red: CGFloat, _ green: CGFloat, _ blue: CGFloat, _ alpha: CGFloat = 1.0) -> CGColor {
    CGColor(
        colorSpace: CGColorSpace(name: CGColorSpace.sRGB)!,
        components: [red / 255.0, green / 255.0, blue / 255.0, alpha]
    )!
}

func drawRadialGlow(
    in ctx: CGContext,
    center: CGPoint,
    radius: CGFloat,
    innerColor: CGColor,
    outerColor: CGColor
) {
    let space = CGColorSpace(name: CGColorSpace.sRGB)!
    guard let gradient = CGGradient(
        colorsSpace: space,
        colors: [innerColor, outerColor] as CFArray,
        locations: [0.0, 1.0]
    ) else { return }

    ctx.drawRadialGradient(
        gradient,
        startCenter: center,
        startRadius: 0,
        endCenter: center,
        endRadius: radius,
        options: [.drawsAfterEndLocation]
    )
}

func makeContinuousTopRoundedPath(in rect: CGRect, topRadius: CGFloat) -> CGPath {
    let r = min(topRadius, rect.width / 2, rect.height / 2)
    let path = CGMutablePath()
    let minX = rect.minX
    let maxX = rect.maxX
    let minY = rect.minY
    let maxY = rect.maxY

    // Standard CoreGraphics bottom-left origin: maxY is the visual top.
    path.move(to: CGPoint(x: minX, y: minY))
    path.addLine(to: CGPoint(x: maxX, y: minY))
    path.addLine(to: CGPoint(x: maxX, y: maxY - r * 1.52))
    path.addCurve(
        to: CGPoint(x: maxX - r * 0.56, y: maxY - r * 0.16),
        control1: CGPoint(x: maxX, y: maxY - r * 0.72),
        control2: CGPoint(x: maxX - r * 0.14, y: maxY - r * 0.34)
    )
    path.addCurve(
        to: CGPoint(x: maxX - r * 1.52, y: maxY),
        control1: CGPoint(x: maxX - r * 0.84, y: maxY - r * 0.04),
        control2: CGPoint(x: maxX - r * 1.12, y: maxY)
    )
    path.addLine(to: CGPoint(x: minX + r * 1.52, y: maxY))
    path.addCurve(
        to: CGPoint(x: minX + r * 0.56, y: maxY - r * 0.16),
        control1: CGPoint(x: minX + r * 1.12, y: maxY),
        control2: CGPoint(x: minX + r * 0.84, y: maxY - r * 0.04)
    )
    path.addCurve(
        to: CGPoint(x: minX, y: maxY - r * 1.52),
        control1: CGPoint(x: minX + r * 0.14, y: maxY - r * 0.34),
        control2: CGPoint(x: minX, y: maxY - r * 0.72)
    )
    path.closeSubpath()
    return path
}

func drawMenuBarIcons(in ctx: CGContext, width: CGFloat, canvasHeight: CGFloat, barHeight: CGFloat) {
    let centerY = canvasHeight - barHeight / 2.0

    ctx.saveGState()

    // Left: macOS menu bar items matching Resources/AppIcon.icon/Assets/menubar.svg.
    let leftPills: [(x: CGFloat, w: CGFloat, h: CGFloat, alpha: CGFloat)] = [
        (18, 34, 4.8, 0.84),
        (61, 23, 4.0, 0.44),
        (93, 19, 4.0, 0.44),
    ]
    for pill in leftPills {
        let rect = CGRect(x: pill.x, y: centerY - pill.h / 2.0, width: pill.w, height: pill.h)
        let path = CGPath(roundedRect: rect, cornerWidth: pill.h / 2.0, cornerHeight: pill.h / 2.0, transform: nil)
        ctx.setFillColor(color(255, 255, 255, pill.alpha))
        ctx.addPath(path)
        ctx.fillPath()
    }

    // Right: Control Center, Wi-Fi, Battery matching menubar.svg.
    let rightMargin: CGFloat = 18

    // Control Center (two stacked toggle pills).
    let ccWidth: CGFloat = 13.0
    let ccPillHeight: CGFloat = 4.6
    let ccGap: CGFloat = 1.6
    let ccX = width - rightMargin - ccWidth
    let ccTopY = centerY + ccGap / 2.0
    let ccBottomY = centerY - ccGap / 2.0 - ccPillHeight
    let ccKnobRadius: CGFloat = 1.85

    for trackY in [ccTopY, ccBottomY] {
        let trackRect = CGRect(x: ccX, y: trackY, width: ccWidth, height: ccPillHeight)
        let trackPath = CGPath(roundedRect: trackRect, cornerWidth: ccPillHeight / 2.0, cornerHeight: ccPillHeight / 2.0, transform: nil)
        ctx.setFillColor(color(255, 255, 255, 0.34))
        ctx.addPath(trackPath)
        ctx.fillPath()
    }
    ctx.setFillColor(color(255, 255, 255, 0.90))
    let topKnobCenter = CGPoint(x: ccX + ccPillHeight / 2.0, y: ccTopY + ccPillHeight / 2.0)
    ctx.fillEllipse(in: CGRect(
        x: topKnobCenter.x - ccKnobRadius,
        y: topKnobCenter.y - ccKnobRadius,
        width: ccKnobRadius * 2,
        height: ccKnobRadius * 2
    ))
    let bottomKnobCenter = CGPoint(x: ccX + ccWidth - ccPillHeight / 2.0, y: ccBottomY + ccPillHeight / 2.0)
    ctx.fillEllipse(in: CGRect(
        x: bottomKnobCenter.x - ccKnobRadius,
        y: bottomKnobCenter.y - ccKnobRadius,
        width: ccKnobRadius * 2,
        height: ccKnobRadius * 2
    ))

    // Wi-Fi (two concentric arcs and base dot).
    let wifiCenterX = ccX - 15.5
    let wifiBaseY = centerY - 3.9
    let dotRadius: CGFloat = 1.45
    ctx.setFillColor(color(255, 255, 255, 0.90))
    ctx.fillEllipse(in: CGRect(
        x: wifiCenterX - dotRadius,
        y: wifiBaseY - dotRadius,
        width: dotRadius * 2,
        height: dotRadius * 2
    ))

    ctx.setStrokeColor(color(255, 255, 255, 0.86))
    ctx.setLineWidth(1.65)
    ctx.setLineCap(.round)
    for (radius, halfSpanDeg) in [(4.8 as CGFloat, 44.0 as CGFloat), (8.2 as CGFloat, 44.0 as CGFloat)] {
        let startAngle = (90.0 - halfSpanDeg) * .pi / 180.0
        let endAngle = (90.0 + halfSpanDeg) * .pi / 180.0
        ctx.addArc(
            center: CGPoint(x: wifiCenterX, y: wifiBaseY),
            radius: radius,
            startAngle: startAngle,
            endAngle: endAngle,
            clockwise: false
        )
        ctx.strokePath()
    }

    // Battery (rounded outline, charge fill, terminal nub).
    let batteryWidth: CGFloat = 18.5
    let batteryHeight: CGFloat = 10.0
    let nubWidth: CGFloat = 1.6
    let nubHeight: CGFloat = 4.0
    let nubGap: CGFloat = 1.2
    let batteryX = wifiCenterX - 16.5 - nubWidth - nubGap - batteryWidth
    let batteryY = centerY - batteryHeight / 2.0

    let batteryBody = CGRect(x: batteryX, y: batteryY, width: batteryWidth, height: batteryHeight)
    let batteryPath = CGPath(roundedRect: batteryBody, cornerWidth: 2.6, cornerHeight: 2.6, transform: nil)
    ctx.setStrokeColor(color(255, 255, 255, 0.64))
    ctx.setLineWidth(1.4)
    ctx.addPath(batteryPath)
    ctx.strokePath()

    let fillRect = CGRect(x: batteryX + 2.5, y: centerY - 2.6, width: 12.6, height: 5.2)
    let fillPath = CGPath(roundedRect: fillRect, cornerWidth: 1.2, cornerHeight: 1.2, transform: nil)
    ctx.setFillColor(color(255, 255, 255, 0.90))
    ctx.addPath(fillPath)
    ctx.fillPath()

    let nubRect = CGRect(
        x: batteryX + batteryWidth + nubGap,
        y: centerY - nubHeight / 2.0,
        width: nubWidth,
        height: nubHeight
    )
    let nubPath = CGPath(roundedRect: nubRect, cornerWidth: nubWidth / 2.0, cornerHeight: nubWidth / 2.0, transform: nil)
    ctx.setFillColor(color(255, 255, 255, 0.54))
    ctx.addPath(nubPath)
    ctx.fillPath()

    ctx.restoreGState()
}

func drawLabelPill(
    in ctx: CGContext,
    centerX: CGFloat,
    centerY: CGFloat,
    width: CGFloat = 114,
    height: CGFloat = 22
) {
    let space = CGColorSpace(name: CGColorSpace.sRGB)!
    let rect = CGRect(
        x: centerX - width / 2.0,
        y: centerY - height / 2.0,
        width: width,
        height: height
    )
    let radius = height / 2.0
    let pillPath = CGPath(roundedRect: rect, cornerWidth: radius, cornerHeight: radius, transform: nil)

    // Render shadow via a transparency layer so the frosted pill fill is only composited once.
    ctx.saveGState()
    ctx.setShadow(offset: CGSize(width: 0, height: -2), blur: 10, color: color(0, 0, 0, 0.34))
    ctx.beginTransparencyLayer(auxiliaryInfo: nil)

    ctx.saveGState()
    ctx.addPath(pillPath)
    ctx.clip()
    if let pillGradient = CGGradient(
        colorsSpace: space,
        colors: [
            color(228, 232, 246, 0.78),
            color(202, 208, 228, 0.70),
        ] as CFArray,
        locations: [0.0, 1.0]
    ) {
        ctx.drawLinearGradient(
            pillGradient,
            start: CGPoint(x: centerX, y: rect.maxY),
            end: CGPoint(x: centerX, y: rect.minY),
            options: []
        )
    }
    ctx.restoreGState()

    let insetRect = rect.insetBy(dx: 0.5, dy: 0.5)
    let borderPath = CGPath(
        roundedRect: insetRect,
        cornerWidth: insetRect.height / 2.0,
        cornerHeight: insetRect.height / 2.0,
        transform: nil
    )
    ctx.setStrokeColor(color(255, 255, 255, 0.36))
    ctx.setLineWidth(1.0)
    ctx.addPath(borderPath)
    ctx.strokePath()

    ctx.endTransparencyLayer()
    ctx.restoreGState()
}

func renderBackground(scale: CGFloat) -> CGImage {
    let pixelWidth = Int((canvasWidthPt * scale).rounded())
    let pixelHeight = Int((canvasHeightPt * scale).rounded())
    let space = CGColorSpace(name: CGColorSpace.sRGB)!

    guard let ctx = CGContext(
        data: nil,
        width: pixelWidth,
        height: pixelHeight,
        bitsPerComponent: 8,
        bytesPerRow: 0,
        space: space,
        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
    ) else {
        fputs("Error: failed to create CGContext\n", stderr)
        exit(1)
    }

    ctx.scaleBy(x: scale, y: scale)
    ctx.setAllowsAntialiasing(true)
    ctx.setShouldAntialias(true)
    ctx.setAllowsFontSmoothing(true)
    ctx.setShouldSmoothFonts(true)

    let fullRect = CGRect(x: 0, y: 0, width: canvasWidthPt, height: canvasHeightPt)

    // Pure black outer frame so the top strip and continuous top corners echo Maskerade's effect.
    ctx.setFillColor(color(0, 0, 0, 1))
    ctx.fill(fullRect)

    let topBarHeight = topBarHeightPt
    let innerRect = CGRect(x: 0, y: 0, width: canvasWidthPt, height: canvasHeightPt - topBarHeight)
    let innerPath = makeContinuousTopRoundedPath(in: innerRect, topRadius: 16.3)

    ctx.saveGState()
    ctx.addPath(innerPath)
    ctx.clip()

    // Base dark obsidian gradient matching Maskerade's website and og-image.
    if let baseGradient = CGGradient(
        colorsSpace: space,
        colors: [
            color(10, 11, 17, 1),
            color(13, 15, 24, 1),
            color(11, 12, 19, 1),
        ] as CFArray,
        locations: [0.0, 0.55, 1.0]
    ) {
        ctx.drawLinearGradient(
            baseGradient,
            start: CGPoint(x: 0, y: canvasHeightPt),
            end: CGPoint(x: canvasWidthPt, y: 0),
            options: []
        )
    }

    // Soft twilight ambient glows (indigo, coral-rose, sky-blue).
    drawRadialGlow(
        in: ctx,
        center: CGPoint(x: 155, y: canvasHeightPt - 150),
        radius: 260,
        innerColor: color(99, 102, 241, 0.24),
        outerColor: color(99, 102, 241, 0.0)
    )
    drawRadialGlow(
        in: ctx,
        center: CGPoint(x: 455, y: canvasHeightPt - 270),
        radius: 240,
        innerColor: color(251, 113, 133, 0.16),
        outerColor: color(251, 113, 133, 0.0)
    )
    drawRadialGlow(
        in: ctx,
        center: CGPoint(x: 445, y: canvasHeightPt - 110),
        radius: 210,
        innerColor: color(56, 189, 248, 0.13),
        outerColor: color(56, 189, 248, 0.0)
    )

    // Subtle twilight wave ribbons echoing the app icon's layered curves.
    ctx.saveGState()
    let wave1 = CGMutablePath()
    wave1.move(to: CGPoint(x: -40, y: 65))
    wave1.addCurve(
        to: CGPoint(x: 640, y: 245),
        control1: CGPoint(x: 170, y: 195),
        control2: CGPoint(x: 410, y: 125)
    )
    wave1.addLine(to: CGPoint(x: 640, y: -40))
    wave1.addLine(to: CGPoint(x: -40, y: -40))
    wave1.closeSubpath()
    ctx.addPath(wave1)
    ctx.clip()
    if let waveGradient1 = CGGradient(
        colorsSpace: space,
        colors: [
            color(129, 140, 248, 0.10),
            color(168, 85, 247, 0.05),
            color(251, 113, 133, 0.08),
        ] as CFArray,
        locations: [0.0, 0.5, 1.0]
    ) {
        ctx.drawLinearGradient(
            waveGradient1,
            start: CGPoint(x: 0, y: 250),
            end: CGPoint(x: 600, y: 0),
            options: []
        )
    }
    ctx.restoreGState()

    ctx.saveGState()
    let wave2 = CGMutablePath()
    wave2.move(to: CGPoint(x: -40, y: 150))
    wave2.addCurve(
        to: CGPoint(x: 640, y: 55),
        control1: CGPoint(x: 190, y: 20),
        control2: CGPoint(x: 420, y: 170)
    )
    wave2.addLine(to: CGPoint(x: 640, y: -40))
    wave2.addLine(to: CGPoint(x: -40, y: -40))
    wave2.closeSubpath()
    ctx.addPath(wave2)
    ctx.clip()
    if let waveGradient2 = CGGradient(
        colorsSpace: space,
        colors: [
            color(251, 146, 60, 0.08),
            color(99, 102, 241, 0.06),
            color(56, 189, 248, 0.06),
        ] as CFArray,
        locations: [0.0, 0.55, 1.0]
    ) {
        ctx.drawLinearGradient(
            waveGradient2,
            start: CGPoint(x: 0, y: 180),
            end: CGPoint(x: 600, y: 0),
            options: []
        )
    }
    ctx.restoreGState()

    // Gentle spotlight halos behind the left (app) and right (Applications) icon positions.
    let iconCenterY = canvasHeightPt - iconCenterYFromTopPt
    drawRadialGlow(
        in: ctx,
        center: CGPoint(x: leftIconCenterXPt, y: iconCenterY),
        radius: 86,
        innerColor: color(129, 140, 248, 0.13),
        outerColor: color(129, 140, 248, 0.0)
    )
    drawRadialGlow(
        in: ctx,
        center: CGPoint(x: rightIconCenterXPt, y: iconCenterY),
        radius: 86,
        innerColor: color(148, 163, 184, 0.10),
        outerColor: color(148, 163, 184, 0.0)
    )

    // Subtle frosted light pills behind Finder's forced-black icon labels.
    let labelCenterY = canvasHeightPt - labelCenterYFromTopPt
    drawLabelPill(in: ctx, centerX: leftIconCenterXPt, centerY: labelCenterY)
    drawLabelPill(in: ctx, centerX: rightIconCenterXPt, centerY: labelCenterY)

    // Subtle top-only specular highlight along the masked screen curve (fading down the sides).
    ctx.saveGState()
    let strokedTopEdge = innerPath.copy(
        strokingWithWidth: 1.0,
        lineCap: .butt,
        lineJoin: .miter,
        miterLimit: 4
    )
    ctx.addPath(strokedTopEdge)
    ctx.clip()
    if let highlightGradient = CGGradient(
        colorsSpace: space,
        colors: [
            color(255, 255, 255, 0.16),
            color(255, 255, 255, 0.05),
            color(255, 255, 255, 0.0),
        ] as CFArray,
        locations: [0.0, 0.4, 1.0]
    ) {
        ctx.drawLinearGradient(
            highlightGradient,
            start: CGPoint(x: 0, y: innerRect.maxY),
            end: CGPoint(x: 0, y: innerRect.maxY - 72),
            options: []
        )
    }
    ctx.restoreGState()

    ctx.restoreGState()

    drawMenuBarIcons(in: ctx, width: canvasWidthPt, canvasHeight: canvasHeightPt, barHeight: topBarHeight)

    // Title and subtitle using AppKit/CoreText for native SF Pro rendering.
    let nsContext = NSGraphicsContext(cgContext: ctx, flipped: false)
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = nsContext

    let titleFont = NSFont.systemFont(ofSize: 30, weight: .bold)
    let titleAttrs: [NSAttributedString.Key: Any] = [
        .font: titleFont,
        .foregroundColor: NSColor(srgbRed: 0.96, green: 0.965, blue: 0.98, alpha: 1.0),
        .kern: -0.7,
    ]
    let titleString = NSAttributedString(string: "Maskerade", attributes: titleAttrs)
    let titleSize = titleString.size()
    let titleRect = CGRect(
        x: (canvasWidthPt - titleSize.width) / 2.0,
        y: canvasHeightPt - 54 - titleSize.height,
        width: titleSize.width,
        height: titleSize.height
    )
    titleString.draw(in: titleRect)

    let subtitleFont = NSFont.systemFont(ofSize: 13, weight: .medium)
    let subtitleAttrs: [NSAttributedString.Key: Any] = [
        .font: subtitleFont,
        .foregroundColor: NSColor(srgbRed: 0.72, green: 0.74, blue: 0.81, alpha: 0.88),
        .kern: -0.1,
    ]
    let subtitleString = NSAttributedString(
        string: "Drag Maskerade to Applications to install",
        attributes: subtitleAttrs
    )
    let subtitleSize = subtitleString.size()
    let subtitleRect = CGRect(
        x: (canvasWidthPt - subtitleSize.width) / 2.0,
        y: canvasHeightPt - 95 - subtitleSize.height,
        width: subtitleSize.width,
        height: subtitleSize.height
    )
    subtitleString.draw(in: subtitleRect)

    NSGraphicsContext.restoreGraphicsState()

    // Center arrow between the left app icon and right Applications folder.
    let arrowCenterX = canvasWidthPt / 2.0
    let arrowCenterY = iconCenterY
    let shaftStartX = arrowCenterX - 32
    let shaftEndX = arrowCenterX + 30
    let headSize: CGFloat = 11

    // Soft ambient glow behind the arrow.
    drawRadialGlow(
        in: ctx,
        center: CGPoint(x: arrowCenterX + 2, y: arrowCenterY),
        radius: 62,
        innerColor: color(165, 180, 252, 0.08),
        outerColor: color(165, 180, 252, 0.0)
    )

    // Gradient shaft.
    ctx.saveGState()
    let shaftPath = CGMutablePath()
    shaftPath.move(to: CGPoint(x: shaftStartX, y: arrowCenterY))
    shaftPath.addLine(to: CGPoint(x: shaftEndX - 2, y: arrowCenterY))
    let strokedShaft = shaftPath.copy(
        strokingWithWidth: 2.6,
        lineCap: .round,
        lineJoin: .round,
        miterLimit: 4
    )
    ctx.addPath(strokedShaft)
    ctx.clip()
    if let arrowGradient = CGGradient(
        colorsSpace: space,
        colors: [
            color(255, 255, 255, 0.16),
            color(255, 255, 255, 0.76),
        ] as CFArray,
        locations: [0.0, 1.0]
    ) {
        ctx.drawLinearGradient(
            arrowGradient,
            start: CGPoint(x: shaftStartX, y: arrowCenterY),
            end: CGPoint(x: shaftEndX, y: arrowCenterY),
            options: []
        )
    }
    ctx.restoreGState()

    // Arrowhead chevron.
    ctx.saveGState()
    ctx.setStrokeColor(color(255, 255, 255, 0.80))
    ctx.setLineWidth(2.6)
    ctx.setLineCap(.round)
    ctx.setLineJoin(.round)
    ctx.move(to: CGPoint(x: shaftEndX - headSize, y: arrowCenterY + headSize * 0.82))
    ctx.addLine(to: CGPoint(x: shaftEndX, y: arrowCenterY))
    ctx.addLine(to: CGPoint(x: shaftEndX - headSize, y: arrowCenterY - headSize * 0.82))
    ctx.strokePath()
    ctx.restoreGState()

    guard let image = ctx.makeImage() else {
        fputs("Error: failed to create output CGImage\n", stderr)
        exit(1)
    }
    return image
}

func writePNG(_ image: CGImage, to url: URL, dpi: Double) {
    guard let destination = CGImageDestinationCreateWithURL(
        url as CFURL,
        UTType.png.identifier as CFString,
        1,
        nil
    ) else {
        fputs("Error: failed to create PNG destination at \(url.path)\n", stderr)
        exit(1)
    }

    let properties: [CFString: Any] = [
        kCGImagePropertyDPIWidth: dpi,
        kCGImagePropertyDPIHeight: dpi,
    ]
    CGImageDestinationAddImage(destination, image, properties as CFDictionary)
    guard CGImageDestinationFinalize(destination) else {
        fputs("Error: failed to write PNG to \(url.path)\n", stderr)
        exit(1)
    }
}

let (outputPath, previewPNGPath) = parseArguments()
let outputURL = URL(fileURLWithPath: outputPath)
let tempDir = FileManager.default.temporaryDirectory
    .appendingPathComponent("maskerade-dmg-bg-\(UUID().uuidString)", isDirectory: true)

do {
    try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
    try FileManager.default.createDirectory(
        at: outputURL.deletingLastPathComponent(),
        withIntermediateDirectories: true
    )
} catch {
    fputs("Error: failed to create directories: \(error.localizedDescription)\n", stderr)
    exit(1)
}
defer {
    try? FileManager.default.removeItem(at: tempDir)
}

let image1x = renderBackground(scale: 1.0)
let image2x = renderBackground(scale: 2.0)

let png1xURL = tempDir.appendingPathComponent("background@1x.png")
let png2xURL = tempDir.appendingPathComponent("background@2x.png")
writePNG(image1x, to: png1xURL, dpi: 72.0)
writePNG(image2x, to: png2xURL, dpi: 144.0)

if let previewPNGPath {
    let previewURL = URL(fileURLWithPath: previewPNGPath)
    try? FileManager.default.createDirectory(
        at: previewURL.deletingLastPathComponent(),
        withIntermediateDirectories: true
    )
    writePNG(image2x, to: previewURL, dpi: 144.0)
}

if outputURL.pathExtension.lowercased() == "png" {
    writePNG(image2x, to: outputURL, dpi: 144.0)
} else {
    let process = Process()
    process.executableURL = URL(fileURLWithPath: "/usr/bin/tiffutil")
    process.arguments = ["-cathidpicheck", png1xURL.path, png2xURL.path, "-out", outputURL.path]
    do {
        try process.run()
        process.waitUntilExit()
        if process.terminationStatus != 0 {
            fputs("Error: tiffutil exited with status \(process.terminationStatus)\n", stderr)
            exit(1)
        }
    } catch {
        fputs("Error: failed to run tiffutil: \(error.localizedDescription)\n", stderr)
        exit(1)
    }
}
