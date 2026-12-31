import Accelerate
import Foundation

/// An MPEG-1 Layer III encoder. macOS decodes MP3 but has never shipped an
/// encoder, and the well-known ones are under licences NotchFlow cannot use, so
/// this one is written from the published format (ISO/IEC 11172-3).
///
/// It works at constant quality rather than constant bit rate. For every
/// half-frame of 576 samples:
///
///  1. a 32-band filter bank and an MDCT turn the samples into 576 frequency
///     lines, with short windows around sharp attacks so their noise does not
///     smear ahead of them;
///  2. a model of the ear says how much noise each of the 22 bands can hide;
///  3. each band is quantised as coarsely as that allows, and the result is
///     Huffman coded with the cheapest tables;
///  4. the frame takes the smallest bit rate that holds it, borrowing space
///     left over in earlier frames.
///
/// Music comes out around 170 to 220 kbit/s in stereo.
final class MP3Encoder {
    private static let linesPerGranule = 576

    private let channels: Int
    private let emit: (Data) throws -> Void
    private let bands: BandLayout
    private let model: HearingModel
    private var filterBanks: [FilterBank]
    private var channelHistory: [ChannelHistory]
    private var frames: FrameAssembler

    /// Interleaved input waiting for a whole half-frame.
    private var waiting: [Float] = []
    /// Subband samples of the half-frame being coded and of the one after it,
    /// which decides the window shape. 32 bands × 18 slots, per channel.
    private var current: [[Float]]
    private var upcoming: [[Float]]
    private var granulesLoaded = 0
    private var attacks = AttackDetector()
    private var attackInPrevious = false
    private var attackInCurrent = false
    private var attackInUpcoming = false
    private var previousWindow = WindowShape.long
    private var pendingGranule: [GranuleSpectrum]?

    /// `sampleRate` must be 32000, 44100 or 48000, the three rates MPEG-1 has.
    init(sampleRate: Int, channels: Int, emit: @escaping (Data) throws -> Void) {
        precondition([32_000, 44_100, 48_000].contains(sampleRate) && (1...2).contains(channels))
        self.channels = channels
        self.emit = emit
        bands = BandLayout(sampleRate: sampleRate)
        model = HearingModel(bands: bands, sampleRate: Double(sampleRate))
        filterBanks = (0..<channels).map { _ in FilterBank() }
        channelHistory = (0..<channels).map { _ in ChannelHistory() }
        frames = FrameAssembler(sampleRate: sampleRate, channels: channels)
        current = [[Float]](repeating: [Float](repeating: 0, count: Self.linesPerGranule), count: channels)
        upcoming = current
    }

    /// The rate to resample to: the nearest one the format has that loses
    /// nothing. Low-rate speech is moved up rather than coded in MPEG-2.
    static func sampleRate(for source: Double) -> Int {
        let rate = Int(source.rounded())
        if rate <= 0 { return 44_100 }
        if rate % 11_025 == 0 { return 44_100 }
        return rate == 8_000 || rate == 16_000 || rate == 32_000 ? 32_000 : 48_000
    }

    /// Room for the header that `finalHeader` fills in once the length is known.
    var placeholderHeader: Data { Data(count: frames.headerFrameLength) }

    /// Interleaved samples in -1...1.
    func encode(_ samples: UnsafeBufferPointer<Float>) throws {
        waiting.append(contentsOf: samples)
        let step = Self.linesPerGranule * channels
        var start = 0
        while waiting.count - start >= step {
            try encodeGranule(at: start)
            start += step
        }
        if start > 0 { waiting.removeFirst(start) }
    }

    /// Codes what is left, plus enough silence to push the last real sample
    /// through the filters, and returns the finished header frame.
    func finish() throws -> Data {
        let step = Self.linesPerGranule * channels
        let tail = [Float](repeating: 0, count: (step - waiting.count % step) % step + step * 3)
        try tail.withUnsafeBufferPointer { try encode($0) }
        if pendingGranule != nil {
            try [Float](repeating: 0, count: step).withUnsafeBufferPointer { try encode($0) }
        }
        try emit(frames.finish())
        return frames.header()
    }

    // MARK: One half-frame

    private func encodeGranule(at start: Int) throws {
        swap(&current, &upcoming)
        waiting.withUnsafeBufferPointer { input in
            for channel in 0..<channels {
                filterBanks[channel].analyse(input.baseAddress! + start + channel, stride: channels, into: &upcoming[channel])
            }
        }
        attackInPrevious = attackInCurrent
        attackInCurrent = attackInUpcoming
        attackInUpcoming = attacks.hasAttack(in: upcoming)
        granulesLoaded += 1
        guard granulesLoaded > 1 else { return }

        // An attack in the new half of a window needs short windows here and in
        // the next one, which overlaps it. The standard only allows short
        // windows between a start and a stop shape.
        let isShort = attackInCurrent || attackInPrevious
        let isShortNext = attackInUpcoming || attackInCurrent
        let window: WindowShape
        if isShort {
            window = .short
        } else if isShortNext {
            window = previousWindow == .short ? .short : .start
        } else {
            window = previousWindow == .short ? .stop : .long
        }
        previousWindow = window

        let granule = (0..<channels).map { channel in
            channelHistory[channel].transform(current[channel], window: window, bands: bands)
        }
        guard let first = pendingGranule else {
            pendingGranule = granule
            return
        }
        pendingGranule = nil
        try encodeFrame([first, granule])
    }

    // MARK: One frame

