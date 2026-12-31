import AVFoundation
import CoreMedia
import Foundation
import VideoToolbox

/// Reads Matroska and WebM. The file is walked once to index every frame by
/// position and time; the frames themselves are read later, one at a time, as
/// they are written into the movie AVFoundation can open.
struct MatroskaDemuxer {
    private struct Track {
        var number = 0
        var type = 0
        var codec = ""
        var configuration = Data()
        var isEnabled = true
        var isDefault = true
        var defaultDuration: Int64 = 0
        var width = 0, height = 0
        var displayWidth = 0, displayHeight = 0, displayUnit = 0
        var matrix = 2, transfer = 2, primaries = 2, range = 0
        var sampleRate = 8000.0
        var channels = 1
        var bitDepth = 16
        var strippedHeader = Data()
        var isUnreadable = false
    }

    private let file: RandomAccessFile
    private let job: ConversionJob
    private var position: UInt64 = 0
    private var timestampScale: Int64 = 1_000_000
    private var tracks: [Track] = []
    private var samples: [Int: [DemuxedSample]] = [:]
    private var sampleCount = 0
    private var clusterTime: Int64 = 0

    static func read(_ file: RandomAccessFile, headersOnly: Bool, job: ConversionJob) throws -> DemuxedMovie {
        var demuxer = MatroskaDemuxer(file: file, job: job)
        return try demuxer.read(headersOnly: headersOnly)
    }

    private init(file: RandomAccessFile, job: ConversionJob) {
        self.file = file
        self.job = job
    }

    // MARK: Elements

    private enum ID {
        static let segment = 0x18538067, cluster = 0x1F43B675, info = 0x1549A966, tracks = 0x1654AE6B
        static let clusterTime = 0xE7, simpleBlock = 0xA3, blockGroup = 0xA0, block = 0xA1, reference = 0xFB
        static let timestampScale = 0x2AD7B1, trackEntry = 0xAE
    }

    /// An element header: its ID and where its body is. A size of nil means
    /// "until something that cannot be inside it", as live recordings write.
    private func header(at offset: UInt64, limit: UInt64) throws -> (id: Int, body: UInt64, size: UInt64?) {
        let first = try file.byte(at: offset)
        let idLength = first.leadingZeroBitCount + 1
        guard idLength <= 4 else { throw RandomAccessFile.damaged }
        var id = Int(first)
        for index in 1..<idLength { id = id << 8 | Int(try file.byte(at: offset + UInt64(index))) }

        let start = offset + UInt64(idLength)
        let sizeByte = try file.byte(at: start)
        let sizeLength = sizeByte.leadingZeroBitCount + 1
        guard sizeLength <= 8 else { throw RandomAccessFile.damaged }
        var size = UInt64(sizeByte) & (1 << UInt64(8 - sizeLength) - 1)
        for index in 1..<sizeLength { size = size << 8 | UInt64(try file.byte(at: start + UInt64(index))) }
        let body = start + UInt64(sizeLength)
        let isUnknown = size == 1 << UInt64(7 * sizeLength) - 1
        if isUnknown { return (id, body, nil) }
        guard body <= limit, size <= limit - body else {
            // The last cluster of an interrupted download or recording.
            return (id, body, limit > body ? limit - body : 0)
        }
        return (id, body, size)
    }

    private func children(of body: UInt64, size: UInt64, _ visit: (Int, UInt64, Int) throws -> Void) throws {
        var offset = body
        let end = body + size
        while offset < end {
            let child = try header(at: offset, limit: end)
            guard let size = child.size, size <= UInt64(Int32.max) else { throw RandomAccessFile.damaged }
            try visit(child.id, child.body, Int(size))
            offset = child.body + size
        }
    }

    private func integer(_ body: UInt64, _ size: Int) throws -> Int {
        guard size <= 8 else { throw RandomAccessFile.damaged }
        var value: UInt64 = 0
        for index in 0..<size { value = value << 8 | UInt64(try file.byte(at: body + UInt64(index))) }
        return Int(truncatingIfNeeded: value)
    }

    private func number(_ body: UInt64, _ size: Int) throws -> Double {
        let bits = UInt64(bitPattern: Int64(try integer(body, size)))
        switch size {
        case 4: return Double(Float(bitPattern: UInt32(truncatingIfNeeded: bits)))
        case 8: return Double(bitPattern: bits)
        default: return 0
        }
    }

