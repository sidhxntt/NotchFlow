import AVFoundation
import Foundation
import VideoToolbox

/// Writes MP4, QuickTime and M4A files, copying tracks where they can be kept
/// as they are and re-encoding on the hardware encoder where they cannot.
/// Everything streams: only a few frames are in memory at once.
enum MediaTranscoder {
    struct VideoSettings {
        /// The encoder's constant-quality scale, 0...1.
        let quality: Double
        let maximumEdge: Int?
        let maximumFrameRate: Double?
    }

    enum VideoMode { case none, copy, encode(VideoSettings) }
    enum AudioMode { case none, copy, encode(bitRate: Int) }

    // MARK: MP4

    /// Codecs an MP4 may carry that everything made in the last decade plays.
    private static let portableVideo: Set<FourCharCode> = [
        kCMVideoCodecType_H264, kCMVideoCodecType_HEVC, "avc3".fourCharCode, "hev1".fourCharCode,
    ]

    static func isAAC(_ codec: FourCharCode) -> Bool {
        codec == kAudioFormatMPEG4AAC || codec == kAudioFormatMPEG4AAC_HE || codec == kAudioFormatMPEG4AAC_HE_V2
            || codec == kAudioFormatMPEG4AAC_LD || codec == "aac ".fourCharCode
    }

    /// Any video to MP4. H.264 and HEVC pictures are copied bit for bit; the
    /// rest is encoded to H.264 at high quality.
    static func convertToMP4(_ input: URL, output: URL, job: ConversionJob) throws {
        let media = try MediaInput.open(input, need: .video, job: job)
        guard let video = media.video else { return }
        let keepsPicture = portableVideo.contains(video.codec) && video.isWhole
        let audioMode = audioModeForMP4(media.audio, bitRate: 192_000)
        if keepsPicture {
            do {
                try transcode(media, video: .copy, audio: audioMode, to: output, fileType: .mp4, job: job)
                return
            } catch let error where !job.isCancelled {
                // An odd stream the muxer refuses can still be decoded. A full
                // disk would only fail again.
                if ConversionError.describe(error, input: input) == "Not enough disk space" { throw error }
                try? FileManager.default.removeItem(at: output)
            }
        }
        let settings = VideoSettings(quality: 0.7, maximumEdge: nil, maximumFrameRate: nil)
        try transcode(media, video: .encode(settings), audio: audioMode, to: output, fileType: .mp4, job: job)
    }

    private static func audioModeForMP4(_ audio: MediaInput.Audio?, bitRate: Int) -> AudioMode {
        guard let audio else { return .none }
        let canCopy = audio.tracks.count == 1 && audio.isWhole && audio.codecs.allSatisfy(isAAC)
        return canCopy ? .copy : .encode(bitRate: bitRate)
    }

    // MARK: Compress

    static func compress(_ input: URL, preset: CompressionPreset, output: URL, job: ConversionJob) throws {
        let media = try MediaInput.open(input, need: .video, job: job)
        let quality: Double
        switch preset.imageQuality {
        case 80...: quality = 0.6
        case 65...: quality = 0.46
        default: quality = 0.4
        }
        let settings = VideoSettings(quality: quality, maximumEdge: preset.videoMaximumEdge,
                                     maximumFrameRate: preset.maximumFrameRate)
        let audio: AudioMode = media.audio == nil ? .none : .encode(bitRate: preset.audioBitRate)
        let fileType: AVFileType
        switch output.pathExtension.lowercased() {
        case "mov", "qt": fileType = .mov
        case "m4v": fileType = .m4v
        default: fileType = .mp4
        }
        try transcode(media, video: .encode(settings), audio: audio, to: output, fileType: fileType, job: job)
        try CompressionPreset.requireSaving(from: input, to: output)
    }

    // MARK: Audio only

    static func convertToM4A(_ input: URL, output: URL, job: ConversionJob) throws {
        let media = try MediaInput.open(input, need: .audio, job: job)
        guard let audio = media.audio else { return }
        let canCopy = audio.tracks.count == 1 && audio.isWhole && audio.codecs.allSatisfy(isAAC)
        try transcode(media, video: .none, audio: canCopy ? .copy : .encode(bitRate: 192_000),
                      to: output, fileType: .m4a, job: job)
    }

    // MARK: The pump

