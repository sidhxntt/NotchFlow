import AVFoundation
import CoreMedia
import Foundation

/// Moves the tracks of a Matroska, WebM, Flash or AVI file into a scratch
/// QuickTime movie, so everything after this point deals with one kind of file.
/// The picture is never re-encoded here; sound is, only when it is not AAC, and
/// then to plain PCM.
enum MovieRepacker {
    static func demux(_ url: URL, container: ContainerKind, headersOnly: Bool, job: ConversionJob) throws -> DemuxedMovie {
        let file = try RandomAccessFile(url)
        switch container {
        case .matroska: return try MatroskaDemuxer.read(file, headersOnly: headersOnly, job: job)
        case .flash: return try FlashDemuxer.read(file, headersOnly: headersOnly, job: job)
        case .avi: return try AVIDemuxer.read(file, headersOnly: headersOnly, job: job)
        case .other: throw ConversionError.failed("The file is damaged or in a format macOS can't read")
        }
    }

    static func repack(_ url: URL, container: ContainerKind, audioOnly: Bool, job: ConversionJob) throws -> URL {
        let movie = try demux(url, container: container, headersOnly: false, job: job)
        if audioOnly, movie.audio == nil {
            throw ConversionError.failed(movie.unsupportedAudio.map { "macOS can't decode \($0) sound" }
                                            ?? "This file has no sound to convert")
        }
        if !audioOnly, movie.video == nil {
            throw ConversionError.failed(movie.unsupportedVideo.map { "macOS can't decode \($0) video" }
                                            ?? "There is no video in this file")
        }
        if audioOnly, case let .file(bare) = movie.audio?.source { return bare }

        let output = try job.temporaryFile(extension: "mov")
        let writer = try AVAssetWriter(outputURL: output, fileType: .mov)
        var lanes: [RepackLane] = []
        // Both tracks keep their place on one clock that starts at the
        // earliest frame of either.
        let video = audioOnly ? nil : movie.video
        let times = (video?.samples.map(\.time) ?? []) + (movie.audio?.samples.prefix(1).map(\.time) ?? [])
        let origin = times.min() ?? 0
        if let video {
            let lane = try VideoRepackLane(video, origin: origin, file: movie.file)
            lanes.append(try add(lane, format: video.format, type: .video, to: writer))
        }
        if let audio = movie.audio {
            let start = (audio.samples.first?.time ?? 0) - origin
            switch audio.source {
            case let .aac(format, sampleRate, framesPerPacket):
                let lane = AACRepackLane(audio, sampleRate: sampleRate, framesPerPacket: framesPerPacket, start: start, file: movie.file)
                lanes.append(try add(lane, format: format, type: .audio, to: writer))
            case let .packets(format, cookie, skipped):
                let channels = min(Int(format.mChannelsPerFrame), 2)
                let source = try PacketPCMSource(audio, format: format, cookie: cookie, skippedFrames: skipped, file: movie.file,
                                                 sampleRate: format.mSampleRate, channels: channels, job: job)
                let lane = try PCMRepackLane(source, sampleRate: format.mSampleRate, channels: channels, start: start)
                lanes.append(try add(lane, format: lane.format, type: .audio, to: writer))
            case .file: break
            }
        }

        let session = WriterSession(writer)
        guard writer.startWriting() else { throw writer.error ?? ConversionError.failed("Not enough disk space") }
        writer.startSession(atSourceTime: .zero)
        let group = DispatchGroup()
        for lane in lanes {
            group.enter()
            lane.start(shouldStop: { job.isCancelled || session.hasFailed }) { group.leave() }
        }
        let started = lanes
        job.wait(for: group, hasFailed: { session.hasFailed }, stopLanes: { started.forEach { $0.stop() } })
        if job.isCancelled { session.cancel() }
        try job.checkpoint()
        if let failure = lanes.compactMap(\.failure).first {
            session.cancel()
            throw failure
        }
        job.finish(writer, cancel: { session.cancel() })
        try job.checkpoint()
        guard writer.status == .completed else {
            throw writer.error ?? ConversionError.failed("The file is damaged or in a format macOS can't read")
        }
        return output
    }

    private static func add(_ producer: SampleProducer, format: CMFormatDescription, type: AVMediaType,
                            to writer: AVAssetWriter) throws -> RepackLane {
        let input = AVAssetWriterInput(mediaType: type, outputSettings: nil, sourceFormatHint: format)
        input.expectsMediaDataInRealTime = false
        guard writer.canAdd(input) else { throw ConversionError.failed("macOS can't convert the format inside this file") }
        writer.add(input)
        return RepackLane(producer: producer, input: input)
    }

