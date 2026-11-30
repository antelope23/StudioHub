import Foundation

/// A local pitch-synchronous overlap-add audition backend. It works on caller threads.
public struct LocalPitchPreviewBackend: PitchTimeStretchBackend {
    public init() {}

    public func render(_ audio: PitchAudio, plan: PitchRenderPlan, outputFrames: Range<Int>) throws -> [Float] {
        guard plan.tonalityLimitHz == 0, plan.sampleRate == audio.sampleRate,
              outputFrames.lowerBound >= 0, outputFrames.upperBound <= plan.timing.outputFrameCount,
              !outputFrames.isEmpty else { throw PitchEditorError.invalidRenderRange }
        let timing = plan.timing
        let stretchesTime = zip(timing.anchors, timing.anchors.dropFirst()).contains { left, right in
            right.sourceFrame - left.sourceFrame != right.destinationFrame - left.destinationFrame
        }
        let changesPitch = plan.pitchCurve.points.contains { $0.semitones != 0 }
        let changesFormants = plan.controls.contains { $0.formantSemitones != 0 }
        if !stretchesTime, !changesPitch, !changesFormants,
           let source = timing.sourceFrame(atDestinationFrame: Double(outputFrames.lowerBound)),
           let first = Int(exactly: source), outputFrames.count <= audio.samples.count - first {
            return Array(audio.samples[first..<(first + outputFrames.count)])
        }

        var output = [Float](repeating: 0, count: outputFrames.count)
        for index in output.indices {
            if index.isMultiple(of: 4096) { try Task.checkCancellation() }
            if let source = timing.sourceFrame(atDestinationFrame: Double(outputFrames.lowerBound + index)) {
                output[index] = sample(audio.samples, at: source)
            }
        }
        guard stretchesTime || changesPitch || changesFormants else { return output }

        let analysis = plan.analysis
        let rate = plan.sampleRate
        let firstAnchor = timing.anchors[0]
        let lastAnchor = timing.anchors[timing.anchors.count - 1]
        for run in voicedRuns(analysis) {
            try Task.checkCancellation()
            let seconds = analysis.frames[run.lowerBound].time
            let endSeconds = analysis.frameEnds[run.upperBound - 1]
            let sourceStart = max(Double(firstAnchor.sourceFrame), seconds * rate)
            let sourceEnd = min(Double(lastAnchor.sourceFrame), endSeconds * rate)
            guard sourceStart < sourceEnd,
                  let destinationStart = timing.destinationFrame(atSourceFrame: sourceStart),
                  let destinationEnd = timing.destinationFrame(atSourceFrame: sourceEnd),
                  destinationStart < Double(outputFrames.upperBound),
                  destinationEnd > Double(outputFrames.lowerBound) else { continue }
            if !stretchesTime {
                let firstPoint = plan.pitchCurve.points.firstIndexAfter { $0.sourceSeconds < seconds }
                let lastPoint = plan.pitchCurve.points.firstIndexAfter { $0.sourceSeconds < endSeconds }
                guard (firstPoint..<lastPoint).contains(where: {
                    plan.pitchCurve.points[$0].semitones != 0 || plan.controls[$0].formantSemitones != 0
                }) else { continue }
            }

            let visibleStart = max(destinationStart, Double(outputFrames.lowerBound))
            let visibleEnd = min(destinationEnd, Double(outputFrames.upperBound))
            let extent = visibleStart..<visibleEnd
            let synth = VoicedGrains(
                audio: audio, plan: plan, contour: analysis.frames[run],
                source: sourceStart..<sourceEnd, destination: destinationStart..<destinationEnd
            )
            try synth.mix(into: &output, range: outputFrames, extent: extent)
        }
        return output
    }

    private func voicedRuns(_ analysis: PitchAnalysis) -> [Range<Int>] {
        var runs: [Range<Int>] = []
        for next in analysis.noteFrameRanges {
            if let previous = runs.last, previous.upperBound == next.lowerBound,
               analysis.frameEnds[previous.upperBound - 1] == analysis.frames[next.lowerBound].time {
                runs[runs.count - 1] = previous.lowerBound..<next.upperBound
            } else {
                runs.append(next)
            }
        }
        return runs
    }
}

private struct VoicedGrains {
    let audio: PitchAudio
    let plan: PitchRenderPlan
    let contour: ArraySlice<PitchFrame>
    let source: Range<Double>
    let destination: Range<Double>

