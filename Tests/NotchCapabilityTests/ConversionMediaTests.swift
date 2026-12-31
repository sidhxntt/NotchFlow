import AVFoundation
import ImageIO
import XCTest
@testable import NotchCapabilities

/// Real clips and recordings, converted and then decoded again by macOS.
final class ConversionMediaTests: ConversionTestCase {

    // MARK: - A Retina screen recording to everything it is offered

    func testARetinaScreenRecordingWithSoundConvertsToEveryTargetOffered() async throws {
        let clip = root.appendingPathComponent("Screen Recording.mov")
        try MediaFixture.video(clip, width: 2880, height: 1800, seconds: 3, hasSound: true)
        XCTAssertEqual(FileConversionCatalog.actions(for: clip).map(\.argument),
                       ["mp4", "gif", "mp3", "m4a", "wav", "normal", "super", "ultra"])

        let mp4 = try await MediaFixture.inspect(try convert(clip, to: "mp4"))
        XCTAssertEqual(mp4.seconds, 3, accuracy: 0.1)
        XCTAssertEqual(mp4.size, CGSize(width: 2880, height: 1800))
        XCTAssertEqual(mp4.videoCodec, "avc1")
        XCTAssertEqual(mp4.audioCodec, "aac ")
        XCTAssertEqual(mp4.frames, 90)

        try checkGIF(try convert(clip, to: "gif"), width: 640, height: 400, seconds: 3)

        for target in ["mp3", "m4a", "wav"] {
            let sound = try MediaFixture.measure(try convert(clip, to: target))
            XCTAssertEqual(sound.seconds, 3, accuracy: 0.15, target)
            XCTAssertEqual(sound.frequency, 440, accuracy: 3, target)
            XCTAssertEqual(sound.level, 0.259, accuracy: 0.02, target)
        }

        for (mode, edge, most) in [("normal", 2880.0, 30.0), ("super", 1920, 30), ("ultra", 1280, 30)] {
            let outcome = FileConversionService.execute(action: try action(mode, for: clip), input: clip)
            // Flat colour is close to incompressible already, so "nothing to
            // gain" is a fair answer here; a file that comes out must be right.
            guard outcome.kind == .success else { XCTAssertEqual(outcome.kind, .noChange, outcome.message); continue }
            XCTAssertLessThan(size(of: outcome.outputs[0]), size(of: clip))
            let small = try await MediaFixture.inspect(outcome.outputs[0])
            XCTAssertEqual(small.size.width, edge, mode)
            XCTAssertLessThanOrEqual(Double(small.frames) / small.seconds, most + 1, mode)
            XCTAssertEqual(small.audioCodec, "aac ", mode)
        }
        XCTAssertEqual(names(in: "converted"), ["Screen Recording.gif", "Screen Recording.m4a", "Screen Recording.mp3",
                                                "Screen Recording.mp4", "Screen Recording.wav"])
    }

    func testASilentRecordingIsNotOfferedSoundAndConvertsWithoutIt() async throws {
        let clip = root.appendingPathComponent("silent.mov")
        try MediaFixture.video(clip, width: 640, height: 400, seconds: 1, hasSound: false)
        XCTAssertEqual(FileConversionCatalog.actions(for: clip).map(\.argument), ["mp4", "gif", "normal", "super", "ultra"])

        let mp4 = try await MediaFixture.inspect(try convert(clip, to: "mp4"))
        XCTAssertEqual(mp4.frames, 30)
        XCTAssertEqual(mp4.audioCodec, "")
        try checkGIF(try convert(clip, to: "gif"), width: 640, height: 400, seconds: 1)

        // Asked for anyway, it says why not.
        let mp3 = FileConversionAction(tool: .convert, argument: "mp3", label: "MP3", outputExtension: "mp3")
        let outcome = FileConversionService.execute(action: mp3, input: clip)
        XCTAssertEqual(outcome.kind, .failure)
        XCTAssertEqual(outcome.message, "This file has no sound to convert")
        XCTAssertEqual(names(in: "converted"), ["silent.gif", "silent.mp4"], "no empty MP3 is left behind")
    }

