import AVFoundation
import CoreMedia
import Foundation

/// Reads Flash Video: a flat list of tagged, timestamped packets.
enum FlashDemuxer {
    static func read(_ file: RandomAccessFile, headersOnly: Bool, job: ConversionJob) throws -> DemuxedMovie {
        var movie = DemuxedMovie(file: file)
        var head = ByteCursor(try file.read(at: 0, count: 9))
        _ = try head.take(5)
        var offset = UInt64(try head.bigEndian(4)) + 4
        var videoFormat: CMFormatDescription?
        var videoSamples: [DemuxedSample] = []
        var audioSource: DemuxedAudio.Source?
        var audioSamples: [DemuxedSample] = []
        var count = 0

        while offset + 11 <= file.length {
            count += 1
            if count % 512 == 0 { try job.checkpoint() }
            guard count <= DemuxedMovie.maximumSamples else { throw ConversionError.failed("The file is too large to convert") }
            if headersOnly, count > 64 { break }
            var tag = ByteCursor(try file.read(at: offset, count: 11))
            let type = try tag.byte() & 0x1F
            let size = try tag.bigEndian(3)
            let time = Int64(try tag.bigEndian(3) | Int(try tag.byte()) << 24) * 1_000_000
            let body = offset + 11
            // A recording that was cut off ends in half a packet.
            guard UInt64(size) <= file.length - body else { break }
            offset = body + UInt64(size) + 4

            if type == 9, size >= 5 {
                let start = [UInt8](try file.read(at: body, count: 5))
                let codec = start[0] & 0x0F
                guard start[0] & 0x80 == 0, codec == 7 || codec == 12 else {
                    movie.unsupportedVideo = codec == 2 ? "Sorenson Spark" : codec == 4 || codec == 5 ? "VP6" : "This video"
                    continue
                }
                if start[1] == 0 {
                    guard videoFormat == nil else { continue }
                    let configuration = try file.read(at: body + 5, count: size - 5)
                    videoFormat = codec == 7 ? try? VideoFormat.h264(configuration: configuration)
                        : try? VideoFormat.hevc(configuration: configuration)
                } else if start[1] == 1, size > 5 {
                    let raw = Int(start[2]) << 16 | Int(start[3]) << 8 | Int(start[4])
                    let shift = Int64(raw >= 1 << 23 ? raw - 1 << 24 : raw) * 1_000_000
                    videoSamples.append(DemuxedSample(offset: body + 5, size: size - 5, time: time + shift,
                                                      isKeyFrame: start[0] >> 4 == 1))
                }
            } else if type == 8, size >= 2 {
                let start = [UInt8](try file.read(at: body, count: 2))
                switch start[0] >> 4 {
                case 10:
                    if start[1] == 0 {
                        if audioSource == nil, size <= 1024 {
                            audioSource = try? AudioFormat.aac(configuration: try file.read(at: body + 2, count: size - 2))
                        }
                    } else if size > 2 {
                        audioSamples.append(DemuxedSample(offset: body + 2, size: size - 2, time: time, isKeyFrame: true))
                    }
                case 2:
                    if audioSource == nil {
                        let rate = [5512.5, 11_025, 22_050, 44_100][Int(start[0] >> 2 & 3)]
                        let format = try AudioFormat.compressed(kAudioFormatMPEGLayer3, sampleRate: rate,
                                                                channels: start[0] & 1 == 1 ? 2 : 1,
                                                                framesPerPacket: rate < 32_000 ? 576 : 1152)
                        audioSource = .packets(format, cookie: nil, skippedFrames: 0)
                    }
                    audioSamples.append(DemuxedSample(offset: body + 1, size: size - 1, time: time, isKeyFrame: true))
                default: movie.unsupportedAudio = "Nellymoser or Speex"
                }
            }
        }
        if let videoFormat, headersOnly || !videoSamples.isEmpty {
            movie.video = DemuxedVideo(format: videoFormat, samples: videoSamples)
        }
        if let audioSource, headersOnly || !audioSamples.isEmpty {
            movie.audio = DemuxedAudio(source: audioSource, samples: audioSamples)
        }
        return movie
    }
}

/// Reads the sound out of an AVI. The picture is macOS's to open or not: it
/// plays Motion JPEG and DV itself, and has no decoder for the DivX and Xvid
/// most other AVIs hold.
enum AVIDemuxer {
    static func isPlayable(_ codec: String?) -> Bool {
        ["MJPG", "MJPEG", "DVSD"].contains(codec?.uppercased() ?? "")
    }