    private func bytes(_ body: UInt64, _ size: Int, atMost limit: Int = 1024 * 1024) throws -> Data {
        guard size <= limit else { throw RandomAccessFile.damaged }
        return try file.read(at: body, count: size)
    }

    // MARK: The walk

    private mutating func read(headersOnly: Bool) throws -> DemuxedMovie {
        var steps = 0
        // Segments and clusters are entered rather than skipped, which also
        // takes care of the ones with no stated size.
        while position < file.length {
            steps += 1
            if steps % 512 == 0 { try job.checkpoint() }
            guard let element = try? header(at: position, limit: file.length) else { break }
            switch element.id {
            case ID.segment, ID.cluster:
                if headersOnly, element.id == ID.cluster, !tracks.isEmpty { return try movie(headersOnly: true) }
                position = element.body
                continue
            case ID.info:
                try readInfo(element.body, element.size ?? 0)
            case ID.tracks:
                try readTracks(element.body, element.size ?? 0)
            case ID.clusterTime:
                clusterTime = Int64(try integer(element.body, Int(min(element.size ?? 0, 9))))
            case ID.simpleBlock:
                try readBlock(element.body, element.size ?? 0, isKeyFrame: nil)
            case ID.blockGroup:
                try readGroup(element.body, element.size ?? 0)
            default: break
            }
            guard let size = element.size else { break }
            position = element.body + size
        }
        return try movie(headersOnly: headersOnly)
    }

    private mutating func readInfo(_ body: UInt64, _ size: UInt64) throws {
        var scale = timestampScale
        try children(of: body, size: size) { id, body, size in
            if id == ID.timestampScale { scale = Int64(try integer(body, size)) }
        }
        guard scale > 0, scale <= 1_000_000_000 else { throw RandomAccessFile.damaged }
        timestampScale = scale
    }

    private mutating func readTracks(_ body: UInt64, _ size: UInt64) throws {
        var found: [Track] = []
        try children(of: body, size: size) { id, body, size in
            guard id == ID.trackEntry, found.count < 128 else { return }
            var track = Track()
            try children(of: body, size: UInt64(size)) { id, body, size in
                switch id {
                case 0xD7: track.number = try integer(body, size)
                case 0x83: track.type = try integer(body, size)
                case 0x86: track.codec = String(decoding: try bytes(body, size, atMost: 256), as: UTF8.self)
                    .trimmingCharacters(in: CharacterSet(charactersIn: "\0"))
                case 0x63A2: track.configuration = try bytes(body, size)
                case 0xB9: track.isEnabled = try integer(body, size) != 0
                case 0x88: track.isDefault = try integer(body, size) != 0
                case 0x23E383: track.defaultDuration = Int64(try integer(body, size))
                case 0xE0: try readVideo(body, size, into: &track)
                case 0xE1: try readAudio(body, size, into: &track)
                case 0x6D80: try readEncodings(body, size, into: &track)
                default: break
                }
            }
            found.append(track)
        }
        tracks = found
    }

    private func readVideo(_ body: UInt64, _ size: Int, into track: inout Track) throws {
        try children(of: body, size: UInt64(size)) { id, body, size in
            switch id {
            case 0xB0: track.width = try integer(body, size)
            case 0xBA: track.height = try integer(body, size)
            case 0x54B0: track.displayWidth = try integer(body, size)
            case 0x54BA: track.displayHeight = try integer(body, size)
            case 0x54B2: track.displayUnit = try integer(body, size)
            case 0x55B0:
                try children(of: body, size: UInt64(size)) { id, body, size in
                    switch id {
                    case 0x55B1: track.matrix = try integer(body, size)
                    case 0x55B9: track.range = try integer(body, size)
                    case 0x55BA: track.transfer = try integer(body, size)
                    case 0x55BB: track.primaries = try integer(body, size)
                    default: break
                    }
                }
            default: break
            }
        }
    }

    private func readAudio(_ body: UInt64, _ size: Int, into track: inout Track) throws {
        try children(of: body, size: UInt64(size)) { id, body, size in
            switch id {
            case 0xB5: track.sampleRate = try number(body, size)
            case 0x9F: track.channels = try integer(body, size)
            case 0x6264: track.bitDepth = try integer(body, size)
            default: break
            }
        }
    }