    // MARK: - Geometry

    func testAPortraitPhoneClipStaysUprightInEveryOutput() async throws {
        // Stored on its side with a quarter turn, as phones do.
        let clip = root.appendingPathComponent("phone.mov")
        let turn = CGAffineTransform(a: 0, b: 1, c: -1, d: 0, tx: 360, ty: 0)
        try MediaFixture.video(clip, width: 640, height: 360, seconds: 1, hasSound: false, transform: turn)
        let expected = PictureFixture.corners(of: try await MediaFixture.frame(clip, at: 0.5))
        XCTAssertNotEqual(expected, PictureFixture.uprightCorners, "the fixture is really turned")

        let mp4 = try convert(clip, to: "mp4")
        let converted = try await MediaFixture.frame(mp4, at: 0.5)
        XCTAssertEqual(PictureFixture.corners(of: converted), expected)
        XCTAssertEqual(converted.width, 360)

        let gif = try PictureFixture.load(try convert(clip, to: "gif"), frame: 0)
        XCTAssertEqual(PictureFixture.corners(of: gif), expected)
        XCTAssertEqual([gif.width, gif.height], [360, 640])

        let output = root.appendingPathComponent("small.mov")
        let media = try MediaInput.open(clip, need: .video, job: ConversionJob())
        let settings = MediaTranscoder.VideoSettings(quality: 0.5, maximumEdge: 320, maximumFrameRate: 15)
        try MediaTranscoder.transcode(media, video: .encode(settings), audio: .none, to: output, fileType: .mov, job: ConversionJob())
        let small = try await MediaFixture.inspect(output)
        XCTAssertEqual(small.size, CGSize(width: 180, height: 320), "the cap is on the long edge, whichever way up")
        XCTAssertEqual(small.frames, 15, accuracy: 1)
        let shown = try await MediaFixture.frame(output, at: 0.5)
        XCTAssertEqual(PictureFixture.corners(of: shown), expected)
    }

    func testSizesAreCappedOnTheLongEdgeKeptEvenAndNeverEnlarged() {
        XCTAssertEqual(MediaTranscoder.outputSize(CGSize(width: 3840, height: 2160), maximumEdge: 1920), CGSize(width: 1920, height: 1080))
        XCTAssertEqual(MediaTranscoder.outputSize(CGSize(width: 1080, height: 1920), maximumEdge: 1280), CGSize(width: 720, height: 1280))
        XCTAssertEqual(MediaTranscoder.outputSize(CGSize(width: 641, height: 361), maximumEdge: nil), CGSize(width: 640, height: 360))
        XCTAssertEqual(MediaTranscoder.outputSize(CGSize(width: 320, height: 200), maximumEdge: 1920), CGSize(width: 320, height: 200))
    }

    // MARK: - Matroska

    func testAMatroskaFileIsUnpackedAndItsStreamsAreKept() async throws {
        let movie = root.appendingPathComponent("source.mov")
        try MediaFixture.video(movie, width: 640, height: 360, seconds: 2, hasSound: true)
        let clip = root.appendingPathComponent("film.mkv")
        try await MediaFixture.matroska(from: movie, to: clip)
        XCTAssertEqual(FileConversionCatalog.actions(for: clip).first?.argument, "mp4")

        let mp4 = try convert(clip, to: "mp4")
        let summary = try await MediaFixture.inspect(mp4)
        XCTAssertEqual(summary.videoCodec, "avc1")
        XCTAssertEqual(summary.frames, 60)
        XCTAssertEqual(summary.seconds, 2, accuracy: 0.15)
        let shown = try await MediaFixture.frame(mp4, at: 1)
        XCTAssertEqual(PictureFixture.corners(of: shown), PictureFixture.uprightCorners)

        let sound = try MediaFixture.measure(try convert(clip, to: "mp3"))
        XCTAssertEqual(sound.frequency, 440, accuracy: 3)
        XCTAssertEqual(sound.seconds, 2, accuracy: 0.15)
    }

