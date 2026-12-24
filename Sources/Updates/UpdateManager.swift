import AppKit
import Foundation
import Observation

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

@Observable
@MainActor
final class UpdateManager {
    static let dailyCheckInterval: TimeInterval = 24 * 60 * 60
    static let invokedCheckInterval: TimeInterval = 60 * 60
    static let defaultFailureBackoffInterval: TimeInterval = 10 * 60
    static let lastCheckDateKey = "lastUpdateCheckDate"
    nonisolated static let autoUpdateEnabledInfoKey = UpdateEligibility.autoUpdateEnabledInfoKey

    private static let startupTaskKey = "startup"
    private static let dailyTaskKey = "daily"
    private static let checkTaskKey = "check"
    private static let installTaskKey = "install"

    private(set) var state: UpdateState = .idle

    private let fetcher: any UpdateFetching
    private let verifier: any UpdateVerifying
    private let installer: any UpdateInstalling
    private let eligibility: UpdateEligibilityCache
    private let osVersionProvider: @Sendable () -> OperatingSystemVersion
    private let now: @Sendable () -> Date
    private let userDefaults: UserDefaults
    private let workspaceCenter: NotificationCenter
    private let terminateApp: @MainActor () -> Void
    private let sleep: @Sendable (Duration) async throws -> Void
    private let dailyInterval: TimeInterval
    private let invokedInterval: TimeInterval
    private let failureBackoffInterval: TimeInterval
    private let enforceSigningIdentity: Bool

    private let cleanup = CleanupBag()
    private var hasStarted = false
    private var isChecking = false
    private var activeCheckID: UInt64 = 0
    private var activeInstallID: UInt64 = 0
    private var dismissedVersion: AppVersionInfo?
    private var lastCheckDate: Date?
    private var lastFailedCheckDate: Date?

    init(
        fetcher: any UpdateFetching = UpdateFetcher(),
        verifier: any UpdateVerifying = UpdateVerifier(),
        installer: any UpdateInstalling = UpdateInstaller(),
        currentVersionProvider: @Sendable @escaping () -> AppVersionInfo? = { AppVersionInfo.current() },
        autoUpdateEnabledProvider: @Sendable @escaping () -> Bool = { UpdateEligibility.isAutoUpdateEnabled() },
        isManagedByHomebrewProvider: @Sendable @escaping () -> Bool = { UpdateEligibility.isManagedByHomebrewCask() },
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
        failureBackoffInterval: TimeInterval = UpdateManager.defaultFailureBackoffInterval,
        enforceSigningIdentity: Bool = true
    ) {
        self.fetcher = fetcher
        self.verifier = verifier
        self.installer = installer
        self.eligibility = UpdateEligibilityCache(
            currentVersionProvider: currentVersionProvider,
            autoUpdateEnabledProvider: autoUpdateEnabledProvider,
            isManagedByHomebrewProvider: isManagedByHomebrewProvider,
            enforceSigningIdentity: enforceSigningIdentity
        )
        self.osVersionProvider = osVersionProvider
        self.now = now
        self.userDefaults = userDefaults
        self.workspaceCenter = workspaceCenter
        self.terminateApp = terminateApp
        self.sleep = sleep
        self.dailyInterval = dailyInterval
        self.invokedInterval = invokedInterval
        self.failureBackoffInterval = failureBackoffInterval
        self.enforceSigningIdentity = enforceSigningIdentity
        self.lastCheckDate = userDefaults.object(forKey: Self.lastCheckDateKey) as? Date
    }

    deinit {
        cleanup.cancelAndRemoveAll()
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

        guard eligibility.hasBasicEligibility else {
            let installer = self.installer
            let pruneTask = Task {
                await installer.pruneStaleStagingDirectories()
            }
            cleanup.setTask(pruneTask, forKey: Self.startupTaskKey)
            return
        }

        let wakeToken = workspaceCenter.addObserver(
            forName: NSWorkspace.didWakeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.checkIfIntervalElapsed(self?.dailyInterval ?? Self.dailyCheckInterval)
            }
        }
        cleanup.addObserver(center: workspaceCenter, token: wakeToken)

