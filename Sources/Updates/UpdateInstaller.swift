import Foundation

enum UpdateInstallability: Equatable, Sendable {
    case installable(appURL: URL)
    case requiresManualInstall(reason: String)
}

struct StagedUpdate: Equatable, Sendable {
    let stagingDirectory: URL
    let stagedAppURL: URL
    let targetAppURL: URL
}

enum UpdateInstallerError: LocalizedError, Equatable, Sendable {
    case notInstallable(String)
    case stagingFailed(String)
    case mountFailed(String)
    case copyFailed(String)
    case relaunchFailed(String)

    var errorDescription: String? {
        switch self {
        case let .notInstallable(reason):
            return reason
        case let .stagingFailed(detail):
            return "Could not prepare update staging directory: \(detail)"
        case let .mountFailed(detail):
            return "Could not open the downloaded disk image: \(detail)"
        case let .copyFailed(detail):
            return "Could not extract the updated application: \(detail)"
        case let .relaunchFailed(detail):
            return "Could not start the update installer: \(detail)"
        }
    }
}

protocol UpdateInstalling: Sendable {
    func checkInstallability() -> UpdateInstallability
    func pruneStaleStagingDirectories() async
    func stageAndVerifyUpdate(
        dmgURL: URL,
        manifest: UpdateManifest,
        current: AppVersionInfo,
        expectedIdentity: UpdateIdentity
    ) async throws -> StagedUpdate
    func launchReplacementAndTerminate(
        stagedUpdate: StagedUpdate,
        terminateApp: @MainActor @escaping () -> Void
    ) async throws
}

struct UpdateInstaller: UpdateInstalling {
    typealias SubprocessRunner = @Sendable (
        _ executablePath: String,
        _ arguments: [String],
        _ timeout: TimeInterval
    ) async throws -> ProcessOutput

    static let defaultMinimumFreeDiskBytes: Int64 = 250 * 1024 * 1024

    private static let appBundleName = "Maskerade.app"
    private static let updatesFolderName = "Updates"
    private static let stagingFolderName = "Staging"

    // Constant shell script invoked with positional arguments only (no string interpolation).
    static let replacementScript = """
    PATH=/usr/bin:/bin:/usr/sbin:/sbin
    export PATH

    pid="$1"
    target="$2"
    staged="$3"
    backup="$4"
    staging_dir="$5"
    relaunch_mode="${6:-open}"

    cleanup_staging() {
      rm -rf -- "$staging_dir" 2>/dev/null || true
    }

    i=0
    while kill -0 "$pid" 2>/dev/null; do
      i=$((i + 1))
      if [ "$i" -ge 300 ]; then
        cleanup_staging
        exit 1
      fi
      sleep 0.1
    done

    if [ ! -d "$staged" ] || [ -L "$staged" ] || [ -L "$target" ]; then
      cleanup_staging
      exit 1
    fi

    if [ -e "$target" ]; then
      if ! mv -- "$target" "$backup"; then
        cleanup_staging
        exit 1
      fi
    fi

    if ! mv -- "$staged" "$target"; then
      rm -rf -- "$target" 2>/dev/null || true
      if [ -e "$backup" ] && [ ! -e "$target" ]; then
        if mv -- "$backup" "$target"; then
          cleanup_staging
        fi
      fi
      exit 1
    fi

    if [ "$relaunch_mode" != "skip-open" ]; then
      /usr/bin/open -n "$target" || true
    fi
    cleanup_staging
    """

    private let appBundleURL: URL
    private let cachesRootURL: URL
    private let verifier: any UpdateVerifying
    private let minimumFreeDiskBytes: Int64
    private let subprocessRunner: SubprocessRunner
    private let sleep: @Sendable (Duration) async throws -> Void

    init(
        appBundleURL: URL = Bundle.main.bundleURL,
        cachesRootURL: URL? = nil,
        verifier: any UpdateVerifying = UpdateVerifier(),
        minimumFreeDiskBytes: Int64 = UpdateInstaller.defaultMinimumFreeDiskBytes,
        subprocessRunner: @escaping SubprocessRunner = { executablePath, arguments, timeout in
            try await ProcessRunner.run(
                executablePath: executablePath,
                arguments: arguments,
                captureStdout: false,
                captureStderr: true,
                timeout: timeout
            )
        },
        sleep: @escaping @Sendable (Duration) async throws -> Void = { try await Task.sleep(for: $0) }
    ) {
        self.appBundleURL = appBundleURL
        self.cachesRootURL = cachesRootURL ?? AppPaths.cachesDirectory()
        self.verifier = verifier
        self.minimumFreeDiskBytes = minimumFreeDiskBytes
        self.subprocessRunner = subprocessRunner
        self.sleep = sleep
    }

    var stagingRootURL: URL {
        cachesRootURL
            .appendingPathComponent(Self.updatesFolderName, isDirectory: true)
            .appendingPathComponent(Self.stagingFolderName, isDirectory: true)
    }