    static func transcode(_ media: MediaInput, video videoMode: VideoMode, audio audioMode: AudioMode,
                          to output: URL, fileType: AVFileType, job: ConversionJob) throws {
        let reader = try AVAssetReader(asset: media.asset)
        let writer = try AVAssetWriter(outputURL: output, fileType: fileType)
        // The index goes to the front so the file plays while downloading. The
        // rewrite this takes happens in our own temporary folder, not beside
        // the user's file.
        writer.shouldOptimizeForNetworkUse = true
        try FileManager.default.createDirectory(at: ConversionJob.temporaryFolder, withIntermediateDirectories: true)
        writer.directoryForTemporaryFiles = ConversionJob.temporaryFolder

        var lanes: [MediaLane] = []
        if let video = media.video {
            switch videoMode {
            case .none: break
            case .copy: lanes.append(try copyLane(video.track, format: video.format, transform: video.transform, reader: reader, writer: writer))
            case let .encode(settings): lanes.append(try videoLane(video, settings: settings, duration: media.duration, reader: reader, writer: writer))
            }
        }
        if let audio = media.audio {
            switch audioMode {
            case .none: break
            case .copy: lanes.append(try copyLane(audio.tracks[0], format: audio.formats[0], transform: nil, reader: reader, writer: writer))
            case let .encode(bitRate): lanes.append(try audioLane(audio, bitRate: bitRate, reader: reader, writer: writer))
            }
        }
        guard !lanes.isEmpty else { throw ConversionError.failed("There is nothing in this file to convert") }
        try run(lanes, reader: reader, writer: writer, duration: media.duration, job: job)
    }

    private static func run(_ lanes: [MediaLane], reader: AVAssetReader, writer: AVAssetWriter,
                            duration: Double, job: ConversionJob) throws {
        let session = MediaSession(reader: reader, writer: writer)
        guard writer.startWriting() else { throw writer.error ?? ConversionError.failed("Couldn't save the converted file") }
        writer.startSession(atSourceTime: .zero)
        guard reader.startReading() else {
            writer.cancelWriting()
            throw reader.error ?? ConversionError.failed("The file is damaged or in a format macOS can't read")
        }

        let group = DispatchGroup()
        for (index, lane) in lanes.enumerated() {
            group.enter()
            // The first lane is the picture when there is one, and the picture
            // is what takes the time.
            lane.start(progress: { seconds in
                           if index == 0, duration > 0 { job.report(seconds / duration) }
                       },
                       shouldStop: { job.isCancelled || session.hasFailed },
                       completion: { group.leave() })
        }
        job.wait(for: group, hasFailed: { session.hasFailed }, stopLanes: { lanes.forEach { $0.stop() } })
        if job.isCancelled { session.cancel() }
        try job.checkpoint()

        if reader.status == .failed || writer.status == .failed {
            let error = reader.status == .failed ? reader.error : writer.error
            session.cancel()
            throw error ?? ConversionError.failed("The file is damaged or in a format macOS can't read")
        }
        job.finish(writer, cancel: { session.cancel() })
        try job.checkpoint()
        guard writer.status == .completed else {
            throw writer.error ?? ConversionError.failed("Couldn't save the converted file")
        }
        guard lanes.contains(where: { $0.didWrite }) else {
            throw ConversionError.failed("The file is damaged or empty")
        }
    }

    // MARK: Lanes

    private static func copyLane(_ track: AVAssetTrack, format: CMFormatDescription, transform: CGAffineTransform?,
                                 reader: AVAssetReader, writer: AVAssetWriter) throws -> MediaLane {
        let source = AVAssetReaderTrackOutput(track: track, outputSettings: nil)
        let sink = AVAssetWriterInput(mediaType: track.mediaType, outputSettings: nil, sourceFormatHint: format)
        if let transform { sink.transform = transform }
        return try connect(source, sink, reader: reader, writer: writer)
    }

