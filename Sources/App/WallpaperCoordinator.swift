import AppKit
import Foundation
import ImageIO
import Observation
import UniformTypeIdentifiers

enum DisplaySyncState: Equatable, Sendable {
    case idle
    case rendering
    case applied(wasUpscaled: Bool)
    case failed(String)
}

@Observable
@MainActor
final class WallpaperCoordinator {
    static let hideMenuBarIconKey = "hideMenuBarIcon"

    private(set) var sourceWallpaper: SourceWallpaper?
    private(set) var previewImage: NSImage?
    private(set) var displays: [DisplayProfile] = []
    private(set) var displayStates: [String: DisplaySyncState] = [:]
    private(set) var isSyncing: Bool = false
    private(set) var statusMessage: String?
    private(set) var isFallbackMode: Bool = false
    private(set) var launchAtLogin: Bool = false
    var hideMenuBarIcon: Bool {
        didSet {
            userDefaults.set(hideMenuBarIcon, forKey: Self.hideMenuBarIconKey)
        }
    }

    var isMenuBarIconVisible: Bool {
        get { !hideMenuBarIcon }
        set { hideMenuBarIcon = !newValue }
    }

    private let sourceStore: SourceStore
    private let renderer: WallpaperRenderer
    private let applier: WallpaperApplier
    private let displayInspector: DisplayInspector
    private let loginItemManager: LoginItemManager
    private let userDefaults: UserDefaults
    private var displayMonitor: DisplayMonitor?

    private var syncGeneration: Int = 0
    private var activeSyncTask: Task<Void, Never>?
    private var activeOpenPanel: NSOpenPanel?
    private var hasStarted: Bool = false

    init(
        sourceStore: SourceStore = SourceStore(),
        renderer: WallpaperRenderer = WallpaperRenderer(),
        applier: WallpaperApplier = WallpaperApplier(),
        displayInspector: DisplayInspector = DisplayInspector(),
        loginItemManager: LoginItemManager = LoginItemManager(),
        userDefaults: UserDefaults = .standard
    ) {
        self.sourceStore = sourceStore
        self.renderer = renderer
        self.applier = applier
        self.displayInspector = displayInspector
        self.loginItemManager = loginItemManager
        self.userDefaults = userDefaults
        self.hideMenuBarIcon = userDefaults.object(forKey: Self.hideMenuBarIconKey) as? Bool ?? false
    }

    static func makePreview(
        previewImage: NSImage?,
        fileName: String = "twilight-waves.jpg",
        displays: [DisplayProfile] = [
            DisplayProfile(
                displayID: 1,
                uuid: "PREVIEW-BUILTIN",
                localizedName: "Built-in Retina Display",
                pixelWidth: 3456,
                pixelHeight: 2234,
                backingScaleFactor: 2.0,
                menuBarHeightPx: 74
            ),
            DisplayProfile(
                displayID: 2,
                uuid: "PREVIEW-EXTERNAL",
                localizedName: "Studio Display",
                pixelWidth: 5120,
                pixelHeight: 2880,
                backingScaleFactor: 2.0,
                menuBarHeightPx: 50
            ),
        ]
    ) -> WallpaperCoordinator {
        let suite = "dev.tsndr.maskerade.preview"
        let defaults = UserDefaults(suiteName: suite) ?? .standard
        defaults.removePersistentDomain(forName: suite)

        let coordinator = WallpaperCoordinator(userDefaults: defaults)
        coordinator.sourceWallpaper = SourceWallpaper(
            storedURL: URL(fileURLWithPath: "/tmp/\(fileName)"),
            originalFileName: fileName,
            originalPath: "/Pictures/Wallpapers/\(fileName)",
            sha256Prefix: "preview",
            outputExtension: "jpg"
        )
        coordinator.previewImage = previewImage
        coordinator.displays = displays
        coordinator.displayStates = Dictionary(
            uniqueKeysWithValues: displays.map { ($0.uuid, .applied(wasUpscaled: false)) }
        )
        coordinator.launchAtLogin = true
        return coordinator
    }

    func start() {
        guard !hasStarted else { return }
        hasStarted = true

        launchAtLogin = loginItemManager.isEnabled
        displays = displayInspector.connectedDisplays()
        sourceWallpaper = sourceStore.loadCurrentSource()

        if let source = sourceWallpaper {
            loadPreviewThumbnail(for: source.storedURL)
        }

        let monitor = DisplayMonitor(
            onDisplaysChanged: { [weak self] in
                await self?.reconcile(force: false)
            },
            onActiveSpaceChanged: { [weak self] in
                self?.catchUpActiveSpace()
            }
        )
        monitor.start()
        self.displayMonitor = monitor

        if sourceWallpaper != nil {
            scheduleReconcile(force: false)
        }
    }

