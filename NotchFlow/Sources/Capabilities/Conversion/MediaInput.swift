import AVFoundation
import Foundation
import VideoToolbox

/// A video or audio file opened for reading, with what the converters need to
/// know about it already looked up.
struct MediaInput {
    struct Video {
        let track: AVAssetTrack
        let format: CMFormatDescription
        let codec: FourCharCode
        /// As shown on screen: rotated, and with non-square pixels squared.
        let displaySize: CGSize
        /// The encoded size, before rotation.
        let codedSize: CGSize
        let transform: CGAffineTransform
        let frameRate: Double
        /// The rate in its busiest stretch. Screen recordings only store a frame
        /// when something changed, so their average says little.
        let peakFrameRate: Double
        let isHDR: Bool
        /// Whether the whole track plays from its start, so its samples can be
        /// copied without bringing hidden material along.
        let isWhole: Bool

        /// Square pixels, shown at the size they are stored. Anything else
        /// has to be drawn frame by frame to come out right.
        var hasSquarePixels: Bool {
            let turned = CGRect(origin: .zero, size: codedSize).applying(transform).standardized.size
            return abs(turned.width - displaySize.width) < 2 && abs(turned.height - displaySize.height) < 2
        }
    }

    struct Audio {
        let tracks: [AVAssetTrack]
        let formats: [CMFormatDescription]
        let codecs: [FourCharCode]
        let sampleRate: Double
        let channels: Int
        let isWhole: Bool
    }

    enum Need { case video, audio }

    let asset: AVURLAsset
    let video: Video?
    let audio: Audio?
    let duration: Double

    // MARK: Opening

    /// Opens what macOS can read directly, and repacks Matroska, WebM, Flash
    /// and AVI files it cannot into a temporary movie first (no re-encoding).
    static func open(_ url: URL, need: Need, job: ConversionJob) throws -> MediaInput {
        registerDecoders
        let container = ContainerKind.sniff(url)
        let input: MediaInput
        if container.needsDemuxing {
            input = try repack(url, container: container, need: need, job: job)
        } else {
            do {
                input = try load(url, job: job)
            } catch where container == .avi && !job.isCancelled {
                // macOS reads only the oldest kinds of AVI itself. One of those
                // that still would not open is damaged, not unknown.
                let content = try? MovieRepacker.demux(url, container: container, headersOnly: true, job: job)
                if need != .audio, AVIDemuxer.isPlayable(content?.unsupportedVideo) { throw error }
                input = try repack(url, container: container, need: need, job: job)
            }
        }
        if need == .video, input.video == nil { throw ConversionError.failed("There is no video in this file") }
        if need == .audio, input.audio == nil { throw ConversionError.failed("This file has no sound to convert") }
        return input
    }

    private static func repack(_ url: URL, container: ContainerKind, need: Need, job: ConversionJob) throws -> MediaInput {
        let movie = try MovieRepacker.repack(url, container: container, audioOnly: need == .audio, job: job)
        return try load(movie, job: job)
    }

    /// VP9 and AV1 decoding are opt-in per process. AV1 also needs the hardware
    /// of an M3 or later; without it the reader fails and the row says so.
    private static let registerDecoders: Void = {
        VTRegisterSupplementalVideoDecoderIfAvailable(kCMVideoCodecType_VP9)
        VTRegisterSupplementalVideoDecoderIfAvailable(kCMVideoCodecType_AV1)
    }()

    private struct Loaded: @unchecked Sendable {
        var video: Video?
        var audio: Audio?
        var duration = 0.0
    }

    static func load(_ url: URL, job: ConversionJob) throws -> MediaInput {
        // A movie can name other files or web addresses as its media. A dropped
        // file gets to use only what is inside it.
        let asset = AVURLAsset(url: url, options: [
            AVURLAssetPreferPreciseDurationAndTimingKey: true,
            AVURLAssetReferenceRestrictionsKey: AVAssetReferenceRestrictions.forbidAll.rawValue,
        ])
        let loaded = try job.onCancel({ asset.cancelLoading() }) {
            try waitForAsync { () -> Loaded in
                let (tracks, duration, isProtected) = try await asset.load(.tracks, .duration, .hasProtectedContent)
                guard !isProtected else { throw ConversionError.failed("The file is copy-protected") }
                var result = Loaded()
                result.duration = duration.isNumeric ? max(0, duration.seconds) : 0
                for track in tracks where track.mediaType == .video && result.video == nil {
                    result.video = try await describeVideo(track)
                }
                result.audio = try await describeAudio(tracks.filter { $0.mediaType == .audio })
                return result
            }
        }
        try job.checkpoint()
        guard loaded.video != nil || loaded.audio != nil else {
            throw ConversionError.failed("There is no video or sound in this file")
        }
        return MediaInput(asset: asset, video: loaded.video, audio: loaded.audio, duration: loaded.duration)
    }