    private func encodeFrame(_ granules: [[GranuleSpectrum]]) throws {
        var granules = granules
        var targets = granules.map { $0.enumerated().map { channelHistory[$0.offset].targets(for: $0.element, model: model) } }
        var isMidSide = false
        if channels == 2 {
            let mid = granules.indices.map { model.midSide(granules[$0], targets: targets[$0]) }
            let plainCost = targets.joined().reduce(0) { $0 + $1.cost }
            let midSideCost = mid.map(\.targets).joined().reduce(0) { $0 + $1.cost }
            if midSideCost < plainCost {
                isMidSide = true
                granules = mid.map(\.spectra)
                targets = mid.map(\.targets)
            }
        }

        // Too much even for the largest frame (dense noise): let the noise up
        // by a decibel at a time until it fits.
        var coded: [[CodedGranule]] = []
        var allowance: Float = 1
        for _ in 0..<80 {
            coded = granules.indices.map { index in
                (0..<channels).map { channel in
                    GranuleCoder.code(granules[index][channel], allowed: targets[index][channel].allowed,
                                      allowance: allowance, bands: bands)
                }
            }
            let bits = coded.joined().reduce(0) { $0 + $1.bitCount }
            let isLegal = coded.joined().allSatisfy { $0.bitCount <= 4095 }
            if isLegal, bits <= frames.largestMainData { break }
            allowance *= 1.26
        }
        let data = frames.add(coded, isMidSide: isMidSide)
        if !data.isEmpty { try emit(data) }
    }
}

// MARK: - Layout of the 576 lines

enum WindowShape: Int {
    case long = 0, start = 1, short = 2, stop = 3
}

/// The scale factor bands of the standard's table B.8 for MPEG-1.
private struct BandLayout {
    let longWidths: [Int]
    let longStarts: [Int]
    let shortWidths: [Int]
    let shortStarts: [Int]

    init(sampleRate: Int) {
        switch sampleRate {
        case 48_000:
            longWidths = [4, 4, 4, 4, 4, 4, 6, 6, 6, 8, 10, 12, 16, 18, 22, 28, 34, 40, 46, 54, 54, 192]
            shortWidths = [4, 4, 4, 4, 6, 6, 10, 12, 14, 16, 20, 26, 66]
        case 32_000:
            longWidths = [4, 4, 4, 4, 4, 4, 6, 6, 8, 10, 12, 16, 20, 24, 30, 38, 46, 56, 68, 84, 102, 26]
            shortWidths = [4, 4, 4, 4, 6, 8, 12, 16, 20, 26, 34, 42, 12]
        default:
            longWidths = [4, 4, 4, 4, 4, 4, 6, 6, 8, 8, 10, 12, 16, 20, 24, 28, 34, 42, 50, 54, 76, 158]
            shortWidths = [4, 4, 4, 4, 6, 8, 10, 12, 14, 18, 22, 30, 56]
        }
        longStarts = Self.starts(longWidths)
        shortStarts = Self.starts(shortWidths)
    }

    private static func starts(_ widths: [Int]) -> [Int] {
        var result = [0]
        for width in widths { result.append(result[result.count - 1] + width) }
        return result
    }

    /// The ranges quantised with one scale factor each, in the order they are
    /// stored: 22 bands, or 13 bands × 3 short windows.
    func ranges(for window: WindowShape) -> [Range<Int>] {
        guard window == .short else { return longWidths.indices.map { longStarts[$0]..<longStarts[$0 + 1] } }
        return shortWidths.indices.flatMap { band in
            (0..<3).map { window in
                let start = shortStarts[band] * 3 + window * shortWidths[band]
                return start..<start + shortWidths[band]
            }
        }
    }
}

private struct GranuleSpectrum {
    var lines: [Float]
    let window: WindowShape
    /// Energy of each range of `BandLayout.ranges`.
    var energies: [Float]

    init(lines: [Float], window: WindowShape, bands: BandLayout) {
        self.lines = lines
        self.window = window
        energies = lines.withUnsafeBufferPointer { lines in
            bands.ranges(for: window).map { range in
                var sum: Float = 0
                vDSP_svesq(lines.baseAddress! + range.lowerBound, 1, &sum, vDSP_Length(range.count))
                return sum
            }
        }
    }
}

// MARK: - Time to frequency

/// The 32-band polyphase filter bank.
private struct FilterBank {
    /// The last 480 samples of the previous half-frame, then 576 new ones.
    private var samples = [Float](repeating: 0, count: 480 + 576)

    /// The window, oldest sample first.
    private static let window: [Float] = MP3Tables.synthesisWindow.reversed().map { Float($0) / (65_536 * 32) }

    private static let matrix: [Float] = {
        var result = [Float](repeating: 0, count: 64 * 32)
        for position in 0..<64 {
            for band in 0..<32 {
                let steps = (2 * band + 1) * (47 - position)
                result[position * 32 + band] = Float(cos(Double(steps) * Double.pi / 64))
            }
        }
        return result
    }()

    /// Reads 576 samples and writes 18 slots of 32 bands, slot by slot.
    mutating func analyse(_ input: UnsafePointer<Float>, stride: Int, into output: inout [Float]) {
        samples.withUnsafeMutableBufferPointer { samples in
            let base = samples.baseAddress!
            for index in 0..<576 { base[480 + index] = input[index * stride] }

            var folded = [Float](repeating: 0, count: 18 * 64)
            var windowed = [Float](repeating: 0, count: 512)
            folded.withUnsafeMutableBufferPointer { folded in
                windowed.withUnsafeMutableBufferPointer { windowed in
                    Self.window.withUnsafeBufferPointer { window in
                        for slot in 0..<18 {
                            vDSP_vmul(base + slot * 32, 1, window.baseAddress!, 1, windowed.baseAddress!, 1, 512)
                            let row = folded.baseAddress! + slot * 64
                            for part in 0..<8 {
                                vDSP_vadd(row, 1, windowed.baseAddress! + part * 64, 1, row, 1, 64)
                            }
                        }
                    }
                }
            }
            vDSP_mmul(folded, 1, Self.matrix, 1, &output, 1, 18, 32, 64)
            memmove(base, base + 576, 480 * MemoryLayout<Float>.stride)
        }
    }
}

/// The MDCT with its overlap, and the ear model's memory, for one channel.
private struct ChannelHistory {
    private var previousSlots = [Float](repeating: 0, count: 576)
    private var previousAllowed: [Float] = []

    // MARK: Transform

