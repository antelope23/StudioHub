import CStudioCapture
import CStudioDSP
import Dispatch

#if compiler(>=6.2)
protocol PCMProcessorMetatype: SendableMetatype {}
#else
protocol PCMProcessorMetatype {}
#endif

protocol PCMProcessor: AnyObject, PCMProcessorMetatype {
    func consume(_ pcm: UnsafeBufferPointer<Float>)
    func reset()
}

enum CaptureReader: Int {
    case metering
    case music
    case shadowPlay
}

/// Each processor has its own serial reader. The writer never waits for a consumer.
final class PCMConsumer<Processor: PCMProcessor>: @unchecked Sendable {
    private let source: CaptureSource
    private let reader: CaptureReader
    private let processor: Processor
    private let queue: DispatchQueue
    private let timer: DispatchSourceTimer
    private let scratch = UnsafeMutablePointer<Float>.allocate(capacity: 8_192)

    init(source: CaptureSource, reader: CaptureReader, processor: Processor, updatesPerSecond: Int) {
        self.source = source
        self.reader = reader
        self.processor = processor
        queue = DispatchQueue(label: "com.studiohub.capture.\(reader)", qos: .userInitiated)
        timer = DispatchSource.makeTimerSource(queue: queue)
        timer.setEventHandler { [weak self] in self?.drain() }
        timer.schedule(deadline: .now(), repeating: .nanoseconds(1_000_000_000 / updatesPerSecond),
                       leeway: .milliseconds(1))
        timer.activate()
    }

    deinit {
        timer.cancel()
        scratch.deallocate()
    }

    func read<Value: Sendable>(_ snapshot: @escaping @Sendable (Processor) -> Value) async -> Value {
        await withCheckedContinuation { continuation in
            queue.async {
                self.drain()
                continuation.resume(returning: snapshot(self.processor))
            }
        }
    }

    private func drain() {
        // One full producer-ring capacity per tick. A contested read is retried next tick.
        for _ in 0..<8 {
            let chunk = studio_capture_source_read(source.storage, reader.rawValue, scratch, 4_096)
            if chunk.discontinuity { processor.reset() }
            if chunk.frames_read == 0 { return }
            let available = chunk.frames_read - chunk.prefix_to_skip
            if available > 0 {
                processor.consume(UnsafeBufferPointer(start: scratch + chunk.prefix_to_skip * 2, count: available * 2))
            }
        }
    }
}

struct CaptureConsumers: Sendable {
    let metering: PCMConsumer<MeteringAnalysis>
    let music: PCMConsumer<LiveMusicAnalysis>?
    let shadowPlay: PCMConsumer<ShadowHistory>

    init(source: CaptureSource, sampleRate: Int, keyProfile: LiveKeyProfile) {
        metering = PCMConsumer(source: source, reader: .metering, processor: MeteringAnalysis(sampleRate: sampleRate),
                              updatesPerSecond: 60)
        music = LiveMusicAnalysis(sampleRate: sampleRate, profile: keyProfile).map {
            PCMConsumer(source: source, reader: .music, processor: $0, updatesPerSecond: 30)
        }
        shadowPlay = PCMConsumer(source: source, reader: .shadowPlay, processor: ShadowHistory(sampleRate: sampleRate),
                                updatesPerSecond: 30)
    }
}

public struct MeteringSnapshot: Equatable, Sendable {
    public let sampleRate: Int
    public let momentaryLUFS: Double?
    public let shortTermLUFS: Double?
    /// The maximum true peak in the current uninterrupted capture.
    public let truePeakDBTP: Double?
    public let stereoCorrelation: Double
}

final class MeteringAnalysis: PCMProcessor {
    private let sampleRate: Int
    private let meter: OpaquePointer?
    private var correlation: Double?

    init(sampleRate: Int) {
        self.sampleRate = sampleRate
        meter = studio_dsp_meter_create(UInt32(sampleRate), STUDIO_DSP_METER_STEREO, 1)
    }

    deinit { if let meter { studio_dsp_meter_destroy(meter) } }

    func consume(_ pcm: UnsafeBufferPointer<Float>) {
        let frames = pcm.count / 2
        correlation = studio_dsp_stereo_correlation(pcm.baseAddress, frames)
        if let meter { studio_dsp_meter_process(meter, pcm.baseAddress, frames) }
    }

    func reset() {
        correlation = nil
        if let meter { studio_dsp_meter_reset(meter) }
    }

    var snapshot: MeteringSnapshot? {
        guard let correlation else { return nil }
        let loudness = meter.map { studio_dsp_meter_read_loudness($0) }
        return MeteringSnapshot(
            sampleRate: sampleRate, momentaryLUFS: loudness?.momentary_lufs,
            shortTermLUFS: loudness?.short_term_lufs,
            truePeakDBTP: meter.map { studio_dsp_meter_read_true_peak($0, false) },
            stereoCorrelation: correlation
        )
    }
}