    func checkInstallability() -> UpdateInstallability {
        if AppPaths.isTranslocatedOrDiskImage(bundleURL: appBundleURL) {
            return .requiresManualInstall(
                reason: "Move Maskerade to Applications to install updates automatically."
            )
        }

        let standardizedURL = appBundleURL.standardizedFileURL
        if let linkValues = try? standardizedURL.resourceValues(forKeys: [.isSymbolicLinkKey]),
           linkValues.isSymbolicLink == true
        {
            return .requiresManualInstall(
                reason: "Maskerade cannot automatically replace a symbolic link. Install the update manually."
            )
        }

        let resolvedURL = FileSystem.canonicalFileURL(standardizedURL)

        if let values = try? resolvedURL.resourceValues(forKeys: [.volumeIsReadOnlyKey]),
           values.volumeIsReadOnly == true
        {
            return .requiresManualInstall(
                reason: "Maskerade is running from a read-only volume. Install the update manually."
            )
        }

        let parentDir = resolvedURL.deletingLastPathComponent()
        let fm = FileManager.default
        guard fm.isWritableFile(atPath: parentDir.path), fm.isWritableFile(atPath: resolvedURL.path) else {
            return .requiresManualInstall(
                reason: "Maskerade does not have permission to replace \(resolvedURL.lastPathComponent). Install the update manually."
            )
        }

        if let capacityValues = try? parentDir.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey]),
           let availableBytes = capacityValues.volumeAvailableCapacityForImportantUsage,
           availableBytes < minimumFreeDiskBytes
        {
            return .requiresManualInstall(
                reason: "Not enough free disk space to install the update automatically."
            )
        }

        return .installable(appURL: resolvedURL)
    }

    func pruneStaleStagingDirectories() async {
        let fm = FileManager.default
        guard fm.fileExists(atPath: stagingRootURL.path) else { return }

        let entries: [URL]
        do {
            entries = try fm.contentsOfDirectory(
                at: stagingRootURL,
                includingPropertiesForKeys: nil,
                options: []
            )
        } catch {
            Log.updates.error("Could not list stale staging directories: \(error.localizedDescription, privacy: .public)")
            return
        }

        for entry in entries {
            let mountDir = entry.appendingPathComponent("mnt", isDirectory: true)
            if fm.fileExists(atPath: mountDir.path) {
                do {
                    _ = try await subprocessRunner(
                        "/usr/bin/hdiutil",
                        ["detach", mountDir.path, "-force", "-quiet"],
                        15
                    )
                } catch {
                    Log.updates.debug("Force-detach of stale mountpoint failed: \(error.localizedDescription, privacy: .public)")
                }
            }
            do {
                try fm.removeItem(at: entry)
            } catch {
                Log.updates.error("Could not remove stale staging directory: \(error.localizedDescription, privacy: .public)")
            }
        }

        do {
            try fm.removeItem(at: stagingRootURL)
        } catch {
            Log.updates.debug("Could not remove staging root directory: \(error.localizedDescription, privacy: .public)")
        }
    }

    func stageAndVerifyUpdate(
        dmgURL: URL,
        manifest: UpdateManifest,
        current: AppVersionInfo,
        expectedIdentity: UpdateIdentity
    ) async throws -> StagedUpdate {
        let targetAppURL: URL
        switch checkInstallability() {
        case let .installable(url):
            targetAppURL = url
        case let .requiresManualInstall(reason):
            throw UpdateInstallerError.notInstallable(reason)
        }

        try verifier.verifySHA256(fileURL: dmgURL, expectedHex: manifest.sha256)
        try verifier.verifyDMGSignature(at: dmgURL, expectedIdentity: expectedIdentity)

        let fm = FileManager.default
        let mountStagingDir = stagingRootURL.appendingPathComponent(UUID().uuidString, isDirectory: true)
        let mountDir = mountStagingDir.appendingPathComponent("mnt", isDirectory: true)

        let appStagingDir: URL
        do {
            try createPrivateDirectory(at: stagingRootURL, fileManager: fm)
            try createPrivateDirectory(at: mountStagingDir, fileManager: fm)
            try createPrivateDirectory(at: mountDir, fileManager: fm)
            appStagingDir = try makeSameVolumeStagingDirectory(for: targetAppURL, fileManager: fm)
        } catch {
            try? fm.removeItem(at: mountStagingDir)
            throw UpdateInstallerError.stagingFailed(error.localizedDescription)
        }

        let stagedAppURL = appStagingDir.appendingPathComponent(Self.appBundleName, isDirectory: true)

        var succeeded = false
        defer {
            if !succeeded {
                try? fm.removeItem(at: appStagingDir)
                try? fm.removeItem(at: mountStagingDir)
            }
        }

        try await mountDMG(at: dmgURL, mountPoint: mountDir)
        var isMounted = true

        do {
            let mountedAppURL = mountDir.appendingPathComponent(Self.appBundleName, isDirectory: true)
            try verifier.verifyAppBundle(
                at: mountedAppURL,
                expectedVersion: manifest.version,
                expectedBuild: manifest.build,
                current: current,
                expectedIdentity: expectedIdentity
            )

            try await copyBundleWithDitto(from: mountedAppURL, to: stagedAppURL)

            await detachDMG(mountPoint: mountDir)
            isMounted = false
            try? fm.removeItem(at: mountStagingDir)
        } catch {
            if isMounted {
                await detachDMG(mountPoint: mountDir)
            }
            try? fm.removeItem(at: mountStagingDir)
            throw error
        }

        // Re-verify the copied bundle on disk before allowing replacement.
        try verifier.verifyAppBundle(
            at: stagedAppURL,
            expectedVersion: manifest.version,
            expectedBuild: manifest.build,
            current: current,
            expectedIdentity: expectedIdentity
        )

        succeeded = true
        return StagedUpdate(
            stagingDirectory: appStagingDir,
            stagedAppURL: stagedAppURL,
            targetAppURL: targetAppURL
        )
    }

    func launchReplacementAndTerminate(
        stagedUpdate: StagedUpdate,
        terminateApp: @MainActor @escaping () -> Void
    ) async throws {
        let backupAppURL = stagedUpdate.stagingDirectory
            .appendingPathComponent("Maskerade.backup.app", isDirectory: true)
        let pidString = String(ProcessInfo.processInfo.processIdentifier)

        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/sh")
        process.arguments = [
            "-c",
            Self.replacementScript,
            "_",
            pidString,
            stagedUpdate.targetAppURL.path,
            stagedUpdate.stagedAppURL.path,
            backupAppURL.path,
            stagedUpdate.stagingDirectory.path,
        ]
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice

        do {
            try process.run()
        } catch {
            try? FileManager.default.removeItem(at: stagedUpdate.stagingDirectory)
            throw UpdateInstallerError.relaunchFailed(error.localizedDescription)
        }

        await terminateApp()
    }

    private func createPrivateDirectory(at url: URL, fileManager: FileManager) throws {
        try fileManager.createDirectory(
            at: url,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )
        try fileManager.setAttributes([.posixPermissions: 0o700], ofItemAtPath: url.path)
    }

    private func makeSameVolumeStagingDirectory(for targetAppURL: URL, fileManager: FileManager) throws -> URL {
        if let replacementDir = try? fileManager.url(
            for: .itemReplacementDirectory,
            in: .userDomainMask,
            appropriateFor: targetAppURL,
            create: true
        ) {
            try? fileManager.setAttributes([.posixPermissions: 0o700], ofItemAtPath: replacementDir.path)
            return replacementDir
        }

        let fallbackDir = stagingRootURL.appendingPathComponent("stage-\(UUID().uuidString)", isDirectory: true)
        try createPrivateDirectory(at: fallbackDir, fileManager: fileManager)
        return fallbackDir
    }

    private func mountDMG(at dmgURL: URL, mountPoint: URL) async throws {
        let result: ProcessOutput
        do {
            result = try await subprocessRunner(
                "/usr/bin/hdiutil",
                [
                    "attach",
                    "-nobrowse",
                    "-noautoopen",
                    "-readonly",
                    "-mountpoint",
                    mountPoint.path,
                    dmgURL.path,
                ],
                60
            )
        } catch {
            throw UpdateInstallerError.mountFailed(error.localizedDescription)
        }

        guard result.terminationStatus == 0 else {
            let errText = result.stderrString
            throw UpdateInstallerError.mountFailed(
                errText.isEmpty ? "exit \(result.terminationStatus)" : errText
            )
        }
    }

    private func detachDMG(mountPoint: URL) async {
        let runner = subprocessRunner
        let sleep = self.sleep
        let path = mountPoint.path

        // Detach in an uncancelled task so task cancellation never leaves a mounted DMG behind.
        await Task.detached(priority: .utility) {
            for _ in 0..<5 {
                if let result = try? await runner(
                    "/usr/bin/hdiutil",
                    ["detach", path, "-quiet"],
                    15
                ), result.terminationStatus == 0 {
                    return
                }
                try? await sleep(.milliseconds(250))
            }
            do {
                let result = try await runner(
                    "/usr/bin/hdiutil",
                    ["detach", path, "-force", "-quiet"],
                    15
                )
                if result.terminationStatus != 0 {
                    Log.updates.error("Force-detach failed with exit \(result.terminationStatus, privacy: .public)")
                }
            } catch {
                Log.updates.error("Force-detach failed: \(error.localizedDescription, privacy: .public)")
            }
        }.value
    }

    private func copyBundleWithDitto(from source: URL, to destination: URL) async throws {
        let result: ProcessOutput
        do {
            result = try await subprocessRunner(
                "/usr/bin/ditto",
                [source.path, destination.path],
                120
            )
        } catch {
            throw UpdateInstallerError.copyFailed(error.localizedDescription)
        }

        guard result.terminationStatus == 0 else {
            let errText = result.stderrString
            throw UpdateInstallerError.copyFailed(
                errText.isEmpty ? "exit \(result.terminationStatus)" : errText
            )
        }
    }
}