    /// Half a sine wave over `length` samples.
    private static func arch(_ position: Int, length: Int) -> Double {
        let phase: Double = (Double(position) + 0.5) / Double(length)
        return sin(Double.pi * phase)
    }

    private static func longMatrix(_ shape: WindowShape) -> [Float] {
        var result = [Float](repeating: 0, count: 36 * 18)
        for time in 0..<36 {
            let window: Double
            switch (shape, time) {
            case (.start, 18..<24), (.stop, 12..<18): window = 1
            case (.start, 24..<30): window = arch(time - 18, length: 12)
            case (.stop, 6..<12): window = arch(time - 6, length: 12)
            case (.start, 30...), (.stop, ..<6): window = 0
            default: window = arch(time, length: 36)
            }
            for line in 0..<18 {
                let steps = (2 * time + 19) * (2 * line + 1)
                let wave = cos(Double(steps) * Double.pi / 72)
                result[time * 18 + line] = Float(window * wave / 9)
            }
        }
        return result
    }

    private static let longMatrices: [WindowShape: [Float]] = [
        .long: longMatrix(.long), .start: longMatrix(.start), .stop: longMatrix(.stop),
    ]

    private static let shortMatrix: [Float] = {
        var result = [Float](repeating: 0, count: 12 * 6)
        for time in 0..<12 {
            let window = arch(time, length: 12)
            for line in 0..<6 {
                let steps = (2 * time + 7) * (2 * line + 1)
                let wave = cos(Double(steps) * Double.pi / 24)
                result[time * 6 + line] = Float(window * wave / 3)
            }
        }
        return result
    }()

    /// The butterflies that undo most of the filter bank's aliasing.
    private static let butterflies: [(cs: Float, ca: Float)] =
        [-0.6, -0.535, -0.33, -0.185, -0.095, -0.041, -0.0142, -0.0037].map { (c: Double) -> (cs: Float, ca: Float) in
            let length = (1 + c * c).squareRoot()
            return (Float(1 / length), Float(c / length))
        }

    mutating func transform(_ slots: [Float], window: WindowShape, bands: BandLayout) -> GranuleSpectrum {
        // One row of 36 slots per band. Every other slot of every other band
        // is negated, which undoes the filter bank mirroring odd bands.
        var rows = [Float](repeating: 0, count: 32 * 36)
        for band in 0..<32 {
            for slot in 0..<18 {
                let sign: Float = band & slot & 1 == 1 ? -1 : 1
                rows[band * 36 + slot] = previousSlots[slot * 32 + band] * sign
                rows[band * 36 + 18 + slot] = slots[slot * 32 + band] * sign
            }
        }
        previousSlots = slots

        var lines = [Float](repeating: 0, count: 576)
        if window == .short {
            var picked = [Float](repeating: 0, count: 32 * 12)
            var spectrum = [Float](repeating: 0, count: 32 * 6)
            for short in 0..<3 {
                for band in 0..<32 {
                    for time in 0..<12 { picked[band * 12 + time] = rows[band * 36 + 6 + 6 * short + time] }
                }
                vDSP_mmul(picked, 1, Self.shortMatrix, 1, &spectrum, 1, 32, 6, 12)
                for band in bands.shortWidths.indices {
                    let start = bands.shortStarts[band], width = bands.shortWidths[band]
                    for line in 0..<width { lines[start * 3 + short * width + line] = spectrum[start + line] }
                }
            }
        } else {
            vDSP_mmul(rows, 1, Self.longMatrices[window]!, 1, &lines, 1, 32, 18, 36)
            for boundary in stride(from: 18, to: 576, by: 18) {
                for (offset, factor) in Self.butterflies.enumerated() {
                    let below = lines[boundary - 1 - offset], above = lines[boundary + offset]
                    lines[boundary - 1 - offset] = below * factor.cs + above * factor.ca
                    lines[boundary + offset] = above * factor.cs - below * factor.ca
                }
            }
        }
        return GranuleSpectrum(lines: lines, window: window, bands: bands)
    }

    // MARK: Ear model memory

    mutating func targets(for spectrum: GranuleSpectrum, model: HearingModel) -> NoiseTargets {
        var allowed = model.allowedNoise(for: spectrum)
        if spectrum.window != .short {
            // Noise allowed by a sound that has only just started would be
            // heard before it, so the allowance may only grow so fast.
            if previousAllowed.count == allowed.count {
                let now = allowed
                for band in allowed.indices { allowed[band] = min(allowed[band], previousAllowed[band] * 4) }
                previousAllowed = now
            } else {
                previousAllowed = allowed
            }
        } else {
            previousAllowed = []
        }
        return NoiseTargets(allowed: allowed, spectrum: spectrum, model: model)
    }
}

/// Finds the moments where the upper bands suddenly get much louder.
private struct AttackDetector {
    private var recent = [Float](repeating: 0, count: 6)

    mutating func hasAttack(in slots: [[Float]]) -> Bool {
        var found = false
        for group in 0..<6 {
            var energy: Float = 0
            for channel in slots {
                channel.withUnsafeBufferPointer { channel in
                    for slot in group * 3..<group * 3 + 3 {
                        // From about 3 kHz up, where pre-echo is heard.
                        var part: Float = 0
                        vDSP_svesq(channel.baseAddress! + slot * 32 + 4, 1, &part, 28)
                        energy += part
                    }
                }
            }
            let background = recent.reduce(0, +) / Float(recent.count)
            if energy > 1e-4, energy > background * 10 { found = true }
            recent.removeFirst()
            recent.append(energy)
        }
        return found
    }
}

// MARK: - What the ear lets us get away with

private struct NoiseTargets {
    let allowed: [Float]
    /// Roughly how many bits the spectrum needs at these targets.
    let cost: Float

