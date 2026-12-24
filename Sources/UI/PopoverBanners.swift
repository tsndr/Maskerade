import SwiftUI

struct PopoverBannerCard<Content: View>: View {
    @ViewBuilder let content: () -> Content

    var body: some View {
        content()
            .padding(8)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(
                Color.primary.opacity(0.06),
                in: RoundedRectangle(cornerRadius: 6, style: .continuous)
            )
    }
}

struct StatusBannerView: View {
    var coordinator: WallpaperCoordinator

    var body: some View {
        if let message = coordinator.statusMessage {
            PopoverBannerCard {
                VStack(alignment: .leading, spacing: 6) {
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

                        Spacer(minLength: 4)

                        Button {
                            coordinator.dismissStatusMessage()
                        } label: {
                            Image(systemName: "xmark")
                                .font(.caption2.weight(.semibold))
                                .foregroundStyle(.secondary)
                                .frame(width: 18, height: 18)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .help("Dismiss message")
                        .accessibilityLabel("Dismiss message")
                    }

                    if coordinator.requiresLoginItemApproval {
                        Button("Open Login Items") {
                            coordinator.openLoginItemsSettings()
                        }
                        .controlSize(.small)
                    }
                }
            }
        }
    }
}

struct UpdateBannerView: View {
    var updateManager: UpdateManager
    @Environment(\.openURL) private var openURL

    var body: some View {
        switch updateManager.state {
        case .idle:
            EmptyView()
        case let .available(manifest):
            PopoverBannerCard {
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
                            openURL(manifest.releaseNotesURL)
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
            }
        case let .downloading(manifest, progress):
            PopoverBannerCard {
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
            }
        case let .verifying(manifest):
            updateProgressRow(text: "Verifying v\(manifest.version.description)…")
        case let .installing(manifest):
            updateProgressRow(text: "Installing v\(manifest.version.description)…")
        case let .failed(message, fallbackURL):
            PopoverBannerCard {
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
                                openURL(fallbackURL)
                            }
                            .controlSize(.small)
                        }
                        Button("Dismiss") {
                            updateManager.dismissAvailableUpdate()
                        }
                        .controlSize(.small)
                    }
                }
            }
        }
    }

    private func updateProgressRow(text: String) -> some View {
        PopoverBannerCard {
            HStack(spacing: 8) {
                ProgressView()
                    .controlSize(.small)
                Text(text)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            .accessibilityElement(children: .combine)
        }
    }
}
