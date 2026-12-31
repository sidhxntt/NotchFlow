import Accelerate
import AVFoundation
import Foundation

/// Video to animated GIF, in two passes over the clip: the first chooses one
/// palette for the whole thing, the second writes the frames against it.
///
/// ImageIO can write GIFs too, but it holds every frame in memory until the
/// end, picks a palette per frame (which shimmers) and stores each frame whole.
/// Here a frame is only the rectangle that changed, with unchanged pixels left
/// transparent, and a still stretch of a screen recording costs nothing.
enum GIFConverter {
    static let maximumWidth = 640.0
    static let maximumFrameRate = 15.0
    /// A longer GIF would be gigabytes nobody can open. It also stops a damaged
    /// file that claims to run for years.
    static let maximumDuration = 30.0 * 60

    static func convert(_ input: URL, output: URL, job: ConversionJob) throws {
        let media = try MediaInput.open(input, need: .video, job: job)
        guard let video = media.video else { return }
        guard media.duration <= maximumDuration else {
            throw ConversionError.failed("The video is too long for a GIF, which can run 30 minutes at most")
        }
        let scale = min(1, maximumWidth / video.displaySize.width)
        let width = max(1, Int((video.displaySize.width * scale).rounded()))
        let height = max(1, Int((video.displaySize.height * scale).rounded()))
        guard width <= Int(UInt16.max), height <= Int(UInt16.max) else {
            throw ConversionError.failed("The video is too large for a GIF")
        }
        let frameRate = min(video.peakFrameRate, maximumFrameRate)
        let frames = GIFFrameSource(media: media, video: video, width: width, height: height, frameRate: frameRate)

        var histogram = ColourHistogram()
        var previous = [UInt8](repeating: 0, count: width * height * 4)
        var isFirst = true
        try frames.forEach(job: job) { pixels, _, fraction in
            job.report(fraction * 0.45)
            // After the first frame only what moved is counted, so a small
            // moving subject still gets its colours.
            Self.count(pixels, against: &previous, includingUnchanged: isFirst, into: &histogram)
            isFirst = false
        }
        guard !isFirst else { throw ConversionError.failed("There are no frames in this video") }

        let palette = ColourPalette(histogram: histogram, limit: 255)
        let writer = try GIFWriter(output: output, width: width, height: height, palette: palette)
        var quantizer = OrderedDitherer(palette: palette, width: width, height: height)
        var indices = [UInt8](repeating: 0, count: width * height)
        try frames.forEach(job: job) { pixels, time, fraction in
            job.report(0.45 + fraction * 0.54)
            quantizer.map(pixels, into: &indices)
            try writer.add(indices, at: time)
        }
        try writer.finish(at: max(media.duration, 1 / frameRate))
    }

    private static func count(_ pixels: UnsafePointer<UInt8>, against previous: inout [UInt8],
                              includingUnchanged: Bool, into histogram: inout ColourHistogram) {
        previous.withUnsafeMutableBytes { old in
            pixels.withMemoryRebound(to: UInt32.self, capacity: old.count / 4) { new in
                let old = old.bindMemory(to: UInt32.self)
                var index = 0
                while index < old.count {
                    guard includingUnchanged || old[index] != new[index] else { index += 1; continue }
                    var end = index + 1
                    while end < old.count, includingUnchanged || old[end] != new[end] { end += 1 }
                    histogram.add(pixels + index * 4, pixels: end - index)
                    index = end
                }
                old.baseAddress!.update(from: new, count: old.count)
            }
        }
    }
}

/// The clip's frames, upright, scaled down with a proper filter and handed out
/// one at a time as RGBA.
private struct GIFFrameSource {
    let media: MediaInput
    let video: MediaInput.Video
    let width: Int
    let height: Int
    let frameRate: Double

