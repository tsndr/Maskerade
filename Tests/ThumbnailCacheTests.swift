import AppKit
import Foundation
import XCTest
@testable import Maskerade

final class ThumbnailCacheTests: XCTestCase {
    private func makeTempDirectory() throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("MaskeradeThumbnailCacheTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private func makeAsset(
        id: String,
        in directory: URL,
        width: Int = 800,
        height: Int = 600,
        r: CGFloat = 0.2,
        g: CGFloat = 0.5,
        b: CGFloat = 0.8
    ) throws -> SourceWallpaper {
        let fileURL = directory.appendingPathComponent("\(id).png", isDirectory: false)
        try TestHelpers.writePNG(to: fileURL, width: width, height: height, r: r, g: g, b: b)
        return SourceWallpaper(
            storedURL: fileURL,
            storedFileName: fileURL.lastPathComponent,
            originalFileName: fileURL.lastPathComponent,
            originalPath: fileURL.path,
            sha256Prefix: id,
            outputExtension: "png"
        )
    }

    @MainActor
    func testBoundedDecodingCompletesQueuedAssetsWithinMaxPixelSize() async throws {
        let tempDir = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let assets = try (0..<6).map { index in
            try makeAsset(
                id: String(format: "aa%04d", index),
                in: tempDir,
                width: 800,
                height: 600,
                r: CGFloat(index) / 6.0,
                g: 0.4,
                b: 0.7
            )
        }

        let cache = ThumbnailCache(maxConcurrentDecodes: 2)
        defer { cache.cancelAll() }

        cache.ensureLoaded(for: assets, maxPixelSize: 280)

        await TestHelpers.assertEventually("All bounded thumbnails should decode") {
            cache.images.count == assets.count
        }

        for asset in assets {
            let image = try XCTUnwrap(cache.images[asset.sha256Prefix])
            XCTAssertEqual(cache.decodedMaxPixelSizes[asset.sha256Prefix], 280)
            XCTAssertEqual(max(image.size.width, image.size.height), 280, accuracy: 1.0)
        }

        // Clamping maxConcurrentDecodes <= 0 to 1 still drains all queued items.
        let serialCache = ThumbnailCache(maxConcurrentDecodes: 0)
        defer { serialCache.cancelAll() }

        serialCache.ensureLoaded(for: Array(assets.prefix(3)), maxPixelSize: 280)
        await TestHelpers.assertEventually("Clamped serial cache should decode queued assets") {
            serialCache.images.count == 3
        }
    }

    @MainActor
    func testUpgradeFrom280To560ReplacesThumbnailAndIgnoresLowerTierRequest() async throws {
        let tempDir = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let asset = try makeAsset(id: "abcd1234", in: tempDir, width: 800, height: 600)
        let cache = ThumbnailCache()
        defer { cache.cancelAll() }

        cache.ensureLoaded(for: asset, maxPixelSize: 280)
        await TestHelpers.assertEventually("Initial 280px thumbnail should decode") {
            cache.decodedMaxPixelSizes[asset.sha256Prefix] == 280
                && cache.images[asset.sha256Prefix] != nil
        }

        let initialImage = try XCTUnwrap(cache.images[asset.sha256Prefix])
        XCTAssertEqual(max(initialImage.size.width, initialImage.size.height), 280, accuracy: 1.0)

        cache.ensureLoaded(for: asset, maxPixelSize: 560)
        await TestHelpers.assertEventually("Thumbnail should upgrade to 560px tier") {
            cache.decodedMaxPixelSizes[asset.sha256Prefix] == 560
        }

        let upgradedImage = try XCTUnwrap(cache.images[asset.sha256Prefix])
        XCTAssertEqual(max(upgradedImage.size.width, upgradedImage.size.height), 560, accuracy: 1.0)

        // Requesting a lower tier after upgrading should keep the 560px image.
        cache.ensureLoaded(for: asset, maxPixelSize: 280)
        try await Task.sleep(for: .milliseconds(30))
        let retainedImage = try XCTUnwrap(cache.images[asset.sha256Prefix])
        XCTAssertEqual(cache.decodedMaxPixelSizes[asset.sha256Prefix], 560)
        XCTAssertEqual(max(retainedImage.size.width, retainedImage.size.height), 560, accuracy: 1.0)
    }

    @MainActor
    func testPendingRequestCoalescesToHigherTierBeforeDecode() async throws {
        let tempDir = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let assetA = try makeAsset(id: "aaaa0001", in: tempDir, width: 800, height: 600)
        let assetB = try makeAsset(id: "bbbb0002", in: tempDir, width: 800, height: 600)

        let cache = ThumbnailCache(maxConcurrentDecodes: 1)
        defer { cache.cancelAll() }

        cache.ensureLoaded(for: [assetA, assetB], maxPixelSize: 280)
        cache.ensureLoaded(for: assetB, maxPixelSize: 560)

        await TestHelpers.assertEventually("Both assets should finish decoding with upgraded tier for assetB") {
            cache.decodedMaxPixelSizes[assetA.sha256Prefix] == 280
                && cache.decodedMaxPixelSizes[assetB.sha256Prefix] == 560
        }

        let imageB = try XCTUnwrap(cache.images[assetB.sha256Prefix])
        XCTAssertEqual(max(imageB.size.width, imageB.size.height), 560, accuracy: 1.0)
    }

    @MainActor
    func testPruneKeepingRemovesExcludedCachedAndQueuedEntries() async throws {
        let tempDir = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let assetA = try makeAsset(id: "1111aaaa", in: tempDir, width: 640, height: 480)
        let assetB = try makeAsset(id: "2222bbbb", in: tempDir, width: 640, height: 480)
        let assetC = try makeAsset(id: "3333cccc", in: tempDir, width: 640, height: 480)
        let assetD = try makeAsset(id: "4444dddd", in: tempDir, width: 640, height: 480)

        let cache = ThumbnailCache(maxConcurrentDecodes: 1)
        defer { cache.cancelAll() }

        cache.ensureLoaded(for: [assetA, assetB, assetC], maxPixelSize: 280)
        await TestHelpers.assertEventually("Initial 3 assets should load") {
            cache.images.count == 3
        }

        cache.prune(keeping: [assetA.sha256Prefix])
        XCTAssertEqual(Set(cache.images.keys), [assetA.sha256Prefix])
        XCTAssertEqual(Set(cache.decodedMaxPixelSizes.keys), [assetA.sha256Prefix])

        // Queue b, c, d and immediately prune b and c; d should still decode and populate.
        cache.ensureLoaded(for: [assetB, assetC, assetD], maxPixelSize: 280)
        cache.prune(keeping: [assetA.sha256Prefix, assetD.sha256Prefix])

        await TestHelpers.assertEventually("Kept queued asset should decode after pruning excluded items") {
            cache.images[assetD.sha256Prefix] != nil
        }

        XCTAssertEqual(Set(cache.images.keys), [assetA.sha256Prefix, assetD.sha256Prefix])
        XCTAssertEqual(Set(cache.decodedMaxPixelSizes.keys), [assetA.sha256Prefix, assetD.sha256Prefix])
    }
}