    private static func describeVideo(_ track: AVAssetTrack) async throws -> Video? {
        let (formats, natural, transform, rate, shortest, segments) = try await track.load(
            .formatDescriptions, .naturalSize, .preferredTransform, .nominalFrameRate, .minFrameDuration, .segments)
        guard let format = formats.first, natural.width >= 1, natural.height >= 1 else { return nil }
        let coded = CMVideoFormatDescriptionGetDimensions(format)
        let shown = CGRect(origin: .zero, size: natural).applying(transform).standardized.size
        guard max(natural.width, natural.height) <= 16_384 else { throw ConversionError.failed("The video is too large to convert") }
        let average = rate > 0 ? min(Double(rate), 240) : 30
        let peak = shortest.isNumeric && shortest.seconds > 0 ? min(1 / shortest.seconds, 240) : average
        let isHDR = try await track.load(.mediaCharacteristics).contains(.containsHDRVideo)
        return Video(track: track,
                     format: format,
                     codec: CMFormatDescriptionGetMediaSubType(format),
                     displaySize: shown,
                     codedSize: CGSize(width: Int(coded.width), height: Int(coded.height)),
                     transform: transform,
                     frameRate: average,
                     peakFrameRate: max(average, peak),
                     isHDR: isHDR,
                     isWhole: formats.count == 1 && isWhole(segments))
    }

    private static func describeAudio(_ tracks: [AVAssetTrack]) async throws -> Audio? {
        // Alternate languages are stored as disabled tracks; a screen
        // recording's microphone and system sound are both enabled.
        var enabled: [AVAssetTrack] = []
        for track in tracks where try await track.load(.isEnabled) { enabled.append(track) }
        if enabled.isEmpty { enabled = Array(tracks.prefix(1)) }

        var chosen: [AVAssetTrack] = []
        var chosenFormats: [CMFormatDescription] = []
        var codecs: [FourCharCode] = []
        var sampleRate = 0.0
        var channels = 0
        var whole = true
        for track in enabled {
            let (formats, segments) = try await track.load(.formatDescriptions, .segments)
            guard let format = formats.first,
                  let basic = CMAudioFormatDescriptionGetStreamBasicDescription(format)?.pointee else { continue }
            chosen.append(track)
            chosenFormats.append(format)
            codecs.append(CMFormatDescriptionGetMediaSubType(format))
            sampleRate = max(sampleRate, basic.mSampleRate)
            channels = max(channels, Int(basic.mChannelsPerFrame))
            whole = whole && formats.count == 1 && isWhole(segments)
        }
        guard !chosen.isEmpty else { return nil }
        return Audio(tracks: chosen, formats: chosenFormats, codecs: codecs, sampleRate: sampleRate > 0 ? sampleRate : 44_100,
                     channels: max(1, channels), isWhole: whole)
    }

    /// Encoders start a track a frame or two in, so a small offset is normal.
    /// More than that is a trim, and the part cut off is still in the file.
    private static func isWhole(_ segments: [AVAssetTrackSegment]) -> Bool {
        let used = segments.filter { !$0.isEmpty }
        guard used.count == 1, let mapping = used.first?.timeMapping else { return used.isEmpty }
        return mapping.source.start.seconds < 0.25 && abs(mapping.source.duration.seconds - mapping.target.duration.seconds) < 0.01
    }
}

/// What a media file is, by its first bytes rather than its name.
enum ContainerKind: Equatable {
    case matroska, flash, avi, other

    var needsDemuxing: Bool { self == .matroska || self == .flash }

    static func sniff(_ url: URL) -> ContainerKind {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return .other }
        defer { try? handle.close() }
        let head = [UInt8]((try? handle.read(upToCount: 12)) ?? Data())
        if head.starts(with: [0x1A, 0x45, 0xDF, 0xA3]) { return .matroska }
        if head.starts(with: Array("FLV".utf8)) { return .flash }
        if head.starts(with: Array("RIFF".utf8)), head.count == 12, Array(head[8..<12]) == Array("AVI ".utf8) { return .avi }
        return .other
    }
}
