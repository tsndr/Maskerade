import AppKit
import CoreGraphics
import SwiftUI
import XCTest
@testable import Maskerade

/// Opt-in screenshot generator invoked via `scripts/generate-popover-screenshots.sh`.
final class PopoverScreenshotGeneratorTests: XCTestCase {
    @MainActor
    func testGeneratePopoverScreenshots() throws {
        guard ProcessInfo.processInfo.environment["MASKERADE_GENERATE_SCREENSHOTS"] == "1" else {
            throw XCTSkip("Opt-in screenshot generator; run via make screenshots")
        }

        let suite = "dev.tsndr.maskerade.screenshot"
        let defaults = UserDefaults(suiteName: suite) ?? .standard
        defaults.removePersistentDomain(forName: suite)
        defer {
            defaults.removePersistentDomain(forName: suite)
        }

        let projectRoot = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let assetsDir = projectRoot.appendingPathComponent("docs/assets", isDirectory: true)
        let twilightURL = assetsDir.appendingPathComponent("twilight-waves-4k.png")
        let twilightImage = try XCTUnwrap(NSImage(contentsOf: twilightURL))

        let daylightImage = makeWaveWallpaper(
            size: NSSize(width: 480, height: 320),
            baseColors: [
                NSColor(red: 0.08, green: 0.24, blue: 0.56, alpha: 1),
                NSColor(red: 0.18, green: 0.54, blue: 0.84, alpha: 1),
                NSColor(red: 0.62, green: 0.86, blue: 0.96, alpha: 1),
            ],
            ribbonA: NSColor(red: 0.36, green: 0.78, blue: 0.96, alpha: 0.62),
            ribbonB: NSColor(red: 0.85, green: 0.95, blue: 1.0, alpha: 0.52),
            ribbonC: NSColor(red: 0.14, green: 0.32, blue: 0.72, alpha: 0.50)
        )
        let solarImage = makeWaveWallpaper(
            size: NSSize(width: 480, height: 320),
            baseColors: [
                NSColor(red: 0.16, green: 0.09, blue: 0.28, alpha: 1),
                NSColor(red: 0.76, green: 0.30, blue: 0.24, alpha: 1),
                NSColor(red: 0.98, green: 0.74, blue: 0.34, alpha: 1),
            ],
            ribbonA: NSColor(red: 0.96, green: 0.52, blue: 0.26, alpha: 0.65),
            ribbonB: NSColor(red: 1.0, green: 0.86, blue: 0.52, alpha: 0.55),
            ribbonC: NSColor(red: 0.38, green: 0.14, blue: 0.42, alpha: 0.55)
        )

        let coordinator = makeShowcaseCoordinator(
            twilight: twilightImage,
            daylight: daylightImage,
            solar: solarImage,
            userDefaults: defaults
        )

        try renderScreenshot(
            coordinator: coordinator,
            backgroundImage: twilightImage,
            appearance: NSAppearance(named: .darkAqua)!,
            isDark: true,
            outputURL: assetsDir.appendingPathComponent("popover-dark.png")
        )

        try renderScreenshot(
            coordinator: coordinator,
            backgroundImage: twilightImage,
            appearance: NSAppearance(named: .aqua)!,
            isDark: false,
            outputURL: assetsDir.appendingPathComponent("popover-light.png")
        )
    }

