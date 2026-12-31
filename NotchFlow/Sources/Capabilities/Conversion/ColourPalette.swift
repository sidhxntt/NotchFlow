import Foundation

/// Reduces a picture to at most 256 colours, for compressed PNGs and for GIFs.
///
/// Pixels are counted into a coarse histogram, the histogram is split by median
/// cut into the wanted number of boxes, and the box averages are then moved to
/// where the pixels actually are with a few rounds of k-means. The result is
/// close to what the dedicated quantisers produce, at a cost that does not grow
/// with the size of the picture after the counting pass.
struct ColourHistogram {
    struct Entry {
        var red: Float
        var green: Float
        var blue: Float
        var alpha: Float
        var weight: Float
    }

    /// 5 bits each of red, green and blue, 3 of alpha.
    static let bucketCount = 1 << 18

    private var weights = [Float](repeating: 0, count: ColourHistogram.bucketCount)
    private var sums = [SIMD4<Float>](repeating: .zero, count: ColourHistogram.bucketCount)

    static func bucket(_ red: UInt8, _ green: UInt8, _ blue: UInt8, _ alpha: UInt8) -> Int {
        let redPart = Int(red >> 3) << 13
        let greenPart = Int(green >> 3) << 8
        let bluePart = Int(blue >> 3) << 3
        return redPart | greenPart | bluePart | Int(alpha >> 5)
    }

    /// Counts a row of premultiplied RGBA pixels.
    mutating func add(_ row: UnsafePointer<UInt8>, pixels: Int) {
        weights.withUnsafeMutableBufferPointer { weights in
            sums.withUnsafeMutableBufferPointer { sums in
                var pixel = row
                for _ in 0..<pixels {
                    let bucket = Self.bucket(pixel[0], pixel[1], pixel[2], pixel[3])
                    weights[bucket] += 1
                    sums[bucket] += SIMD4(Float(pixel[0]), Float(pixel[1]), Float(pixel[2]), Float(pixel[3]))
                    pixel += 4
                }
            }
        }
    }

    var entries: [Entry] {
        weights.indices.compactMap { index in
            let weight = weights[index]
            guard weight > 0 else { return nil }
            let mean = sums[index] / weight
            return Entry(red: mean.x, green: mean.y, blue: mean.z, alpha: mean.w, weight: weight)
        }
    }
}

struct ColourPalette {
    /// Premultiplied RGBA, 0...255 per channel.
    private(set) var colours: [SIMD4<Float>]

    init(colours: [SIMD4<Float>]) {
        self.colours = colours
    }

    init(histogram: ColourHistogram, limit: Int) {
        let entries = histogram.entries
        guard !entries.isEmpty else {
            colours = [SIMD4(0, 0, 0, 0)]
            return
        }
        colours = Self.medianCut(entries, limit: limit)
        if colours.count < entries.count { refine(entries) }
    }

    // MARK: Building

    private struct Box {
        var range: Range<Int>
        var axis = 0
        /// How much splitting this box would help: its weighted spread.
        var score: Float = 0
    }

    private static func medianCut(_ source: [ColourHistogram.Entry], limit: Int) -> [SIMD4<Float>] {
        var entries = source.map { (point: SIMD4($0.red, $0.green, $0.blue, $0.alpha), weight: $0.weight) }

        func measured(_ range: Range<Int>) -> Box {
            var total: Float = 0
            var sum = SIMD4<Float>.zero
            for entry in entries[range] { total += entry.weight; sum += entry.point * entry.weight }
            let mean = sum / total
            var spread = SIMD4<Float>.zero
            for entry in entries[range] {
                let offset = entry.point - mean
                spread += offset * offset * entry.weight
            }
            var axis = 0
            for candidate in 1..<4 where spread[candidate] > spread[axis] { axis = candidate }
            return Box(range: range, axis: axis, score: range.count > 1 ? spread[axis] : 0)
        }

        var boxes = [measured(0..<entries.count)]
        while boxes.count < limit {
            guard let widest = boxes.indices.max(by: { boxes[$0].score < boxes[$1].score }),
                  boxes[widest].score > 0 else { break }
            let box = boxes[widest]
            let axis = box.axis
            entries[box.range].sort { $0.point[axis] < $1.point[axis] }
            let half = entries[box.range].reduce(Float(0)) { $0 + $1.weight } / 2
            var running: Float = 0
            var cut = box.range.lowerBound + 1
            for index in box.range.dropLast() {
                running += entries[index].weight
                cut = index + 1
                if running >= half { break }
            }
            boxes[widest] = measured(box.range.lowerBound..<cut)
            boxes.append(measured(cut..<box.range.upperBound))
        }
        return boxes.map { box in
            var total: Float = 0
            var sum = SIMD4<Float>.zero
            for entry in entries[box.range] { total += entry.weight; sum += entry.point * entry.weight }
            return sum / total
        }
    }

    private mutating func refine(_ entries: [ColourHistogram.Entry]) {
        for _ in 0..<4 {
            var sums = [SIMD4<Float>](repeating: .zero, count: colours.count)
            var weights = [Float](repeating: 0, count: colours.count)
            for entry in entries {
                let point = SIMD4(entry.red, entry.green, entry.blue, entry.alpha)
                let index = nearest(to: point)
                sums[index] += point * entry.weight
                weights[index] += entry.weight
            }
            for index in colours.indices where weights[index] > 0 {
                colours[index] = sums[index] / weights[index]
            }
        }
    }

    // MARK: Matching

    /// Green counts most and blue least, as the eye does.
    private static let importance = SIMD4<Float>(0.9, 1.2, 0.7, 1.2)

    func nearest(to point: SIMD4<Float>) -> Int {
        colours.withUnsafeBufferPointer { colours in
            var best = 0
            var bestDistance = Float.greatestFiniteMagnitude
            for index in 0..<colours.count {
                let offset = colours[index] - point
                let distance = (offset * offset * Self.importance).sum()
                if distance < bestDistance { bestDistance = distance; best = index }
            }
            return best
        }
    }
}

/// Finds the palette entry for a pixel, remembering the answer for every colour
/// bucket it has seen: a photo has millions of pixels and few distinct buckets.
struct PaletteMatcher {
    let palette: ColourPalette
    /// Without alpha to tell apart, the buckets can be twice as fine in each
    /// colour.
    private let isOpaque: Bool
    private var cache = [Int16](repeating: -1, count: ColourHistogram.bucketCount)

    init(palette: ColourPalette, isOpaque: Bool = false) {
        self.palette = palette
        self.isOpaque = isOpaque
    }

    mutating func index(red: Float, green: Float, blue: Float, alpha: Float) -> Int {
        let bucket: Int
        if isOpaque {
            let redPart = (Int(red) >> 2) << 12
            let greenPart = (Int(green) >> 2) << 6
            bucket = redPart | greenPart | (Int(blue) >> 2)
        } else {
            bucket = ColourHistogram.bucket(UInt8(red), UInt8(green), UInt8(blue), UInt8(alpha))
        }
        let known = cache[bucket]
        if known >= 0 { return Int(known) }
        let index = palette.nearest(to: SIMD4(red, green, blue, alpha))
        cache[bucket] = Int16(index)
        return index
    }
}
