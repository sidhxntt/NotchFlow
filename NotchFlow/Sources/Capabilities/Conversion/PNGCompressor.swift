import CoreGraphics
import Foundation
import zlib

/// Writes small PNGs.
///
/// ImageIO only writes full-colour PNGs. Most of the saving in a compressed PNG
/// comes from storing 256 colours and one byte per pixel instead of three or
/// four, which is what this does: exactly when the picture has few enough
/// colours, otherwise with a chosen palette and dithering.
enum PNGCompressor {
    /// Mean squared error per pixel, summed over red, green and blue, up to
    /// which a palette is indistinguishable from the original at 100%.
    static let invisibleError = 12.0

    static func write(_ image: CGImage, to output: URL, dotsPerInch: Double?, allowsVisibleLoss: Bool, job: ConversionJob) throws {
        let width = image.width, height = image.height
        let opaque = !ImageDecoder.hasAlpha(image)
        let space = ImageDecoder.rgbSpace(of: image)
        let context = try ImageDecoder.bitmapContext(width: width, height: height, space: space, opaque: opaque)
        context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        guard let pixels = context.data?.assumingMemoryBound(to: UInt8.self) else {
            throw ConversionError.failed("Not enough memory to convert this image")
        }
        // The fourth byte is undefined without an alpha channel.
        if opaque {
            for offset in stride(from: 3, to: width * height * 4, by: 4) { pixels[offset] = 255 }
        }
        try job.checkpoint()

        let writer = try PNGWriter(output: output, width: width, height: height, colourSpace: space, dotsPerInch: dotsPerInch, job: job)
        if let exact = exactPalette(pixels, count: width * height) {
            try writer.writeIndexed(palette: exact.colours) { row, target in
                var pixel = pixels + row * width * 4
                for x in 0..<width {
                    target[x] = exact.indices[packed(pixel)] ?? 0
                    pixel += 4
                }
            }
            return
        }

        var histogram = ColourHistogram()
        for row in 0..<height {
            if row % 64 == 0 { try job.checkpoint() }
            histogram.add(pixels + row * width * 4, pixels: width)
        }
        let palette = ColourPalette(histogram: histogram, limit: 256)
        if allowsVisibleLoss || error(of: palette, over: pixels, count: width * height) <= invisibleError {
            var ditherer = Ditherer(palette: palette, width: width)
            try writer.writeIndexed(palette: palette.colours.map(straight)) { row, target in
                ditherer.map(pixels + row * width * 4, into: target)
            }
        } else {
            try writer.writeFullColour(pixels, opaque: opaque)
        }
    }

    // MARK: Few enough colours already

    private static func packed(_ pixel: UnsafePointer<UInt8>) -> UInt32 {
        UInt32(pixel[0]) << 24 | UInt32(pixel[1]) << 16 | UInt32(pixel[2]) << 8 | UInt32(pixel[3])
    }

    private static func exactPalette(_ pixels: UnsafePointer<UInt8>, count: Int)
        -> (colours: [PNGWriter.Colour], indices: [UInt32: UInt8])? {
        var indices: [UInt32: UInt8] = [:]
        var colours: [PNGWriter.Colour] = []
        var pixel = pixels
        var last: UInt32?
        for _ in 0..<count {
            let value = packed(pixel)
            if value != last {
                last = value
                if indices[value] == nil {
                    guard colours.count < 256 else { return nil }
                    indices[value] = UInt8(colours.count)
                    colours.append(straight(SIMD4(Float(pixel[0]), Float(pixel[1]), Float(pixel[2]), Float(pixel[3]))))
                }
            }
            pixel += 4
        }
        return (colours, indices)
    }

    /// PNG stores colour that is not multiplied by its alpha.
    private static func straight(_ colour: SIMD4<Float>) -> PNGWriter.Colour {
        let alpha = min(max(colour.w, 0), 255)
        guard alpha >= 0.5 else { return PNGWriter.Colour(red: 0, green: 0, blue: 0, alpha: 0) }
        func channel(_ value: Float) -> UInt8 { UInt8(min(max(value * 255 / alpha, 0), 255).rounded()) }
        return PNGWriter.Colour(red: channel(colour.x), green: channel(colour.y), blue: channel(colour.z),
                                alpha: UInt8(alpha.rounded()))
    }

    /// How far the palette is from the picture, from an even sample of its
    /// pixels. Measured before dithering, which spreads the error but does not
    /// add detail back.
    private static func error(of palette: ColourPalette, over pixels: UnsafePointer<UInt8>, count: Int) -> Double {
        var matcher = PaletteMatcher(palette: palette)
        let step = max(1, count / 250_000)
        var total = 0.0
        var samples = 0.0
        for index in stride(from: 0, to: count, by: step) {
            let pixel = pixels + index * 4
            let colour = SIMD4(Float(pixel[0]), Float(pixel[1]), Float(pixel[2]), Float(pixel[3]))
            let match = palette.colours[matcher.index(red: colour.x, green: colour.y, blue: colour.z, alpha: colour.w)]
            let offset = match - colour
            total += Double((offset * offset).sum())
            samples += 1
        }
        return samples > 0 ? total / samples : 0
    }