    @MainActor
    private func makeShowcaseCoordinator(
        twilight: NSImage,
        daylight: NSImage,
        solar: NSImage,
        userDefaults: UserDefaults
    ) -> WallpaperCoordinator {

        let builtIn = DisplayProfile(
            displayID: 1,
            uuid: "SCREENSHOT-BUILTIN",
            localizedName: "Built-in Retina Display",
            pixelWidth: 3456,
            pixelHeight: 2234,
            backingScaleFactor: 2.0,
            menuBarHeightPx: 74,
            isBuiltIn: true
        )
        let studio = DisplayProfile(
            displayID: 2,
            uuid: "SCREENSHOT-STUDIO",
            localizedName: "Studio Display",
            pixelWidth: 5120,
            pixelHeight: 2880,
            backingScaleFactor: 2.0,
            menuBarHeightPx: 50,
            isBuiltIn: false
        )

        return WallpaperCoordinator.makeShowcasePreview(
            displays: [builtIn, studio],
            defaultThumbnails: [
                ("twilight", "twilight-waves.jpg", twilight),
                ("daylight", "daylight-coast.jpg", daylight),
                ("solar", "solar-dusk.jpg", solar),
            ],
            customDisplayUUID: studio.uuid,
            customThumbnails: [
                ("solar", "solar-dusk.jpg", solar),
            ],
            userDefaults: userDefaults
        )
    }

