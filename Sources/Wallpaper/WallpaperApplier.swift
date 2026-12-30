import AppKit
import Darwin
import Foundation

enum WallpaperApplyMode: Equatable, Sendable {
    case indexPlistUpdated
    case alreadyInSync
    case workspaceFallback(reason: String, failedDisplayUUIDs: Set<String>)
    case failed(reason: String)
}

protocol WallpaperApplying: Sendable {
    var hasBackup: Bool { get }
    func applyAllSpaces(
        assignments: [String: DisplayWallpaperAssignment],
        force: Bool,
        preferSmoothApply: Bool,
        activeSpaces: ActiveSpaceSnapshot?
    ) async -> WallpaperApplyMode
    @MainActor func catchUpActiveSpace(assignments: [String: DisplayWallpaperAssignment], force: Bool) -> Set<String>
    @MainActor func applyActiveSpace(assignments: [String: URL], force: Bool) -> Set<String>
    func restoreBackup() async throws
}

extension WallpaperApplying {
    func applyAllSpaces(
        assignments: [String: DisplayWallpaperAssignment],
        force: Bool = false
    ) async -> WallpaperApplyMode {
        await applyAllSpaces(
            assignments: assignments,
            force: force,
            preferSmoothApply: false,
            activeSpaces: nil
        )
    }

    func applyAllSpaces(
        assignments: [String: URL],
        force: Bool = false,
        preferSmoothApply: Bool = false,
        activeSpaces: ActiveSpaceSnapshot? = nil
    ) async -> WallpaperApplyMode {
        await applyAllSpaces(
            assignments: assignments.mapValues { .single($0) },
            force: force,
            preferSmoothApply: preferSmoothApply,
            activeSpaces: activeSpaces
        )
    }

    @MainActor
    @discardableResult
    func catchUpActiveSpace(
        assignments: [String: DisplayWallpaperAssignment]
    ) -> Set<String> {
        catchUpActiveSpace(assignments: assignments, force: false)
    }

    @MainActor
    func catchUpActiveSpace(assignments: [String: URL], force: Bool = false) {
        _ = catchUpActiveSpace(assignments: assignments.mapValues { .single($0) }, force: force)
    }

    @MainActor
    @discardableResult
    func applyActiveSpace(assignments: [String: URL]) -> Set<String> {
        applyActiveSpace(assignments: assignments, force: false)
    }
}

actor WallpaperApplySerializer {
    private struct Waiter {
        let id: UUID
        let continuation: CheckedContinuation<Void, Error>
    }

    private var isRunning = false
    private var waiters: [Waiter] = []

    var waiterCount: Int {
        waiters.count
    }

    func run<T: Sendable>(_ operation: @Sendable () async throws -> T) async throws -> T {
        try Task.checkCancellation()

        if isRunning {
            let waiterID = UUID()
            try await withTaskCancellationHandler {
                try await self.waitTurn(id: waiterID)
            } onCancel: {
                Task { await self.cancelWaiter(id: waiterID) }
            }
        } else {
            isRunning = true
        }

        defer {
            releaseLock()
        }

        try Task.checkCancellation()
        return try await operation()
    }

    private func waitTurn(id: UUID) async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            if Task.isCancelled {
                continuation.resume(throwing: CancellationError())
                return
            }
            if !isRunning {
                isRunning = true
                continuation.resume()
                return
            }
            waiters.append(Waiter(id: id, continuation: continuation))
        }
    }

    private func cancelWaiter(id: UUID) {
        guard let index = waiters.firstIndex(where: { $0.id == id }) else { return }
        let waiter = waiters.remove(at: index)
        waiter.continuation.resume(throwing: CancellationError())
    }

    private func releaseLock() {
        if !waiters.isEmpty {
            let next = waiters.removeFirst()
            next.continuation.resume()
        } else {
            isRunning = false
        }
    }
}

struct WallpaperApplier: WallpaperApplying, Sendable {
    @MainActor
    private static let defaultDisplayInspector: any DisplayInspecting = DisplayInspector()

    static var reloadHopDirectory: URL {
        FileManager.default.temporaryDirectory.appendingPathComponent("MaskeradeReload", isDirectory: true)
    }

    let indexPlistStore: IndexPlistStore
    let wallpaperCacheDirectory: URL

    private let displayInspector: (any DisplayInspecting)?
    private let desktopImageURLForScreen: (@MainActor @Sendable (NSScreen) -> URL?)?
    private let setDesktopImage: (@MainActor @Sendable (URL, NSScreen, [NSWorkspace.DesktopImageOptionKey: Any]) throws -> Void)?
    private let restartAgent: (@Sendable () async -> Void)?
    private let clearCache: (@Sendable (URL) -> Void)?
    private let serializer = WallpaperApplySerializer()

