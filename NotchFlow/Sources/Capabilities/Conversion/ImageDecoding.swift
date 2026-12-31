import AppKit
import CoreGraphics
import Foundation
import ImageIO

/// Opens an image for conversion: upright, standard dynamic range, and in a
/// colour space the encoders understand.
struct ImageDecoder {
    /// Above this the uncompressed pixels alone pass a gigabyte. A file that
    /// claims more is either a decompression bomb or beyond what a tray
    /// conversion should try.
    static let maximumPixels = 250_000_000

    let source: CGImageSource
    /// The picture to convert: the largest one in an icon file, else the first.
    let index: Int
    /// Pages of a multi-page TIFF or frames of an animation.
    let count: Int
    private let properties: [CFString: Any]

    init(url: URL) throws {
        let options = [kCGImageSourceShouldCache: false] as CFDictionary
        guard let source = CGImageSourceCreateWithURL(url as CFURL, options),
              CGImageSourceGetCount(source) > 0 else {
            throw ConversionError.failed("The image is damaged or in a format macOS can't read")
        }
        self.source = source
        count = CGImageSourceGetCount(source)

        // Only the entries of an icon file are the same picture at several
        // sizes; everywhere else the first image is the picture.
        let type = CGImageSourceGetType(source) as String? ?? ""
        let isIconFile = type == "com.microsoft.ico" || type == "com.apple.icns"
        var best = 0
        if isIconFile {
            best = (0..<min(count, 64)).max { Self.pixels(source, $0) < Self.pixels(source, $1) } ?? 0
        }
        index = best
        properties = CGImageSourceCopyPropertiesAtIndex(source, best, nil) as? [CFString: Any] ?? [:]
    }

    private static func pixels(_ source: CGImageSource, _ index: Int) -> Int {
        let values = CGImageSourceCopyPropertiesAtIndex(source, index, nil) as? [CFString: Any]
        let width = values?[kCGImagePropertyPixelWidth] as? Int ?? 0
        let height = values?[kCGImagePropertyPixelHeight] as? Int ?? 0
        return width.multipliedReportingOverflow(by: height).partialValue
    }

    /// Dots per inch, so a Retina screenshot keeps its point size when it
    /// changes format. Nil when the file does not say.
    var dotsPerInch: Double? {
        guard let value = properties[kCGImagePropertyDPIWidth] as? Double, value > 1, value < 10_000 else { return nil }
        return value
    }

    var typeIdentifier: String { CGImageSourceGetType(source) as String? ?? "" }

    /// The pixels of image `page`, rotated the way the camera held them and no
    /// larger than `maximumEdge` on the long side. Never enlarged.
    func image(page: Int? = nil, maximumEdge: Int? = nil) throws -> CGImage {
        let page = page ?? index
        let values = page == index
            ? properties
            : CGImageSourceCopyPropertiesAtIndex(source, page, nil) as? [CFString: Any] ?? [:]
        guard let width = values[kCGImagePropertyPixelWidth] as? Int,
              let height = values[kCGImagePropertyPixelHeight] as? Int, width > 0, height > 0 else {
            throw ConversionError.failed("The image is damaged or in a format macOS can't read")
        }
        let (area, overflow) = width.multipliedReportingOverflow(by: height)
        guard !overflow, area <= Self.maximumPixels else {
            throw ConversionError.failed("The image is too large to convert")
        }

        // Tone-map HDR to what a PNG or JPEG can hold; the default would clip.
        let options = [
            kCGImageSourceShouldCache: false,
            kCGImageSourceDecodeRequest: kCGImageSourceDecodeToSDR,
        ] as CFDictionary
        guard let decoded = CGImageSourceCreateImageAtIndex(source, page, options) else {
            throw ConversionError.failed("The image is damaged or in a format macOS can't read")
        }

        let orientation = (values[kCGImagePropertyOrientation] as? UInt32)
            .flatMap(CGImagePropertyOrientation.init) ?? .up
        let longEdge = max(decoded.width, decoded.height)
        let scale = maximumEdge.map { min(1, Double($0) / Double(longEdge)) } ?? 1
        let isUsable = orientation == .up && scale == 1 && Self.isPlainColour(decoded)
        let image = try isUsable ? decoded : Self.redraw(decoded, orientation: orientation, scale: scale)
        // Decoding is lazy, so the status is only meaningful once pixels were
        // asked for. A truncated file would otherwise convert to a half-grey
        // picture and be reported as a success.
        let hasPixels = !isUsable || image.dataProvider?.data != nil
        let status = CGImageSourceGetStatusAtIndex(source, page)
        guard hasPixels, status != .statusUnexpectedEOF, status != .statusInvalidData, status != .statusIncomplete else {
            throw ConversionError.failed("The image is damaged or incomplete")
        }
        return image
    }

    /// Gray, RGB and indexed images go to the encoders as they are. CMYK and
    /// Lab have no place in a PNG or WebP and are converted first.
    private static func isPlainColour(_ image: CGImage) -> Bool {
        switch image.colorSpace?.model {
        case .rgb, .monochrome, .indexed: return true
        default: return false
        }
    }

