import AppKit
import SwiftUI
import UniformTypeIdentifiers

struct MenuBarView: View {
    @Bindable var coordinator: WallpaperCoordinator
    var updateManager: UpdateManager
    @Environment(\.dismiss) private var dismiss
    @State private var isDropTargeted = false
    @State private var dropTargetedDisplayUUID: String?
    @State private var hoveredAssetID: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            sourceWallpaperSection

            Divider()

            displaysSection

            if let message = coordinator.statusMessage {
                statusBanner(message)
            }

            if updateManager.state != .idle {
                updateBanner
            }

            Divider()

            footerSection
        }
        .padding(14)
        .frame(width: 304)
        .background(MenuBarWindowCenteringView().frame(width: 0, height: 0).allowsHitTesting(false))
        .onAppear {
            coordinator.refreshPopoverState()
            updateManager.checkIfInvokedIntervalElapsed()
        }
    }

    private var selectedDisplay: DisplayProfile? {
        guard case let .display(uuid) = coordinator.selectedScope else { return nil }
        return coordinator.displays.first { $0.uuid == uuid }
    }

    private var previewPickerAccessibilityLabel: String {
        let assets = coordinator.activeAssets
        if assets.count > 1 {
            return "Change wallpapers, currently \(assets.count) wallpapers"
        }
        if let fileName = assets.first?.originalFileName {
            return "Change wallpaper, currently \(fileName)"
        }
        return "Choose wallpaper images or folder"
    }

    private var sourceWallpaperSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            if let display = selectedDisplay {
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

            playlistPreviewArea

            HStack(spacing: 8) {
                VStack(alignment: .leading, spacing: 1) {
                    Text(activeTitleText)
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
                    if !coordinator.activeAssets.isEmpty {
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
                .fixedSize()
            }

            if coordinator.activeAssets.count > 1 {
                shuffleControlsRow
            }
        }
    }

    private var activeTitleText: String {
        let assets = coordinator.activeAssets
        if assets.count > 1 {
            return "\(assets.count) wallpapers"
        }
        return assets.first?.originalFileName ?? "No wallpaper selected"
    }

    @ViewBuilder
    private var playlistPreviewArea: some View {
        let assets = coordinator.activeAssets
        if assets.count > 1 {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 6) {
                    ForEach(assets, id: \.sha256Prefix) { asset in
                        playlistThumbnailTile(for: asset)
                    }
                    addTileButton
                }
                .padding(6)
            }
            .frame(maxWidth: .infinity)
            .frame(height: 76)
            .background(.quaternary.opacity(0.35))
            .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .strokeBorder(
                        isDropTargeted ? Color.accentColor : Color.primary.opacity(0.12),
                        lineWidth: isDropTargeted ? 2 : 1
                    )
            )
            .dropDestination(for: URL.self) { items, _ in
                handleDrop(urls: items, scope: coordinator.selectedScope, appendIfMultiple: true)
            } isTargeted: { targeted in
                isDropTargeted = targeted
            }
        } else {
            ZStack {
                if let previewImage = coordinator.previewImage {
                    Image(nsImage: previewImage)
                        .resizable()
                        .aspectRatio(contentMode: .fill)
                        .frame(maxWidth: .infinity)
                        .frame(height: 120)
                        .clipped()
                } else {
                    VStack(spacing: 6) {
                        Image(systemName: "photo.badge.plus")
                            .font(.title2)
                            .foregroundStyle(.secondary)
                            .accessibilityHidden(true)
                        Text("Drop images or a folder, or choose files")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    .frame(maxWidth: .infinity)
                    .frame(height: 120)
                    .background(.quaternary.opacity(0.4))
                }
            }
            .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .strokeBorder(
                        isDropTargeted ? Color.accentColor : Color.primary.opacity(0.12),
                        lineWidth: isDropTargeted ? 2 : 1
                    )
            )
            .contentShape(Rectangle())
            .onTapGesture {
                openWallpaperPicker(append: false)
            }
            .accessibilityAddTraits(.isButton)
            .accessibilityLabel(previewPickerAccessibilityLabel)
            .dropDestination(for: URL.self) { items, _ in
                handleDrop(urls: items, scope: coordinator.selectedScope, appendIfMultiple: false)
            } isTargeted: { targeted in
                isDropTargeted = targeted
            }
        }
    }

    private func playlistThumbnailTile(for asset: SourceWallpaper) -> some View {
        let id = asset.sha256Prefix
        let isHovered = hoveredAssetID == id

        return ZStack(alignment: .topTrailing) {
            Group {
                if let image = coordinator.thumbnail(for: asset) {
                    Image(nsImage: image)
                        .resizable()
                        .aspectRatio(contentMode: .fill)
                } else {
                    Rectangle()
                        .fill(.quaternary)
                        .overlay {
                            Image(systemName: "photo")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                }
            }
            .frame(width: 80, height: 60)
            .clipped()
            .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .strokeBorder(Color.primary.opacity(0.12), lineWidth: 0.5)
            )

            Button {
                coordinator.removeAsset(id, from: coordinator.selectedScope)
            } label: {
                Image(systemName: "xmark.circle.fill")
                    .font(.caption)
                    .symbolRenderingMode(.palette)
                    .foregroundStyle(.white, .black.opacity(0.65))
            }
            .buttonStyle(.plain)
            .padding(3)
            .opacity(isHovered ? 1 : 0.7)
            .help("Remove \(asset.originalFileName)")
            .accessibilityLabel("Remove \(asset.originalFileName)")
        }
        .onHover { hovering in
            hoveredAssetID = hovering ? id : (hoveredAssetID == id ? nil : hoveredAssetID)
        }
        .help(asset.originalFileName)
    }

    private var addTileButton: some View {
        Button {
            openWallpaperPicker(append: true)
        } label: {
            VStack(spacing: 3) {
                Image(systemName: "plus")
                    .font(.callout.weight(.medium))
                Text("Add")
                    .font(.caption2)
            }
            .foregroundStyle(.secondary)
            .frame(width: 56, height: 60)
            .background(.quaternary.opacity(0.5), in: RoundedRectangle(cornerRadius: 6, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .strokeBorder(Color.primary.opacity(0.12), style: StrokeStyle(lineWidth: 1, dash: [3]))
            )
        }
        .buttonStyle(.plain)
        .disabled(coordinator.isSyncing)
        .help("Add more wallpapers to shuffle.")
    }

    private var shuffleControlsRow: some View {
        HStack(spacing: 8) {
            Label("Shuffle", systemImage: "shuffle")
                .font(.caption)
                .foregroundStyle(.secondary)

            Spacer(minLength: 4)

            Picker(
                "Interval",
                selection: Binding(
                    get: { coordinator.activePlaylist.shuffle.interval },
                    set: { coordinator.updateShuffleInterval($0, for: coordinator.selectedScope) }
                )
            ) {
                ForEach(ShuffleInterval.allCases, id: \.self) { interval in
                    Text(interval.shortLabel).tag(interval)
                }
            }
            .labelsHidden()
            .pickerStyle(.menu)
            .controlSize(.small)
            .fixedSize()
            .disabled(coordinator.isSyncing)

            Picker(
                "Order",
                selection: Binding(
                    get: { coordinator.activePlaylist.shuffle.order },
                    set: { coordinator.updateShuffleOrder($0, for: coordinator.selectedScope) }
                )
            ) {
                ForEach(ShuffleOrder.allCases, id: \.self) { order in
                    Text(order.displayName).tag(order)
                }
            }
            .labelsHidden()
            .pickerStyle(.menu)
            .controlSize(.small)
            .fixedSize()
            .disabled(coordinator.isSyncing)
        }
        .padding(.top, 2)
    }

    private var displaysSection: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text("Connected Displays")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
                Spacer()
                if coordinator.displays.count > 1 {
                    Text("Click to customize")
                        .font(.caption2)
                        .foregroundStyle(.tertiary)
                }
            }

            if coordinator.displays.isEmpty {
                Text("No displays detected")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            } else {
                VStack(spacing: 4) {
                    if coordinator.displays.count > 1 {
                        allDisplaysRow
                    }
                    ForEach(coordinator.displays) { display in
                        displayRow(display)
                    }
                }
            }
        }
    }

    private var allDisplaysRow: some View {
        let isSelected = coordinator.selectedScope == .allDisplays
        let defaultCount = coordinator.library.defaultPlaylist.assetIDs.count

        return Button {
            coordinator.selectScope(.allDisplays)
        } label: {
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
                    Text(defaultCount == 0 ? "Shared default" : "Shared default · \(defaultCount) \(defaultCount == 1 ? "image" : "images")")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }

                Spacer(minLength: 4)
            }
            .padding(.horizontal, 6)
            .padding(.vertical, 4)
            .contentShape(Rectangle())
            .background(
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .fill(isSelected ? Color.accentColor.opacity(0.14) : Color.clear)
            )
        }
        .buttonStyle(.plain)
    }

    private func displayRow(_ display: DisplayProfile) -> some View {
        let isSelected = coordinator.selectedScope == .display(uuid: display.uuid)
        let isDropTargetedRow = dropTargetedDisplayUUID == display.uuid
        let isOverridden = coordinator.hasOverride(for: display.uuid)
        let imageCount = coordinator.effectiveAssetCount(for: display.uuid)

        return Button {
            if coordinator.displays.count > 1 || isOverridden {
                coordinator.selectScope(isSelected ? .allDisplays : .display(uuid: display.uuid))
            }
        } label: {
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
                        }
                    }

                    Text(display.geometrySummary)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .monospacedDigit()
                }

                Spacer(minLength: 4)

                displayStatusIndicator(for: display)
            }
            .padding(.horizontal, 6)
            .padding(.vertical, 4)
            .contentShape(Rectangle())
            .background(
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .fill(
                        isDropTargetedRow
                            ? Color.accentColor.opacity(0.22)
                            : (isSelected ? Color.accentColor.opacity(0.14) : Color.clear)
                    )
            )
            .overlay(
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .strokeBorder(
                        isDropTargetedRow ? Color.accentColor : Color.clear,
                        lineWidth: 1.5
                    )
            )
        }
        .buttonStyle(.plain)
        .dropDestination(for: URL.self) { items, _ in
            coordinator.selectScope(.display(uuid: display.uuid))
            return handleDrop(
                urls: items,
                scope: .display(uuid: display.uuid),
                appendIfMultiple: false
            )
        } isTargeted: { targeted in
            dropTargetedDisplayUUID = targeted ? display.uuid : (dropTargetedDisplayUUID == display.uuid ? nil : dropTargetedDisplayUUID)
        }
    }

    @ViewBuilder
    private func displayStatusIndicator(for display: DisplayProfile) -> some View {
        switch coordinator.displayStates[display.uuid] ?? .idle {
        case .idle:
            EmptyView()
        case .rendering:
            ProgressView()
                .controlSize(.small)
                .accessibilityLabel("Updating wallpaper")
        case let .applied(wasUpscaled):
            if wasUpscaled {
                Image(systemName: "exclamationmark.triangle.fill")
                    .foregroundStyle(.yellow)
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

    private func statusBanner(_ message: String) -> some View {
        HStack(alignment: .top, spacing: 6) {
            Image(systemName: coordinator.isFallbackMode ? "info.circle.fill" : "exclamationmark.triangle.fill")
                .foregroundStyle(coordinator.isFallbackMode ? .orange : .red)
                .font(.caption)
                .padding(.top, 1)
                .accessibilityHidden(true)
            Text(message)
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(8)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(.quaternary.opacity(0.5), in: RoundedRectangle(cornerRadius: 6, style: .continuous))
    }

    @ViewBuilder
    private var updateBanner: some View {
        switch updateManager.state {
        case .idle:
            EmptyView()
        case let .available(manifest):
            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 6) {
                    Image(systemName: "arrow.down.circle.fill")
                        .foregroundStyle(Color.accentColor)
                        .font(.caption)
                        .accessibilityHidden(true)
                    Text("Update available: v\(manifest.version.description)")
                        .font(.caption.weight(.medium))
                    Spacer(minLength: 4)
                    Button("Notes") {
                        NSWorkspace.shared.open(manifest.releaseNotesURL)
                    }
                    .buttonStyle(.link)
                    .font(.caption)
                }

                HStack(spacing: 6) {
                    Button("Update") {
                        updateManager.installAvailableUpdate()
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)

                    Button("Later") {
                        updateManager.dismissAvailableUpdate()
                    }
                    .controlSize(.small)
                }
            }
            .padding(8)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(.quaternary.opacity(0.5), in: RoundedRectangle(cornerRadius: 6, style: .continuous))
        case let .downloading(manifest, progress):
            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 6) {
                    Text("Downloading v\(manifest.version.description)…")
                        .font(.caption.weight(.medium))
                    Spacer(minLength: 4)
                    Button("Cancel") {
                        updateManager.cancelInstall()
                    }
                    .controlSize(.mini)
                }
                if let progress {
                    ProgressView(value: progress)
                        .controlSize(.small)
                } else {
                    ProgressView()
                        .controlSize(.small)
                }
            }
            .padding(8)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(.quaternary.opacity(0.5), in: RoundedRectangle(cornerRadius: 6, style: .continuous))
        case let .verifying(manifest):
            HStack(spacing: 8) {
                ProgressView()
                    .controlSize(.small)
                Text("Verifying v\(manifest.version.description)…")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            .padding(8)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(.quaternary.opacity(0.5), in: RoundedRectangle(cornerRadius: 6, style: .continuous))
        case let .installing(manifest):
            HStack(spacing: 8) {
                ProgressView()
                    .controlSize(.small)
                Text("Installing v\(manifest.version.description)…")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            .padding(8)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(.quaternary.opacity(0.5), in: RoundedRectangle(cornerRadius: 6, style: .continuous))
        case let .failed(message, fallbackURL):
            VStack(alignment: .leading, spacing: 6) {
                HStack(alignment: .top, spacing: 6) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .foregroundStyle(.orange)
                        .font(.caption)
                        .padding(.top, 1)
                        .accessibilityHidden(true)
                    Text(message)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }

                HStack(spacing: 6) {
                    if let fallbackURL {
                        Button("Download Manually") {
                            NSWorkspace.shared.open(fallbackURL)
                        }
                        .controlSize(.small)
                    }
                    Button("Dismiss") {
                        updateManager.dismissAvailableUpdate()
                    }
                    .controlSize(.small)
                }
            }
            .padding(8)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(.quaternary.opacity(0.5), in: RoundedRectangle(cornerRadius: 6, style: .continuous))
        }
    }

    private var footerSection: some View {
        VStack(spacing: 8) {
            HStack {
                Text("Hide menubar icon")
                    .font(.callout)
                Spacer()
                Toggle("Hide menubar icon", isOn: $coordinator.hideMenuBarIcon)
                    .labelsHidden()
                    .toggleStyle(.switch)
                    .controlSize(.small)
            }
            .help("Hide the menu bar icon. Open Maskerade again to bring it back.")

            HStack {
                Text("Launch at Login")
                    .font(.callout)
                Spacer()
                Toggle(
                    "Launch at Login",
                    isOn: Binding(
                        get: { coordinator.launchAtLogin },
                        set: { coordinator.setLaunchAtLogin($0) }
                    )
                )
                .labelsHidden()
                .toggleStyle(.switch)
                .controlSize(.small)
            }

            HStack {
                Button {
                    coordinator.refreshNow()
                } label: {
                    Label("Refresh", systemImage: "arrow.clockwise")
                }
                .controlSize(.small)
                .keyboardShortcut("r", modifiers: .command)
                .disabled(!coordinator.hasAnyWallpaper || coordinator.isSyncing)

                Spacer()

                Button("Quit") {
                    NSApp.terminate(nil)
                }
                .controlSize(.small)
                .keyboardShortcut("q", modifiers: .command)
            }
            .padding(.top, 2)
        }
    }

    private func openWallpaperPicker(append: Bool) {
        coordinator.chooseWallpapers(append: append, for: coordinator.selectedScope) {
            dismiss()
        }
    }

    private func handleDrop(urls: [URL], scope: WallpaperScope, appendIfMultiple: Bool) -> Bool {
        let validURLs = urls.filter { url in
            guard url.isFileURL else { return false }
            let values = try? url.resourceValues(forKeys: [.isDirectoryKey])
            if values?.isDirectory == true {
                return true
            }
            guard let type = UTType(filenameExtension: url.pathExtension) else {
                return false
            }
            return type.conforms(to: .image)
        }

        guard !validURLs.isEmpty else {
            coordinator.reportDropError("Unsupported file. Drop PNG, JPEG, HEIC images, or a folder of images.")
            return false
        }

        coordinator.importWallpapers(from: validURLs, append: appendIfMultiple, for: scope)
        return true
    }
}

#if DEBUG
#Preview {
    MenuBarView(
        coordinator: .makePreview(previewImage: nil),
        updateManager: .makePreview()
    )
}
#endif
