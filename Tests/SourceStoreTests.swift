import CoreGraphics
import ImageIO
import UniformTypeIdentifiers
import XCTest
@testable import Maskerade

final class SourceStoreTests: XCTestCase {
    private var tempDir: URL!

    override func setUpWithError() throws {
        tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("MaskeradeSourceStoreTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        if let tempDir {
            try? FileManager.default.removeItem(at: tempDir)
        }
    }

    func testSaveLoadAndPruneRenderedCache() throws {
        let externalURL = tempDir.appendingPathComponent("photo.png")
        try writeTinyPNG(to: externalURL)

        let storeDir = tempDir.appendingPathComponent("Store", isDirectory: true)
        let store = SourceStore(baseDirectory: storeDir)

        let saved = try store.saveSource(from: externalURL)
        XCTAssertEqual(saved.originalFileName, "photo.png")
        XCTAssertEqual(saved.outputExtension, "png")
        XCTAssertTrue(FileManager.default.fileExists(atPath: saved.storedURL.path))

        let loaded = store.loadCurrentSource()
        XCTAssertEqual(loaded, saved)

        // Populate Rendered/ with one active file and one stale file.
        let display = DisplayProfile(
            displayID: 1,
            uuid: "U1",
            localizedName: "Main",
            pixelWidth: 1920,
            pixelHeight: 1080,
            backingScaleFactor: 2.0,
            menuBarHeightPx: 48
        )
        let activeRendered = store.renderedURL(for: saved, display: display)
        let staleRendered = store.renderedDirectory.appendingPathComponent("deadbeef_1920x1080_s2_b48_r16.3.png")
        try Data("active".utf8).write(to: activeRendered)
        try Data("stale".utf8).write(to: staleRendered)

        store.pruneRenderedCache(keepingHashPrefix: saved.sha256Prefix)

        XCTAssertTrue(FileManager.default.fileExists(atPath: activeRendered.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: staleRendered.path))
    }

    private func writeTinyPNG(to url: URL) throws {
        let space = CGColorSpace(name: CGColorSpace.sRGB)!
        let ctx = try XCTUnwrap(
            CGContext(
                data: nil,
                width: 4,
                height: 4,
                bitsPerComponent: 8,
                bytesPerRow: 16,
                space: space,
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
            )
        )
        let image = try XCTUnwrap(ctx.makeImage())
        let dest = try XCTUnwrap(CGImageDestinationCreateWithURL(url as CFURL, UTType.png.identifier as CFString, 1, nil))
        CGImageDestinationAddImage(dest, image, nil)
        XCTAssertTrue(CGImageDestinationFinalize(dest))
    }
}
