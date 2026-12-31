import CoreGraphics
import CoreImage
import Foundation
import Vision

/// Cuts the subject out of a picture with Vision, the engine behind Preview's
/// own "Remove Background". Always writes a PNG the size of the original.
enum BackgroundRemover {
    static func remove(from input: URL, background: String, output: URL, job: ConversionJob) throws {
        let decoder = try ImageDecoder(url: input)
        let image = try decoder.image()
        try job.checkpoint()

        let cutOut: CGImage
        if ImageDecoder.hasAlpha(image), try hasClearPixels(image) {
            guard background != "transparent" else {
                throw ConversionError.noChange("The background is already transparent")
            }
            cutOut = image
        } else {
            cutOut = try cutOutSubjects(of: image, job: job)
        }
        try job.checkpoint()

        let finished: CGImage
        switch background {
        case "white": finished = try ImageDecoder.flatten(cutOut, onto: .white)
        case "black": finished = try ImageDecoder.flatten(cutOut, onto: .black)
        default: finished = cutOut
        }
        try ImageConverter.encode([finished], type: "public.png", to: output, dotsPerInch: decoder.dotsPerInch)
    }

    private static func cutOutSubjects(of image: CGImage, job: ConversionJob) throws -> CGImage {
        let handler = VNImageRequestHandler(cgImage: image, options: [:])
        let request = VNGenerateForegroundInstanceMaskRequest()
        let canceller = RequestCanceller(request: request)
        do {
            try job.onCancel({ canceller.cancel() }) { try handler.perform([request]) }
        } catch {
            try job.checkpoint()
            throw ConversionError.failed("macOS couldn't look for a subject in this picture")
        }
        guard let observation = request.results?.first, !observation.allInstances.isEmpty else {
            throw ConversionError.noChange("No clear subject to cut out")
        }
        // The mask is applied to the original pixels rather than taking Vision's
        // own cut-out, which drops the picture's colour profile.
        let mask = try observation.generateScaledMaskForImage(forInstances: observation.allInstances, from: handler)
        let picture = CIImage(cgImage: image)
        let blended = picture.applyingFilter("CIBlendWithMask", parameters: [
            kCIInputBackgroundImageKey: CIImage.empty(),
            kCIInputMaskImageKey: CIImage(cvPixelBuffer: mask, options: [.colorSpace: NSNull()]),
        ])
        let space = ImageDecoder.rgbSpace(of: image)
        guard let result = CIContext().createCGImage(blended, from: picture.extent, format: .RGBA8, colorSpace: space) else {
            throw ConversionError.failed("Not enough memory to convert this image")
        }
        return result
    }

    /// Whether any pixel is actually see-through; plenty of opaque PNGs carry
    /// an alpha channel they never use.
    private static func hasClearPixels(_ image: CGImage) throws -> Bool {
        let context = try ImageDecoder.bitmapContext(width: image.width, height: image.height,
                                                     space: ImageDecoder.sRGB, opaque: false)
        context.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
        guard let pixels = context.data?.assumingMemoryBound(to: UInt8.self) else { return false }
        for offset in stride(from: 3, to: image.width * image.height * 4, by: 4) where pixels[offset] < 250 { return true }
        return false
    }

    /// `VNRequest.cancel()` may be called from any thread; the type just does
    /// not say so.
    private final class RequestCanceller: @unchecked Sendable {
        private let request: VNRequest
        init(request: VNRequest) { self.request = request }
        func cancel() { request.cancel() }
    }
}