    var hasBackup: Bool {
        indexPlistStore.hasBackup
    }

    init(
        indexPlistStore: IndexPlistStore = IndexPlistStore(),
        wallpaperCacheDirectory: URL? = nil,
        displayInspector: (any DisplayInspecting)? = nil,
        desktopImageURLForScreen: (@MainActor @Sendable (NSScreen) -> URL?)? = nil,
        setDesktopImage: (@MainActor @Sendable (URL, NSScreen, [NSWorkspace.DesktopImageOptionKey: Any]) throws -> Void)? = nil,
        restartAgent: (@Sendable () async -> Void)? = nil,
        clearCache: (@Sendable (URL) -> Void)? = nil
    ) {
        self.indexPlistStore = indexPlistStore
        if let wallpaperCacheDirectory {
            self.wallpaperCacheDirectory = wallpaperCacheDirectory
        } else {
            self.wallpaperCacheDirectory = FileManager.default.homeDirectoryForCurrentUser
                .appendingPathComponent(
                    "Library/Containers/com.apple.wallpaper.agent/Data/Library/Caches/com.apple.wallpaper.caches",
                    isDirectory: true
                )
        }
        self.displayInspector = displayInspector
        self.desktopImageURLForScreen = desktopImageURLForScreen
        self.setDesktopImage = setDesktopImage
        self.restartAgent = restartAgent
        self.clearCache = clearCache
    }

    private enum SerializedApplyStep: Sendable {
        case updated
        case alreadyInSync
        case smoothApplyEligible
    }

    func applyAllSpaces(
        assignments: [String: DisplayWallpaperAssignment],
        force: Bool,
        preferSmoothApply: Bool = false,
        activeSpaces: ActiveSpaceSnapshot? = nil
    ) async -> WallpaperApplyMode {
        guard !assignments.isEmpty else { return .alreadyInSync }

        let store = indexPlistStore
        let cacheDir = wallpaperCacheDirectory
        let clearCacheFn = clearCache ?? Self.clearWallpaperAgentCache
        let restartAgentFn = restartAgent ?? Self.restartWallpaperAgent

        let storeResult: Result<SerializedApplyStep, Error>
        do {
            storeResult = try await serializer.run {
                await Task.detached(priority: .userInitiated) {
                    do {
                        if !force && preferSmoothApply {
                            switch try store.inspectSyncState(
                                assignments: assignments,
                                activeSpaces: activeSpaces
                            ) {
                            case .alreadyInSync:
                                return .success(.alreadyInSync)
                            case .smoothApplyEligible:
                                return .success(.smoothApplyEligible)
                            case .requiresIndexUpdate:
                                break
                            }
                        }

                        let outcome = try store.apply(
                            assignments: assignments,
                            force: force,
                            activeSpaces: activeSpaces
                        )
                        if outcome == .updated {
                            clearCacheFn(cacheDir)
                            await restartAgentFn()
                            return .success(.updated)
                        }
                        return .success(.alreadyInSync)
                    } catch {
                        return .failure(error)
                    }
                }.value
            }
        } catch is CancellationError {
            return .alreadyInSync
        } catch {
            storeResult = .failure(error)
        }

        switch storeResult {
        case .success(.updated):
            return .indexPlistUpdated
        case .success(.alreadyInSync):
            _ = await catchUpActiveSpace(assignments: assignments, force: force)
            return .alreadyInSync
        case .success(.smoothApplyEligible):
            let failedDisplayUUIDs = await applySmoothActiveSpace(assignments: assignments)
            if failedDisplayUUIDs.isEmpty {
                return .alreadyInSync
            }
            return await applyAllSpaces(
                assignments: assignments,
                force: false,
                preferSmoothApply: false,
                activeSpaces: activeSpaces
            )
        case let .failure(error):
            // Never fall back to NSWorkspace if creating the one-time backup failed,
            // since setDesktopImageURL still mutates the active Space in Index.plist.
            if case .backupFailed = error as? IndexPlistStoreError {
                return .failed(reason: error.localizedDescription)
            }
            let primaryURLs = assignments.compactMapValues(\.primaryURL)
            let failedDisplayUUIDs = await applyActiveSpace(assignments: primaryURLs, force: force)
            return .workspaceFallback(
                reason: error.localizedDescription,
                failedDisplayUUIDs: failedDisplayUUIDs
            )
        }
    }

