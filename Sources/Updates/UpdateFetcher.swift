import Foundation
import os

enum UpdateFetchError: LocalizedError, Sendable {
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
        guard let url = request.url, UpdateManifestValidator.isAllowedRedirectURL(url) else {
            blockedRedirect.withLock { $0 = true }
            task.cancel()
            completionHandler(nil)
            return
        }
        completionHandler(request)
    }
}

private final class DownloadSessionDelegate: NSObject, URLSessionDownloadDelegate, @unchecked Sendable {
    private struct State {
        var continuation: CheckedContinuation<URL, Error>?
        var blockedRedirect = false
        var exceededLimit = false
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

    func setContinuation(_ continuation: CheckedContinuation<URL, Error>) {
        lock.withLock { $0.continuation = continuation }
    }

    private func resumeOnce(with result: Result<URL, Error>) {
        let cont = lock.withLock { state -> CheckedContinuation<URL, Error>? in
            guard !state.finished else { return nil }
            state.finished = true
            let c = state.continuation
            state.continuation = nil
            return c
        }
        cont?.resume(with: result)
    }

    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest,
        completionHandler: @escaping (URLRequest?) -> Void
    ) {
        guard let url = request.url, UpdateManifestValidator.isAllowedRedirectURL(url) else {
            lock.withLock { $0.blockedRedirect = true }
            task.cancel()
            completionHandler(nil)
            return
        }
        completionHandler(request)
    }

    func urlSession(
        _ session: URLSession,
        downloadTask: URLSessionDownloadTask,
        didWriteData bytesWritten: Int64,
        totalBytesWritten: Int64,
        totalBytesExpectedToWrite: Int64
    ) {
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
            resumeOnce(with: .failure(UpdateFetchError.unexpectedHTTPStatus(0)))
            return
        }
        guard httpResponse.statusCode == 200 else {
            resumeOnce(with: .failure(UpdateFetchError.unexpectedHTTPStatus(httpResponse.statusCode)))
            return
        }

        let fm = FileManager.default
        if let attrs = try? fm.attributesOfItem(atPath: location.path),
           let size = (attrs[.size] as? NSNumber)?.int64Value,
           size > maxBytes
        {
            resumeOnce(with: .failure(UpdateFetchError.downloadTooLarge))
            return
        }

        do {
            try fm.createDirectory(
                at: destinationDirectory,
                withIntermediateDirectories: true,
                attributes: [.posixPermissions: 0o700]
            )
            let destURL = destinationDirectory.appendingPathComponent("\(UUID().uuidString).dmg")
            try fm.moveItem(at: location, to: destURL)
            onProgress(1.0)
            resumeOnce(with: .success(destURL))
        } catch {
            resumeOnce(with: .failure(UpdateFetchError.downloadMovedFailed(error.localizedDescription)))
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        guard let error else { return }

        let (blocked, exceeded) = lock.withLock { ($0.blockedRedirect, $0.exceededLimit) }
        if blocked {
            resumeOnce(with: .failure(UpdateFetchError.untrustedRedirect))
        } else if exceeded {
            resumeOnce(with: .failure(UpdateFetchError.downloadTooLarge))
        } else {
            resumeOnce(with: .failure(error))
        }
    }
}

struct UpdateFetcher: UpdateFetching {
    private let manifestURL: URL
    private let downloadsDirectory: URL

    init(
        manifestURL: URL = UpdateManifestValidator.manifestURL,
        downloadsDirectory: URL? = nil
    ) {
        self.manifestURL = manifestURL
        if let downloadsDirectory {
            self.downloadsDirectory = downloadsDirectory
        } else {
            let base = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first
                ?? FileManager.default.temporaryDirectory
            let bundleID = Bundle.main.bundleIdentifier ?? "dev.tsndr.maskerade"
            self.downloadsDirectory = base
                .appendingPathComponent(bundleID, isDirectory: true)
                .appendingPathComponent("Updates", isDirectory: true)
                .appendingPathComponent("Downloads", isDirectory: true)
        }
    }

    func fetchManifest() async throws -> UpdateManifest {
        let config = URLSessionConfiguration.ephemeral
        config.requestCachePolicy = .reloadIgnoringLocalAndRemoteCacheData
        config.timeoutIntervalForRequest = 15
        config.timeoutIntervalForResource = 30
        config.waitsForConnectivity = false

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
        let config = URLSessionConfiguration.ephemeral
        config.requestCachePolicy = .reloadIgnoringLocalAndRemoteCacheData
        config.timeoutIntervalForRequest = 30
        config.timeoutIntervalForResource = 300
        config.waitsForConnectivity = false

        let delegate = DownloadSessionDelegate(
            maxBytes: UpdateManifestValidator.maxDownloadBytes,
            destinationDirectory: downloadsDirectory,
            onProgress: onProgress
        )
        let session = URLSession(configuration: config, delegate: delegate, delegateQueue: nil)
        let task = session.downloadTask(with: url)

        defer { session.finishTasksAndInvalidate() }

        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                delegate.setContinuation(continuation)
                task.resume()
            }
        } onCancel: {
            task.cancel()
        }
    }
}
