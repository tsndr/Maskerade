import Foundation
import os
import XCTest
@testable import Maskerade

private final class MockUpdateURLProtocol: URLProtocol, @unchecked Sendable {
    enum Action: Sendable {
        case response(statusCode: Int, headers: [String: String], chunks: [Data])
        case redirect(to: URL, statusCode: Int = 302)
        case hangUntilCancelled
    }

    private struct Storage {
        var handler: (@Sendable (URLRequest) -> Action)?
        var requestedURLs: [URL] = []
        var chunksSentAfterStart = 0
    }

    private static let lock = OSAllocatedUnfairLock(uncheckedState: Storage())
    private let stopped = OSAllocatedUnfairLock(initialState: false)

    static func reset(handler: (@Sendable (URLRequest) -> Action)? = nil) {
        lock.withLockUnchecked {
            $0.handler = handler
            $0.requestedURLs = []
            $0.chunksSentAfterStart = 0
        }
    }

    static var requestedURLs: [URL] {
        lock.withLockUnchecked { $0.requestedURLs }
    }

    static var chunksSent: Int {
        lock.withLockUnchecked { $0.chunksSentAfterStart }
    }

    override class func canInit(with request: URLRequest) -> Bool {
        true
    }

    override class func canonicalRequest(for request: URLRequest) -> URLRequest {
        request
    }

    override func startLoading() {
        let url = request.url ?? URL(string: "https://invalid.local")!
        let handler = Self.lock.withLockUnchecked { storage -> (@Sendable (URLRequest) -> Action)? in
            storage.requestedURLs.append(url)
            return storage.handler
        }

        guard let handler else {
            client?.urlProtocol(self, didFailWithError: URLError(.unknown))
            return
        }

        switch handler(request) {
        case let .redirect(targetURL, statusCode):
            let response = HTTPURLResponse(
                url: url,
                statusCode: statusCode,
                httpVersion: "HTTP/1.1",
                headerFields: ["Location": targetURL.absoluteString]
            )!
            var newRequest = request
            newRequest.url = targetURL
            client?.urlProtocol(self, wasRedirectedTo: newRequest, redirectResponse: response)

        case let .response(statusCode, headers, chunks):
            let response = HTTPURLResponse(
                url: url,
                statusCode: statusCode,
                httpVersion: "HTTP/1.1",
                headerFields: headers
            )!
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            for chunk in chunks {
                if stopped.withLock({ $0 }) {
                    return
                }
                Self.lock.withLockUnchecked { $0.chunksSentAfterStart += 1 }
                client?.urlProtocol(self, didLoad: chunk)
            }
            if !stopped.withLock({ $0 }) {
                client?.urlProtocolDidFinishLoading(self)
            }

        case .hangUntilCancelled:
            break
        }
    }

    override func stopLoading() {
        stopped.withLock { $0 = true }
    }
}

final class UpdateFetcherTests: XCTestCase {
    private var tempDir: URL!
    private let validSHA = String(repeating: "a", count: 64)
    private let validDMGURL = URL(string: "https://github.com/tsndr/Maskerade/releases/download/v1.2.0/Maskerade-1.2.0.dmg")!