    @MainActor
    private func applySmoothActiveSpace(
        assignments: [String: DisplayWallpaperAssignment]
    ) -> Set<String> {
        let inspector = displayInspector ?? Self.defaultDisplayInspector
        let matchedScreens = inspector.screens(for: Set(assignments.keys))
        var failedDisplayUUIDs: Set<String> = []

        for (uuid, assignment) in assignments {
            guard let screen = matchedScreens[uuid] else { continue }
            let currentURL = currentDesktopImageURL(for: screen)

            switch assignment {
            case let .single(targetURL):
                let alreadyMatches = Self.urlMatchesAny(currentURL, in: [targetURL])
                if !alreadyMatches {
                    do {
                        try applyToScreen(
                            targetURL,
                            screen: screen,
                            forceReload: false,
                            currentURLMatchesTarget: false
                        )
                    } catch {
                        failedDisplayUUIDs.insert(uuid)
                    }
                }

            case let .shuffle(urls, _):
                guard let fallbackTarget = urls.first else { continue }
                if !Self.urlMatchesAny(currentURL, in: urls) {
                    try? applyToScreen(
                        fallbackTarget,
                        screen: screen,
                        forceReload: false,
                        currentURLMatchesTarget: false
                    )
                }
            }
        }

        return failedDisplayUUIDs
    }

    @MainActor
    @discardableResult
    func catchUpActiveSpace(
        assignments: [String: DisplayWallpaperAssignment],
        force: Bool
    ) -> Set<String> {
        let inspector = displayInspector ?? Self.defaultDisplayInspector
        let matchedScreens = inspector.screens(for: Set(assignments.keys))
        var displaysNeedingIndexSync: Set<String> = []

        for (uuid, assignment) in assignments {
            guard let screen = matchedScreens[uuid] else { continue }
            let currentURL = currentDesktopImageURL(for: screen)

            switch assignment {
            case let .single(targetURL):
                let alreadyMatches = Self.urlMatchesAny(currentURL, in: [targetURL])
                if force || !alreadyMatches {
                    try? applyToScreen(
                        targetURL,
                        screen: screen,
                        forceReload: force,
                        currentURLMatchesTarget: alreadyMatches
                    )
                }

            case let .shuffle(urls, _):
                guard let fallbackTarget = urls.first else { continue }
                let matchesAnyInSet = Self.urlMatchesAny(currentURL, in: urls)
                if !matchesAnyInSet {
                    // Newly created Space inherited an unmasked wallpaper: mask immediately and
                    // ask the coordinator to sync the new Space entry into Index.plist.
                    displaysNeedingIndexSync.insert(uuid)
                    try? applyToScreen(
                        fallbackTarget,
                        screen: screen,
                        forceReload: force,
                        currentURLMatchesTarget: false
                    )
                } else if force, let currentURL {
                    try? applyToScreen(
                        currentURL,
                        screen: screen,
                        forceReload: true,
                        currentURLMatchesTarget: true
                    )
                }
            }
        }

        return displaysNeedingIndexSync
    }

    @MainActor
    @discardableResult
    func applyActiveSpace(assignments: [String: URL], force: Bool) -> Set<String> {
        let inspector = displayInspector ?? Self.defaultDisplayInspector
        let matchedScreens = inspector.screens(for: Set(assignments.keys))
        var failedDisplayUUIDs: Set<String> = []

        for (uuid, targetURL) in assignments {
            guard let screen = matchedScreens[uuid] else {
                failedDisplayUUIDs.insert(uuid)
                continue
            }
            do {
                try applyToScreen(targetURL, screen: screen, forceReload: force)
            } catch {
                failedDisplayUUIDs.insert(uuid)
            }
        }

        return failedDisplayUUIDs
    }

    func restoreBackup() async throws {
        let store = indexPlistStore
        let cacheDir = wallpaperCacheDirectory
        let clearCacheFn = clearCache ?? Self.clearWallpaperAgentCache
        let restartAgentFn = restartAgent ?? Self.restartWallpaperAgent

        try await serializer.run {
            try await Task.detached(priority: .userInitiated) {
                try store.restoreBackup()
                clearCacheFn(cacheDir)
                await restartAgentFn()
            }.value
        }
    }

    @MainActor
    private func currentDesktopImageURL(for screen: NSScreen) -> URL? {
        if let desktopImageURLForScreen {
            return desktopImageURLForScreen(screen)
        }
        return NSWorkspace.shared.desktopImageURL(for: screen)
    }

