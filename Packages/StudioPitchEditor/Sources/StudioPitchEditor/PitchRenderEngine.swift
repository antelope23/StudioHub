import Foundation

public struct PitchRenderPlan: Sendable {
    public struct ControlPoint: Equatable, Sendable {
        public let sourceSeconds: Double
        public let formantSemitones: Double
        public let gainDb: Double
    }

    public let warpMap: WarpMap
    public let timing: WarpMap.SampleMap
    public let pitchCurve: PitchCurve
    public let controls: [ControlPoint]
    public let sampleRate: Double
    public let vocalMode: Bool
    public let tonalityLimitHz: Double
    let analysis: PitchAnalysis

    public func formantFactor(atSourceSeconds seconds: Double) -> Double {
        exp2(control(at: seconds, value: \.formantSemitones) / 12)
    }

    func gainDb(atSourceSeconds seconds: Double) -> Double { control(at: seconds, value: \.gainDb) }

    private func control(at seconds: Double, value: KeyPath<ControlPoint, Double>) -> Double {
        let next = controls.firstIndexAfter { $0.sourceSeconds <= seconds }
        guard next > 0 else { return controls[0][keyPath: value] }
        let left = controls[next - 1]
        guard next < controls.count else { return left[keyPath: value] }
        let right = controls[next]
        let position = (seconds - left.sourceSeconds) / (right.sourceSeconds - left.sourceSeconds)
        return left[keyPath: value] + position * (right[keyPath: value] - left[keyPath: value])
    }
}

/// An off-audio-thread entry point for the shared native stretch backend.
///
/// Produce exactly `outputFrames.count` mono float samples at the input rate. The frame range
/// is on the absolute destination axis, including any leading silence. Evaluate pitch and
/// compensated formants on the source axis. Preserve state across warp intervals and account
/// for both input and output latency, including when rendering an excerpt with pre-roll.
/// For Signalsmith, vocal mode uses round(0.05 * sr) and round(0.015 * sr) samples, half up.
/// Pass `tonalityLimitHz / sampleRate` to the pitch control. The editor applies gain afterwards.
public protocol PitchTimeStretchBackend: Sendable {
    func render(_ audio: PitchAudio, plan: PitchRenderPlan, outputFrames: Range<Int>) throws -> [Float]
}

public struct PitchRenderEngine: Sendable {
    let backend: any PitchTimeStretchBackend

    public init(backend: any PitchTimeStretchBackend = SignalsmithPitchTimeStretchBackend()) {
        self.backend = backend
    }