    /// The only encoding in real use strips identical leading bytes from every
    /// frame. Zlib-packed or encrypted tracks are left out.
    private func readEncodings(_ body: UInt64, _ size: Int, into track: inout Track) throws {
        try children(of: body, size: UInt64(size)) { id, body, size in
            guard id == 0x6240 else { return }
            var algorithm = 0
            var settings = Data()
            var isCompression = true
            try children(of: body, size: UInt64(size)) { id, body, size in
                if id == 0x5033 { isCompression = try integer(body, size) == 0 }
                guard id == 0x5034 else { return }
                try children(of: body, size: UInt64(size)) { id, body, size in
                    if id == 0x4254 { algorithm = try integer(body, size) }
                    if id == 0x4255 { settings = try bytes(body, size, atMost: 4096) }
                }
            }
            if isCompression, algorithm == 3 { track.strippedHeader = settings } else { track.isUnreadable = true }
        }
    }

    // MARK: Blocks

    private mutating func readGroup(_ body: UInt64, _ size: UInt64) throws {
        var block: (UInt64, Int)?
        var isReferencing = false
        try children(of: body, size: size) { id, body, size in
            if id == ID.block { block = (body, size) }
            if id == ID.reference { isReferencing = true }
        }
        if let block { try readBlock(block.0, UInt64(block.1), isKeyFrame: !isReferencing) }
    }

    private mutating func readBlock(_ body: UInt64, _ size: UInt64, isKeyFrame: Bool?) throws {
        let end = body + size
        var offset = body
        let first = try file.byte(at: offset)
        let numberLength = first.leadingZeroBitCount + 1
        guard numberLength <= 8, size > UInt64(numberLength + 3) else { return }
        var number = Int(first) & (1 << (8 - numberLength) - 1)
        for index in 1..<numberLength { number = number << 8 | Int(try file.byte(at: offset + UInt64(index))) }
        offset += UInt64(numberLength)
        let relative = Int16(bitPattern: UInt16(try file.byte(at: offset)) << 8 | UInt16(try file.byte(at: offset + 1)))
        let flags = try file.byte(at: offset + 2)
        offset += 3

        let (ticks, overflow) = (clusterTime &+ Int64(relative)).multipliedReportingOverflow(by: timestampScale)
        guard !overflow else { throw RandomAccessFile.damaged }
        let sizes = try frameSizes(lacing: Int(flags >> 1 & 3), offset: &offset, end: end)
        let duration = tracks.first { $0.number == number }?.defaultDuration ?? 0
        for (index, size) in sizes.enumerated() {
            guard size >= 0, UInt64(size) <= end - offset else { throw RandomAccessFile.damaged }
            guard size <= DemuxedMovie.maximumSampleSize, sampleCount < DemuxedMovie.maximumSamples else {
                throw ConversionError.failed("The file is too large to convert")
            }
            if size > 0 {
                samples[number, default: []].append(DemuxedSample(
                    offset: offset, size: size, time: ticks &+ Int64(index) &* duration,
                    isKeyFrame: isKeyFrame ?? (flags & 0x80 != 0)))
                sampleCount += 1
            }
            offset += UInt64(size)
        }
    }

    /// Several small frames can share a block, with their sizes packed in one
    /// of three ways.
    private func frameSizes(lacing: Int, offset: inout UInt64, end: UInt64) throws -> [Int] {
        guard lacing != 0 else { return [Int(end - offset)] }
        let count = Int(try file.byte(at: offset)) + 1
        offset += 1
        var sizes: [Int] = []
        switch lacing {
        case 2:
            guard (end - offset) % UInt64(count) == 0 else { throw RandomAccessFile.damaged }
            return [Int](repeating: Int(end - offset) / count, count: count)
        case 1:
            for _ in 0..<count - 1 {
                var size = 0
                while true {
                    let byte = Int(try file.byte(at: offset))
                    offset += 1
                    size += byte
                    if byte < 255 { break }
                }
                sizes.append(size)
            }
        default:
            for index in 0..<count - 1 {
                let first = try file.byte(at: offset)
                let length = first.leadingZeroBitCount + 1
                guard length <= 4 else { throw RandomAccessFile.damaged }
                var value = Int(first) & (1 << (8 - length) - 1)
                for byte in 1..<length { value = value << 8 | Int(try file.byte(at: offset + UInt64(byte))) }
                offset += UInt64(length)
                // After the first, sizes are stored as signed differences.
                sizes.append(index == 0 ? value : sizes[index - 1] + value - (1 << (7 * length - 1) - 1))
            }
        }
        let used = sizes.reduce(0, &+)
        guard offset <= end, sizes.allSatisfy({ $0 >= 0 }), used >= 0, UInt64(used) <= end - offset else {
            throw RandomAccessFile.damaged
        }
        sizes.append(Int(end - offset) - used)
        return sizes
    }