    init(allowed: [Float], spectrum: GranuleSpectrum, model: HearingModel) {
        self.allowed = allowed
        let widths = model.bands.ranges(for: spectrum.window).map(\.count)
        var total: Float = 0
        for band in allowed.indices where spectrum.energies[band] > allowed[band] {
            let ratio: Float = spectrum.energies[band] / allowed[band]
            total += Float(widths[band]) * log2(1 + ratio.squareRoot())
        }
        cost = total
    }
}

private struct HearingModel {
    let bands: BandLayout
    private let quietLong: [Float]
    private let quietShort: [Float]
    /// `spread[target][masker]`, as a power ratio.
    private let spread: [[Float]]

    init(bands: BandLayout, sampleRate: Double) {
        self.bands = bands
        let nyquist = sampleRate / 2
        quietLong = bands.longWidths.indices.map { band in
            Self.quietThreshold(from: Double(bands.longStarts[band]) / 576 * nyquist,
                                to: Double(bands.longStarts[band + 1]) / 576 * nyquist)
        }
        quietShort = bands.shortWidths.indices.map { band in
            Self.quietThreshold(from: Double(bands.shortStarts[band]) / 192 * nyquist,
                                to: Double(bands.shortStarts[band + 1]) / 192 * nyquist) / 3
        }
        let centres = bands.longWidths.indices.map { band in
            Self.bark(Double(2 * bands.longStarts[band] + bands.longWidths[band]) / 1152 * nyquist)
        }
        // A loud band masks upwards much further than downwards.
        spread = centres.map { target in
            centres.map { masker in
                let distance = target - masker
                let decibels = distance >= 0 ? -12 * distance : 25 * distance
                return Float(pow(10, decibels / 10))
            }
        }
    }

    private static func bark(_ frequency: Double) -> Double {
        let square: Double = (frequency / 7500) * (frequency / 7500)
        let low: Double = 13 * atan(0.00076 * frequency)
        return low + 3.5 * atan(square)
    }

    /// The level below which nothing is heard even in silence, as the energy
    /// of a band's lines. Digital full scale is taken as 96 dB.
    private static func quietThreshold(from low: Double, to high: Double) -> Float {
        var quietest = Double.infinity
        for step in 0...8 {
            let frequency: Double = low + (high - low) * Double(step) / 8
            let kilohertz = max(0.02, frequency / 1000)
            let dip: Double = kilohertz - 3.3
            let low: Double = 3.64 * pow(kilohertz, -0.8)
            let middle: Double = 6.5 * exp(-0.6 * dip * dip)
            let high: Double = 0.001 * pow(kilohertz, 4)
            quietest = min(quietest, low - middle + high)
        }
        // Few people hear anything above 17 kHz, and it is expensive to keep.
        let ceiling = low > 15_000 ? 60.0 : 28.0
        let level: Double = min(quietest, ceiling) - 96
        return Float(pow(10, level / 10))
    }

    func allowedNoise(for spectrum: GranuleSpectrum) -> [Float] {
        guard spectrum.window != .short else { return allowedShort(spectrum.energies) }
        let energies = spectrum.energies
        let ratios = spectrum.lines.withUnsafeBufferPointer { lines in
            bands.longWidths.indices.map { band in
                maskingRatio(lines.baseAddress! + bands.longStarts[band], count: bands.longWidths[band],
                             energy: energies[band], margin: margins[band])
            }
        }
        let maskers = energies.indices.map { energies[$0] * ratios[$0] }
        return energies.indices.map { target in
            var level = maskers[target]
            for masker in maskers.indices where masker != target {
                level = max(level, maskers[masker] * spread[target][masker])
            }
            return max(level, quietLong[target])
        }
    }

    /// A short window cannot tell a bass note from its neighbours, so its lowest
    /// bands get a wide margin too.
    private let shortRatios: [Float] = ([36, 32, 27, 23, 21] + [Float](repeating: 19, count: 8)).map { pow(10, -$0 / 10) }

    private func allowedShort(_ energies: [Float]) -> [Float] {
        // Laid out band by band, three windows each.
        energies.indices.map { index in
            let band = index / 3, window = index % 3
            var level = energies[index] * shortRatios[band]
            if band > 0 { level = max(level, energies[index - 3] * shortRatios[band] * 0.06) }
            // Nothing before the attack may hide behind it.
            if window > 0 { level = min(level, max(energies[index - 1] * 0.5, quietShort[band])) }
            return max(level, quietShort[band])
        }
    }

    /// Decibels kept in hand per band, on top of what the tonality asks for.
    /// Noise under a bass note is the easiest to hear, and a band down there is
    /// so narrow that one is often shared by two notes.
    private let margins: [Float] = [33, 28, 24, 22, 21] + [Float](repeating: 19, count: 12) + [17, 16, 16, 15, 14]

    /// How far below a band's own level its noise must stay. Noise hides noise
    /// well and a pure tone hides it badly, so the ratio follows how peaked the
    /// band's lines are.
    private func maskingRatio(_ lines: UnsafePointer<Float>, count: Int, energy: Float, margin: Float) -> Float {
        guard energy > 0 else { return 0.01 }
        var tonality: Float = 0.6
        if count >= 6 {
            var logarithms: Float = 0
            for index in 0..<count { logarithms += log2(lines[index] * lines[index] + 1e-20) }
            let mean: Float = logarithms / Float(count)
            let flatness: Float = 3.0103 * (mean - log2(energy / Float(count)))
            tonality = min(max((-flatness - 6) / 14, 0), 1)
        }
        let decibels: Float = margin + 8 * tonality
        return pow(10, -decibels / 10)
    }

    /// Sum and difference of the channels, with noise targets that keep both
    /// original channels within theirs.
    func midSide(_ spectra: [GranuleSpectrum], targets: [NoiseTargets]) -> (spectra: [GranuleSpectrum], targets: [NoiseTargets]) {
        let scale = Float(0.5).squareRoot()
        var mid = spectra[0].lines, side = spectra[1].lines
        for line in mid.indices {
            let left = mid[line], right = side[line]
            mid[line] = (left + right) * scale
            side[line] = (left - right) * scale
        }
        let allowed = targets[0].allowed.indices.map { min(targets[0].allowed[$0], targets[1].allowed[$0]) }
        let result = [mid, side].map { GranuleSpectrum(lines: $0, window: spectra[0].window, bands: bands) }
        return (result, result.map { NoiseTargets(allowed: allowed, spectrum: $0, model: self) })
    }
}

