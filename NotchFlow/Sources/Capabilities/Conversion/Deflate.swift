import Foundation
import zlib

/// zlib, which ships with macOS, wrapped for the two things conversions need:
/// compressing a stream as it is produced, and unpacking a zip entry without
/// trusting the size it claims.
enum Deflate {
    static func zlibCompress(_ data: Data) throws -> Data {
        var result = Data()
        let stream = try DeflateStream { result.append($0) }
        try stream.write(data)
        try stream.finish()
        return result
    }

    /// Headerless deflate, as a zip entry stores it.
    static func rawCompress(_ data: Data) throws -> Data {
        var result = Data()
        let stream = try DeflateStream(raw: true) { result.append($0) }
        try stream.write(data)
        try stream.finish()
        return result
    }

    /// Unpacks headerless deflate, giving up once the output passes `limit`
    /// whatever the archive said it would be.
    static func rawDecompress(_ data: Data, limit: Int, job: ConversionJob) throws -> Data {
        // zlib keeps a pointer back to this struct, so it needs a fixed address.
        let stream = UnsafeMutablePointer<z_stream>.allocate(capacity: 1)
        stream.initialize(to: z_stream())
        defer { stream.deallocate() }
        guard inflateInit2_(stream, -MAX_WBITS, ZLIB_VERSION, Int32(MemoryLayout<z_stream>.size)) == Z_OK else {
            throw ConversionError.failed("Not enough memory to open this file")
        }
        defer { inflateEnd(stream) }

        var result = Data()
        var buffer = [UInt8](repeating: 0, count: 256 * 1024)
        try data.withUnsafeBytes { (input: UnsafeRawBufferPointer) in
            guard input.count <= Int(UInt32.max) else { throw ConversionError.failed("The file is too large to convert") }
            stream.pointee.next_in = UnsafeMutablePointer(mutating: input.bindMemory(to: UInt8.self).baseAddress)
            stream.pointee.avail_in = uInt(input.count)
            var status = Z_OK
            while status == Z_OK {
                try job.checkpoint()
                let produced = buffer.withUnsafeMutableBufferPointer { output -> Int in
                    stream.pointee.next_out = output.baseAddress
                    stream.pointee.avail_out = uInt(output.count)
                    status = inflate(stream, Z_NO_FLUSH)
                    return output.count - Int(stream.pointee.avail_out)
                }
                guard result.count + produced <= limit else {
                    throw ConversionError.failed("The file unpacks to more than it should, so it was not opened")
                }
                result.append(contentsOf: buffer[0..<produced])
                if status == Z_OK, produced == 0, stream.pointee.avail_in == 0 { break }
            }
            guard status == Z_STREAM_END else { throw ConversionError.failed("The file is damaged") }
        }
        return result
    }
}

/// Compresses bytes as they arrive and hands the result on in blocks.
final class DeflateStream {
    /// At a fixed address, because zlib keeps a pointer back to it.
    private let stream = UnsafeMutablePointer<z_stream>.allocate(capacity: 1)
    private var buffer = [UInt8](repeating: 0, count: 128 * 1024)
    private let emit: (Data) throws -> Void

    init(raw: Bool = false, emit: @escaping (Data) throws -> Void) throws {
        self.emit = emit
        stream.initialize(to: z_stream())
        let status = deflateInit2_(stream, 9, Z_DEFLATED, raw ? -MAX_WBITS : MAX_WBITS, 9,
                                   Z_DEFAULT_STRATEGY, ZLIB_VERSION, Int32(MemoryLayout<z_stream>.size))
        guard status == Z_OK else { throw ConversionError.failed("Not enough memory to convert this file") }
    }

    deinit {
        deflateEnd(stream)
        stream.deallocate()
    }

    func write(_ bytes: some ContiguousBytes) throws {
        try bytes.withUnsafeBytes { try run($0, flush: Z_NO_FLUSH) }
    }

    func finish() throws {
        try run(UnsafeRawBufferPointer(start: nil, count: 0), flush: Z_FINISH)
    }

    private func run(_ input: UnsafeRawBufferPointer, flush: Int32) throws {
        stream.pointee.next_in = UnsafeMutablePointer(mutating: input.bindMemory(to: UInt8.self).baseAddress)
        stream.pointee.avail_in = uInt(input.count)
        while true {
            var status = Z_OK
            let produced = buffer.withUnsafeMutableBufferPointer { output -> Int in
                stream.pointee.next_out = output.baseAddress
                stream.pointee.avail_out = uInt(output.count)
                status = deflate(stream, flush)
                return output.count - Int(stream.pointee.avail_out)
            }
            guard status != Z_STREAM_ERROR else { throw ConversionError.failed("Conversion failed") }
            if produced > 0 { try emit(Data(buffer[0..<produced])) }
            let isDone = flush == Z_FINISH ? status == Z_STREAM_END : stream.pointee.avail_out != 0
            if isDone { return }
        }
    }
}