    // MARK: Tracks macOS can take

    private func movie(headersOnly: Bool) throws -> DemuxedMovie {
        var movie = DemuxedMovie(file: file)
        func pick(_ type: Int) -> Track? {
            let candidates = tracks.filter { $0.type == type && $0.isEnabled }
            return candidates.first(where: \.isDefault) ?? candidates.first
        }
        if let track = pick(1) {
            let found = samples[track.number] ?? []
            if track.isUnreadable || !Self.isDecodable(video: track.codec) {
                movie.unsupportedVideo = Self.name(track.codec)
            } else if headersOnly || !found.isEmpty {
                let first = try found.first.map { track.strippedHeader + (try file.read(at: $0.offset, count: min($0.size, 64))) } ?? Data()
                do {
                    movie.video = DemuxedVideo(format: try videoFormat(track, firstFrame: first), samples: found, prefix: track.strippedHeader)
                } catch { movie.unsupportedVideo = Self.name(track.codec) }
            }
        }
        if let track = pick(2) {
            let found = samples[track.number] ?? []
            if track.isUnreadable {
                movie.unsupportedAudio = Self.name(track.codec)
            } else if headersOnly || !found.isEmpty {
                let first = try found.first.map { track.strippedHeader + (try file.read(at: $0.offset, count: min($0.size, 64))) } ?? Data()
                if let source = try? audioSource(track, firstFrame: first) {
                    movie.audio = DemuxedAudio(source: source, samples: found, prefix: track.strippedHeader)
                } else {
                    movie.unsupportedAudio = Self.name(track.codec)
                }
            }
        }
        return movie
    }

    private static func isDecodable(video codec: String) -> Bool {
        switch codec {
        case "V_MPEG4/ISO/AVC", "V_MPEGH/ISO/HEVC", "V_VP9", "V_MJPEG": return true
        case "V_AV1": return VTIsHardwareDecodeSupported(kCMVideoCodecType_AV1)
        default: return false
        }
    }

    /// "V_VP8" to "VP8", for the sentence that says what cannot be decoded.
    private static func name(_ codec: String) -> String {
        let trimmed = codec.dropFirst(2).split(separator: "/").first.map(String.init) ?? "this"
        return trimmed.prefix(16).filter { $0.isLetter || $0.isNumber || $0 == "_" }
    }

    private func videoFormat(_ track: Track, firstFrame: Data) throws -> CMFormatDescription {
        switch track.codec {
        case "V_MPEG4/ISO/AVC": return try VideoFormat.h264(configuration: track.configuration)
        case "V_MPEGH/ISO/HEVC": return try VideoFormat.hevc(configuration: track.configuration)
        case "V_VP9":
            return try VideoFormat.other(kCMVideoCodecType_VP9, width: track.width, height: track.height,
                                         atoms: ["vpcC": VideoFormat.vp9Configuration(firstFrame: firstFrame)],
                                         extensions: extensions(track))
        case "V_AV1":
            return try VideoFormat.other(kCMVideoCodecType_AV1, width: track.width, height: track.height,
                                         atoms: ["av1C": track.configuration], extensions: extensions(track))
        default:
            return try VideoFormat.other(kCMVideoCodecType_JPEG, width: track.width, height: track.height, atoms: [:],
                                         extensions: extensions(track))
        }
    }

