import AppKit
import Foundation
import Observation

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

    private enum TaskKey {
        static let operation = "operation"
    }

    private enum ActiveOperationKind {
        case reconcile
        case importWallpapers
        case mutateLibrary
        case restore
    }

    private(set) var library: WallpaperLibrary = .empty
    private(set) var selectedScope: WallpaperScope = .allDisplays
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

    var thumbnails: [String: NSImage] {
        thumbnailCache.images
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
        activeAssets.first.flatMap { thumbnailCache.images[$0.sha256Prefix] }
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

    private let syncEngine: WallpaperSyncEngine
    private let displayInspector: any DisplayInspecting
    private let loginItemManager: any LoginItemManaging
    private let userDefaults: UserDefaults
    private let thumbnailCache = ThumbnailCache()
    private let wallpaperPicker = WallpaperPicker()
    private let cleanup = CleanupBag()

    @ObservationIgnored private var displayNormalizer = DisplayNormalizer()
    @ObservationIgnored private var displayMonitor: DisplayMonitor?
    @ObservationIgnored private var syncGeneration: Int = 0
    @ObservationIgnored private var activeOperationKind: ActiveOperationKind?
    @ObservationIgnored private var activeOperationGeneration: Int?
    @ObservationIgnored private var activeOperationTask: Task<Void, Never>?
    @ObservationIgnored private var isReconciling: Bool = false
    @ObservationIgnored private var hasStarted: Bool = false
    @ObservationIgnored private var didRunFallbackLoginTrigger: Bool = false
    @ObservationIgnored private var isApplyBlocked: Bool = false

    init(
        sourceStore: SourceStore = SourceStore(),
        renderer: any WallpaperRendering = WallpaperRenderer(),
        applier: (any WallpaperApplying)? = nil,
        displayInspector: any DisplayInspecting = DisplayInspector(),
        loginItemManager: any LoginItemManaging = LoginItemManager(),
        userDefaults: UserDefaults = .standard
    ) {
        let resolvedApplier = applier ?? WallpaperApplier(displayInspector: displayInspector)
        self.syncEngine = WallpaperSyncEngine(
            sourceStore: sourceStore,
            renderer: renderer,
            applier: resolvedApplier,
            userDefaults: userDefaults,
            upscaledFlagsKey: Self.upscaledFlagsKey
        )
        self.displayInspector = displayInspector
        self.loginItemManager = loginItemManager
        self.userDefaults = userDefaults
        self.hideMenuBarIcon = userDefaults.object(forKey: Self.hideMenuBarIconKey) as? Bool ?? false
        self.hasBackup = resolvedApplier.hasBackup
    }

    deinit {
        cleanup.cancelAndRemoveAll()
    }

    #if DEBUG
    func applyPreviewState(
        library: WallpaperLibrary,
        displays: [DisplayProfile],
        displayStates: [String: DisplaySyncState],
        thumbnails: [String: NSImage],
        launchAtLogin: Bool
    ) {
        self.library = library
        self.displays = displays
        self.displayStates = displayStates
        self.launchAtLogin = launchAtLogin
        for (id, image) in thumbnails {
            thumbnailCache.setPreviewImage(image, for: id)
        }
    }
    #endif

    func hasOverride(for displayUUID: String) -> Bool {
        library.hasOverride(for: displayUUID)
    }

    func effectiveAssetCount(for displayUUID: String) -> Int {
        library.effectivePlaylist(for: displayUUID).assetIDs.count
    }

    func thumbnail(for asset: SourceWallpaper) -> NSImage? {
        thumbnailCache.images[asset.sha256Prefix]
    }

    func ensureThumbnailLoaded(for asset: SourceWallpaper, maxPixelSize: Int) {
        thumbnailCache.ensureLoaded(for: asset, maxPixelSize: maxPixelSize)
    }

    func ensureThumbnailsLoaded(for assets: [SourceWallpaper]) {
        guard !assets.isEmpty else { return }
        let maxPixelSize = assets.count == 1 ? 560 : 280
        thumbnailCache.ensureLoaded(for: assets, maxPixelSize: maxPixelSize)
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

    func toggleDisplayScope(_ uuid: String) {
        if selectedScope == .display(uuid: uuid) {
            selectScope(.allDisplays)
        } else if displays.count > 1 || library.hasOverride(for: uuid) {
            selectScope(.display(uuid: uuid))
        }
    }

    func start() {
        guard !hasStarted else { return }
        hasStarted = true
        didRunFallbackLoginTrigger = false

        refreshLoginItemState()
        updateHasBackup(syncEngine.hasBackup)
        library = syncEngine.sourceStore.loadLibrary()

        let initialDisplays = displayInspector.connectedDisplays()
        let normalized = normalizeDisplays(initialDisplays)
        updateDisplays(normalized.uiDisplays)

        let monitor = DisplayMonitor(
            onDisplaysChanged: { [weak self] in
                await self?.handleDisplaysChanged()
            },
            onActiveSpaceChanged: { [weak self] in
                await self?.catchUpActiveSpace()
            },
            onWake: { [weak self] in
                guard let self, self.activeOperationKind == nil, !self.isSyncing, !self.isReconciling else {
                    return
                }
                self.syncEngine.handleWake()
            }
        )
        monitor.start()
        self.displayMonitor = monitor

        if !library.isEmpty {
            scheduleReconcile(
                forceRender: false,
                forceApply: false,
                preferSmoothApply: true,
                showSyncing: false,
                prenormalizedDisplays: normalized
            )
        } else {
            didRunFallbackLoginTrigger = true
        }
    }

    func stop() {
        syncGeneration += 1
        activeOperationKind = nil
        activeOperationGeneration = nil
        activeOperationTask = nil
        cleanup.cancelAndRemoveAll()
        wallpaperPicker.cancel()
        thumbnailCache.cancelAll()
        displayMonitor?.stop()
        displayMonitor = nil
        syncEngine.stop()
        hasStarted = false
        isReconciling = false
        isSyncing = false
        updateDisplayStates(displayStates.mapValues { $0 == .rendering ? .idle : $0 })
    }

    func handleAppReopen() {
        if hideMenuBarIcon {
            hideMenuBarIcon = false
        }
    }

    func refreshPopoverState() {
        refreshLoginItemState()
        updateHasBackup(syncEngine.hasBackup)
        updateDisplays(normalizeDisplays(displayInspector.connectedDisplays()).uiDisplays)
        ensureThumbnailsLoaded(for: activeAssets)
    }

    func resetWallpapers() {
        guard activeOperationKind != .restore, !isSyncing, !isReconciling else { return }
        let generation = beginOperation(kind: .restore, showSyncing: true)
        let task = Task { @MainActor [weak self] in
            guard let self else { return }
            await self.performRestore(generation: generation)
        }
        setActiveOperationTask(task)
    }

    func restoreOriginalWallpapers() async {
        if activeOperationKind == .restore {
            if let existingTask = activeOperationTask {
                await existingTask.value
            }
            return
        }
        let generation = beginOperation(kind: .restore, showSyncing: true)
        await performRestore(generation: generation)
    }

    func clearWallpaper() {
        guard activeOperationKind != .restore else { return }
        _ = beginOperation(kind: nil, showSyncing: false)
        thumbnailCache.prune(keeping: [])
        syncEngine.prepareForReset()
        isSyncing = false
        isReconciling = false
        isApplyBlocked = false

        do {
            try syncEngine.sourceStore.clearSource()
            statusMessage = nil
        } catch {
            statusMessage = "Could not clear wallpaper: \(error.localizedDescription)"
        }

        library = .empty
        selectedScope = .allDisplays
        updateIsFallbackMode(false)
        updateDisplayStates(
            Dictionary(
                displays.map { ($0.uuid, .idle) },
                uniquingKeysWith: { first, _ in first }
            )
        )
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

    func chooseWallpapers(
        append: Bool = false,
        for scope: WallpaperScope? = nil,
        dismissPopover: () -> Void = {}
    ) {
        let targetScope = scope ?? selectedScope
        let initialPath = library.assets(for: targetScope).first?.originalPath
            ?? sourceWallpaper?.originalPath
        let request = WallpaperPicker.Request(append: append, scope: targetScope)

        wallpaperPicker.present(
            request: request,
            initialFilePath: initialPath,
            dismissPopover: dismissPopover
        ) { [weak self] urls in
            self?.importWallpapers(from: urls, append: append, for: targetScope)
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
        let fileURLs = urls.filter(\.isFileURL)
        guard !fileURLs.isEmpty else {
            reportDropError("Unsupported file. Drop PNG, JPEG, HEIC images, or a folder of images.")
            return
        }
        guard activeOperationKind != .restore else { return }

        let targetScope = scope ?? selectedScope
        let generation = beginOperation(kind: .importWallpapers, showSyncing: true)
        let store = syncEngine.sourceStore
        statusMessage = nil

        let task = Task { @MainActor [weak self] in
            guard let self else { return }
            defer {
                self.finishOperation(generation: generation)
            }

            let importTask = Task.detached(priority: .userInitiated) {
                store.importAssets(from: fileURLs)
            }
            let result = await withTaskCancellationHandler {
                await importTask.value
            } onCancel: {
                importTask.cancel()
            }

            guard !Task.isCancelled, self.syncGeneration == generation else { return }

            guard !result.imported.isEmpty else {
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

            let libraryToSave = updatedLibrary
            let saveTask = Task.detached(priority: .userInitiated) {
                try store.saveLibrary(libraryToSave)
            }
            do {
                try await withTaskCancellationHandler {
                    try await saveTask.value
                } onCancel: {
                    saveTask.cancel()
                }
            } catch {
                guard !Task.isCancelled, self.syncGeneration == generation else { return }
                self.statusMessage = "Could not save wallpaper list: \(error.localizedDescription)"
                return
            }

            guard !Task.isCancelled, self.syncGeneration == generation else { return }

            self.library = updatedLibrary
            self.pruneUnusedThumbnails()
            self.ensureThumbnailsLoaded(for: self.activeAssets)

            let skipWarning: String?
            if result.skippedCount > 0, let firstError = result.firstErrorDescription {
                skipWarning = "Skipped \(result.skippedCount) item(s): \(firstError)"
                self.statusMessage = skipWarning
            } else {
                skipWarning = nil
            }

            await self.performReconcile(
                generation: generation,
                forceRender: false,
                forceApply: false,
                preferSmoothApply: false,
                showSyncing: true,
                prenormalizedDisplays: nil,
                preserveStatusMessage: skipWarning
            )
        }
        setActiveOperationTask(task)
    }

    func removeAsset(_ assetID: String, from scope: WallpaperScope? = nil) {
        let targetScope = scope ?? selectedScope
        var updatedLibrary = library
        var playlist = updatedLibrary.playlist(for: targetScope)
        let beforeCount = playlist.assetIDs.count
        playlist.removeAssetID(assetID)
        guard playlist.assetIDs.count != beforeCount else { return }

        updatedLibrary.setPlaylist(playlist, for: targetScope)
        commitLibraryMutation(updatedLibrary, forceApply: false)
    }

    func useDefaultForDisplay(_ displayUUID: String) {
        guard library.hasOverride(for: displayUUID) else { return }
        var updatedLibrary = library
        updatedLibrary.removeOverride(for: displayUUID)
        commitLibraryMutation(updatedLibrary, forceApply: false)
    }

    func updateShuffleInterval(_ interval: ShuffleInterval, for scope: WallpaperScope? = nil) {
        let targetScope = scope ?? selectedScope
        var updatedLibrary = library
        var playlist = updatedLibrary.playlist(for: targetScope)
        guard playlist.shuffle.interval != interval else { return }
        playlist.shuffle.interval = interval
        updatedLibrary.setPlaylist(playlist, for: targetScope)
        commitLibraryMutation(updatedLibrary, forceApply: false)
    }

    func updateShuffleOrder(_ order: ShuffleOrder, for scope: WallpaperScope? = nil) {
        let targetScope = scope ?? selectedScope
        var updatedLibrary = library
        var playlist = updatedLibrary.playlist(for: targetScope)
        guard playlist.shuffle.order != order else { return }
        playlist.shuffle.order = order
        updatedLibrary.setPlaylist(playlist, for: targetScope)
        commitLibraryMutation(updatedLibrary, forceApply: order == .random)
    }

    func refreshNow() {
        refreshLoginItemState()
        updateHasBackup(syncEngine.hasBackup)
        scheduleReconcile(
            forceRender: true,
            forceApply: true,
            preferSmoothApply: false,
            showSyncing: true
        )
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

    func reconcile(force: Bool, preloadedDisplays: [DisplayProfile]? = nil) async {
        guard activeOperationKind != .restore else { return }
        let generation = beginOperation(kind: .reconcile, showSyncing: false)
        let prenormalized = preloadedDisplays.map { normalizeDisplays($0) }
        defer {
            finishOperation(generation: generation)
        }
        await performReconcile(
            generation: generation,
            forceRender: force,
            forceApply: force,
            preferSmoothApply: false,
            showSyncing: false,
            prenormalizedDisplays: prenormalized
        )
    }

    private func commitLibraryMutation(_ updatedLibrary: WallpaperLibrary, forceApply: Bool) {
        guard activeOperationKind != .restore else { return }

        let generation = beginOperation(kind: .mutateLibrary, showSyncing: true)
        let store = syncEngine.sourceStore

        let task = Task { @MainActor [weak self] in
            guard let self else { return }
            defer {
                self.finishOperation(generation: generation)
            }

            let saveTask = Task.detached(priority: .userInitiated) {
                try store.saveLibrary(updatedLibrary)
            }
            do {
                try await withTaskCancellationHandler {
                    try await saveTask.value
                } onCancel: {
                    saveTask.cancel()
                }
            } catch {
                guard !Task.isCancelled, self.syncGeneration == generation else { return }
                self.statusMessage = "Could not save wallpaper list: \(error.localizedDescription)"
                return
            }

            guard !Task.isCancelled, self.syncGeneration == generation else { return }

            self.library = updatedLibrary
            self.pruneUnusedThumbnails()
            self.ensureThumbnailsLoaded(for: self.activeAssets)

            await self.performReconcile(
                generation: generation,
                forceRender: false,
                forceApply: forceApply,
                preferSmoothApply: false,
                showSyncing: true,
                prenormalizedDisplays: nil
            )
        }
        setActiveOperationTask(task)
    }

    private func handleDisplaysChanged() async {
        guard hasStarted else { return }

        switch activeOperationKind {
        case .restore:
            return
        case .importWallpapers, .mutateLibrary:
            if let pendingTask = activeOperationTask {
                await pendingTask.value
            }
            guard hasStarted, !Task.isCancelled, activeOperationKind == nil else { return }
            if !library.isEmpty {
                await runReconcileOperation(
                    forceRender: false,
                    forceApply: false,
                    preferSmoothApply: true,
                    showSyncing: false
                )
            } else {
                updateDisplays(normalizeDisplays(displayInspector.connectedDisplays()).uiDisplays)
            }
        case .reconcile, nil:
            await runReconcileOperation(
                forceRender: false,
                forceApply: false,
                preferSmoothApply: true,
                showSyncing: false
            )
        }
    }

    private func scheduleReconcile(
        forceRender: Bool,
        forceApply: Bool,
        preferSmoothApply: Bool = false,
        scopeToActiveSpaces: Bool = true,
        showSyncing: Bool = false,
        prenormalizedDisplays: NormalizedDisplays? = nil
    ) {
        guard activeOperationKind == nil || activeOperationKind == .reconcile else {
            return
        }
        let generation = beginOperation(kind: .reconcile, showSyncing: showSyncing)
        let task = Task { @MainActor [weak self] in
            guard let self else { return }
            defer {
                self.finishOperation(generation: generation)
            }
            await self.performReconcile(
                generation: generation,
                forceRender: forceRender,
                forceApply: forceApply,
                preferSmoothApply: preferSmoothApply,
                scopeToActiveSpaces: scopeToActiveSpaces,
                showSyncing: showSyncing,
                prenormalizedDisplays: prenormalizedDisplays
            )
        }
        setActiveOperationTask(task)
    }

    private func runReconcileOperation(
        forceRender: Bool,
        forceApply: Bool,
        preferSmoothApply: Bool = false,
        scopeToActiveSpaces: Bool = true,
        showSyncing: Bool,
        prenormalizedDisplays: NormalizedDisplays? = nil
    ) async {
        guard activeOperationKind == nil || activeOperationKind == .reconcile else {
            return
        }
        let generation = beginOperation(kind: .reconcile, showSyncing: showSyncing)
        let task = Task { @MainActor [weak self] in
            guard let self else { return }
            defer {
                self.finishOperation(generation: generation)
            }
            await self.performReconcile(
                generation: generation,
                forceRender: forceRender,
                forceApply: forceApply,
                preferSmoothApply: preferSmoothApply,
                scopeToActiveSpaces: scopeToActiveSpaces,
                showSyncing: showSyncing,
                prenormalizedDisplays: prenormalizedDisplays
            )
        }
        setActiveOperationTask(task)
        await withTaskCancellationHandler {
            await task.value
        } onCancel: {
            task.cancel()
        }
    }

    private func performRestore(generation: Int) async {
        thumbnailCache.prune(keeping: [])
        syncEngine.prepareForReset()

        isSyncing = true
        isReconciling = false
        isApplyBlocked = false
        statusMessage = nil
        // Clear selection before awaiting restore so concurrent display events cannot re-apply it.
        library = .empty
        selectedScope = .allDisplays
        updateDisplayStates(
            Dictionary(
                displays.map { ($0.uuid, .idle) },
                uniquingKeysWith: { first, _ in first }
            )
        )
        updateIsFallbackMode(false)

        defer {
            finishOperation(generation: generation)
        }

        await syncEngine.cancelAndDrainPrune()

        var restoreError: Error?
        if syncEngine.hasBackup {
            do {
                try await syncEngine.restoreBackup()
            } catch {
                restoreError = error
            }
        }

        guard !Task.isCancelled, generation == syncGeneration else { return }

        let store = syncEngine.sourceStore
        do {
            try await Task.detached(priority: .userInitiated) {
                try store.clearSource()
            }.value
        } catch {
            if restoreError == nil {
                restoreError = error
            }
        }

        guard !Task.isCancelled, generation == syncGeneration else { return }

        updateHasBackup(syncEngine.hasBackup)

        if let restoreError {
            statusMessage = "Could not restore original wallpapers: \(restoreError.localizedDescription)"
        }
    }

    private func performReconcile(
        generation: Int,
        forceRender: Bool,
        forceApply: Bool,
        preferSmoothApply: Bool,
        scopeToActiveSpaces: Bool = true,
        showSyncing: Bool,
        prenormalizedDisplays: NormalizedDisplays?,
        preserveStatusMessage: String? = nil
    ) async {
        // Normalize any stale `.rendering` from a preempted reconcile so displays never get stuck spinning.
        let previousStates = displayStates.mapValues { state -> DisplaySyncState in
            state == .rendering ? .idle : state
        }
        var renderingUUIDs: Set<String> = []
        var didCommitFinalStates = false

        isReconciling = true
        if showSyncing {
            isSyncing = true
        }

        defer {
            if generation == syncGeneration {
                isReconciling = false
                isSyncing = false
                if !didCommitFinalStates {
                    for uuid in renderingUUIDs where displayStates[uuid] == .rendering {
                        displayStates[uuid] = previousStates[uuid] ?? .idle
                    }
                }
            }
        }

        guard !Task.isCancelled, generation == syncGeneration else { return }

        let normalized = prenormalizedDisplays ?? normalizeDisplays(displayInspector.connectedDisplays())
        updateDisplays(normalized.uiDisplays)

        guard !library.isEmpty else {
            isApplyBlocked = false
            statusMessage = nil
            updateIsFallbackMode(false)
            syncEngine.resetForEmptyLibrary()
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
            syncEngine.stopFallbackScheduler()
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
        let shouldTriggerFallbackLogin = !didRunFallbackLoginTrigger
        let activeSpaces = scopeToActiveSpaces
            ? displayInspector.activeSpaces(for: normalized.reconcilableDisplays)
            : nil
        let outcome = await syncEngine.reconcile(
            library: currentLibrary,
            normalized: normalized,
            previousStates: previousStates,
            forceRender: forceRender,
            forceApply: forceApply,
            preferSmoothApply: preferSmoothApply,
            activeSpaces: activeSpaces,
            shouldTriggerFallbackLogin: shouldTriggerFallbackLogin
        ) { [weak self] displayUUIDs in
            guard let self, self.syncGeneration == generation else { return }
            self.isSyncing = true
            self.statusMessage = preserveStatusMessage
            for uuid in displayUUIDs {
                self.displayStates[uuid] = .rendering
                renderingUUIDs.insert(uuid)
            }
        }

        guard let outcome, !Task.isCancelled, generation == syncGeneration else {
            return
        }

        if outcome.didAttemptApply {
            didRunFallbackLoginTrigger = true
        }

        isApplyBlocked = outcome.isApplyBlocked
        updateIsFallbackMode(outcome.isFallbackMode)
        updateHasBackup(outcome.hasBackup)
        statusMessage = outcome.statusMessage ?? preserveStatusMessage
        updateDisplayStates(outcome.displayStates)
        didCommitFinalStates = true
    }

    private func catchUpActiveSpace() async {
        guard !isSyncing, !isReconciling, activeOperationKind == nil, !library.isEmpty, !isApplyBlocked else {
            return
        }

        let startGeneration = syncGeneration
        let normalized = normalizeDisplays(displayInspector.connectedDisplays())
        updateDisplays(normalized.uiDisplays)

        let result = await syncEngine.catchUpActiveSpace(
            library: library,
            reconcilableDisplays: normalized.reconcilableDisplays,
            isFallbackMode: isFallbackMode
        )

        guard !Task.isCancelled,
              syncGeneration == startGeneration,
              !isSyncing,
              !isReconciling,
              activeOperationKind == nil,
              !library.isEmpty,
              !isApplyBlocked
        else {
            return
        }

        switch result {
        case .upToDate:
            break
        case .needsReconcile:
            scheduleReconcile(
                forceRender: false,
                forceApply: false,
                preferSmoothApply: true,
                scopeToActiveSpaces: true,
                showSyncing: false
            )
        case .needsIndexSync:
            scheduleReconcile(
                forceRender: false,
                forceApply: false,
                preferSmoothApply: false,
                scopeToActiveSpaces: false,
                showSyncing: false
            )
        }
    }

    private func beginOperation(kind: ActiveOperationKind?, showSyncing: Bool) -> Int {
        activeOperationTask?.cancel()
        activeOperationTask = nil
        cleanup.clearTask(forKey: TaskKey.operation)

        syncGeneration += 1
        activeOperationKind = kind
        activeOperationGeneration = kind == nil ? nil : syncGeneration
        if showSyncing {
            isSyncing = true
        }
        return syncGeneration
    }

    private func setActiveOperationTask(_ task: Task<Void, Never>) {
        activeOperationTask = task
        cleanup.setTask(task, forKey: TaskKey.operation)
    }

    private func finishOperation(generation: Int) {
        if activeOperationGeneration == generation {
            activeOperationKind = nil
            activeOperationGeneration = nil
            activeOperationTask = nil
            cleanup.clearTask(forKey: TaskKey.operation)
        }
        if generation == syncGeneration {
            isReconciling = false
            isSyncing = false
        }
    }

    private func normalizeDisplays(_ rawDisplays: [DisplayProfile]) -> NormalizedDisplays {
        displayNormalizer.normalize(
            rawDisplays,
            isMenuBarAutoHidden: displayInspector.isMenuBarAutoHiddenOnDesktop,
            screensHaveSeparateSpaces: displayInspector.screensHaveSeparateSpaces
        )
    }

    private func pruneUnusedThumbnails() {
        thumbnailCache.prune(keeping: Set(library.assets.keys))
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
