import Accelerate
import CStudioDSP
import Foundation

public enum LiveKeyProfile: Sendable {
    case edma
    case bgate

    // Normalized weights digitized from Faraldo, Jordà & Herrera (AES 2017), Figure 2.
    // https://mtg.upf.edu/system/files/publications/aes_FARALDO_cameraReady.pdf
    fileprivate var weights: [[Double]] {
        switch self {
        case .edma:
            [
                [1, 0.28, 0.50, 0.40, 0.60, 0.56, 0.32, 0.80, 0.32, 0.45, 0.42, 0.39],
                [1, 0.31, 0.44, 0.58, 0.33, 0.50, 0.29, 0.78, 0.43, 0.29, 0.53, 0.32],
            ]
        case .bgate:
            [
                [1, 0, 0.42, 0, 0.53, 0.37, 0, 0.77, 0, 0.38, 0.21, 0.30],
                [1, 0, 0.36, 0.39, 0, 0.38, 0, 0.74, 0.27, 0, 0.42, 0.23],
            ]
        }
    }
}

public enum PitchClass: Int, CaseIterable, Sendable {
    case c, cSharp, d, dSharp, e, f, fSharp, g, gSharp, a, aSharp, b
}

public enum KeyMode: Sendable {
    case major
    case minor
}

public struct LiveKey: Equatable, Sendable {
    public let tonic: PitchClass
    public let mode: KeyMode
    /// Difference between the best and next-best profile correlations.
    public let confidence: Double

    public var name: String {
        let notes = ["C", "C#", "D", "Eb", "E", "F", "F#", "G", "Ab", "A", "Bb", "B"]
        return "\(notes[tonic.rawValue]) \(mode == .major ? "major" : "minor")"
    }
}

public struct LiveMusicSnapshot: Equatable, Sendable {
    public let sampleRate: Int
    public let key: LiveKey?
    public let beatsPerMinute: Double?
}

public enum LiveMusicMode: String, CaseIterable, Sendable {
    case fast, studio, locked

    public var seconds: Double {
        switch self {
        case .fast: 2
        case .studio: 6
        case .locked: 12
        }
    }
}

struct LiveMusicStabilizer {
    var mode: LiveMusicMode {
        didSet {
            if mode != oldValue {
                key.clearCandidate()
                tempo.clearCandidate()
            }
        }
    }
    private var key = StableEstimate<LiveKey>()
    private var tempo = StableEstimate<Double>()

    init(mode: LiveMusicMode) { self.mode = mode }

    mutating func update(key estimate: LiveKey?, bpm: Double?, interval: Double) -> (key: LiveKey?, bpm: Double?) {
        key.update(estimate, interval: interval, hold: mode.seconds,
                   matches: { $0.tonic == $1.tonic && $0.mode == $1.mode }, blend: { _, new in new })
        tempo.update(bpm, interval: interval, hold: mode.seconds,
                     matches: { abs($0 - $1) <= 2 }, blend: { $0 + 0.2 * ($1 - $0) })
        return (key.value, tempo.value)
    }
}

private struct StableEstimate<Value> {
    private(set) var value: Value?
    private var candidate: Value?
    private var elapsed: Double = 0

    mutating func clearCandidate() {
        candidate = nil
        elapsed = 0
    }

    mutating func update(
        _ estimate: Value?, interval: Double, hold: Double,
        matches: (Value, Value) -> Bool, blend: (Value, Value) -> Value
    ) {
        if let value, let estimate, matches(value, estimate) {
            self.value = blend(value, estimate)
            clearCandidate()
            return
        }
        if let candidate, let estimate {
            if !matches(candidate, estimate) { elapsed = 0 }
        } else if (candidate == nil) != (estimate == nil) {
            elapsed = 0
        }
        if elapsed == 0 { candidate = estimate }
        elapsed += interval
        if elapsed >= hold {
            value = estimate
            clearCandidate()
        }
    }
}

final class LiveMusicAnalysis: PCMProcessor {
    private let sampleRate: Int
    private let transform: OpaquePointer
    private let windowSize: Int
    private let hopSize: Int
    private let updateEvery: Int
    private let binWidth: Double
    private let chromaDecay: Double
    private let profile: LiveKeyProfile
    private let keyOnly: Bool
    private let profiles: [[Double]]
    private let window: [Float]
    private var mid: [Float]
    private var side: [Float]
    private var windowed: [Float]
    private var spectrum: [Float]
    private var sideSpectrum: [Float]
    private var previousSpectrum: [Float]
    private var rmsFlux: Float = 0
    private var hasPreviousSpectrum = false
    private var chroma = [Double](repeating: 0, count: 36)
    private var bufferedFrames = 0
    private var windowsProcessed = 0
    private var tempo: LiveTempo
    private var stabilizer: LiveMusicStabilizer?
    private(set) var snapshot: LiveMusicSnapshot