    // MARK: Dithering

    /// Floyd–Steinberg at three quarters strength: full strength leaves visible
    /// speckle in flat areas, none leaves bands in gradients.
    private struct Ditherer {
        private var matcher: PaletteMatcher
        private var carried: [SIMD4<Float>]
        private var next: [SIMD4<Float>]
        private let width: Int

        init(palette: ColourPalette, width: Int) {
            matcher = PaletteMatcher(palette: palette)
            carried = [SIMD4<Float>](repeating: .zero, count: width + 2)
            next = carried
            self.width = width
        }

        mutating func map(_ row: UnsafePointer<UInt8>, into target: UnsafeMutablePointer<UInt8>) {
            let low = SIMD4<Float>(repeating: 0), high = SIMD4<Float>(repeating: 255)
            for x in 0..<width {
                let pixel = row + x * 4
                let source = SIMD4(Float(pixel[0]), Float(pixel[1]), Float(pixel[2]), Float(pixel[3]))
                var wanted = source + carried[x + 1] * 0.75
                // An opaque or fully clear pixel stays exactly that.
                if pixel[3] == 255 || pixel[3] == 0 { wanted.w = source.w }
                wanted = wanted.clamped(lowerBound: low, upperBound: high)
                let index = matcher.index(red: wanted.x, green: wanted.y, blue: wanted.z, alpha: wanted.w)
                target[x] = UInt8(index)
                let left = wanted - matcher.palette.colours[index]
                carried[x + 2] += left * (7.0 / 16)
                next[x] += left * (3.0 / 16)
                next[x + 1] += left * (5.0 / 16)
                next[x + 2] += left * (1.0 / 16)
            }
            swap(&carried, &next)
            for index in next.indices { next[index] = .zero }
        }
    }
}

/// The PNG container: chunks, checksums, row filters and the deflate stream.
final class PNGWriter {
    struct Colour: Equatable {
        var red: UInt8
        var green: UInt8
        var blue: UInt8
        var alpha: UInt8
    }

    private let file: FileHandle
    private let width: Int
    private let height: Int
    private let profile: Data?
    private let dotsPerInch: Double?
    private let job: ConversionJob

    init(output: URL, width: Int, height: Int, colourSpace: CGColorSpace, dotsPerInch: Double?, job: ConversionJob) throws {
        file = try FileHandle(creating: output)
        self.width = width
        self.height = height
        self.dotsPerInch = dotsPerInch
        self.job = job
        // Plain sRGB has its own two-byte marker; anything wider needs its
        // profile or every viewer would show the colours too dull.
        let isSRGB = colourSpace.name == CGColorSpace.sRGB
        profile = isSRGB ? nil : colourSpace.copyICCData() as Data?
    }

    /// One byte per pixel (or fewer, for very small palettes).
    func writeIndexed(palette: [Colour], row: (Int, UnsafeMutablePointer<UInt8>) throws -> Void) throws {
        let depth = palette.count <= 2 ? 1 : palette.count <= 4 ? 2 : palette.count <= 16 ? 4 : 8
        // The transparency table may stop after the last entry that needs it,
        // so those go first.
        let order = palette.indices.sorted { palette[$0].alpha == 255 && palette[$1].alpha == 255 ? $0 < $1 : palette[$0].alpha < palette[$1].alpha }
        var remap = [UInt8](repeating: 0, count: 256)
        for (position, original) in order.enumerated() { remap[original] = UInt8(position) }
        let sorted = order.map { palette[$0] }

        try writeHeader(depth: UInt8(depth), colourType: 3)
        try chunk("PLTE", Data(sorted.flatMap { [$0.red, $0.green, $0.blue] }))
        let clear = sorted.prefix { $0.alpha < 255 }.map(\.alpha)
        if !clear.isEmpty { try chunk("tRNS", Data(clear)) }

        let stream = try DeflateStream { try self.chunk("IDAT", $0) }
        var indices = [UInt8](repeating: 0, count: width)
        let packedLength = (width * depth + 7) / 8
        var line = [UInt8](repeating: 0, count: packedLength + 1)
        for y in 0..<height {
            if y % 32 == 0 { try job.checkpoint(); job.report(Double(y) / Double(height)) }
            try indices.withUnsafeMutableBufferPointer { try row(y, $0.baseAddress!) }
            if depth == 8 {
                for x in 0..<width { line[x + 1] = remap[Int(indices[x])] }
            } else {
                for x in 0..<packedLength { line[x + 1] = 0 }
                for x in 0..<width {
                    let bit = x * depth
                    line[bit / 8 + 1] |= remap[Int(indices[x])] << UInt8(8 - depth - bit % 8)
                }
            }
            // Neighbouring palette numbers mean nothing, so filters only hurt.
            try stream.write(line)
        }
        try stream.finish()
        try writeEnd()
    }

