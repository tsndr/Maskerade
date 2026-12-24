#!/usr/bin/env swift
import CoreGraphics
import CoreText
import Foundation
import ImageIO
import UniformTypeIdentifiers

let canvasWidthPt: CGFloat = 600
let canvasHeightPt: CGFloat = 400
let topBarHeightPt: CGFloat = 24
let defaultIconCenterYFromTopPt: CGFloat = 228
let defaultLabelOffsetFromIconYPt: CGFloat = 74.5
let defaultLeftIconCenterXPt: CGFloat = 165
let defaultRightIconCenterXPt: CGFloat = 435
let sRGBSpace = CGColorSpace(name: CGColorSpace.sRGB)!

struct LayoutConfig {
    let outputPath: String
    let previewPNGPath: String?
    let leftIconCenterXPt: CGFloat
    let rightIconCenterXPt: CGFloat
    let iconCenterYFromTopPt: CGFloat
    let labelCenterYFromTopPt: CGFloat
}

enum GeneratorError: Error {
    case usage(String)
    case runtime(String)

    var exitCode: Int32 {
        switch self {
        case .usage: return 2
        case .runtime: return 1
        }
    }

    var message: String {
        switch self {
        case .usage(let msg), .runtime(let msg): return msg
        }
    }
}

func usageText() -> String {
    """
    Usage: generate-dmg-background.swift --output <path.{tiff,tif,png}> [options]

    Options:
      -o, --output <path>       Output image path (.tiff, .tif, or .png)
      --preview-png <path>      Optional 2x PNG preview output path
      --left-icon-x <pt>        Left icon center X in points (default: 165)
      --right-icon-x <pt>       Right icon center X in points (default: 435)
      --icon-y <pt>             Icon center Y from top in points (default: 228)
      --label-y <pt>            Label pill center Y from top in points (default: icon-y + 74.5)
      -h, --help                Show this help message
    """
}

func parseCoordinate(_ raw: String, flag: String, maxBound: CGFloat) throws -> CGFloat {
    guard let value = Double(raw), value.isFinite, value > 0, CGFloat(value) < maxBound else {
        throw GeneratorError.usage("\(flag) requires a finite number between 0 and \(Int(maxBound))")
    }
    return CGFloat(value)
}

func parseArguments() throws -> LayoutConfig? {
    var outputPath: String?
    var previewPNGPath: String?
    var leftIconX = defaultLeftIconCenterXPt
    var rightIconX = defaultRightIconCenterXPt
    var iconY = defaultIconCenterYFromTopPt
    var labelY: CGFloat?

    var index = 1
    let args = CommandLine.arguments
    while index < args.count {
        switch args[index] {
        case "--output", "-o":
            index += 1
            guard index < args.count, !args[index].isEmpty else {
                throw GeneratorError.usage("--output requires a non-empty value")
            }
            outputPath = args[index]
        case "--preview-png":
            index += 1
            guard index < args.count, !args[index].isEmpty else {
                throw GeneratorError.usage("--preview-png requires a non-empty value")
            }
            previewPNGPath = args[index]
        case "--left-icon-x":
            index += 1
            guard index < args.count else {
                throw GeneratorError.usage("--left-icon-x requires a value")
            }
            leftIconX = try parseCoordinate(args[index], flag: "--left-icon-x", maxBound: canvasWidthPt)
        case "--right-icon-x":
            index += 1
            guard index < args.count else {
                throw GeneratorError.usage("--right-icon-x requires a value")
            }
            rightIconX = try parseCoordinate(args[index], flag: "--right-icon-x", maxBound: canvasWidthPt)
        case "--icon-y":
            index += 1
            guard index < args.count else {
                throw GeneratorError.usage("--icon-y requires a value")
            }
            iconY = try parseCoordinate(args[index], flag: "--icon-y", maxBound: canvasHeightPt)
        case "--label-y":
            index += 1
            guard index < args.count else {
                throw GeneratorError.usage("--label-y requires a value")
            }
            labelY = try parseCoordinate(args[index], flag: "--label-y", maxBound: canvasHeightPt)
        case "-h", "--help":
            print(usageText())
            return nil
        default:
            throw GeneratorError.usage("unknown argument '\(args[index])'")
        }
        index += 1
    }

    guard let outputPath, !outputPath.isEmpty else {
        throw GeneratorError.usage("--output is required")
    }

    let ext = URL(fileURLWithPath: outputPath).pathExtension.lowercased()
    guard ext == "tiff" || ext == "tif" || ext == "png" else {
        throw GeneratorError.usage("--output must have extension .tiff, .tif, or .png (got '.\(ext)')")
    }

    let resolvedLabelY = labelY ?? (iconY + defaultLabelOffsetFromIconYPt)
    guard resolvedLabelY > 0 && resolvedLabelY < canvasHeightPt else {
        throw GeneratorError.usage("resolved label Y (\(resolvedLabelY)) falls outside canvas height \(Int(canvasHeightPt))")
    }

    return LayoutConfig(
        outputPath: outputPath,
        previewPNGPath: previewPNGPath,
        leftIconCenterXPt: leftIconX,
        rightIconCenterXPt: rightIconX,
        iconCenterYFromTopPt: iconY,
        labelCenterYFromTopPt: resolvedLabelY
    )
}