    func forEach(job: ConversionJob, _ body: (UnsafePointer<UInt8>, Double, Double) throws -> Void) throws {
        let reader = try AVAssetReader(asset: media.asset)
        let full = MediaTranscoder.outputSize(video.displaySize, maximumEdge: nil)
        let source = VideoFrames.composedOutput(for: video, size: full, frameRate: frameRate,
                                                duration: media.duration, pixelFormat: kCVPixelFormatType_32BGRA)
        source.alwaysCopiesSampleData = false
        guard reader.canAdd(source) else { throw ConversionError.failed("macOS can't decode this video's format") }
        reader.add(source)
        guard reader.startReading() else {
            throw reader.error ?? ConversionError.failed("The file is damaged or in a format macOS can't read")
        }
        defer { reader.cancelReading() }

        let scaled = UnsafeMutablePointer<UInt8>.allocate(capacity: width * height * 4)
        defer { scaled.deallocate() }
        while let sample = source.copyNextSampleBuffer() {
            try job.checkpoint()
            guard let picture = CMSampleBufferGetImageBuffer(sample) else { continue }
            let time = CMSampleBufferGetPresentationTimeStamp(sample).seconds
            try scale(picture, into: scaled)
            try autoreleasepool { try body(scaled, time, media.duration > 0 ? min(time / media.duration, 1) : 0) }
        }
        try job.checkpoint()
        if reader.status == .failed {
            throw reader.error ?? ConversionError.failed("The file is damaged or in a format macOS can't read")
        }
    }

    private func scale(_ picture: CVImageBuffer, into target: UnsafeMutablePointer<UInt8>) throws {
        CVPixelBufferLockBaseAddress(picture, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(picture, .readOnly) }
        guard let base = CVPixelBufferGetBaseAddress(picture) else { throw ConversionError.failed("Not enough memory to convert this video") }
        var source = vImage_Buffer(data: base, height: vImagePixelCount(CVPixelBufferGetHeight(picture)),
                                   width: vImagePixelCount(CVPixelBufferGetWidth(picture)),
                                   rowBytes: CVPixelBufferGetBytesPerRow(picture))
        var result = vImage_Buffer(data: target, height: vImagePixelCount(height),
                                   width: vImagePixelCount(width), rowBytes: width * 4)
        guard vImageScale_ARGB8888(&source, &result, nil, vImage_Flags(kvImageHighQualityResampling)) == kvImageNoError else {
            throw ConversionError.failed("Not enough memory to convert this video")
        }
        var order: [UInt8] = [2, 1, 0, 3]
        vImagePermuteChannels_ARGB8888(&result, &result, &order, vImage_Flags(kvImageNoFlags))
        // The compositor's alpha is not meant for us.
        vImageOverwriteChannelsWithScalar_ARGB8888(255, &result, &result, 0x1, vImage_Flags(kvImageNoFlags))
    }
}

/// Ordered dithering. Error diffusion looks better on a still picture but
/// crawls from frame to frame; a fixed pattern keeps unchanged pixels
/// unchanged, which is also what makes the file small.
private struct OrderedDitherer {
    private var matcher: PaletteMatcher
    private let width: Int
    private let height: Int
    private static let strength: Float = 10
    private static let pattern: [Float] = {
        let bayer: [Float] = [
            0, 32, 8, 40, 2, 34, 10, 42, 48, 16, 56, 24, 50, 18, 58, 26,
            12, 44, 4, 36, 14, 46, 6, 38, 60, 28, 52, 20, 62, 30, 54, 22,
            3, 35, 11, 43, 1, 33, 9, 41, 51, 19, 59, 27, 49, 17, 57, 25,
            15, 47, 7, 39, 13, 45, 5, 37, 63, 31, 55, 23, 61, 29, 53, 21,
        ]
        return bayer.map { ($0 / 64 - 0.5) * strength }
    }()

    init(palette: ColourPalette, width: Int, height: Int) {
        matcher = PaletteMatcher(palette: palette, isOpaque: true)
        self.width = width
        self.height = height
    }