// MARK: - Quantising and Huffman coding

/// One channel's half-frame, ready to be written.
private struct CodedGranule {
    var values: [Int32]
    var window: WindowShape
    var globalGain = 0
    var scaleFactors: [Int] = []
    var scaleFactorCompress = 0
    var usesPreEmphasis = false
    var usesCoarseScale = false
    var bigValuePairs = 0
    var quadruples = 0
    var usesSecondQuadTable = false
    var tables = [0, 0, 0]
    /// Line where each region of the big values ends.
    var regionEnds = [0, 0, 0]
    var region0Count = 0
    var region1Count = 0
    var bitCount = 0
}

private enum GranuleCoder {
    /// Quarter-power-of-two exponents of the quantiser step, `-210...45`.
    private static let gainOffset = 210
    private static let steps: [Float] = (0..<256).map { Float(pow(2, Double($0 - gainOffset) / 4)) }
    private static let inverseSteps: [Float] = (0..<256).map { Float(pow(2, -3 * Double($0 - gainOffset) / 16)) }
    private static let largestValue = 8206
    private static let fourThirds: [Float] = (0...largestValue).map { Float(pow(Double($0), 4.0 / 3)) }
    private static let rounding: Float = 0.4054

    /// Bits per scale factor in the lower and upper bands.
    private static let lengths: [(Int, Int)] = [
        (0, 0), (0, 1), (0, 2), (0, 3), (3, 0), (1, 1), (1, 2), (1, 3),
        (2, 1), (2, 2), (2, 3), (3, 1), (3, 2), (3, 3), (4, 2), (4, 3),
    ]
    private static let preEmphasis = [0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 1, 1, 1, 1, 2, 2, 3, 3, 3, 2, 0]

    static func code(_ spectrum: GranuleSpectrum, allowed: [Float], allowance: Float, bands: BandLayout) -> CodedGranule {
        let ranges = bands.ranges(for: spectrum.window)
        var magnitudes = [Float](repeating: 0, count: 576)
        vDSP_vabs(spectrum.lines, 1, &magnitudes, 1, 576)
        var powers = [Float](repeating: 0, count: 576)
        for line in 0..<576 { powers[line] = (magnitudes[line] * magnitudes[line].squareRoot()).squareRoot() }

        // The coarsest step each band tolerates. Nil: the band may be silent.
        let gains: [Int?] = ranges.indices.map { band in
            let limit = allowed[band] * allowance
            guard spectrum.energies[band] > limit else { return nil }
            return coarsestGain(magnitudes, powers, ranges[band], limit: limit)
        }
        var result = scaleFactors(for: gains, window: spectrum.window)
        quantise(spectrum.lines, powers, ranges: ranges, gains: gains, into: &result)
        chooseTables(&result, bands: bands)
        return result
    }

    // MARK: Step sizes

    private static func coarsestGain(_ magnitudes: [Float], _ powers: [Float], _ range: Range<Int>, limit: Float) -> Int {
        magnitudes.withUnsafeBufferPointer { magnitudes in
            powers.withUnsafeBufferPointer { powers in
                var roots: Float = 0, peak: Float = 0
                for line in range {
                    roots += magnitudes[line].squareRoot()
                    peak = max(peak, powers[line])
                }
                // The finest step that still fits the largest codable value.
                let finest: Float = log2(peak / Float(largestValue - 1)) * 16 / 3
                let lowest = min(max(Int(finest.rounded(.up)) + gainOffset, 0), 255)

                func noise(_ gain: Int) -> Float {
                    let step = steps[gain], inverse = inverseSteps[gain]
                    var sum: Float = 0
                    for line in range {
                        let value = Int(powers[line] * inverse + rounding)
                        let miss = magnitudes[line] - fourThirds[min(value, largestValue)] * step
                        sum += miss * miss
                    }
                    return sum
                }
                let ratio: Float = limit * 6.75 / max(roots, 1e-20)
                let estimate: Float = log2(ratio) * 8 / 3
                var gain = min(max(Int(estimate.isFinite ? estimate : 0) + gainOffset, lowest), 255)
                if noise(gain) > limit {
                    while gain > lowest, noise(gain) > limit { gain -= 1 }
                } else {
                    while gain < 255, noise(gain + 1) <= limit { gain += 1 }
                }
                return gain
            }
        }
    }

    /// Turns per-band steps into one global step plus scale factors, which can
    /// only make a band finer and only by so much.
    private static func scaleFactors(for gains: [Int?], window: WindowShape) -> CodedGranule {
        var best = CodedGranule(values: [Int32](repeating: 0, count: 576), window: window)
        best.globalGain = gainOffset
        best.scaleFactors = [Int](repeating: 0, count: gains.count)
        guard let coarsest = gains.compactMap({ $0 }).max() else { return best }

        let isShort = window == .short
        let perBand = isShort ? 3 : 1
        // Bands before `split` get up to 4 bits of scale factor, those after
        // it 3, and the last one has none.
        let split = isShort ? 18 : 11
        let coded = isShort ? 36 : 21

        best.globalGain = -1
        for option in 0..<4 {
            let unit = option & 1 == 0 ? 2 : 4
            let emphasised = option & 2 != 0
            if emphasised && isShort { continue }
            func boost(_ band: Int) -> Int { emphasised ? preEmphasis[band / perBand] : 0 }

            var gain = coarsest
            for (band, wanted) in gains.enumerated() {
                guard let wanted else { continue }
                let most = band >= coded ? 0 : band < split ? 15 : 7
                gain = min(gain, wanted + unit * (most + (band < coded ? boost(band) : 0)))
            }
            let factors = gains.enumerated().map { band, wanted -> Int in
                guard let wanted, band < coded, wanted < gain else { return 0 }
                return max(0, (gain - wanted + unit - 1) / unit - boost(band))
            }
            let largestLow = factors[..<split].max() ?? 0
            let largestHigh = factors[split..<coded].max() ?? 0
            let fitting = lengths.indices.filter { largestLow < 1 << lengths[$0].0 && largestHigh < 1 << lengths[$0].1 }
            func size(_ index: Int) -> Int { lengths[index].0 * split + lengths[index].1 * (coded - split) }
            guard let compress = fitting.min(by: { size($0) < size($1) }) else { continue }

            // A higher global step means coarser bands, so fewer bits; among
            // equals take the smaller scale factors.
            let isBetter = gain > best.globalGain || (gain == best.globalGain && size(compress) < best.bitCount)
            guard isBetter else { continue }
            best.globalGain = gain
            best.scaleFactors = factors
            best.scaleFactorCompress = compress
            best.usesPreEmphasis = emphasised
            best.usesCoarseScale = unit == 4
            best.bitCount = size(compress)
        }
        return best
    }