    private static func videoLane(_ video: MediaInput.Video, settings: VideoSettings, duration: Double,
                                  reader: AVAssetReader, writer: AVAssetWriter) throws -> MediaLane {
        let size = outputSize(video.displaySize, maximumEdge: settings.maximumEdge)
        let frameRate = min(video.frameRate, settings.maximumFrameRate ?? .infinity)
        let source: AVAssetReaderOutput
        let sink: AVAssetWriterInput
        if video.isHDR || !video.hasSquarePixels {
            // Drawn frame by frame: tone-mapped to standard range, squared up
            // and already the right way round.
            let composed = VideoFrames.composedOutput(for: video, size: size, frameRate: frameRate, duration: duration)
            source = composed
            sink = AVAssetWriterInput(mediaType: .video, outputSettings: try encoderSettings(size, settings, frameRate, writer))
        } else {
            // The straight path keeps the recording's own frame timing. Pixels
            // stay as stored and the rotation is carried over as a note.
            let isTurned = abs(video.transform.b) > 0.5
            let stored = isTurned ? CGSize(width: size.height, height: size.width) : size
            source = AVAssetReaderTrackOutput(track: video.track, outputSettings: [
                kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
                kCVPixelBufferWidthKey as String: Int(stored.width),
                kCVPixelBufferHeightKey as String: Int(stored.height),
            ])
            sink = AVAssetWriterInput(mediaType: .video, outputSettings: try encoderSettings(stored, settings, frameRate, writer))
            sink.transform = VideoFrames.turn(video.transform, for: stored)
        }
        let limit = settings.maximumFrameRate.flatMap { video.peakFrameRate > $0 * 1.05 ? $0 : nil }
        return try connect(source, sink, reader: reader, writer: writer, frameRateLimit: limit)
    }

    /// Fits the long edge without enlarging. The encoders need even sides.
    static func outputSize(_ size: CGSize, maximumEdge: Int?) -> CGSize {
        let longEdge = Double(max(size.width, size.height))
        let scale: Double = maximumEdge.map { min(1, Double($0) / longEdge) } ?? 1
        func even(_ value: CGFloat) -> Int {
            let half: Double = Double(value) * scale / 2
            // An odd side loses a pixel rather than gaining one.
            return max(1, Int((half + 0.25).rounded(.down))) * 2
        }
        return CGSize(width: even(size.width), height: even(size.height))
    }

    /// H.264, or HEVC for pictures larger than this Mac's H.264 encoder takes
    /// (a 5K or 6K display recorded at full resolution).
    private static func encoderSettings(_ size: CGSize, _ settings: VideoSettings, _ frameRate: Double,
                                        _ writer: AVAssetWriter) throws -> [String: Any] {
        for codec in [AVVideoCodecType.h264, .hevc] {
            let type = codec == .h264 ? kCMVideoCodecType_H264 : kCMVideoCodecType_HEVC
            guard let supported = supportedProperties(type, size) else { continue }
            var compression: [String: Any] = [
                AVVideoAllowFrameReorderingKey: true,
                AVVideoExpectedSourceFrameRateKey: Int(frameRate.rounded(.up)),
                AVVideoMaxKeyFrameIntervalDurationKey: 5,
            ]
            if codec == .h264 { compression[AVVideoProfileLevelKey] = AVVideoProfileLevelH264HighAutoLevel }
            if supported.contains(kVTCompressionPropertyKey_Quality as String) {
                compression[AVVideoQualityKey] = settings.quality
            } else {
                // Without a constant-quality mode (the software encoder in a
                // virtual machine), aim for a rate that looks the same.
                let bitsPerPixel: Double = 0.02 + 0.12 * settings.quality * settings.quality
                let pixelsPerSecond: Double = Double(size.width) * Double(size.height) * frameRate
                compression[AVVideoAverageBitRateKey] = Int(pixelsPerSecond * bitsPerPixel)
            }
            let output: [String: Any] = [
                AVVideoCodecKey: codec,
                AVVideoWidthKey: Int(size.width),
                AVVideoHeightKey: Int(size.height),
                AVVideoCompressionPropertiesKey: compression,
            ]
            if writer.canApply(outputSettings: output, forMediaType: .video) { return output }
        }
        throw ConversionError.failed("This Mac can't encode a video this large")
    }

    private static func supportedProperties(_ codec: CMVideoCodecType, _ size: CGSize) -> Set<String>? {
        var identifier: CFString?
        var properties: CFDictionary?
        let status = VTCopySupportedPropertyDictionaryForEncoder(
            width: Int32(size.width), height: Int32(size.height), codecType: codec, encoderSpecification: nil,
            encoderIDOut: &identifier, supportedPropertiesOut: &properties)
        guard status == noErr, let properties = properties as? [String: Any] else { return nil }
        return Set(properties.keys)
    }

