import AppKit
import Foundation
import ImageIO
import Observation
#if DEBUG
import ServiceManagement
#endif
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

    private struct RenderJob {
        let source: SourceWallpaper
        let display: DisplayProfile
        let targetURL: URL
    }

    private(set) var library: WallpaperLibrary = .empty
    private(set) var selectedScope: WallpaperScope = .allDisplays
    private(set) var thumbnails: [String: NSImage] = [:]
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

    var sourceWallpaper: SourceWallpaper? {
        library.defaultPlaylist.assetIDs.first.flatMap { library.assets[$0] }
    }

    var activePlaylist: WallpaperPlaylist {
        library.playlist(for: selectedScope)
    }

    var activeAssets: [SourceWallpaper] {
        library.assets(for: selectedScope)
    }

    var previewImage: NSImage? {
        activeAssets.first.flatMap { thumbnails[$0.sha256Prefix] }
    }

    var isSelectedDisplayOverridden: Bool {
        guard case let .display(uuid) = selectedScope else { return false }
        return library.hasOverride(for: uuid)
    }

    var hasAnyWallpaper: Bool {
        !library.isEmpty
    }

    var canReset: Bool {
        !library.isEmpty || hasBackup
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
    private var fallbackScheduler: FallbackShuffleScheduler?

    private var syncGeneration: Int = 0
    private var activeSyncTask: Task<Void, Never>?
    private var selectSourceTask: Task<Void, Never>?
    private var restoreTask: Task<Void, Never>?
    private var thumbnailTasks: [String: Task<Void, Never>] = [:]
    private var pruneTask: Task<Void, Never>?
    private var isOpeningPanel: Bool = false
    private var activeOpenPanel: NSOpenPanel?
    private var hasStarted: Bool = false
    private var didRunFallbackLoginTrigger: Bool = false
    private var isApplyBlocked: Bool = false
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

        self.fallbackScheduler = FallbackShuffleScheduler { [weak self] updates in
            guard let self, !updates.isEmpty else { return }
            _ = self.applier.applyActiveSpace(assignments: updates, force: false)
        }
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
        let previewAsset = SourceWallpaper(
            storedURL: URL(fileURLWithPath: "/tmp/\(fileName)"),
            originalFileName: fileName,
            originalPath: "/Pictures/Wallpapers/\(fileName)",
            sha256Prefix: "preview",
            outputExtension: "jpg"
        )
        coordinator.library = WallpaperLibrary(
            assets: [previewAsset.sha256Prefix: previewAsset],
            defaultPlaylist: WallpaperPlaylist(assetIDs: [previewAsset.sha256Prefix])
        )
        if let previewImage {
            coordinator.thumbnails[previewAsset.sha256Prefix] = previewImage
        }
        coordinator.displays = displays
        coordinator.displayStates = Dictionary(
            displays.map { ($0.uuid, .applied(wasUpscaled: false)) },
            uniquingKeysWith: { first, _ in first }
        )
        coordinator.launchAtLogin = true
        return coordinator
    }

    private struct PreviewDisplayInspector: DisplayInspecting {
        let previewDisplays: [DisplayProfile]
        var isMenuBarAutoHiddenOnDesktop: Bool { false }
        func connectedDisplays() -> [DisplayProfile] { previewDisplays }
        func screen(for uuid: String) -> NSScreen? { nil }
    }

    private struct PreviewLoginItemManager: LoginItemManaging {
        var status: SMAppService.Status { .enabled }
        var isEnabled: Bool { true }
        var requiresApproval: Bool { false }
        func setEnabled(_ enabled: Bool) throws {}
        func openSystemSettings() {}
    }

    static func makeShowcasePreview(
        displays: [DisplayProfile],
        defaultThumbnails: [(id: String, fileName: String, image: NSImage)],
        customDisplayUUID: String?,
        customThumbnails: [(id: String, fileName: String, image: NSImage)],
        userDefaults: UserDefaults
    ) -> WallpaperCoordinator {
        let coordinator = WallpaperCoordinator(
            displayInspector: PreviewDisplayInspector(previewDisplays: displays),
            loginItemManager: PreviewLoginItemManager(),
            userDefaults: userDefaults
        )
        var assets: [String: SourceWallpaper] = [:]
        var defaultIDs: [String] = []
        for item in defaultThumbnails {
            let asset = SourceWallpaper(
                storedURL: URL(fileURLWithPath: "/tmp/\(item.fileName)"),
                originalFileName: item.fileName,
                originalPath: "/Pictures/Wallpapers/\(item.fileName)",
                sha256Prefix: item.id,
                outputExtension: "jpg"
            )
            assets[item.id] = asset
            defaultIDs.append(item.id)
            coordinator.thumbnails[item.id] = item.image
        }

        var overrides: [String: WallpaperPlaylist] = [:]
        if let customDisplayUUID, !customThumbnails.isEmpty {
            var customIDs: [String] = []
            for item in customThumbnails {
                let asset = SourceWallpaper(
                    storedURL: URL(fileURLWithPath: "/tmp/\(item.fileName)"),
                    originalFileName: item.fileName,
                    originalPath: "/Pictures/Wallpapers/\(item.fileName)",
                    sha256Prefix: item.id,
                    outputExtension: "jpg"
                )
                assets[item.id] = asset
                customIDs.append(item.id)
                coordinator.thumbnails[item.id] = item.image
            }
            overrides[customDisplayUUID] = WallpaperPlaylist(
                assetIDs: customIDs,
                shuffle: ShuffleSettings(interval: .every30Minutes, order: .random)
            )
        }

        coordinator.library = WallpaperLibrary(
            assets: assets,
            defaultPlaylist: WallpaperPlaylist(
                assetIDs: defaultIDs,
                shuffle: ShuffleSettings(interval: .every30Minutes, order: .random)
            ),
            displayOverrides: overrides
        )
        coordinator.displays = displays
        coordinator.displayStates = Dictionary(
            displays.map { ($0.uuid, .applied(wasUpscaled: false)) },
            uniquingKeysWith: { first, _ in first }
        )
        coordinator.launchAtLogin = true
        return coordinator
    }
    #endif

    func hasOverride(for displayUUID: String) -> Bool {
        library.hasOverride(for: displayUUID)
    }

    func effectiveAssetCount(for displayUUID: String) -> Int {
        library.effectivePlaylist(for: displayUUID).assetIDs.count
    }

    func thumbnail(for asset: SourceWallpaper) -> NSImage? {
        thumbnails[asset.sha256Prefix]
    }

    func selectScope(_ scope: WallpaperScope) {
        if case let .display(uuid) = scope,
           !displays.contains(where: { $0.uuid == uuid })
        {
            selectedScope = .allDisplays
        } else {
            selectedScope = scope
        }
        ensureThumbnailsLoaded(for: activeAssets)
    }

    func start() {
        guard !hasStarted else { return }
        hasStarted = true
        didRunFallbackLoginTrigger = false

        refreshLoginItemState()
        updateHasBackup(applier.hasBackup)
        library = sourceStore.loadLibrary()

        let initialDisplays = displayInspector.connectedDisplays()
        updateDisplays(normalizeDisplays(initialDisplays).uiDisplays)

        let monitor = DisplayMonitor(
            onDisplaysChanged: { [weak self] in
                self?.scheduleReconcile(force: false)
            },
            onActiveSpaceChanged: { [weak self] in
                self?.catchUpActiveSpace()
            },
            onWake: { [weak self] in
                self?.fallbackScheduler?.handleWake()
            }
        )
        monitor.start()
        self.displayMonitor = monitor

        if !library.isEmpty {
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
        cancelAllThumbnailTasks()
        pruneTask?.cancel()
        pruneTask = nil
        displayMonitor?.stop()
        displayMonitor = nil
        fallbackScheduler?.stop()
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
        ensureThumbnailsLoaded(for: activeAssets)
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
        cancelAllThumbnailTasks()
        pruneTask?.cancel()
        pruneTask = nil
        fallbackScheduler?.stop()

        isSyncing = true
        isApplyBlocked = false
        statusMessage = nil
        // Clear selection before awaiting restore so concurrent display events cannot re-apply it.
        library = .empty
        selectedScope = .allDisplays
        thumbnails.removeAll()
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
        cancelAllThumbnailTasks()
        pruneTask?.cancel()
        pruneTask = nil
        fallbackScheduler?.stop()
        isSyncing = false
        isApplyBlocked = false

        do {
            try sourceStore.clearSource()
            statusMessage = nil
        } catch {
            statusMessage = "Could not clear wallpaper: \(error.localizedDescription)"
        }

        library = .empty
        selectedScope = .allDisplays
        thumbnails.removeAll()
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
        chooseWallpapers(append: false, for: selectedScope, dismissPopover: dismissPopover)
    }

    func chooseWallpapers(
        append: Bool = false,
        for scope: WallpaperScope? = nil,
        dismissPopover: () -> Void = {}
    ) {
        if let existingPanel = activeOpenPanel {
            NSApp.setActivationPolicy(.regular)
            NSApp.activate(ignoringOtherApps: true)
            existingPanel.orderFrontRegardless()
            existingPanel.makeKeyAndOrderFront(nil)
            return
        }

        guard !isOpeningPanel else { return }
        isOpeningPanel = true

        let targetScope = scope ?? selectedScope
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
            panel.title = append ? "Add Wallpapers" : "Choose Wallpapers"
            panel.prompt = append ? "Add" : "Select"
            panel.allowedContentTypes = [.image]
            panel.allowsMultipleSelection = true
            panel.canChooseDirectories = true
            panel.canChooseFiles = true

            if let currentPath = self.library.assets(for: targetScope).first?.originalPath
                ?? self.sourceWallpaper?.originalPath
            {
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

            guard response == .OK, !panel.urls.isEmpty else {
                return
            }

            self.importWallpapers(from: panel.urls, append: append, for: targetScope)
        }
    }

    func selectSource(url: URL) {
        importWallpapers(from: [url], append: false, for: .allDisplays)
    }

    func importWallpapers(
        from urls: [URL],
        append: Bool,
        for scope: WallpaperScope? = nil
    ) {
        guard !urls.isEmpty else { return }
        let targetScope = scope ?? selectedScope

        syncGeneration += 1
        selectSourceTask?.cancel()
        activeSyncTask?.cancel()
        activeSyncTask = nil

        let store = sourceStore
        isSyncing = true
        statusMessage = nil

        selectSourceTask = Task { @MainActor [weak self] in
            guard let self else { return }
            let importTask = Task.detached(priority: .userInitiated) {
                store.importAssets(from: urls)
            }
            let result = await withTaskCancellationHandler {
                await importTask.value
            } onCancel: {
                importTask.cancel()
            }

            guard !Task.isCancelled else { return }

            guard !result.imported.isEmpty else {
                self.isSyncing = false
                let detail = result.firstErrorDescription ?? "No supported images were found."
                self.statusMessage = "Could not load image: \(detail)"
                return
            }

            var updatedLibrary = self.library
            updatedLibrary.registerAssets(result.imported)

            var playlist: WallpaperPlaylist
            if append {
                playlist = updatedLibrary.playlist(for: targetScope)
                playlist.appendAssetIDs(result.imported.map(\.sha256Prefix))
            } else {
                let existingShuffle = updatedLibrary.playlist(for: targetScope).shuffle
                playlist = WallpaperPlaylist(
                    assetIDs: result.imported.map(\.sha256Prefix),
                    shuffle: existingShuffle
                )
            }
            updatedLibrary.setPlaylist(playlist, for: targetScope)

            do {
                try store.saveLibrary(updatedLibrary)
            } catch {
                self.isSyncing = false
                self.statusMessage = "Could not save wallpaper list: \(error.localizedDescription)"
                return
            }

            self.library = updatedLibrary
            self.pruneUnusedThumbnails()
            self.ensureThumbnailsLoaded(for: self.activeAssets)

            if result.skippedCount > 0, let firstError = result.firstErrorDescription {
                self.statusMessage = "Skipped \(result.skippedCount) item(s): \(firstError)"
            }

            self.scheduleReconcile(force: false)
        }
    }

    func removeAsset(_ assetID: String, from scope: WallpaperScope? = nil) {
        let targetScope = scope ?? selectedScope
        var updatedLibrary = library
        var playlist = updatedLibrary.playlist(for: targetScope)
        let beforeCount = playlist.assetIDs.count
        playlist.removeAssetID(assetID)
        guard playlist.assetIDs.count != beforeCount else { return }

        updatedLibrary.setPlaylist(playlist, for: targetScope)
        commitLibraryMutation(updatedLibrary)
    }

    func useDefaultForDisplay(_ displayUUID: String) {
        guard library.hasOverride(for: displayUUID) else { return }
        var updatedLibrary = library
        updatedLibrary.removeOverride(for: displayUUID)
        commitLibraryMutation(updatedLibrary)
    }

    func updateShuffleInterval(_ interval: ShuffleInterval, for scope: WallpaperScope? = nil) {
        let targetScope = scope ?? selectedScope
        var updatedLibrary = library
        var playlist = updatedLibrary.playlist(for: targetScope)
        guard playlist.shuffle.interval != interval else { return }
        playlist.shuffle.interval = interval
        updatedLibrary.setPlaylist(playlist, for: targetScope)
        commitLibraryMutation(updatedLibrary)
    }

    func updateShuffleOrder(_ order: ShuffleOrder, for scope: WallpaperScope? = nil) {
        let targetScope = scope ?? selectedScope
        var updatedLibrary = library
        var playlist = updatedLibrary.playlist(for: targetScope)
        guard playlist.shuffle.order != order else { return }
        playlist.shuffle.order = order
        updatedLibrary.setPlaylist(playlist, for: targetScope)
        commitLibraryMutation(updatedLibrary)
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

    private func commitLibraryMutation(_ updatedLibrary: WallpaperLibrary) {
        do {
            try sourceStore.saveLibrary(updatedLibrary)
        } catch {
            statusMessage = "Could not save wallpaper list: \(error.localizedDescription)"
            return
        }

        library = updatedLibrary
        pruneUnusedThumbnails()
        ensureThumbnailsLoaded(for: activeAssets)
        scheduleReconcile(force: false)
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

        guard !library.isEmpty else {
            fallbackScheduler?.configure(assignments: [:], active: false)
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
            fallbackScheduler?.configure(assignments: [:], active: false)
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

        let currentLibrary = library
        var displayPlan: [(display: DisplayProfile, playlist: WallpaperPlaylist, expectedURLs: [URL])] = []
        var displaysNeedingRenderByURL: [URL: Set<String>] = [:]
        var uniqueRenderJobs: [RenderJob] = []
        var cachedURLs: Set<URL> = []

        for display in normalized.reconcilableDisplays {
            let playlist = currentLibrary.effectivePlaylist(for: display.uuid)
            let assets = currentLibrary.resolveAssets(for: playlist)
            guard !assets.isEmpty else { continue }

            var expectedURLs: [URL] = []
            expectedURLs.reserveCapacity(assets.count)

            for asset in assets {
                let targetURL = sourceStore.renderedURL(
                    for: asset,
                    display: display,
                    cornerRadiusPoints: renderer.cornerRadiusPoints
                )
                expectedURLs.append(targetURL)

                if !force, FileManager.default.fileExists(atPath: targetURL.path) {
                    cachedURLs.insert(targetURL)
                } else {
                    if displaysNeedingRenderByURL[targetURL] == nil {
                        uniqueRenderJobs.append(RenderJob(source: asset, display: display, targetURL: targetURL))
                    }
                    displaysNeedingRenderByURL[targetURL, default: []].insert(display.uuid)
                }
            }

            displayPlan.append((display, playlist, expectedURLs))
        }

        let didRenderAny = !uniqueRenderJobs.isEmpty
        if didRenderAny || force {
            isSyncing = true
            statusMessage = nil
            for displayUUIDs in displaysNeedingRenderByURL.values {
                for uuid in displayUUIDs {
                    displayStates[uuid] = .rendering
                    renderingUUIDs.insert(uuid)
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
                                        sourceURL: job.source.storedURL,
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
                                        sourceURL: nextJob.source.storedURL,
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
        var assignments: [String: DisplayWallpaperAssignment] = [:]
        var updatedStates: [String: DisplaySyncState] = Dictionary(
            normalized.uiDisplays.map { ($0.uuid, previousStates[$0.uuid] ?? .idle) },
            uniquingKeysWith: { first, _ in first }
        )
        var firstError: String?

        // Mark displays with no effective wallpapers as idle.
        let plannedUUIDs = Set(displayPlan.map(\.display.uuid))
        for display in normalized.reconcilableDisplays where !plannedUUIDs.contains(display.uuid) {
            updatedStates[display.uuid] = .idle
        }

        for (targetURL, outcome) in renderOutcomes {
            switch outcome {
            case let .success((url, wasUpscaled)):
                upscaledFlags[url.lastPathComponent] = wasUpscaled
                upscaledFlagsChanged = true
            case let .failure(error):
                if firstError == nil {
                    firstError = error.localizedDescription
                }
                _ = targetURL
            }
        }

        for plan in displayPlan {
            var resolvedURLs: [URL] = []
            var displayError: String?
            var displayUpscaled = false

            for targetURL in plan.expectedURLs {
                if let outcome = renderOutcomes[targetURL] {
                    switch outcome {
                    case let .success((url, wasUpscaled)):
                        resolvedURLs.append(url)
                        if wasUpscaled {
                            displayUpscaled = true
                        }
                    case let .failure(error):
                        if displayError == nil {
                            displayError = error.localizedDescription
                        }
                    }
                } else if cachedURLs.contains(targetURL) {
                    resolvedURLs.append(targetURL)
                    let cachedUpscaled: Bool
                    if let persisted = upscaledFlags[targetURL.lastPathComponent] {
                        cachedUpscaled = persisted
                    } else if case let .applied(previousFlag) = previousStates[plan.display.uuid] {
                        cachedUpscaled = previousFlag
                    } else {
                        cachedUpscaled = false
                    }
                    if cachedUpscaled {
                        displayUpscaled = true
                    }
                }
            }

            if resolvedURLs.count > 1 {
                assignments[plan.display.uuid] = .shuffle(urls: resolvedURLs, settings: plan.playlist.shuffle)
                updatedStates[plan.display.uuid] = .applied(wasUpscaled: displayUpscaled)
            } else if let singleURL = resolvedURLs.first {
                assignments[plan.display.uuid] = .single(singleURL)
                updatedStates[plan.display.uuid] = .applied(wasUpscaled: displayUpscaled)
            } else if let displayError {
                updatedStates[plan.display.uuid] = .failed(displayError)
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

            var shouldPruneCache = didRenderAny || applyMode != .alreadyInSync
            switch applyMode {
            case .indexPlistUpdated, .alreadyInSync:
                isApplyBlocked = false
                updateIsFallbackMode(false)
                fallbackScheduler?.configure(assignments: assignments, active: false)
                statusMessage = firstError
            case let .workspaceFallback(reason, failedDisplayUUIDs):
                isApplyBlocked = false
                updateIsFallbackMode(true)
                fallbackScheduler?.configure(assignments: assignments, active: true)
                if !didRunFallbackLoginTrigger {
                    didRunFallbackLoginTrigger = true
                    fallbackScheduler?.handleLogin()
                }
                for uuid in failedDisplayUUIDs {
                    updatedStates[uuid] = .failed(reason)
                }
                let hasShuffleFallback = assignments.values.contains(where: \.isShuffle)
                let fallbackMessage = hasShuffleFallback
                    ? "Active Space fallback (shuffle runs while Maskerade is open): \(reason)"
                    : "Active Space fallback: \(reason)"
                if let firstError {
                    statusMessage = "\(firstError) (\(fallbackMessage))"
                } else {
                    statusMessage = fallbackMessage
                }
            case let .failed(reason):
                isApplyBlocked = true
                shouldPruneCache = false
                updateIsFallbackMode(false)
                fallbackScheduler?.configure(assignments: [:], active: false)
                for uuid in assignments.keys {
                    updatedStates[uuid] = .failed(reason)
                }
                if let firstError {
                    statusMessage = "\(firstError) (\(reason))"
                } else {
                    statusMessage = reason
                }
            }

            updateDisplayStates(updatedStates)
            didCommitFinalStates = true

            if shouldPruneCache, normalized.skippedCount == 0 {
                let activeHashes = currentLibrary.allReferencedAssetIDs
                let activePrefixes = activeHashes.map { "\($0)_" }
                let prunedFlags = upscaledFlags.filter { entry in
                    activePrefixes.contains { entry.key.hasPrefix($0) }
                }
                if prunedFlags.count != upscaledFlags.count {
                    upscaledFlags = prunedFlags
                    upscaledFlagsChanged = true
                }

                pruneTask?.cancel()
                pruneTask = Task.detached(priority: .utility) {
                    guard !Task.isCancelled else { return }
                    store.pruneRenderedCache(keepingHashPrefixes: activeHashes)
                }
            }

            if upscaledFlagsChanged {
                saveUpscaledFlags(upscaledFlags)
            }
        } else {
            fallbackScheduler?.configure(assignments: [:], active: false)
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
        guard !isSyncing, !library.isEmpty, !isApplyBlocked else { return }
        let normalized = normalizeDisplays(displayInspector.connectedDisplays())
        updateDisplays(normalized.uiDisplays)

        var assignments: [String: DisplayWallpaperAssignment] = [:]
        for display in normalized.reconcilableDisplays {
            let playlist = library.effectivePlaylist(for: display.uuid)
            let assets = library.resolveAssets(for: playlist)
            let cachedURLs = assets.compactMap { asset -> URL? in
                let targetURL = sourceStore.renderedURL(
                    for: asset,
                    display: display,
                    cornerRadiusPoints: renderer.cornerRadiusPoints
                )
                return FileManager.default.fileExists(atPath: targetURL.path) ? targetURL : nil
            }
            if cachedURLs.count > 1 {
                assignments[display.uuid] = .shuffle(urls: cachedURLs, settings: playlist.shuffle)
            } else if let first = cachedURLs.first {
                assignments[display.uuid] = .single(first)
            }
        }

        guard !assignments.isEmpty else { return }

        if isFallbackMode, let fallbackScheduler {
            let activeURLs = fallbackScheduler.resolvedActiveAssignments(from: assignments)
            _ = applier.catchUpActiveSpace(assignments: activeURLs.mapValues { .single($0) }, force: false)
        } else {
            let displaysNeedingSync = applier.catchUpActiveSpace(assignments: assignments, force: false)
            if !displaysNeedingSync.isEmpty {
                scheduleReconcile(force: false)
            }
        }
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

    private func ensureThumbnailsLoaded(for assets: [SourceWallpaper]) {
        for asset in assets {
            let id = asset.sha256Prefix
            if thumbnails[id] != nil || thumbnailTasks[id] != nil {
                continue
            }
            let url = asset.storedURL
            let maxPixelSize = assets.count == 1 ? 560 : 280
            thumbnailTasks[id] = Task { @MainActor [weak self] in
                let decodeTask = Task.detached(priority: .userInitiated) { () -> CGImage? in
                    guard !Task.isCancelled else { return nil }
                    let options: [CFString: Any] = [
                        kCGImageSourceCreateThumbnailFromImageAlways: true,
                        kCGImageSourceCreateThumbnailWithTransform: true,
                        kCGImageSourceThumbnailMaxPixelSize: maxPixelSize,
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

                guard !Task.isCancelled, let self else { return }
                self.thumbnailTasks.removeValue(forKey: id)
                guard self.library.assets[id] != nil else { return }

                if let cgImage {
                    self.thumbnails[id] = NSImage(
                        cgImage: cgImage,
                        size: NSSize(width: cgImage.width, height: cgImage.height)
                    )
                }
            }
        }
    }

    private func pruneUnusedThumbnails() {
        let validIDs = Set(library.assets.keys)
        for id in Array(thumbnails.keys) where !validIDs.contains(id) {
            thumbnails.removeValue(forKey: id)
        }
        for id in Array(thumbnailTasks.keys) where !validIDs.contains(id) {
            thumbnailTasks.removeValue(forKey: id)?.cancel()
        }
    }

    private func cancelAllThumbnailTasks() {
        for task in thumbnailTasks.values {
            task.cancel()
        }
        thumbnailTasks.removeAll()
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
        if case let .display(uuid) = selectedScope,
           !newDisplays.contains(where: { $0.uuid == uuid })
        {
            selectedScope = .allDisplays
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