    func testDamagedMatroskaFilesFailWithoutCrashing() async throws {
        let movie = root.appendingPathComponent("source.mov")
        try MediaFixture.video(movie, width: 320, height: 180, seconds: 0.5, hasSound: true)
        let clip = root.appendingPathComponent("film.mkv")
        try await MediaFixture.matroska(from: movie, to: clip)
        let good = [UInt8](try Data(contentsOf: clip))
        var random = SeededGenerator(seed: 7)
        for round in 0..<60 {
            var bytes = good
            if round % 3 == 0 {
                bytes.removeLast(Int.random(in: 1..<bytes.count, using: &random))
            } else {
                for _ in 0..<(round % 10 + 1) { bytes[Int.random(in: 0..<min(bytes.count, 2000), using: &random)] = UInt8.random(in: 0...255, using: &random) }
            }
            let damaged = try write(Data(bytes), to: "damaged\(round).mkv")
            _ = MediaProbe.content(of: damaged)
            let mp3 = FileConversionAction(tool: .convert, argument: "mp3", label: "MP3", outputExtension: "mp3")
            let outcome = FileConversionService.execute(action: mp3, input: damaged)
            if outcome.kind != .success { XCTAssertFalse(outcome.message.isEmpty) }
        }
    }

    // MARK: - GIF

    private func checkGIF(_ url: URL, width: Int, height: Int, seconds: Double, file: StaticString = #filePath, line: UInt = #line) throws {
        let source = try XCTUnwrap(CGImageSourceCreateWithURL(url as CFURL, nil), file: file, line: line)
        XCTAssertEqual(CGImageSourceGetType(source) as String?, "com.compuserve.gif", file: file, line: line)
        let count = CGImageSourceGetCount(source)
        XCTAssertLessThanOrEqual(Double(count), seconds * 15 + 1, file: file, line: line)
        XCTAssertGreaterThan(Double(count), seconds * 10, "the moving square gives every frame a change", file: file, line: line)
        var total = 0.0
        for frame in 0..<count {
            let values = CGImageSourceCopyPropertiesAtIndex(source, frame, nil) as? [CFString: Any]
            let gif = values?[kCGImagePropertyGIFDictionary] as? [CFString: Any]
            total += gif?[kCGImagePropertyGIFUnclampedDelayTime] as? Double ?? 0
        }
        XCTAssertEqual(total, seconds, accuracy: 0.1, "plays at the speed of the clip", file: file, line: line)
        let properties = CGImageSourceCopyProperties(source, nil) as? [CFString: Any]
        XCTAssertEqual((properties?[kCGImagePropertyGIFDictionary] as? [CFString: Any])?[kCGImagePropertyGIFLoopCount] as? Int, 0, file: file, line: line)

        for frame in [0, count / 2, count - 1] {
            let image = try XCTUnwrap(CGImageSourceCreateImageAtIndex(source, frame, nil), file: file, line: line)
            XCTAssertEqual([image.width, image.height], [width, height], file: file, line: line)
            XCTAssertEqual(PictureFixture.corners(of: image), PictureFixture.uprightCorners, "frame \(frame)", file: file, line: line)
        }
        let red = PictureFixture.colour(of: try PictureFixture.load(url), x: 0.25, y: 0.25)
        XCTAssertGreaterThan(red.red, 235, file: file, line: line)
        XCTAssertLessThan(red.green + red.blue, 40, file: file, line: line)
    }

