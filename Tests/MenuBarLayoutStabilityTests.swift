import AppKit
import SwiftUI
import XCTest
@testable import Maskerade

@MainActor
final class MenuBarLayoutStabilityTests: XCTestCase {
    private var userDefaults: UserDefaults!
    private var suiteName: String!

    override func setUp() {
        super.setUp()
        suiteName = "dev.tsndr.maskerade.layout-stability.\(UUID().uuidString)"
        userDefaults = UserDefaults(suiteName: suiteName)!
        userDefaults.removePersistentDomain(forName: suiteName)
    }

    override func tearDown() {
        userDefaults.removePersistentDomain(forName: suiteName)
        userDefaults = nil
        suiteName = nil
        super.tearDown()
    }

    func testSelectingDisplaysDoesNotChangePopoverFittingSize() {
        let builtIn = makeDisplay(id: 1, uuid: "BUILTIN", name: "Built-in Retina Display", isBuiltIn: true)
        let studio = makeDisplay(id: 2, uuid: "STUDIO", name: "Studio Display", isBuiltIn: false)
        let ultrawide = makeDisplay(id: 3, uuid: "ULTRAWIDE", name: "UltraWide Monitor", isBuiltIn: false)

        let assets = [
            makeAsset(id: "a1", name: "twilight.jpg"),
            makeAsset(id: "a2", name: "daylight.jpg"),
            makeAsset(id: "a3", name: "solar.jpg"),
            makeAsset(id: "a4", name: "portrait.jpg"),
        ]
        let thumbnails: [String: NSImage] = [
            "a1": makeSolidImage(width: 640, height: 360),
            "a2": makeSolidImage(width: 640, height: 360),
            "a3": makeSolidImage(width: 1200, height: 300),
            "a4": makeSolidImage(width: 240, height: 600),
        ]

        let library = WallpaperLibrary(
            assets: Dictionary(uniqueKeysWithValues: assets.map { ($0.sha256Prefix, $0) }),
            defaultPlaylist: WallpaperPlaylist(assetIDs: ["a1", "a2", "a3"]),
            displayOverrides: [
                studio.uuid: WallpaperPlaylist(assetIDs: ["a3"]),
                ultrawide.uuid: WallpaperPlaylist(assetIDs: ["a4"]),
            ]
        )

        let coordinator = WallpaperCoordinator(userDefaults: userDefaults)
        coordinator.applyPreviewState(
            library: library,
            displays: [builtIn, studio, ultrawide],
            displayStates: [
                builtIn.uuid: .applied(wasUpscaled: false),
                studio.uuid: .applied(wasUpscaled: false),
                ultrawide.uuid: .applied(wasUpscaled: false),
            ],
            thumbnails: thumbnails,
            launchAtLogin: true
        )

        let hostingView = makeHostingView(coordinator: coordinator)
        let sourceHostingView = NSHostingView(
            rootView: SourceWallpaperSection(coordinator: coordinator).frame(width: 276)
        )
        sourceHostingView.sizingOptions = [.intrinsicContentSize]

        coordinator.selectScope(.allDisplays)
        let allDisplaysSize = measureSize(hostingView)
        let allDisplaysSourceSize = measureSize(sourceHostingView)

        coordinator.selectScope(.display(uuid: builtIn.uuid))
        let defaultInheritedSize = measureSize(hostingView)
        let defaultInheritedSourceSize = measureSize(sourceHostingView)

        coordinator.selectScope(.display(uuid: studio.uuid))
        let singleCustomWideSize = measureSize(hostingView)
        let singleCustomWideSourceSize = measureSize(sourceHostingView)

        coordinator.selectScope(.display(uuid: ultrawide.uuid))
        let singleCustomPortraitSize = measureSize(hostingView)
        let singleCustomPortraitSourceSize = measureSize(sourceHostingView)

        XCTAssertEqual(defaultInheritedSize.width, allDisplaysSize.width, accuracy: 0.25)
        XCTAssertEqual(defaultInheritedSize.height, allDisplaysSize.height, accuracy: 0.25)
        XCTAssertEqual(defaultInheritedSourceSize.height, allDisplaysSourceSize.height, accuracy: 0.25)

        XCTAssertEqual(singleCustomWideSize.width, allDisplaysSize.width, accuracy: 0.25)
        XCTAssertEqual(singleCustomWideSize.height, allDisplaysSize.height, accuracy: 0.25)
        XCTAssertEqual(singleCustomWideSourceSize.height, allDisplaysSourceSize.height, accuracy: 0.25)

        XCTAssertEqual(singleCustomPortraitSize.width, allDisplaysSize.width, accuracy: 0.25)
        XCTAssertEqual(singleCustomPortraitSize.height, allDisplaysSize.height, accuracy: 0.25)
        XCTAssertEqual(singleCustomPortraitSourceSize.height, allDisplaysSourceSize.height, accuracy: 0.25)

        let shuffleHosting = NSHostingView(
            rootView: ShuffleControlsView(coordinator: coordinator, shuffle: ShuffleSettings())
                .frame(width: 276)
        )
        shuffleHosting.sizingOptions = [.intrinsicContentSize]
        shuffleHosting.layoutSubtreeIfNeeded()
        // Multi-image strip has 60 pt tiles and 8 pt spacing above shuffle controls inside the 112 pt preview area.
        XCTAssertLessThanOrEqual(shuffleHosting.fittingSize.height, 36)
    }