    func stop() {
        activeSyncTask?.cancel()
        activeSyncTask = nil
        displayMonitor?.stop()
        displayMonitor = nil
    }

    func handleAppReopen() {
        if hideMenuBarIcon {
            hideMenuBarIcon = false
        }
    }

    func chooseSourceWallpaper(dismissPopover: () -> Void = {}) {
        if let existingPanel = activeOpenPanel {
            NSApp.setActivationPolicy(.regular)
            NSApp.activate(ignoringOtherApps: true)
            existingPanel.orderFrontRegardless()
            existingPanel.makeKeyAndOrderFront(nil)
            return
        }

        // Promote to a regular foreground app synchronously while handling the user's click,
        // before dismissing the MenuBarExtra popover, so macOS honors foreground activation.
        let previousPolicy = NSApp.activationPolicy()
        if previousPolicy != .regular {
            NSApp.setActivationPolicy(.regular)
        }
        NSApp.activate(ignoringOtherApps: true)
        dismissPopover()

        Task { @MainActor [weak self] in
            await Task.yield()
            guard let self else {
                if previousPolicy != .regular {
                    NSApp.setActivationPolicy(previousPolicy)
                }
                return
            }

            let panel = NSOpenPanel()
            panel.title = "Choose Wallpaper"
            panel.prompt = "Select"
            panel.allowedContentTypes = [.image]
            panel.allowsMultipleSelection = false
            panel.canChooseDirectories = false
            panel.canChooseFiles = true

            if let currentPath = self.sourceWallpaper?.originalPath {
                let parentDir = URL(fileURLWithPath: currentPath).deletingLastPathComponent()
                if FileManager.default.fileExists(atPath: parentDir.path) {
                    panel.directoryURL = parentDir
                }
            }

            self.activeOpenPanel = panel
            defer {
                self.activeOpenPanel = nil
                if previousPolicy != .regular {
                    NSApp.setActivationPolicy(previousPolicy)
                }
            }

            // Bring the panel above all windows immediately after begin() starts and once more
            // after macOS finishes connecting the panel window.
            let focusTask = Task { @MainActor in
                await Task.yield()
                guard !Task.isCancelled else { return }
                NSApp.activate(ignoringOtherApps: true)
                panel.orderFrontRegardless()
                panel.makeKeyAndOrderFront(nil)

                try? await Task.sleep(for: .milliseconds(50))
                guard !Task.isCancelled else { return }
                NSApp.activate(ignoringOtherApps: true)
                panel.orderFrontRegardless()
                panel.makeKeyAndOrderFront(nil)
            }

            let response = await panel.begin()
            focusTask.cancel()

            guard response == .OK, let selectedURL = panel.url else {
                return
            }

            self.selectSource(url: selectedURL)
        }
    }

    func selectSource(url: URL) {
        let store = sourceStore
        isSyncing = true
        statusMessage = nil

        Task { @MainActor [weak self] in
            guard let self else { return }
            let result: Result<SourceWallpaper, Error> = await Task.detached(priority: .userInitiated) {
                Result { try store.saveSource(from: url) }
            }.value

            switch result {
            case let .success(saved):
                self.sourceWallpaper = saved
                self.loadPreviewThumbnail(for: saved.storedURL)
                self.scheduleReconcile(force: false)
            case let .failure(error):
                self.isSyncing = false
                self.statusMessage = "Could not load image: \(error.localizedDescription)"
            }
        }
    }

    func refreshNow() {
        launchAtLogin = loginItemManager.isEnabled
        scheduleReconcile(force: true)
    }

    func setLaunchAtLogin(_ enabled: Bool) {
        do {
            try loginItemManager.setEnabled(enabled)
            launchAtLogin = loginItemManager.isEnabled
        } catch {
            launchAtLogin = loginItemManager.isEnabled
            statusMessage = "Launch at Login failed: \(error.localizedDescription)"
        }
    }

    private func scheduleReconcile(force: Bool) {
        activeSyncTask?.cancel()
        activeSyncTask = Task { @MainActor [weak self] in
            await self?.reconcile(force: force)
        }
    }

