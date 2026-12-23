import AppKit
import Foundation
import Observation
import os

enum UpdateState: Equatable, Sendable {
    case idle
    case available(UpdateManifest)
    case downloading(UpdateManifest, progress: Double?)
    case verifying(UpdateManifest)
    case installing(UpdateManifest)
    case failed(message: String, fallbackURL: URL?)

    var isBusy: Bool {
        switch self {
        case .downloading, .verifying, .installing:
            return true
        case .idle, .available, .failed:
            return false
        }
    }
}

private final class UpdateCleanupState: @unchecked Sendable {
    private struct Storage {
        var wakeObserver: NSObjectProtocol?
        var wakeCenter: NotificationCenter?
        var dailyTask: Task<Void, Never>?
        var checkTask: Task<Void, Never>?
        var installTask: Task<Void, Never>?
    }

    private let lock = OSAllocatedUnfairLock(uncheckedState: Storage())

    func setWakeObserver(_ token: NSObjectProtocol, center: NotificationCenter) {
        let old = lock.withLockUnchecked { storage -> (NSObjectProtocol?, NotificationCenter?) in
            let prev = (storage.wakeObserver, storage.wakeCenter)
            storage.wakeObserver = token
            storage.wakeCenter = center
            return prev
        }
        if let token = old.0, let center = old.1 {
            center.removeObserver(token)
        }
    }

    func setDailyTask(_ task: Task<Void, Never>?) {
        let old = lock.withLockUnchecked { storage -> Task<Void, Never>? in
            let prev = storage.dailyTask
            storage.dailyTask = task
            return prev
        }
        old?.cancel()
    }

    func setCheckTask(_ task: Task<Void, Never>?) {
        let old = lock.withLockUnchecked { storage -> Task<Void, Never>? in
            let prev = storage.checkTask
            storage.checkTask = task
            return prev
        }
        old?.cancel()
    }

    func setInstallTask(_ task: Task<Void, Never>?) {
        let old = lock.withLockUnchecked { storage -> Task<Void, Never>? in
            let prev = storage.installTask
            storage.installTask = task
            return prev
        }
        old?.cancel()
    }

    func cancelAll() {
        let snapshot = lock.withLockUnchecked { storage -> Storage in
            let current = storage
            storage = Storage()
            return current
        }
        snapshot.dailyTask?.cancel()
        snapshot.checkTask?.cancel()
        snapshot.installTask?.cancel()
        if let token = snapshot.wakeObserver, let center = snapshot.wakeCenter {
            center.removeObserver(token)
        }
    }
}

@Observable
@MainActor
final class UpdateManager {
    static let dailyCheckInterval: TimeInterval = 24 * 60 * 60
    static let invokedCheckInterval: TimeInterval = 60 * 60
    static let lastCheckDateKey = "lastUpdateCheckDate"
    nonisolated static let autoUpdateEnabledInfoKey = "MaskeradeAutoUpdateEnabled"

    private(set) var state: UpdateState = .idle

    private let fetcher: any UpdateFetching
    private let verifier: any UpdateVerifying
    private let installer: any UpdateInstalling
    private let currentVersionProvider: @Sendable () -> AppVersionInfo?
    private let autoUpdateEnabledProvider: @Sendable () -> Bool
    private let isManagedByHomebrewProvider: @Sendable () -> Bool
    private let osVersionProvider: @Sendable () -> OperatingSystemVersion
    private let now: @Sendable () -> Date
    private let userDefaults: UserDefaults
    private let workspaceCenter: NotificationCenter
    private let terminateApp: @MainActor () -> Void
    private let sleep: @Sendable (Duration) async throws -> Void
    private let dailyInterval: TimeInterval
    private let invokedInterval: TimeInterval
    private let enforceSigningIdentity: Bool

    private let cleanup = UpdateCleanupState()
    private var hasStarted = false
    private var isChecking = false
    private var hasResolvedAppIdentity = false
    private var cachedAppIdentity: UpdateIdentity?
    private var dismissedVersion: SemanticVersion?
    private var lastCheckDate: Date?

