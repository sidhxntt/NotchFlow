import AudioToolbox
import AVFoundation
import Foundation

/// Decoded sound, block by block: interleaved 32-bit float at the rate and
/// channel count that was asked for.
protocol PCMSource: AnyObject {
    /// The next block, or nil at the end. The buffer is only valid inside the
    /// call.
    func next(_ body: (UnsafeBufferPointer<Float>) throws -> Void) throws -> Bool
}

enum PCMFormat {
    static func float(sampleRate: Double, channels: Int) -> AudioStreamBasicDescription {
        AudioStreamBasicDescription(mSampleRate: sampleRate, mFormatID: kAudioFormatLinearPCM,
                                    mFormatFlags: kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked,
                                    mBytesPerPacket: UInt32(4 * channels), mFramesPerPacket: 1,
                                    mBytesPerFrame: UInt32(4 * channels), mChannelsPerFrame: UInt32(channels),
                                    mBitsPerChannel: 32, mReserved: 0)
    }
}

/// The enabled audio tracks of anything AVFoundation opens, mixed together.
final class AssetPCMSource: PCMSource {
    private let reader: AVAssetReader
    private let output: AVAssetReaderAudioMixOutput
    private let duration: Double
    private let job: ConversionJob

    init(_ media: MediaInput, audio: MediaInput.Audio, sampleRate: Double, channels: Int, job: ConversionJob) throws {
        reader = try AVAssetReader(asset: media.asset)
        output = AVAssetReaderAudioMixOutput(audioTracks: audio.tracks, audioSettings: [
            AVFormatIDKey: kAudioFormatLinearPCM,
            AVSampleRateKey: sampleRate,
            AVNumberOfChannelsKey: channels,
            AVLinearPCMBitDepthKey: 32,
            AVLinearPCMIsFloatKey: true,
            AVLinearPCMIsNonInterleaved: false,
            AVLinearPCMIsBigEndianKey: false,
        ])
        output.alwaysCopiesSampleData = false
        duration = media.duration
        self.job = job
        guard reader.canAdd(output) else { throw ConversionError.failed("macOS can't decode this file's sound") }
        reader.add(output)
        guard reader.startReading() else {
            throw reader.error ?? ConversionError.failed("The file is damaged or in a format macOS can't read")
        }
    }

    deinit { reader.cancelReading() }

    func next(_ body: (UnsafeBufferPointer<Float>) throws -> Void) throws -> Bool {
        try job.checkpoint()
        guard let sample = output.copyNextSampleBuffer() else {
            if reader.status == .failed {
                throw reader.error ?? ConversionError.failed("The file is damaged or in a format macOS can't read")
            }
            return false
        }
        if duration > 0 { job.report(CMSampleBufferGetPresentationTimeStamp(sample).seconds / duration) }
        guard let block = CMSampleBufferGetDataBuffer(sample) else { return true }
        var offset = 0
        let total = CMBlockBufferGetDataLength(block)
        while offset < total {
            var available = 0
            var bytes: UnsafeMutablePointer<CChar>?
            guard CMBlockBufferGetDataPointer(block, atOffset: offset, lengthAtOffsetOut: &available, totalLengthOut: nil,
                                              dataPointerOut: &bytes) == noErr, let bytes, available >= 4 else { break }
            try UnsafeRawPointer(bytes).withMemoryRebound(to: Float.self, capacity: available / 4) {
                try body(UnsafeBufferPointer(start: $0, count: available / 4))
            }
            offset += available
        }
        return true
    }
}

/// Packets pulled out of a container AVFoundation cannot open, decoded one at a
/// time through Core Audio.
final class PacketPCMSource: PCMSource {
    private let file: RandomAccessFile
    private let track: DemuxedAudio
    private let job: ConversionJob
    private let channels: Int
    private var converter: AudioConverterRef?
    private var nextPacket = 0
    private var framesToSkip: Int
    /// The packet being decoded, kept alive until Core Audio asks for another.
    private let packet: UnsafeMutableRawPointer
    private let packetCapacity: Int
    private let description = UnsafeMutablePointer<AudioStreamPacketDescription>.allocate(capacity: 1)
    private var readError: Error?
    private var buffer: [Float]
    private let isLinear: Bool
    private let bytesPerFrame: Int
    private static let framesPerBlock = 8192