    @MainActor
    private func applyToScreen(
        _ imageURL: URL,
        screen: NSScreen,
        forceReload: Bool,
        currentURLMatchesTarget: Bool? = nil
    ) throws {
        let options: [NSWorkspace.DesktopImageOptionKey: Any] = [
            .imageScaling: NSImageScaling.scaleProportionallyUpOrDown.rawValue,
            .allowClipping: true,
        ]
        let apply = setDesktopImage ?? { url, targetScreen, opts in
            try NSWorkspace.shared.setDesktopImageURL(url, for: targetScreen, options: opts)
        }

        var hopURLToCleanup: URL?
        if forceReload {
            let matchesCurrent = currentURLMatchesTarget
                ?? Self.urlMatchesAny(currentDesktopImageURL(for: screen), in: [imageURL])
            if matchesCurrent, let hopURL = Self.makeReloadHopURL(for: imageURL) {
                do {
                    try apply(hopURL, screen, options)
                    hopURLToCleanup = hopURL
                } catch {
                    try? FileManager.default.removeItem(at: hopURL)
                }
            }
        }

        try apply(imageURL, screen, options)
        if let hopURLToCleanup {
            try? FileManager.default.removeItem(at: hopURLToCleanup)
        }
    }

    private static func urlMatchesAny(_ currentURL: URL?, in targets: [URL]) -> Bool {
        guard let currentURL, !targets.isEmpty else { return false }
        let currentStandardized = currentURL.standardizedFileURL
        if targets.contains(where: { $0 == currentURL || $0.standardizedFileURL == currentStandardized }) {
            return true
        }
        // Only resolve symlinks on disk when fast standardized path comparison disagrees.
        let currentCanonical = FileSystem.canonicalFileURL(currentURL)
        return targets.contains { FileSystem.canonicalFileURL($0) == currentCanonical }
    }

    private static func makeReloadHopURL(for targetURL: URL) -> URL? {
        let fm = FileManager.default
        guard fm.fileExists(atPath: targetURL.path) else {
            return nil
        }

        let reloadDir = reloadHopDirectory
        do {
            try fm.createDirectory(at: reloadDir, withIntermediateDirectories: true)
        } catch {
            Log.wallpaper.warning("Failed to create reload hop directory: \(error.localizedDescription, privacy: .public)")
            return nil
        }

        let ext = targetURL.pathExtension
        let suffix = ext.isEmpty ? "" : ".\(ext)"
        let fileName = "reload-\(UUID().uuidString)\(suffix)"
        let hopURL = reloadDir.appendingPathComponent(fileName, isDirectory: false)

        if (try? fm.linkItem(at: targetURL, to: hopURL)) != nil {
            return hopURL
        }
        if (try? fm.copyItem(at: targetURL, to: hopURL)) != nil {
            return hopURL
        }
        if (try? fm.createSymbolicLink(at: hopURL, withDestinationURL: targetURL)) != nil {
            return hopURL
        }
        return nil
    }

    private static func clearWallpaperAgentCache(at cacheDirectory: URL) {
        let fm = FileManager.default
        guard let entries = try? fm.contentsOfDirectory(
            at: cacheDirectory,
            includingPropertiesForKeys: nil
        ) else {
            return
        }
        for entry in entries {
            try? fm.removeItem(at: entry)
        }
    }

    private static func restartWallpaperAgent() async {
        let uid = getuid()
        do {
            let result = try await ProcessRunner.run(
                executablePath: "/bin/launchctl",
                arguments: ["kickstart", "-k", "gui/\(uid)/com.apple.wallpaper.agent"],
                timeout: 8
            )
            if result.terminationStatus == 0 {
                return
            }
            Log.wallpaper.warning(
                "launchctl kickstart exited with status \(result.terminationStatus): \(result.stderrString, privacy: .public)"
            )
        } catch {
            Log.wallpaper.warning("launchctl kickstart failed: \(error.localizedDescription, privacy: .public)")
        }

        do {
            let fallback = try await ProcessRunner.run(
                executablePath: "/usr/bin/killall",
                arguments: ["-u", NSUserName(), "WallpaperAgent"],
                timeout: 8
            )
            if fallback.terminationStatus != 0 {
                Log.wallpaper.warning(
                    "killall WallpaperAgent exited with status \(fallback.terminationStatus): \(fallback.stderrString, privacy: .public)"
                )
            }
        } catch {
            Log.wallpaper.error("killall WallpaperAgent failed: \(error.localizedDescription, privacy: .public)")
        }
    }
}