    init(
        fetcher: any UpdateFetching = UpdateFetcher(),
        verifier: any UpdateVerifying = UpdateVerifier(),
        installer: any UpdateInstalling = UpdateInstaller(),
        currentVersionProvider: @Sendable @escaping () -> AppVersionInfo? = { AppVersionInfo.current() },
        autoUpdateEnabledProvider: @Sendable @escaping () -> Bool = { UpdateManager.isAutoUpdateEnabled() },
        isManagedByHomebrewProvider: @Sendable @escaping () -> Bool = { UpdateManager.isManagedByHomebrewCask() },
        osVersionProvider: @Sendable @escaping () -> OperatingSystemVersion = {
            ProcessInfo.processInfo.operatingSystemVersion
        },
        now: @Sendable @escaping () -> Date = { Date() },
        userDefaults: UserDefaults = .standard,
        workspaceCenter: NotificationCenter = NSWorkspace.shared.notificationCenter,
        terminateApp: @MainActor @escaping () -> Void = { NSApp.terminate(nil) },
        sleep: @Sendable @escaping (Duration) async throws -> Void = { try await Task.sleep(for: $0) },
        dailyInterval: TimeInterval = UpdateManager.dailyCheckInterval,
        invokedInterval: TimeInterval = UpdateManager.invokedCheckInterval,
        enforceSigningIdentity: Bool = true
    ) {
        self.fetcher = fetcher
        self.verifier = verifier
        self.installer = installer
        self.currentVersionProvider = currentVersionProvider
        self.autoUpdateEnabledProvider = autoUpdateEnabledProvider
        self.isManagedByHomebrewProvider = isManagedByHomebrewProvider
        self.osVersionProvider = osVersionProvider
        self.now = now
        self.userDefaults = userDefaults
        self.workspaceCenter = workspaceCenter
        self.terminateApp = terminateApp
        self.sleep = sleep
        self.dailyInterval = dailyInterval
        self.invokedInterval = invokedInterval
        self.enforceSigningIdentity = enforceSigningIdentity
        self.lastCheckDate = userDefaults.object(forKey: Self.lastCheckDateKey) as? Date
    }

    deinit {
        cleanup.cancelAll()
    }

    #if DEBUG
    static func makePreview(state: UpdateState = .idle) -> UpdateManager {
        let suite = "dev.tsndr.maskerade.update-preview"
        let defaults = UserDefaults(suiteName: suite) ?? .standard
        defaults.removePersistentDomain(forName: suite)
        let manager = UpdateManager(userDefaults: defaults, enforceSigningIdentity: false)
        manager.state = state
        return manager
    }
    #endif

    func start() {
        guard !hasStarted else { return }
        hasStarted = true

        let installer = self.installer
        Task.detached(priority: .utility) {
            installer.pruneStaleStagingDirectories()
        }

        guard hasBasicUpdateEligibility else { return }

        let wakeToken = workspaceCenter.addObserver(
            forName: NSWorkspace.didWakeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.checkIfIntervalElapsed(self?.dailyInterval ?? Self.dailyCheckInterval)
            }
        }
        cleanup.setWakeObserver(wakeToken, center: workspaceCenter)

        let dailyTask = Task { @MainActor [weak self] in
            guard let self else { return }
            await self.runDailyCheckLoop()
        }
        cleanup.setDailyTask(dailyTask)