    @MainActor
    private func renderScreenshot(
        coordinator: WallpaperCoordinator,
        backgroundImage: NSImage,
        appearance: NSAppearance,
        isDark: Bool,
        outputURL: URL
    ) throws {
        let canvasSize = NSSize(width: 560, height: 532)
        let canvasView = PopoverShowcaseCanvas(
            coordinator: coordinator,
            updateManager: .makePreview(),
            backgroundImage: backgroundImage,
            isDark: isDark,
            canvasSize: canvasSize
        )
        .frame(width: canvasSize.width, height: canvasSize.height)
        .environment(\.colorScheme, isDark ? .dark : .light)
        .environment(\.controlActiveState, .key)

        let hostingView = NSHostingView(rootView: canvasView)
        hostingView.frame = NSRect(origin: .zero, size: canvasSize)
        hostingView.appearance = appearance

        let window = KeyableWindow(
            contentRect: NSRect(origin: .zero, size: canvasSize),
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        window.isOpaque = false
        window.backgroundColor = .clear
        window.appearance = appearance
        window.contentView = hostingView
        window.orderFrontRegardless()
        window.layoutIfNeeded()
        hostingView.layoutSubtreeIfNeeded()

        RunLoop.main.run(until: Date().addingTimeInterval(0.15))
        defer { window.orderOut(nil) }

        let scale: CGFloat = 2.0
        let pixelWidth = Int(canvasSize.width * scale)
        let pixelHeight = Int(canvasSize.height * scale)
        let rep = try XCTUnwrap(
            NSBitmapImageRep(
                bitmapDataPlanes: nil,
                pixelsWide: pixelWidth,
                pixelsHigh: pixelHeight,
                bitsPerSample: 8,
                samplesPerPixel: 4,
                hasAlpha: true,
                isPlanar: false,
                colorSpaceName: .deviceRGB,
                bytesPerRow: 0,
                bitsPerPixel: 0
            )
        )
        rep.size = canvasSize

        hostingView.cacheDisplay(in: hostingView.bounds, to: rep)

        // Background test hosts render NSSwitch in inactive graphite; repaint enabled switches
        // with macOS's active accent blue so screenshots match interactive popover appearance.
        try paintActiveSwitches(in: hostingView, onto: rep, isDark: isDark)

        let pngData = try XCTUnwrap(rep.representation(using: .png, properties: [:]))
        try pngData.write(to: outputURL, options: .atomic)
    }

    @MainActor
    private func paintActiveSwitches(
        in rootView: NSView,
        onto rep: NSBitmapImageRep,
        isDark: Bool
    ) throws {
        let enabledSwitches = collectEnabledSwitches(in: rootView)
        XCTAssertFalse(enabledSwitches.isEmpty, "Expected at least one enabled NSSwitch in popover preview")
        let graphicsContext = try XCTUnwrap(NSGraphicsContext(bitmapImageRep: rep))

        // NSGraphicsContext(bitmapImageRep:) applies the 2x backing scale automatically,
        // so all drawing coordinates below are in points matching rootView.bounds.
        let cgContext = graphicsContext.cgContext
        let trackColor = isDark
            ? CGColor(red: 10.0 / 255.0, green: 132.0 / 255.0, blue: 1.0, alpha: 1.0)
            : CGColor(red: 0.0, green: 122.0 / 255.0, blue: 1.0, alpha: 1.0)
        let shadowColor = CGColor(red: 0, green: 0, blue: 0, alpha: isDark ? 0.28 : 0.22)

        for switchView in enabledSwitches {
            let rectInRoot = switchView.convert(switchView.bounds, to: rootView)
            let trackRect: CGRect
            if rootView.isFlipped {
                trackRect = CGRect(
                    x: rectInRoot.origin.x,
                    y: rootView.bounds.height - rectInRoot.maxY,
                    width: rectInRoot.width,
                    height: rectInRoot.height
                )
            } else {
                trackRect = rectInRoot
            }

            let pillWidth = min(trackRect.width, 44)
            let pillHeight = min(trackRect.height, 20)
            let pillRect = CGRect(
                x: (trackRect.midX - pillWidth / 2).rounded(),
                y: (trackRect.midY - pillHeight / 2).rounded(),
                width: pillWidth.rounded(),
                height: pillHeight.rounded()
            )
            let pillRadius = pillRect.height / 2
            let pillPath = CGPath(
                roundedRect: pillRect,
                cornerWidth: pillRadius,
                cornerHeight: pillRadius,
                transform: nil
            )

            cgContext.saveGState()
            cgContext.addPath(pillPath)
            cgContext.setFillColor(trackColor)
            cgContext.fillPath()

            let inset: CGFloat = 2
            let thumbHeight = pillRect.height - inset * 2
            let thumbWidth = min(pillRect.width - inset * 2, 26)
            let thumbRect = CGRect(
                x: pillRect.maxX - inset - thumbWidth,
                y: pillRect.minY + inset,
                width: thumbWidth,
                height: thumbHeight
            )
            let thumbRadius = thumbRect.height / 2
            let thumbPath = CGPath(
                roundedRect: thumbRect,
                cornerWidth: thumbRadius,
                cornerHeight: thumbRadius,
                transform: nil
            )

            cgContext.addPath(pillPath)
            cgContext.clip()
            cgContext.setShadow(
                offset: CGSize(width: 0, height: -1),
                blur: 2,
                color: shadowColor
            )
            cgContext.addPath(thumbPath)
            cgContext.setFillColor(CGColor(red: 1, green: 1, blue: 1, alpha: 1))
            cgContext.fillPath()
            cgContext.restoreGState()
        }
    }

    @MainActor
    private func collectEnabledSwitches(in view: NSView) -> [NSSwitch] {
        var result: [NSSwitch] = []
        if let switchView = view as? NSSwitch, switchView.state == .on {
            result.append(switchView)
        }
        for subview in view.subviews {
            result.append(contentsOf: collectEnabledSwitches(in: subview))
        }
        return result
    }

    private func makeWaveWallpaper(
        size: NSSize,
        baseColors: [NSColor],
        ribbonA: NSColor,
        ribbonB: NSColor,
        ribbonC: NSColor
    ) -> NSImage {
        let image = NSImage(size: size)
        image.lockFocus()
        let rect = NSRect(origin: .zero, size: size)
        if let gradient = NSGradient(colors: baseColors) {
            gradient.draw(in: rect, angle: 32)
        }

        let drawRibbon: (NSColor, CGFloat, CGFloat, CGFloat) -> Void = { color, yStart, yMid, yEnd in
            let path = NSBezierPath()
            path.move(to: NSPoint(x: -20, y: size.height * yStart))
            path.curve(
                to: NSPoint(x: size.width + 20, y: size.height * yEnd),
                controlPoint1: NSPoint(x: size.width * 0.32, y: size.height * (yMid + 0.28)),
                controlPoint2: NSPoint(x: size.width * 0.68, y: size.height * (yMid - 0.22))
            )
            path.line(to: NSPoint(x: size.width + 20, y: -20))
            path.line(to: NSPoint(x: -20, y: -20))
            path.close()
            color.setFill()
            path.fill()
        }

        drawRibbon(ribbonA, 0.72, 0.56, 0.84)
        drawRibbon(ribbonB, 0.44, 0.48, 0.66)
        drawRibbon(ribbonC, 0.24, 0.18, 0.40)

        image.unlockFocus()
        return image
    }
}

private final class KeyableWindow: NSWindow {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { true }
}

private struct PopoverShowcaseCanvas: View {
    private static let menuBarHeight: CGFloat = 28

