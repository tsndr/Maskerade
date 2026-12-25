import SwiftUI

struct SourceWallpaperSection: View {
    private static let scopeHeaderHeight: CGFloat = 18
    private static let previewAreaHeight: CGFloat = 112

    var coordinator: WallpaperCoordinator
    var dismissAction: @MainActor () -> Void = {}

    var body: some View {
        let playlist = coordinator.activePlaylist
        let assets = coordinator.activeAssets

        VStack(alignment: .leading, spacing: 8) {
            if showsScopeHeader {
                scopeHeader
            }

            previewArea(assets: assets, shuffle: playlist.shuffle)

            HStack(spacing: 8) {
                VStack(alignment: .leading, spacing: 1) {
                    Text(titleText(for: assets))
                        .font(.callout.weight(.medium))
                        .lineLimit(1)
                        .truncationMode(.middle)
                    if coordinator.isSyncing {
                        Text("Updating wallpapers…")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }

                Spacer(minLength: 4)

                HStack(spacing: 6) {
                    if !assets.isEmpty {
                        Button {
                            openWallpaperPicker(append: true)
                        } label: {
                            Image(systemName: "plus")
                        }
                        .controlSize(.small)
                        .disabled(coordinator.isSyncing)
                        .help("Add wallpapers to shuffle on this target.")
                        .accessibilityLabel("Add wallpapers")
                    }

                    Button("Choose…") {
                        openWallpaperPicker(append: false)
                    }
                    .controlSize(.small)
                    .disabled(coordinator.isSyncing)
                }
            }
        }
    }

    private var selectedDisplay: DisplayProfile? {
        guard case let .display(uuid) = coordinator.selectedScope else { return nil }
        return coordinator.displays.first { $0.uuid == uuid }
    }

    // Reserve the scope header whenever displays can be selected so switching scopes does not shift layout.
    private var showsScopeHeader: Bool {
        coordinator.displays.count > 1
            || selectedDisplay != nil
            || coordinator.displays.contains { coordinator.hasOverride(for: $0.uuid) }
    }

    @ViewBuilder
    private func previewArea(assets: [SourceWallpaper], shuffle: ShuffleSettings) -> some View {
        Group {
            if assets.count > 1 {
                VStack(alignment: .leading, spacing: 8) {
                    PlaylistPreviewView(
                        coordinator: coordinator,
                        assets: assets,
                        onChooseWallpapers: openWallpaperPicker
                    )
                    ShuffleControlsView(
                        coordinator: coordinator,
                        shuffle: shuffle
                    )
                }
            } else {
                PlaylistPreviewView(
                    coordinator: coordinator,
                    assets: assets,
                    onChooseWallpapers: openWallpaperPicker
                )
            }
        }
        .frame(height: Self.previewAreaHeight)
    }

    private var scopeHeader: some View {
        HStack(spacing: 6) {
            if let display = selectedDisplay {
                Image(systemName: display.isBuiltIn ? "laptopcomputer" : "display")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .accessibilityHidden(true)
                Text(display.localizedName)
                    .font(.caption.weight(.semibold))
                    .lineLimit(1)
                Spacer(minLength: 4)
                if coordinator.isSelectedDisplayOverridden {
                    Button("Use Default") {
                        coordinator.useDefaultForDisplay(display.uuid)
                    }
                    .buttonStyle(.link)
                    .font(.caption)
                    .disabled(coordinator.isSyncing)
                } else {
                    Text("Using Default")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
            } else {
                Image(systemName: "rectangle.on.rectangle")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .accessibilityHidden(true)
                Text("All Displays")
                    .font(.caption.weight(.semibold))
                    .lineLimit(1)
                Spacer(minLength: 4)
                Text("Shared Default")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
        }
        .frame(height: Self.scopeHeaderHeight)
    }

    private func titleText(for assets: [SourceWallpaper]) -> String {
        if assets.count > 1 {
            return "\(assets.count) wallpapers"
        }
        return assets.first?.originalFileName ?? "No wallpaper selected"
    }

    private func openWallpaperPicker(append: Bool) {
        coordinator.chooseWallpapers(append: append, for: coordinator.selectedScope) {
            dismissAction()
        }
    }
}