    func mix(into output: inout [Float], range: Range<Int>, extent: Range<Double>) throws {
        let rate = audio.sampleRate
        let context = rate * 0.085
        let contextStart = max(destination.lowerBound, extent.lowerBound - context)
        let contextEnd = min(destination.upperBound, extent.upperBound + context)
        guard let first = plan.timing.sourceFrame(atDestinationFrame: contextStart),
              let last = plan.timing.sourceFrame(atDestinationFrame: contextEnd) else { return }
        let marks = try sourceMarks(in: max(source.lowerBound, first - context)..<min(source.upperBound, last + context))
        guard !marks.isEmpty else { return }

        let lower = max(range.lowerBound, Int(extent.lowerBound.rounded(.up)))
        let upper = min(range.upperBound, Int(extent.upperBound.rounded(.up)))
        guard lower < upper else { return }
        var sum = [Float](repeating: 0, count: upper - lower)
        var weights = sum
        var position = contextStart
        var grain = 0
        while position < contextEnd {
            if grain.isMultiple(of: 128) { try Task.checkCancellation() }
            grain += 1
            guard let input = plan.timing.sourceFrame(atDestinationFrame: position) else { break }
            let time = input / rate
            let sourceHz = frequency(at: time)
            let targetHz = playable(sourceHz * exp2(plan.pitchCurve.semitones(atSourceSeconds: time) / 12))
            let period = rate / targetHz
            let formant = plan.formantFactor(atSourceSeconds: time)
            let radius = max(period, min(2 * period, rate / (sourceHz * formant)))
            let mark = nearestMark(to: input, in: marks)
            let begin = max(lower, Int((position - radius).rounded(.up)))
            let end = min(upper, Int((position + radius).rounded(.up)))
            if begin < end {
                for frame in begin..<end {
                    let offset = Double(frame) - position
                    let sourcePosition = mark + offset * formant
                    guard source.contains(sourcePosition) else { continue }
                    let weight = Float(0.5 + 0.5 * cos(.pi * offset / radius))
                    sum[frame - lower] += weight * sample(audio.samples, at: sourcePosition)
                    weights[frame - lower] += weight
                }
            }
            position += period
        }

        let transition = rate * 0.008
        for frame in lower..<upper {
            let weight = weights[frame - lower]
            guard weight > 1e-5 else { continue }
            let edge = min(Double(frame) - destination.lowerBound, destination.upperBound - Double(frame))
            let fade = 0.5 - 0.5 * cos(.pi * min(1, edge / transition))
            let mix = Float(fade) * min(1, weight)
            output[frame - range.lowerBound] *= 1 - mix
            output[frame - range.lowerBound] += mix * sum[frame - lower] / weight
        }
    }

    private func sourceMarks(in range: Range<Double>) throws -> [Double] {
        var marks: [Double] = []
        var position = range.lowerBound + 0.5 * audio.sampleRate / frequency(at: range.lowerBound / audio.sampleRate)
        while position < range.upperBound {
            if marks.count.isMultiple(of: 128) { try Task.checkCancellation() }
            let period = audio.sampleRate / frequency(at: position / audio.sampleRate)
            let search = period * (marks.isEmpty ? 0.5 : 0.20)
            let lower = Int(max(range.lowerBound, position - search).rounded(.up))
            let upper = min(audio.samples.count - 1, Int(min(range.upperBound, position + search).rounded(.down)))
            var mark = position
            var distance = Double.infinity
            if lower < upper {
                for index in lower..<upper where audio.samples[index] <= 0 && audio.samples[index + 1] > 0 {
                    let left = Double(audio.samples[index])
                    let right = Double(audio.samples[index + 1])
                    let crossing = Double(index) - left / (right - left)
                    let error = abs(position - crossing)
                    if error < distance {
                        mark = crossing
                        distance = error
                    }
                }
            }
            marks.append(mark)
            position = mark + period
        }
        return marks
    }

    private func frequency(at seconds: Double) -> Double {
        let next = contour.firstIndexAfter { $0.time <= seconds }
        guard next > contour.startIndex else { return playable(contour[contour.startIndex].f0Hz) }
        let left = contour[next - 1]
        guard next < contour.endIndex else { return playable(left.f0Hz) }
        let right = contour[next]
        let fraction = (seconds - left.time) / (right.time - left.time)
        return playable(left.f0Hz * (1 - fraction) + right.f0Hz * fraction)
    }

    private func playable(_ frequency: Double) -> Double {
        min(audio.sampleRate * 0.45, max(min(25, audio.sampleRate * 0.1), frequency))
    }

    private func nearestMark(to frame: Double, in marks: [Double]) -> Double {
        let next = marks.firstIndexAfter { $0 < frame }
        guard next > 0 else { return marks[0] }
        guard next < marks.count else { return marks[next - 1] }
        return frame - marks[next - 1] <= marks[next] - frame ? marks[next - 1] : marks[next]
    }
}

private func sample(_ audio: [Float], at frame: Double) -> Float {
    guard frame >= 0, frame < Double(audio.count) else { return 0 }
    let index = Int(frame)
    let fraction = Float(frame - Double(index))
    let next = min(index + 1, audio.count - 1)
    return audio[index] * (1 - fraction) + audio[next] * fraction
}