        // Always check when the app starts.
        triggerCheck()
    }

    func stop() {
        cleanup.cancelAll()
        hasStarted = false
        isChecking = false
    }

    func checkIfInvokedIntervalElapsed() {
        guard hasStarted else { return }
        checkIfIntervalElapsed(invokedInterval)
    }

    func dismissAvailableUpdate() {
        switch state {
        case let .available(manifest):
            dismissedVersion = manifest.version
            state = .idle
        case .failed:
            state = .idle
        case .idle, .downloading, .verifying, .installing:
            break
        }
    }

    func cancelInstall() {
        guard case let .downloading(manifest, _) = state else { return }
        cleanup.setInstallTask(nil)
        state = .available(manifest)
    }

    func installAvailableUpdate() {
        guard case let .available(manifest) = state else { return }

        guard autoUpdateEnabledProvider(),
              !isManagedByHomebrewProvider(),
              let currentVersion = currentVersionProvider(),
              !currentVersion.isPlaceholder
        else {
            state = .failed(
                message: "Automatic installation is unavailable for this installation.",
                fallbackURL: manifest.releaseNotesURL
            )
            return
        }

        let expectedIdentity: UpdateIdentity
        if enforceSigningIdentity {
            guard let identity = currentCachedOrResolvedIdentity() else {
                state = .failed(
                    message: "Automatic installation requires a Developer ID signed build.",
                    fallbackURL: manifest.releaseNotesURL
                )
                return
            }
            expectedIdentity = identity
        } else {
            expectedIdentity = currentCachedOrResolvedIdentity()
                ?? UpdateIdentity(bundleIdentifier: "dev.tsndr.maskerade", teamIdentifier: "0000000000")
        }

        switch installer.checkInstallability() {
        case .installable:
            break
        case let .requiresManualInstall(reason):
            state = .failed(message: reason, fallbackURL: manifest.releaseNotesURL)
            return
        }

        state = .downloading(manifest, progress: nil)

        let fetcher = self.fetcher
        let installer = self.installer
        let terminateApp = self.terminateApp

        let task = Task { @MainActor [weak self] in
            guard let self else { return }
            defer { self.cleanup.setInstallTask(nil) }

            var downloadedDMG: URL?
            defer {
                if let downloadedDMG {
                    try? FileManager.default.removeItem(at: downloadedDMG)
                }
            }

            do {
                let dmgURL = try await fetcher.downloadDMG(from: manifest.dmgURL) { [weak self] fraction in
                    Task { @MainActor [weak self] in
                        guard let self, case .downloading = self.state else { return }
                        self.state = .downloading(manifest, progress: fraction)
                    }
                }
                downloadedDMG = dmgURL

                guard !Task.isCancelled else { return }
                self.state = .verifying(manifest)

                let stagedUpdate = try await Task.detached(priority: .userInitiated) {
                    try installer.stageAndVerifyUpdate(
                        dmgURL: dmgURL,
                        manifest: manifest,
                        current: currentVersion,
                        expectedIdentity: expectedIdentity
                    )
                }.value

                guard !Task.isCancelled else {
                    try? FileManager.default.removeItem(at: stagedUpdate.stagingDirectory)
                    return
                }

                self.state = .installing(manifest)
                try await installer.launchReplacementAndTerminate(
                    stagedUpdate: stagedUpdate,
                    terminateApp: terminateApp
                )
            } catch is CancellationError {
                if case .downloading = self.state {
                    self.state = .available(manifest)
                }
            } catch let urlError as URLError where urlError.code == .cancelled {
                if case .downloading = self.state {
                    self.state = .available(manifest)
                }
            } catch {
                self.state = .failed(
                    message: error.localizedDescription,
                    fallbackURL: manifest.releaseNotesURL
                )
            }
        }
        cleanup.setInstallTask(task)
    }

    func performCheckNow() async {
        guard hasBasicUpdateEligibility, !isChecking, !state.isBusy else { return }
        guard let currentVersion = currentVersionProvider() else { return }

        isChecking = true
        defer { isChecking = false }

        if enforceSigningIdentity {
            let identity = await resolveAppIdentityIfNeeded()
            guard !Task.isCancelled else { return }
            guard identity != nil else {
                cleanup.cancelAll()
                return
            }
        }

        let checkTime = now()
        lastCheckDate = checkTime
        userDefaults.set(checkTime, forKey: Self.lastCheckDateKey)

        do {
            let manifest = try await fetcher.fetchManifest()
            guard !Task.isCancelled else { return }

            let osVersion = osVersionProvider()
            guard UpdateManifestValidator.isEligibleUpdate(
                manifest: manifest,
                current: currentVersion,
                osVersion: osVersion
            ) else {
                if case .available = state {
                    state = .idle
                }
                return
            }

            if dismissedVersion == manifest.version {
                return
            }

            if !state.isBusy {
                state = .available(manifest)
            }
        } catch {
            // Background checks fail silently to avoid interrupting the user when offline.
        }
    }

    nonisolated static let defaultHomebrewCaskroomDirectories: [URL] = [
        URL(fileURLWithPath: "/opt/homebrew/Caskroom/maskerade", isDirectory: true),
        URL(fileURLWithPath: "/usr/local/Caskroom/maskerade", isDirectory: true),
    ]

    nonisolated static func isManagedByHomebrewCask(
        appBundleURL: URL = Bundle.main.bundleURL,
        caskroomDirectories: [URL] = UpdateManager.defaultHomebrewCaskroomDirectories,
        homeDirectoryURL: URL = FileManager.default.homeDirectoryForCurrentUser,
        fileManager: FileManager = .default
    ) -> Bool {
        let resolvedAppPath = appBundleURL.standardizedFileURL.resolvingSymlinksInPath().path
        let appName = appBundleURL.lastPathComponent
        let standardAppPaths: Set<String> = [
            URL(fileURLWithPath: "/Applications", isDirectory: true)
                .appendingPathComponent(appName, isDirectory: true)
                .standardizedFileURL.path,
            homeDirectoryURL
                .appendingPathComponent("Applications", isDirectory: true)
                .appendingPathComponent(appName, isDirectory: true)
                .standardizedFileURL.path,
        ]
        let isInStandardApplications = standardAppPaths.contains(resolvedAppPath)

        for caskroomDir in caskroomDirectories {
            let metadataDir = caskroomDir.appendingPathComponent(".metadata", isDirectory: true)
            var isDir: ObjCBool = false
            guard fileManager.fileExists(atPath: metadataDir.path, isDirectory: &isDir),
                  isDir.boolValue
            else {
                continue
            }

            let metadataEntries = (try? fileManager.contentsOfDirectory(
                at: metadataDir,
                includingPropertiesForKeys: nil,
                options: [.skipsHiddenFiles]
            )) ?? []
            guard !metadataEntries.isEmpty else {
                continue
            }

            if isInStandardApplications {
                return true
            }

            // Also detect custom --appdir installs if a Caskroom version entry symlinks to this bundle.
            let versionEntries = (try? fileManager.contentsOfDirectory(
                at: caskroomDir,
                includingPropertiesForKeys: nil,
                options: [.skipsHiddenFiles]
            )) ?? []
            for entry in versionEntries {
                let candidate = entry.appendingPathComponent(appName, isDirectory: true)
                if candidate.resolvingSymlinksInPath().standardizedFileURL.path == resolvedAppPath {
                    return true
                }
            }
        }

        return false
    }

    nonisolated static func isAutoUpdateEnabled(in bundle: Bundle = .main) -> Bool {
        if let boolValue = bundle.object(forInfoDictionaryKey: autoUpdateEnabledInfoKey) as? Bool {
            return boolValue
        }
        if let stringValue = bundle.object(forInfoDictionaryKey: autoUpdateEnabledInfoKey) as? String {
            switch stringValue.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
            case "yes", "true", "1":
                return true
            default:
                return false
            }
        }
        return false
    }

    private var hasBasicUpdateEligibility: Bool {
        guard autoUpdateEnabledProvider(), !isManagedByHomebrewProvider() else {
            return false
        }
        guard let currentVersion = currentVersionProvider(), !currentVersion.isPlaceholder else {
            return false
        }
        if enforceSigningIdentity, hasResolvedAppIdentity, cachedAppIdentity == nil {
            return false
        }
        return true
    }

    private func resolveAppIdentityIfNeeded() async -> UpdateIdentity? {
        if hasResolvedAppIdentity {
            return cachedAppIdentity
        }
        let verifier = self.verifier
        let identity = await Task.detached(priority: .utility) {
            verifier.currentAppIdentity()
        }.value
        cachedAppIdentity = identity
        hasResolvedAppIdentity = true
        return identity
    }

    private func currentCachedOrResolvedIdentity() -> UpdateIdentity? {
        if !hasResolvedAppIdentity {
            cachedAppIdentity = verifier.currentAppIdentity()
            hasResolvedAppIdentity = true
        }
        return cachedAppIdentity
    }

    private func checkIfIntervalElapsed(_ interval: TimeInterval) {
        guard !isChecking, !state.isBusy, hasBasicUpdateEligibility else { return }
        if let lastCheckDate {
            let elapsed = now().timeIntervalSince(lastCheckDate)
            if elapsed >= 0 && elapsed < interval {
                return
            }
        }
        triggerCheck()
    }

    private func triggerCheck() {
        guard !isChecking, !state.isBusy else { return }
        let task = Task { @MainActor [weak self] in
            guard let self else { return }
            await self.performCheckNow()
        }
        cleanup.setCheckTask(task)
    }

    private func runDailyCheckLoop() async {
        while !Task.isCancelled {
            let delaySeconds: TimeInterval
            if let lastCheckDate {
                let elapsed = max(0, now().timeIntervalSince(lastCheckDate))
                delaySeconds = max(1, dailyInterval - elapsed)
            } else {
                delaySeconds = dailyInterval
            }

            do {
                try await sleep(.seconds(delaySeconds))
            } catch {
                return
            }

            guard !Task.isCancelled else { return }
            checkIfIntervalElapsed(dailyInterval)
        }
    }
}
