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
    static let upscaledFlagsKey = "renderedUpscaledFlags"

    private struct DisplayGeometryKey: Hashable {
        let uuid: String
        let pixelWidth: Int
        let pixelHeight: Int
        let backingScaleFactor: CGFloat
    }

    private struct NormalizedDisplays {
        let uiDisplays: [DisplayProfile]
        let reconcilableDisplays: [DisplayProfile]
        let skippedCount: Int
    }

    private(set) var sourceWallpaper: SourceWallpaper?
    private(set) var previewImage: NSImage?
    private(set) var displays: [DisplayProfile] = []
    private(set) var displayStates: [String: DisplaySyncState] = [:]
    private(set) var isSyncing: Bool = false
    private(set) var statusMessage: String?
    private(set) var isFallbackMode: Bool = false
    private(set) var launchAtLogin: Bool = false
    private(set) var requiresLoginItemApproval: Bool = false
    private(set) var hasBackup: Bool = false
    var hideMenuBarIcon: Bool {
        didSet {
            if hideMenuBarIcon != oldValue {
                userDefaults.set(hideMenuBarIcon, forKey: Self.hideMenuBarIconKey)
            }
        }
    }

    var isMenuBarIconVisible: Bool {
        get { !hideMenuBarIcon }
        set { hideMenuBarIcon = !newValue }
    }

    var canReset: Bool {
        sourceWallpaper != nil || hasBackup
    }

    var appVersionString: String {
        if let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String,
           !version.isEmpty
        {
            return "v\(version)"
        }
        return "v1.0.0"
    }

    private let sourceStore: SourceStore
    private let renderer: any WallpaperRendering
    private let applier: any WallpaperApplying
    private let displayInspector: any DisplayInspecting
    private let loginItemManager: any LoginItemManaging
    private let userDefaults: UserDefaults
    private var displayMonitor: DisplayMonitor?

    private var syncGeneration: Int = 0
    private var activeSyncTask: Task<Void, Never>?
    private var selectSourceTask: Task<Void, Never>?
    private var restoreTask: Task<Void, Never>?
    private var previewTask: Task<Void, Never>?
    private var pruneTask: Task<Void, Never>?
    private var isOpeningPanel: Bool = false
    private var activeOpenPanel: NSOpenPanel?
    private var hasStarted: Bool = false
    private var loadedPreviewURL: URL?
    private var cachedMenuBarHeights: [DisplayGeometryKey: Int] = [:]

    init(
        sourceStore: SourceStore = SourceStore(),
        renderer: any WallpaperRendering = WallpaperRenderer(),
        applier: any WallpaperApplying = WallpaperApplier(),
        displayInspector: any DisplayInspecting = DisplayInspector(),
        loginItemManager: any LoginItemManaging = LoginItemManager(),
        userDefaults: UserDefaults = .standard
    ) {
        self.sourceStore = sourceStore
        self.renderer = renderer
        self.applier = applier
        self.displayInspector = displayInspector
        self.loginItemManager = loginItemManager
        self.userDefaults = userDefaults
        self.hideMenuBarIcon = userDefaults.object(forKey: Self.hideMenuBarIconKey) as? Bool ?? false
        self.hasBackup = applier.hasBackup
    }

    #if DEBUG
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
                menuBarHeightPx: 74,
                isBuiltIn: true
            ),
            DisplayProfile(
                displayID: 2,
                uuid: "PREVIEW-EXTERNAL",
                localizedName: "Studio Display",
                pixelWidth: 5120,
                pixelHeight: 2880,
                backingScaleFactor: 2.0,
                menuBarHeightPx: 50,
                isBuiltIn: false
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
            displays.map { ($0.uuid, .applied(wasUpscaled: false)) },
            uniquingKeysWith: { first, _ in first }
        )
        coordinator.launchAtLogin = true
        return coordinator
    }
    #endif

    func start() {
        guard !hasStarted else { return }
        hasStarted = true

        refreshLoginItemState()
        updateHasBackup(applier.hasBackup)
        sourceWallpaper = sourceStore.loadCurrentSource()

        let initialDisplays = displayInspector.connectedDisplays()
        updateDisplays(normalizeDisplays(initialDisplays).uiDisplays)

        let monitor = DisplayMonitor(
            onDisplaysChanged: { [weak self] in
                self?.scheduleReconcile(force: false)
            },
            onActiveSpaceChanged: { [weak self] in
                self?.catchUpActiveSpace()
            }
        )
        monitor.start()
        self.displayMonitor = monitor

        if sourceWallpaper != nil {
            scheduleReconcile(force: false, preloadedDisplays: initialDisplays)
        }
    }

    func stop() {
        activeSyncTask?.cancel()
        activeSyncTask = nil
        selectSourceTask?.cancel()
        selectSourceTask = nil
        restoreTask?.cancel()
        restoreTask = nil
        previewTask?.cancel()
        previewTask = nil
        pruneTask?.cancel()
        pruneTask = nil
        displayMonitor?.stop()
        displayMonitor = nil
        hasStarted = false
        isSyncing = false
    }

    func handleAppReopen() {
        if hideMenuBarIcon {
            hideMenuBarIcon = false
        }
    }

    func refreshPopoverState() {
        refreshLoginItemState()
        updateHasBackup(applier.hasBackup)
        updateDisplays(normalizeDisplays(displayInspector.connectedDisplays()).uiDisplays)
        if let source = sourceWallpaper, loadedPreviewURL != source.storedURL {
            loadPreviewThumbnail(for: source.storedURL)
        }
    }

    func resetWallpapers() {
        guard restoreTask == nil, !isSyncing else { return }
        restoreTask = Task { @MainActor [weak self] in
            guard let self else { return }
            defer { self.restoreTask = nil }
            await self.restoreOriginalWallpapers()
        }
    }

    func restoreOriginalWallpapers() async {
        syncGeneration += 1
        let generation = syncGeneration
        activeSyncTask?.cancel()
        activeSyncTask = nil
        selectSourceTask?.cancel()
        selectSourceTask = nil
        previewTask?.cancel()
        previewTask = nil
        pruneTask?.cancel()
        pruneTask = nil

        isSyncing = true
        statusMessage = nil
        // Clear selection before awaiting restore so concurrent display events cannot re-apply it.
        sourceWallpaper = nil
        previewImage = nil
        loadedPreviewURL = nil
        updateDisplayStates(
            Dictionary(
                displays.map { ($0.uuid, .idle) },
                uniquingKeysWith: { first, _ in first }
            )
        )
        updateIsFallbackMode(false)
        saveUpscaledFlags([:])

        defer {
            if generation == syncGeneration {
                isSyncing = false
            }
        }

        var restoreError: Error?
        if applier.hasBackup {
            do {
                try await applier.restoreBackup()
            } catch {
                restoreError = error
            }
        }

        guard generation == syncGeneration else { return }

        do {
            try sourceStore.clearSource()
        } catch {
            if restoreError == nil {
                restoreError = error
            }
        }

        updateHasBackup(applier.hasBackup)

        if let restoreError {
            statusMessage = "Could not restore original wallpapers: \(restoreError.localizedDescription)"
        }
    }

    func clearWallpaper() {
        syncGeneration += 1
        activeSyncTask?.cancel()
        activeSyncTask = nil
        selectSourceTask?.cancel()
        selectSourceTask = nil
        previewTask?.cancel()
        previewTask = nil
        pruneTask?.cancel()
        pruneTask = nil
        isSyncing = false

        do {
            try sourceStore.clearSource()
            statusMessage = nil
        } catch {
            statusMessage = "Could not clear wallpaper: \(error.localizedDescription)"
        }

        sourceWallpaper = nil
        previewImage = nil
        loadedPreviewURL = nil
        updateIsFallbackMode(false)
        updateDisplayStates(
            Dictionary(
                displays.map { ($0.uuid, .idle) },
                uniquingKeysWith: { first, _ in first }
            )
        )
        saveUpscaledFlags([:])
    }

    func dismissStatusMessage() {
        statusMessage = nil
    }

    func openLoginItemsSettings() {
        loginItemManager.openSystemSettings()
    }

    func reportDropError(_ message: String) {
        statusMessage = message
    }

    func chooseSourceWallpaper(dismissPopover: () -> Void = {}) {
        if let existingPanel = activeOpenPanel {
            NSApp.setActivationPolicy(.regular)
            NSApp.activate(ignoringOtherApps: true)
            existingPanel.orderFrontRegardless()
            existingPanel.makeKeyAndOrderFront(nil)
            return
        }

        guard !isOpeningPanel else { return }
        isOpeningPanel = true

        let previousPolicy = NSApp.activationPolicy()
        if previousPolicy != .regular {
            NSApp.setActivationPolicy(.regular)
        }
        NSApp.activate(ignoringOtherApps: true)
        dismissPopover()

        Task { @MainActor [weak self] in
            defer {
                self?.isOpeningPanel = false
                self?.activeOpenPanel = nil
                if previousPolicy != .regular {
                    NSApp.setActivationPolicy(previousPolicy)
                }
            }

            await Task.yield()
            guard let self else { return }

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
        syncGeneration += 1
        selectSourceTask?.cancel()
        activeSyncTask?.cancel()
        activeSyncTask = nil

        let store = sourceStore
        isSyncing = true
        statusMessage = nil

        selectSourceTask = Task { @MainActor [weak self] in
            guard let self else { return }
            let copyTask = Task.detached(priority: .userInitiated) {
                Result { try store.saveSource(from: url) }
            }
            let result = await withTaskCancellationHandler {
                await copyTask.value
            } onCancel: {
                copyTask.cancel()
            }

            guard !Task.isCancelled else { return }

            switch result {
            case let .success(saved):
                self.sourceWallpaper = saved
                if self.loadedPreviewURL != saved.storedURL {
                    self.loadPreviewThumbnail(for: saved.storedURL)
                }
                self.scheduleReconcile(force: false)
            case let .failure(error):
                self.isSyncing = false
                self.statusMessage = "Could not load image: \(error.localizedDescription)"
            }
        }
    }

    func refreshNow() {
        refreshLoginItemState()
        updateHasBackup(applier.hasBackup)
        scheduleReconcile(force: true)
    }

    func setLaunchAtLogin(_ enabled: Bool) {
        do {
            try loginItemManager.setEnabled(enabled)
            refreshLoginItemState()
            if enabled && requiresLoginItemApproval {
                statusMessage = "Approve Maskerade in System Settings > Login Items to finish enabling Launch at Login."
            } else if statusMessage?.contains("Login Items") == true || statusMessage?.contains("Launch at Login") == true {
                statusMessage = nil
            }
        } catch {
            refreshLoginItemState()
            statusMessage = "Launch at Login failed: \(error.localizedDescription)"
        }
    }

    private func scheduleReconcile(force: Bool, preloadedDisplays: [DisplayProfile]? = nil) {
        activeSyncTask?.cancel()
        activeSyncTask = Task { @MainActor [weak self] in
            await self?.reconcile(force: force, preloadedDisplays: preloadedDisplays)
        }
    }

    func reconcile(force: Bool, preloadedDisplays: [DisplayProfile]? = nil) async {
        syncGeneration += 1
        let generation = syncGeneration

        let previousStates = displayStates
        var renderingUUIDs: Set<String> = []
        var didCommitFinalStates = false

        defer {
            if generation == syncGeneration {
                isSyncing = false
                if !didCommitFinalStates {
                    for uuid in renderingUUIDs where displayStates[uuid] == .rendering {
                        displayStates[uuid] = previousStates[uuid] ?? .idle
                    }
                }
            }
        }

        guard !Task.isCancelled else { return }

        let normalized = normalizeDisplays(preloadedDisplays ?? displayInspector.connectedDisplays())
        updateDisplays(normalized.uiDisplays)

        guard let source = sourceWallpaper else {
            updateDisplayStates(
                Dictionary(
                    normalized.uiDisplays.map { ($0.uuid, .idle) },
                    uniquingKeysWith: { first, _ in first }
                )
            )
            didCommitFinalStates = true
            return
        }

        guard !normalized.uiDisplays.isEmpty else {
            updateDisplayStates([:])
            didCommitFinalStates = true
            return
        }

        guard !normalized.reconcilableDisplays.isEmpty else {
            updateDisplayStates(
                Dictionary(
                    normalized.uiDisplays.map { ($0.uuid, previousStates[$0.uuid] ?? .idle) },
                    uniquingKeysWith: { first, _ in first }
                )
            )
            didCommitFinalStates = true
            return
        }

        var displaysNeedingRenderByURL: [URL: [DisplayProfile]] = [:]
        var uniqueRenderJobs: [(display: DisplayProfile, targetURL: URL)] = []
        var cachedAssignments: [String: URL] = [:]

        for display in normalized.reconcilableDisplays {
            let targetURL = sourceStore.renderedURL(
                for: source,
                display: display,
                cornerRadiusPoints: renderer.cornerRadiusPoints
            )
            if !force, FileManager.default.fileExists(atPath: targetURL.path) {
                cachedAssignments[display.uuid] = targetURL
            } else {
                if displaysNeedingRenderByURL[targetURL] == nil {
                    uniqueRenderJobs.append((display, targetURL))
                }
                displaysNeedingRenderByURL[targetURL, default: []].append(display)
            }
        }

        let didRenderAny = !uniqueRenderJobs.isEmpty
        if didRenderAny || force {
            isSyncing = true
            statusMessage = nil
            for group in displaysNeedingRenderByURL.values {
                for display in group {
                    displayStates[display.uuid] = .rendering
                    renderingUUIDs.insert(display.uuid)
                }
            }
        }

        let store = sourceStore
        let renderer = self.renderer
        let renderOutcomes: [URL: Result<(URL, Bool), Error>]
        if didRenderAny {
            let jobs = uniqueRenderJobs
            let renderTask = Task.detached(priority: .userInitiated) {
                await withTaskGroup(
                    of: (URL, Result<(URL, Bool), Error>).self,
                    returning: [URL: Result<(URL, Bool), Error>].self
                ) { group in
                    let maxConcurrent = 2
                    var iterator = jobs.makeIterator()

                    for _ in 0..<min(maxConcurrent, jobs.count) {
                        if let job = iterator.next() {
                            group.addTask {
                                if Task.isCancelled {
                                    return (job.targetURL, .failure(CancellationError()))
                                }
                                do {
                                    let rendered = try renderer.render(
                                        sourceURL: source.storedURL,
                                        for: job.display,
                                        to: job.targetURL
                                    )
                                    return (job.targetURL, .success((rendered.outputURL, rendered.wasUpscaled)))
                                } catch {
                                    return (job.targetURL, .failure(error))
                                }
                            }
                        }
                    }

                    var collected: [URL: Result<(URL, Bool), Error>] = [:]
                    while let (targetURL, outcome) = await group.next() {
                        collected[targetURL] = outcome
                        if !Task.isCancelled, let nextJob = iterator.next() {
                            group.addTask {
                                if Task.isCancelled {
                                    return (nextJob.targetURL, .failure(CancellationError()))
                                }
                                do {
                                    let rendered = try renderer.render(
                                        sourceURL: source.storedURL,
                                        for: nextJob.display,
                                        to: nextJob.targetURL
                                    )
                                    return (nextJob.targetURL, .success((rendered.outputURL, rendered.wasUpscaled)))
                                } catch {
                                    return (nextJob.targetURL, .failure(error))
                                }
                            }
                        }
                    }
                    return collected
                }
            }
            renderOutcomes = await withTaskCancellationHandler {
                await renderTask.value
            } onCancel: {
                renderTask.cancel()
            }
        } else {
            renderOutcomes = [:]
        }

        guard generation == syncGeneration, !Task.isCancelled else { return }

        var upscaledFlags = loadUpscaledFlags()
        var upscaledFlagsChanged = false
        var assignments: [String: URL] = cachedAssignments
        var updatedStates: [String: DisplaySyncState] = Dictionary(
            normalized.uiDisplays.map { ($0.uuid, previousStates[$0.uuid] ?? .idle) },
            uniquingKeysWith: { first, _ in first }
        )
        var firstError: String?

        for (uuid, targetURL) in cachedAssignments {
            let wasUpscaled: Bool
            if let persisted = upscaledFlags[targetURL.lastPathComponent] {
                wasUpscaled = persisted
            } else if case let .applied(previousFlag) = previousStates[uuid] {
                wasUpscaled = previousFlag
            } else {
                wasUpscaled = false
            }
            updatedStates[uuid] = .applied(wasUpscaled: wasUpscaled)
        }

        for (targetURL, groupDisplays) in displaysNeedingRenderByURL {
            guard let outcome = renderOutcomes[targetURL] else { continue }
            switch outcome {
            case let .success((url, wasUpscaled)):
                upscaledFlags[url.lastPathComponent] = wasUpscaled
                upscaledFlagsChanged = true
                for display in groupDisplays {
                    assignments[display.uuid] = url
                    updatedStates[display.uuid] = .applied(wasUpscaled: wasUpscaled)
                }
            case let .failure(error):
                for display in groupDisplays {
                    updatedStates[display.uuid] = .failed(error.localizedDescription)
                }
                if firstError == nil {
                    firstError = error.localizedDescription
                }
            }
        }

        if !assignments.isEmpty {
            let applyMode = await applier.applyAllSpaces(assignments: assignments, force: force)
            guard generation == syncGeneration, !Task.isCancelled else {
                if upscaledFlagsChanged {
                    saveUpscaledFlags(upscaledFlags)
                }
                return
            }

            updateHasBackup(applier.hasBackup)

            switch applyMode {
            case .indexPlistUpdated, .alreadyInSync:
                updateIsFallbackMode(false)
                statusMessage = firstError
            case let .workspaceFallback(reason, failedDisplayUUIDs):
                updateIsFallbackMode(true)
                for uuid in failedDisplayUUIDs {
                    updatedStates[uuid] = .failed(reason)
                }
                let fallbackMessage = "Active Space fallback: \(reason)"
                if let firstError {
                    statusMessage = "\(firstError) (\(fallbackMessage))"
                } else {
                    statusMessage = fallbackMessage
                }
            }

            updateDisplayStates(updatedStates)
            didCommitFinalStates = true

            if (didRenderAny || applyMode != .alreadyInSync), normalized.skippedCount == 0 {
                let activePrefix = "\(source.sha256Prefix)_"
                let prunedFlags = upscaledFlags.filter { $0.key.hasPrefix(activePrefix) }
                if prunedFlags.count != upscaledFlags.count {
                    upscaledFlags = prunedFlags
                    upscaledFlagsChanged = true
                }

                let hashPrefix = source.sha256Prefix
                pruneTask?.cancel()
                pruneTask = Task.detached(priority: .utility) {
                    guard !Task.isCancelled else { return }
                    store.pruneRenderedCache(keepingHashPrefix: hashPrefix)
                }
            }

            if upscaledFlagsChanged {
                saveUpscaledFlags(upscaledFlags)
            }
        } else {
            if upscaledFlagsChanged {
                saveUpscaledFlags(upscaledFlags)
            }
            updateDisplayStates(updatedStates)
            didCommitFinalStates = true
            if let firstError {
                statusMessage = firstError
            }
        }
    }

    private func catchUpActiveSpace() {
        guard !isSyncing, let source = sourceWallpaper else { return }
        let normalized = normalizeDisplays(displayInspector.connectedDisplays())
        updateDisplays(normalized.uiDisplays)

        var assignments: [String: URL] = [:]
        for display in normalized.reconcilableDisplays {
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
        _ = applier.catchUpActiveSpace(assignments: assignments, force: false)
    }

    private func normalizeDisplays(_ rawDisplays: [DisplayProfile]) -> NormalizedDisplays {
        var seenUUIDs: Set<String> = []
        let uniqueDisplays = rawDisplays.filter { seenUUIDs.insert($0.uuid).inserted }

        if displayInspector.isMenuBarAutoHiddenOnDesktop {
            cachedMenuBarHeights.removeAll()
            return NormalizedDisplays(
                uiDisplays: uniqueDisplays,
                reconcilableDisplays: uniqueDisplays,
                skippedCount: 0
            )
        }

        var uiDisplays: [DisplayProfile] = []
        var reconcilableDisplays: [DisplayProfile] = []
        var skippedCount = 0

        for display in uniqueDisplays {
            let key = DisplayGeometryKey(
                uuid: display.uuid,
                pixelWidth: display.pixelWidth,
                pixelHeight: display.pixelHeight,
                backingScaleFactor: display.backingScaleFactor
            )

            if display.menuBarHeightPx > 0 {
                cachedMenuBarHeights[key] = display.menuBarHeightPx
                uiDisplays.append(display)
                reconcilableDisplays.append(display)
            } else if let cachedHeight = cachedMenuBarHeights[key] {
                let normalized = display.withMenuBarHeightPx(cachedHeight)
                uiDisplays.append(normalized)
                reconcilableDisplays.append(normalized)
            } else {
                uiDisplays.append(display)
                skippedCount += 1
            }
        }

        return NormalizedDisplays(
            uiDisplays: uiDisplays,
            reconcilableDisplays: reconcilableDisplays,
            skippedCount: skippedCount
        )
    }

    private func loadUpscaledFlags() -> [String: Bool] {
        userDefaults.dictionary(forKey: Self.upscaledFlagsKey) as? [String: Bool] ?? [:]
    }

    private func saveUpscaledFlags(_ flags: [String: Bool]) {
        if flags.isEmpty {
            userDefaults.removeObject(forKey: Self.upscaledFlagsKey)
        } else {
            userDefaults.set(flags, forKey: Self.upscaledFlagsKey)
        }
    }

    private func loadPreviewThumbnail(for url: URL) {
        previewTask?.cancel()
        previewTask = Task { @MainActor [weak self] in
            let decodeTask = Task.detached(priority: .userInitiated) { () -> CGImage? in
                guard !Task.isCancelled else { return nil }
                let options: [CFString: Any] = [
                    kCGImageSourceCreateThumbnailFromImageAlways: true,
                    kCGImageSourceCreateThumbnailWithTransform: true,
                    kCGImageSourceThumbnailMaxPixelSize: 560,
                ]
                guard let source = CGImageSourceCreateWithURL(url as CFURL, nil) else {
                    return nil
                }
                return CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary)
            }
            let cgImage = await withTaskCancellationHandler {
                await decodeTask.value
            } onCancel: {
                decodeTask.cancel()
            }

            guard !Task.isCancelled, let self, self.sourceWallpaper?.storedURL == url else {
                return
            }

            if let cgImage {
                self.loadedPreviewURL = url
                self.previewImage = NSImage(
                    cgImage: cgImage,
                    size: NSSize(width: cgImage.width, height: cgImage.height)
                )
            } else {
                self.loadedPreviewURL = nil
                self.previewImage = nil
            }
        }
    }

    private func refreshLoginItemState() {
        let status = loginItemManager.status
        let enabled = status == .enabled
        let approval = status == .requiresApproval
        if launchAtLogin != enabled {
            launchAtLogin = enabled
        }
        if requiresLoginItemApproval != approval {
            requiresLoginItemApproval = approval
        }
    }

    private func updateDisplays(_ newDisplays: [DisplayProfile]) {
        if displays != newDisplays {
            displays = newDisplays
        }
    }

    private func updateDisplayStates(_ newStates: [String: DisplaySyncState]) {
        if displayStates != newStates {
            displayStates = newStates
        }
    }

    private func updateHasBackup(_ newValue: Bool) {
        if hasBackup != newValue {
            hasBackup = newValue
        }
    }

    private func updateIsFallbackMode(_ newValue: Bool) {
        if isFallbackMode != newValue {
            isFallbackMode = newValue
        }
    }
}
