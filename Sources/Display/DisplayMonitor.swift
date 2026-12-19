import AppKit
import Foundation

@MainActor
final class DisplayMonitor {
    private let displayDebounce: Duration
    private let spaceDebounce: Duration
    private let onDisplaysChanged: @MainActor () async -> Void
    private let onActiveSpaceChanged: @MainActor () async -> Void

    private var defaultObservers: [NSObjectProtocol] = []
    private var workspaceObservers: [NSObjectProtocol] = []
    private var displayDebounceTask: Task<Void, Never>?
    private var spaceDebounceTask: Task<Void, Never>?

    init(
        displayDebounce: Duration = .milliseconds(750),
        spaceDebounce: Duration = .milliseconds(100),
        onDisplaysChanged: @escaping @MainActor () async -> Void,
        onActiveSpaceChanged: @escaping @MainActor () async -> Void
    ) {
        self.displayDebounce = displayDebounce
        self.spaceDebounce = spaceDebounce
        self.onDisplaysChanged = onDisplaysChanged
        self.onActiveSpaceChanged = onActiveSpaceChanged
    }

    func start() {
        guard defaultObservers.isEmpty && workspaceObservers.isEmpty else { return }

        let defaultCenter = NotificationCenter.default
        let workspaceCenter = NSWorkspace.shared.notificationCenter

        defaultObservers.append(
            defaultCenter.addObserver(
                forName: NSApplication.didChangeScreenParametersNotification,
                object: nil,
                queue: .main
            ) { [weak self] _ in
                Task { @MainActor [weak self] in
                    self?.scheduleDisplaysChanged()
                }
            }
        )

        for name in [NSWorkspace.screensDidWakeNotification, NSWorkspace.didWakeNotification] {
            workspaceObservers.append(
                workspaceCenter.addObserver(
                    forName: name,
                    object: nil,
                    queue: .main
                ) { [weak self] _ in
                    Task { @MainActor [weak self] in
                        self?.scheduleDisplaysChanged()
                    }
                }
            )
        }

        workspaceObservers.append(
            workspaceCenter.addObserver(
                forName: NSWorkspace.activeSpaceDidChangeNotification,
                object: nil,
                queue: .main
            ) { [weak self] _ in
                Task { @MainActor [weak self] in
                    self?.scheduleSpaceChanged()
                }
            }
        )
    }

    func stop() {
        displayDebounceTask?.cancel()
        displayDebounceTask = nil
        spaceDebounceTask?.cancel()
        spaceDebounceTask = nil

        let defaultCenter = NotificationCenter.default
        for token in defaultObservers {
            defaultCenter.removeObserver(token)
        }
        defaultObservers.removeAll()

        let workspaceCenter = NSWorkspace.shared.notificationCenter
        for token in workspaceObservers {
            workspaceCenter.removeObserver(token)
        }
        workspaceObservers.removeAll()
    }

    private func scheduleDisplaysChanged() {
        displayDebounceTask?.cancel()
        let delay = displayDebounce
        displayDebounceTask = Task { @MainActor [weak self] in
            do {
                try await Task.sleep(for: delay)
            } catch {
                return
            }
            guard !Task.isCancelled, let self else { return }
            await self.onDisplaysChanged()
        }
    }

    private func scheduleSpaceChanged() {
        spaceDebounceTask?.cancel()
        let delay = spaceDebounce
        spaceDebounceTask = Task { @MainActor [weak self] in
            do {
                try await Task.sleep(for: delay)
            } catch {
                return
            }
            guard !Task.isCancelled, let self else { return }
            await self.onActiveSpaceChanged()
        }
    }
}