    func testGIFCompressionSurvivesNoiseThatFillsItsTable() throws {
        // More different pixel pairs than one LZW table holds, several times.
        let width = 300, height = 300
        var random = SeededGenerator(seed: 3)
        let indices = (0..<width * height).map { _ in UInt8.random(in: 0..<255, using: &random) }
        let colours = (0..<255).map { (index: Int) -> SIMD4<Float> in
            SIMD4<Float>(Float(index), Float(255 - index), Float(index * 7 % 256), 255)
        }
        let palette = ColourPalette(colours: colours)
        let url = root.appendingPathComponent("noise.gif")
        let writer = try GIFWriter(output: url, width: width, height: height, palette: palette)
        try writer.add(indices, at: 0)
        try writer.finish(at: 1)

        let image = try PictureFixture.load(url)
        for index in stride(from: 0, to: indices.count, by: 997) {
            let colour = PictureFixture.colour(of: image, x: (Double(index % width) + 0.5) / Double(width),
                                               y: (Double(index / width) + 0.5) / Double(height))
            XCTAssertEqual(colour.red, Int(indices[index]), accuracy: 1)
            XCTAssertEqual(colour.green, 255 - Int(indices[index]), accuracy: 1)
        }
    }

    // MARK: - Sound

    func testAudioFilesConvertBetweenFormats() throws {
        let wav = root.appendingPathComponent("tone.wav")
        try MediaFixture.tone(wav, seconds: 2, frequency: 1000)
        let mp3 = try convert(wav, to: "mp3")
        let m4a = try convert(wav, to: "m4a")
        let back = try convert(mp3, to: "wav")
        for url in [mp3, m4a, back] {
            let sound = try MediaFixture.measure(url)
            XCTAssertEqual(sound.seconds, 2, accuracy: 0.12, url.lastPathComponent)
            XCTAssertEqual(sound.frequency, 1000, accuracy: 3, url.lastPathComponent)
            XCTAssertEqual(sound.level, 0.259, accuracy: 0.01, url.lastPathComponent)
            XCTAssertEqual(sound.channels, 2, url.lastPathComponent)
        }
        XCTAssertLessThan(size(of: mp3), size(of: wav) / 4)
    }

    func testMP3KeepsEverySampleRateAndChannelLayoutInTune() throws {
        for (rate, channels, expected) in [(48_000.0, 1, 48_000), (32_000, 2, 32_000), (22_050, 1, 44_100), (8_000, 1, 32_000), (96_000, 2, 48_000)] {
            XCTAssertEqual(MP3Encoder.sampleRate(for: rate), expected)
            let wav = root.appendingPathComponent("tone-\(Int(rate))-\(channels).wav")
            try MediaFixture.tone(wav, seconds: 1, frequency: 600, sampleRate: rate, channels: channels)
            let sound = try MediaFixture.measure(try convert(wav, to: "mp3"))
            XCTAssertEqual(sound.frequency, 600, accuracy: 4, "\(rate)")
            XCTAssertEqual(sound.level, 0.259, accuracy: 0.02, "\(rate)")
            XCTAssertEqual(sound.channels, channels, "\(rate)")
        }
    }

    func testMP3FramesFollowOneAnotherExactlyWhateverTheSound() throws {
        // Silence, then a click, then full-scale noise: the smallest frames, the
        // short windows and the largest frames, one after the other.
        var random = SeededGenerator(seed: 11)
        var samples = [Float](repeating: 0, count: 44_100)
        samples += (0..<8820).map { $0 % 2205 < 40 ? 0.9 : 0 }
        samples += (0..<88_200).map { _ in Float.random(in: -1...1, using: &random) }
        var data = Data()
        let encoder = MP3Encoder(sampleRate: 44_100, channels: 2) { data += $0 }
        try samples.withUnsafeBufferPointer { try encoder.encode($0) }
        let header = try encoder.finish()
        let file = [UInt8](header + data)

        let rates = [0, 32, 40, 48, 56, 64, 80, 96, 112, 128, 160, 192, 224, 256, 320, 0]
        var offset = 0, frames = 0
        var seen = Set<Int>()
        while offset < file.count {
            XCTAssertEqual([file[offset], file[offset + 1]], [0xFF, 0xFB], "sync at \(offset)")
            let rate = rates[Int(file[offset + 2] >> 4)]
            seen.insert(rate)
            offset += 144 * rate * 1000 / 44_100
            frames += 1
        }
        XCTAssertEqual(offset, file.count, "the last frame ends with the file")
        XCTAssertTrue(seen.contains(32) && seen.contains(320), "\(seen)")
        XCTAssertEqual(String(decoding: file[36..<40], as: UTF8.self), "Xing")
        XCTAssertEqual(file[44..<48].reduce(0) { $0 << 8 | Int($1) }, frames - 1, "the header counts the frames after it")

        let url = try write(Data(file), to: "mixed.mp3")
        let decoded = try AVAudioFile(forReading: url)
        XCTAssertEqual(Double(decoded.length) / 44_100, Double(samples.count / 2) / 44_100, accuracy: 0.1)
    }

