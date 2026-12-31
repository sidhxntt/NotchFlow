import AppKit
import CoreGraphics
import Foundation
import ImageIO

/// How hard "Compress" squeezes: normal is visually lossless at the original
/// size, super and ultra also cap the picture's long edge.
struct CompressionPreset {
    /// 0...100, on the scale JPEG tools have used for thirty years.
    let imageQuality: Int
    let imageMaximumEdge: Int?
    let videoMaximumEdge: Int?
    let maximumFrameRate: Double?
    let audioBitRate: Int

    static func named(_ name: String) -> CompressionPreset {
        switch name {
        case "super":
            return CompressionPreset(imageQuality: 70, imageMaximumEdge: 2560,
                                     videoMaximumEdge: 1920, maximumFrameRate: nil, audioBitRate: 96_000)
        case "ultra":
            return CompressionPreset(imageQuality: 55, imageMaximumEdge: 1600,
                                     videoMaximumEdge: 1280, maximumFrameRate: 30, audioBitRate: 64_000)
        default:
            return CompressionPreset(imageQuality: 85, imageMaximumEdge: nil,
                                     videoMaximumEdge: nil, maximumFrameRate: nil, audioBitRate: 128_000)
        }
    }

    /// ImageIO's quality scale is its own. These are the settings at which its
    /// JPEG quantisation tables match the standard ones for the same number.
    var imageIOQuality: Double {
        switch imageQuality {
        case 80...: return 0.58
        case 65...: return 0.43
        default: return 0.35
        }
    }

    /// Re-encoding always costs some quality, so a result that saves less than
    /// this is thrown away and the original stands.
    static let minimumSaving = 0.05

    static func requireSaving(from input: URL, to output: URL) throws {
        let before = try fileSize(input), after = try fileSize(output)
        guard before > 0, Double(after) <= Double(before) * (1 - minimumSaving) else {
            throw ConversionError.noChange("Already well compressed")
        }
    }

    private static func fileSize(_ url: URL) throws -> Int {
        try URL(fileURLWithPath: url.path).resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0
    }
}

/// Raster and vector images in, every format macOS (and libwebp) can write out.
enum ImageConverter {
    static let writable = Set(CGImageDestinationCopyTypeIdentifiers() as? [String] ?? [])
    static let readable = Set(CGImageSourceCopyTypeIdentifiers() as? [String] ?? [])

    static func convert(_ input: URL, to target: String, output: URL, job: ConversionJob) throws {
        if input.pathExtension.lowercased() == "svg" {
            try convertVector(input, to: target, output: output, job: job)
            return
        }
        let decoder = try ImageDecoder(url: input)
        switch target {
        case "pdf":
            try writePDF(decoder, to: output, job: job)
        case "svg":
            try embedInSVG(input, decoder: decoder, output: output, job: job)
        default:
            let image = try decoder.image()
            try job.checkpoint()
            try write(image, as: target, to: output, dotsPerInch: decoder.dotsPerInch, job: job)
        }
    }

    private static func convertVector(_ input: URL, to target: String, output: URL, job: ConversionJob) throws {
        let vector = try VectorImage.load(input)
        try job.checkpoint()
        if target == "pdf" {
            // Still vectors on the page, not a picture of them.
            var page = CGRect(origin: .zero, size: vector.size)
            guard let context = CGContext(output as CFURL, mediaBox: &page, nil) else { throw CocoaError(.fileWriteUnknown) }
            context.beginPDFPage(nil)
            VectorImage.draw(vector, in: page, context: context)
            context.endPDFPage()
            context.closePDF()
            return
        }
        try write(try VectorImage.rasterize(vector), as: target, to: output, dotsPerInch: nil, job: job)
    }

    static func write(_ image: CGImage, as target: String, to output: URL, dotsPerInch: Double?, job: ConversionJob) throws {
        switch target {
        case "png":
            try encode([image], type: "public.png", to: output, dotsPerInch: dotsPerInch)
        case "jpeg":
            // JPEG has no transparency. White is what the picture looked like
            // on a page; the encoder's own choice would be black.
            let opaque = ImageDecoder.hasAlpha(image) ? try ImageDecoder.flatten(image, onto: .white) : image
            try encode([opaque], type: "public.jpeg", to: output, quality: 0.7, dotsPerInch: dotsPerInch)
        case "webp":
            try WebPEncoder.write(image, to: output, quality: 90, job: job)
        case "heic":
            try encode([image], type: "public.heic", to: output, quality: 0.8, dotsPerInch: dotsPerInch)
        case "avif":
            try encode([image], type: "public.avif", to: output, quality: 0.8, dotsPerInch: dotsPerInch)
        case "tiff":
            try encode([image], type: "public.tiff", to: output, dotsPerInch: dotsPerInch,
                       tiffCompression: NSBitmapImageRep.TIFFCompression.lzw.rawValue)
        default:
            throw ConversionError.failed("Can't convert an image to \(target)")
        }
    }

