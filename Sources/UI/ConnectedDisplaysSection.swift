import SwiftUI

struct ConnectedDisplaysSection: View {
    var coordinator: WallpaperCoordinator

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text("Connected Displays")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
                Spacer()
                if coordinator.displays.count > 1 {
                    Text("Click to customize")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
            }

            if coordinator.displays.isEmpty {
                Text("No displays detected")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            } else if coordinator.displays.count > 4 {
                ScrollView(.vertical, showsIndicators: true) {
                    displaysList
                }
                .frame(maxHeight: 220)
            } else {
                displaysList
            }
        }
    }

    private var displaysList: some View {
        VStack(spacing: 4) {
            if coordinator.displays.count > 1 {
                AllDisplaysRow(coordinator: coordinator)
            }
            ForEach(coordinator.displays) { display in
                DisplayRow(coordinator: coordinator, display: display)
            }
        }
    }
}

private struct SelectableScopeRow<Content: View>: View {
    let isSelected: Bool
    var isDropTargeted: Bool = false
    let action: (@MainActor @Sendable () -> Void)?
    @ViewBuilder let content: () -> Content

    var body: some View {
        if let action {
            Button(action: action) {
                styledRow
            }
            .buttonStyle(.plain)
            .accessibilityAddTraits(isSelected ? .isSelected : [])
        } else {
            styledRow
        }
    }

    private var styledRow: some View {
        content()
            .padding(.horizontal, 6)
            .padding(.vertical, 4)
            .contentShape(Rectangle())
            .background(
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .fill(
                        isDropTargeted
                            ? Color.accentColor.opacity(0.22)
                            : (isSelected ? Color.accentColor.opacity(0.14) : Color.clear)
                    )
            )
            .overlay(
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .strokeBorder(
                        isDropTargeted ? Color.accentColor : Color.clear,
                        lineWidth: 1.5
                    )
            )
    }
}

private struct AllDisplaysRow: View {
    var coordinator: WallpaperCoordinator

    var body: some View {
        let isSelected = coordinator.selectedScope == .allDisplays
        let defaultCount = coordinator.library.defaultPlaylist.assetIDs.count

        SelectableScopeRow(isSelected: isSelected) {
            coordinator.selectScope(.allDisplays)
        } content: {
            HStack(spacing: 8) {
                Image(systemName: "rectangle.on.rectangle")
                    .font(.body)
                    .foregroundStyle(isSelected ? Color.accentColor : .secondary)
                    .frame(width: 18)
                    .accessibilityHidden(true)

                VStack(alignment: .leading, spacing: 1) {
                    Text("All Displays")
                        .font(.callout.weight(isSelected ? .medium : .regular))
                        .lineLimit(1)
                    Text(
                        defaultCount == 0
                            ? "Shared default"
                            : "Shared default · \(defaultCount) \(defaultCount == 1 ? "image" : "images")"
                    )
                    .font(.caption)
                    .foregroundStyle(.secondary)
                }

                Spacer(minLength: 4)
            }
        }
    }
}

private struct DisplayRow: View {
    var coordinator: WallpaperCoordinator
    let display: DisplayProfile
    @State private var isDropTargeted = false

    var body: some View {
        let isSelected = coordinator.selectedScope == .display(uuid: display.uuid)
        let isOverridden = coordinator.hasOverride(for: display.uuid)
        let imageCount = coordinator.effectiveAssetCount(for: display.uuid)
        let state = coordinator.displayStates[display.uuid] ?? .idle
        let isInteractive = coordinator.displays.count > 1 || isOverridden

        SelectableScopeRow(
            isSelected: isSelected,
            isDropTargeted: isDropTargeted,
            action: isInteractive ? { @MainActor @Sendable in coordinator.toggleDisplayScope(display.uuid) } : nil
        ) {
            HStack(spacing: 8) {
                Image(systemName: display.isBuiltIn ? "laptopcomputer" : "display")
                    .font(.body)
                    .foregroundStyle(isSelected ? Color.accentColor : .secondary)
                    .frame(width: 18)
                    .accessibilityHidden(true)

                VStack(alignment: .leading, spacing: 1) {
                    HStack(spacing: 5) {
                        Text(display.localizedName)
                            .font(.callout.weight(isSelected ? .medium : .regular))
                            .lineLimit(1)

                        if isOverridden {
                            Text(imageCount > 1 ? "Custom · \(imageCount)" : "Custom")
                                .font(.caption2.weight(.medium))
                                .foregroundStyle(Color.accentColor)
                                .padding(.horizontal, 5)
                                .padding(.vertical, 1)
                                .background(Color.accentColor.opacity(0.12), in: Capsule())
                        } else if imageCount > 1 {
                            Image(systemName: "shuffle")
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                                .accessibilityLabel("Shuffling \(imageCount) wallpapers")
                        }
                    }

                    Text(display.geometrySummary)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .monospacedDigit()

                    if case let .failed(reason) = state {
                        Text(reason)
                            .font(.caption2)
                            .foregroundStyle(.red)
                            .lineLimit(2)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }

                Spacer(minLength: 4)

                DisplayStatusIndicator(state: state)
            }
        }
        .dropDestination(for: URL.self) { items, _ in
            let accepted = WallpaperDropHandler.handleDrop(
                urls: items,
                coordinator: coordinator,
                scope: .display(uuid: display.uuid),
                append: false
            )
            if accepted {
                coordinator.selectScope(.display(uuid: display.uuid))
            }
            return accepted
        } isTargeted: { targeted in
            isDropTargeted = targeted
        }
    }
}

private struct DisplayStatusIndicator: View {
    let state: DisplaySyncState

    var body: some View {
        switch state {
        case .idle:
            EmptyView()
        case .rendering:
            ProgressView()
                .controlSize(.small)
                .accessibilityLabel("Updating wallpaper")
        case let .applied(wasUpscaled):
            if wasUpscaled {
                Image(systemName: "exclamationmark.triangle.fill")
                    .foregroundStyle(.orange)
                    .help("At least one source image was smaller than this display and was upscaled.")
                    .accessibilityLabel("Wallpaper applied, upscaled from smaller source image")
            } else {
                Image(systemName: "checkmark.circle.fill")
                    .foregroundStyle(.green)
                    .help("Masked wallpaper applied.")
                    .accessibilityLabel("Masked wallpaper applied")
            }
        case let .failed(reason):
            Image(systemName: "xmark.circle.fill")
                .foregroundStyle(.red)
                .help(reason)
                .accessibilityLabel("Failed: \(reason)")
        }
    }
}
