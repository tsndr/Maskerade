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
    func applyAllSpaces(assignments: [String: DisplayWallpaperAssignment], force: Bool) async -> WallpaperApplyMode
    @MainActor func catchUpActiveSpace(assignments: [String: DisplayWallpaperAssignment], force: Bool) -> Set<String>
    @MainActor func applyActiveSpace(assignments: [String: URL], force: Bool) -> Set<String>
    func restoreBackup() async throws
}

extension WallpaperApplying {
    func applyAllSpaces(assignments: [String: DisplayWallpaperAssignment]) async -> WallpaperApplyMode {
        await applyAllSpaces(assignments: assignments, force: false)
    }

    func applyAllSpaces(assignments: [String: URL], force: Bool = false) async -> WallpaperApplyMode {
        await applyAllSpaces(assignments: assignments.mapValues { .single($0) }, force: force)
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

private actor WallpaperApplySerializer {
    private var isRunning = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    func run<T: Sendable>(_ operation: @Sendable () async throws -> T) async rethrows -> T {
        if isRunning {
            await withCheckedContinuation { continuation in
                waiters.append(continuation)
            }
        }
        isRunning = true
        defer {
            if !waiters.isEmpty {
                let next = waiters.removeFirst()
                next.resume()
            } else {
                isRunning = false
            }
        }
        return try await operation()
    }
}

struct WallpaperApplier: WallpaperApplying, Sendable {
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
            self.wallpaperCacheDirectory = URL(fileURLWithPath: NSHomeDirectory())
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

    func applyAllSpaces(
        assignments: [String: DisplayWallpaperAssignment],
        force: Bool
    ) async -> WallpaperApplyMode {
        guard !assignments.isEmpty else { return .alreadyInSync }

        let store = indexPlistStore
        let cacheDir = wallpaperCacheDirectory
        let clearCacheFn = clearCache ?? Self.clearWallpaperAgentCache
        let restartAgentFn = restartAgent ?? Self.restartWallpaperAgent

        let storeResult: Result<IndexPlistApplyOutcome, Error> = await serializer.run {
            await Task.detached(priority: .userInitiated) {
                do {
                    let outcome = try store.apply(assignments: assignments, force: force)
                    if outcome == .updated {
                        clearCacheFn(cacheDir)
                        await restartAgentFn()
                    }
                    return .success(outcome)
                } catch {
                    return .failure(error)
                }
            }.value
        }

        switch storeResult {
        case .success(.updated):
            return .indexPlistUpdated
        case .success(.alreadyInSync):
            _ = await catchUpActiveSpace(assignments: assignments, force: force)
            return .alreadyInSync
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
    @discardableResult
    func catchUpActiveSpace(
        assignments: [String: DisplayWallpaperAssignment],
        force: Bool
    ) -> Set<String> {
        let inspector: any DisplayInspecting = displayInspector ?? DisplayInspector()
        let matchedScreens = inspector.screens(for: Set(assignments.keys))
        var displaysNeedingIndexSync: Set<String> = []

        for (uuid, assignment) in assignments {
            guard let screen = matchedScreens[uuid] else { continue }
            let currentURL = currentDesktopImageURL(for: screen)

            switch assignment {
            case let .single(targetURL):
                let alreadyMatches = Self.fileURLsMatch(currentURL, targetURL)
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
                let matchesAnyInSet = urls.contains { Self.fileURLsMatch(currentURL, $0) }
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
        let inspector: any DisplayInspecting = displayInspector ?? DisplayInspector()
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

        if forceReload {
            let matchesCurrent = currentURLMatchesTarget
                ?? Self.fileURLsMatch(currentDesktopImageURL(for: screen), imageURL)
            if matchesCurrent {
                let hopURL = Self.makeReloadHopURL(for: imageURL)
                defer { try? FileManager.default.removeItem(at: hopURL) }
                try? apply(hopURL, screen, options)
            }
        }

        try apply(imageURL, screen, options)
    }

    private static func fileURLsMatch(_ lhs: URL?, _ rhs: URL) -> Bool {
        guard let lhs else { return false }
        if lhs == rhs || lhs.standardizedFileURL == rhs.standardizedFileURL {
            return true
        }
        return lhs.resolvingSymlinksInPath().standardizedFileURL
            == rhs.resolvingSymlinksInPath().standardizedFileURL
    }

    private static func makeReloadHopURL(for targetURL: URL) -> URL {
        let ext = targetURL.pathExtension
        let suffix = ext.isEmpty ? "" : ".\(ext)"
        let fileName = ".reload-\(UUID().uuidString)\(suffix)"
        let fm = FileManager.default
        let targetExists = fm.fileExists(atPath: targetURL.path)

        let parentCandidate = targetURL
            .deletingLastPathComponent()
            .appendingPathComponent(fileName, isDirectory: false)
        if targetExists {
            if (try? fm.linkItem(at: targetURL, to: parentCandidate)) != nil {
                return parentCandidate
            }
            if (try? fm.createSymbolicLink(at: parentCandidate, withDestinationURL: targetURL)) != nil {
                return parentCandidate
            }
        }

        let tempCandidate = fm.temporaryDirectory.appendingPathComponent(fileName, isDirectory: false)
        if targetExists,
           (try? fm.linkItem(at: targetURL, to: tempCandidate)) == nil
        {
            try? fm.createSymbolicLink(at: tempCandidate, withDestinationURL: targetURL)
        }
        return tempCandidate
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
        let launchctlStatus = await runProcess(
            executablePath: "/bin/launchctl",
            arguments: ["kickstart", "-k", "gui/\(uid)/com.apple.wallpaper.agent"]
        )
        if launchctlStatus == 0 {
            return
        }
        _ = await runProcess(
            executablePath: "/usr/bin/killall",
            arguments: ["-u", NSUserName(), "WallpaperAgent"]
        )
    }

    private static func runProcess(executablePath: String, arguments: [String]) async -> Int32? {
        await withCheckedContinuation { continuation in
            let process = Process()
            process.executableURL = URL(fileURLWithPath: executablePath)
            process.arguments = arguments
            process.standardOutput = FileHandle.nullDevice
            process.standardError = FileHandle.nullDevice
            process.terminationHandler = { finished in
                continuation.resume(returning: finished.terminationStatus)
            }
            do {
                try process.run()
            } catch {
                process.terminationHandler = nil
                continuation.resume(returning: nil)
            }
        }
    }
}