    func testMP3ErrorStaysFarBelowTheMusic() throws {
        // Three notes a chord apart with a slow swell, compared sample by
        // sample with what macOS decodes.
        let count = 44_100
        let samples = (0..<count).map { index -> Float in
            let time = Double(index) / 44_100
            func wave(_ frequency: Double) -> Double { sin(2 * Double.pi * frequency * time) }
            let chord: Double = wave(220) + wave(277.2) + wave(3300) * 0.3
            let swell: Double = 0.6 + 0.4 * wave(2)
            return Float(chord * 0.2 * swell)
        }
        var data = Data()
        let encoder = MP3Encoder(sampleRate: 44_100, channels: 1) { data += $0 }
        try samples.withUnsafeBufferPointer { try encoder.encode($0) }
        let header = try encoder.finish()
        let url = try write(header + data, to: "chord.mp3")
        let file = try AVAudioFile(forReading: url)
        let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: AVAudioFrameCount(file.length)))
        try file.read(into: buffer)
        let decoded = UnsafeBufferPointer(start: buffer.floatChannelData![0], count: Int(buffer.frameLength))

        // Find the encoder and decoder delay, then measure what is left.
        func error(at delay: Int) -> Double {
            stride(from: 8000, to: 32_000, by: 1).reduce(0.0) { sum, index in
                let miss = Double(decoded[index + delay] - samples[index])
                return sum + miss * miss
            }
        }
        let best = (0..<3000).min { roughError(at: $0, decoded, samples) < roughError(at: $1, decoded, samples) } ?? 0
        let signal = samples[8000..<32_000].reduce(0.0) { $0 + Double($1 * $1) }
        let ratio = 10 * log10(signal / error(at: best))
        XCTAssertGreaterThan(ratio, 25, "decibels of signal over error at delay \(best)")
    }

    private func roughError(at delay: Int, _ decoded: UnsafeBufferPointer<Float>, _ samples: [Float]) -> Double {
        var sum = 0.0
        for index in stride(from: 8000, to: 12_000, by: 13) {
            let miss = Double(decoded[index + delay] - samples[index])
            sum += miss * miss
        }
        return sum
    }

    func testTheHuffmanTablesAreCompletePrefixCodes() {
        let tables: [[UInt32]] = [
            MP3Tables.pairs1, MP3Tables.pairs2, MP3Tables.pairs3, MP3Tables.pairs5, MP3Tables.pairs6, MP3Tables.pairs7, MP3Tables.pairs8,
            MP3Tables.pairs9, MP3Tables.pairs10, MP3Tables.pairs11, MP3Tables.pairs12, MP3Tables.pairs13, MP3Tables.pairs15,
            MP3Tables.pairs16, MP3Tables.pairs24, MP3Tables.quadsA, MP3Tables.quadsB,
        ]
        for table in tables {
            XCTAssertEqual(table.reduce(0.0) { $0 + pow(2, -Double($1 >> 24)) }, 1, "every bit pattern means something")
            let codes = table.map { entry -> String in
                let bits = String(entry & 0xFF_FFFF, radix: 2)
                return String(repeating: "0", count: Int(entry >> 24) - bits.count) + bits
            }.sorted()
            for (code, next) in zip(codes, codes.dropFirst()) { XCTAssertFalse(next.hasPrefix(code)) }
        }
    }

    // MARK: - Bad input and cancelling

    func testDamagedAndForeignFilesFailInPlainWords() throws {
        let movie = root.appendingPathComponent("clip.mov")
        try MediaFixture.video(movie, width: 320, height: 180, seconds: 0.5, hasSound: true)
        let half = try write(try Data(contentsOf: movie).prefix(size(of: movie) / 3), to: "half.mov")
        let text = try write("this is not a video", to: "notes.mov")
        let empty = try write(Data(), to: "empty.mp3")
        for (url, target) in [(half, "mp4"), (text, "gif"), (text, "mp3"), (empty, "wav")] {
            let action = FileConversionAction(tool: .convert, argument: target, label: target, outputExtension: target)
            let outcome = FileConversionService.execute(action: action, input: url)
            XCTAssertEqual(outcome.kind, .failure, url.lastPathComponent)
            XCTAssertFalse(outcome.message.contains("Error Domain"), outcome.message)
            XCTAssertTrue(outcome.message.contains("damaged") || outcome.message.contains("read"), outcome.message)
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.appendingPathComponent("converted").path), "no folder is left for nothing")
    }

    func testCancellingAVideoStopsAndLeavesNothing() throws {
        let clip = root.appendingPathComponent("long.mov")
        try MediaFixture.video(clip, width: 1920, height: 1080, seconds: 6, hasSound: true)
        // Several times: a cancel that landed while the writer was busy used to
        // leave the job waiting for ever, about every other run.
        for target in ["gif"] + Array(repeating: "ultra", count: 8) {
            let action = try action(target, for: clip)
            let started = expectation(description: "under way")
            started.assertForOverFulfill = false
            let job = ConversionJob { _ in started.fulfill() }
            let finished = expectation(description: "stopped")
            let outcome = OutcomeBox()
            DispatchQueue.global().async {
                outcome.value = FileConversionService.execute(action: action, input: clip, job: job)
                finished.fulfill()
            }
            wait(for: [started], timeout: 30)
            job.cancel()
            wait(for: [finished], timeout: 20)
            XCTAssertEqual(outcome.value?.message, "Cancelled", target)
        }
        XCTAssertEqual(names(in: ""), ["long.mov"], "no output, no partial file, no folder")
    }

    /// A cancel can land at any moment: before the first frame, while one is
    /// being read, or while the file is being closed. Stopping macOS's reader
    /// while a frame was being read from it crashed the app.
    func testCancellingAtAnyMomentNeitherHangsNorCrashes() throws {
        let clip = root.appendingPathComponent("clip.mov")
        try MediaFixture.video(clip, width: 1280, height: 720, seconds: 3, hasSound: true)
        for round in 0..<36 {
            let action = try action(["ultra", "mp4", "gif", "m4a"][round % 4], for: clip)
            let job = ConversionJob()
            let finished = expectation(description: "round \(round)")
            DispatchQueue.global().async {
                _ = FileConversionService.execute(action: action, input: clip, job: job)
                finished.fulfill()
            }
            usleep(UInt32(round) * 6_000)
            job.cancel()
            wait(for: [finished], timeout: 20)
        }
        let leftovers = (try? FileManager.default.subpathsOfDirectory(atPath: root.path)) ?? []
        XCTAssertFalse(leftovers.contains { $0.contains("notchflow-partial") }, "\(leftovers)")
    }
}

final class OutcomeBox: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: FileConversionOutcome?
    var value: FileConversionOutcome? {
        get { lock.withLock { stored } }
        set { lock.withLock { stored = newValue } }
    }
}

/// The same "random" numbers every run, so a failure can be repeated.
struct SeededGenerator: RandomNumberGenerator {
    private var state: UInt64
    init(seed: UInt64) { state = seed &* 0x9E37_79B9_7F4A_7C15 | 1 }
    mutating func next() -> UInt64 {
        state ^= state << 13
        state ^= state >> 7
        state ^= state << 17
        return state
    }
}
