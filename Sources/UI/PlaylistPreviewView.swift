import SwiftUI

enum WallpaperDropHandler {
    @MainActor
    static func handleDrop(
        urls: [URL],
        coordinator: WallpaperCoordinator,
        scope: WallpaperScope,
        append: Bool
    ) -> Bool {
        let fileURLs = urls.filter(\.isFileURL)
        guard !fileURLs.isEmpty else {
            coordinator.reportDropError("Unsupported file. Drop PNG, JPEG, HEIC images, or a folder of images.")
            return false
        }

        coordinator.importWallpapers(from: fileURLs, append: append, for: scope)
        return true
    }
}

private struct DropTargetCardModifier: ViewModifier {
    let cornerRadius: CGFloat
    let onDropURLs: @MainActor ([URL]) -> Bool
    @State private var isDropTargeted = false

    func body(content: Content) -> some View {
        content
            .clipShape(RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                    .strokeBorder(
                        isDropTargeted ? Color.accentColor : Color.primary.opacity(0.12),
                        lineWidth: isDropTargeted ? 2 : 1
                    )
            )
            .dropDestination(for: URL.self) { items, _ in
                onDropURLs(items)
            } isTargeted: { targeted in
                isDropTargeted = targeted
            }
    }
}

private extension View {
    func dropTargetCard(
        cornerRadius: CGFloat = 8,
        onDropURLs: @escaping @MainActor ([URL]) -> Bool
    ) -> some View {
        modifier(DropTargetCardModifier(cornerRadius: cornerRadius, onDropURLs: onDropURLs))
    }
}

struct PlaylistPreviewView: View {
    var coordinator: WallpaperCoordinator
    let assets: [SourceWallpaper]
    let onChooseWallpapers: @MainActor (Bool) -> Void

    var body: some View {
        if assets.count > 1 {
            multiImageStrip
        } else {
            singleImagePreview
        }
    }

    private var multiImageStrip: some View {
        ZStack {
            ScrollView(.horizontal, showsIndicators: false) {
                LazyHStack(spacing: 6) {
                    ForEach(assets, id: \.sha256Prefix) { asset in
                        PlaylistThumbnailTile(
                            coordinator: coordinator,
                            asset: asset
                        )
                    }
                    AddWallpaperTileButton(isDisabled: coordinator.isSyncing) {
                        onChooseWallpapers(true)
                    }
                }
                .padding(.horizontal, 6)
            }
            .fixedSize(horizontal: false, vertical: true)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(.quaternary.opacity(0.35))
        .dropTargetCard { items in
            WallpaperDropHandler.handleDrop(
                urls: items,
                coordinator: coordinator,
                scope: coordinator.selectedScope,
                append: true
            )
        }
    }

    private var singleImagePreview: some View {
        let singleAsset = assets.first

        return Button {
            onChooseWallpapers(false)
        } label: {
            ZStack {
                if let singleAsset {
                    if let previewImage = coordinator.thumbnail(for: singleAsset) {
                        Color.clear
                            .overlay {
                                Image(nsImage: previewImage)
                                    .resizable()
                                    .aspectRatio(contentMode: .fill)
                            }
                            .clipped()
                    } else {
                        Rectangle()
                            .fill(.quaternary.opacity(0.4))
                            .overlay {
                                Image(systemName: "photo")
                                    .font(.title2)
                                    .foregroundStyle(.secondary)
                                    .accessibilityHidden(true)
                            }
                    }
                } else {
                    VStack(spacing: 6) {
                        Image(systemName: "photo.badge.plus")
                            .font(.title2)
                            .foregroundStyle(.secondary)
                            .accessibilityHidden(true)
                        Text("Drop images or a folder, or choose files")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .multilineTextAlignment(.center)
                            .padding(.horizontal, 8)
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .background(.quaternary.opacity(0.4))
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(coordinator.isSyncing)
        .dropTargetCard { items in
            WallpaperDropHandler.handleDrop(
                urls: items,
                coordinator: coordinator,
                scope: coordinator.selectedScope,
                append: false
            )
        }
        .accessibilityLabel(singlePreviewAccessibilityLabel(for: singleAsset))
        .task(id: singleAsset?.sha256Prefix) {
            if let singleAsset {
                coordinator.ensureThumbnailLoaded(for: singleAsset, maxPixelSize: 560)
            }
        }
    }

    private func singlePreviewAccessibilityLabel(for asset: SourceWallpaper?) -> String {
        if let fileName = asset?.originalFileName {
            return "Change wallpaper, currently \(fileName)"
        }
        return "Choose wallpaper images or folder"
    }
}

private struct PlaylistThumbnailTile: View {
    var coordinator: WallpaperCoordinator
    let asset: SourceWallpaper
    @State private var isHovered = false

    var body: some View {
        let id = asset.sha256Prefix

        ZStack(alignment: .topTrailing) {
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
                                .accessibilityHidden(true)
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
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(asset.originalFileName)

            Button {
                coordinator.removeAsset(id, from: coordinator.selectedScope)
            } label: {
                Image(systemName: "xmark.circle.fill")
                    .font(.caption)
                    .symbolRenderingMode(.palette)
                    .foregroundStyle(.white, .black.opacity(0.65))
                    .padding(3)
                    .frame(width: 22, height: 22, alignment: .topTrailing)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(coordinator.isSyncing)
            .opacity(isHovered ? 1 : 0.7)
            .help("Remove \(asset.originalFileName)")
            .accessibilityLabel("Remove \(asset.originalFileName)")
        }
        .onHover { hovering in
            isHovered = hovering
        }
        .help(asset.originalFileName)
        .task(id: id) {
            coordinator.ensureThumbnailLoaded(for: asset, maxPixelSize: 280)
        }
    }
}

private struct AddWallpaperTileButton: View {
    let isDisabled: Bool
    let action: @MainActor () -> Void

    var body: some View {
        Button(action: action) {
            VStack(spacing: 3) {
                Image(systemName: "plus")
                    .font(.callout.weight(.medium))
                    .accessibilityHidden(true)
                Text("Add")
                    .font(.caption2)
            }
            .foregroundStyle(.secondary)
            .padding(.horizontal, 6)
            .padding(.vertical, 4)
            .frame(minWidth: 56, minHeight: 60)
            .background(.quaternary.opacity(0.5), in: RoundedRectangle(cornerRadius: 6, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .strokeBorder(Color.primary.opacity(0.12), style: StrokeStyle(lineWidth: 1, dash: [3]))
            )
        }
        .buttonStyle(.plain)
        .disabled(isDisabled)
        .help("Add more wallpapers to shuffle.")
        .accessibilityLabel("Add wallpapers")
    }
}
