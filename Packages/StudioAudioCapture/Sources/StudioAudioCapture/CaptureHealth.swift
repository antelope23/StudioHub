import CStudioCapture

public struct CaptureSampleRate: Equatable, Sendable {
    public let nominal: Double
    public let measured: Double
    /// The verified PCM rate rounded to its standard rate within the clock tolerance.
    public let effective: Int

    init(nominal: Double, measured: Double) {
        self.nominal = nominal
        self.measured = measured
        let standard = [8_000, 11_025, 16_000, 22_050, 24_000, 32_000, 44_100, 48_000,
                        64_000, 88_200, 96_000, 176_400, 192_000, 352_800, 384_000]
        let closest = standard.min { abs(Double($0) - measured) < abs(Double($1) - measured) }!
        let tolerance = measured * 0.005
        if abs(Double(closest) - measured) <= tolerance {
            effective = closest
        } else if abs(nominal - measured) <= tolerance {
            effective = Int(nominal.rounded())
        } else {
            effective = Int(measured.rounded())
        }
    }
}

public enum ZeroStreamReason: Equatable, Sendable {
    case noFrames
    case silentActiveProcesses
}

public enum ProcessTapStatus: Equatable, Sendable {
    case stopped
    case reconnecting
    case verifyingSampleRate(nominal: Double)
    case waitingForAudio(CaptureSampleRate)
    case running(CaptureSampleRate)
    /// Capture has stalled or appears blocked. macOS may have denied system audio access.
    case zeroStream(ZeroStreamReason)
}

struct CaptureHealth {
    let nominalRate: Double
    private(set) var sampleRate: CaptureSampleRate?
    private var lastFrameCount: UInt64 = 0
    private var lastFrameTime: ContinuousClock.Instant
    private var activeSince: ContinuousClock.Instant?

    init(nominalRate: Double, startedAt: ContinuousClock.Instant) {
        self.nominalRate = nominalRate
        lastFrameTime = startedAt
    }

    mutating func update(
        _ observation: StudioCaptureObservation, at now: ContinuousClock.Instant, expectingSignal: Bool
    ) -> ProcessTapStatus {
        if observation.received_frames != lastFrameCount {
            lastFrameCount = observation.received_frames
            lastFrameTime = now
        }
        if expectingSignal {
            if activeSince == nil { activeSince = now }
        } else {
            activeSince = nil
        }
        if sampleRate == nil, observation.measured_sample_rate > 0 {
            sampleRate = CaptureSampleRate(nominal: nominalRate, measured: observation.measured_sample_rate)
        }

        if now - lastFrameTime >= .seconds(2) { return .zeroStream(.noFrames) }
        if !observation.has_signal, let activeSince, now - activeSince >= .seconds(2) {
            return .zeroStream(.silentActiveProcesses)
        }
        guard let sampleRate else { return .verifyingSampleRate(nominal: nominalRate) }
        return observation.has_signal ? .running(sampleRate) : .waitingForAudio(sampleRate)
    }
}