    mutating func map(_ pixels: UnsafePointer<UInt8>, into indices: inout [UInt8]) {
        let pattern = Self.pattern
        indices.withUnsafeMutableBufferPointer { indices in
            var pixel = pixels
            for y in 0..<height {
                for x in 0..<width {
                    let red = Float(pixel[0]), green = Float(pixel[1]), blue = Float(pixel[2])
                    var index = matcher.index(red: red, green: green, blue: blue, alpha: 255)
                    let miss = matcher.palette.colours[index] - SIMD4(red, green, blue, 255)
                    // A colour the palette holds stays flat.
                    if (miss * miss).sum() > 12 {
                        let shift = pattern[(y & 7) * 8 + (x & 7)]
                        index = matcher.index(red: min(max(red + shift, 0), 255),
                                              green: min(max(green + shift, 0), 255),
                                              blue: min(max(blue + shift, 0), 255), alpha: 255)
                    }
                    indices[y * width + x] = UInt8(index)
                    pixel += 4
                }
            }
        }
    }
}

/// The GIF89a container and its LZW compression.
final class GIFWriter {
    private struct Rectangle {
        var left: Int
        var top: Int
        var width: Int
        var height: Int
    }

    /// The palette holds 255 colours; the last number means "leave this pixel
    /// as it was".
    private static let unchanged: UInt8 = 255

    private let file: FileHandle
    private let width: Int
    private let height: Int
    private var shown: [UInt8] = []
    /// A frame waits here until the next one says how long it stayed up.
    private var pending: (rectangle: Rectangle, pixels: [UInt8], time: Double)?
    private var writtenHundredths = 0

    init(output: URL, width: Int, height: Int, palette: ColourPalette) throws {
        file = try FileHandle(creating: output)
        self.width = width
        self.height = height
        var header = Data("GIF89a".utf8)
        header += UInt16(width).littleEndianData + UInt16(height).littleEndianData + Data([0xF7, 0, 0])
        for index in 0..<256 {
            let colour = index < palette.colours.count ? palette.colours[index] : .zero
            for channel in 0..<3 { header.append(UInt8(min(max(colour[channel], 0), 255).rounded())) }
        }
        // Loop for ever.
        header += Data([0x21, 0xFF, 0x0B]) + Data("NETSCAPE2.0".utf8) + Data([0x03, 0x01, 0, 0, 0])
        try file.write(contentsOf: header)
    }

    func add(_ indices: [UInt8], at time: Double) throws {
        guard !shown.isEmpty else {
            shown = indices
            pending = (Rectangle(left: 0, top: 0, width: width, height: height), indices, time)
            return
        }
        guard let changed = changedRectangle(indices) else { return }
        try flush(until: time)
        var pixels = [UInt8](repeating: Self.unchanged, count: changed.width * changed.height)
        for y in 0..<changed.height {
            let row = (changed.top + y) * width + changed.left
            for x in 0..<changed.width where indices[row + x] != shown[row + x] {
                pixels[y * changed.width + x] = indices[row + x]
            }
        }
        shown = indices
        pending = (changed, pixels, time)
    }

    func finish(at time: Double) throws {
        try flush(until: time)
        try file.write(contentsOf: Data([0x3B]))
        try file.close()
    }

    private func changedRectangle(_ indices: [UInt8]) -> Rectangle? {
        indices.withUnsafeBufferPointer { new in
            shown.withUnsafeBufferPointer { old in
                var top = height, bottom = -1, left = width, right = -1
                for y in 0..<height {
                    let row = y * width
                    guard memcmp(new.baseAddress! + row, old.baseAddress! + row, width) != 0 else { continue }
                    top = min(top, y)
                    bottom = y
                    var x = 0
                    while x < left, new[row + x] == old[row + x] { x += 1 }
                    left = min(left, x)
                    x = width - 1
                    while x > right, new[row + x] == old[row + x] { x -= 1 }
                    right = max(right, x)
                }
                guard bottom >= 0 else { return nil }
                return Rectangle(left: left, top: top, width: right - left + 1, height: bottom - top + 1)
            }
        }
    }