    private static func quantise(_ lines: [Float], _ powers: [Float], ranges: [Range<Int>], gains: [Int?],
                                 into result: inout CodedGranule) {
        let unit = result.usesCoarseScale ? 4 : 2
        for (band, range) in ranges.enumerated() where gains[band] != nil {
            let boost = result.usesPreEmphasis ? preEmphasis[band] : 0
            let gain = min(max(result.globalGain - unit * (result.scaleFactors[band] + boost), 0), 255)
            let inverse = inverseSteps[gain]
            for line in range {
                let value = min(Int32(powers[line] * inverse + rounding), Int32(largestValue))
                result.values[line] = lines[line] < 0 ? -value : value
            }
        }
    }

    // MARK: Choosing Huffman tables

    private static func chooseTables(_ result: inout CodedGranule, bands: BandLayout) {
        var last = 576
        while last > 0, result.values[last - 1] == 0 { last -= 1 }
        last = (last + 1) & ~1
        // Quadruples of values no larger than one, from the top down.
        var quads = 0
        while last - quads * 4 >= 4 {
            let start = last - quads * 4 - 4
            guard result.values[start..<start + 4].allSatisfy({ abs($0) <= 1 }) else { break }
            quads += 1
        }
        let bigEnd = last - quads * 4
        result.bigValuePairs = bigEnd / 2
        result.quadruples = quads

        var first = 0, second = 0
        for quad in 0..<quads {
            let index = HuffmanCode.quadIndex(result.values, bigEnd + quad * 4)
            let signs = index.nonzeroBitCount
            first += Int(MP3Tables.quadsA[index] >> 24) + signs
            second += Int(MP3Tables.quadsB[index] >> 24) + signs
        }
        result.usesSecondQuadTable = second < first
        result.bitCount += min(first, second)
        guard bigEnd > 0 else { return }

        guard result.window == .long else {
            // With a special window the split is fixed and there are two regions.
            let split = min(36, bigEnd)
            let low = bestTable(result.values, 0..<split), high = bestTable(result.values, split..<bigEnd)
            result.tables = [low.table, high.table, 0]
            result.regionEnds = [split, bigEnd, bigEnd]
            result.bitCount += low.bits + high.bits
            return
        }

        var costs = RegionCosts(values: result.values, end: bigEnd, bands: bands)
        var best = (bits: Int.max, first: 0, second: 0)
        let bandsUsed = costs.bandCount
        for first in 0..<min(16, max(1, bandsUsed)) {
            let low = costs.best(0, first + 1).bits
            for second in 0..<8 where first + second + 2 <= 22 {
                let total = low + costs.best(first + 1, first + second + 2).bits + costs.best(first + second + 2, 22).bits
                if total < best.bits { best = (total, first, second) }
                if first + second + 2 >= bandsUsed { break }
            }
        }
        let ends = [best.first + 1, best.first + best.second + 2]
        result.region0Count = best.first
        result.region1Count = best.second
        result.tables = [costs.best(0, ends[0]).table, costs.best(ends[0], ends[1]).table, costs.best(ends[1], 22).table]
        result.regionEnds = [min(bands.longStarts[ends[0]], bigEnd), min(bands.longStarts[ends[1]], bigEnd), bigEnd]
        result.bitCount += best.bits
    }

    private static func bestTable(_ values: [Int32], _ range: Range<Int>) -> (table: Int, bits: Int) {
        var largest: Int32 = 0
        for line in range { largest = max(largest, abs(values[line])) }
        return HuffmanCode.candidates(for: Int(largest))
            .map { ($0, HuffmanCode.cost(values, range, table: $0)) }
            .min { $0.1 < $1.1 }.map { ($0.0, $0.1) } ?? (0, 0)
    }

    /// Remembers what each band costs with each table, so trying every way of
    /// splitting the spectrum into three regions stays cheap.
    private struct RegionCosts {
        private let values: [Int32]
        private let ranges: [Range<Int>]
        private var known = [Int](repeating: -1, count: 32 * 22)
        private let largest: [Int]
        private var answers: [Int: (table: Int, bits: Int)] = [:]
        let bandCount: Int

        init(values: [Int32], end: Int, bands: BandLayout) {
            self.values = values
            ranges = (0..<22).map { min(bands.longStarts[$0], end)..<min(bands.longStarts[$0 + 1], end) }
            largest = ranges.map { range in range.reduce(0) { max($0, Int(abs(values[$1]))) } }
            bandCount = ranges.prefix { !$0.isEmpty }.count
        }

        mutating func best(_ from: Int, _ to: Int) -> (table: Int, bits: Int) {
            guard from < to else { return (0, 0) }
            let key = from * 32 + to
            if let answer = answers[key] { return answer }
            let peak = largest[from..<to].max() ?? 0
            var answer = (table: 0, bits: Int.max)
            for table in HuffmanCode.candidates(for: peak) {
                var bits = 0
                for band in from..<to {
                    if known[table * 22 + band] < 0 {
                        known[table * 22 + band] = HuffmanCode.cost(values, ranges[band], table: table)
                    }
                    bits += known[table * 22 + band]
                }
                if bits < answer.bits { answer = (table, bits) }
            }
            answers[key] = answer
            return answer
        }
    }
}