    func writeFullColour(_ pixels: UnsafePointer<UInt8>, opaque: Bool) throws {
        try writeHeader(depth: 8, colourType: opaque ? 2 : 6)
        let channels = opaque ? 3 : 4
        let length = width * channels
        let stream = try DeflateStream { try self.chunk("IDAT", $0) }
        var previous = [UInt8](repeating: 0, count: length)
        var current = previous
        var filtered = [UInt8](repeating: 0, count: length + 1)
        var best = filtered
        for y in 0..<height {
            if y % 16 == 0 { try job.checkpoint(); job.report(Double(y) / Double(height)) }
            loadRow(pixels + y * width * 4, into: &current, opaque: opaque)
            var bestCost = Int.max
            for filter in 0..<5 {
                let cost = Self.filter(filter, current, previous, channels, into: &filtered)
                if cost < bestCost { bestCost = cost; swap(&best, &filtered) }
            }
            try stream.write(best)
            swap(&previous, &current)
        }
        try stream.finish()
        try writeEnd()
    }

    private func loadRow(_ source: UnsafePointer<UInt8>, into row: inout [UInt8], opaque: Bool) {
        var pixel = source
        row.withUnsafeMutableBufferPointer { row in
            for x in 0..<width {
                if opaque {
                    row[x * 3] = pixel[0]; row[x * 3 + 1] = pixel[1]; row[x * 3 + 2] = pixel[2]
                } else {
                    let alpha = Int(pixel[3])
                    for channel in 0..<3 {
                        row[x * 4 + channel] = alpha == 0 ? 0 : UInt8(min(255, (Int(pixel[channel]) * 255 + alpha / 2) / alpha))
                    }
                    row[x * 4 + 3] = pixel[3]
                }
                pixel += 4
            }
        }
    }

    /// Applies one PNG row filter and returns how compressible the row looks:
    /// the sum of the filtered bytes read as signed numbers.
    private static func filter(_ type: Int, _ row: [UInt8], _ above: [UInt8], _ step: Int, into result: inout [UInt8]) -> Int {
        var cost = 0
        result[0] = UInt8(type)
        row.withUnsafeBufferPointer { row in
            above.withUnsafeBufferPointer { above in
                result.withUnsafeMutableBufferPointer { result in
                    for i in 0..<row.count {
                        let left = i >= step ? Int(row[i - step]) : 0
                        let up = Int(above[i])
                        let guess: Int
                        switch type {
                        case 1: guess = left
                        case 2: guess = up
                        case 3: guess = (left + up) / 2
                        case 4: guess = paeth(left, up, i >= step ? Int(above[i - step]) : 0)
                        default: guess = 0
                        }
                        let value = UInt8(truncatingIfNeeded: Int(row[i]) - guess)
                        result[i + 1] = value
                        cost += Int(Int8(bitPattern: value).magnitude)
                    }
                }
            }
        }
        return cost
    }

    private static func paeth(_ left: Int, _ up: Int, _ corner: Int) -> Int {
        let estimate = left + up - corner
        let a = abs(estimate - left), b = abs(estimate - up), c = abs(estimate - corner)
        if a <= b && a <= c { return left }
        return b <= c ? up : corner
    }

    // MARK: Chunks

    private func writeHeader(depth: UInt8, colourType: UInt8) throws {
        try file.write(contentsOf: Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A]))
        try chunk("IHDR", UInt32(width).bigEndianData + UInt32(height).bigEndianData + Data([depth, colourType, 0, 0, 0]))
        if let profile, let packed = try? Deflate.zlibCompress(profile) {
            try chunk("iCCP", Data("ICC Profile".utf8) + Data([0, 0]) + packed)
        } else {
            try chunk("sRGB", Data([0]))
        }
        if let dotsPerInch {
            let perMetre = UInt32((dotsPerInch / 0.0254).rounded())
            try chunk("pHYs", perMetre.bigEndianData + perMetre.bigEndianData + Data([1]))
        }
    }

    private func writeEnd() throws {
        try chunk("IEND", Data())
        try file.close()
    }

    private func chunk(_ type: String, _ body: Data) throws {
        let tagged = Data(type.utf8) + body
        let checksum = UInt32(truncatingIfNeeded: tagged.withUnsafeBytes {
            crc32(0, $0.bindMemory(to: UInt8.self).baseAddress, uInt($0.count))
        })
        try file.write(contentsOf: UInt32(body.count).bigEndianData + tagged + checksum.bigEndianData)
    }
}

extension FixedWidthInteger {
    var bigEndianData: Data { withUnsafeBytes(of: bigEndian) { Data($0) } }
    var littleEndianData: Data { withUnsafeBytes(of: littleEndian) { Data($0) } }
}

extension FileHandle {
    /// A new empty file, open for writing.
    convenience init(creating url: URL) throws {
        let descriptor = open(url.path, O_CREAT | O_EXCL | O_WRONLY | O_CLOEXEC, 0o644)
        guard descriptor >= 0 else { throw ConversionOutput.posixError() }
        self.init(fileDescriptor: descriptor, closeOnDealloc: true)
    }
}
