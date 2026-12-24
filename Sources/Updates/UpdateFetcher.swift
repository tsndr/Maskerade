import Foundation
import os

enum UpdateFetchError: LocalizedError, Equatable, Sendable {
    case unexpectedHTTPStatus(Int)
    case downloadTooLarge
    case untrustedRedirect
    case downloadMovedFailed(String)

    var errorDescription: String? {
        switch self {
        case let .unexpectedHTTPStatus(code):
            return "Update server returned HTTP \(code)."
        case .downloadTooLarge:
            return "The update file exceeded the maximum allowed download size."
        case .untrustedRedirect:
            return "Blocked an untrusted redirect while downloading the update."
        case let .downloadMovedFailed(detail):
            return "Could not save the downloaded update: \(detail)"
        }
    }
}

protocol UpdateFetching: Sendable {
    func fetchManifest() async throws -> UpdateManifest
    func downloadDMG(
        from url: URL,
        onProgress: @Sendable @escaping (Double?) -> Void
    ) async throws -> URL
}

private enum RedirectPolicy {
    static func handleRedirect(
        task: URLSessionTask,
        newRequest request: URLRequest,
        onBlocked: () -> Void,
        completionHandler: @escaping (URLRequest?) -> Void
    ) {
        guard let url = request.url, UpdateManifestValidator.isAllowedRedirectURL(url) else {
            onBlocked()
            task.cancel()
            completionHandler(nil)
            return
        }
        completionHandler(request)
    }
}

private final class SafeRedirectDelegate: NSObject, URLSessionTaskDelegate, Sendable {
    private let blockedRedirect = OSAllocatedUnfairLock(initialState: false)

    var didBlockRedirect: Bool {
        blockedRedirect.withLock { $0 }
    }

    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest,
        completionHandler: @escaping (URLRequest?) -> Void
    ) {
        RedirectPolicy.handleRedirect(
            task: task,
            newRequest: request,
            onBlocked: { blockedRedirect.withLock { $0 = true } },
            completionHandler: completionHandler
        )
    }
}

private final class DownloadSessionDelegate: NSObject, URLSessionDownloadDelegate, Sendable {
    private struct State: Sendable {
        var continuation: CheckedContinuation<URL, Error>?
        var pendingResult: Result<URL, Error>?
        var blockedRedirect = false
        var exceededLimit = false
        var invalidHTTPStatus: Int?
        var finished = false
    }

    private let maxBytes: Int64
    private let destinationDirectory: URL
    private let onProgress: @Sendable (Double?) -> Void
    private let lock = OSAllocatedUnfairLock(initialState: State())

    init(
        maxBytes: Int64,
        destinationDirectory: URL,
        onProgress: @Sendable @escaping (Double?) -> Void
    ) {
        self.maxBytes = maxBytes
        self.destinationDirectory = destinationDirectory
        self.onProgress = onProgress
    }

    /// Returns true if the continuation was stored and the task should resume, or false if already completed.
    @discardableResult
    func setContinuation(_ continuation: CheckedContinuation<URL, Error>) -> Bool {
        let pending = lock.withLock { state -> Result<URL, Error>? in
            if let pending = state.pendingResult {
                state.pendingResult = nil
                return pending
            }
            state.continuation = continuation
            return nil
        }
        if let pending {
            continuation.resume(with: pending)
            return false
        }
        return true
    }

    func resumeCancelled() {
        _ = resumeOnce(with: .failure(CancellationError()))
    }