/// The standard's Huffman tables. Tables 16...23 and 24...31 share their codes
/// and differ in how many extra bits a large value gets.
private enum HuffmanCode {
    static let extraBits = [
        0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0,
        1, 2, 3, 4, 6, 8, 10, 13, 4, 5, 6, 7, 8, 9, 11, 13,
    ]

    private static let empty: [UInt32] = [0]
    private static let codes: [(width: Int, codes: [UInt32])] = (0..<32).map { table in
        switch table {
        case 1: return (2, MP3Tables.pairs1)
        case 2: return (3, MP3Tables.pairs2)
        case 3: return (3, MP3Tables.pairs3)
        case 5: return (4, MP3Tables.pairs5)
        case 6: return (4, MP3Tables.pairs6)
        case 7: return (6, MP3Tables.pairs7)
        case 8: return (6, MP3Tables.pairs8)
        case 9: return (6, MP3Tables.pairs9)
        case 10: return (8, MP3Tables.pairs10)
        case 11: return (8, MP3Tables.pairs11)
        case 12: return (8, MP3Tables.pairs12)
        case 13: return (16, MP3Tables.pairs13)
        case 15: return (16, MP3Tables.pairs15)
        case 16..<24: return (16, MP3Tables.pairs16)
        case 24..<32: return (16, MP3Tables.pairs24)
        default: return (1, empty)
        }
    }

    static func candidates(for largest: Int) -> [Int] {
        switch largest {
        case 0: return [0]
        case 1: return [1]
        case 2: return [2, 3]
        case 3: return [5, 6]
        case 4...5: return [7, 8, 9]
        case 6...7: return [10, 11, 12]
        case 8...15: return [13, 15]
        default:
            let beyond = largest - 15
            return [16..<24, 24..<32].compactMap { tables in tables.first { beyond < 1 << extraBits[$0] } }
        }
    }

    static func cost(_ values: [Int32], _ range: Range<Int>, table: Int) -> Int {
        guard table > 0, !range.isEmpty else { return 0 }
        let (width, codes) = codes[table]
        let extra = extraBits[table]
        return values.withUnsafeBufferPointer { values in
            codes.withUnsafeBufferPointer { codes in
                var bits = 0
                var line = range.lowerBound
                while line < range.upperBound {
                    let x = Int(abs(values[line])), y = Int(abs(values[line + 1]))
                    bits += Int(codes[min(x, 15) * width + min(y, 15)] >> 24)
                    if x > 0 { bits += 1 }
                    if y > 0 { bits += 1 }
                    if extra > 0 {
                        if x >= 15 { bits += extra }
                        if y >= 15 { bits += extra }
                    }
                    line += 2
                }
                return bits
            }
        }
    }

    static func write(_ values: [Int32], _ range: Range<Int>, table: Int, to bits: inout BitWriter) {
        guard table > 0 else { return }
        let (width, codes) = codes[table]
        let extra = extraBits[table]
        for line in stride(from: range.lowerBound, to: range.upperBound, by: 2) {
            let pair = [values[line], values[line + 1]]
            let code = codes[min(Int(abs(pair[0])), 15) * width + min(Int(abs(pair[1])), 15)]
            bits.append(Int(code & 0xFF_FFFF), Int(code >> 24))
            for value in pair {
                if extra > 0, abs(value) >= 15 { bits.append(Int(abs(value)) - 15, extra) }
                if value != 0 { bits.append(value < 0 ? 1 : 0, 1) }
            }
        }
    }

    static func quadIndex(_ values: [Int32], _ start: Int) -> Int {
        var index = 0
        for offset in 0..<4 { index = index << 1 | (values[start + offset] == 0 ? 0 : 1) }
        return index
    }

    static func writeQuads(_ granule: CodedGranule, to bits: inout BitWriter) {
        let codes = granule.usesSecondQuadTable ? MP3Tables.quadsB : MP3Tables.quadsA
        for quad in 0..<granule.quadruples {
            let start = granule.bigValuePairs * 2 + quad * 4
            let code = codes[quadIndex(granule.values, start)]
            bits.append(Int(code & 0xFF_FFFF), Int(code >> 24))
            for line in start..<start + 4 where granule.values[line] != 0 {
                bits.append(granule.values[line] < 0 ? 1 : 0, 1)
            }
        }
    }
}

// MARK: - Frames

/// Bits, most significant first.
private struct BitWriter {
    private(set) var bytes: [UInt8] = []
    private var buffer: UInt64 = 0
    private var held = 0

    mutating func append(_ value: Int, _ count: Int) {
        guard count > 0 else { return }
        buffer = buffer << UInt64(count) | UInt64(value) & ((1 << UInt64(count)) - 1)
        held += count
        while held >= 8 {
            held -= 8
            bytes.append(UInt8(truncatingIfNeeded: buffer >> UInt64(held)))
        }
    }

    mutating func alignToByte() {
        if held > 0 { append(0, 8 - held) }
    }
}

/// Lays coded half-frames into MP3 frames, choosing each frame's bit rate and
/// letting a frame's data start in space earlier frames left over.
private struct FrameAssembler {
    private static let bitRates = [0, 32, 40, 48, 56, 64, 80, 96, 112, 128, 160, 192, 224, 256, 320]
    private static let largestReservoir = 511

    private let sampleRate: Int
    private let channels: Int
    private var reservoir = 0
    /// Frames whose header is ready but whose data space is not full yet.
    private var open: [(head: [UInt8], capacity: Int)] = []
    private var mainData: [UInt8] = []
    private var offsets: [Int] = []
    private var bytesWritten = 0

    init(sampleRate: Int, channels: Int) {
        self.sampleRate = sampleRate
        self.channels = channels
    }

