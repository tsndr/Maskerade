import SwiftUI

struct MenuBarFooterSection: View {
    @Bindable var coordinator: WallpaperCoordinator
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
                    quitAction()
                }
                .controlSize(.small)
                .keyboardShortcut("q", modifiers: .command)
            }
            .padding(.top, 2)
        }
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
