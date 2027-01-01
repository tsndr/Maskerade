import AppKit
import SwiftUI

struct MenuBarView: View {
    var coordinator: WallpaperCoordinator
    var updateManager: UpdateManager
    var versionLabel: String? = AppVersionInfo.displayVersion()
    var dismissAction: @MainActor () -> Void = {}
    var quitAction: @MainActor () -> Void = { NSApp.terminate(nil) }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            SourceWallpaperSection(
                coordinator: coordinator,
                dismissAction: dismissAction
            )

            Divider()

            ConnectedDisplaysSection(coordinator: coordinator)

            StatusBannerView(coordinator: coordinator)

            UpdateBannerView(updateManager: updateManager)

            Divider()

            MenuBarFooterSection(
                coordinator: coordinator,
                versionLabel: versionLabel,
                quitAction: quitAction
            )
        }
        .padding(14)
        .frame(width: 304)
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