    private func flush(until end: Double) throws {
        guard let frame = pending else { return }
        pending = nil
        // Rounded from the start of the clip, so 15 frames a second does not
        // drift: the delays come out as 7, 6, 7, 7… hundredths. Browsers slow
        // down anything under 2.
        let target = Int((min(end, 100_000) * 100).rounded())
        var delay = max(2, target - writtenHundredths)
        writtenHundredths += delay
        let first = min(delay, Int(UInt16.max))
        delay -= first
        try write(frame.rectangle, frame.pixels, delay: first)
        // A still held for over eleven minutes needs more than one delay.
        while delay > 0 {
            let part = min(delay, Int(UInt16.max))
            delay -= part
            try write(Rectangle(left: 0, top: 0, width: 1, height: 1), [Self.unchanged], delay: part)
        }
    }

    private func write(_ rectangle: Rectangle, _ pixels: [UInt8], delay: Int) throws {
        // Keep what is on screen, with one transparent colour.
        var block = Data([0x21, 0xF9, 0x04, 0x05]) + UInt16(delay).littleEndianData + Data([Self.unchanged, 0])
        block.append(0x2C)
        for value in [rectangle.left, rectangle.top, rectangle.width, rectangle.height] {
            block += UInt16(value).littleEndianData
        }
        block.append(0)
        block += LZW.compress(pixels)
        try file.write(contentsOf: block)
    }

    /// GIF's variable-width LZW, 8-bit pixels.
    private enum LZW {
        static func compress(_ pixels: [UInt8]) -> Data {
            let clear = 256, end = 257, limit = 4096
            // Open addressing over (prefix, byte) pairs.
            var keys = [Int32](repeating: -1, count: 1 << 14)
            var codes = [Int16](repeating: 0, count: 1 << 14)
            var next = 258
            var bits = 9
            var output = BitBlocks()
            output.append(clear, bits: bits)

            var prefix = Int(pixels[0])
            keys.withUnsafeMutableBufferPointer { keys in
                codes.withUnsafeMutableBufferPointer { codes in
                    pixels.withUnsafeBufferPointer { pixels in
                        for index in 1..<max(1, pixels.count) {
                            let byte = Int(pixels[index])
                            let key = Int32(prefix << 8 | byte)
                            var slot = (prefix << 4 ^ byte &* 0x9E5) & 0x3FFF
                            while keys[slot] != -1, keys[slot] != key { slot = (slot + 1) & 0x3FFF }
                            if keys[slot] == key { prefix = Int(codes[slot]); continue }

                            output.append(prefix, bits: bits)
                            if next < limit {
                                keys[slot] = key
                                codes[slot] = Int16(next)
                                if next == 1 << bits, bits < 12 { bits += 1 }
                                next += 1
                            } else {
                                output.append(clear, bits: bits)
                                keys.update(repeating: -1)
                                next = 258
                                bits = 9
                            }
                            prefix = byte
                        }
                    }
                }
            }
            output.append(prefix, bits: bits)
            if next == 1 << bits, bits < 12 { bits += 1 }
            output.append(end, bits: bits)
            return output.finished()
        }
    }

    /// Codes packed low bit first into GIF's 255-byte blocks.
    private struct BitBlocks {
        private var data = Data([8])
        private var block: [UInt8] = []
        private var buffer = 0
        private var held = 0

        mutating func append(_ code: Int, bits: Int) {
            buffer |= code << held
            held += bits
            while held >= 8 {
                push(UInt8(truncatingIfNeeded: buffer))
                buffer >>= 8
                held -= 8
            }
        }

        private mutating func push(_ byte: UInt8) {
            block.append(byte)
            if block.count == 255 { closeBlock() }
        }

        private mutating func closeBlock() {
            guard !block.isEmpty else { return }
            data.append(UInt8(block.count))
            data.append(contentsOf: block)
            block.removeAll(keepingCapacity: true)
        }

        mutating func finished() -> Data {
            if held > 0 { push(UInt8(truncatingIfNeeded: buffer)) }
            closeBlock()
            data.append(0)
            return data
        }
    }
}
