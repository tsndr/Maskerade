import Foundation

enum ActiveSpaceCatchUpResult: Equatable, Sendable {
    case upToDate
    case needsReconcile
    case needsIndexSync
}

struct SyncReconcileOutcome: Sendable {
    let displayStates: [String: DisplaySyncState]
    let isFallbackMode: Bool
    let isApplyBlocked: Bool
    let statusMessage: String?
    let hasBackup: Bool
    let didAttemptApply: Bool
}

@MainActor
final class WallpaperSyncEngine {
    private static let pruneTaskKey = "prune"
    private nonisolated static let maxConcurrentRenders = 2

    private struct DisplayPlan: Sendable {
        let display: DisplayProfile
        let playlist: WallpaperPlaylist
        let assets: [SourceWallpaper]
        let expectedURLs: [URL]
    }

    private struct RenderJob: Sendable {
        let source: SourceWallpaper
        let display: DisplayProfile
        let targetURL: URL
    }

    let sourceStore: SourceStore
    let renderer: any WallpaperRendering
    let applier: any WallpaperApplying

    private let userDefaults: UserDefaults
    private let upscaledFlagsKey: String
    private let fallbackScheduler: FallbackShuffleScheduler
    private let cleanup = CleanupBag()
    private var pruneTask: Task<Void, Never>?

    var hasBackup: Bool {
        applier.hasBackup
    }

    init(
        sourceStore: SourceStore,
        renderer: any WallpaperRendering,
        applier: any WallpaperApplying,
        userDefaults: UserDefaults,
        upscaledFlagsKey: String = WallpaperCoordinator.upscaledFlagsKey
    ) {
        self.sourceStore = sourceStore
        self.renderer = renderer
        self.applier = applier
        self.userDefaults = userDefaults
        self.upscaledFlagsKey = upscaledFlagsKey

        let capturedApplier = applier
        self.fallbackScheduler = FallbackShuffleScheduler(
            isScreenLocked: { DisplayMonitor.isCurrentSessionScreenLocked() },
            onAdvance: { updates in
                guard !updates.isEmpty else { return }
                _ = capturedApplier.applyActiveSpace(assignments: updates, force: false)
            }
        )
    }

    deinit {
        cleanup.cancelAndRemoveAll()
    }