    var coordinator: WallpaperCoordinator
    var updateManager: UpdateManager
    var backgroundImage: NSImage
    var isDark: Bool
    var canvasSize: NSSize

    private var wallpaperHeight: CGFloat {
        canvasSize.height - Self.menuBarHeight
    }

    var body: some View {
        ZStack(alignment: .top) {
            Color.black

            // Zoomed top-right view of a Mac display: only the top-right wallpaper corner
            // below the black menu bar is rounded; the left edge extends straight off-frame.
            Image(nsImage: backgroundImage)
                .resizable()
                .aspectRatio(contentMode: .fill)
                .frame(width: canvasSize.width, height: wallpaperHeight)
                .clipped()
                .clipShape(
                    UnevenRoundedRectangle(
                        topLeadingRadius: 0,
                        bottomLeadingRadius: 0,
                        bottomTrailingRadius: 0,
                        topTrailingRadius: 16.3,
                        style: .continuous
                    )
                )
                .padding(.top, Self.menuBarHeight)

            // Pure black macOS menu bar strip.
            HStack(spacing: 12) {
                Spacer()

                Image(systemName: "rectangle.topthird.inset.filled")
                    .font(.system(size: 13.5, weight: .medium))
                    .foregroundStyle(.white)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 3.5)
                    .background(
                        RoundedRectangle(cornerRadius: 5, style: .continuous)
                            .fill(Color.white.opacity(0.24))
                    )

                Image(systemName: "wifi")
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(.white)

                Image(systemName: "battery.100percent")
                    .font(.system(size: 14, weight: .regular))
                    .foregroundStyle(.white)

                Image(systemName: "magnifyingglass")
                    .font(.system(size: 12.5, weight: .semibold))
                    .foregroundStyle(.white)

                Image(systemName: "switch.2")
                    .font(.system(size: 12.5, weight: .medium))
                    .foregroundStyle(.white)

                Text("Sat 4:52 PM")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(.white)
            }
            .padding(.trailing, 14)
            .frame(width: canvasSize.width, height: Self.menuBarHeight)

            // Native-style frosted popover centered under the Maskerade menu bar icon.
            MenuBarView(coordinator: coordinator, updateManager: updateManager)
                .background {
                    ZStack {
                        Image(nsImage: backgroundImage)
                            .resizable()
                            .aspectRatio(contentMode: .fill)
                            .frame(width: canvasSize.width, height: wallpaperHeight)
                            .offset(x: -34, y: -8)
                            .blur(radius: 28)
                        (isDark
                            ? Color(red: 0.11, green: 0.11, blue: 0.13).opacity(0.76)
                            : Color(red: 0.94, green: 0.94, blue: 0.96).opacity(0.78))
                    }
                }
                .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 16, style: .continuous)
                        .strokeBorder(
                            isDark ? Color.white.opacity(0.18) : Color.white.opacity(0.55),
                            lineWidth: 1
                        )
                )
                .shadow(color: Color.black.opacity(isDark ? 0.50 : 0.24), radius: 24, x: 0, y: 12)
                .offset(x: 34, y: 36)
        }
        .frame(width: canvasSize.width, height: canvasSize.height)
        .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
    }
}