    private func extensions(_ track: Track) -> [CFString: Any] {
        var result: [CFString: Any] = [:]
        if let value = CVColorPrimariesGetStringForIntegerCodePoint(Int32(clamping: track.primaries))?.takeUnretainedValue(), track.primaries != 2 {
            result[kCMFormatDescriptionExtension_ColorPrimaries] = value
        }
        if let value = CVTransferFunctionGetStringForIntegerCodePoint(Int32(clamping: track.transfer))?.takeUnretainedValue(), track.transfer != 2 {
            result[kCMFormatDescriptionExtension_TransferFunction] = value
        }
        if let value = CVYCbCrMatrixGetStringForIntegerCodePoint(Int32(clamping: track.matrix))?.takeUnretainedValue(), track.matrix != 2 {
            result[kCMFormatDescriptionExtension_YCbCrMatrix] = value
        }
        if track.range == 2 { result[kCMFormatDescriptionExtension_FullRangeVideo] = true }
        // Display sizes in units other than pixels are only a ratio.
        if track.displayWidth > 0, track.displayHeight > 0, track.displayUnit <= 3 {
            let horizontal = track.displayWidth &* track.height, vertical = track.displayHeight &* track.width
            if horizontal > 0, vertical > 0, abs(Double(horizontal) / Double(vertical) - 1) > 0.005 {
                result[kCMFormatDescriptionExtension_PixelAspectRatio] = [
                    kCMFormatDescriptionKey_PixelAspectRatioHorizontalSpacing: horizontal,
                    kCMFormatDescriptionKey_PixelAspectRatioVerticalSpacing: vertical,
                ]
            }
        }
        return result
    }

    private func audioSource(_ track: Track, firstFrame: Data) throws -> DemuxedAudio.Source {
        let rate = track.sampleRate, channels = track.channels
        func packets(_ codec: AudioFormatID, frames: Int, rate: Double = rate, cookie: Data? = nil, skip: Int = 0) throws -> DemuxedAudio.Source {
            guard AudioFormat.decodable.contains(codec) else { throw ConversionError.failed("") }
            return .packets(try AudioFormat.compressed(codec, sampleRate: rate, channels: channels, framesPerPacket: frames),
                            cookie: cookie, skippedFrames: skip)
        }
        switch track.codec {
        case "A_AAC": return try AudioFormat.aac(configuration: track.configuration)
        case "A_MPEG/L3": return try packets(kAudioFormatMPEGLayer3, frames: rate < 32_000 ? 576 : 1152)
        case "A_MPEG/L2": return try packets(kAudioFormatMPEGLayer2, frames: 1152)
        case "A_AC3": return try packets(kAudioFormatAC3, frames: 1536)
        case "A_EAC3": return try packets(kAudioFormatEnhancedAC3, frames: 1536)
        case "A_OPUS":
            let head = [UInt8](track.configuration)
            let skip = head.count >= 12 ? Int(head[10]) | Int(head[11]) << 8 : 0
            return try packets(kAudioFormatOpus, frames: 0, rate: 48_000, cookie: track.configuration, skip: skip)
        case "A_FLAC":
            // "fLaC", a block header, then the stream's block size and depth.
            var info = ByteCursor(track.configuration)
            _ = try info.take(10)
            let blockSize = try info.bigEndian(2)
            _ = try info.take(8)
            let depth = (try info.bigEndian(2) >> 4 & 0x1F) + 1
            var format = try AudioFormat.compressed(kAudioFormatFLAC, sampleRate: rate, channels: channels, framesPerPacket: blockSize)
            format.mFormatFlags = depth <= 16 ? kAppleLosslessFormatFlag_16BitSourceData
                : depth <= 20 ? kAppleLosslessFormatFlag_20BitSourceData
                : depth <= 24 ? kAppleLosslessFormatFlag_24BitSourceData : kAppleLosslessFormatFlag_32BitSourceData
            return .packets(format, cookie: track.configuration, skippedFrames: 0)
        case "A_VORBIS": return try packets(AudioFormat.vorbis, frames: 0, cookie: track.configuration)
        case "A_PCM/INT/LIT":
            return .packets(try AudioFormat.linear(sampleRate: rate, channels: channels, bits: track.bitDepth, isFloat: false),
                            cookie: nil, skippedFrames: 0)
        case "A_PCM/FLOAT/IEEE":
            return .packets(try AudioFormat.linear(sampleRate: rate, channels: channels, bits: track.bitDepth, isFloat: true),
                            cookie: nil, skippedFrames: 0)
        default: throw ConversionError.failed("")
        }
    }
}
