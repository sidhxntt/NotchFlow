import AVFoundation
import Foundation

/// Sound to MP3 and WAV, from an audio file or from a video's sound track.
enum AudioFileConverter {
    // MARK: MP3

    static func convertToMP3(_ input: URL, output: URL, job: ConversionJob) throws {
        let media = try MediaInput.open(input, need: .audio, job: job)
        guard let audio = media.audio else { return }
        let sampleRate = MP3Encoder.sampleRate(for: audio.sampleRate)
        let channels = min(audio.channels, 2)
        let source = try AssetPCMSource(media, audio: audio, sampleRate: Double(sampleRate), channels: channels, job: job)

        let file = try FileHandle(creating: output)
        let tag = try ID3Tag.data(for: media.asset, job: job)
        try file.write(contentsOf: tag)
        let encoder = MP3Encoder(sampleRate: sampleRate, channels: channels) { try file.write(contentsOf: $0) }
        try file.write(contentsOf: encoder.placeholderHeader)
        var hasSound = false
        while try source.next({ block in
            hasSound = hasSound || !block.isEmpty
            try encoder.encode(block)
        }) {}
        guard hasSound else { throw ConversionError.failed("The file is damaged or empty") }
        let header = try encoder.finish()
        try file.seek(toOffset: UInt64(tag.count))
        try file.write(contentsOf: header)
        try file.close()
    }

    // MARK: WAV

    /// 16-bit PCM at the source's own rate, the kind every editor opens.
    static func convertToWAV(_ input: URL, output: URL, job: ConversionJob) throws {
        let media = try MediaInput.open(input, need: .audio, job: job)
        guard let audio = media.audio else { return }
        let channels = min(audio.channels, 2)
        let format = try AudioFormat.linear(sampleRate: audio.sampleRate.rounded(), channels: channels, bits: 16, isFloat: false)
        let source = try AssetPCMSource(media, audio: audio, sampleRate: format.mSampleRate, channels: channels, job: job)

        let file = try FileHandle(creating: output)
        try file.write(contentsOf: WAVHeader.data(for: format, byteCount: 0))
        var byteCount = 0
        while try source.next({ block in
            // The format's own size fields are 32 bits wide.
            guard byteCount + block.count * 2 < Int(UInt32.max) - 64 else {
                throw ConversionError.failed("The recording is too long for a WAV file")
            }
            try file.write(contentsOf: block.sixteenBit)
            byteCount += block.count * 2
        }) {}
        guard byteCount > 0 else { throw ConversionError.failed("The file is damaged or empty") }
        try file.seek(toOffset: 0)
        try file.write(contentsOf: WAVHeader.data(for: format, byteCount: byteCount))
        try file.close()
    }
}

/// Title, artist and album carried from the source into an MP3's tag.
enum ID3Tag {
    static func data(for asset: AVURLAsset, job: ConversionJob) throws -> Data {
        let values = try? waitForAsync { () -> [String: String] in
            var values: [String: String] = [:]
            let frames: [(AVMetadataIdentifier, String)] = [
                (.commonIdentifierTitle, "TIT2"), (.commonIdentifierArtist, "TPE1"), (.commonIdentifierAlbumName, "TALB"),
            ]
            let metadata = try await asset.load(.commonMetadata)
            for (identifier, frame) in frames {
                let item = AVMetadataItem.metadataItems(from: metadata, filteredByIdentifier: identifier).first
                if let text = try await item?.load(.stringValue), !text.isEmpty { values[frame] = String(text.prefix(500)) }
            }
            return values
        }
        try job.checkpoint()
        guard let values, !values.isEmpty else { return Data() }

        var body = Data()
        for (frame, text) in values.sorted(by: { $0.key < $1.key }) {
            // UTF-16 with a byte order mark: the one Unicode encoding ID3v2.3 has.
            var content = Data([1, 0xFF, 0xFE])
            for unit in text.utf16 { content += unit.littleEndianData }
            body += Data(frame.utf8) + UInt32(content.count).bigEndianData
            body += Data([0, 0]) + content
        }
        // The length is written seven bits to a byte.
        let length = [21, 14, 7, 0].map { (shift: Int) in UInt8(body.count >> shift & 0x7F) }
        return Data("ID3".utf8) + Data([3, 0, 0]) + Data(length) + body
    }
}
