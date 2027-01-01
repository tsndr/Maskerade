import SwiftUI

struct MenuBarFooterSection: View {
    @Bindable var coordinator: WallpaperCoordinator
    var versionLabel: String? = AppVersionInfo.displayVersion()
    let quitAction: @MainActor () -> Void

    var body: some View {
        VStack(spacing: 8) {
            FooterToggleRow(
                title: "Hide menubar icon",
                isOn: $coordinator.hideMenuBarIcon,
                accessibilityHintText: "Open Maskerade again to bring the menu bar icon back."
            )
            .help("Hide the menu bar icon. Open Maskerade again to bring it back.")

            FooterToggleRow(
                title: "Launch at Login",
                isOn: Binding(
                    get: { coordinator.launchAtLogin },
                    set: { coordinator.setLaunchAtLogin($0) }
                )
            )

            HStack {
                HStack(spacing: 6) {
                    Button {
                        coordinator.refreshNow()
                    } label: {
                        Label("Refresh", systemImage: "arrow.clockwise")
                    }
                    .controlSize(.small)
                    .keyboardShortcut("r", modifiers: .command)
                    .disabled(!coordinator.hasAnyWallpaper || coordinator.isSyncing)

                    if coordinator.canReset {
                        Button {
                            coordinator.resetWallpapers()
                        } label: {
                            Label("Reset", systemImage: "arrow.uturn.backward")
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

                Spacer(minLength: 4)

                HStack(alignment: .bottom, spacing: 8) {
                    if let versionLabel, !versionLabel.isEmpty {
                        Text(versionLabel)
                            .font(.system(size: 9))
                            .foregroundStyle(.tertiary)
                            .monospacedDigit()
                            .lineLimit(1)
                            .fixedSize()
                            .accessibilityLabel(Self.versionAccessibilityLabel(for: versionLabel))
                    }

                    Button {
                        quitAction()
                    } label: {
                        Label("Quit", systemImage: "power")
                    }
                    .controlSize(.small)
                    .keyboardShortcut("q", modifiers: .command)
                }
            }
            .padding(.top, 2)
        }
    }

    private static func versionAccessibilityLabel(for label: String) -> String {
        let normalized = label.hasPrefix("v") ? String(label.dropFirst()) : label
        return "Version \(normalized)"
    }
}

private struct FooterToggleRow: View {
    let title: String
    @Binding var isOn: Bool
    var accessibilityHintText: String?

    var body: some View {
        HStack {
            Text(title)
                .font(.callout)
                .accessibilityHidden(true)
            Spacer()
            if let accessibilityHintText {
                Toggle(title, isOn: $isOn)
                    .labelsHidden()
                    .toggleStyle(.switch)
                    .controlSize(.small)
                    .accessibilityHint(accessibilityHintText)
            } else {
                Toggle(title, isOn: $isOn)
                    .labelsHidden()
                    .toggleStyle(.switch)
                    .controlSize(.small)
            }
        }
    }
}