    // MARK: Compress

    static func compress(_ input: URL, preset: CompressionPreset, output: URL, job: ConversionJob) throws {
        let decoder = try ImageDecoder(url: input)
        let type = decoder.typeIdentifier
        let isTIFF = type == "public.tiff"
        guard decoder.count == 1 || isTIFF || type == "public.heic" || type == "public.heif" else {
            throw ConversionError.noChange("Animated images can't be compressed without losing the animation")
        }
        if isTIFF {
            // Every page, or a scanned contract would come back one page long.
            let pages = try (0..<decoder.count).map { page -> CGImage in
                try job.checkpoint()
                return try decoder.image(page: page, maximumEdge: preset.imageMaximumEdge)
            }
            let hasAlpha = pages.contains(where: ImageDecoder.hasAlpha)
            try encode(pages, type: type, to: output, quality: preset.imageIOQuality, dotsPerInch: decoder.dotsPerInch,
                       tiffCompression: hasAlpha ? 5 : 7)
        } else {
            let image = try decoder.image(maximumEdge: preset.imageMaximumEdge)
            try job.checkpoint()
            let isResized = preset.imageMaximumEdge.map { max(image.width, image.height) >= $0 } ?? false
            let dotsPerInch = isResized ? nil : decoder.dotsPerInch
            switch type {
            case "public.png":
                try PNGCompressor.write(image, to: output, dotsPerInch: dotsPerInch,
                                        allowsVisibleLoss: preset.imageQuality < 80, job: job)
            case "org.webmproject.webp":
                try WebPEncoder.write(image, to: output, quality: Float(preset.imageQuality), job: job)
            case "public.jpeg", "public.heic", "public.avif":
                try encode([image], type: type, to: output, quality: preset.imageIOQuality, dotsPerInch: dotsPerInch)
            case "public.heif":
                try encode([image], type: "public.heic", to: output, quality: preset.imageIOQuality, dotsPerInch: dotsPerInch)
            default:
                throw ConversionError.failed("This image's contents don't match its file extension")
            }
        }
        try job.checkpoint()
        try CompressionPreset.requireSaving(from: input, to: output)
    }

    // MARK: ImageIO

    /// Writes through ImageIO. No camera metadata is copied: a converted photo
    /// does not carry the location it was taken at.
    static func encode(_ images: [CGImage], type: String, to output: URL, quality: Double? = nil,
                       dotsPerInch: Double? = nil, tiffCompression: UInt? = nil) throws {
        guard writable.contains(type),
              let destination = CGImageDestinationCreateWithURL(output as CFURL, type as CFString, images.count, nil) else {
            throw ConversionError.failed("Couldn't save the converted image")
        }
        var properties: [CFString: Any] = [:]
        if let quality { properties[kCGImageDestinationLossyCompressionQuality] = quality }
        if let dotsPerInch {
            properties[kCGImagePropertyDPIWidth] = dotsPerInch
            properties[kCGImagePropertyDPIHeight] = dotsPerInch
        }
        if let tiffCompression {
            properties[kCGImagePropertyTIFFDictionary] = [kCGImagePropertyTIFFCompression: tiffCompression]
        }
        for image in images { CGImageDestinationAddImage(destination, image, properties as CFDictionary) }
        guard CGImageDestinationFinalize(destination) else { throw writeFailure(output) }
    }

    /// ImageIO only says "no". The usual reason by far is a full disk.
    private static func writeFailure(_ output: URL) -> ConversionError {
        let folder = output.deletingLastPathComponent()
        let free = (try? folder.resourceValues(forKeys: [.volumeAvailableCapacityKey]))?.volumeAvailableCapacity
        if let free, free < 1024 * 1024 { return .failed("Not enough disk space") }
        return .failed("Couldn't save the converted image")
    }

