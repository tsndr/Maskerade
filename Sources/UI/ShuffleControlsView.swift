import SwiftUI

struct ShuffleControlsView: View {
    var coordinator: WallpaperCoordinator
    let shuffle: ShuffleSettings

    var body: some View {
        HStack(spacing: 8) {
            Label("Shuffle", systemImage: "shuffle")
                .font(.caption)
                .foregroundStyle(.secondary)

            Spacer(minLength: 4)

            Picker(
                "Shuffle interval",
                selection: Binding(
                    get: { shuffle.interval },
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
            .disabled(coordinator.isSyncing)
            .accessibilityLabel("Shuffle interval")

            Picker(
                "Shuffle order",
                selection: Binding(
                    get: { shuffle.order },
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
            .disabled(coordinator.isSyncing)
            .accessibilityLabel("Shuffle order")
        }
        .padding(.top, 2)
    }
}
