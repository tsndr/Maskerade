import SwiftUI

struct SourceWallpaperSection: View {
    var coordinator: WallpaperCoordinator
    var dismissAction: @MainActor () -> Void = {}

    var body: some View {
        let playlist = coordinator.activePlaylist
        let assets = coordinator.activeAssets

        VStack(alignment: .leading, spacing: 8) {
            if let display = selectedDisplay {
                selectedDisplayHeader(for: display)
            }

            PlaylistPreviewView(
                coordinator: coordinator,
                assets: assets,
                onChooseWallpapers: openWallpaperPicker
            )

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

                    if coordinator.selectedScope == .allDisplays, coordinator.canReset {
                        Button("Reset") {
                            coordinator.resetWallpapers()
                        }
                        .controlSize(.small)
                        .disabled(coordinator.isSyncing)
                        .help(
                            coordinator.hasBackup
                                ? "Restore original wallpapers and clear all selected images."
                                : "Clear all selected wallpapers."
                        )
                    }
                }
            }

            if assets.count > 1 {
                ShuffleControlsView(
                    coordinator: coordinator,
                    shuffle: playlist.shuffle
                )
            }
        }
    }

    private var selectedDisplay: DisplayProfile? {
        guard case let .display(uuid) = coordinator.selectedScope else { return nil }
        return coordinator.displays.first { $0.uuid == uuid }
    }

    private func selectedDisplayHeader(for display: DisplayProfile) -> some View {
        HStack(spacing: 6) {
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
        }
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