func color(_ red: CGFloat, _ green: CGFloat, _ blue: CGFloat, _ alpha: CGFloat = 1.0) -> CGColor {
    CGColor(
        colorSpace: sRGBSpace,
        components: [red / 255.0, green / 255.0, blue / 255.0, alpha]
    )!
}

func makeSystemFont(size: CGFloat, weight: CGFloat) -> CTFont {
    let base = CTFontCreateUIFontForLanguage(.system, size, nil)!
    let baseDesc = CTFontCopyFontDescriptor(base)
    let traits: [CFString: Any] = [kCTFontWeightTrait: weight]
    let attrs: [CFString: Any] = [kCTFontTraitsAttribute: traits]
    let desc = CTFontDescriptorCreateCopyWithAttributes(baseDesc, attrs as CFDictionary)
    return CTFontCreateWithFontDescriptor(desc, size, nil)
}

func drawCenteredText(
    in ctx: CGContext,
    text: String,
    fontSize: CGFloat,
    weight: CGFloat,
    textColor: CGColor,
    kern: CGFloat,
    topOffset: CGFloat
) {
    let font = makeSystemFont(size: fontSize, weight: weight)
    let attrs: [NSAttributedString.Key: Any] = [
        NSAttributedString.Key(kCTFontAttributeName as String): font,
        NSAttributedString.Key(kCTForegroundColorAttributeName as String): textColor,
        NSAttributedString.Key(kCTKernAttributeName as String): kern,
    ]
    let attrString = NSAttributedString(string: text, attributes: attrs)
    let line = CTLineCreateWithAttributedString(attrString)

    var ascent: CGFloat = 0
    var descent: CGFloat = 0
    var leading: CGFloat = 0
    let width = CGFloat(CTLineGetTypographicBounds(line, &ascent, &descent, &leading))

    ctx.saveGState()
    ctx.textMatrix = .identity
    ctx.textPosition = CGPoint(
        x: (canvasWidthPt - width) / 2.0,
        y: canvasHeightPt - topOffset - ascent
    )
    CTLineDraw(line, ctx)
    ctx.restoreGState()
}

