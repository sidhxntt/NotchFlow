import AVFoundation
import CoreGraphics
import Foundation
import ImageIO
import XCTest
@testable import NotchCapabilities

/// A scratch folder per test, and files to convert made on the spot.
class ConversionTestCase: XCTestCase {
    private(set) var root: URL!

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory
            .appendingPathComponent("\(type(of: self))-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: root)
    }

    @nonobjc func write(_ text: String, to relative: String) throws -> URL { try write(Data(text.utf8), to: relative) }

    @nonobjc func write(_ data: Data, to relative: String) throws -> URL {
        let url = root.appendingPathComponent(relative)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try data.write(to: url)
        return url
    }

    /// The action the menu offers for this file, so nothing is tested that a
    /// user could not pick.
    func action(_ argument: String, for url: URL, file: StaticString = #filePath, line: UInt = #line) throws -> FileConversionAction {
        try XCTUnwrap(FileConversionCatalog.actions(for: url).first { $0.argument == argument },
                      "\(argument) is not offered for \(url.lastPathComponent)", file: file, line: line)
    }

    /// Converts and returns the one file that came out.
    func convert(_ url: URL, to argument: String, file: StaticString = #filePath, line: UInt = #line) throws -> URL {
        let outcome = FileConversionService.execute(action: try action(argument, for: url, file: file, line: line), input: url)
        XCTAssertEqual(outcome.kind, .success, outcome.message, file: file, line: line)
        let output = try XCTUnwrap(outcome.outputs.first, outcome.message, file: file, line: line)
        XCTAssertGreaterThan(size(of: output), 0, file: file, line: line)
        return output
    }

    func size(of url: URL) -> Int {
        (try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? Int) ?? 0
    }

    func names(in relative: String) -> [String] {
        ((try? FileManager.default.contentsOfDirectory(atPath: root.appendingPathComponent(relative).path)) ?? []).sorted()
    }

    /// Runs a tool that ships with macOS as a second opinion on an output.
    @discardableResult
    func run(_ tool: String, _ arguments: [String]) throws -> String {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: tool)
        process.arguments = arguments
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = pipe
        try process.run()
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        let text = String(decoding: data, as: UTF8.self)
        XCTAssertEqual(process.terminationStatus, 0, "\(tool): \(text)")
        return text
    }
}

// MARK: - Pictures

enum PictureFixture {
    typealias RGB = (red: Int, green: Int, blue: Int)

