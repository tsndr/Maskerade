import AppKit
import Foundation
import UniformTypeIdentifiers

@MainActor
final class WallpaperPicker {
    struct Request: Equatable {
        let append: Bool
        let scope: WallpaperScope
    }

    private enum TaskKey {
        static let presentation = "presentation"
        static let focus = "focus"
    }

    private let cleanup = CleanupBag()
    private var activeOpenPanel: NSOpenPanel?
    private var isOpeningPanel: Bool = false
    private var activeRequest: Request?
    private var savedActivationPolicy: NSApplication.ActivationPolicy?
    private var requestID: UInt64 = 0

    deinit {
        cleanup.cancelAndRemoveAll()
    }

    func present(
        request: Request,
        initialFilePath: String?,
        dismissPopover: () -> Void,
        onSelect: @escaping @MainActor ([URL]) -> Void
    ) {
        if let existingPanel = activeOpenPanel {
            if activeRequest == request {
                dismissPopover()
                activateAndFocus(existingPanel)
                return
            }
            cancel(restoreActivationPolicy: false)
        } else if isOpeningPanel {
            if activeRequest == request {
                return
            }
            cancel(restoreActivationPolicy: false)
        }

        requestID &+= 1
        let currentRequestID = requestID
        isOpeningPanel = true
        activeRequest = request

        if savedActivationPolicy == nil {
            let currentPolicy = NSApp.activationPolicy()
            if currentPolicy != .regular {
                savedActivationPolicy = currentPolicy
                NSApp.setActivationPolicy(.regular)
            }
        }
        NSApp.activate(ignoringOtherApps: true)
        dismissPopover()

        let task = Task { @MainActor [weak self] in
            defer {
                if let self, self.requestID == currentRequestID {
                    self.isOpeningPanel = false
                    self.activeOpenPanel = nil
                    self.activeRequest = nil
                    self.cleanup.clearTask(forKey: TaskKey.focus)
                    self.cleanup.clearTask(forKey: TaskKey.presentation)
                    self.restoreActivationPolicyIfNeeded()
                }
            }

            let initialDirectory = await Self.resolveInitialDirectory(forFilePath: initialFilePath)
            guard !Task.isCancelled, let self, self.requestID == currentRequestID else {
                return
            }

            let panel = NSOpenPanel()
            panel.title = request.append ? "Add Wallpapers" : "Choose Wallpapers"
            panel.prompt = request.append ? "Add" : "Select"
            panel.allowedContentTypes = [.image]
            panel.allowsMultipleSelection = true
            panel.canChooseDirectories = true
            panel.canChooseFiles = true
            if let initialDirectory {
                panel.directoryURL = initialDirectory
            }

            self.activeOpenPanel = panel

            let focusTask = Task { @MainActor [weak self, weak panel] in
                await Task.yield()
                guard !Task.isCancelled, let self, let panel, self.requestID == currentRequestID else { return }
                self.activateAndFocus(panel)

                try? await Task.sleep(for: .milliseconds(50))
                guard !Task.isCancelled, self.requestID == currentRequestID else { return }
                self.activateAndFocus(panel)
            }
            self.cleanup.setTask(focusTask, forKey: TaskKey.focus)

            let response = await panel.begin()
            self.cleanup.clearTask(forKey: TaskKey.focus)

            guard !Task.isCancelled, self.requestID == currentRequestID else {
                return
            }
            guard response == .OK, !panel.urls.isEmpty else {
                return
            }

            onSelect(panel.urls)
        }
        cleanup.setTask(task, forKey: TaskKey.presentation)
    }

    func cancel() {
        cancel(restoreActivationPolicy: true)
    }

    private func cancel(restoreActivationPolicy: Bool) {
        requestID &+= 1
        cleanup.cancelAndRemoveAll()
        if let panel = activeOpenPanel {
            activeOpenPanel = nil
            panel.cancel(nil)
        }
        isOpeningPanel = false
        activeRequest = nil
        if restoreActivationPolicy {
            restoreActivationPolicyIfNeeded()
        }
    }

    private func activateAndFocus(_ panel: NSOpenPanel) {
        if NSApp.activationPolicy() != .regular {
            if savedActivationPolicy == nil {
                savedActivationPolicy = NSApp.activationPolicy()
            }
            NSApp.setActivationPolicy(.regular)
        }
        NSApp.activate(ignoringOtherApps: true)
        panel.orderFrontRegardless()
        panel.makeKeyAndOrderFront(nil)
    }

    private func restoreActivationPolicyIfNeeded() {
        guard let previousPolicy = savedActivationPolicy else { return }
        savedActivationPolicy = nil
        NSApp.setActivationPolicy(previousPolicy)
    }

    private static func resolveInitialDirectory(forFilePath path: String?) async -> URL? {
        guard let path else {
            await Task.yield()
            return nil
        }

        let parentDir = URL(fileURLWithPath: path).deletingLastPathComponent()
        let checkTask = Task.detached(priority: .userInitiated) { () -> URL? in
            guard !Task.isCancelled else { return nil }
            var isDirectory: ObjCBool = false
            guard FileManager.default.fileExists(atPath: parentDir.path, isDirectory: &isDirectory),
                  isDirectory.boolValue
            else {
                return nil
            }
            return parentDir
        }
        return await withTaskCancellationHandler {
            await checkTask.value
        } onCancel: {
            checkTask.cancel()
        }
    }
}
