import AVFoundation
import CoreMedia
import Foundation

/// A file read at any position, for the container parsers. Every read is
/// checked against the real length of the file, so a header that lies about a
/// size gets an error rather than memory it should not see.
final class RandomAccessFile: @unchecked Sendable {
    let length: UInt64
    private let descriptor: Int32
    private var window: [UInt8] = []
    private var windowStart: UInt64 = 0

    init(_ url: URL) throws {
        descriptor = open(url.path, O_RDONLY | O_CLOEXEC)
        guard descriptor >= 0 else { throw ConversionOutput.posixError() }
        var info = stat()
        guard fstat(descriptor, &info) == 0, info.st_mode & S_IFMT == S_IFREG else {
            close(descriptor)
            throw ConversionError.failed("The file can't be read")
        }
        length = UInt64(info.st_size)
    }

    deinit { close(descriptor) }

    /// Reads exactly `count` bytes. Safe to call from several threads.
    func read(at offset: UInt64, count: Int) throws -> Data {
        guard count >= 0, offset <= length, UInt64(count) <= length - offset else { throw Self.damaged }
        var data = Data(count: count)
        try data.withUnsafeMutableBytes { buffer in
            var done = 0
            while done < count {
                let got = pread(descriptor, buffer.baseAddress! + done, count - done, off_t(offset) + off_t(done))
                if got < 0, errno == EINTR { continue }
                guard got > 0 else { throw got < 0 ? ConversionOutput.posixError() : Self.damaged }
                done += got
            }
        }
        return data
    }

    /// One byte through a small read-ahead window, for walking headers. Single
    /// threaded, unlike `read(at:count:)`.
    func byte(at offset: UInt64) throws -> UInt8 {
        if offset < windowStart || offset >= windowStart + UInt64(window.count) {
            guard offset < length else { throw Self.damaged }
            window = [UInt8](try read(at: offset, count: Int(min(4096, length - offset))))
            windowStart = offset
        }
        return window[Int(offset - windowStart)]
    }

    static let damaged = ConversionError.failed("The file is damaged or incomplete")
}

/// Big-endian numbers from bytes that may be shorter than promised.
struct ByteCursor {
    private let bytes: [UInt8]
    private(set) var position = 0

    init(_ data: Data) { bytes = [UInt8](data) }

    var remaining: Int { bytes.count - position }

    mutating func byte() throws -> UInt8 {
        guard position < bytes.count else { throw RandomAccessFile.damaged }
        defer { position += 1 }
        return bytes[position]
    }

    mutating func bigEndian(_ count: Int) throws -> Int {
        var value = 0
        for _ in 0..<count { value = value << 8 | Int(try byte()) }
        return value
    }

    mutating func littleEndian(_ count: Int) throws -> Int {
        var value = 0
        for index in 0..<count { value |= Int(try byte()) << (8 * index) }
        return value
    }

    mutating func take(_ count: Int) throws -> Data {
        guard count >= 0, count <= remaining else { throw RandomAccessFile.damaged }
        defer { position += count }
        return Data(bytes[position..<position + count])
    }
}

/// One compressed frame's place in the file.
struct DemuxedSample {
    var offset: UInt64
    var size: Int
    /// When it is shown, in nanoseconds.
    var time: Int64
    var isKeyFrame: Bool
}

struct DemuxedVideo {
    var format: CMFormatDescription
    var samples: [DemuxedSample]
    /// Bytes some files strip from the front of every frame.
    var prefix = Data()
}

struct DemuxedAudio {
    enum Source {
        /// AAC frames, copied as they are.
        case aac(format: CMFormatDescription, sampleRate: Double, framesPerPacket: Int)
        /// Anything else is decoded to PCM on the way.
        case packets(AudioStreamBasicDescription, cookie: Data?, skippedFrames: Int)
        /// A bare MP3, AC-3 or WAV stream written to a scratch file.
        case file(URL)
    }

    var source: Source
    var samples: [DemuxedSample]
    var prefix = Data()
}

struct DemuxedMovie {
    let file: RandomAccessFile
    var video: DemuxedVideo?
    var audio: DemuxedAudio?
    /// Named when a track is there but macOS has no decoder for it.
    var unsupportedVideo: String?
    var unsupportedAudio: String?

    /// More frames than any real recording; a crafted file could otherwise
    /// make the index itself fill memory.
    static let maximumSamples = 4_000_000
    static let maximumSampleSize = 64 * 1024 * 1024
}

// MARK: - Describing compressed video to macOS