    private static func audioLane(_ audio: MediaInput.Audio, bitRate: Int,
                                  reader: AVAssetReader, writer: AVAssetWriter) throws -> MediaLane {
        // AAC accepts these two rates at every bit rate used here.
        let sampleRate = audio.sampleRate.truncatingRemainder(dividingBy: 11_025) == 0 ? 44_100.0 : 48_000.0
        let channels = min(audio.channels, 2)
        let source = AVAssetReaderAudioMixOutput(audioTracks: audio.tracks, audioSettings: [
            AVFormatIDKey: kAudioFormatLinearPCM,
            AVSampleRateKey: sampleRate,
            AVNumberOfChannelsKey: channels,
            AVLinearPCMBitDepthKey: 32,
            AVLinearPCMIsFloatKey: true,
            AVLinearPCMIsNonInterleaved: false,
            AVLinearPCMIsBigEndianKey: false,
        ])
        let settings: [String: Any] = [
            AVFormatIDKey: kAudioFormatMPEG4AAC,
            AVSampleRateKey: sampleRate,
            AVNumberOfChannelsKey: channels,
            AVEncoderBitRateKey: channels == 1 ? max(48_000, bitRate / 2) : bitRate,
        ]
        guard writer.canApply(outputSettings: settings, forMediaType: .audio) else {
            throw ConversionError.failed("Couldn't convert the sound in this file")
        }
        let sink = AVAssetWriterInput(mediaType: .audio, outputSettings: settings)
        return try connect(source, sink, reader: reader, writer: writer)
    }

    private static func connect(_ source: AVAssetReaderOutput, _ sink: AVAssetWriterInput, reader: AVAssetReader,
                                writer: AVAssetWriter, frameRateLimit: Double? = nil) throws -> MediaLane {
        source.alwaysCopiesSampleData = false
        sink.expectsMediaDataInRealTime = false
        guard reader.canAdd(source), writer.canAdd(sink) else {
            throw ConversionError.failed("macOS can't convert the format inside this file")
        }
        reader.add(source)
        writer.add(sink)
        return MediaLane(source: source, sink: sink, frameRateLimit: frameRateLimit)
    }
}

extension String {
    var fourCharCode: FourCharCode { utf8.reduce(0) { $0 << 8 | FourCharCode($1) } }
}

/// One track on its way from the reader to the writer. All of its state is
/// touched on its own queue only, and read again once that queue is done.
private final class MediaLane: @unchecked Sendable {
    private let source: AVAssetReaderOutput
    private let sink: AVAssetWriterInput
    private let frameRateLimit: Double?
    private var nextFrameTime = -Double.infinity
    private var isFinished = false
    private(set) var didWrite = false
    private var completion: (@Sendable () -> Void)?
    private let queue = DispatchQueue(label: "app.notchflow.conversion.lane", qos: .userInitiated)

    init(source: AVAssetReaderOutput, sink: AVAssetWriterInput, frameRateLimit: Double?) {
        self.source = source
        self.sink = sink
        self.frameRateLimit = frameRateLimit
    }

    func start(progress: @escaping @Sendable (Double) -> Void,
               shouldStop: @escaping @Sendable () -> Bool, completion: @escaping @Sendable () -> Void) {
        queue.sync { self.completion = completion }
        sink.requestMediaDataWhenReady(on: queue) { [self] in
            guard !isFinished else { return }
            while sink.isReadyForMoreMediaData {
                guard !shouldStop(), let buffer = source.copyNextSampleBuffer() else { return finish() }
                // A buffer with no samples only marks a gap.
                guard CMSampleBufferGetNumSamples(buffer) > 0 else { continue }
                let time = CMSampleBufferGetPresentationTimeStamp(buffer).seconds
                if time.isFinite { progress(time) }
                guard isWanted(time) else { continue }
                guard sink.append(buffer) else { return finish() }
                didWrite = true
            }
        }
    }

    private func finish() {
        sink.markAsFinished()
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

    /// Drops frames that come faster than the limit, keeping an even beat.
    private func isWanted(_ time: Double) -> Bool {
        guard let frameRateLimit, time.isFinite else { return true }
        let interval = 1 / frameRateLimit
        guard time >= nextFrameTime - interval * 0.1 else { return false }
        nextFrameTime = nextFrameTime.isFinite
            ? max(nextFrameTime + interval, time + interval * 0.5)
            : time + interval
        return true
    }
}

/// The reader and writer together. Cancel them only once every lane has
/// stopped: neither may be cancelled while it is being read from or written to.
private final class MediaSession: @unchecked Sendable {
    private let reader: AVAssetReader
    private let writer: AVAssetWriter

    init(reader: AVAssetReader, writer: AVAssetWriter) {
        self.reader = reader
        self.writer = writer
    }

    var hasFailed: Bool { reader.status == .failed || writer.status == .failed }

    func cancel() {
        reader.cancelReading()
        if writer.status == .writing { writer.cancelWriting() }
    }
}
