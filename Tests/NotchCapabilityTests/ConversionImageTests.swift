import AppKit
import ImageIO
import PDFKit
import XCTest
@testable import NotchCapabilities

/// Real pictures, converted and then read back by ImageIO.
final class ConversionImageTests: ConversionTestCase {
    private static let types = ["png": "public.png", "jpeg": "public.jpeg", "webp": "org.webmproject.webp", "heic": "public.heic",
                                "avif": "public.avif", "tiff": "public.tiff"]

    func testAPictureConvertsToEveryTargetOffered() throws {
        let png = root.appendingPathComponent("picture.png")
        try PictureFixture.save([PictureFixture.quarters(width: 400, height: 300)], as: "public.png", to: png,
                                properties: [kCGImagePropertyDPIWidth: 144, kCGImagePropertyDPIHeight: 144])
        let targets = FileConversionCatalog.actions(for: png).filter { $0.tool == .image }.map(\.argument)
        XCTAssertTrue(Set(targets).isSuperset(of: ["jpeg", "webp", "tiff", "pdf", "svg"]), "\(targets)")

        for target in targets {
            guard let type = Self.types[target], target == "webp" || PictureFixture.canEncode(type) else { continue }
            let output = try convert(png, to: target)
            let source = try XCTUnwrap(CGImageSourceCreateWithURL(output as CFURL, nil))
            XCTAssertEqual(CGImageSourceGetType(source) as String?, Self.types[target], "the contents match the extension")
            let image = try PictureFixture.load(output)
            XCTAssertEqual([image.width, image.height], [400, 300], target)
            XCTAssertEqual(PictureFixture.corners(of: image), PictureFixture.uprightCorners, target)
            let red = PictureFixture.colour(of: image, x: 0.25, y: 0.25)
            XCTAssertGreaterThan(red.red, 245, target)
            XCTAssertLessThan(red.green + red.blue, 24, target)
        }
        let pdf = try XCTUnwrap(PDFDocument(url: try convert(png, to: "pdf")))
        XCTAssertEqual(pdf.pageCount, 1)
        XCTAssertEqual(pdf.page(at: 0)?.bounds(for: .mediaBox).size, CGSize(width: 200, height: 150), "144 dpi keeps its size on paper")
    }

    func testEveryOrientationTagComesOutUpright() throws {
        let upright = PictureFixture.quarters(width: 80, height: 60)
        for orientation in 1...8 {
            let tag = try XCTUnwrap(CGImagePropertyOrientation(rawValue: UInt32(orientation)))
            // Store the pixels the way a camera held at this angle would. The
            // mirrored and half-turn tags undo themselves; a quarter turn is
            // undone by the opposite one.
            let stored: CGImagePropertyOrientation = tag == .left ? .right : tag == .right ? .left : tag
            let context = CIContext()
            let pixels = CIImage(cgImage: upright).oriented(stored)
            let image = try XCTUnwrap(context.createCGImage(pixels, from: pixels.extent))
            let photo = root.appendingPathComponent("photo\(orientation).png")
            try PictureFixture.save([image], as: "public.png", to: photo, properties: [kCGImagePropertyOrientation: orientation])

            for target in ["jpeg", "webp"] {
                let result = try PictureFixture.load(try convert(photo, to: target))
                XCTAssertEqual([result.width, result.height], [80, 60], "orientation \(orientation)")
                XCTAssertEqual(PictureFixture.corners(of: result), PictureFixture.uprightCorners, "orientation \(orientation)")
            }
        }
    }

    func testTransparencySurvivesWhereItCanAndTurnsWhiteWhereItCannot() throws {
        let png = root.appendingPathComponent("glass.png")
        try PictureFixture.save([PictureFixture.quarters(width: 64, height: 64, alpha: 0.5)], as: "public.png", to: png)
        let webp = PictureFixture.colour(of: try PictureFixture.load(try convert(png, to: "webp")), x: 0.25, y: 0.25)
        XCTAssertEqual(webp.alpha, 128, accuracy: 3)
        XCTAssertEqual(webp.red, 128, accuracy: 6)
        let jpeg = PictureFixture.colour(of: try PictureFixture.load(try convert(png, to: "jpeg")), x: 0.25, y: 0.25)
        XCTAssertEqual(jpeg.alpha, 255)
        XCTAssertGreaterThan(jpeg.red, 245)
        XCTAssertEqual(jpeg.green, 128, accuracy: 8, "half red over white, not over black")
    }