    private static func redraw(_ image: CGImage, orientation: CGImagePropertyOrientation, scale: Double) throws -> CGImage {
        let width = max(1, Int((Double(image.width) * scale).rounded()))
        let height = max(1, Int((Double(image.height) * scale).rounded()))
        let turned = orientation.rawValue >= 5
        let canvas = CGSize(width: turned ? height : width, height: turned ? width : height)
        let context = try bitmapContext(width: Int(canvas.width), height: Int(canvas.height),
                                        space: rgbSpace(of: image), opaque: !hasAlpha(image))
        context.interpolationQuality = .high
        context.concatenate(uprightTransform(orientation, canvas: canvas))
        context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        guard let result = context.makeImage() else {
            throw ConversionError.failed("Not enough memory to convert this image")
        }
        return result
    }

    /// Maps the stored pixels onto an upright canvas (Core Graphics
    /// coordinates, origin at the bottom left).
    static func uprightTransform(_ orientation: CGImagePropertyOrientation, canvas: CGSize) -> CGAffineTransform {
        let w = canvas.width, h = canvas.height
        switch orientation {
        case .up: return .identity
        case .upMirrored: return CGAffineTransform(a: -1, b: 0, c: 0, d: 1, tx: w, ty: 0)
        case .down: return CGAffineTransform(a: -1, b: 0, c: 0, d: -1, tx: w, ty: h)
        case .downMirrored: return CGAffineTransform(a: 1, b: 0, c: 0, d: -1, tx: 0, ty: h)
        case .leftMirrored: return CGAffineTransform(a: 0, b: -1, c: -1, d: 0, tx: w, ty: h)
        case .right: return CGAffineTransform(a: 0, b: -1, c: 1, d: 0, tx: 0, ty: h)
        case .rightMirrored: return CGAffineTransform(a: 0, b: 1, c: 1, d: 0, tx: 0, ty: 0)
        case .left: return CGAffineTransform(a: 0, b: 1, c: -1, d: 0, tx: w, ty: 0)
        }
    }

    // MARK: Shared bitmap helpers

    static let sRGB = CGColorSpace(name: CGColorSpace.sRGB)!

    /// The image's own colour space when it is an RGB one a profile can carry.
    static func rgbSpace(of image: CGImage) -> CGColorSpace {
        guard let space = image.colorSpace, space.model == .rgb, space.supportsOutput,
              !CGColorSpaceUsesExtendedRange(space), !CGColorSpaceUsesITUR_2100TF(space) else { return sRGB }
        return space
    }

    static func hasAlpha(_ image: CGImage) -> Bool {
        switch image.alphaInfo {
        case .none, .noneSkipFirst, .noneSkipLast: return false
        default: return true
        }
    }

    /// An 8-bit RGBA canvas, premultiplied (or with the fourth byte unused).
    static func bitmapContext(width: Int, height: Int, space: CGColorSpace, opaque: Bool) throws -> CGContext {
        let alpha: CGImageAlphaInfo = opaque ? .noneSkipLast : .premultipliedLast
        guard let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8,
                                      bytesPerRow: width * 4, space: space, bitmapInfo: alpha.rawValue) else {
            throw ConversionError.failed("Not enough memory to convert this image")
        }
        return context
    }

    /// The image drawn over a solid colour, for formats without transparency
    /// and for the white and black background options.
    static func flatten(_ image: CGImage, onto colour: CGColor) throws -> CGImage {
        let context = try bitmapContext(width: image.width, height: image.height, space: rgbSpace(of: image), opaque: true)
        let bounds = CGRect(x: 0, y: 0, width: image.width, height: image.height)
        context.setFillColor(colour)
        context.fill(bounds)
        context.draw(image, in: bounds)
        guard let result = context.makeImage() else {
            throw ConversionError.failed("Not enough memory to convert this image")
        }
        return result
    }
}

/// SVG input. macOS draws SVG through `NSImage`, which runs no scripts and
/// loads nothing the file points to.
enum VectorImage {
    /// An SVG written for a 24-point icon would convert to a 24-pixel picture.
    /// Vectors have no pixels to lose, so small ones are drawn larger.
    static let minimumEdge = 1024.0
    static let maximumEdge = 8192.0

    static func load(_ url: URL) throws -> NSImage {
        let size = (try? url.resourceValues(forKeys: [.fileSizeKey]))?.fileSize ?? 0
        guard size <= 64 * 1024 * 1024 else { throw ConversionError.failed("The image is too large to convert") }
        let data = try Data(contentsOf: url)
        guard let image = NSImage(data: data), image.isValid,
              image.size.width > 0, image.size.height > 0,
              image.size.width.isFinite, image.size.height.isFinite else {
            throw ConversionError.failed("The SVG is damaged or uses features macOS can't draw")
        }
        return image
    }

    static func rasterize(_ image: NSImage) throws -> CGImage {
        let longEdge = Double(max(image.size.width, image.size.height))
        let scale = min(max(longEdge, minimumEdge), maximumEdge) / longEdge
        let width = max(1, Int((Double(image.size.width) * scale).rounded()))
        let height = max(1, Int((Double(image.size.height) * scale).rounded()))
        let context = try ImageDecoder.bitmapContext(width: width, height: height, space: ImageDecoder.sRGB, opaque: false)
        draw(image, in: CGRect(x: 0, y: 0, width: width, height: height), context: context)
        guard let result = context.makeImage() else {
            throw ConversionError.failed("Not enough memory to convert this image")
        }
        return result
    }

    static func draw(_ image: NSImage, in rect: CGRect, context: CGContext) {
        let previous = NSGraphicsContext.current
        NSGraphicsContext.current = NSGraphicsContext(cgContext: context, flipped: false)
        image.draw(in: rect, from: .zero, operation: .sourceOver, fraction: 1)
        NSGraphicsContext.current = previous
    }
}
