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

enum UpdateInstallerError: LocalizedError, Sendable {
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
    func pruneStaleStagingDirectories()
    func stageAndVerifyUpdate(
        dmgURL: URL,
        manifest: UpdateManifest,
        current: AppVersionInfo,
        expectedIdentity: UpdateIdentity
    ) throws -> StagedUpdate
    func launchReplacementAndTerminate(
        stagedUpdate: StagedUpdate,
        terminateApp: @MainActor @escaping () -> Void
    ) async throws
}

struct UpdateInstaller: UpdateInstalling {
    private static let appBundleName = "Maskerade.app"
    private static let updatesFolderName = "Updates"

    // Constant shell script invoked with positional arguments only (no string interpolation).
    private static let replacementScript = """
    pid="$1"
    target="$2"
    staged="$3"
    backup="$4"
    staging_dir="$5"

    i=0
    while kill -0 "$pid" 2>/dev/null; do
      i=$((i + 1))
      if [ "$i" -ge 300 ]; then
        exit 1
      fi
      sleep 0.1
    done

    [ -d "$staged" ] || exit 1

    if [ -e "$target" ]; then
      mv "$target" "$backup" || exit 1
    fi

    if ! mv "$staged" "$target"; then
      rm -rf "$target" 2>/dev/null || true
      if [ -e "$backup" ] && [ ! -e "$target" ]; then
        mv "$backup" "$target" || true
      fi
      exit 1
    fi

    xattr -dr com.apple.quarantine "$target" 2>/dev/null || true
    open "$target" || true
    rm -rf "$staging_dir" 2>/dev/null || true
    """

    private let appBundleURL: URL
    private let cachesRootURL: URL
    private let verifier: any UpdateVerifying

    init(
        appBundleURL: URL = Bundle.main.bundleURL,
        cachesRootURL: URL? = nil,
        verifier: any UpdateVerifying = UpdateVerifier()
    ) {
        self.appBundleURL = appBundleURL
        if let cachesRootURL {
            self.cachesRootURL = cachesRootURL
        } else {
            let base = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first
                ?? FileManager.default.temporaryDirectory
            let bundleID = Bundle.main.bundleIdentifier ?? "dev.tsndr.maskerade"
            self.cachesRootURL = base.appendingPathComponent(bundleID, isDirectory: true)
        }
        self.verifier = verifier
    }

    private var updatesRootURL: URL {
        cachesRootURL.appendingPathComponent(Self.updatesFolderName, isDirectory: true)
    }

    func checkInstallability() -> UpdateInstallability {
        let resolvedURL = appBundleURL.standardizedFileURL
        let path = resolvedURL.path

        if path.contains("/AppTranslocation/") || path.hasPrefix("/Volumes/") {
            return .requiresManualInstall(
                reason: "Move Maskerade to Applications to install updates automatically."
            )
        }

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

        return .installable(appURL: resolvedURL)
    }

    func pruneStaleStagingDirectories() {
        let fm = FileManager.default
        guard fm.fileExists(atPath: updatesRootURL.path) else { return }
        try? fm.removeItem(at: updatesRootURL)
    }

    func stageAndVerifyUpdate(
        dmgURL: URL,
        manifest: UpdateManifest,
        current: AppVersionInfo,
        expectedIdentity: UpdateIdentity
    ) throws -> StagedUpdate {
        let targetAppURL: URL
        switch checkInstallability() {
        case let .installable(url):
            targetAppURL = url
        case let .requiresManualInstall(reason):
            throw UpdateInstallerError.notInstallable(reason)
        }

        try verifier.verifySHA256(fileURL: dmgURL, expectedHex: manifest.sha256)

        let fm = FileManager.default
        let stagingDir = updatesRootURL.appendingPathComponent(UUID().uuidString, isDirectory: true)
        let mountDir = stagingDir.appendingPathComponent("mnt", isDirectory: true)
        let stagedAppURL = stagingDir.appendingPathComponent(Self.appBundleName, isDirectory: true)

        do {
            try fm.createDirectory(
                at: updatesRootURL,
                withIntermediateDirectories: true,
                attributes: [.posixPermissions: 0o700]
            )
            try fm.createDirectory(
                at: mountDir,
                withIntermediateDirectories: true,
                attributes: [.posixPermissions: 0o700]
            )
        } catch {
            throw UpdateInstallerError.stagingFailed(error.localizedDescription)
        }

        var succeeded = false
        defer {
            if !succeeded {
                try? fm.removeItem(at: stagingDir)
            }
        }

        try mountDMG(at: dmgURL, mountPoint: mountDir)
        var isMounted = true
        defer {
            if isMounted {
                detachDMG(mountPoint: mountDir)
            }
        }

        let mountedAppURL = mountDir.appendingPathComponent(Self.appBundleName, isDirectory: true)
        try verifier.verifyAppBundle(
            at: mountedAppURL,
            expectedVersion: manifest.version,
            expectedBuild: manifest.build,
            current: current,
            expectedIdentity: expectedIdentity
        )

        try copyBundleWithDitto(from: mountedAppURL, to: stagedAppURL)

        detachDMG(mountPoint: mountDir)
        isMounted = false
        try? fm.removeItem(at: mountDir)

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
            stagingDirectory: stagingDir,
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

    private func mountDMG(at dmgURL: URL, mountPoint: URL) throws {
        let result = try runSubprocess(
            executable: "/usr/bin/hdiutil",
            arguments: [
                "attach",
                "-nobrowse",
                "-noautoopen",
                "-readonly",
                "-mountpoint",
                mountPoint.path,
                dmgURL.path,
            ]
        )
        guard result.exitCode == 0 else {
            throw UpdateInstallerError.mountFailed(
                result.stderr.isEmpty ? "exit \(result.exitCode)" : result.stderr
            )
        }
    }

    private func detachDMG(mountPoint: URL) {
        for _ in 0..<5 {
            if let result = try? runSubprocess(
                executable: "/usr/bin/hdiutil",
                arguments: ["detach", mountPoint.path, "-quiet"]
            ), result.exitCode == 0 {
                return
            }
            Thread.sleep(forTimeInterval: 0.25)
        }
        _ = try? runSubprocess(
            executable: "/usr/bin/hdiutil",
            arguments: ["detach", mountPoint.path, "-force", "-quiet"]
        )
    }

    private func copyBundleWithDitto(from source: URL, to destination: URL) throws {
        let result = try runSubprocess(
            executable: "/usr/bin/ditto",
            arguments: [source.path, destination.path]
        )
        guard result.exitCode == 0 else {
            throw UpdateInstallerError.copyFailed(
                result.stderr.isEmpty ? "exit \(result.exitCode)" : result.stderr
            )
        }
    }

    private func runSubprocess(
        executable: String,
        arguments: [String]
    ) throws -> (exitCode: Int32, stderr: String) {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments

        let errPipe = Pipe()
        process.standardOutput = FileHandle.nullDevice
        process.standardError = errPipe

        try process.run()
        process.waitUntilExit()

        let errData = errPipe.fileHandleForReading.readDataToEndOfFile()
        let errText = String(data: errData, encoding: .utf8)?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return (process.terminationStatus, errText)
    }
}