    func reconcile(
        library: WallpaperLibrary,
        normalized: NormalizedDisplays,
        previousStates: [String: DisplaySyncState],
        forceRender: Bool,
        forceApply: Bool,
        preferSmoothApply: Bool = false,
        activeSpaces: ActiveSpaceSnapshot? = nil,
        shouldTriggerFallbackLogin: Bool,
        onRenderStarting: @MainActor (Set<String>) -> Void
    ) async -> SyncReconcileOutcome? {
        // Wait for any previous background prune to exit so stale hashes cannot delete new renders.
        await cancelAndDrainPrune()
        guard !Task.isCancelled else { return nil }

        var displayPlans: [DisplayPlan] = []
        var allExpectedURLs: Set<URL> = []

        for display in normalized.reconcilableDisplays {
            let playlist = library.effectivePlaylist(for: display.uuid)
            let assets = library.resolveAssets(for: playlist)
            guard !assets.isEmpty else { continue }

            let expectedURLs = assets.map {
                sourceStore.renderedURL(
                    for: $0,
                    display: display,
                    cornerRadiusPoints: renderer.cornerRadiusPoints
                )
            }
            allExpectedURLs.formUnion(expectedURLs)
            displayPlans.append(
                DisplayPlan(
                    display: display,
                    playlist: playlist,
                    assets: assets,
                    expectedURLs: expectedURLs
                )
            )
        }

        let cachedURLs: Set<URL>
        if forceRender {
            cachedURLs = []
        } else {
            cachedURLs = await Self.existingFileURLs(from: allExpectedURLs)
        }
        guard !Task.isCancelled else { return nil }

        var seenJobURLs: Set<URL> = []
        var uniqueRenderJobs: [RenderJob] = []
        var renderingDisplayUUIDs: Set<String> = []

        for plan in displayPlans {
            for (asset, targetURL) in zip(plan.assets, plan.expectedURLs) {
                if !cachedURLs.contains(targetURL) {
                    if seenJobURLs.insert(targetURL).inserted {
                        uniqueRenderJobs.append(
                            RenderJob(source: asset, display: plan.display, targetURL: targetURL)
                        )
                    }
                    renderingDisplayUUIDs.insert(plan.display.uuid)
                }
            }
        }

        let didRenderAny = !uniqueRenderJobs.isEmpty
        if didRenderAny || forceRender {
            onRenderStarting(renderingDisplayUUIDs)
        }

        let renderOutcomes: [URL: Result<(URL, Bool), Error>]
        if didRenderAny {
            renderOutcomes = await Self.renderJobs(uniqueRenderJobs, using: renderer)
        } else {
            renderOutcomes = [:]
        }
        guard !Task.isCancelled else { return nil }

        var upscaledFlags = loadUpscaledFlags()
        var upscaledFlagsChanged = false
        var assignments: [String: DisplayWallpaperAssignment] = [:]
        var updatedStates: [String: DisplaySyncState] = Dictionary(
            normalized.uiDisplays.map { ($0.uuid, previousStates[$0.uuid] ?? .idle) },
            uniquingKeysWith: { first, _ in first }
        )
        var firstError: String?

        let plannedUUIDs = Set(displayPlans.map(\.display.uuid))
        for display in normalized.reconcilableDisplays where !plannedUUIDs.contains(display.uuid) {
            updatedStates[display.uuid] = .idle
        }

        for outcome in renderOutcomes.values {
            switch outcome {
            case let .success((url, wasUpscaled)):
                upscaledFlags[url.lastPathComponent] = wasUpscaled
                upscaledFlagsChanged = true
            case let .failure(error):
                if firstError == nil {
                    firstError = error.localizedDescription
                }
            }
        }

        for plan in displayPlans {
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

        guard !assignments.isEmpty else {
            fallbackScheduler.configure(assignments: [:], active: false)
            if upscaledFlagsChanged {
                saveUpscaledFlags(upscaledFlags)
            }
            return SyncReconcileOutcome(
                displayStates: updatedStates,
                isFallbackMode: false,
                isApplyBlocked: false,
                statusMessage: firstError,
                hasBackup: applier.hasBackup,
                didAttemptApply: false
            )
        }

        let applyMode = await applier.applyAllSpaces(
            assignments: assignments,
            force: forceApply,
            preferSmoothApply: preferSmoothApply,
            activeSpaces: activeSpaces
        )
        guard !Task.isCancelled else {
            if upscaledFlagsChanged {
                saveUpscaledFlags(upscaledFlags)
            }
            return nil
        }

        var shouldPruneCache = didRenderAny || applyMode != .alreadyInSync
        let isFallbackMode: Bool
        let isApplyBlocked: Bool
        let statusMessage: String?

        switch applyMode {
        case .indexPlistUpdated, .alreadyInSync:
            isApplyBlocked = false
            isFallbackMode = false
            fallbackScheduler.configure(assignments: assignments, active: false)
            statusMessage = firstError

        case let .workspaceFallback(reason, failedDisplayUUIDs):
            isApplyBlocked = false
            isFallbackMode = true
            fallbackScheduler.configure(assignments: assignments, active: true)

            // Re-sync displays whose fallback shuffle position differs from urls.first applied by applier.
            var allFailedUUIDs = failedDisplayUUIDs
            let activeURLs = fallbackScheduler.resolvedActiveAssignments(from: assignments)
            var resyncURLs: [String: URL] = [:]
            for (uuid, activeURL) in activeURLs where !allFailedUUIDs.contains(uuid) {
                if assignments[uuid]?.primaryURL != activeURL {
                    resyncURLs[uuid] = activeURL
                }
            }
            if !resyncURLs.isEmpty {
                let resyncFailed = applier.applyActiveSpace(assignments: resyncURLs, force: false)
                allFailedUUIDs.formUnion(resyncFailed)
            }

            if shouldTriggerFallbackLogin {
                fallbackScheduler.handleLogin()
            }

            for uuid in allFailedUUIDs {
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
            isFallbackMode = false
            shouldPruneCache = false
            fallbackScheduler.configure(assignments: [:], active: false)
            for uuid in assignments.keys {
                updatedStates[uuid] = .failed(reason)
            }
            if let firstError {
                statusMessage = "\(firstError) (\(reason))"
            } else {
                statusMessage = reason
            }
        }

        if shouldPruneCache, normalized.skippedCount == 0 {
            let activeHashes = library.allReferencedAssetIDs
            let activePrefixes = activeHashes.map { "\($0)_" }
            let prunedFlags = upscaledFlags.filter { entry in
                activePrefixes.contains { entry.key.hasPrefix($0) }
            }
            if prunedFlags.count != upscaledFlags.count {
                upscaledFlags = prunedFlags
                upscaledFlagsChanged = true
            }
            schedulePrune(keepingHashPrefixes: activeHashes)
        }

        if upscaledFlagsChanged {
            saveUpscaledFlags(upscaledFlags)
        }

        return SyncReconcileOutcome(
            displayStates: updatedStates,
            isFallbackMode: isFallbackMode,
            isApplyBlocked: isApplyBlocked,
            statusMessage: statusMessage,
            hasBackup: applier.hasBackup,
            didAttemptApply: true
        )
    }

    func catchUpActiveSpace(
        library: WallpaperLibrary,
        reconcilableDisplays: [DisplayProfile],
        isFallbackMode: Bool
    ) async -> ActiveSpaceCatchUpResult {
        var displayPlans: [DisplayPlan] = []
        var allExpectedURLs: Set<URL> = []

        for display in reconcilableDisplays {
            let playlist = library.effectivePlaylist(for: display.uuid)
            let assets = library.resolveAssets(for: playlist)
            guard !assets.isEmpty else { continue }

            let expectedURLs = assets.map {
                sourceStore.renderedURL(
                    for: $0,
                    display: display,
                    cornerRadiusPoints: renderer.cornerRadiusPoints
                )
            }
            allExpectedURLs.formUnion(expectedURLs)
            displayPlans.append(
                DisplayPlan(
                    display: display,
                    playlist: playlist,
                    assets: assets,
                    expectedURLs: expectedURLs
                )
            )
        }

        guard !displayPlans.isEmpty else {
            return .upToDate
        }

        let existingURLs = await Self.existingFileURLs(from: allExpectedURLs)
        guard !Task.isCancelled else {
            return .upToDate
        }

        var assignments: [String: DisplayWallpaperAssignment] = [:]
        var hasMissingRenderedFiles = false

        for plan in displayPlans {
            let cachedURLs = plan.expectedURLs.filter { existingURLs.contains($0) }
            if cachedURLs.count < plan.expectedURLs.count {
                hasMissingRenderedFiles = true
            }
            if cachedURLs.count > 1 {
                assignments[plan.display.uuid] = .shuffle(urls: cachedURLs, settings: plan.playlist.shuffle)
            } else if let first = cachedURLs.first {
                assignments[plan.display.uuid] = .single(first)
            }
        }

        if hasMissingRenderedFiles {
            if !assignments.isEmpty {
                applyCatchUp(assignments: assignments, isFallbackMode: isFallbackMode)
            }
            return .needsReconcile
        }

        guard !assignments.isEmpty else {
            return .upToDate
        }

        let displaysNeedingSync = applyCatchUp(assignments: assignments, isFallbackMode: isFallbackMode)
        return displaysNeedingSync.isEmpty ? .upToDate : .needsIndexSync
    }

    func handleWake() {
        fallbackScheduler.handleWake()
    }

    func stopFallbackScheduler() {
        fallbackScheduler.configure(assignments: [:], active: false)
    }

    func resetForEmptyLibrary() {
        fallbackScheduler.configure(assignments: [:], active: false)
        saveUpscaledFlags([:])
        schedulePrune(keepingHashPrefixes: [])
    }

    func prepareForReset() {
        fallbackScheduler.stop()
        cancelPrune()
        saveUpscaledFlags([:])
    }

    func stop() {
        cancelPrune()
        fallbackScheduler.stop()
    }

    func cancelAndDrainPrune() async {
        guard let existingPrune = pruneTask else { return }
        pruneTask = nil
        cleanup.clearTask(forKey: Self.pruneTaskKey)
        existingPrune.cancel()
        await existingPrune.value
    }

    func restoreBackup() async throws {
        try await applier.restoreBackup()
    }

    @discardableResult
    private func applyCatchUp(
        assignments: [String: DisplayWallpaperAssignment],
        isFallbackMode: Bool
    ) -> Set<String> {
        if isFallbackMode {
            let activeURLs = fallbackScheduler.resolvedActiveAssignments(from: assignments)
            _ = applier.catchUpActiveSpace(
                assignments: activeURLs.mapValues { .single($0) },
                force: false
            )
            return []
        } else {
            return applier.catchUpActiveSpace(assignments: assignments, force: false)
        }
    }

    private func schedulePrune(keepingHashPrefixes activeHashes: Set<String>) {
        cancelPrune()
        let store = sourceStore
        let task = Task.detached(priority: .utility) {
            guard !Task.isCancelled else { return }
            store.pruneRenderedCache(keepingHashPrefixes: activeHashes)
        }
        pruneTask = task
        cleanup.setTask(task, forKey: Self.pruneTaskKey)
    }

    private func cancelPrune() {
        pruneTask?.cancel()
        pruneTask = nil
        cleanup.clearTask(forKey: Self.pruneTaskKey)
    }

    private func loadUpscaledFlags() -> [String: Bool] {
        userDefaults.dictionary(forKey: upscaledFlagsKey) as? [String: Bool] ?? [:]
    }

    private func saveUpscaledFlags(_ flags: [String: Bool]) {
        if flags.isEmpty {
            userDefaults.removeObject(forKey: upscaledFlagsKey)
        } else {
            userDefaults.set(flags, forKey: upscaledFlagsKey)
        }
    }

    private static func existingFileURLs(from urls: Set<URL>) async -> Set<URL> {
        guard !urls.isEmpty else { return [] }
        let checkTask = Task.detached(priority: .userInitiated) { () -> Set<URL> in
            let fm = FileManager.default
            var existing: Set<URL> = []
            existing.reserveCapacity(urls.count)
            for url in urls {
                if Task.isCancelled { return existing }
                if fm.fileExists(atPath: url.path) {
                    existing.insert(url)
                }
            }
            return existing
        }
        return await withTaskCancellationHandler {
            await checkTask.value
        } onCancel: {
            checkTask.cancel()
        }
    }

    private static func renderJobs(
        _ jobs: [RenderJob],
        using renderer: any WallpaperRendering
    ) async -> [URL: Result<(URL, Bool), Error>] {
        guard !jobs.isEmpty else { return [:] }
        let renderTask = Task.detached(priority: .userInitiated) {
            await withTaskGroup(
                of: (URL, Result<(URL, Bool), Error>).self,
                returning: [URL: Result<(URL, Bool), Error>].self
            ) { group in
                var iterator = jobs.makeIterator()

                func enqueueNext() {
                    guard !Task.isCancelled, let job = iterator.next() else { return }
                    group.addTask {
                        guard !Task.isCancelled else {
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

                for _ in 0..<min(maxConcurrentRenders, jobs.count) {
                    enqueueNext()
                }

                var collected: [URL: Result<(URL, Bool), Error>] = [:]
                collected.reserveCapacity(jobs.count)
                while let (targetURL, outcome) = await group.next() {
                    collected[targetURL] = outcome
                    enqueueNext()
                }
                return collected
            }
        }
        return await withTaskCancellationHandler {
            await renderTask.value
        } onCancel: {
            renderTask.cancel()
        }
    }
}