    static func sampleBuffer(_ data: Data, format: CMFormatDescription, count: Int, timing: CMSampleTimingInfo,
                             sizes: [Int], isKeyFrame: Bool = true) throws -> CMSampleBuffer {
        var block: CMBlockBuffer?
        guard CMBlockBufferCreateWithMemoryBlock(allocator: nil, memoryBlock: nil, blockLength: data.count, blockAllocator: nil,
                                                 customBlockSource: nil, offsetToData: 0, dataLength: data.count,
                                                 flags: kCMBlockBufferAssureMemoryNowFlag, blockBufferOut: &block) == noErr,
              let block,
              data.withUnsafeBytes({ CMBlockBufferReplaceDataBytes(with: $0.baseAddress!, blockBuffer: block, offsetIntoDestination: 0,
                                                                   dataLength: data.count) }) == noErr else {
            throw ConversionError.failed("Not enough memory to convert this file")
        }
        var timing = timing
        var sample: CMSampleBuffer?
        guard CMSampleBufferCreateReady(allocator: nil, dataBuffer: block, formatDescription: format, sampleCount: count,
                                        sampleTimingEntryCount: 1, sampleTimingArray: &timing,
                                        sampleSizeEntryCount: sizes.count, sampleSizeArray: sizes,
                                        sampleBufferOut: &sample) == noErr, let sample else {
            throw ConversionError.failed("The file is damaged or in a format macOS can't read")
        }
        if !isKeyFrame, let attachments = CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: true) as? [NSMutableDictionary] {
            attachments.first?[kCMSampleAttachmentKey_NotSync] = true
        }
        return sample
    }
}

/// Something that turns out one sample buffer after another.
private protocol SampleProducer: AnyObject {
    func next() throws -> CMSampleBuffer?
}

/// One producer feeding one writer input, on its own queue.
private final class RepackLane: @unchecked Sendable {
    private let producer: SampleProducer
    private let input: AVAssetWriterInput
    private let queue = DispatchQueue(label: "app.notchflow.conversion.repack", qos: .userInitiated)
    private var isFinished = false
    private var completion: (@Sendable () -> Void)?
    private(set) var failure: Error?

    init(producer: SampleProducer, input: AVAssetWriterInput) {
        self.producer = producer
        self.input = input
    }

    func start(shouldStop: @escaping @Sendable () -> Bool, completion: @escaping @Sendable () -> Void) {
        queue.sync { self.completion = completion }
        input.requestMediaDataWhenReady(on: queue) { [self] in
            guard !isFinished else { return }
            while input.isReadyForMoreMediaData {
                do {
                    guard !shouldStop(), let sample = try producer.next(), input.append(sample) else { return finish() }
                } catch {
                    failure = error
                    return finish()
                }
            }
        }
    }

    private func finish() {
        input.markAsFinished()
        end()
    }

    /// Ends the lane without the writer's help. Safe to call more than once.
    func stop() {
        queue.async { [self] in end() }
    }

    private func end() {
        guard !isFinished else { return }
        isFinished = true
        completion?()
        completion = nil
    }
}

private final class VideoRepackLane: SampleProducer {
    private static let timescale: CMTimeScale = 90_000

    private let video: DemuxedVideo
    private let file: RandomAccessFile
    private var decodeTimes: [Int64] = []
    private let origin: Int64
    private var index = 0

    init(_ video: DemuxedVideo, origin: Int64, file: RandomAccessFile) throws {
        self.video = video
        self.file = file
        // These containers store only when a frame is shown, but a movie also
        // needs when it is decoded. That is the same set of times in order,
        // moved early enough that no frame is shown before it is decoded.
        var sorted = video.samples.map { Self.ticks($0.time - origin) }.sorted()
        for position in sorted.indices.dropFirst() where sorted[position] <= sorted[position - 1] {
            sorted[position] = sorted[position - 1] + 1
        }
        var delay: Int64 = 0
        for (position, sample) in video.samples.enumerated() {
            delay = max(delay, sorted[position] - Self.ticks(sample.time - origin))
        }
        decodeTimes = sorted
        self.origin = origin
        // The delay moves the whole picture later instead, by a frame or two at
        // most in a healthy file.
        guard delay < Int64(Self.timescale) * 3 else { throw RandomAccessFile.damaged }
        self.delay = delay
    }

    private let delay: Int64

    private static func ticks(_ nanoseconds: Int64) -> Int64 {
        let (seconds, rest) = nanoseconds.quotientAndRemainder(dividingBy: 1_000_000_000)
        return seconds * Int64(timescale) + (rest * Int64(timescale) + 500_000_000) / 1_000_000_000
    }