    func testSelectingBetweenEmptyDefaultAndCustomDisplayKeepsSameFittingSize() {
        let builtIn = makeDisplay(id: 1, uuid: "BUILTIN", name: "Built-in Retina Display", isBuiltIn: true)
        let studio = makeDisplay(id: 2, uuid: "STUDIO", name: "Studio Display", isBuiltIn: false)

        let a1 = makeAsset(id: "a1", name: "one.jpg")
        let a2 = makeAsset(id: "a2", name: "two.jpg")
        let library = WallpaperLibrary(
            assets: [a1.sha256Prefix: a1, a2.sha256Prefix: a2],
            defaultPlaylist: .empty,
            displayOverrides: [
                studio.uuid: WallpaperPlaylist(assetIDs: [a1.sha256Prefix, a2.sha256Prefix]),
            ]
        )

        let coordinator = WallpaperCoordinator(userDefaults: userDefaults)
        coordinator.applyPreviewState(
            library: library,
            displays: [builtIn, studio],
            displayStates: [
                builtIn.uuid: .idle,
                studio.uuid: .applied(wasUpscaled: false),
            ],
            thumbnails: [
                a1.sha256Prefix: makeSolidImage(width: 400, height: 250),
                a2.sha256Prefix: makeSolidImage(width: 400, height: 250),
            ],
            launchAtLogin: false
        )

        let hostingView = makeHostingView(coordinator: coordinator)

        coordinator.selectScope(.allDisplays)
        let emptyDefaultSize = measureSize(hostingView)

        coordinator.selectScope(.display(uuid: builtIn.uuid))
        let emptyDisplaySize = measureSize(hostingView)

        coordinator.selectScope(.display(uuid: studio.uuid))
        let multiCustomSize = measureSize(hostingView)

        XCTAssertEqual(emptyDisplaySize.width, emptyDefaultSize.width, accuracy: 0.25)
        XCTAssertEqual(emptyDisplaySize.height, emptyDefaultSize.height, accuracy: 0.25)
        XCTAssertEqual(multiCustomSize.width, emptyDefaultSize.width, accuracy: 0.25)
        XCTAssertEqual(multiCustomSize.height, emptyDefaultSize.height, accuracy: 0.25)
    }

    func testSingleDisplayWithOverrideKeepsSameFittingSizeWhenTogglingScope() {
        let builtIn = makeDisplay(id: 1, uuid: "BUILTIN", name: "Built-in Retina Display", isBuiltIn: true)
        let a1 = makeAsset(id: "a1", name: "default.jpg")
        let a2 = makeAsset(id: "a2", name: "custom1.jpg")
        let a3 = makeAsset(id: "a3", name: "custom2.jpg")
        let library = WallpaperLibrary(
            assets: [a1.sha256Prefix: a1, a2.sha256Prefix: a2, a3.sha256Prefix: a3],
            defaultPlaylist: WallpaperPlaylist(assetIDs: [a1.sha256Prefix]),
            displayOverrides: [
                builtIn.uuid: WallpaperPlaylist(assetIDs: [a2.sha256Prefix, a3.sha256Prefix]),
            ]
        )

        let coordinator = WallpaperCoordinator(userDefaults: userDefaults)
        coordinator.applyPreviewState(
            library: library,
            displays: [builtIn],
            displayStates: [builtIn.uuid: .applied(wasUpscaled: false)],
            thumbnails: [
                a1.sha256Prefix: makeSolidImage(width: 400, height: 250),
                a2.sha256Prefix: makeSolidImage(width: 400, height: 250),
                a3.sha256Prefix: makeSolidImage(width: 400, height: 250),
            ],
            launchAtLogin: false
        )

        let hostingView = makeHostingView(coordinator: coordinator)

        coordinator.selectScope(.allDisplays)
        let defaultScopeSize = measureSize(hostingView)

        coordinator.toggleDisplayScope(builtIn.uuid)
        let customScopeSize = measureSize(hostingView)

        XCTAssertEqual(customScopeSize.width, defaultScopeSize.width, accuracy: 0.25)
        XCTAssertEqual(customScopeSize.height, defaultScopeSize.height, accuracy: 0.25)
    }

