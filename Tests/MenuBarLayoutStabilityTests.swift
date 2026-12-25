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

    private func makeHostingView(coordinator: WallpaperCoordinator) -> NSHostingView<MenuBarView> {
        let view = MenuBarView(coordinator: coordinator, updateManager: .makePreview())
        let hostingView = NSHostingView(rootView: view)
        hostingView.sizingOptions = [.intrinsicContentSize]
        return hostingView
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