    static func read(_ file: RandomAccessFile, headersOnly: Bool, job: ConversionJob) throws -> DemuxedMovie {
        var movie = DemuxedMovie(file: file)
        var stream = -1
        var streamType = ""
        var audioStream: Int?
        var format = Data()
        var chunks: [DemuxedSample] = []
        var offset: UInt64 = 0
        var count = 0

        walk: while offset + 8 <= file.length {
            count += 1
            if count % 512 == 0 { try job.checkpoint() }
            guard count <= DemuxedMovie.maximumSamples else { throw ConversionError.failed("The file is too large to convert") }
            var header = ByteCursor(try file.read(at: offset, count: 8))
            let id = String(decoding: try header.take(4), as: UTF8.self)
            let size = UInt64(try header.littleEndian(4))
            let body = offset + 8
            if id == "RIFF" || id == "LIST" {
                guard body + 4 <= file.length else { break }
                let kind = String(decoding: try file.read(at: body, count: 4), as: UTF8.self)
                if kind == "movi", headersOnly { break walk }
                // Everything that matters is inside a list, so go in.
                offset = kind == "INFO" ? body + size + size % 2 : body + 4
                continue
            }
            let available = min(size, file.length - body)
            switch id {
            case "strh":
                stream += 1
                if available >= 4 { streamType = String(decoding: try file.read(at: body, count: 4), as: UTF8.self) }
            case "strf":
                if streamType == "auds", audioStream == nil {
                    audioStream = stream
                    format = try file.read(at: body, count: Int(min(available, 256)))
                } else if streamType == "vids", available >= 20 {
                    let codec = String(decoding: try file.read(at: body + 16, count: 4), as: UTF8.self)
                    movie.unsupportedVideo = codec.filter { $0.isLetter || $0.isNumber }
                }
            default:
                if let audioStream, id.hasSuffix("wb"), Int(id.prefix(2)) == audioStream, available > 0 {
                    chunks.append(DemuxedSample(offset: body, size: Int(available), time: 0, isKeyFrame: true))
                }
            }
            offset = body + size + size % 2
        }
        guard audioStream != nil else { return movie }
        guard let kind = try? describe(format) else {
            movie.unsupportedAudio = "This AVI's sound"
            return movie
        }
        guard !headersOnly else {
            movie.audio = DemuxedAudio(source: .file(URL(fileURLWithPath: "/dev/null")), samples: [])
            return movie
        }
        guard !chunks.isEmpty else { return movie }

        // The chunks are arbitrary slices of one stream, so they are joined up
        // and opened as the bare audio file they make.
        let bare = try job.temporaryFile(extension: kind.fileExtension)
        let output = try FileHandle(creating: bare)
        let total = chunks.reduce(0) { $0 + $1.size }
        if let format = kind.linear {
            guard total < Int(UInt32.max) - 64 else { throw ConversionError.failed("The file is too large to convert") }
            try output.write(contentsOf: WAVHeader.data(for: format, byteCount: total))
        }
        for chunk in chunks {
            try job.checkpoint()
            guard chunk.size <= DemuxedMovie.maximumSampleSize else { throw RandomAccessFile.damaged }
            try output.write(contentsOf: try file.read(at: chunk.offset, count: chunk.size))
        }
        try output.close()
        movie.audio = DemuxedAudio(source: .file(bare), samples: [])
        return movie
    }

    private static func describe(_ format: Data) throws -> (fileExtension: String, linear: AudioStreamBasicDescription?) {
        var cursor = ByteCursor(format)
        let tag = try cursor.littleEndian(2), channels = try cursor.littleEndian(2), rate = try cursor.littleEndian(4)
        _ = try cursor.take(6)
        let bits = try cursor.littleEndian(2)
        switch tag {
        case 1: return ("wav", try AudioFormat.linear(sampleRate: Double(rate), channels: channels, bits: bits, isFloat: false))
        case 0x50: return ("mp2", nil)
        case 0x55: return ("mp3", nil)
        case 0x2000: return ("ac3", nil)
        default: throw RandomAccessFile.damaged
        }
    }
}

/// The 44 bytes in front of plain PCM.
enum WAVHeader {
    static func data(for format: AudioStreamBasicDescription, byteCount: Int) -> Data {
        let isFloat = format.mFormatFlags & kAudioFormatFlagIsFloat != 0
        let rate = UInt32(format.mSampleRate)
        var data = Data("RIFF".utf8) + UInt32(byteCount + byteCount % 2 + 36).littleEndianData + Data("WAVEfmt ".utf8)
        data += UInt32(16).littleEndianData + UInt16(isFloat ? 3 : 1).littleEndianData
        data += UInt16(format.mChannelsPerFrame).littleEndianData + rate.littleEndianData
        data += (rate * format.mBytesPerFrame).littleEndianData + UInt16(format.mBytesPerFrame).littleEndianData
        data += UInt16(format.mBitsPerChannel).littleEndianData
        return data + Data("data".utf8) + UInt32(byteCount).littleEndianData
    }
}