    init(_ track: DemuxedAudio, format: AudioStreamBasicDescription, cookie: Data?, skippedFrames: Int,
         file: RandomAccessFile, sampleRate: Double, channels: Int, job: ConversionJob) throws {
        self.file = file
        self.track = track
        self.job = job
        self.channels = channels
        framesToSkip = Int(Double(skippedFrames) * sampleRate / format.mSampleRate)
        packetCapacity = (track.samples.map(\.size).max() ?? 0) + track.prefix.count
        guard packetCapacity <= 16 * 1024 * 1024 else { throw RandomAccessFile.damaged }
        packet = .allocate(byteCount: max(packetCapacity, 16), alignment: 16)
        buffer = [Float](repeating: 0, count: Self.framesPerBlock * channels)
        isLinear = format.mFormatID == kAudioFormatLinearPCM
        bytesPerFrame = max(1, Int(format.mBytesPerFrame))

        var source = format
        var target = PCMFormat.float(sampleRate: sampleRate, channels: channels)
        guard AudioConverterNew(&source, &target, &converter) == noErr, let converter else {
            throw ConversionError.failed("macOS can't decode this file's sound")
        }
        if let cookie, !cookie.isEmpty {
            // Some codecs carry what the cookie says in the packets as well, so
            // one that is not understood is not yet a reason to stop.
            _ = cookie.withUnsafeBytes {
                AudioConverterSetProperty(converter, kAudioConverterDecompressionMagicCookie, UInt32($0.count), $0.baseAddress!)
            }
        }
    }

    deinit {
        if let converter { AudioConverterDispose(converter) }
        packet.deallocate()
        description.deallocate()
    }

    func next(_ body: (UnsafeBufferPointer<Float>) throws -> Void) throws -> Bool {
        try job.checkpoint()
        guard let converter else { return false }
        var frames = UInt32(Self.framesPerBlock)
        let count = buffer.count
        let status = buffer.withUnsafeMutableBytes { bytes -> OSStatus in
            var list = AudioBufferList(mNumberBuffers: 1, mBuffers: AudioBuffer(
                mNumberChannels: UInt32(channels), mDataByteSize: UInt32(count * 4), mData: bytes.baseAddress))
            return AudioConverterFillComplexBuffer(converter, { _, packetCount, buffers, descriptions, context in
                Unmanaged<PacketPCMSource>.fromOpaque(context!).takeUnretainedValue()
                    .supply(packetCount, buffers, descriptions)
            }, Unmanaged.passUnretained(self).toOpaque(), &frames, &list, nil)
        }
        if let readError { throw readError }
        guard status == noErr else { throw ConversionError.failed("The sound in this file is damaged") }
        guard frames > 0 else { return false }
        if !track.samples.isEmpty { job.report(Double(nextPacket) / Double(track.samples.count)) }
        let skipped = min(framesToSkip, Int(frames))
        framesToSkip -= skipped
        try buffer.withUnsafeBufferPointer {
            try body(UnsafeBufferPointer(rebasing: $0[skipped * channels..<Int(frames) * channels]))
        }
        return true
    }

    private func supply(_ packetCount: UnsafeMutablePointer<UInt32>, _ buffers: UnsafeMutablePointer<AudioBufferList>,
                        _ descriptions: UnsafeMutablePointer<UnsafeMutablePointer<AudioStreamPacketDescription>?>?) -> OSStatus {
        guard nextPacket < track.samples.count, readError == nil else {
            packetCount.pointee = 0
            return noErr
        }
        let sample = track.samples[nextPacket]
        nextPacket += 1
        do {
            let data = track.prefix + (try file.read(at: sample.offset, count: sample.size))
            data.copyBytes(to: packet.assumingMemoryBound(to: UInt8.self), count: data.count)
            buffers.pointee.mBuffers.mData = packet
            buffers.pointee.mBuffers.mDataByteSize = UInt32(data.count)
            packetCount.pointee = isLinear ? UInt32(data.count / bytesPerFrame) : 1
            description.pointee = AudioStreamPacketDescription(mStartOffset: 0, mVariableFramesInPacket: 0,
                                                               mDataByteSize: UInt32(data.count))
            descriptions?.pointee = isLinear ? nil : description
            return noErr
        } catch {
            readError = error
            packetCount.pointee = 0
            return noErr
        }
    }
}