    func testVersionLabelPreservesFittingSizeAndHidesWhenNil() throws {
        let builtIn = makeDisplay(id: 1, uuid: "BUILTIN", name: "Built-in Retina Display", isBuiltIn: true)
        let asset = makeAsset(id: "a1", name: "wallpaper.jpg")
        let library = WallpaperLibrary(
            assets: [asset.sha256Prefix: asset],
            defaultPlaylist: WallpaperPlaylist(assetIDs: [asset.sha256Prefix])
        )

        let coordinator = WallpaperCoordinator(userDefaults: userDefaults)
        coordinator.applyPreviewState(
            library: library,
            displays: [builtIn],
            displayStates: [builtIn.uuid: .applied(wasUpscaled: false)],
            thumbnails: [asset.sha256Prefix: makeSolidImage(width: 400, height: 250)],
            launchAtLogin: true
        )
        XCTAssertTrue(coordinator.canReset)

        let defaultView = makeHostingView(coordinator: coordinator)
        let hiddenView = makeHostingView(coordinator: coordinator, versionLabel: nil)
        let releaseView = makeHostingView(coordinator: coordinator, versionLabel: "v1.4.5")
        let longVersionView = makeHostingView(coordinator: coordinator, versionLabel: "v10.20.30")

        let defaultSize = measureSize(defaultView)
        let hiddenSize = measureSize(hiddenView)
        let releaseSize = measureSize(releaseView)
        let longVersionSize = measureSize(longVersionView)

        XCTAssertEqual(defaultSize.width, hiddenSize.width, accuracy: 0.25)
        XCTAssertEqual(defaultSize.height, hiddenSize.height, accuracy: 0.25)
        XCTAssertEqual(releaseSize.width, hiddenSize.width, accuracy: 0.25)
        XCTAssertEqual(releaseSize.height, hiddenSize.height, accuracy: 0.25)
        XCTAssertEqual(longVersionSize.width, hiddenSize.width, accuracy: 0.25)
        XCTAssertEqual(longVersionSize.height, hiddenSize.height, accuracy: 0.25)

        let defaultBitmap = try renderBitmap(for: defaultView, size: defaultSize)
        let hiddenBitmap = try renderBitmap(for: hiddenView, size: hiddenSize)
        let releaseBitmap = try renderBitmap(for: releaseView, size: releaseSize)

        // Default local build (0.0.0) renders identically to explicitly hiding the version label.
        XCTAssertTrue(
            differingBoundingBox(between: defaultBitmap, and: hiddenBitmap).isNull,
            "Expected default local build to match hidden version label pixel-for-pixel"
        )

        // A release version renders in the bottom footer row to the left of the trailing Quit button.
        let diffRect = differingBoundingBox(between: hiddenBitmap, and: releaseBitmap)
        XCTAssertFalse(diffRect.isNull, "Expected release version label to draw visible pixels")
        XCTAssertGreaterThan(diffRect.width, 10)
        XCTAssertGreaterThan(diffRect.height, 4)
        // Footer row sits near the bottom (in top-down bitmap coordinates) and label sits left of Quit (~44 pt wide + 14 pt padding).
        XCTAssertGreaterThan(diffRect.minY, releaseSize.height - 40)
        XCTAssertGreaterThan(diffRect.minX, releaseSize.width * 0.45)
        XCTAssertLessThan(diffRect.maxX, releaseSize.width - 50)
    }

    private func makeHostingView(
        coordinator: WallpaperCoordinator,
        versionLabel: String? = AppVersionInfo.displayVersion()
    ) -> NSHostingView<MenuBarView> {
        let view = MenuBarView(
            coordinator: coordinator,
            updateManager: .makePreview(),
            versionLabel: versionLabel
        )
        let hostingView = NSHostingView(rootView: view)
        hostingView.sizingOptions = [.intrinsicContentSize]
        return hostingView
    }