    /// Red, green, blue and yellow quarters (top left, top right, bottom left,
    /// bottom right), so any rotation or mirroring shows.
    static func quarters(width: Int, height: Int, alpha: CGFloat = 1) -> CGImage {
        let info = CGImageAlphaInfo.premultipliedLast.rawValue
        let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                                space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: info)!
        paintQuarters(context, width: width, height: height, alpha: alpha)
        return context.makeImage()!
    }

    static func paintQuarters(_ context: CGContext, width: Int, height: Int, alpha: CGFloat = 1) {
        let w = CGFloat(width) / 2, h = CGFloat(height) / 2
        context.setFillColor(red: 1, green: 0, blue: 0, alpha: alpha)
        context.fill(CGRect(x: 0, y: h, width: w, height: h))
        context.setFillColor(red: 0, green: 1, blue: 0, alpha: alpha)
        context.fill(CGRect(x: w, y: h, width: w, height: h))
        context.setFillColor(red: 0, green: 0, blue: 1, alpha: alpha)
        context.fill(CGRect(x: 0, y: 0, width: w, height: h))
        context.setFillColor(red: 1, green: 1, blue: 0, alpha: alpha)
        context.fill(CGRect(x: w, y: 0, width: w, height: h))
    }

    /// Smooth gradients with fine noise: many colours, like a photo.
    static func photo(width: Int, height: Int) -> CGImage {
        var pixels = [UInt8](repeating: 255, count: width * height * 4)
        var noise: UInt32 = 1
        for y in 0..<height {
            for x in 0..<width {
                noise = noise &* 1_664_525 &+ 1_013_904_223
                let grain = Int(noise >> 28)
                let offset = (y * width + x) * 4
                pixels[offset] = UInt8(min(255, x * 240 / width + grain))
                pixels[offset + 1] = UInt8(min(255, y * 240 / height + grain))
                pixels[offset + 2] = UInt8(min(255, (x + y) * 240 / (width + height) + grain))
            }
        }
        let provider = CGDataProvider(data: Data(pixels) as CFData)!
        return CGImage(width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: width * 4,
                       space: CGColorSpace(name: CGColorSpace.sRGB)!,
                       bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipLast.rawValue),
                       provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent)!
    }

    static func save(_ images: [CGImage], as type: String, to url: URL, properties: [CFString: Any] = [:]) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let destination = try XCTUnwrap(CGImageDestinationCreateWithURL(url as CFURL, type as CFString, images.count, nil))
        for image in images { CGImageDestinationAddImage(destination, image, properties as CFDictionary) }
        XCTAssertTrue(CGImageDestinationFinalize(destination))
    }

    /// Whether this machine really can write a format it lists. A virtual
    /// machine names HEIC without having the hardware encoder behind it.
    static func canEncode(_ type: String) -> Bool {
        guard let destination = CGImageDestinationCreateWithData(NSMutableData(), type as CFString, 1, nil) else { return false }
        CGImageDestinationAddImage(destination, quarters(width: 64, height: 64), nil)
        return CGImageDestinationFinalize(destination)
    }

    static func load(_ url: URL, frame: Int = 0) throws -> CGImage {
        let source = try XCTUnwrap(CGImageSourceCreateWithURL(url as CFURL, nil))
        return try XCTUnwrap(CGImageSourceCreateImageAtIndex(source, frame, nil))
    }

    /// The colour at a point given as fractions from the top left, with alpha.
    static func colour(of image: CGImage, x: Double, y: Double) -> (red: Int, green: Int, blue: Int, alpha: Int) {
        var pixel = [UInt8](repeating: 0, count: 4)
        let context = CGContext(data: &pixel, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 4,
                                space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        context.interpolationQuality = .none
        let left = -Double(image.width) * x + 0.5
        let bottom = -Double(image.height) * (1 - y) + 0.5
        context.draw(image, in: CGRect(x: left, y: bottom, width: Double(image.width), height: Double(image.height)))
        return (Int(pixel[0]), Int(pixel[1]), Int(pixel[2]), Int(pixel[3]))
    }

    /// Which of the four fixture colours a point shows.
    static func name(of image: CGImage, x: Double, y: Double) -> String {
        let colour = colour(of: image, x: x, y: y)
        switch (colour.red > 128, colour.green > 128, colour.blue > 128) {
        case (true, false, false): return "red"
        case (false, true, false): return "green"
        case (false, false, true): return "blue"
        case (true, true, false): return "yellow"
        case (true, true, true): return "white"
        default: return "other"
        }
    }

    static func corners(of image: CGImage) -> [String] {
        [name(of: image, x: 0.25, y: 0.25), name(of: image, x: 0.75, y: 0.25),
         name(of: image, x: 0.25, y: 0.75), name(of: image, x: 0.75, y: 0.75)]
    }

    static let uprightCorners = ["red", "green", "blue", "yellow"]
}

// MARK: - Sound and video

enum MediaFixture {
    /// A sine wave as a 16-bit WAV.
    static func tone(_ url: URL, seconds: Double, frequency: Double = 440, sampleRate: Double = 44_100, channels: Int = 2) throws {
        let frames = Int(seconds * sampleRate)
        var samples: [Int16] = []
        samples.reserveCapacity(frames * channels)
        for frame in 0..<frames {
            let value = Int16(sin(2 * Double.pi * frequency * Double(frame) / sampleRate) * 12_000)
            for _ in 0..<channels { samples.append(value) }
        }
        let bytes = samples.withUnsafeBytes { Data($0) }
        let format = try AudioFormat.linear(sampleRate: sampleRate, channels: channels, bits: 16, isFloat: false)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try (WAVHeader.data(for: format, byteCount: bytes.count) + bytes).write(to: url)
    }