    override func setUpWithError() throws {
        tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("maskerade-update-fetcher-tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        MockUpdateURLProtocol.reset()
    }

    override func tearDownWithError() throws {
        MockUpdateURLProtocol.reset()
        if let tempDir {
            try? FileManager.default.removeItem(at: tempDir)
        }
    }

    private func makeFetcher(
        manifestURL: URL = UpdateManifestValidator.manifestURL,
        downloadsDirectory: URL? = nil,
        maxDownloadBytes: Int64 = UpdateManifestValidator.maxDownloadBytes
    ) -> UpdateFetcher {
        UpdateFetcher(
            manifestURL: manifestURL,
            downloadsDirectory: downloadsDirectory ?? tempDir.appendingPathComponent("Downloads", isDirectory: true),
            maxDownloadBytes: maxDownloadBytes,
            sessionConfigurationFactory: {
                let config = URLSessionConfiguration.ephemeral
                config.protocolClasses = [MockUpdateURLProtocol.self]
                return config
            }
        )
    }

    private func validManifestData(version: String = "1.2.0", build: Int = 42) -> Data {
        let json = """
        {
          "version": "\(version)",
          "build": \(build),
          "minimumSystemVersion": "26.0",
          "dmgURL": "https://github.com/tsndr/Maskerade/releases/download/v\(version)/Maskerade-\(version).dmg",
          "sha256": "\(validSHA)",
          "releaseNotesURL": "https://github.com/tsndr/Maskerade/releases/tag/v\(version)",
          "publishedAt": "2026-12-23T12:00:00Z"
        }
        """
        return Data(json.utf8)
    }

    func testFetchManifestSucceedsAndFollowsAllowedRedirect() async throws {
        let payload = validManifestData()
        let assetURL = URL(string: "https://objects.githubusercontent.com/github-production-release-asset/update.json")!

        MockUpdateURLProtocol.reset { request in
            if request.url == UpdateManifestValidator.manifestURL {
                return .redirect(to: assetURL)
            }
            return .response(
                statusCode: 200,
                headers: ["Content-Length": String(payload.count)],
                chunks: [payload]
            )
        }

        let manifest = try await makeFetcher().fetchManifest()
        XCTAssertEqual(manifest.version, SemanticVersion(major: 1, minor: 2, patch: 0))
        XCTAssertEqual(manifest.build, 42)
    }

    func testFetchManifestBlocksUntrustedRedirect() async {
        let evilURL = URL(string: "https://raw.githubusercontent.com/tsndr/Maskerade/main/update.json")!
        MockUpdateURLProtocol.reset { _ in
            .redirect(to: evilURL)
        }

        do {
            _ = try await makeFetcher().fetchManifest()
            XCTFail("Expected untrustedRedirect")
        } catch {
            XCTAssertEqual(error as? UpdateFetchError, .untrustedRedirect)
        }
    }

    func testFetchManifestRejectsUntrustedInitialURL() async {
        let fetcher = makeFetcher(manifestURL: URL(string: "https://evil.example.com/update.json")!)
        do {
            _ = try await fetcher.fetchManifest()
            XCTFail("Expected untrustedRedirect")
        } catch {
            XCTAssertEqual(error as? UpdateFetchError, .untrustedRedirect)
        }
        XCTAssertTrue(MockUpdateURLProtocol.requestedURLs.isEmpty)
    }

    func testFetchManifestRejectsNon200Status() async {
        MockUpdateURLProtocol.reset { _ in
            .response(statusCode: 503, headers: [:], chunks: [Data("unavailable".utf8)])
        }

        do {
            _ = try await makeFetcher().fetchManifest()
            XCTFail("Expected unexpectedHTTPStatus")
        } catch {
            XCTAssertEqual(error as? UpdateFetchError, .unexpectedHTTPStatus(503))
        }
    }

    func testFetchManifestRejectsExpectedAndStreamingOversizedPayload() async {
        MockUpdateURLProtocol.reset { _ in
            .response(
                statusCode: 200,
                headers: ["Content-Length": String(UpdateManifestValidator.maxManifestBytes + 1)],
                chunks: [Data("{}".utf8)]
            )
        }

        do {
            _ = try await makeFetcher().fetchManifest()
            XCTFail("Expected payloadTooLarge for Content-Length")
        } catch {
            XCTAssertEqual(error as? UpdateManifestError, .payloadTooLarge)
        }

        let oversizedChunk = Data(repeating: 0x20, count: UpdateManifestValidator.maxManifestBytes + 10)
        MockUpdateURLProtocol.reset { _ in
            .response(statusCode: 200, headers: [:], chunks: [oversizedChunk])
        }

        do {
            _ = try await makeFetcher().fetchManifest()
            XCTFail("Expected payloadTooLarge for streaming body")
        } catch {
            XCTAssertEqual(error as? UpdateManifestError, .payloadTooLarge)
        }
    }

    func testDownloadDMGSucceedsReportsProgressAndSets0700Permissions() async throws {
        let part1 = Data(repeating: 0x41, count: 512)
        let part2 = Data(repeating: 0x42, count: 512)
        let total = part1.count + part2.count

        MockUpdateURLProtocol.reset { _ in
            .response(
                statusCode: 200,
                headers: ["Content-Length": String(total)],
                chunks: [part1, part2]
            )
        }

        let downloadsDir = tempDir.appendingPathComponent("Updates/Downloads", isDirectory: true)
        let progressSamples = OSAllocatedUnfairLock(initialState: [Double?]())

        let fileURL = try await makeFetcher(downloadsDirectory: downloadsDir).downloadDMG(from: validDMGURL) { fraction in
            progressSamples.withLock { $0.append(fraction) }
        }
        defer { try? FileManager.default.removeItem(at: fileURL) }

        let downloaded = try Data(contentsOf: fileURL)
        XCTAssertEqual(downloaded, part1 + part2)

        let attrs = try FileManager.default.attributesOfItem(atPath: downloadsDir.path)
        let perms = (attrs[.posixPermissions] as? NSNumber)?.intValue
        XCTAssertEqual(perms, 0o700)

        let samples = progressSamples.withLock { $0 }
        XCTAssertTrue(samples.contains(where: { $0 == 1.0 }))
    }

    func testDownloadDMGRejectsUntrustedInitialURL() async {
        let badURLs = [
            URL(string: "http://github.com/tsndr/Maskerade/releases/download/v1.0.0/Maskerade-1.0.0.dmg")!,
            URL(string: "https://evil.example.com/Maskerade-1.0.0.dmg")!,
            URL(string: "https://raw.githubusercontent.com/tsndr/Maskerade/main/Maskerade-1.0.0.dmg")!,
        ]

        for badURL in badURLs {
            do {
                _ = try await makeFetcher().downloadDMG(from: badURL) { _ in }
                XCTFail("Expected untrustedRedirect for \(badURL)")
            } catch {
                XCTAssertEqual(error as? UpdateFetchError, .untrustedRedirect)
            }
        }
        XCTAssertTrue(MockUpdateURLProtocol.requestedURLs.isEmpty)
    }

    func testDownloadDMGBlocksUntrustedRedirect() async {
        let evilURL = URL(string: "https://evil.example.com/file.dmg")!
        MockUpdateURLProtocol.reset { _ in
            .redirect(to: evilURL)
        }

        do {
            _ = try await makeFetcher().downloadDMG(from: validDMGURL) { _ in }
            XCTFail("Expected untrustedRedirect")
        } catch {
            XCTAssertEqual(error as? UpdateFetchError, .untrustedRedirect)
        }
    }

    func testDownloadDMGFailsFastOnNon200Status() async {
        let chunk = Data(repeating: 0x58, count: 4096)
        MockUpdateURLProtocol.reset { _ in
            .response(
                statusCode: 502,
                headers: ["Content-Length": String(chunk.count * 2)],
                chunks: [chunk, chunk]
            )
        }

        do {
            _ = try await makeFetcher().downloadDMG(from: validDMGURL) { _ in }
            XCTFail("Expected unexpectedHTTPStatus(502)")
        } catch {
            XCTAssertEqual(error as? UpdateFetchError, .unexpectedHTTPStatus(502))
        }

        MockUpdateURLProtocol.reset { _ in
            .response(statusCode: 404, headers: ["Content-Length": "0"], chunks: [])
        }

        do {
            _ = try await makeFetcher().downloadDMG(from: validDMGURL) { _ in }
            XCTFail("Expected unexpectedHTTPStatus(404)")
        } catch {
            XCTAssertEqual(error as? UpdateFetchError, .unexpectedHTTPStatus(404))
        }
    }

    func testDownloadDMGRejectsExpectedAndStreamingSizeCaps() async {
        let fetcher = makeFetcher(maxDownloadBytes: 1024)

        MockUpdateURLProtocol.reset { _ in
            .response(
                statusCode: 200,
                headers: ["Content-Length": "4096"],
                chunks: [Data(repeating: 0x11, count: 512)]
            )
        }

        do {
            _ = try await fetcher.downloadDMG(from: validDMGURL) { _ in }
            XCTFail("Expected downloadTooLarge for Content-Length")
        } catch {
            XCTAssertEqual(error as? UpdateFetchError, .downloadTooLarge)
        }

        MockUpdateURLProtocol.reset { _ in
            .response(
                statusCode: 200,
                headers: [:],
                chunks: [Data(repeating: 0x22, count: 700), Data(repeating: 0x33, count: 700)]
            )
        }

        do {
            _ = try await fetcher.downloadDMG(from: validDMGURL) { _ in }
            XCTFail("Expected downloadTooLarge for streaming body")
        } catch {
            XCTAssertEqual(error as? UpdateFetchError, .downloadTooLarge)
        }
    }

    func testDownloadDMGEarlyAndMidFlightCancellationDoesNotHang() async {
        MockUpdateURLProtocol.reset { _ in .hangUntilCancelled }
        let fetcher = makeFetcher()
        let dmgURL = validDMGURL

        // Pre-cancelled task must return immediately without hanging.
        let preCancelled = Task {
            try await Task.sleep(for: .milliseconds(20))
            return try await fetcher.downloadDMG(from: dmgURL) { _ in }
        }
        preCancelled.cancel()
        do {
            _ = try await preCancelled.value
            XCTFail("Expected CancellationError")
        } catch is CancellationError {
            // Expected
        } catch {
            XCTFail("Unexpected error: \(error)")
        }

        // Mid-flight cancellation while protocol holds open must not hang.
        let inFlight = Task {
            try await fetcher.downloadDMG(from: dmgURL) { _ in }
        }
        try? await Task.sleep(for: .milliseconds(50))
        inFlight.cancel()
        do {
            _ = try await inFlight.value
            XCTFail("Expected CancellationError")
        } catch is CancellationError {
            // Expected
        } catch let urlError as URLError where urlError.code == .cancelled {
            // Also acceptable
        } catch {
            XCTFail("Unexpected error: \(error)")
        }
    }

    func testDownloadDMGMoveFailureThrowsDownloadMovedFailed() async throws {
        let blockingFile = tempDir.appendingPathComponent("not-a-directory")
        try Data("blocker".utf8).write(to: blockingFile)

        let payload = Data("dmg-bytes".utf8)
        MockUpdateURLProtocol.reset { _ in
            .response(
                statusCode: 200,
                headers: ["Content-Length": String(payload.count)],
                chunks: [payload]
            )
        }

        do {
            _ = try await makeFetcher(downloadsDirectory: blockingFile).downloadDMG(from: validDMGURL) { _ in }
            XCTFail("Expected downloadMovedFailed")
        } catch let error as UpdateFetchError {
            if case .downloadMovedFailed = error {
                // Expected
            } else {
                XCTFail("Expected downloadMovedFailed, got \(error)")
            }
        } catch {
            XCTFail("Unexpected error: \(error)")
        }
    }
}