    private func renderBitmap<V: View>(
        for hostingView: NSHostingView<V>,
        size: CGSize
    ) throws -> NSBitmapImageRep {
        let window = NSWindow(
            contentRect: NSRect(origin: .zero, size: size),
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        window.isOpaque = false
        window.backgroundColor = .clear
        window.appearance = NSAppearance(named: .darkAqua)
        window.contentView = hostingView
        hostingView.appearance = window.appearance
        hostingView.frame = NSRect(origin: .zero, size: size)
        window.orderBack(nil)
        window.layoutIfNeeded()
        hostingView.layoutSubtreeIfNeeded()
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        defer { window.orderOut(nil) }

        let scale: CGFloat = 2.0
        let rep = try XCTUnwrap(
            NSBitmapImageRep(
                bitmapDataPlanes: nil,
                pixelsWide: Int(ceil(size.width * scale)),
                pixelsHigh: Int(ceil(size.height * scale)),
                bitsPerSample: 8,
                samplesPerPixel: 4,
                hasAlpha: true,
                isPlanar: false,
                colorSpaceName: .deviceRGB,
                bytesPerRow: 0,
                bitsPerPixel: 0
            )
        )
        rep.size = size
        hostingView.cacheDisplay(in: hostingView.bounds, to: rep)
        return rep
    }

    /// Returns the bounding box (in points, top-down) of pixels that differ between two same-sized bitmaps.
    private func differingBoundingBox(
        between lhs: NSBitmapImageRep,
        and rhs: NSBitmapImageRep
    ) -> CGRect {
        guard lhs.pixelsWide == rhs.pixelsWide,
              lhs.pixelsHigh == rhs.pixelsHigh,
              let lhsData = lhs.bitmapData,
              let rhsData = rhs.bitmapData
        else {
            return CGRect(origin: .zero, size: lhs.size)
        }

        let width = lhs.pixelsWide
        let height = lhs.pixelsHigh
        let lhsStride = lhs.bytesPerRow
        let rhsStride = rhs.bytesPerRow
        let scaleX = lhs.size.width / CGFloat(width)
        let scaleY = lhs.size.height / CGFloat(height)

        var minX = width
        var minY = height
        var maxX = -1
        var maxY = -1

        for y in 0..<height {
            let lhsRow = lhsData.advanced(by: y * lhsStride)
            let rhsRow = rhsData.advanced(by: y * rhsStride)
            for x in 0..<width {
                let offset = x * 4
                if lhsRow[offset] != rhsRow[offset]
                    || lhsRow[offset + 1] != rhsRow[offset + 1]
                    || lhsRow[offset + 2] != rhsRow[offset + 2]
                    || lhsRow[offset + 3] != rhsRow[offset + 3]
                {
                    if x < minX { minX = x }
                    if y < minY { minY = y }
                    if x > maxX { maxX = x }
                    if y > maxY { maxY = y }
                }
            }
        }

        guard maxX >= minX, maxY >= minY else { return .null }
        return CGRect(
            x: CGFloat(minX) * scaleX,
            y: CGFloat(minY) * scaleY,
            width: CGFloat(maxX - minX + 1) * scaleX,
            height: CGFloat(maxY - minY + 1) * scaleY
        )
    }

    private func measureSize<V: View>(_ hostingView: NSHostingView<V>) -> CGSize {
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        hostingView.layoutSubtreeIfNeeded()
        return hostingView.fittingSize
    }

    private func makeDisplay(id: UInt32, uuid: String, name: String, isBuiltIn: Bool) -> DisplayProfile {
        DisplayProfile(
            displayID: id,
            uuid: uuid,
            localizedName: name,
            pixelWidth: 3456,
            pixelHeight: 2234,
            backingScaleFactor: 2.0,
            menuBarHeightPx: 74,
            isBuiltIn: isBuiltIn
        )
    }

    private func makeAsset(id: String, name: String) -> SourceWallpaper {
        SourceWallpaper(
            storedURL: URL(fileURLWithPath: "/tmp/\(name)"),
            originalFileName: name,
            originalPath: "/Pictures/\(name)",
            sha256Prefix: id,
            outputExtension: "jpg"
        )
    }

    private func makeSolidImage(width: CGFloat, height: CGFloat) -> NSImage {
        let image = NSImage(size: NSSize(width: width, height: height))
        image.lockFocus()
        NSColor.systemBlue.setFill()
        NSBezierPath.fill(NSRect(x: 0, y: 0, width: width, height: height))
        image.unlockFocus()
        return image
    }
}