func drawRadialGlow(
    in ctx: CGContext,
    center: CGPoint,
    radius: CGFloat,
    innerColor: CGColor,
    outerColor: CGColor
) {
    guard let gradient = CGGradient(
        colorsSpace: sRGBSpace,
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
        colorsSpace: sRGBSpace,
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

func renderBackground(scale: CGFloat, layout: LayoutConfig) throws -> CGImage {
    let pixelWidth = Int((canvasWidthPt * scale).rounded())
    let pixelHeight = Int((canvasHeightPt * scale).rounded())

    guard let ctx = CGContext(
        data: nil,
        width: pixelWidth,
        height: pixelHeight,
        bitsPerComponent: 8,
        bytesPerRow: 0,
        space: sRGBSpace,
        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
    ) else {
        throw GeneratorError.runtime("failed to create CGContext")
    }

    ctx.scaleBy(x: scale, y: scale)
    ctx.setAllowsAntialiasing(true)
    ctx.setShouldAntialias(true)
    ctx.setAllowsFontSmoothing(true)
    ctx.setShouldSmoothFonts(true)

    let fullRect = CGRect(x: 0, y: 0, width: canvasWidthPt, height: canvasHeightPt)

    ctx.setFillColor(color(0, 0, 0, 1))
    ctx.fill(fullRect)

    let topBarHeight = topBarHeightPt
    let innerRect = CGRect(x: 0, y: 0, width: canvasWidthPt, height: canvasHeightPt - topBarHeight)
    let innerPath = makeContinuousTopRoundedPath(in: innerRect, topRadius: 16.3)

    ctx.saveGState()
    ctx.addPath(innerPath)
    ctx.clip()

    if let baseGradient = CGGradient(
        colorsSpace: sRGBSpace,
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
        colorsSpace: sRGBSpace,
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
        colorsSpace: sRGBSpace,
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

    let iconCenterY = canvasHeightPt - layout.iconCenterYFromTopPt
    drawRadialGlow(
        in: ctx,
        center: CGPoint(x: layout.leftIconCenterXPt, y: iconCenterY),
        radius: 86,
        innerColor: color(129, 140, 248, 0.13),
        outerColor: color(129, 140, 248, 0.0)
    )
    drawRadialGlow(
        in: ctx,
        center: CGPoint(x: layout.rightIconCenterXPt, y: iconCenterY),
        radius: 86,
        innerColor: color(148, 163, 184, 0.10),
        outerColor: color(148, 163, 184, 0.0)
    )

    // Subtle frosted light pills behind Finder's forced-black icon labels.
    let labelCenterY = canvasHeightPt - layout.labelCenterYFromTopPt
    drawLabelPill(in: ctx, centerX: layout.leftIconCenterXPt, centerY: labelCenterY)
    drawLabelPill(in: ctx, centerX: layout.rightIconCenterXPt, centerY: labelCenterY)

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
        colorsSpace: sRGBSpace,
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

    // Pure CoreText rendering so the script stays 100% headless-safe without AppKit.
    drawCenteredText(
        in: ctx,
        text: "Maskerade",
        fontSize: 30,
        weight: 0.4,
        textColor: CGColor(colorSpace: sRGBSpace, components: [0.96, 0.965, 0.98, 1.0])!,
        kern: -0.7,
        topOffset: 54
    )
    drawCenteredText(
        in: ctx,
        text: "Drag Maskerade to Applications to install",
        fontSize: 13,
        weight: 0.23,
        textColor: CGColor(colorSpace: sRGBSpace, components: [0.72, 0.74, 0.81, 0.88])!,
        kern: -0.1,
        topOffset: 95
    )

    let arrowCenterX = (layout.leftIconCenterXPt + layout.rightIconCenterXPt) / 2.0
    let arrowCenterY = iconCenterY
    let shaftStartX = arrowCenterX - 32
    let shaftEndX = arrowCenterX + 30
    let headSize: CGFloat = 11

    drawRadialGlow(
        in: ctx,
        center: CGPoint(x: arrowCenterX + 2, y: arrowCenterY),
        radius: 62,
        innerColor: color(165, 180, 252, 0.08),
        outerColor: color(165, 180, 252, 0.0)
    )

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
        colorsSpace: sRGBSpace,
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
        throw GeneratorError.runtime("failed to create output CGImage")
    }
    return image
}

func writePNG(_ image: CGImage, to url: URL, dpi: Double) throws {
    guard let destination = CGImageDestinationCreateWithURL(
        url as CFURL,
        UTType.png.identifier as CFString,
        1,
        nil
    ) else {
        throw GeneratorError.runtime("failed to create PNG destination at \(url.path)")
    }

    let properties: [CFString: Any] = [
        kCGImagePropertyDPIWidth: dpi,
        kCGImagePropertyDPIHeight: dpi,
    ]
    CGImageDestinationAddImage(destination, image, properties as CFDictionary)
    guard CGImageDestinationFinalize(destination) else {
        throw GeneratorError.runtime("failed to write PNG to \(url.path)")
    }
}

func run() -> Int32 {
    do {
        guard let layout = try parseArguments() else {
            return 0
        }

        let outputURL = URL(fileURLWithPath: layout.outputPath)
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("maskerade-dmg-bg-\(UUID().uuidString)", isDirectory: true)

        do {
            try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
            try FileManager.default.createDirectory(
                at: outputURL.deletingLastPathComponent(),
                withIntermediateDirectories: true
            )
        } catch {
            throw GeneratorError.runtime("failed to create directories: \(error.localizedDescription)")
        }
        defer {
            try? FileManager.default.removeItem(at: tempDir)
        }

        let image1x = try renderBackground(scale: 1.0, layout: layout)
        let image2x = try renderBackground(scale: 2.0, layout: layout)

        let png1xURL = tempDir.appendingPathComponent("background@1x.png")
        let png2xURL = tempDir.appendingPathComponent("background@2x.png")
        try writePNG(image1x, to: png1xURL, dpi: 72.0)
        try writePNG(image2x, to: png2xURL, dpi: 144.0)

        if let previewPNGPath = layout.previewPNGPath {
            let previewURL = URL(fileURLWithPath: previewPNGPath)
            do {
                try FileManager.default.createDirectory(
                    at: previewURL.deletingLastPathComponent(),
                    withIntermediateDirectories: true
                )
            } catch {
                throw GeneratorError.runtime("failed to create preview directory: \(error.localizedDescription)")
            }
            try writePNG(image2x, to: previewURL, dpi: 144.0)
        }

        if outputURL.pathExtension.lowercased() == "png" {
            try writePNG(image2x, to: outputURL, dpi: 144.0)
        } else {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/usr/bin/tiffutil")
            process.arguments = ["-cathidpicheck", png1xURL.path, png2xURL.path, "-out", outputURL.path]
            do {
                try process.run()
                process.waitUntilExit()
                if process.terminationStatus != 0 {
                    throw GeneratorError.runtime("tiffutil exited with status \(process.terminationStatus)")
                }
            } catch let err as GeneratorError {
                throw err
            } catch {
                throw GeneratorError.runtime("failed to run tiffutil: \(error.localizedDescription)")
            }
        }

        return 0
    } catch let err as GeneratorError {
        fputs("Error: \(err.message)\n", stderr)
        return err.exitCode
    } catch {
        fputs("Error: \(error.localizedDescription)\n", stderr)
        return 1
    }
}

exit(run())
