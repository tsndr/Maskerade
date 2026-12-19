import AppKit
import Foundation

enum WallpaperApplyMode: Equatable, Sendable {
    case indexPlistUpdated
    case alreadyInSync
    case workspaceFallback(String)
}

struct WallpaperApplier: Sendable {
    let indexPlistStore: IndexPlistStore
    let wallpaperCacheDirectory: URL

    init(
        indexPlistStore: IndexPlistStore = IndexPlistStore(),
        wallpaperCacheDirectory: URL? = nil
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
    }

    func applyAllSpaces(assignments: [String: URL], force: Bool = false) async -> WallpaperApplyMode {
        guard !assignments.isEmpty else { return .alreadyInSync }

        let store = indexPlistStore
        let cacheDir = wallpaperCacheDirectory

        let storeResult: Result<IndexPlistApplyOutcome, Error> = await Task.detached(priority: .userInitiated) {
            do {
                let outcome = try store.apply(assignments: assignments, force: force)
                if outcome == .updated {
                    Self.clearWallpaperAgentCache(at: cacheDir)
                    Self.restartWallpaperAgent()
                }
                return .success(outcome)
            } catch {
                return .failure(error)
            }
        }.value

        switch storeResult {
        case .success(.updated):
            return .indexPlistUpdated
        case .success(.alreadyInSync):
            await catchUpActiveSpace(assignments: assignments)
            return .alreadyInSync
        case let .failure(error):
            await applyViaWorkspace(assignments: assignments)
            return .workspaceFallback(error.localizedDescription)
        }
    }

    @MainActor
    func catchUpActiveSpace(assignments: [String: URL]) {
        let inspector = DisplayInspector()
        let workspace = NSWorkspace.shared

        for (uuid, targetURL) in assignments {
            guard let screen = inspector.screen(for: uuid) else { continue }
            let currentURL = workspace.desktopImageURL(for: screen)?
                .resolvingSymlinksInPath()
                .standardizedFileURL
            let expectedURL = targetURL
                .resolvingSymlinksInPath()
                .standardizedFileURL
            if currentURL != expectedURL {
                applyToScreen(targetURL, screen: screen)
            }
        }
    }

    @MainActor
    private func applyViaWorkspace(assignments: [String: URL]) {
        let inspector = DisplayInspector()
        for (uuid, targetURL) in assignments {
            guard let screen = inspector.screen(for: uuid) else { continue }
            applyToScreen(targetURL, screen: screen)
        }
    }

    @MainActor
    private func applyToScreen(_ imageURL: URL, screen: NSScreen) {
        let options: [NSWorkspace.DesktopImageOptionKey: Any] = [
            .imageScaling: NSImageScaling.scaleProportionallyUpOrDown.rawValue,
            .allowClipping: true,
        ]
        try? NSWorkspace.shared.setDesktopImageURL(imageURL, for: screen, options: options)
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

    private static func restartWallpaperAgent() {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/killall")
        process.arguments = ["WallpaperAgent"]
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        do {
            try process.run()
            process.waitUntilExit()
        } catch {
            // Best-effort restart; macOS relaunches WallpaperAgent automatically if killed.
        }
    }
}