enum VideoFormat {
    /// From an `avcC` or `hvcC` record. The parameter sets inside carry the
    /// real picture size and colour, so they are handed over rather than the
    /// record itself.
    static func h264(configuration: Data) throws -> CMFormatDescription {
        var cursor = ByteCursor(configuration)
        _ = try cursor.take(4)
        let lengthSize = Int(try cursor.byte() & 3) + 1
        var sets: [[UInt8]] = []
        for _ in 0..<Int(try cursor.byte() & 0x1F) { sets.append([UInt8](try cursor.take(try cursor.bigEndian(2)))) }
        for _ in 0..<Int(try cursor.byte()) { sets.append([UInt8](try cursor.take(try cursor.bigEndian(2)))) }
        return try fromParameterSets(sets) { count, pointers, sizes, result in
            CMVideoFormatDescriptionCreateFromH264ParameterSets(
                allocator: nil, parameterSetCount: count, parameterSetPointers: pointers, parameterSetSizes: sizes,
                nalUnitHeaderLength: Int32(lengthSize), formatDescriptionOut: result)
        }
    }

    static func hevc(configuration: Data) throws -> CMFormatDescription {
        var cursor = ByteCursor(configuration)
        _ = try cursor.take(21)
        let lengthSize = Int(try cursor.byte() & 3) + 1
        var sets: [[UInt8]] = []
        for _ in 0..<Int(try cursor.byte()) {
            let type = Int(try cursor.byte() & 0x3F)
            for _ in 0..<(try cursor.bigEndian(2)) {
                let unit = [UInt8](try cursor.take(try cursor.bigEndian(2)))
                // Video, sequence and picture parameters only.
                if (32...34).contains(type) { sets.append(unit) }
            }
        }
        return try fromParameterSets(sets) { count, pointers, sizes, result in
            CMVideoFormatDescriptionCreateFromHEVCParameterSets(
                allocator: nil, parameterSetCount: count, parameterSetPointers: pointers, parameterSetSizes: sizes,
                nalUnitHeaderLength: Int32(lengthSize), extensions: nil, formatDescriptionOut: result)
        }
    }

    private static func fromParameterSets(
        _ sets: [[UInt8]],
        _ create: (Int, UnsafePointer<UnsafePointer<UInt8>>, UnsafePointer<Int>, UnsafeMutablePointer<CMFormatDescription?>) -> OSStatus
    ) throws -> CMFormatDescription {
        guard !sets.isEmpty, sets.allSatisfy({ !$0.isEmpty }) else { throw RandomAccessFile.damaged }
        let joined = sets.flatMap { $0 }
        var result: CMFormatDescription?
        let status = joined.withUnsafeBufferPointer { bytes -> OSStatus in
            var pointers: [UnsafePointer<UInt8>] = []
            var start = bytes.baseAddress!
            for set in sets { pointers.append(start); start += set.count }
            return create(sets.count, pointers, sets.map(\.count), &result)
        }
        guard status == noErr, let result else { throw ConversionError.failed("macOS can't decode this video's format") }
        return result
    }

    /// Any other codec: its fourcc, its size and its configuration atom.
    static func other(_ codec: CMVideoCodecType, width: Int, height: Int, atoms: [String: Data],
                      extensions: [CFString: Any] = [:]) throws -> CMFormatDescription {
        guard (1...16_384).contains(width), (1...16_384).contains(height) else { throw RandomAccessFile.damaged }
        var all = extensions
        if !atoms.isEmpty { all[kCMFormatDescriptionExtension_SampleDescriptionExtensionAtoms] = atoms }
        var result: CMFormatDescription?
        let status = CMVideoFormatDescriptionCreate(allocator: nil, codecType: codec, width: Int32(width), height: Int32(height),
                                                    extensions: all as CFDictionary, formatDescriptionOut: &result)
        guard status == noErr, let result else { throw ConversionError.failed("macOS can't decode this video's format") }
        return result
    }

    /// The `vpcC` record VP9 needs in a movie, from the profile in the first
    /// frame's header.
    static func vp9Configuration(firstFrame: Data) -> Data {
        let first = firstFrame.first ?? 0
        let profile = (first >> 5 & 1) | (first >> 4 & 1) << 1
        let depth: UInt8 = profile >= 2 ? 10 : 8
        let chroma: UInt8 = profile & 1 == 1 ? 3 : 1
        // Version 1, level unknown (4.1 covers what gets dropped here), and
        // "unspecified" colour, which leaves it to the track's own values.
        return Data([1, 0, 0, 0, profile, 41, depth << 4 | chroma << 1, 2, 2, 2, 0, 0])
    }

