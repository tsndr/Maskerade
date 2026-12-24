#if DEBUG
import AppKit
import Foundation
import ServiceManagement

private struct PreviewDisplayInspector: DisplayInspecting {
    let previewDisplays: [DisplayProfile]
    var isMenuBarAutoHiddenOnDesktop: Bool { false }
    func connectedDisplays() -> [DisplayProfile] { previewDisplays }
    func screen(for uuid: String) -> NSScreen? { nil }
}

private struct PreviewLoginItemManager: LoginItemManaging {
    var status: SMAppService.Status { .enabled }
    var isEnabled: Bool { true }
    var requiresApproval: Bool { false }
    func setEnabled(_ enabled: Bool) throws {}
    func openSystemSettings() {}
}

extension WallpaperCoordinator {
    static func makePreview(
        previewImage: NSImage?,
        fileName: String = "twilight-waves.jpg",
        displays: [DisplayProfile] = [
            DisplayProfile(
                displayID: 1,
                uuid: "PREVIEW-BUILTIN",
                localizedName: "Built-in Retina Display",
                pixelWidth: 3456,
                pixelHeight: 2234,
                backingScaleFactor: 2.0,
                menuBarHeightPx: 74,
                isBuiltIn: true
            ),
            DisplayProfile(
                displayID: 2,
                uuid: "PREVIEW-EXTERNAL",
                localizedName: "Studio Display",
                pixelWidth: 5120,
                pixelHeight: 2880,
                backingScaleFactor: 2.0,
                menuBarHeightPx: 50,
                isBuiltIn: false
            ),
        ]
    ) -> WallpaperCoordinator {
        let suite = "dev.tsndr.maskerade.preview"
        let defaults = UserDefaults(suiteName: suite) ?? .standard
        defaults.removePersistentDomain(forName: suite)

        let coordinator = WallpaperCoordinator(userDefaults: defaults)
        let previewAsset = SourceWallpaper(
            storedURL: URL(fileURLWithPath: "/tmp/\(fileName)"),
            originalFileName: fileName,
            originalPath: "/Pictures/Wallpapers/\(fileName)",
            sha256Prefix: "preview",
            outputExtension: "jpg"
        )
        let library = WallpaperLibrary(
            assets: [previewAsset.sha256Prefix: previewAsset],
            defaultPlaylist: WallpaperPlaylist(assetIDs: [previewAsset.sha256Prefix])
        )
        let previewThumbnails: [String: NSImage] = previewImage.map { [previewAsset.sha256Prefix: $0] } ?? [:]
        let states = Dictionary(
            displays.map { ($0.uuid, DisplaySyncState.applied(wasUpscaled: false)) },
            uniquingKeysWith: { first, _ in first }
        )

        coordinator.applyPreviewState(
            library: library,
            displays: displays,
            displayStates: states,
            thumbnails: previewThumbnails,
            launchAtLogin: true
        )
        return coordinator
    }

    static func makeShowcasePreview(
        displays: [DisplayProfile],
        defaultThumbnails: [(id: String, fileName: String, image: NSImage)],
        customDisplayUUID: String?,
        customThumbnails: [(id: String, fileName: String, image: NSImage)],
        userDefaults: UserDefaults
    ) -> WallpaperCoordinator {
        let coordinator = WallpaperCoordinator(
            displayInspector: PreviewDisplayInspector(previewDisplays: displays),
            loginItemManager: PreviewLoginItemManager(),
            userDefaults: userDefaults
        )
        var assets: [String: SourceWallpaper] = [:]
        var defaultIDs: [String] = []
        var previewThumbnails: [String: NSImage] = [:]

        for item in defaultThumbnails {
            let asset = SourceWallpaper(
                storedURL: URL(fileURLWithPath: "/tmp/\(item.fileName)"),
                originalFileName: item.fileName,
                originalPath: "/Pictures/Wallpapers/\(item.fileName)",
                sha256Prefix: item.id,
                outputExtension: "jpg"
            )
            assets[item.id] = asset
            defaultIDs.append(item.id)
            previewThumbnails[item.id] = item.image
        }

        var overrides: [String: WallpaperPlaylist] = [:]
        if let customDisplayUUID, !customThumbnails.isEmpty {
            var customIDs: [String] = []
            for item in customThumbnails {
                let asset = SourceWallpaper(
                    storedURL: URL(fileURLWithPath: "/tmp/\(item.fileName)"),
                    originalFileName: item.fileName,
                    originalPath: "/Pictures/Wallpapers/\(item.fileName)",
                    sha256Prefix: item.id,
                    outputExtension: "jpg"
                )
                assets[item.id] = asset
                customIDs.append(item.id)
                previewThumbnails[item.id] = item.image
            }
            overrides[customDisplayUUID] = WallpaperPlaylist(
                assetIDs: customIDs,
                shuffle: ShuffleSettings(interval: .every30Minutes, order: .random)
            )
        }

        let library = WallpaperLibrary(
            assets: assets,
            defaultPlaylist: WallpaperPlaylist(
                assetIDs: defaultIDs,
                shuffle: ShuffleSettings(interval: .every30Minutes, order: .random)
            ),
            displayOverrides: overrides
        )
        let states = Dictionary(
            displays.map { ($0.uuid, DisplaySyncState.applied(wasUpscaled: false)) },
            uniquingKeysWith: { first, _ in first }
        )

        coordinator.applyPreviewState(
            library: library,
            displays: displays,
            displayStates: states,
            thumbnails: previewThumbnails,
            launchAtLogin: true
        )
        return coordinator
    }
}
#endif
