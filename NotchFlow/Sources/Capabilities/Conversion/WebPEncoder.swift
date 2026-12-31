import Accelerate
import CoreGraphics
import Foundation
import NotchConversionLibraries

/// WebP output through the vendored libwebp. ImageIO reads WebP but has never
/// been able to write it.
enum WebPEncoder {
    /// A limit of the format itself, not of the encoder.
    static let maximumEdge = 16_383

    /// `quality` is libwebp's own 0...100 scale.
    static func write(_ image: CGImage, to output: URL, quality: Float, job: ConversionJob) throws {
        let width = image.width, height = image.height
        guard max(width, height) <= maximumEdge else {
            throw ConversionError.failed("WebP images can't be wider or taller than \(maximumEdge) pixels")
        }
        let opaque = !ImageDecoder.hasAlpha(image)
        // Converted to sRGB, because the file carries no colour profile.
        let context = try ImageDecoder.bitmapContext(width: width, height: height, space: ImageDecoder.sRGB, opaque: opaque)
        context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        guard let pixels = context.data else { throw ConversionError.failed("Not enough memory to convert this image") }
        let stride = context.bytesPerRow
        if !opaque {
            // WebP wants colour that is not multiplied by its alpha.
            var buffer = vImage_Buffer(data: pixels, height: vImagePixelCount(height),
                                       width: vImagePixelCount(width), rowBytes: stride)
            vImageUnpremultiplyData_RGBA8888(&buffer, &buffer, vImage_Flags(kvImageNoFlags))
        }
        try job.checkpoint()

        var config = WebPConfig()
        var picture = WebPPicture()
        guard WebPConfigInitInternal(&config, WEBP_PRESET_DEFAULT, quality, WEBP_ENCODER_ABI_VERSION) != 0,
              WebPPictureInitInternal(&picture, WEBP_ENCODER_ABI_VERSION) != 0 else {
            throw ConversionError.failed("Couldn't write the WebP image")
        }
        config.method = 4
        picture.width = Int32(width)
        picture.height = Int32(height)
        defer { WebPPictureFree(&picture) }

        let bytes = pixels.assumingMemoryBound(to: UInt8.self)
        let imported = opaque
            ? WebPPictureImportRGBX(&picture, bytes, Int32(stride))
            : WebPPictureImportRGBA(&picture, bytes, Int32(stride))
        guard imported != 0 else { throw ConversionError.failed("Not enough memory to convert this image") }

        var writer = WebPMemoryWriter()
        WebPMemoryWriterInit(&writer)
        defer { WebPMemoryWriterClear(&writer) }

        let encoded = withUnsafeMutablePointer(to: &writer) { writer -> Bool in
            picture.writer = { data, size, picture in WebPMemoryWrite(data, size, picture) }
            picture.custom_ptr = UnsafeMutableRawPointer(writer)
            picture.user_data = Unmanaged.passUnretained(job).toOpaque()
            // Returning 0 aborts the encode, which is how a cancel lands.
            picture.progress_hook = { percent, picture in
                guard let owner = picture?.pointee.user_data else { return 1 }
                let job = Unmanaged<ConversionJob>.fromOpaque(owner).takeUnretainedValue()
                job.report(Double(percent) / 100)
                return job.isCancelled ? 0 : 1
            }
            return WebPEncode(&config, &picture) != 0
        }
        try job.checkpoint()
        guard encoded, let memory = writer.mem else { throw ConversionError.failed("Couldn't write the WebP image") }
        try Data(bytesNoCopy: memory, count: writer.size, deallocator: .none).write(to: output)
    }
}