    init?(sampleRate: Int, profile: LiveKeyProfile, mode: LiveMusicMode? = nil, keyOnly: Bool = false) {
        let windowSize = sampleRate >= 88_200 ? 8_192 : 4_096
        guard let transform = studio_dsp_spectrum_create(windowSize) else { return nil }
        self.transform = transform
        self.sampleRate = sampleRate
        self.windowSize = windowSize
        self.profile = profile
        self.keyOnly = keyOnly
        profiles = profile.weights.map(Self.standardize)
        hopSize = windowSize / 4
        updateEvery = max(1, sampleRate / hopSize / 4)
        binWidth = Double(sampleRate) / Double(windowSize)
        chromaDecay = keyOnly ? 1 : exp(-Double(hopSize) / (Double(sampleRate) * 4))
        var window = [Float](repeating: 0, count: windowSize)
        vDSP_hann_window(&window, vDSP_Length(windowSize), Int32(vDSP_HANN_DENORM))
        self.window = window
        mid = [Float](repeating: 0, count: windowSize)
        side = mid
        windowed = mid
        spectrum = [Float](repeating: 0, count: windowSize / 2 + 1)
        sideSpectrum = spectrum
        previousSpectrum = spectrum
        tempo = LiveTempo(hopsPerSecond: Double(sampleRate) / Double(hopSize))
        stabilizer = mode.map(LiveMusicStabilizer.init)
        snapshot = LiveMusicSnapshot(sampleRate: sampleRate, key: nil, beatsPerMinute: nil)
    }

    deinit { studio_dsp_spectrum_destroy(transform) }

    func setMode(_ mode: LiveMusicMode) { stabilizer?.mode = mode }

    func consume(_ pcm: UnsafeBufferPointer<Float>) {
        for index in stride(from: 0, to: pcm.count, by: 2) {
            let left = pcm[index].isFinite ? pcm[index] : 0
            let right = pcm[index + 1].isFinite ? pcm[index + 1] : 0
            mid[bufferedFrames] = left * 0.5 + right * 0.5
            side[bufferedFrames] = left * 0.5 - right * 0.5
            bufferedFrames += 1
            if bufferedFrames == windowSize {
                analyzeWindow()
                let remaining = windowSize - hopSize
                mid.withUnsafeMutableBufferPointer { pcm in
                    _ = memmove(pcm.baseAddress!, pcm.baseAddress! + hopSize, remaining * MemoryLayout<Float>.stride)
                }
                side.withUnsafeMutableBufferPointer { pcm in
                    _ = memmove(pcm.baseAddress!, pcm.baseAddress! + hopSize, remaining * MemoryLayout<Float>.stride)
                }
                bufferedFrames = remaining
            }
        }
    }

    func reset() {
        bufferedFrames = 0
        windowsProcessed = 0
        rmsFlux = 0
        hasPreviousSpectrum = false
        chroma = [Double](repeating: 0, count: 36)
        tempo.reset()
        if let mode = stabilizer?.mode { stabilizer = LiveMusicStabilizer(mode: mode) }
        snapshot = LiveMusicSnapshot(sampleRate: sampleRate, key: nil, beatsPerMinute: nil)
    }

    private func analyzeWindow() {
        let bins = spectrum.count
        vDSP_vmul(mid, 1, window, 1, &windowed, 1, vDSP_Length(windowSize))
        guard studio_dsp_spectrum_analyze(transform, windowed, windowSize, &spectrum, bins) else { return }
        vDSP_vmul(side, 1, window, 1, &windowed, 1, vDSP_Length(windowSize))
        guard studio_dsp_spectrum_analyze(transform, windowed, windowSize, &sideSpectrum, bins) else { return }
        // Retain strong pitches even when opposite polarity cancels the mid channel.
        for bin in 0..<bins { spectrum[bin] = max(spectrum[bin], sideSpectrum[bin]) }
        addPitchPeaks()
        guard !keyOnly else { return }
        addSpectralFlux()
        windowsProcessed += 1
        if windowsProcessed % updateEvery == 0 {
            let key = estimateKey()?.key
            let bpm = tempo.estimate()
            let interval = Double(updateEvery * hopSize) / Double(sampleRate)
            let stable = stabilizer?.update(key: key, bpm: bpm, interval: interval) ?? (key: key, bpm: bpm)
            snapshot = LiveMusicSnapshot(sampleRate: sampleRate, key: stable.key, beatsPerMinute: stable.bpm)
        }
    }

