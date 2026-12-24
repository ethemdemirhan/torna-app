import Foundation
import ToolPlan

/// Changes decoded samples. Knows nothing about files, so every rule can be tested with plain numbers.
struct SoundFilter: Sendable {
    var silences: [TimeSpan] = []
    var gain: Float = 1
    var change: ChannelChange?

    func outputChannels(_ input: Int) -> Int {
        switch change {
        case .mono, .left, .right: 1
        case .swap, nil: input
        }
    }

    /// `samples` holds one value per channel for each frame. `start` is the time of the first frame.
    func apply(_ samples: [Float], channels: Int, start: Double, rate: Double) -> [Float] {
        var samples = samples
        let frames = samples.count / channels
        for silence in silences {
            // Rounded outward, so that not a single sample of the hidden part is left.
            let first = min(max(0, ((silence.start - start) * rate).rounded(.down)), Double(frames))
            let last = min(max(0, ((silence.end - start) * rate).rounded(.up)), Double(frames))
            if first < last { for index in Int(first) * channels..<Int(last) * channels { samples[index] = 0 } }
        }
        if gain != 1 { for index in samples.indices { samples[index] = min(max(samples[index] * gain, -1), 1) } }
        guard let change, channels == 2 else { return samples }
        return switch change {
        case .mono: (0..<frames).map { (samples[$0 * 2] + samples[$0 * 2 + 1]) / 2 }
        case .left: (0..<frames).map { samples[$0 * 2] }
        case .right: (0..<frames).map { samples[$0 * 2 + 1] }
        case .swap: (0..<frames).flatMap { [samples[$0 * 2 + 1], samples[$0 * 2]] }
        }
    }
}

/// Loudness as in ITU-R BS.1770-4: weighted, measured in overlapping blocks, quiet blocks left out.
struct LoudnessMeter {
    private struct Biquad {
        let (b0, b1, b2, a1, a2): (Double, Double, Double, Double, Double)
        var z1 = 0.0
        var z2 = 0.0

        mutating func callAsFunction(_ x: Double) -> Double {
            let y = b0 * x + z1
            z1 = b1 * x - a1 * y + z2
            z2 = b2 * x - a2 * y
            return y
        }

        /// Models the head: high tones sound louder.
        static func shelf(_ rate: Double) -> Biquad {
            let (k, q) = (tan(.pi * 1_681.974450955533 / rate), 0.7071752369554196)
            let high = pow(10, 3.999843853973347 / 20)
            let band = pow(high, 0.4996667741545416)
            let a0 = 1 + k / q + k * k
            return Biquad(
                b0: (high + band * k / q + k * k) / a0, b1: 2 * (k * k - high) / a0, b2: (high - band * k / q + k * k) / a0,
                a1: 2 * (k * k - 1) / a0, a2: (1 - k / q + k * k) / a0)
        }

        /// Very low tones do not count.
        static func highPass(_ rate: Double) -> Biquad {
            let (k, q) = (tan(.pi * 38.13547087602444 / rate), 0.5003270373238773)
            let a0 = 1 + k / q + k * k
            return Biquad(b0: 1, b1: -2, b2: 1, a1: 2 * (k * k - 1) / a0, a2: (1 - k / q + k * k) / a0)
        }
    }

    private let channels: Int
    /// A tenth of a second. Four of them make one block.
    private let stepFrames: Int
    private var filters: [(Biquad, Biquad)]
    private var steps: [Double] = []
    private var sum = 0.0
    private var frames = 0
    private(set) var peak: Float = 0

    init(channels: Int, rate: Double) {
        self.channels = channels
        stepFrames = max(1, Int((rate / 10).rounded()))
        filters = Array(repeating: (.shelf(rate), .highPass(rate)), count: channels)
    }

    mutating func add(_ samples: [Float]) {
        var index = 0
        while index + channels <= samples.count {
            for channel in 0..<channels {
                let sample = samples[index + channel]
                peak = max(peak, abs(sample))
                let shelved = filters[channel].0(Double(sample))
                let weighted = filters[channel].1(shelved)
                sum += weighted * weighted
            }
            index += channels
            frames += 1
            if frames == stepFrames {
                steps.append(sum / Double(stepFrames))
                (sum, frames) = (0, 0)
            }
        }
    }

    /// Nil for silence.
    var loudness: Double? {
        func level(_ power: Double) -> Double { -0.691 + 10 * log10(power) }
        func mean(_ blocks: [Double]) -> Double { blocks.reduce(0, +) / Double(blocks.count) }
        var steps = steps
        // Sounds shorter than one block are measured as a whole.
        if steps.count < 4 {
            guard frames > 0 || !steps.isEmpty else { return nil }
            let total = steps.reduce(0) { $0 + $1 * Double(stepFrames) } + sum
            steps = Array(repeating: total / Double(steps.count * stepFrames + frames), count: 4)
        }
        let blocks = (0...(steps.count - 4)).map { mean(Array(steps[$0..<($0 + 4)])) }
        let audible = blocks.filter { $0 > 0 && level($0) > -70 }
        guard !audible.isEmpty else { return nil }
        let gate = level(mean(audible)) - 10
        return level(mean(audible.filter { level($0) > gate }))
    }

    /// Never so much that the loudest sample would be cut off.
    func gain(to target: Double) -> Float {
        guard let loudness, peak > 0 else { return 1 }
        let highest = pow(10, -1.0 / 20) / Double(peak)
        return Float(min(pow(10, (target - loudness) / 20), highest))
    }
}