    func reconcile(force: Bool) async {
        syncGeneration += 1
        let generation = syncGeneration

        let currentDisplays = displayInspector.connectedDisplays()
        displays = currentDisplays

        guard let source = sourceWallpaper else {
            displayStates = Dictionary(uniqueKeysWithValues: currentDisplays.map { ($0.uuid, .idle) })
            isSyncing = false
            return
        }

        guard !currentDisplays.isEmpty else {
            displayStates = [:]
            isSyncing = false
            return
        }

        let previousStates = displayStates
        var displaysNeedingRender: [(DisplayProfile, URL)] = []
        var cachedAssignments: [String: URL] = [:]

        for display in currentDisplays {
            let targetURL = sourceStore.renderedURL(
                for: source,
                display: display,
                cornerRadiusPoints: renderer.cornerRadiusPoints
            )
            if !force, FileManager.default.fileExists(atPath: targetURL.path) {
                cachedAssignments[display.uuid] = targetURL
            } else {
                displaysNeedingRender.append((display, targetURL))
            }
        }

        let didRenderAny = !displaysNeedingRender.isEmpty
        if didRenderAny || force {
            isSyncing = true
            statusMessage = nil
            for (display, _) in displaysNeedingRender {
                displayStates[display.uuid] = .rendering
            }
        }

        let store = sourceStore
        let renderer = self.renderer
        let renderOutcomes: [(DisplayProfile, Result<(URL, Bool), Error>)]
        if didRenderAny {
            let targets = displaysNeedingRender
            renderOutcomes = await Task.detached(priority: .userInitiated) {
                await withTaskGroup(
                    of: (DisplayProfile, Result<(URL, Bool), Error>).self,
                    returning: [(DisplayProfile, Result<(URL, Bool), Error>)].self
                ) { group in
                    for (display, targetURL) in targets {
                        group.addTask {
                            do {
                                let rendered = try renderer.render(
                                    sourceURL: source.storedURL,
                                    for: display,
                                    to: targetURL
                                )
                                return (display, .success((rendered.outputURL, rendered.wasUpscaled)))
                            } catch {
                                return (display, .failure(error))
                            }
                        }
                    }

                    var collected: [(DisplayProfile, Result<(URL, Bool), Error>)] = []
                    for await outcome in group {
                        collected.append(outcome)
                    }
                    return collected
                }
            }.value
        } else {
            renderOutcomes = []
        }

        guard generation == syncGeneration, !Task.isCancelled else { return }

        var assignments: [String: URL] = cachedAssignments
        var updatedStates: [String: DisplaySyncState] = [:]
        var firstError: String?

        for display in currentDisplays where cachedAssignments[display.uuid] != nil {
            if case let .applied(wasUpscaled) = previousStates[display.uuid] {
                updatedStates[display.uuid] = .applied(wasUpscaled: wasUpscaled)
            } else {
                updatedStates[display.uuid] = .applied(wasUpscaled: false)
            }
        }

        for (display, outcome) in renderOutcomes {
            switch outcome {
            case let .success((url, wasUpscaled)):
                assignments[display.uuid] = url
                updatedStates[display.uuid] = .applied(wasUpscaled: wasUpscaled)
            case let .failure(error):
                updatedStates[display.uuid] = .failed(error.localizedDescription)
                if firstError == nil {
                    firstError = error.localizedDescription
                }
            }
        }

        displayStates = updatedStates

        if !assignments.isEmpty {
            let applyMode = await applier.applyAllSpaces(assignments: assignments, force: force)
            guard generation == syncGeneration, !Task.isCancelled else { return }

            switch applyMode {
            case .indexPlistUpdated, .alreadyInSync:
                isFallbackMode = false
                statusMessage = firstError
            case let .workspaceFallback(reason):
                isFallbackMode = true
                statusMessage = "Active Space fallback: \(reason)"
            }

            if didRenderAny || applyMode != .alreadyInSync {
                let activeHash = source.sha256Prefix
                Task.detached(priority: .utility) {
                    store.pruneRenderedCache(keepingHashPrefix: activeHash)
                }
            }
        } else if let firstError {
            statusMessage = firstError
        }

        isSyncing = false
    }

    private func catchUpActiveSpace() {
        guard let source = sourceWallpaper else { return }
        let currentDisplays = displayInspector.connectedDisplays()
        displays = currentDisplays

        var assignments: [String: URL] = [:]
        for display in currentDisplays {
            let targetURL = sourceStore.renderedURL(
                for: source,
                display: display,
                cornerRadiusPoints: renderer.cornerRadiusPoints
            )
            if FileManager.default.fileExists(atPath: targetURL.path) {
                assignments[display.uuid] = targetURL
            }
        }

        guard !assignments.isEmpty else { return }
        applier.catchUpActiveSpace(assignments: assignments)
    }

    private func loadPreviewThumbnail(for url: URL) {
        Task.detached(priority: .userInitiated) { [weak self] in
            let options: [CFString: Any] = [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceThumbnailMaxPixelSize: 560,
            ]
            guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
                  let cgImage = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary)
            else {
                return
            }

            let nsImage = NSImage(
                cgImage: cgImage,
                size: NSSize(width: cgImage.width, height: cgImage.height)
            )
            await MainActor.run { [weak self] in
                self?.previewImage = nsImage
            }
        }
    }
}