    static func esds(objectType: UInt8, streamType: UInt8, configuration: Data) -> Data {
        func descriptor(_ tag: UInt8, _ body: Data) -> Data {
            // Seven bits to a byte, all but the last marked as continued.
            var head = Data([tag])
            for shift in [21, 14, 7, 0] {
                let part = UInt8(body.count >> shift & 0x7F)
                head.append(shift > 0 ? part | 0x80 : part)
            }
            return head + body
        }
        var decoder = Data([objectType, streamType << 2 | 1])
        decoder += Data(count: 11)
        decoder += descriptor(5, configuration)
        var stream = Data(count: 3)
        stream += descriptor(4, decoder)
        stream += descriptor(6, Data([2]))
        return descriptor(3, stream)
    }
}

// MARK: - Describing compressed audio

enum AudioFormat {
    /// AAC from its two-byte (or longer) AudioSpecificConfig.
    static func aac(configuration: Data) throws -> DemuxedAudio.Source {
        let cookie = VideoFormat.esds(objectType: 0x40, streamType: 5, configuration: configuration)
        var description = AudioStreamBasicDescription()
        var size = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
        let status = cookie.withUnsafeBytes {
            AudioFormatGetProperty(kAudioFormatProperty_ASBDFromESDS, UInt32($0.count), $0.baseAddress, &size, &description)
        }
        guard status == noErr, description.mSampleRate >= 4000, description.mSampleRate <= 192_000,
              (1...8).contains(description.mChannelsPerFrame) else { throw RandomAccessFile.damaged }
        var format: CMFormatDescription?
        let created = cookie.withUnsafeBytes { bytes in
            CMAudioFormatDescriptionCreate(allocator: nil, asbd: &description, layoutSize: 0, layout: nil,
                                           magicCookieSize: bytes.count, magicCookie: bytes.baseAddress,
                                           extensions: nil, formatDescriptionOut: &format)
        }
        guard created == noErr, let format else { throw ConversionError.failed("macOS can't decode this file's sound") }
        return .aac(format: format, sampleRate: description.mSampleRate,
                    framesPerPacket: max(1, Int(description.mFramesPerPacket)))
    }

    static func compressed(_ codec: AudioFormatID, sampleRate: Double, channels: Int, framesPerPacket: Int) throws -> AudioStreamBasicDescription {
        guard (4000...192_000).contains(sampleRate), (1...8).contains(channels) else { throw RandomAccessFile.damaged }
        return AudioStreamBasicDescription(mSampleRate: sampleRate, mFormatID: codec, mFormatFlags: 0, mBytesPerPacket: 0,
                                           mFramesPerPacket: UInt32(framesPerPacket), mBytesPerFrame: 0,
                                           mChannelsPerFrame: UInt32(channels), mBitsPerChannel: 0, mReserved: 0)
    }

    static func linear(sampleRate: Double, channels: Int, bits: Int, isFloat: Bool, isBigEndian: Bool = false) throws -> AudioStreamBasicDescription {
        guard (4000...384_000).contains(sampleRate), (1...8).contains(channels), [8, 16, 24, 32, 64].contains(bits) else {
            throw RandomAccessFile.damaged
        }
        var flags = kAudioFormatFlagIsPacked
        if isFloat { flags |= kAudioFormatFlagIsFloat } else if bits > 8 { flags |= kAudioFormatFlagIsSignedInteger }
        if isBigEndian { flags |= kAudioFormatFlagIsBigEndian }
        let frame = UInt32(channels * bits / 8)
        return AudioStreamBasicDescription(mSampleRate: sampleRate, mFormatID: kAudioFormatLinearPCM, mFormatFlags: flags,
                                           mBytesPerPacket: frame, mFramesPerPacket: 1, mBytesPerFrame: frame,
                                           mChannelsPerFrame: UInt32(channels), mBitsPerChannel: UInt32(bits), mReserved: 0)
    }

    /// Codecs Core Audio on this version of macOS can decode. Vorbis arrived
    /// after macOS 14, so it cannot be taken for granted.
    static let decodable: Set<AudioFormatID> = {
        var size: UInt32 = 0
        guard AudioFormatGetPropertyInfo(kAudioFormatProperty_DecodeFormatIDs, 0, nil, &size) == noErr else { return [] }
        var ids = [AudioFormatID](repeating: 0, count: Int(size) / MemoryLayout<AudioFormatID>.size)
        guard AudioFormatGetProperty(kAudioFormatProperty_DecodeFormatIDs, 0, nil, &size, &ids) == noErr else { return [] }
        return Set(ids)
    }()

    static let vorbis: AudioFormatID = "vorb".fourCharCode
}