    @discardableResult
    private func resumeOnce(with result: Result<URL, Error>) -> Bool {
        enum Outcome {
            case alreadyFinished
            case storedPending
            case resumeNow(CheckedContinuation<URL, Error>)
        }

        let outcome = lock.withLock { state -> Outcome in
            guard !state.finished else { return .alreadyFinished }
            state.finished = true
            if let continuation = state.continuation {
                state.continuation = nil
                return .resumeNow(continuation)
            }
            state.pendingResult = result
            return .storedPending
        }

        switch outcome {
        case .alreadyFinished:
            return false
        case .storedPending:
            return true
        case let .resumeNow(continuation):
            continuation.resume(with: result)
            return true
        }
    }

    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest,
        completionHandler: @escaping (URLRequest?) -> Void
    ) {
        RedirectPolicy.handleRedirect(
            task: task,
            newRequest: request,
            onBlocked: { lock.withLock { $0.blockedRedirect = true } },
            completionHandler: completionHandler
        )
    }

    func urlSession(
        _ session: URLSession,
        downloadTask: URLSessionDownloadTask,
        didWriteData bytesWritten: Int64,
        totalBytesWritten: Int64,
        totalBytesExpectedToWrite: Int64
    ) {
        if let response = downloadTask.response {
            let statusCode = (response as? HTTPURLResponse)?.statusCode ?? 0
            if statusCode != 200 {
                lock.withLock { $0.invalidHTTPStatus = statusCode }
                downloadTask.cancel()
                return
            }
        }

        if totalBytesWritten > maxBytes
            || (totalBytesExpectedToWrite > 0 && totalBytesExpectedToWrite > maxBytes)
        {
            lock.withLock { $0.exceededLimit = true }
            downloadTask.cancel()
            return
        }

        if totalBytesExpectedToWrite > 0 {
            let fraction = min(1.0, max(0.0, Double(totalBytesWritten) / Double(totalBytesExpectedToWrite)))
            onProgress(fraction)
        } else {
            onProgress(nil)
        }
    }

    func urlSession(
        _ session: URLSession,
        downloadTask: URLSessionDownloadTask,
        didFinishDownloadingTo location: URL
    ) {
        guard let httpResponse = downloadTask.response as? HTTPURLResponse else {
            _ = resumeOnce(with: .failure(UpdateFetchError.unexpectedHTTPStatus(0)))
            return
        }
        guard httpResponse.statusCode == 200 else {
            _ = resumeOnce(with: .failure(UpdateFetchError.unexpectedHTTPStatus(httpResponse.statusCode)))
            return
        }

        let fm = FileManager.default
        if let attrs = try? fm.attributesOfItem(atPath: location.path),
           let size = (attrs[.size] as? NSNumber)?.int64Value,
           size > maxBytes
        {
            _ = resumeOnce(with: .failure(UpdateFetchError.downloadTooLarge))
            return
        }

        do {
            try fm.createDirectory(
                at: destinationDirectory,
                withIntermediateDirectories: true,
                attributes: [.posixPermissions: 0o700]
            )
            try fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: destinationDirectory.path)
            let destURL = destinationDirectory.appendingPathComponent("\(UUID().uuidString).dmg")
            try fm.moveItem(at: location, to: destURL)
            onProgress(1.0)
            if !resumeOnce(with: .success(destURL)) {
                try? fm.removeItem(at: destURL)
            }
        } catch {
            _ = resumeOnce(with: .failure(UpdateFetchError.downloadMovedFailed(error.localizedDescription)))
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        let (blocked, exceeded, invalidStatus, alreadyFinished) = lock.withLock {
            ($0.blockedRedirect, $0.exceededLimit, $0.invalidHTTPStatus, $0.finished)
        }
        guard !alreadyFinished else { return }

        if blocked {
            _ = resumeOnce(with: .failure(UpdateFetchError.untrustedRedirect))
        } else if exceeded {
            _ = resumeOnce(with: .failure(UpdateFetchError.downloadTooLarge))
        } else if let status = invalidStatus {
            _ = resumeOnce(with: .failure(UpdateFetchError.unexpectedHTTPStatus(status)))
        } else if let error {
            _ = resumeOnce(with: .failure(error))
        } else {
            let status = (task.response as? HTTPURLResponse)?.statusCode ?? 0
            _ = resumeOnce(with: .failure(UpdateFetchError.unexpectedHTTPStatus(status)))
        }
    }
}

struct UpdateFetcher: UpdateFetching {
    private let manifestURL: URL
    private let downloadsDirectory: URL
    private let maxDownloadBytes: Int64
    private let sessionConfigurationFactory: @Sendable () -> URLSessionConfiguration