    /// Decodes with Core Audio and measures the sound: length, loudness and the
    /// pitch from its zero crossings.
    static func measure(_ url: URL) throws -> (seconds: Double, level: Double, frequency: Double, channels: Int) {
        let file = try AVAudioFile(forReading: url)
        let format = file.processingFormat
        let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(file.length)))
        try file.read(into: buffer)
        let samples = UnsafeBufferPointer(start: buffer.floatChannelData![0], count: Int(buffer.frameLength))
        // The middle half, clear of encoder delay and padding.
        let middle = samples[samples.count / 4..<samples.count * 3 / 4]
        var energy = 0.0, crossings = 0
        var previous: Float = 0
        for sample in middle {
            energy += Double(sample * sample)
            if previous < 0, sample >= 0 { crossings += 1 }
            previous = sample
        }
        let seconds = Double(middle.count) / format.sampleRate
        return (Double(samples.count) / format.sampleRate, (energy / Double(middle.count)).squareRoot(),
                Double(crossings) / seconds, Int(format.channelCount))
    }

    /// A clip of the four coloured quarters with a white square crossing it, the
    /// shape of a screen recording: H.264 in a QuickTime file, AAC if there is
    /// sound.
    static func video(_ url: URL, width: Int, height: Int, seconds: Double, frameRate: Int = 30, hasSound: Bool,
                      transform: CGAffineTransform = .identity) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let writer = try AVAssetWriter(outputURL: url, fileType: .mov)
        let picture = AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: AVVideoCodecType.h264, AVVideoWidthKey: width, AVVideoHeightKey: height,
            AVVideoColorPropertiesKey: [AVVideoColorPrimariesKey: AVVideoColorPrimaries_ITU_R_709_2,
                                        AVVideoTransferFunctionKey: AVVideoTransferFunction_ITU_R_709_2,
                                        AVVideoYCbCrMatrixKey: AVVideoYCbCrMatrix_ITU_R_709_2],
        ])
        picture.transform = transform
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: picture, sourcePixelBufferAttributes: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
            kCVPixelBufferWidthKey as String: width, kCVPixelBufferHeightKey as String: height,
        ])
        writer.add(picture)
        let sound = hasSound ? AVAssetWriterInput(mediaType: .audio, outputSettings: [
            AVFormatIDKey: kAudioFormatMPEG4AAC, AVSampleRateKey: 48_000, AVNumberOfChannelsKey: 2, AVEncoderBitRateKey: 128_000,
        ]) : nil
        if let sound { writer.add(sound) }
        XCTAssertTrue(writer.startWriting())
        writer.startSession(atSourceTime: .zero)

        let count = Int(seconds * Double(frameRate))
        let soundFrames = Int(seconds * 48_000)
        var written = 0
        // The writer takes picture and sound in step and refuses more of one
        // until it has the other, so whichever it wants is what it gets.
        func feedSound() throws {
            while let sound, written < soundFrames, sound.isReadyForMoreMediaData {
                XCTAssertTrue(sound.append(try toneBuffer(from: written, count: min(4800, soundFrames - written))))
                written += 4800
                if written >= soundFrames { sound.markAsFinished() }
            }
        }
        for frame in 0..<count {
            try feedSound()
            while !picture.isReadyForMoreMediaData {
                try feedSound()
                usleep(1000)
            }
            var buffer: CVPixelBuffer?
            CVPixelBufferPoolCreatePixelBuffer(nil, try XCTUnwrap(adaptor.pixelBufferPool), &buffer)
            let pixels = try XCTUnwrap(buffer)
            paint(pixels, progress: Double(frame) / Double(count))
            XCTAssertTrue(adaptor.append(pixels, withPresentationTime: CMTime(value: CMTimeValue(frame), timescale: CMTimeScale(frameRate))))
        }
        picture.markAsFinished()
        while hasSound, written < soundFrames {
            try feedSound()
            usleep(1000)
        }
        let done = DispatchSemaphore(value: 0)
        writer.finishWriting { done.signal() }
        done.wait()
        XCTAssertEqual(writer.status, .completed, "\(String(describing: writer.error))")
    }

    private static func paint(_ buffer: CVPixelBuffer, progress: Double) {
        CVPixelBufferLockBaseAddress(buffer, [])
        defer { CVPixelBufferUnlockBaseAddress(buffer, []) }
        let width = CVPixelBufferGetWidth(buffer), height = CVPixelBufferGetHeight(buffer)
        let info = CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue
        let context = CGContext(data: CVPixelBufferGetBaseAddress(buffer), width: width, height: height, bitsPerComponent: 8,
                                bytesPerRow: CVPixelBufferGetBytesPerRow(buffer), space: CGColorSpace(name: CGColorSpace.itur_709)!,
                                bitmapInfo: info)!
        PictureFixture.paintQuarters(context, width: width, height: height)
        context.setFillColor(red: 1, green: 1, blue: 1, alpha: 1)
        let side = CGFloat(height) / 10
        context.fill(CGRect(x: CGFloat(width) * progress, y: CGFloat(height) / 2 - side / 2, width: side, height: side))
    }

    private static func toneBuffer(from start: Int, count: Int) throws -> CMSampleBuffer {
        var samples: [Int16] = []
        for frame in start..<start + count {
            let value = Int16(sin(2 * Double.pi * 440 * Double(frame) / 48_000) * 12_000)
            samples += [value, value]
        }
        var description = try AudioFormat.linear(sampleRate: 48_000, channels: 2, bits: 16, isFloat: false)
        var format: CMFormatDescription?
        CMAudioFormatDescriptionCreate(allocator: nil, asbd: &description, layoutSize: 0, layout: nil, magicCookieSize: 0,
                                       magicCookie: nil, extensions: nil, formatDescriptionOut: &format)
        let timing = CMSampleTimingInfo(duration: CMTime(value: 1, timescale: 48_000),
                                        presentationTimeStamp: CMTime(value: CMTimeValue(start), timescale: 48_000), decodeTimeStamp: .invalid)
        return try MovieRepacker.sampleBuffer(samples.withUnsafeBytes { Data($0) }, format: try XCTUnwrap(format), count: count,
                                              timing: timing, sizes: [4])
    }

    struct Summary {
        var seconds = 0.0
        var size = CGSize.zero
        var videoCodec = ""
        var audioCodec = ""
        var frames = 0
        var soundSeconds = 0.0
    }

    /// Opens a movie from scratch and decodes all of it.
    static func inspect(_ url: URL) async throws -> Summary {
        let asset = AVURLAsset(url: url)
        var summary = Summary()
        summary.seconds = try await asset.load(.duration).seconds
        for track in try await asset.load(.tracks) {
            let format = try await track.load(.formatDescriptions)[0]
            let codec = CMFormatDescriptionGetMediaSubType(format)
            let name = String(decoding: codec.bigEndianData, as: UTF8.self)
            let reader = try AVAssetReader(asset: asset)
            let isVideo = track.mediaType == .video
            let settings: [String: Any] = isVideo
                ? [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA]
                : [AVFormatIDKey: kAudioFormatLinearPCM]
            let output = AVAssetReaderTrackOutput(track: track, outputSettings: settings)
            reader.add(output)
            XCTAssertTrue(reader.startReading())
            var count = 0
            while let sample = output.copyNextSampleBuffer() { count += CMSampleBufferGetNumSamples(sample) }
            XCTAssertEqual(reader.status, .completed, "\(String(describing: reader.error))")
            if isVideo {
                let (natural, transform) = try await track.load(.naturalSize, .preferredTransform)
                summary.size = CGRect(origin: .zero, size: natural).applying(transform).standardized.size
                summary.videoCodec = name
                summary.frames = count
            } else {
                summary.audioCodec = name
                let rate = try XCTUnwrap(CMAudioFormatDescriptionGetStreamBasicDescription(format)).pointee.mSampleRate
                summary.soundSeconds = Double(count) / rate
            }
        }
        return summary
    }

    static func frame(_ url: URL, at seconds: Double) async throws -> CGImage {
        let generator = AVAssetImageGenerator(asset: AVURLAsset(url: url))
        generator.appliesPreferredTrackTransform = true
        generator.requestedTimeToleranceBefore = CMTime(value: 1, timescale: 10)
        generator.requestedTimeToleranceAfter = CMTime(value: 1, timescale: 10)
        return try await generator.image(at: CMTime(seconds: seconds, preferredTimescale: 600)).image
    }

    // MARK: A Matroska file

    /// Puts the H.264 and AAC of a movie into Matroska, which nothing on macOS
    /// writes.
    static func matroska(from movie: URL, to url: URL) async throws {
        let asset = AVURLAsset(url: movie)
        func element(_ id: UInt32, _ body: Data) -> Data {
            var bytes = id.bigEndianData
            while bytes.first == 0 { bytes.removeFirst() }
            return bytes + (UInt64(body.count) | 1 << 56).bigEndianData + body
        }
        func number(_ value: Int) -> Data { UInt32(value).bigEndianData }

        var entries = Data()
        var blocks: [(time: Int, data: Data)] = []
        for track in try await asset.load(.tracks) {
            let format = try await track.load(.formatDescriptions)[0]
            let isVideo = track.mediaType == .video
            var entry = element(0xD7, Data([isVideo ? 1 : 2])) + element(0x83, Data([isVideo ? 1 : 2]))
            if isVideo {
                let atoms = CMFormatDescriptionGetExtension(format, extensionKey: kCMFormatDescriptionExtension_SampleDescriptionExtensionAtoms)
                let configuration = try XCTUnwrap((atoms as? [String: Any])?["avcC"] as? Data)
                let size = CMVideoFormatDescriptionGetDimensions(format)
                entry += element(0x86, Data("V_MPEG4/ISO/AVC".utf8)) + element(0x63A2, configuration)
                entry += element(0xE0, element(0xB0, number(Int(size.width))) + element(0xBA, number(Int(size.height))))
            } else {
                // AAC-LC, 48 kHz, two channels.
                entry += element(0x86, Data("A_AAC".utf8)) + element(0x63A2, Data([0x11, 0x90]))
                entry += element(0xE1, element(0xB5, Float(48_000).bitPattern.bigEndianData) + element(0x9F, Data([2])))
            }
            entries += element(0xAE, entry)

            let reader = try AVAssetReader(asset: asset)
            let output = AVAssetReaderTrackOutput(track: track, outputSettings: nil)
            reader.add(output)
            reader.startReading()
            while let sample = output.copyNextSampleBuffer() {
                guard let block = CMSampleBufferGetDataBuffer(sample) else { continue }
                var bytes = Data(count: CMBlockBufferGetDataLength(block))
                _ = bytes.withUnsafeMutableBytes { CMBlockBufferCopyDataBytes(block, atOffset: 0, dataLength: $0.count, destination: $0.baseAddress!) }
                var offset = 0
                for index in 0..<CMSampleBufferGetNumSamples(sample) {
                    var timing = CMSampleTimingInfo()
                    CMSampleBufferGetSampleTimingInfo(sample, at: index, timingInfoOut: &timing)
                    let size = CMSampleBufferGetSampleSize(sample, at: index)
                    let time = Int((timing.presentationTimeStamp.seconds * 1000).rounded())
                    var body = Data([isVideo ? 0x81 : 0x82]) + Int16(time).bigEndianData
                    let attachments = CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: false) as? [[CFString: Any]]
                    let isKey = attachments?.indices.contains(index) != true || attachments?[index][kCMSampleAttachmentKey_NotSync] as? Bool != true
                    body += Data([isKey ? 0x80 : 0]) + bytes[offset..<offset + size]
                    if time >= 0 { blocks.append((blocks.count, element(0xA3, body))) }
                    offset += size
                }
            }
        }
        var cluster = element(0xE7, Data([0]))
        for block in blocks { cluster += block.data }
        let segment = element(0x1549A966, element(0x2AD7B1, number(1_000_000))) + element(0x1654AE6B, entries) + element(0x1F43B675, cluster)
        let head = element(0x1A45DFA3, element(0x4282, Data("matroska".utf8)))
        try (head + element(0x18538067, segment)).write(to: url)
    }
}
