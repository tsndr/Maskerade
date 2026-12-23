import AppKit
import SwiftUI
import UniformTypeIdentifiers

struct MenuBarView: View {
    @Bindable var coordinator: WallpaperCoordinator
    var updateManager: UpdateManager
    @Environment(\.dismiss) private var dismiss
    @State private var isDropTargeted = false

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
        .frame(width: 288)
        .background(MenuBarWindowCenteringView().frame(width: 0, height: 0).allowsHitTesting(false))
        .onAppear {
            coordinator.refreshPopoverState()
            updateManager.checkIfInvokedIntervalElapsed()
        }
    }

    private var previewPickerAccessibilityLabel: String {
        if let fileName = coordinator.sourceWallpaper?.originalFileName {
            return "Change wallpaper, currently \(fileName)"
        }
        return "Choose wallpaper image"
    }

    private var sourceWallpaperSection: some View {
        VStack(alignment: .leading, spacing: 8) {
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
                        Text("Drop an image or choose a file")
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
                openWallpaperPicker()
            }
            .accessibilityAddTraits(.isButton)
            .accessibilityLabel(previewPickerAccessibilityLabel)
            .dropDestination(for: URL.self) { items, _ in
                handleDrop(urls: items)
            } isTargeted: { targeted in
                isDropTargeted = targeted
            }

            HStack(spacing: 8) {
                VStack(alignment: .leading, spacing: 1) {
                    Text(coordinator.sourceWallpaper?.originalFileName ?? "No wallpaper selected")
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
                    if coordinator.canReset {
                        Button("Reset") {
                            coordinator.resetWallpapers()
                        }
                        .controlSize(.small)
                        .disabled(coordinator.isSyncing)
                        .help(
                            coordinator.hasBackup
                                ? "Restore original wallpapers and clear the selected image."
                                : "Clear the selected wallpaper."
                        )
                    }

                    Button("Choose…") {
                        openWallpaperPicker()
                    }
                    .controlSize(.small)
                }
                .fixedSize()
            }
        }
    }

    private var displaysSection: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("Connected Displays")
                .font(.caption.weight(.semibold))
                .foregroundStyle(.secondary)

            if coordinator.displays.isEmpty {
                Text("No displays detected")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            } else {
                VStack(spacing: 6) {
                    ForEach(coordinator.displays) { display in
                        displayRow(display)
                    }
                }
            }
        }
    }

    private func displayRow(_ display: DisplayProfile) -> some View {
        HStack(spacing: 8) {
            Image(systemName: display.isBuiltIn ? "laptopcomputer" : "display")
                .font(.body)
                .foregroundStyle(.secondary)
                .frame(width: 18)
                .accessibilityHidden(true)

            VStack(alignment: .leading, spacing: 1) {
                Text(display.localizedName)
                    .font(.callout)
                    .lineLimit(1)
                Text(display.geometrySummary)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .monospacedDigit()
            }

            Spacer(minLength: 4)

            displayStatusIndicator(for: display)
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
                    .help("Source image was smaller than this display and was upscaled.")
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
                .disabled(coordinator.sourceWallpaper == nil || coordinator.isSyncing)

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

    private func openWallpaperPicker() {
        coordinator.chooseSourceWallpaper {
            dismiss()
        }
    }

    private func handleDrop(urls: [URL]) -> Bool {
        guard let fileURL = urls.first(where: { url in
            guard url.isFileURL,
                  let type = UTType(filenameExtension: url.pathExtension)
            else {
                return false
            }
            return type.conforms(to: .image)
        }) else {
            coordinator.reportDropError("Unsupported file. Drop a PNG, JPEG, HEIC, or other supported image.")
            return false
        }

        coordinator.selectSource(url: fileURL)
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