        let startupTask = Task { @MainActor [weak self] in
            guard let self else { return }
            await self.installer.pruneStaleStagingDirectories()
            guard !Task.isCancelled, self.eligibility.hasBasicEligibility else { return }

            await self.performCheckNow()
            guard !Task.isCancelled, self.eligibility.hasBasicEligibility else { return }

            let dailyTask = Task { @MainActor [weak self] in
                guard let self else { return }
                await self.runDailyCheckLoop()
            }
            self.cleanup.setTask(dailyTask, forKey: Self.dailyTaskKey)
        }
        cleanup.setTask(startupTask, forKey: Self.startupTaskKey)
    }

    func stop() {
        activeCheckID &+= 1
        activeInstallID &+= 1
        cleanup.cancelAndRemoveAll()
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
            dismissedVersion = AppVersionInfo(version: manifest.version, build: manifest.build)
            state = .idle
        case .failed:
            state = .idle
        case .idle, .downloading, .verifying, .installing:
            break
        }
    }

    func cancelInstall() {
        guard case let .downloading(manifest, _) = state else { return }
        activeInstallID &+= 1
        cleanup.clearTask(forKey: Self.installTaskKey)
        state = .available(manifest)
    }

    func installAvailableUpdate() {
        guard case let .available(manifest) = state else { return }

        guard eligibility.hasBasicEligibility,
              let currentVersion = eligibility.currentVersion,
              !currentVersion.isPlaceholder
        else {
            state = .failed(
                message: "Automatic installation is unavailable for this installation.",
                fallbackURL: manifest.releaseNotesURL
            )
            return
        }

        switch installer.checkInstallability() {
        case .installable:
            break
        case let .requiresManualInstall(reason):
            state = .failed(message: reason, fallbackURL: manifest.releaseNotesURL)
            return
        }

        activeInstallID &+= 1
        let installID = activeInstallID
        state = .downloading(manifest, progress: nil)

        let fetcher = self.fetcher
        let verifier = self.verifier
        let installer = self.installer
        let terminateApp = self.terminateApp
        let enforceSigningIdentity = self.enforceSigningIdentity

        let task = Task { @MainActor [weak self] in
            guard let self else { return }
            defer {
                if self.activeInstallID == installID {
                    self.cleanup.clearTask(forKey: Self.installTaskKey)
                }
            }

            var downloadedDMG: URL?
            defer {
                if let downloadedDMG {
                    try? FileManager.default.removeItem(at: downloadedDMG)
                }
            }

            do {
                let expectedIdentity: UpdateIdentity
                if enforceSigningIdentity {
                    guard let identity = await self.eligibility.resolveAppIdentityIfNeeded(using: verifier) else {
                        guard !Task.isCancelled, self.activeInstallID == installID else { return }
                        self.state = .failed(
                            message: "Automatic installation requires a Developer ID signed build.",
                            fallbackURL: manifest.releaseNotesURL
                        )
                        return
                    }
                    expectedIdentity = identity
                } else {
                    expectedIdentity = await self.eligibility.resolveAppIdentityIfNeeded(using: verifier)
                        ?? UpdateIdentity(bundleIdentifier: AppPaths.defaultBundleIdentifier, teamIdentifier: "0000000000")
                }

                guard !Task.isCancelled, self.activeInstallID == installID else { return }

                let dmgURL = try await fetcher.downloadDMG(from: manifest.dmgURL) { [weak self] fraction in
                    Task { @MainActor [weak self] in
                        guard let self,
                              self.activeInstallID == installID,
                              case .downloading = self.state
                        else {
                            return
                        }
                        self.state = .downloading(manifest, progress: fraction)
                    }
                }
                downloadedDMG = dmgURL

                guard !Task.isCancelled, self.activeInstallID == installID else { return }
                self.state = .verifying(manifest)

                let stagedUpdate = try await installer.stageAndVerifyUpdate(
                    dmgURL: dmgURL,
                    manifest: manifest,
                    current: currentVersion,
                    expectedIdentity: expectedIdentity
                )

                guard !Task.isCancelled, self.activeInstallID == installID else {
                    try? FileManager.default.removeItem(at: stagedUpdate.stagingDirectory)
                    return
                }

                self.state = .installing(manifest)
                try await installer.launchReplacementAndTerminate(
                    stagedUpdate: stagedUpdate,
                    terminateApp: terminateApp
                )
            } catch is CancellationError {
                if self.activeInstallID == installID, case .downloading = self.state {
                    self.state = .available(manifest)
                }
            } catch let urlError as URLError where urlError.code == .cancelled {
                if self.activeInstallID == installID, case .downloading = self.state {
                    self.state = .available(manifest)
                }
            } catch {
                Log.updates.error("Update installation failed: \(error.localizedDescription, privacy: .public)")
                if self.activeInstallID == installID {
                    self.state = .failed(
                        message: error.localizedDescription,
                        fallbackURL: manifest.releaseNotesURL
                    )
                }
            }
        }
        cleanup.setTask(task, forKey: Self.installTaskKey)
    }

    func performCheckNow() async {
        guard eligibility.hasBasicEligibility, !isChecking, !state.isBusy else { return }
        guard let currentVersion = eligibility.currentVersion else { return }

        activeCheckID &+= 1
        let checkID = activeCheckID
        isChecking = true
        defer {
            if activeCheckID == checkID {
                isChecking = false
            }
        }

        if enforceSigningIdentity {
            let identity = await eligibility.resolveAppIdentityIfNeeded(using: verifier)
            guard !Task.isCancelled, activeCheckID == checkID else { return }
            guard identity != nil else {
                Log.updates.debug("Disabling automatic updates for unsigned build")
                cleanup.cancelAndRemoveAll()
                return
            }
        }

        do {
            let manifest = try await fetcher.fetchManifest()
            guard !Task.isCancelled, activeCheckID == checkID else { return }

            let checkTime = now()
            lastCheckDate = checkTime
            lastFailedCheckDate = nil
            userDefaults.set(checkTime, forKey: Self.lastCheckDateKey)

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

            let candidateInfo = AppVersionInfo(version: manifest.version, build: manifest.build)
            if dismissedVersion == candidateInfo {
                return
            }

            if !state.isBusy {
                state = .available(manifest)
            }
        } catch is CancellationError {
            return
        } catch {
            if activeCheckID == checkID {
                lastFailedCheckDate = now()
            }
            Log.updates.debug("Background update check failed: \(error.localizedDescription, privacy: .public)")
        }
    }

    nonisolated static let defaultHomebrewCaskroomDirectories: [URL] =
        UpdateEligibility.defaultHomebrewCaskroomDirectories

    nonisolated static func isManagedByHomebrewCask(
        appBundleURL: URL = Bundle.main.bundleURL,
        caskroomDirectories: [URL] = UpdateEligibility.defaultHomebrewCaskroomDirectories,
        homeDirectoryURL: URL = FileManager.default.homeDirectoryForCurrentUser,
        fileManager: FileManager = .default
    ) -> Bool {
        UpdateEligibility.isManagedByHomebrewCask(
            appBundleURL: appBundleURL,
            caskroomDirectories: caskroomDirectories,
            homeDirectoryURL: homeDirectoryURL,
            fileManager: fileManager
        )
    }

    nonisolated static func isAutoUpdateEnabled(in bundle: Bundle = .main) -> Bool {
        UpdateEligibility.isAutoUpdateEnabled(in: bundle)
    }

    private func shouldRunCheck(for interval: TimeInterval) -> Bool {
        guard !isChecking, !state.isBusy, eligibility.hasBasicEligibility else { return false }

        if let lastFailedCheckDate {
            let sinceFailure = now().timeIntervalSince(lastFailedCheckDate)
            if sinceFailure >= 0 && sinceFailure < failureBackoffInterval {
                return false
            }
        }

        if let lastCheckDate {
            let elapsed = now().timeIntervalSince(lastCheckDate)
            if elapsed >= 0 && elapsed < interval {
                return false
            }
        }

        return true
    }

    private func checkIfIntervalElapsed(_ interval: TimeInterval) {
        guard shouldRunCheck(for: interval) else { return }
        triggerCheck()
    }

    private func triggerCheck() {
        guard !isChecking, !state.isBusy else { return }
        let task = Task { @MainActor [weak self] in
            guard let self else { return }
            await self.performCheckNow()
        }
        cleanup.setTask(task, forKey: Self.checkTaskKey)
    }

    private func runDailyCheckLoop() async {
        while !Task.isCancelled {
            guard eligibility.hasBasicEligibility else { return }

            let delaySeconds = nextDailyLoopDelay()
            do {
                try await sleep(.seconds(delaySeconds))
            } catch {
                return
            }

            guard !Task.isCancelled, eligibility.hasBasicEligibility else { return }

            if shouldRunCheck(for: dailyInterval) {
                await performCheckNow()
            }
        }
    }

    private func nextDailyLoopDelay() -> TimeInterval {
        let currentTime = now()
        if let lastFailedCheckDate {
            let sinceFailure = max(0, currentTime.timeIntervalSince(lastFailedCheckDate))
            if sinceFailure < failureBackoffInterval {
                return max(1, failureBackoffInterval - sinceFailure)
            }
            if lastCheckDate == nil || currentTime.timeIntervalSince(lastCheckDate!) >= dailyInterval {
                return max(1, failureBackoffInterval)
            }
        }

        if let lastCheckDate {
            let elapsed = max(0, currentTime.timeIntervalSince(lastCheckDate))
            if elapsed < dailyInterval {
                return max(1, dailyInterval - elapsed)
            }
        }

        return max(1, dailyInterval)
    }
}