    private func addPitchPeaks() {
        for index in chroma.indices { chroma[index] *= chromaDecay }
        let low = max(1, Int(ceil(55 / binWidth)))
        let high = min(spectrum.count - 2, Int(3_500 / binWidth))
        guard low <= high, let peak = spectrum[low...high].max(), peak >= 0.0001 else { return }
        for bin in low...high {
            let amplitude = spectrum[bin]
            guard amplitude >= peak * 0.04, amplitude > spectrum[bin - 1], amplitude >= spectrum[bin + 1]
            else { continue }
            let l = log(Double(max(spectrum[bin - 1], 1e-9)))
            let c = log(Double(amplitude))
            let r = log(Double(max(spectrum[bin + 1], 1e-9)))
            let curvature = l - 2 * c + r
            let offset = curvature < 0 ? max(-0.5, min(0.5, 0.5 * (l - r) / curvature)) : 0
            let frequency = (Double(bin) + offset) * binWidth
            let midi = 69 + 12 * log2(frequency / 440)
            let pitch = midi * 3
            let center = Int(pitch.rounded())
            let energy = pow(Double(amplitude / peak), 2)
            for index in (center - 1)...(center + 1) {
                let distance = abs(pitch - Double(index))
                let cosine = cos(.pi * distance / 3)
                chroma[((index % 36) + 36) % 36] += energy * cosine * cosine
            }
        }
    }

    private func addSpectralFlux() {
        let lower = max(1, Int(35 / binWidth))
        let upper = min(spectrum.count - 1, Int(7_000 / binWidth))
        var flux: Float = 0
        if lower <= upper {
            for bin in lower...upper {
                let value = log1p(100 * spectrum[bin])
                if hasPreviousSpectrum { flux += max(0, value - previousSpectrum[bin]) }
                previousSpectrum[bin] = value
            }
        }
        hasPreviousSpectrum = true
        tempo.append(max(0, flux - 1.5 * rmsFlux))
        rmsFlux += 0.05 * (flux - rmsFlux)
    }

    func estimateKey() -> (key: LiveKey, correlation: Double)? {
        let tuning = [-1, 0, 1].max { a, b in
            let energyA = (0..<12).reduce(0.0) { $0 + chroma[($1 * 3 + a + 36) % 36] }
            let energyB = (0..<12).reduce(0.0) { $0 + chroma[($1 * 3 + b + 36) % 36] }
            return energyA < energyB
        }!
        var pitch = (0..<12).map { note in
            let center = (note * 3 + tuning + 36) % 36
            return chroma[center] + 0.5 * (chroma[(center + 35) % 36] + chroma[(center + 1) % 36])
        }
        guard let greatest = pitch.max(), greatest > 0.3 else { return nil }
        if profile == .bgate { pitch = pitch.map { $0 < greatest * 0.2 ? 0 : $0 } }
        let input = Self.standardize(pitch)
        var best = -Double.infinity
        var runnerUp = -Double.infinity
        var bestTonic = PitchClass.c
        var bestMode = KeyMode.major
        for (index, template) in profiles.enumerated() {
            for tonic in PitchClass.allCases {
                let score = (0..<12).reduce(0.0) { $0 + template[$1] * input[($1 + tonic.rawValue) % 12] }
                if score > best {
                    runnerUp = best
                    best = score
                    bestTonic = tonic
                    bestMode = index == 0 ? .major : .minor
                } else {
                    runnerUp = max(runnerUp, score)
                }
            }
        }
        guard best >= 0.35, best - runnerUp >= 0.01 else { return nil }
        return (LiveKey(tonic: bestTonic, mode: bestMode, confidence: best - runnerUp), best)
    }

    private static func standardize(_ values: [Double]) -> [Double] {
        let mean = values.reduce(0, +) / Double(values.count)
        let centered = values.map { $0 - mean }
        let norm = sqrt(centered.reduce(0) { $0 + $1 * $1 })
        return norm > 0 ? centered.map { $0 / norm } : centered
    }
}