    func testSVGEmbedHoldsTheOriginalBytesAndRenders() throws {
        let png = root.appendingPathComponent("picture.png")
        try PictureFixture.save([PictureFixture.quarters(width: 90, height: 70)], as: "public.png", to: png)
        let svg = try convert(png, to: "svg")
        let text = try String(contentsOf: svg, encoding: .utf8)
        XCTAssertTrue(text.contains(try Data(contentsOf: png).base64EncodedString()))
        XCTAssertTrue(try XMLDocument(contentsOf: svg).rootElement()?.attribute(forName: "viewBox")?.stringValue == "0 0 90 70")
        XCTAssertEqual(PictureFixture.corners(of: try VectorImage.rasterize(try VectorImage.load(svg))), PictureFixture.uprightCorners)
    }

    func testAVectorIsDrawnLargeEnoughToUse() throws {
        let svg = try write(##"<svg xmlns="http://www.w3.org/2000/svg" width="24" height="12"><rect width="24" height="12" fill="#f00"/></svg>"##, to: "icon.svg")
        let png = try PictureFixture.load(try convert(svg, to: "png"))
        XCTAssertEqual([png.width, png.height], [1024, 512])
        XCTAssertEqual(PictureFixture.name(of: png, x: 0.5, y: 0.5), "red")
        XCTAssertEqual(PDFDocument(url: try convert(svg, to: "pdf"))?.page(at: 0)?.bounds(for: .mediaBox).size, CGSize(width: 24, height: 12))
        XCTAssertFalse(FileConversionCatalog.actions(for: svg).contains { $0.argument == "svg" })
    }

    func testEveryPageOfATIFFReachesThePDFAndTheCompressedCopy() throws {
        let tiff = root.appendingPathComponent("contract.tiff")
        try PictureFixture.save((0..<3).map { PictureFixture.photo(width: 300 + $0, height: 200) }, as: "public.tiff", to: tiff)
        XCTAssertEqual(PDFDocument(url: try convert(tiff, to: "pdf"))?.pageCount, 3)
        let small = try convert(tiff, to: "normal")
        XCTAssertEqual(CGImageSourceGetCount(try XCTUnwrap(CGImageSourceCreateWithURL(small as CFURL, nil))), 3)
        XCTAssertLessThan(size(of: small), size(of: tiff))
    }

    // MARK: - Compress

    func testCompressingAPhotoKeepsItsFormatAndCapsItsSize() throws {
        let photo = PictureFixture.photo(width: 3000, height: 1500)
        let writable = ["jpg": "public.jpeg", "png": "public.png", "heic": "public.heic"]
        for (name, type) in writable.sorted(by: { $0.key < $1.key }) where PictureFixture.canEncode(type) {
            let url = root.appendingPathComponent("photo.\(name)")
            try PictureFixture.save([photo], as: type, to: url, properties: [kCGImageDestinationLossyCompressionQuality: 0.95])
            var last = size(of: url)
            for (mode, edge) in [("super", 2560), ("ultra", 1600)] {
                let output = try convert(url, to: mode)
                XCTAssertEqual(output.lastPathComponent, "photo-\(mode).\(name)")
                XCTAssertEqual(CGImageSourceGetType(try XCTUnwrap(CGImageSourceCreateWithURL(output as CFURL, nil))) as String?, type)
                let image = try PictureFixture.load(output)
                XCTAssertEqual([image.width, image.height], [edge, edge / 2], "\(name) \(mode)")
                XCTAssertLessThan(size(of: output), last, "\(name) \(mode)")
                last = size(of: output)
                let before = PictureFixture.colour(of: photo, x: 0.7, y: 0.3), after = PictureFixture.colour(of: image, x: 0.7, y: 0.3)
                XCTAssertEqual(before.red, after.red, accuracy: 24, "\(name) \(mode)")
                XCTAssertEqual(before.green, after.green, accuracy: 24, "\(name) \(mode)")
            }
        }
    }

    func testAPNGWithFewColoursShrinksWithoutChangingAPixel() throws {
        let png = root.appendingPathComponent("flat.png")
        let original = PictureFixture.quarters(width: 600, height: 400, alpha: 0.5)
        try PictureFixture.save([original], as: "public.png", to: png)
        let small = try PictureFixture.load(try convert(png, to: "normal"))
        XCTAssertEqual(small.colorSpace?.model == .indexed || small.bitsPerPixel <= 32, true)
        for (x, y) in [(0.1, 0.1), (0.9, 0.1), (0.1, 0.9), (0.9, 0.9), (0.49, 0.49)] {
            let before = PictureFixture.colour(of: original, x: x, y: y), after = PictureFixture.colour(of: small, x: x, y: y)
            XCTAssertEqual([before.red, before.green, before.blue, before.alpha], [after.red, after.green, after.blue, after.alpha])
        }
    }

    func testNormalNeverDegradesAPNGVisibly() throws {
        // A gradient no 256 colours can stand in for: "normal" must keep the
        // full colour, and says so if that saves nothing.
        let png = root.appendingPathComponent("gradient.png")
        let original = PictureFixture.photo(width: 512, height: 512)
        try PictureFixture.save([original], as: "public.png", to: png)
        let output = root.appendingPathComponent("out.png")
        try PNGCompressor.write(try PictureFixture.load(png), to: output, dotsPerInch: 144, allowsVisibleLoss: false, job: ConversionJob())
        let result = try PictureFixture.load(output)
        for step in 1..<20 {
            let point = Double(step) / 20
            let before = PictureFixture.colour(of: original, x: point, y: 1 - point), after = PictureFixture.colour(of: result, x: point, y: 1 - point)
            XCTAssertEqual([before.red, before.green, before.blue], [after.red, after.green, after.blue])
        }
        let values = CGImageSourceCopyPropertiesAtIndex(try XCTUnwrap(CGImageSourceCreateWithURL(output as CFURL, nil)), 0, nil) as? [CFString: Any]
        XCTAssertEqual(values?[kCGImagePropertyDPIWidth] as? Double ?? 0, 144, accuracy: 0.1)
    }

    func testAnImageThatWouldNotShrinkIsLeftAlone() throws {
        let jpeg = root.appendingPathComponent("small.jpg")
        try PictureFixture.save([PictureFixture.photo(width: 400, height: 300)], as: "public.jpeg", to: jpeg,
                                properties: [kCGImageDestinationLossyCompressionQuality: 0.2])
        let outcome = FileConversionService.execute(action: try action("normal", for: jpeg), input: jpeg)
        XCTAssertEqual(outcome.kind, .noChange)
        XCTAssertEqual(outcome.message, "Already well compressed")
        XCTAssertEqual(names(in: ""), ["small.jpg"])
    }

    func testAnAnimationIsNotFlattenedByCompressing() throws {
        let gif = root.appendingPathComponent("moving.gif")
        try PictureFixture.save([PictureFixture.quarters(width: 40, height: 40), PictureFixture.photo(width: 40, height: 40)], as: "com.compuserve.gif", to: gif)
        XCTAssertFalse(FileConversionCatalog.actions(for: gif).contains { $0.tool == .compress })
        // The same frames under another name get the reason instead.
        let disguised = root.appendingPathComponent("moving.png")
        try FileManager.default.copyItem(at: gif, to: disguised)
        XCTAssertEqual(FileConversionService.execute(action: try action("ultra", for: disguised), input: disguised).kind, .noChange)
    }

    // MARK: - Background

    func testBackgroundOptionsOnACutOutThatIsAlreadyTransparent() throws {
        let png = root.appendingPathComponent("logo.png")
        let context = CGContext(data: nil, width: 100, height: 100, bitsPerComponent: 8, bytesPerRow: 0,
                                space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        context.setFillColor(red: 1, green: 0, blue: 0, alpha: 1)
        context.fill(CGRect(x: 25, y: 25, width: 50, height: 50))
        try PictureFixture.save([context.makeImage()!], as: "public.png", to: png)

        XCTAssertEqual(FileConversionService.execute(action: try action("transparent", for: png), input: png).kind, .noChange)
        let white = try PictureFixture.load(try convert(png, to: "white"))
        XCTAssertEqual(PictureFixture.name(of: white, x: 0.05, y: 0.05), "white")
        XCTAssertEqual(PictureFixture.name(of: white, x: 0.5, y: 0.5), "red")
        XCTAssertEqual(names(in: "no-bg"), ["logo-white.png"])
    }

    func testVisionLeavesAPictureWithNoSubjectAlone() throws {
        let png = root.appendingPathComponent("wall.png")
        try PictureFixture.save([PictureFixture.photo(width: 320, height: 240)], as: "public.png", to: png)
        let outcome = FileConversionService.execute(action: try action("transparent", for: png), input: png)
        try XCTSkipIf(outcome.message.contains("couldn't look for a subject"), "Vision has no neural engine in this virtual machine")
        XCTAssertNotEqual(outcome.kind, .failure, outcome.message)
    }

    // MARK: - Bad input

    func testDamagedAndOversizedPicturesFailCleanly() throws {
        let photo = root.appendingPathComponent("photo.jpg")
        try PictureFixture.save([PictureFixture.photo(width: 800, height: 600)], as: "public.jpeg", to: photo)
        let half = try write(try Data(contentsOf: photo).prefix(size(of: photo) / 2), to: "half.jpg")
        let text = try write("not a picture", to: "text.png")
        // A PNG header claiming 60000 × 60000 pixels with nothing behind it.
        var huge = Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A])
        let body = Data("IHDR".utf8) + UInt32(60_000).bigEndianData + UInt32(60_000).bigEndianData + Data([8, 6, 0, 0, 0])
        huge += UInt32(13).bigEndianData + body + Data([0, 0, 0, 0]) + Data(count: 64)
        let bomb = try write(huge, to: "bomb.png")
        let svg = try write("<svg", to: "broken.svg")
        for (url, target) in [(half, "webp"), (text, "jpeg"), (bomb, "jpeg"), (text, "transparent"), (half, "ultra"), (svg, "png")] {
            let outcome = FileConversionService.execute(action: try action(target, for: url), input: url)
            XCTAssertEqual(outcome.kind, .failure, "\(url.lastPathComponent) to \(target)")
            XCTAssertTrue(["damaged", "large"].contains { outcome.message.contains($0) }, outcome.message)
        }
        XCTAssertFalse(names(in: "").contains("converted"))
    }

    func testNoCameraMetadataTravelsWithAConvertedPhoto() throws {
        let photo = root.appendingPathComponent("holiday.jpg")
        try PictureFixture.save([PictureFixture.photo(width: 200, height: 100)], as: "public.jpeg", to: photo, properties: [
            kCGImagePropertyGPSDictionary: [kCGImagePropertyGPSLatitude: 12.97, kCGImagePropertyGPSLatitudeRef: "N",
                                            kCGImagePropertyGPSLongitude: 77.59, kCGImagePropertyGPSLongitudeRef: "E"],
        ])
        func hasLocation(_ url: URL) -> Bool {
            let source = CGImageSourceCreateWithURL(url as CFURL, nil)!
            return (CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any])?[kCGImagePropertyGPSDictionary] != nil
        }
        XCTAssertTrue(hasLocation(photo))
        XCTAssertFalse(hasLocation(try convert(photo, to: "png")))
        XCTAssertFalse(hasLocation(try convert(photo, to: "ultra")))
    }
}