    // MARK: PDF and SVG containers

    /// One page per image, at the size its own resolution says.
    private static func writePDF(_ decoder: ImageDecoder, to output: URL, job: ConversionJob) throws {
        guard let context = CGContext(output as CFURL, mediaBox: nil, nil) else { throw CocoaError(.fileWriteUnknown) }
        let isTIFF = decoder.typeIdentifier == "public.tiff"
        let pages = isTIFF ? Array(0..<decoder.count) : [decoder.index]
        let isLossless = ["public.png", "public.tiff", "com.microsoft.bmp", "com.compuserve.gif",
                          "com.microsoft.ico", "com.apple.icns"].contains(decoder.typeIdentifier)
        for (position, page) in pages.enumerated() {
            try job.checkpoint()
            job.report(Double(position) / Double(pages.count))
            let image = try decoder.image(page: page)
            let scale = 72 / (decoder.dotsPerInch ?? 72)
            var box = CGRect(x: 0, y: 0, width: Double(image.width) * scale, height: Double(image.height) * scale)
            let boxData = withUnsafeBytes(of: &box) { Data($0) }
            context.beginPDFPage([kCGPDFContextMediaBox: boxData] as CFDictionary)
            context.interpolationQuality = .high
            // A photo is stored as a JPEG inside the PDF; raw pixels would make
            // a 3 MB HEIC into a 40 MB document.
            context.draw(isLossless ? image : try jpegBacked(image), in: box)
            context.endPDFPage()
        }
        context.closePDF()
    }

    private static func jpegBacked(_ image: CGImage) throws -> CGImage {
        guard !ImageDecoder.hasAlpha(image) else { return image }
        let data = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(data, "public.jpeg" as CFString, 1, nil) else { return image }
        CGImageDestinationAddImage(destination, image, [kCGImageDestinationLossyCompressionQuality: 0.7] as CFDictionary)
        guard CGImageDestinationFinalize(destination),
              let provider = CGDataProvider(data: data),
              let result = CGImage(jpegDataProviderSource: provider, decode: nil, shouldInterpolate: true,
                                   intent: .defaultIntent) else { return image }
        return result
    }

    /// Wraps the pixels in an SVG that renders exactly like the original. It
    /// holds a picture, not editable paths, and the menu says "embedded".
    private static func embedInSVG(_ input: URL, decoder: ImageDecoder, output: URL, job: ConversionJob) throws {
        let image = try decoder.image()
        // A browser may or may not honour a rotation tag inside an SVG.
        let isUpright = decoder.isStoredUpright
        let type: String
        let pixels: Data
        if isUpright, decoder.typeIdentifier == "public.png" || decoder.typeIdentifier == "public.jpeg" {
            type = decoder.typeIdentifier == "public.png" ? "image/png" : "image/jpeg"
            pixels = try Data(contentsOf: input, options: .mappedIfSafe)
        } else {
            type = "image/png"
            let staged = try job.temporaryFile(extension: "png")
            try encode([image], type: "public.png", to: staged)
            pixels = try Data(contentsOf: staged, options: .mappedIfSafe)
        }
        try job.checkpoint()

        let file = try FileHandle(creating: output)
        let size = "width=\"\(image.width)\" height=\"\(image.height)\""
        try file.write(contentsOf: Data("""
        <svg xmlns="http://www.w3.org/2000/svg" xmlns:xlink="http://www.w3.org/1999/xlink" \
        viewBox="0 0 \(image.width) \(image.height)"><image \(size) xlink:href="data:\(type);base64,
        """.utf8))
        // A multiple of three, so the base64 of each block joins up.
        let block = 3 * 256 * 1024
        for start in stride(from: 0, to: pixels.count, by: block) {
            try job.checkpoint()
            job.report(Double(start) / Double(pixels.count))
            try file.write(contentsOf: pixels[start..<min(start + block, pixels.count)].base64EncodedData())
        }
        try file.write(contentsOf: Data("\"/></svg>\n".utf8))
        try file.close()
    }
}

extension ImageDecoder {
    /// Whether the stored pixels are already the way up they should be shown.
    var isStoredUpright: Bool {
        let values = CGImageSourceCopyPropertiesAtIndex(source, index, nil) as? [CFString: Any]
        return (values?[kCGImagePropertyOrientation] as? UInt32 ?? 1) == 1
    }
}
