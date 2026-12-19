import CoreGraphics
import ImageIO
import UniformTypeIdentifiers
import XCTest
@testable import Maskerade

final class WallpaperRendererTests: XCTestCase {
    private var tempDir: URL!

    override func setUpWithError() throws {
        tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("MaskeradeRendererTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        if let tempDir {
            try? FileManager.default.removeItem(at: tempDir)
        }
    }

    func testRenderAppliesBlackMenuBarAndContinuousRoundedCorners() throws {
        let sourceURL = tempDir.appendingPathComponent("source.png")
        try makeSolidImage(width: 1200, height: 900, r: 240, g: 30, b: 40, to: sourceURL)

        let display = DisplayProfile(
            displayID: 1,
            uuid: "TEST-DISPLAY",
            localizedName: "Test Display",
            pixelWidth: 800,
            pixelHeight: 500,
            backingScaleFactor: 2.0,
            menuBarHeightPx: 60
        )

        let outputURL = tempDir.appendingPathComponent("output.png")
        let renderer = WallpaperRenderer()
        let result = try renderer.render(sourceURL: sourceURL, for: display, to: outputURL)

        XCTAssertEqual(result.pixelWidth, 800)
        XCTAssertEqual(result.pixelHeight, 500)
        XCTAssertFalse(result.wasUpscaled)

        let bitmap = try loadBitmap(at: outputURL)
        XCTAssertEqual(bitmap.width, 800)
        XCTAssertEqual(bitmap.height, 500)

        // Menu bar strip (top 60 rows in top-left image coordinates) must be pure black.
        for samplePoint in [(0, 0), (400, 0), (799, 0), (400, 30), (400, 59)] {
            let px = bitmap.pixel(x: samplePoint.0, y: samplePoint.1)
            XCTAssertEqual(px.r, 0, "Expected black menu bar at \(samplePoint)")
            XCTAssertEqual(px.g, 0, "Expected black menu bar at \(samplePoint)")
            XCTAssertEqual(px.b, 0, "Expected black menu bar at \(samplePoint)")
        }

        // All four extreme corners of the content area (y = 60...499) must be masked pure black.
        for corner in [(0, 60), (799, 60), (0, 499), (799, 499), (2, 62), (797, 497)] {
            let px = bitmap.pixel(x: corner.0, y: corner.1)
            XCTAssertEqual(px.r, 0, "Expected black corner at \(corner)")
            XCTAssertEqual(px.g, 0, "Expected black corner at \(corner)")
            XCTAssertEqual(px.b, 0, "Expected black corner at \(corner)")
        }

        // Center of content area must preserve the source red color.
        let center = bitmap.pixel(x: 400, y: 280)
        XCTAssertGreaterThan(center.r, 220)
        XCTAssertLessThan(center.g, 50)
        XCTAssertLessThan(center.b, 50)

        // Interior near the edge, well past the continuous corner cutout, must also be red.
        let interior = bitmap.pixel(x: 100, y: 100)
        XCTAssertGreaterThan(interior.r, 220)
    }

    func testRenderDetectsUpscalingAndAppliesEXIFOrientation() throws {
        let sourceURL = tempDir.appendingPathComponent("rotated.jpg")
        // 300x150 pixels with EXIF orientation 6 (90° CW -> effective 150x300).
        try makeSolidImage(
            width: 300,
            height: 150,
            r: 20,
            g: 180,
            b: 90,
            to: sourceURL,
            uti: UTType.jpeg.identifier as CFString,
            orientation: 6
        )

        let display = DisplayProfile(
            displayID: 2,
            uuid: "SMALL-SRC",
            localizedName: "Large Display",
            pixelWidth: 600,
            pixelHeight: 400,
            backingScaleFactor: 2.0,
            menuBarHeightPx: 40
        )

        let outputURL = tempDir.appendingPathComponent("upscaled.jpg")
        let result = try WallpaperRenderer().render(sourceURL: sourceURL, for: display, to: outputURL)

        XCTAssertTrue(result.wasUpscaled)
        let bitmap = try loadBitmap(at: outputURL)
        XCTAssertEqual(bitmap.width, 600)
        XCTAssertEqual(bitmap.height, 400)

        let topBar = bitmap.pixel(x: 300, y: 10)
        XCTAssertLessThanOrEqual(topBar.r, 3)
        XCTAssertLessThanOrEqual(topBar.g, 3)
        XCTAssertLessThanOrEqual(topBar.b, 3)

        let center = bitmap.pixel(x: 300, y: 220)
        XCTAssertGreaterThan(center.g, 150)
    }

    // MARK: - Helpers

    private struct RGBABitmap {
        let width: Int
        let height: Int
        let bytes: [UInt8]

        func pixel(x: Int, y: Int) -> (r: UInt8, g: UInt8, b: UInt8) {
            let offset = (y * width + x) * 4
            return (bytes[offset], bytes[offset + 1], bytes[offset + 2])
        }
    }

    private func makeSolidImage(
        width: Int,
        height: Int,
        r: UInt8,
        g: UInt8,
        b: UInt8,
        to url: URL,
        uti: CFString = UTType.png.identifier as CFString,
        orientation: Int? = nil
    ) throws {
        let space = CGColorSpace(name: CGColorSpace.sRGB)!
        guard let ctx = CGContext(
            data: nil,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: width * 4,
            space: space,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else {
            XCTFail("Could not create test context")
            return
        }

        ctx.setFillColor(red: CGFloat(r) / 255.0, green: CGFloat(g) / 255.0, blue: CGFloat(b) / 255.0, alpha: 1)
        ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))

        let cgImage = try XCTUnwrap(ctx.makeImage())
        let dest = try XCTUnwrap(CGImageDestinationCreateWithURL(url as CFURL, uti, 1, nil))
        var props: [CFString: Any] = [:]
        if let orientation {
            props[kCGImagePropertyOrientation] = orientation
        }
        CGImageDestinationAddImage(dest, cgImage, props as CFDictionary)
        XCTAssertTrue(CGImageDestinationFinalize(dest))
    }

    private func loadBitmap(at url: URL) throws -> RGBABitmap {
        let source = try XCTUnwrap(CGImageSourceCreateWithURL(url as CFURL, nil))
        let image = try XCTUnwrap(CGImageSourceCreateImageAtIndex(source, 0, nil))
        let width = image.width
        let height = image.height
        var bytes = [UInt8](repeating: 0, count: width * height * 4)

        let space = CGColorSpace(name: CGColorSpace.sRGB)!
        let ctx = try XCTUnwrap(
            CGContext(
                data: &bytes,
                width: width,
                height: height,
                bitsPerComponent: 8,
                bytesPerRow: width * 4,
                space: space,
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
            )
        )
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        return RGBABitmap(width: width, height: height, bytes: bytes)
    }
}