    private var sideInfoLength: Int { channels == 1 ? 17 : 32 }
    private func frameLength(_ index: Int) -> Int { 144 * Self.bitRates[index] * 1000 / sampleRate }
    private func capacity(_ index: Int) -> Int { frameLength(index) - 4 - sideInfoLength }

    /// Bits the next frame can hold at the very most.
    var largestMainData: Int { (capacity(14) + reservoir) * 8 }

    mutating func add(_ granules: [[CodedGranule]], isMidSide: Bool) -> Data {
        var main = BitWriter()
        for channel in granules.joined() { Self.writeMainData(channel, to: &main) }
        main.alignToByte()
        let needed = main.bytes.count
        let index = (1...14).first { capacity($0) + reservoir >= needed } ?? 14

        let head = head(index, granules, isMidSide: isMidSide, mainDataBegin: reservoir)
        mainData += main.bytes
        open.append((head, capacity(index)))
        reservoir = reservoir + capacity(index) - needed
        if reservoir > Self.largestReservoir {
            // Further back than a later frame can point, so it is filled here.
            mainData += [UInt8](repeating: 0, count: reservoir - Self.largestReservoir)
            reservoir = Self.largestReservoir
        }
        return drain()
    }

    mutating func finish() -> Data {
        let space = open.reduce(0) { $0 + $1.capacity }
        mainData += [UInt8](repeating: 0, count: max(0, space - mainData.count))
        return drain()
    }

    private mutating func drain() -> Data {
        var result = Data()
        var used = 0
        while let next = open.first, mainData.count - used >= next.capacity {
            offsets.append(bytesWritten)
            result.append(contentsOf: next.head)
            result.append(contentsOf: mainData[used..<used + next.capacity])
            used += next.capacity
            bytesWritten += next.head.count + next.capacity
            open.removeFirst()
        }
        if used > 0 { mainData.removeFirst(used) }
        return result
    }

    private static func writeMainData(_ granule: CodedGranule, to bits: inout BitWriter) {
        let split = granule.window == .short ? 18 : 11
        let coded = granule.window == .short ? 36 : 21
        let lengths = scaleFactorLengths(granule.scaleFactorCompress)
        for band in 0..<coded { bits.append(granule.scaleFactors[band], band < split ? lengths.0 : lengths.1) }
        var start = 0
        for region in 0..<3 {
            HuffmanCode.write(granule.values, start..<max(start, granule.regionEnds[region]), table: granule.tables[region], to: &bits)
            start = max(start, granule.regionEnds[region])
        }
        HuffmanCode.writeQuads(granule, to: &bits)
    }

    private static func scaleFactorLengths(_ index: Int) -> (Int, Int) {
        let first = [0, 0, 0, 0, 3, 1, 1, 1, 2, 2, 2, 3, 3, 3, 4, 4]
        let second = [0, 1, 2, 3, 0, 1, 2, 3, 1, 2, 3, 1, 2, 3, 2, 3]
        return (first[index], second[index])
    }

    // MARK: Header and side information

    private func frameHeader(_ index: Int, isMidSide: Bool, to bits: inout BitWriter) {
        bits.append(0xFFFB, 16)
        bits.append(index, 4)
        bits.append(sampleRate == 44_100 ? 0 : sampleRate == 48_000 ? 1 : 2, 2)
        bits.append(0, 2)
        // Joint stereo throughout; the extension says whether this frame uses it.
        bits.append(channels == 1 ? 3 : 1, 2)
        bits.append(isMidSide ? 2 : 0, 2)
        bits.append(0b0100, 4)
    }

    private func head(_ index: Int, _ granules: [[CodedGranule]], isMidSide: Bool, mainDataBegin: Int) -> [UInt8] {
        var bits = BitWriter()
        frameHeader(index, isMidSide: isMidSide, to: &bits)
        bits.append(mainDataBegin, 9)
        bits.append(0, channels == 1 ? 5 : 3)
        bits.append(0, 4 * channels)
        for granule in granules.joined() {
            bits.append(granule.bitCount, 12)
            bits.append(granule.bigValuePairs, 9)
            bits.append(granule.globalGain, 8)
            bits.append(granule.scaleFactorCompress, 4)
            if granule.window == .long {
                bits.append(0, 1)
                for table in granule.tables { bits.append(table, 5) }
                bits.append(granule.region0Count, 4)
                bits.append(granule.region1Count, 3)
            } else {
                bits.append(1, 1)
                bits.append(granule.window.rawValue, 2)
                bits.append(0, 1)
                bits.append(granule.tables[0], 5)
                bits.append(granule.tables[1], 5)
                bits.append(0, 9)
            }
            bits.append(granule.usesPreEmphasis ? 1 : 0, 1)
            bits.append(granule.usesCoarseScale ? 1 : 0, 1)
            bits.append(granule.usesSecondQuadTable ? 1 : 0, 1)
        }
        return bits.bytes
    }

    // MARK: The first frame

    /// A silent frame that carries the frame count and a seek table, so a
    /// player shows the right length for a file whose bit rate varies.
    private static let headerBitRateIndex = 5
    var headerFrameLength: Int { frameLength(Self.headerBitRateIndex) }

    func header() -> Data {
        var bits = BitWriter()
        frameHeader(Self.headerBitRateIndex, isMidSide: false, to: &bits)
        var data = Data(bits.bytes) + Data(count: sideInfoLength)
        let total = bytesWritten + headerFrameLength
        data += Data("Xing".utf8) + UInt32(0b0111).bigEndianData
        data += UInt32(clamping: offsets.count).bigEndianData + UInt32(clamping: total).bigEndianData
        for percent in 0..<100 {
            let frame = offsets.count * percent / 100
            let position = (offsets.isEmpty ? 0 : offsets[frame]) + headerFrameLength
            data.append(UInt8(min(255, position * 256 / max(1, total))))
        }
        return data + Data(count: headerFrameLength - data.count)
    }
}