    init(
        manifestURL: URL = UpdateManifestValidator.manifestURL,
        downloadsDirectory: URL? = nil,
        maxDownloadBytes: Int64 = UpdateManifestValidator.maxDownloadBytes,
        sessionConfigurationFactory: @escaping @Sendable () -> URLSessionConfiguration = { .ephemeral }
    ) {
        self.manifestURL = manifestURL
        self.maxDownloadBytes = maxDownloadBytes
        self.sessionConfigurationFactory = sessionConfigurationFactory
        if let downloadsDirectory {
            self.downloadsDirectory = downloadsDirectory
        } else {
            self.downloadsDirectory = AppPaths.cachesDirectory()
                .appendingPathComponent("Updates", isDirectory: true)
                .appendingPathComponent("Downloads", isDirectory: true)
        }
    }

    private func makeSessionConfiguration(
        requestTimeout: TimeInterval,
        resourceTimeout: TimeInterval
    ) -> URLSessionConfiguration {
        let config = sessionConfigurationFactory()
        config.requestCachePolicy = .reloadIgnoringLocalAndRemoteCacheData
        config.timeoutIntervalForRequest = requestTimeout
        config.timeoutIntervalForResource = resourceTimeout
        config.waitsForConnectivity = false
        config.tlsMinimumSupportedProtocolVersion = .TLSv12
        return config
    }

    func fetchManifest() async throws -> UpdateManifest {
        guard UpdateManifestValidator.isAllowedRedirectURL(manifestURL) else {
            throw UpdateFetchError.untrustedRedirect
        }

        let config = makeSessionConfiguration(requestTimeout: 15, resourceTimeout: 30)
        let delegate = SafeRedirectDelegate()
        let session = URLSession(configuration: config, delegate: delegate, delegateQueue: nil)
        defer { session.finishTasksAndInvalidate() }

        var request = URLRequest(url: manifestURL)
        request.setValue("application/json", forHTTPHeaderField: "Accept")

        let asyncBytes: URLSession.AsyncBytes
        let response: URLResponse
        do {
            (asyncBytes, response) = try await session.bytes(for: request)
        } catch {
            if delegate.didBlockRedirect {
                throw UpdateFetchError.untrustedRedirect
            }
            throw error
        }

        guard let http = response as? HTTPURLResponse else {
            throw UpdateFetchError.unexpectedHTTPStatus(0)
        }
        guard http.statusCode == 200 else {
            throw UpdateFetchError.unexpectedHTTPStatus(http.statusCode)
        }
        if http.expectedContentLength > Int64(UpdateManifestValidator.maxManifestBytes) {
            throw UpdateManifestError.payloadTooLarge
        }

        var data = Data()
        data.reserveCapacity(min(max(0, Int(http.expectedContentLength)), UpdateManifestValidator.maxManifestBytes))
        for try await byte in asyncBytes {
            if data.count >= UpdateManifestValidator.maxManifestBytes {
                throw UpdateManifestError.payloadTooLarge
            }
            data.append(byte)
        }

        return try UpdateManifestValidator.decodeAndValidate(data)
    }

    func downloadDMG(
        from url: URL,
        onProgress: @Sendable @escaping (Double?) -> Void
    ) async throws -> URL {
        guard UpdateManifestValidator.isAllowedRedirectURL(url) else {
            throw UpdateFetchError.untrustedRedirect
        }

        let config = makeSessionConfiguration(requestTimeout: 30, resourceTimeout: 300)
        let delegate = DownloadSessionDelegate(
            maxBytes: maxDownloadBytes,
            destinationDirectory: downloadsDirectory,
            onProgress: onProgress
        )
        let session = URLSession(configuration: config, delegate: delegate, delegateQueue: nil)
        let task = session.downloadTask(with: url)

        defer { session.finishTasksAndInvalidate() }

        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                if delegate.setContinuation(continuation) {
                    task.resume()
                }
            }
        } onCancel: {
            task.cancel()
            delegate.resumeCancelled()
        }
    }
}
