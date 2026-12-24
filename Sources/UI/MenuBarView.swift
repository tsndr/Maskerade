import AppKit
import SwiftUI

struct MenuBarView: View {
    var coordinator: WallpaperCoordinator
    var updateManager: UpdateManager
    var quitAction: @MainActor () -> Void = { NSApp.terminate(nil) }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            SourceWallpaperSection(coordinator: coordinator)

            Divider()

            ConnectedDisplaysSection(coordinator: coordinator)

            StatusBannerView(coordinator: coordinator)

            UpdateBannerView(updateManager: updateManager)

            Divider()

            MenuBarFooterSection(coordinator: coordinator, quitAction: quitAction)
        }
        .padding(14)
        .frame(width: 304)
        .background(MenuBarWindowCenteringView().frame(width: 0, height: 0).allowsHitTesting(false))
        .onAppear {
            coordinator.refreshPopoverState()
            updateManager.checkIfInvokedIntervalElapsed()
        }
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
