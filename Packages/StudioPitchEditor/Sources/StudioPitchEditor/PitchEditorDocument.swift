import Foundation

public struct PitchEditorDocument: Sendable {
    public let audio: PitchAudio
    public let analysis: PitchAnalysis
    public var sourceWAV: URL? { source?.url }
    let source: SourceWAV?
    let origins: [NoteOrigin]
    let noteIndices: [UUID: Int]

    /// When no external contour is supplied, analyze the PCM with the local YIN detector.
    public init(audio: PitchAudio, frames: [PitchFrame]? = nil, analyzer: PitchContourAnalyzer = .init()) throws {
        try self.init(audio: audio, frames: frames, analyzer: analyzer, source: nil)
    }

    public static func openWAV(
        at url: URL, swiftF0JSON: URL? = nil, analyzer: PitchContourAnalyzer = .init()
    ) throws -> PitchEditorDocument {
        let source = try SourceWAV(url)
        let audio = try PitchAudio.readWAV(at: source.url)
        try source.verifyUnchanged()
        let frames = try swiftF0JSON.map { try PitchContourAnalyzer.loadSwiftF0(Data(contentsOf: $0)) }
        return try PitchEditorDocument(audio: audio, frames: frames, analyzer: analyzer, source: source)
    }

    private init(
        audio: PitchAudio, frames: [PitchFrame]?, analyzer: PitchContourAnalyzer, source: SourceWAV?
    ) throws {
        let analysis = try frames.map { try analyzer.segment($0, duration: audio.duration) } ?? analyzer.analyze(audio)
        var origins: [NoteOrigin] = []
        for (note, frameIndices) in zip(analysis.notes, analysis.noteFrameRanges) {
            let start = analysis.frames[frameIndices.lowerBound].time
            let end = analysis.frameEnds[frameIndices.upperBound - 1]
            guard let firstFrame = sampleFrame(at: start, sampleRate: audio.sampleRate),
                  let lastFrame = sampleFrame(at: end, sampleRate: audio.sampleRate),
                  lastFrame > firstFrame,
                  lastFrame <= audio.samples.count,
                  firstFrame >= (origins.last?.sourceFrames.upperBound ?? 0) else {
                throw PitchEditorError.invalidWarpMap
            }
            let residuals = frameIndices.map { index in
                NoteOrigin.residual(of: analysis.frames[index], around: note)
            }
            origins.append(NoteOrigin(
                note: note, sourceFrames: firstFrame..<lastFrame, frameIndices: frameIndices,
                residualRange: (residuals.min() ?? 0)...(residuals.max() ?? 0)
            ))
        }
        self.audio = audio
        self.analysis = analysis
        self.source = source
        self.origins = origins
        self.noteIndices = Dictionary(uniqueKeysWithValues: origins.enumerated().map { ($0.element.note.id, $0.offset) })
    }
}

struct NoteOrigin: Sendable {
    let note: VocalNoteBlock
    let sourceFrames: Range<Int>
    let frameIndices: Range<Int>
    let residualRange: ClosedRange<Double>

    func centerShift(for edited: VocalNoteBlock) -> Double {
        let shift = Double(edited.midiNote - note.midiNote) +
            ((edited.centsOffset - note.centsOffset) - note.centsOffset * edited.pitchCorrection) / 100
        // Splitting a MIDI pitch into note and cents can round differently across an octave.
        let integer = shift.rounded()
        let precision = max(center(for: note).ulp, center(for: edited).ulp)
        return abs(shift - integer) <= precision ? integer : shift
    }

    func center(for edited: VocalNoteBlock) -> Double {
        Double(edited.midiNote) + (edited.centsOffset - note.centsOffset * edited.pitchCorrection) / 100
    }

    func shift(for frame: PitchFrame, edited: VocalNoteBlock) -> Double {
        let center = centerShift(for: edited)
        guard edited.vibratoScale != 1 else { return center }
        return center + (edited.vibratoScale - 1) * Self.residual(of: frame, around: note)
    }

    func maximumShift(for edited: VocalNoteBlock) -> Double {
        let center = centerShift(for: edited)
        let scale = edited.vibratoScale - 1
        return max(abs(center + scale * residualRange.lowerBound), abs(center + scale * residualRange.upperBound))
    }

    static func residual(of frame: PitchFrame, around note: VocalNoteBlock) -> Double {
        let position = (frame.time - note.startTime) / note.duration - 0.5
        return frame.midiPitch - Double(note.midiNote) - (note.centsOffset + note.pitchDrift * position) / 100
    }
}

struct SourceWAV: Equatable, Sendable {
    let url: URL
    let size: Int
    let modified: Date

    init(_ url: URL) throws {
        guard url.isFileURL else { throw PitchEditorError.invalidAudio }
        self.url = url.standardizedFileURL.resolvingSymlinksInPath()
        let values = try self.url.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey, .isRegularFileKey])
        guard values.isRegularFile == true, let size = values.fileSize, let modified = values.contentModificationDate else {
            throw PitchEditorError.invalidAudio
        }
        self.size = size
        self.modified = modified
    }

    func verifyUnchanged() throws {
        // A fresh file URL avoids URLResourceValues cached by the original read.
        guard (try? SourceWAV(URL(fileURLWithPath: url.path))) == self else {
            throw PitchEditorError.sourceWAVChanged
        }
    }
}