    public func makePlan(
        _ snapshot: PitchEditorSnapshot, warpMap: WarpMap? = nil,
        vocalMode: Bool = true, tonalityLimitHz: Double = 0
    ) throws -> PitchRenderPlan {
        let audio = snapshot.document.audio
        guard (0...audio.sampleRate / 2).contains(tonalityLimitHz) else {
            throw PitchEditorError.invalidRenderRange
        }
        let map = try warpMap ?? snapshot.makeWarpMap()
        let timing = try map.sampleMap(sampleRate: audio.sampleRate, sourceFrameCount: audio.samples.count)
        let analysis = snapshot.document.analysis
        var pitch: [PitchCurve.Point] = []
        var controls: [PitchRenderPlan.ControlPoint] = []
        func add(_ seconds: Double, _ pitchShift: Double, _ formantShift: Double = 0, _ gain: Double = 0) {
            let point = PitchCurve.Point(sourceSeconds: seconds, semitones: pitchShift)
            let control = PitchRenderPlan.ControlPoint(sourceSeconds: seconds, formantSemitones: formantShift, gainDb: gain)
            if pitch.last?.sourceSeconds == seconds {
                pitch[pitch.count - 1] = point
                controls[controls.count - 1] = control
            } else {
                pitch.append(point)
                controls.append(control)
            }
        }
        add(0, 0)
        let origins = snapshot.document.origins
        for (index, origin) in origins.enumerated() {
            try Task.checkCancellation()
            let edited = snapshot.notes[index]
            let first = origin.frameIndices.lowerBound
            let last = origin.frameIndices.upperBound - 1
            let start = analysis.frames[first].time
            let end = analysis.frameEnds[last]
            let connectedBefore = index > 0 && analysis.frameEnds[origins[index - 1].frameIndices.upperBound - 1] == start
            let connectedAfter = index + 1 < origins.count &&
                analysis.frames[origins[index + 1].frameIndices.lowerBound].time == end
            if !connectedBefore, start > 0 {
                let previousTime = first > 0 ? analysis.frames[first - 1].time : 0
                add(max(pitch.last?.sourceSeconds ?? 0, previousTime, start - 0.012), 0)
            }
            for frameIndex in origin.frameIndices {
                let frame = analysis.frames[frameIndex]
                add(frame.time, origin.shift(for: frame, edited: edited), edited.formantShift, edited.gainDb)
            }
            if !connectedAfter, end < audio.duration {
                add(min(end, analysis.frames[last].time + 0.012), 0)
            }
        }
        let pitchCurve = try PitchCurve(pitch)
        guard let lastPoint = pitchCurve.points.last, lastPoint.sourceSeconds <= audio.duration else {
            throw PitchEditorError.invalidPitchCurve
        }
        return PitchRenderPlan(
            warpMap: map, timing: timing, pitchCurve: pitchCurve, controls: controls, sampleRate: audio.sampleRate,
            vocalMode: vocalMode, tonalityLimitHz: tonalityLimitHz, analysis: analysis
        )
    }

    public func renderPreview(
        _ snapshot: PitchEditorSnapshot, warpMap: WarpMap? = nil, outputFrames: Range<Int>? = nil
    ) throws -> PitchAudio {
        let plan = try makePlan(snapshot, warpMap: warpMap)
        let range = outputFrames ?? 0..<plan.timing.outputFrameCount
        return try render(snapshot.document.audio, plan: plan, range: range)
    }

    func renderNoteAudition(_ snapshot: PitchEditorSnapshot, noteID: UUID) throws -> PitchAudio {
        let plan = try makePlan(snapshot)
        let rate = plan.sampleRate
        guard let index = snapshot.document.noteIndices[noteID] else { throw PitchEditorError.invalidRenderRange }
        let note = snapshot.destinationRanges[index]
        let pad = Int((0.008 * rate).rounded())
        let duration = max(1, Int((0.22 * rate).rounded()))
        let start = max(0, note.lowerBound - pad)
        let end = min(plan.timing.outputFrameCount, start + duration)
        return try render(snapshot.document.audio, plan: plan, range: start..<end)
    }

    private func render(_ audio: PitchAudio, plan: PitchRenderPlan, range: Range<Int>) throws -> PitchAudio {
        guard range.lowerBound >= 0, range.upperBound <= plan.timing.outputFrameCount, !range.isEmpty else {
            throw PitchEditorError.invalidRenderRange
        }
        try Task.checkCancellation()
        var samples = try backend.render(audio, plan: plan, outputFrames: range)
        guard samples.count == range.count else { throw PitchEditorError.invalidBackendOutput }
        if plan.controls.contains(where: { $0.gainDb != 0 }) {
            for index in samples.indices {
                if index.isMultiple(of: 4096) { try Task.checkCancellation() }
                guard let source = plan.timing.sourceFrame(atDestinationFrame: Double(range.lowerBound + index)) else {
                    continue
                }
                samples[index] *= Float(pow(10, plan.gainDb(atSourceSeconds: source / audio.sampleRate) / 20))
            }
        }
        guard samples.allSatisfy(\.isFinite) else { throw PitchEditorError.invalidBackendOutput }
        return try PitchAudio(samples: samples, sampleRate: audio.sampleRate)
    }
}
