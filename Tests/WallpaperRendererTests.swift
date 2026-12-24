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

    func testRenderAspectFillCenteringAndCroppingAccuracy() throws {
        let sourceURL = tempDir.appendingPathComponent("patterned_wide.png")
        try makeCroppableQuadrantImage(to: sourceURL)

        let display = DisplayProfile(
            displayID: 3,
            uuid: "CENTER-CROP",
            localizedName: "Square Content",
            pixelWidth: 400,
            pixelHeight: 440,
            backingScaleFactor: 2.0,
            menuBarHeightPx: 40
        )

        let outputURL = tempDir.appendingPathComponent("cropped.png")
        let result = try WallpaperRenderer().render(sourceURL: sourceURL, for: display, to: outputURL)
        XCTAssertFalse(result.wasUpscaled)

        let bitmap = try loadBitmap(at: outputURL)
        XCTAssertEqual(bitmap.width, 400)
        XCTAssertEqual(bitmap.height, 440)

        let bar = bitmap.pixel(x: 200, y: 20)
        XCTAssertEqual(bar.r, 0)
        XCTAssertEqual(bar.g, 0)
        XCTAssertEqual(bar.b, 0)

        // Content area is y = 40..<440 (400x400), centered on x = 400..<800 of the 1200x400 source.
        // Outer magenta (left) and cyan (right) strips must be cropped away.
        let topLeft = bitmap.pixel(x: 100, y: 140)
        XCTAssertGreaterThan(topLeft.r, 210)
        XCTAssertLessThan(topLeft.g, 50)
        XCTAssertLessThan(topLeft.b, 50)

        let leftEdge = bitmap.pixel(x: 10, y: 200)
        XCTAssertGreaterThan(leftEdge.r, 210)
        XCTAssertLessThan(leftEdge.b, 50, "Left outer magenta strip should have been cropped")

        let topRight = bitmap.pixel(x: 300, y: 140)
        XCTAssertLessThan(topRight.r, 50)
        XCTAssertGreaterThan(topRight.g, 190)
        XCTAssertLessThan(topRight.b, 50)

        let rightEdge = bitmap.pixel(x: 390, y: 200)
        XCTAssertGreaterThan(rightEdge.g, 190)
        XCTAssertLessThan(rightEdge.b, 50, "Right outer cyan strip should have been cropped")

        let bottomLeft = bitmap.pixel(x: 100, y: 340)
        XCTAssertLessThan(bottomLeft.r, 50)
        XCTAssertLessThan(bottomLeft.g, 70)
        XCTAssertGreaterThan(bottomLeft.b, 210)

        let bottomRight = bitmap.pixel(x: 300, y: 340)
        XCTAssertGreaterThan(bottomRight.r, 210)
        XCTAssertGreaterThan(bottomRight.g, 190)
        XCTAssertLessThan(bottomRight.b, 50)
    }

    func testRenderEXIFOrientation6VisuallyRotatesQuadrants() throws {
        let sourceURL = tempDir.appendingPathComponent("quadrants_exif6.jpg")
        // Raw 400x200 quadrants with EXIF orientation 6 (90 deg CW -> effective 200x400):
        // Raw TL=Red, TR=Green, BL=Blue, BR=Yellow -> Visual TL=Blue, TR=Red, BL=Yellow, BR=Green.
        try makeFourQuadrantImage(
            width: 400,
            height: 200,
            to: sourceURL,
            uti: UTType.jpeg.identifier as CFString,
            orientation: 6
        )

        let display = DisplayProfile(
            displayID: 4,
            uuid: "PORTRAIT-ROTATED",
            localizedName: "Rotated Display",
            pixelWidth: 200,
            pixelHeight: 440,
            backingScaleFactor: 1.0,
            menuBarHeightPx: 40
        )

        let outputURL = tempDir.appendingPathComponent("rotated_quadrants.jpg")
        let result = try WallpaperRenderer().render(sourceURL: sourceURL, for: display, to: outputURL)
        XCTAssertFalse(result.wasUpscaled)

        let bitmap = try loadBitmap(at: outputURL)
        XCTAssertEqual(bitmap.width, 200)
        XCTAssertEqual(bitmap.height, 440)

        let visualTopLeft = bitmap.pixel(x: 50, y: 140)
        XCTAssertLessThan(visualTopLeft.r, 60)
        XCTAssertLessThan(visualTopLeft.g, 80)
        XCTAssertGreaterThan(visualTopLeft.b, 200)

        let visualTopRight = bitmap.pixel(x: 150, y: 140)
        XCTAssertGreaterThan(visualTopRight.r, 200)
        XCTAssertLessThan(visualTopRight.g, 60)
        XCTAssertLessThan(visualTopRight.b, 60)

        let visualBottomLeft = bitmap.pixel(x: 50, y: 340)
        XCTAssertGreaterThan(visualBottomLeft.r, 200)
        XCTAssertGreaterThan(visualBottomLeft.g, 190)
        XCTAssertLessThan(visualBottomLeft.b, 60)

        let visualBottomRight = bitmap.pixel(x: 150, y: 340)
        XCTAssertLessThan(visualBottomRight.r, 60)
        XCTAssertGreaterThan(visualBottomRight.g, 180)
        XCTAssertLessThan(visualBottomRight.b, 60)
    }

    func testRenderTIFFOrientationFallbackRotatesQuadrants() throws {
        // Verify TIFF sub-dictionary fallback when top-level orientation is absent.
        let tiffOnlyProps: [CFString: Any] = [
            kCGImagePropertyTIFFDictionary: [
                kCGImagePropertyTIFFOrientation: 6,
            ],
        ]
        XCTAssertEqual(WallpaperRenderer.imageOrientation(from: tiffOnlyProps), 6)

        let sourceURL = tempDir.appendingPathComponent("quadrants_tiff6.tiff")
        try makeFourQuadrantImage(
            width: 400,
            height: 200,
            to: sourceURL,
            uti: UTType.tiff.identifier as CFString,
            orientation: 6
        )

        let display = DisplayProfile(
            displayID: 40,
            uuid: "TIFF-ROTATED",
            localizedName: "Rotated Display",
            pixelWidth: 200,
            pixelHeight: 440,
            backingScaleFactor: 1.0,
            menuBarHeightPx: 40
        )

        let format = try XCTUnwrap(WallpaperRenderer.inspectDecodableOutputFormat(at: sourceURL))
        let outputURL = tempDir.appendingPathComponent("rotated_tiff.\(format.fileExtension)")
        let result = try WallpaperRenderer().render(sourceURL: sourceURL, for: display, to: outputURL)
        XCTAssertFalse(result.wasUpscaled)

        let bitmap = try loadBitmap(at: outputURL)
        XCTAssertEqual(bitmap.width, 200)
        XCTAssertEqual(bitmap.height, 440)

        let visualTopLeft = bitmap.pixel(x: 50, y: 140)
        XCTAssertLessThan(visualTopLeft.r, 60)
        XCTAssertGreaterThan(visualTopLeft.b, 200)

        let visualTopRight = bitmap.pixel(x: 150, y: 140)
        XCTAssertGreaterThan(visualTopRight.r, 200)
        XCTAssertLessThan(visualTopRight.b, 60)
    }

    func testRenderExtendedRangeHDRColorSpacesSucceedViaFallback() throws {
        let display = DisplayProfile(
            displayID: 5,
            uuid: "HDR-DISPLAY",
            localizedName: "HDR Display",
            pixelWidth: 200,
            pixelHeight: 160,
            backingScaleFactor: 2.0,
            menuBarHeightPx: 20
        )

        for (label, spaceName) in [
            ("extended_srgb", CGColorSpace.extendedSRGB),
            ("extended_linear_p3", CGColorSpace.extendedLinearDisplayP3),
        ] {
            let sourceURL = tempDir.appendingPathComponent("\(label).tiff")
            try makeFloatExtendedImage(width: 200, height: 160, colorSpaceName: spaceName, to: sourceURL)

            let srcImage = try loadCGImage(at: sourceURL)
            let srcSpace = try XCTUnwrap(srcImage.colorSpace)
            XCTAssertTrue(
                CGColorSpaceUsesExtendedRange(srcSpace),
                "Expected extended-range input for \(label)"
            )

            let format = try XCTUnwrap(WallpaperRenderer.inspectDecodableOutputFormat(at: sourceURL))
            let outputURL = tempDir.appendingPathComponent("\(label)_out.\(format.fileExtension)")
            let result = try WallpaperRenderer().render(sourceURL: sourceURL, for: display, to: outputURL)
            XCTAssertEqual(result.pixelWidth, 200)
            XCTAssertEqual(result.pixelHeight, 160)

            let outImage = try loadCGImage(at: outputURL)
            XCTAssertEqual(outImage.colorSpace?.name, CGColorSpace.displayP3)

            let bitmap = try loadBitmap(at: outputURL)
            let bar = bitmap.pixel(x: 100, y: 5)
            XCTAssertLessThanOrEqual(bar.r, 3)
            XCTAssertLessThanOrEqual(bar.g, 3)
            XCTAssertLessThanOrEqual(bar.b, 3)

            let center = bitmap.pixel(x: 100, y: 90)
            XCTAssertGreaterThan(center.r, 180)
            XCTAssertLessThan(center.g, 80)
        }
    }

    func testRenderNormalizesLinearRGBAndUltraWideColorSpacesToGammaEncodedOutput() throws {
        let display = DisplayProfile(
            displayID: 50,
            uuid: "LINEAR-DISPLAY",
            localizedName: "Linear Display",
            pixelWidth: 200,
            pixelHeight: 160,
            backingScaleFactor: 2.0,
            menuBarHeightPx: 20
        )
        let renderer = WallpaperRenderer()

        // Linear sRGB -> normalized to gamma-encoded sRGB to avoid 8-bit shadow banding.
        let linearSRGBURL = tempDir.appendingPathComponent("linear_srgb.png")
        try makeSolidImage(
            width: 200,
            height: 160,
            r: 55,
            g: 55,
            b: 55,
            to: linearSRGBURL,
            colorSpaceName: CGColorSpace.linearSRGB
        )
        let linearSRGBOut = tempDir.appendingPathComponent("linear_srgb_out.png")
        _ = try renderer.render(sourceURL: linearSRGBURL, for: display, to: linearSRGBOut)
        let linearSRGBImage = try loadCGImage(at: linearSRGBOut)
        XCTAssertEqual(linearSRGBImage.colorSpace?.name, CGColorSpace.sRGB)
        let midtone = try loadBitmap(at: linearSRGBOut).pixel(x: 100, y: 90)
        // Linear 55/255 (~0.216) converted to sRGB gamma is ~127, not ~55.
        XCTAssertGreaterThan(midtone.r, 110)
        XCTAssertLessThan(midtone.r, 145)

        // Linear Display P3 -> normalized to gamma-encoded Display P3.
        let linearP3URL = tempDir.appendingPathComponent("linear_p3.png")
        try makeSolidImage(
            width: 200,
            height: 160,
            r: 180,
            g: 40,
            b: 40,
            to: linearP3URL,
            colorSpaceName: CGColorSpace.linearDisplayP3
        )
        let linearP3Out = tempDir.appendingPathComponent("linear_p3_out.png")
        _ = try renderer.render(sourceURL: linearP3URL, for: display, to: linearP3Out)
        let linearP3Image = try loadCGImage(at: linearP3Out)
        XCTAssertEqual(linearP3Image.colorSpace?.name, CGColorSpace.displayP3)

        // ProPhoto/ROMM RGB -> normalized to Display P3.
        let rommURL = tempDir.appendingPathComponent("romm.png")
        try makeSolidImage(
            width: 200,
            height: 160,
            r: 200,
            g: 60,
            b: 40,
            to: rommURL,
            colorSpaceName: CGColorSpace.rommrgb
        )
        let rommOut = tempDir.appendingPathComponent("romm_out.png")
        _ = try renderer.render(sourceURL: rommURL, for: display, to: rommOut)
        let rommImage = try loadCGImage(at: rommOut)
        XCTAssertEqual(rommImage.colorSpace?.name, CGColorSpace.displayP3)
    }

    func testRenderColorSpaceGrayscaleCMYKFallbackAndDisplayP3Preservation() throws {
        let display = DisplayProfile(
            displayID: 6,
            uuid: "CS-TEST",
            localizedName: "Color Space Test",
            pixelWidth: 200,
            pixelHeight: 160,
            backingScaleFactor: 2.0,
            menuBarHeightPx: 20
        )
        let renderer = WallpaperRenderer()

        // Grayscale -> falls back to sRGB.
        let grayURL = tempDir.appendingPathComponent("gray.png")
        try makeGrayscaleImage(width: 200, height: 160, gray: 0.7, to: grayURL)
        let grayOut = tempDir.appendingPathComponent("gray_out.png")
        _ = try renderer.render(sourceURL: grayURL, for: display, to: grayOut)
        let grayCG = try loadCGImage(at: grayOut)
        XCTAssertEqual(grayCG.colorSpace?.model, .rgb)
        XCTAssertEqual(grayCG.colorSpace?.name, CGColorSpace.sRGB)
        let grayCenter = try loadBitmap(at: grayOut).pixel(x: 100, y: 90)
        XCTAssertGreaterThan(grayCenter.r, 140)
        XCTAssertGreaterThan(grayCenter.g, 140)
        XCTAssertGreaterThan(grayCenter.b, 140)

        // CMYK -> falls back to sRGB.
        let cmykURL = tempDir.appendingPathComponent("cmyk.tiff")
        try makeCMYKImage(width: 200, height: 160, to: cmykURL)
        let cmykFormat = try XCTUnwrap(WallpaperRenderer.inspectDecodableOutputFormat(at: cmykURL))
        let cmykOut = tempDir.appendingPathComponent("cmyk_out.\(cmykFormat.fileExtension)")
        _ = try renderer.render(sourceURL: cmykURL, for: display, to: cmykOut)
        let cmykCG = try loadCGImage(at: cmykOut)
        XCTAssertEqual(cmykCG.colorSpace?.model, .rgb)
        XCTAssertEqual(cmykCG.colorSpace?.name, CGColorSpace.sRGB)
        let cmykCenter = try loadBitmap(at: cmykOut).pixel(x: 100, y: 90)
        XCTAssertGreaterThan(cmykCenter.r, 160)
        XCTAssertLessThan(cmykCenter.g, 90)

        // Display P3 -> preserved.
        let p3URL = tempDir.appendingPathComponent("p3.png")
        try makeSolidImage(
            width: 200,
            height: 160,
            r: 230,
            g: 40,
            b: 30,
            to: p3URL,
            colorSpaceName: CGColorSpace.displayP3
        )
        let p3Out = tempDir.appendingPathComponent("p3_out.png")
        _ = try renderer.render(sourceURL: p3URL, for: display, to: p3Out)
        let p3CG = try loadCGImage(at: p3Out)
        XCTAssertEqual(p3CG.colorSpace?.name, CGColorSpace.displayP3)
    }

    func testOutputFormatPreservesPNGJPEGHEICAndDefaultsOtherFormatsToHEICOrJPEG() throws {
        let supportedDestTypes = Set((CGImageDestinationCopyTypeIdentifiers() as? [String]) ?? [])
        let expectedDefaultUTI: String
        let expectedDefaultExtension: String
        if supportedDestTypes.contains(UTType.heic.identifier) {
            expectedDefaultUTI = UTType.heic.identifier
            expectedDefaultExtension = UTType.heic.preferredFilenameExtension ?? "heic"
        } else {
            expectedDefaultUTI = UTType.jpeg.identifier
            expectedDefaultExtension = UTType.jpeg.preferredFilenameExtension ?? "jpg"
        }

        let pngURL = tempDir.appendingPathComponent("in.png")
        try makeSolidImage(width: 16, height: 16, r: 10, g: 20, b: 30, to: pngURL, uti: UTType.png.identifier as CFString)
        let pngFormat = try XCTUnwrap(WallpaperRenderer.inspectDecodableOutputFormat(at: pngURL))
        XCTAssertEqual(pngFormat.uti as String, UTType.png.identifier)
        XCTAssertEqual(pngFormat.fileExtension, "png")

        let jpgURL = tempDir.appendingPathComponent("in.jpg")
        try makeSolidImage(width: 16, height: 16, r: 10, g: 20, b: 30, to: jpgURL, uti: UTType.jpeg.identifier as CFString)
        let jpgFormat = try XCTUnwrap(WallpaperRenderer.inspectDecodableOutputFormat(at: jpgURL))
        XCTAssertEqual(jpgFormat.uti as String, UTType.jpeg.identifier)
        XCTAssertEqual(jpgFormat.fileExtension, UTType.jpeg.preferredFilenameExtension ?? "jpeg")

        if supportedDestTypes.contains(UTType.heic.identifier) {
            let heicURL = tempDir.appendingPathComponent("in.heic")
            try makeSolidImage(width: 16, height: 16, r: 10, g: 20, b: 30, to: heicURL, uti: UTType.heic.identifier as CFString)
            let heicFormat = try XCTUnwrap(WallpaperRenderer.inspectDecodableOutputFormat(at: heicURL))
            XCTAssertEqual(heicFormat.uti as String, UTType.heic.identifier)
            XCTAssertEqual(heicFormat.fileExtension, UTType.heic.preferredFilenameExtension ?? "heic")
        }

        for (ext, uti) in [
            ("gif", UTType.gif.identifier as CFString),
            ("tiff", UTType.tiff.identifier as CFString),
            ("bmp", UTType.bmp.identifier as CFString),
        ] {
            let url = tempDir.appendingPathComponent("in.\(ext)")
            try makeSolidImage(width: 16, height: 16, r: 10, g: 20, b: 30, to: url, uti: uti)
            let format = try XCTUnwrap(WallpaperRenderer.inspectDecodableOutputFormat(at: url))
            XCTAssertEqual(format.uti as String, expectedDefaultUTI, "Expected HEIC/JPEG default for \(ext)")
            XCTAssertEqual(format.fileExtension, expectedDefaultExtension)
        }

        // Minimal 1x1 lossless WebP verifies WebP photographic inputs also default to HEIC/JPEG.
        let webpURL = tempDir.appendingPathComponent("in.webp")
        let minimalWebP = Data([
            0x52, 0x49, 0x46, 0x46, 0x1A, 0x00, 0x00, 0x00,
            0x57, 0x45, 0x42, 0x50, 0x56, 0x50, 0x38, 0x4C,
            0x0D, 0x00, 0x00, 0x00, 0x2F, 0x00, 0x00, 0x00,
            0x10, 0x07, 0x10, 0x11, 0x11, 0x88, 0x88, 0xFE,
            0x07, 0x00,
        ])
        try minimalWebP.write(to: webpURL)
        let webpFormat = try XCTUnwrap(WallpaperRenderer.inspectDecodableOutputFormat(at: webpURL))
        XCTAssertEqual(webpFormat.uti as String, expectedDefaultUTI)
        XCTAssertEqual(webpFormat.fileExtension, expectedDefaultExtension)

        XCTAssertNil(WallpaperRenderer.inspectDecodableOutputFormat(at: tempDir.appendingPathComponent("missing.png")))
    }

    func testRenderUsesPrimaryImageIndexOnMultiImageContainer() throws {
        let multiURL = tempDir.appendingPathComponent("multi.tiff")
        let red = try makeSolidCGImage(width: 120, height: 100, r: 230, g: 20, b: 20)
        let blue = try makeSolidCGImage(width: 120, height: 100, r: 20, g: 40, b: 230)

        let dest = try XCTUnwrap(
            CGImageDestinationCreateWithURL(multiURL as CFURL, UTType.tiff.identifier as CFString, 2, nil)
        )
        CGImageDestinationAddImage(dest, red, nil)
        CGImageDestinationAddImage(dest, blue, nil)
        XCTAssertTrue(CGImageDestinationFinalize(dest))

        let source = try XCTUnwrap(CGImageSourceCreateWithURL(multiURL as CFURL, nil))
        XCTAssertEqual(CGImageSourceGetCount(source), 2)
        let primaryIndex = CGImageSourceGetPrimaryImageIndex(source)
        XCTAssertEqual(primaryIndex, 0)

        let format = try XCTUnwrap(WallpaperRenderer.inspectDecodableOutputFormat(at: multiURL))
        let display = DisplayProfile(
            displayID: 51,
            uuid: "MULTI",
            localizedName: "Multi",
            pixelWidth: 120,
            pixelHeight: 100,
            backingScaleFactor: 1.0,
            menuBarHeightPx: 10
        )
        let outputURL = tempDir.appendingPathComponent("multi_out.\(format.fileExtension)")
        let result = try WallpaperRenderer().render(sourceURL: multiURL, for: display, to: outputURL)
        XCTAssertEqual(result.pixelWidth, 120)
        XCTAssertEqual(result.pixelHeight, 100)

        let center = try loadBitmap(at: outputURL).pixel(x: 60, y: 60)
        XCTAssertGreaterThan(center.r, 180)
        XCTAssertLessThan(center.b, 80)
    }

    func testRenderReportsWasUpscaledForCappedUltraWidePanorama() throws {
        // 16000x1000 grayscale source has sourceScale == 1.0 on a 1000x1000 display,
        // but exceeds maxDecodePixelCap (12288) so the decoded thumbnail is 12288x768 and must upscale.
        let panoURL = tempDir.appendingPathComponent("panorama.png")
        try makeGrayscaleImage(width: 16_000, height: 1_000, gray: 0.6, to: panoURL)

        let display = DisplayProfile(
            displayID: 52,
            uuid: "PANO",
            localizedName: "Square",
            pixelWidth: 1000,
            pixelHeight: 1000,
            backingScaleFactor: 1.0,
            menuBarHeightPx: 0
        )
        let outputURL = tempDir.appendingPathComponent("pano_out.png")
        let result = try WallpaperRenderer().render(sourceURL: panoURL, for: display, to: outputURL)

        XCTAssertEqual(result.pixelWidth, 1000)
        XCTAssertEqual(result.pixelHeight, 1000)
        XCTAssertTrue(result.wasUpscaled)
    }

    func testCanDecodeImageValidatesPNGAndRejectsCorruptAndSVG() throws {
        let validURL = tempDir.appendingPathComponent("valid.png")
        try makeSolidImage(width: 16, height: 16, r: 100, g: 150, b: 200, to: validURL)
        XCTAssertTrue(WallpaperRenderer.canDecodeImage(at: validURL))

        let corruptURL = tempDir.appendingPathComponent("corrupt.png")
        try Data([0x89, 0x50, 0x4E, 0x47, 0x00, 0xFF, 0xAA]).write(to: corruptURL)
        XCTAssertFalse(WallpaperRenderer.canDecodeImage(at: corruptURL))

        let textURL = tempDir.appendingPathComponent("plain.txt")
        try Data("hello world".utf8).write(to: textURL)
        XCTAssertFalse(WallpaperRenderer.canDecodeImage(at: textURL))

        let svgURL = tempDir.appendingPathComponent("vector.svg")
        try Data("<svg xmlns=\"http://www.w3.org/2000/svg\" width=\"100\" height=\"100\"><rect width=\"100\" height=\"100\" fill=\"red\"/></svg>".utf8)
            .write(to: svgURL)
        XCTAssertFalse(WallpaperRenderer.canDecodeImage(at: svgURL))

        XCTAssertFalse(WallpaperRenderer.canDecodeImage(at: tempDir.appendingPathComponent("missing.png")))
    }

    func testRenderZeroMenuBarClampedMenuBarTinyCanvasAndNonFiniteScale() throws {
        let sourceURL = tempDir.appendingPathComponent("solid_red.png")
        try makeSolidImage(width: 400, height: 300, r: 240, g: 20, b: 30, to: sourceURL)

        // menuBarHeightPx == 0: top center is unmasked, corners are masked black.
        let noBarDisplay = DisplayProfile(
            displayID: 7,
            uuid: "NO-BAR",
            localizedName: "No Bar",
            pixelWidth: 400,
            pixelHeight: 300,
            backingScaleFactor: 2.0,
            menuBarHeightPx: 0
        )
        let noBarOut = tempDir.appendingPathComponent("no_bar.png")
        _ = try WallpaperRenderer().render(sourceURL: sourceURL, for: noBarDisplay, to: noBarOut)
        let noBarBitmap = try loadBitmap(at: noBarOut)
        let topCenter = noBarBitmap.pixel(x: 200, y: 0)
        XCTAssertGreaterThan(topCenter.r, 210)
        for corner in [(0, 0), (399, 0), (0, 299), (399, 299)] {
            let px = noBarBitmap.pixel(x: corner.0, y: corner.1)
            XCTAssertEqual(px.r, 0)
            XCTAssertEqual(px.g, 0)
            XCTAssertEqual(px.b, 0)
        }

        // Clamped menuBarHeightPx >= height leaves a 1px content strip and does not fail.
        let clampedBarDisplay = DisplayProfile(
            displayID: 8,
            uuid: "CLAMPED-BAR",
            localizedName: "Clamped Bar",
            pixelWidth: 200,
            pixelHeight: 100,
            backingScaleFactor: 2.0,
            menuBarHeightPx: 150
        )
        let clampedOut = tempDir.appendingPathComponent("clamped_bar.png")
        let clampedResult = try WallpaperRenderer().render(sourceURL: sourceURL, for: clampedBarDisplay, to: clampedOut)
        XCTAssertEqual(clampedResult.pixelWidth, 200)
        XCTAssertEqual(clampedResult.pixelHeight, 100)
        let clampedBitmap = try loadBitmap(at: clampedOut)
        for y in [0, 50, 98] {
            let px = clampedBitmap.pixel(x: 100, y: y)
            XCTAssertEqual(px.r, 0)
            XCTAssertEqual(px.g, 0)
            XCTAssertEqual(px.b, 0)
        }

        // Tiny canvas clamps huge corner radius cleanly.
        let tinyDisplay = DisplayProfile(
            displayID: 9,
            uuid: "TINY",
            localizedName: "Tiny",
            pixelWidth: 10,
            pixelHeight: 10,
            backingScaleFactor: 2.0,
            menuBarHeightPx: 2
        )
        let tinyOut = tempDir.appendingPathComponent("tiny.png")
        let tinyRenderer = WallpaperRenderer(cornerRadiusPoints: 100)
        let tinyResult = try tinyRenderer.render(sourceURL: sourceURL, for: tinyDisplay, to: tinyOut)
        XCTAssertEqual(tinyResult.pixelWidth, 10)
        XCTAssertEqual(tinyResult.pixelHeight, 10)
        let tinyBitmap = try loadBitmap(at: tinyOut)
        let tinyCenter = tinyBitmap.pixel(x: 5, y: 6)
        XCTAssertGreaterThan(tinyCenter.r, 180)

        // Non-finite backing scale factor falls back cleanly without producing NaN corner paths.
        let nonFiniteScaleDisplay = DisplayProfile(
            displayID: 12,
            uuid: "NONFINITE",
            localizedName: "NonFinite",
            pixelWidth: 200,
            pixelHeight: 150,
            backingScaleFactor: .nan,
            menuBarHeightPx: 20
        )
        let nonFiniteOut = tempDir.appendingPathComponent("nonfinite.png")
        let nonFiniteResult = try WallpaperRenderer().render(sourceURL: sourceURL, for: nonFiniteScaleDisplay, to: nonFiniteOut)
        XCTAssertEqual(nonFiniteResult.pixelWidth, 200)
        XCTAssertEqual(nonFiniteResult.pixelHeight, 150)
    }

    func testAtomicOverwriteAndConcurrentRendersToSameDestination() async throws {
        let sourceURL = tempDir.appendingPathComponent("source.png")
        try makeSolidImage(width: 200, height: 150, r: 230, g: 30, b: 40, to: sourceURL)

        let outputDir = tempDir.appendingPathComponent("out", isDirectory: true)
        try FileManager.default.createDirectory(at: outputDir, withIntermediateDirectories: true)
        let outputURL = outputDir.appendingPathComponent("shared.png")
        try Data("existing stale content".utf8).write(to: outputURL)

        let display = DisplayProfile(
            displayID: 10,
            uuid: "ATOMIC",
            localizedName: "Atomic",
            pixelWidth: 200,
            pixelHeight: 150,
            backingScaleFactor: 2.0,
            menuBarHeightPx: 20
        )
        let renderer = WallpaperRenderer()

        _ = try renderer.render(sourceURL: sourceURL, for: display, to: outputURL)
        let overwrittenCenter = try loadBitmap(at: outputURL).pixel(x: 100, y: 85)
        XCTAssertGreaterThan(overwrittenCenter.r, 200)

        let results: [RenderResult] = try await withThrowingTaskGroup(of: RenderResult.self) { group in
            for _ in 0..<6 {
                group.addTask {
                    try renderer.render(sourceURL: sourceURL, for: display, to: outputURL)
                }
            }
            var collected: [RenderResult] = []
            for try await res in group {
                collected.append(res)
            }
            return collected
        }

        XCTAssertEqual(results.count, 6)
        for res in results {
            XCTAssertEqual(res.pixelWidth, 200)
            XCTAssertEqual(res.pixelHeight, 150)
        }

        let finalBitmap = try loadBitmap(at: outputURL)
        XCTAssertEqual(finalBitmap.width, 200)
        XCTAssertEqual(finalBitmap.height, 150)

        let dirContents = try FileManager.default.contentsOfDirectory(
            at: outputDir,
            includingPropertiesForKeys: nil
        )
        XCTAssertEqual(dirContents.map(\.lastPathComponent), ["shared.png"])
    }

    func testRenderThrowsUnreadableSourceForMissingAndCorruptInput() throws {
        let display = DisplayProfile(
            displayID: 11,
            uuid: "ERR",
            localizedName: "Err",
            pixelWidth: 200,
            pixelHeight: 150,
            backingScaleFactor: 2.0,
            menuBarHeightPx: 20
        )
        let renderer = WallpaperRenderer()
        let outputURL = tempDir.appendingPathComponent("out.png")

        let missingURL = tempDir.appendingPathComponent("does-not-exist.png")
        XCTAssertThrowsError(try renderer.render(sourceURL: missingURL, for: display, to: outputURL)) { error in
            XCTAssertEqual(error as? WallpaperRendererError, .unreadableSource(missingURL))
        }

        let corruptURL = tempDir.appendingPathComponent("corrupt.png")
        try Data("not an image".utf8).write(to: corruptURL)
        XCTAssertThrowsError(try renderer.render(sourceURL: corruptURL, for: display, to: outputURL)) { error in
            XCTAssertEqual(error as? WallpaperRendererError, .unreadableSource(corruptURL))
        }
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

    private func makeSolidCGImage(
        width: Int,
        height: Int,
        r: UInt8,
        g: UInt8,
        b: UInt8,
        colorSpaceName: CFString = CGColorSpace.sRGB
    ) throws -> CGImage {
        let space = try XCTUnwrap(CGColorSpace(name: colorSpaceName))
        let ctx = try XCTUnwrap(
            CGContext(
                data: nil,
                width: width,
                height: height,
                bitsPerComponent: 8,
                bytesPerRow: width * 4,
                space: space,
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
            )
        )

        let color = try XCTUnwrap(
            CGColor(
                colorSpace: space,
                components: [CGFloat(r) / 255.0, CGFloat(g) / 255.0, CGFloat(b) / 255.0, 1.0]
            )
        )
        ctx.setFillColor(color)
        ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))

        return try XCTUnwrap(ctx.makeImage())
    }

    private func makeSolidImage(
        width: Int,
        height: Int,
        r: UInt8,
        g: UInt8,
        b: UInt8,
        to url: URL,
        uti: CFString = UTType.png.identifier as CFString,
        orientation: Int? = nil,
        colorSpaceName: CFString = CGColorSpace.sRGB
    ) throws {
        let cgImage = try makeSolidCGImage(
            width: width,
            height: height,
            r: r,
            g: g,
            b: b,
            colorSpaceName: colorSpaceName
        )
        try writeImage(cgImage, to: url, uti: uti, orientation: orientation)
    }

    private func makeCroppableQuadrantImage(to url: URL) throws {
        let space = try XCTUnwrap(CGColorSpace(name: CGColorSpace.sRGB))
        let ctx = try XCTUnwrap(
            CGContext(
                data: nil,
                width: 1200,
                height: 400,
                bitsPerComponent: 8,
                bytesPerRow: 1200 * 4,
                space: space,
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
            )
        )

        // Left cropped strip: Magenta.
        ctx.setFillColor(red: 220 / 255.0, green: 20 / 255.0, blue: 220 / 255.0, alpha: 1)
        ctx.fill(CGRect(x: 0, y: 0, width: 400, height: 400))

        // Right cropped strip: Cyan.
        ctx.setFillColor(red: 20 / 255.0, green: 220 / 255.0, blue: 220 / 255.0, alpha: 1)
        ctx.fill(CGRect(x: 800, y: 0, width: 400, height: 400))

        // Center 400x400 quadrants (Quartz y = 0 is bottom, y = 200 is top half).
        ctx.setFillColor(red: 240 / 255.0, green: 20 / 255.0, blue: 20 / 255.0, alpha: 1)
        ctx.fill(CGRect(x: 400, y: 200, width: 200, height: 200))

        ctx.setFillColor(red: 20 / 255.0, green: 220 / 255.0, blue: 20 / 255.0, alpha: 1)
        ctx.fill(CGRect(x: 600, y: 200, width: 200, height: 200))

        ctx.setFillColor(red: 20 / 255.0, green: 40 / 255.0, blue: 240 / 255.0, alpha: 1)
        ctx.fill(CGRect(x: 400, y: 0, width: 200, height: 200))

        ctx.setFillColor(red: 240 / 255.0, green: 220 / 255.0, blue: 20 / 255.0, alpha: 1)
        ctx.fill(CGRect(x: 600, y: 0, width: 200, height: 200))

        let cgImage = try XCTUnwrap(ctx.makeImage())
        try writeImage(cgImage, to: url, uti: UTType.png.identifier as CFString)
    }

    private func makeFourQuadrantImage(
        width: Int,
        height: Int,
        to url: URL,
        uti: CFString,
        orientation: Int? = nil,
        tiffOrientationOnly: Int? = nil
    ) throws {
        let space = try XCTUnwrap(CGColorSpace(name: CGColorSpace.sRGB))
        let ctx = try XCTUnwrap(
            CGContext(
                data: nil,
                width: width,
                height: height,
                bitsPerComponent: 8,
                bytesPerRow: width * 4,
                space: space,
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
            )
        )

        let halfW = width / 2
        let halfH = height / 2

        // Raw Top-Left: Red.
        ctx.setFillColor(red: 240 / 255.0, green: 20 / 255.0, blue: 20 / 255.0, alpha: 1)
        ctx.fill(CGRect(x: 0, y: halfH, width: halfW, height: halfH))

        // Raw Top-Right: Green.
        ctx.setFillColor(red: 20 / 255.0, green: 220 / 255.0, blue: 20 / 255.0, alpha: 1)
        ctx.fill(CGRect(x: halfW, y: halfH, width: halfW, height: halfH))

        // Raw Bottom-Left: Blue.
        ctx.setFillColor(red: 20 / 255.0, green: 40 / 255.0, blue: 240 / 255.0, alpha: 1)
        ctx.fill(CGRect(x: 0, y: 0, width: halfW, height: halfH))

        // Raw Bottom-Right: Yellow.
        ctx.setFillColor(red: 240 / 255.0, green: 220 / 255.0, blue: 20 / 255.0, alpha: 1)
        ctx.fill(CGRect(x: halfW, y: 0, width: halfW, height: halfH))

        let cgImage = try XCTUnwrap(ctx.makeImage())
        try writeImage(
            cgImage,
            to: url,
            uti: uti,
            orientation: orientation,
            tiffOrientationOnly: tiffOrientationOnly
        )
    }

    private func makeFloatExtendedImage(
        width: Int,
        height: Int,
        colorSpaceName: CFString,
        to url: URL
    ) throws {
        let space = try XCTUnwrap(CGColorSpace(name: colorSpaceName))
        let bitmapInfo = CGImageAlphaInfo.premultipliedLast.rawValue
            | CGBitmapInfo.floatComponents.rawValue
            | CGImageByteOrderInfo.order32Host.rawValue
        let ctx = try XCTUnwrap(
            CGContext(
                data: nil,
                width: width,
                height: height,
                bitsPerComponent: 32,
                bytesPerRow: width * 16,
                space: space,
                bitmapInfo: bitmapInfo
            )
        )
        let red = try XCTUnwrap(CGColor(colorSpace: space, components: [0.9, 0.1, 0.1, 1.0]))
        ctx.setFillColor(red)
        ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))

        let cgImage = try XCTUnwrap(ctx.makeImage())
        try writeImage(cgImage, to: url, uti: UTType.tiff.identifier as CFString)
    }

    private func makeGrayscaleImage(width: Int, height: Int, gray: CGFloat, to url: URL) throws {
        let space = try XCTUnwrap(CGColorSpace(name: CGColorSpace.genericGrayGamma2_2))
        let ctx = try XCTUnwrap(
            CGContext(
                data: nil,
                width: width,
                height: height,
                bitsPerComponent: 8,
                bytesPerRow: width,
                space: space,
                bitmapInfo: CGImageAlphaInfo.none.rawValue
            )
        )
        let color = try XCTUnwrap(CGColor(colorSpace: space, components: [gray, 1.0]))
        ctx.setFillColor(color)
        ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))

        let cgImage = try XCTUnwrap(ctx.makeImage())
        try writeImage(cgImage, to: url, uti: UTType.png.identifier as CFString)
    }

    private func makeCMYKImage(width: Int, height: Int, to url: URL) throws {
        let space = try XCTUnwrap(CGColorSpace(name: CGColorSpace.genericCMYK))
        let ctx = try XCTUnwrap(
            CGContext(
                data: nil,
                width: width,
                height: height,
                bitsPerComponent: 8,
                bytesPerRow: width * 4,
                space: space,
                bitmapInfo: CGImageAlphaInfo.none.rawValue
            )
        )
        let color = try XCTUnwrap(CGColor(colorSpace: space, components: [0.0, 1.0, 1.0, 0.0, 1.0]))
        ctx.setFillColor(color)
        ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))

        let cgImage = try XCTUnwrap(ctx.makeImage())
        try writeImage(cgImage, to: url, uti: UTType.tiff.identifier as CFString)
    }

    private func writeImage(
        _ cgImage: CGImage,
        to url: URL,
        uti: CFString,
        orientation: Int? = nil,
        tiffOrientationOnly: Int? = nil
    ) throws {
        let dest = try XCTUnwrap(CGImageDestinationCreateWithURL(url as CFURL, uti, 1, nil))
        var props: [CFString: Any] = [:]
        if let orientation {
            props[kCGImagePropertyOrientation] = orientation
        }
        if let tiffOrientationOnly {
            props[kCGImagePropertyTIFFDictionary] = [
                kCGImagePropertyTIFFOrientation: tiffOrientationOnly,
            ]
        }
        CGImageDestinationAddImage(dest, cgImage, props as CFDictionary)
        XCTAssertTrue(CGImageDestinationFinalize(dest))
    }

    private func loadCGImage(at url: URL) throws -> CGImage {
        let source = try XCTUnwrap(CGImageSourceCreateWithURL(url as CFURL, nil))
        return try XCTUnwrap(CGImageSourceCreateImageAtIndex(source, 0, nil))
    }

    private func loadBitmap(at url: URL) throws -> RGBABitmap {
        let image = try loadCGImage(at: url)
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