    func next() throws -> CMSampleBuffer? {
        guard index < video.samples.count else { return nil }
        let sample = video.samples[index]
        let shown = max(Self.ticks(sample.time - origin), decodeTimes[index] - delay)
        let upcoming = index + 1 < decodeTimes.count ? decodeTimes[index + 1] : decodeTimes[index] + Int64(Self.timescale) / 30
        let timing = CMSampleTimingInfo(
            duration: CMTime(value: max(1, upcoming - decodeTimes[index]), timescale: Self.timescale),
            presentationTimeStamp: CMTime(value: shown, timescale: Self.timescale),
            decodeTimeStamp: CMTime(value: decodeTimes[index] - delay, timescale: Self.timescale))
        index += 1
        let data = video.prefix + (try file.read(at: sample.offset, count: sample.size))
        return try MovieRepacker.sampleBuffer(data, format: video.format, count: 1, timing: timing, sizes: [data.count],
                                              isKeyFrame: sample.isKeyFrame)
    }
}

/// AAC frames copied through. Their times are counted in samples, because the
/// container rounds them to whole milliseconds, which would leave tiny gaps.
private final class AACRepackLane: SampleProducer {
    private let audio: DemuxedAudio
    private let format: CMFormatDescription
    private let sampleRate: Double
    private let framesPerPacket: Int
    private let file: RandomAccessFile
    private var index = 0
    private var position: Int64

    init(_ audio: DemuxedAudio, sampleRate: Double, framesPerPacket: Int, start: Int64, file: RandomAccessFile) {
        self.audio = audio
        guard case let .aac(format, _, _) = audio.source else { preconditionFailure("not AAC") }
        self.format = format
        self.sampleRate = sampleRate
        self.framesPerPacket = framesPerPacket
        self.file = file
        position = Int64(Double(start) / 1e9 * sampleRate)
    }

    func next() throws -> CMSampleBuffer? {
        guard index < audio.samples.count else { return nil }
        let count = min(32, audio.samples.count - index)
        var data = Data()
        var sizes: [Int] = []
        for sample in audio.samples[index..<index + count] {
            data += audio.prefix
            data += try file.read(at: sample.offset, count: sample.size)
            sizes.append(sample.size + audio.prefix.count)
        }
        let scale = CMTimeScale(sampleRate)
        let timing = CMSampleTimingInfo(duration: CMTime(value: CMTimeValue(framesPerPacket), timescale: scale),
                                        presentationTimeStamp: CMTime(value: position, timescale: scale), decodeTimeStamp: .invalid)
        index += count
        position += Int64(count * framesPerPacket)
        return try MovieRepacker.sampleBuffer(data, format: format, count: count, timing: timing, sizes: sizes)
    }
}

/// Everything else, decoded to 16-bit PCM as it goes in.
private final class PCMRepackLane: SampleProducer {
    let format: CMFormatDescription
    private let source: PCMSource
    private let channels: Int
    private let scale: CMTimeScale
    private var position: Int64

    init(_ source: PCMSource, sampleRate: Double, channels: Int, start: Int64) throws {
        self.source = source
        self.channels = channels
        scale = CMTimeScale(sampleRate)
        position = Int64(Double(start) / 1e9 * sampleRate)
        var description = try AudioFormat.linear(sampleRate: sampleRate, channels: channels, bits: 16, isFloat: false)
        var result: CMFormatDescription?
        guard CMAudioFormatDescriptionCreate(allocator: nil, asbd: &description, layoutSize: 0, layout: nil, magicCookieSize: 0,
                                             magicCookie: nil, extensions: nil, formatDescriptionOut: &result) == noErr, let result else {
            throw ConversionError.failed("macOS can't decode this file's sound")
        }
        format = result
    }

    func next() throws -> CMSampleBuffer? {
        var data = Data()
        while data.isEmpty {
            let more = try source.next { block in data = block.sixteenBit }
            guard more else { return nil }
        }
        let frames = data.count / (2 * channels)
        let timing = CMSampleTimingInfo(duration: CMTime(value: 1, timescale: scale),
                                        presentationTimeStamp: CMTime(value: position, timescale: scale), decodeTimeStamp: .invalid)
        position += Int64(frames)
        return try MovieRepacker.sampleBuffer(data, format: format, count: frames, timing: timing, sizes: [2 * channels])
    }
}

private final class WriterSession: @unchecked Sendable {
    private let writer: AVAssetWriter
    init(_ writer: AVAssetWriter) { self.writer = writer }
    var hasFailed: Bool { writer.status == .failed }
    func cancel() { if writer.status == .writing { writer.cancelWriting() } }
}

extension UnsafeBufferPointer where Element == Float {
    /// Little-endian 16-bit samples, clipped rather than wrapped.
    var sixteenBit: Data {
        var data = Data(count: count * 2)
        data.withUnsafeMutableBytes { bytes in
            let samples = bytes.bindMemory(to: Int16.self)
            for index in 0..<count {
                let value: Float = self[index] * 32_768
                guard value.isFinite else { samples[index] = 0; continue }
                let clipped = Swift.min(Swift.max(value, -32_768), 32_767)
                samples[index] = Int16(clipped.rounded())
            }
        }
        return data
    }
}
