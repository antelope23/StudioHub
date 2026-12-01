import Foundation
import Observation

public enum NoteBoundary: Sendable { case start, end }

public struct PitchEditorSnapshot: Sendable {
    public let document: PitchEditorDocument
    public let notes: [VocalNoteBlock]
    let key: PitchKey
    let destinationRanges: [Range<Int>]

    public var requiresNeuralBounce: Bool {
        zip(document.origins, notes).contains { $0.maximumShift(for: $1) > 2 }
    }

    var destinationFrameCount: Int {
        guard let sourceEnd = document.origins.last?.sourceFrames.upperBound,
              let destinationEnd = destinationRanges.last?.upperBound else { return document.audio.samples.count }
        return destinationEnd + (document.audio.samples.count - sourceEnd)
    }

    public func makeWarpMap() throws -> WarpMap {
        let rate = document.audio.sampleRate
        var anchors: [WarpMap.Anchor] = []
        func add(_ source: Int, _ destination: Int, _ kind: WarpMap.Kind) {
            let anchor = WarpMap.Anchor(
                sourceSeconds: Double(source) / rate, destinationSeconds: Double(destination) / rate, kind: kind
            )
            if anchors.last?.sourceSeconds == anchor.sourceSeconds {
                anchors[anchors.count - 1] = anchor
            } else {
                anchors.append(anchor)
            }
        }
        add(0, 0, .consonant)
        for (origin, target) in zip(document.origins, destinationRanges) {
            add(origin.sourceFrames.lowerBound, target.lowerBound, .vowel)
            add(origin.sourceFrames.upperBound, target.upperBound, .consonant)
        }
        add(document.audio.samples.count, destinationFrameCount, .consonant)
        let closing = anchors.removeLast()
        anchors.append(.init(
            sourceSeconds: closing.sourceSeconds, destinationSeconds: closing.destinationSeconds,
            kind: anchors[anchors.count - 1].kind
        ))
        return try WarpMap(anchors)
    }
}

@MainActor
@Observable
public final class PitchEditorSession {
    private struct State: Equatable {
        var notes: [VocalNoteBlock]
        var ranges: [Range<Int>]
        var key: PitchKey
    }

    public let document: PitchEditorDocument
    private var state: State
    private var undoStack: [State] = []
    private var redoStack: [State] = []
    private var editStart: State?
    public private(set) var selectedNoteID: UUID?

    public init(document: PitchEditorDocument, key: PitchKey = .chromatic) {
        self.document = document
        let ranges = document.origins.map(\.sourceFrames)
        var notes = document.analysis.notes
        for index in notes.indices {
            notes[index].startTime = Double(ranges[index].lowerBound) / document.audio.sampleRate
            notes[index].duration = Double(ranges[index].count) / document.audio.sampleRate
        }
        state = State(notes: notes, ranges: ranges, key: key)
    }

    public var notes: [VocalNoteBlock] { state.notes }
    public var key: PitchKey { state.key }
    public var canUndo: Bool { !undoStack.isEmpty }
    public var canRedo: Bool { !redoStack.isEmpty }
    public var requiresNeuralBounce: Bool { snapshot().requiresNeuralBounce }
    public var duration: Double { Double(snapshot().destinationFrameCount) / document.audio.sampleRate }
    public var selectedNote: VocalNoteBlock? {
        guard let id = selectedNoteID, let index = document.noteIndices[id] else { return nil }
        return state.notes[index]
    }

    public func snapshot() -> PitchEditorSnapshot {
        PitchEditorSnapshot(document: document, notes: state.notes, key: state.key, destinationRanges: state.ranges)
    }

    public func selectNote(_ id: UUID?) {
        selectedNoteID = id.flatMap { document.noteIndices[$0] == nil ? nil : $0 }
    }

    public func setKey(_ key: PitchKey) {
        var next = state
        next.key = key
        apply(next)
    }

    /// The displayed center includes the correction slider and any manual retuning.
    public func centerPitch(of note: VocalNoteBlock) -> Double {
        guard let index = document.noteIndices[note.id] else { return Double(note.midiNote) + note.centsOffset / 100 }
        return document.origins[index].center(for: note)
    }

    public func setPitch(of id: UUID, to midiPitch: Double) {
        guard midiPitch.isFinite else { return }
        changeUnlockedNote(id) { note, origin in
            let target = min(127, max(0, midiPitch))
            guard abs(target - origin.center(for: note)) > 1e-10 else { return }
            if let index = document.noteIndices[id], let initial = editStart?.notes[index],
               initial.pitchCorrection == note.pitchCorrection, abs(target - origin.center(for: initial)) <= 1e-10 {
                note.midiNote = initial.midiNote
                note.centsOffset = initial.centsOffset
                return
            }
            let uncorrected = target + origin.note.centsOffset * note.pitchCorrection / 100
            note.midiNote = Int(min(127, max(0, uncorrected.rounded())))
            note.centsOffset = (uncorrected - Double(note.midiNote)) * 100
        }
    }

    public func setPitchCorrection(_ value: Double, for id: UUID) {
        guard value.isFinite else { return }
        changeUnlockedNote(id) { note, _ in note.pitchCorrection = min(1, max(0, value)) }
    }

    public func setVibratoScale(_ value: Double, for id: UUID) {
        guard value.isFinite else { return }
        changeUnlockedNote(id) { note, _ in note.vibratoScale = min(2, max(0, value)) }
    }

    public func setFormantShift(_ semitones: Double, for id: UUID) {
        guard semitones.isFinite else { return }
        changeUnlockedNote(id) { note, _ in note.formantShift = min(12, max(-12, semitones)) }
    }

    public func setGain(_ decibels: Double, for id: UUID) {
        guard decibels.isFinite else { return }
        changeUnlockedNote(id) { note, _ in note.gainDb = min(24, max(-60, decibels)) }
    }

    public func setLocked(_ locked: Bool, for id: UUID) {
        guard let index = document.noteIndices[id] else { return }
        var next = state
        next.notes[index].isLocked = locked
        apply(next)
    }

    /// With a note ID, snap that note. With nil, snap all unlocked notes as one edit.
    public func snapToKey(noteID: UUID? = nil) {
        var next = state
        for index in next.notes.indices where !next.notes[index].isLocked {
            let note = next.notes[index]
            guard noteID == nil || note.id == noteID else { continue }
            let origin = document.origins[index]
            next.notes[index].midiNote = key.nearestNote(to: origin.center(for: note))
            next.notes[index].centsOffset = origin.note.centsOffset
            next.notes[index].pitchCorrection = 1
        }
        apply(next)
    }

    /// Collocated source boundaries share one destination anchor. Resizing either edge moves both.
    public func setBoundary(of id: UUID, edge: NoteBoundary, to seconds: Double) {
        let rate = document.audio.sampleRate
        guard let index = document.noteIndices[id], !state.notes[index].isLocked,
              let frame = sampleFrame(at: seconds, sampleRate: rate) else { return }
        let current = state.ranges[index]
        var next = state
        switch edge {
        case .start:
            let previous = index > 0 ? state.ranges[index - 1] : nil
            let shared = index > 0 && document.origins[index - 1].sourceFrames.upperBound ==
                document.origins[index].sourceFrames.lowerBound
            if shared && state.notes[index - 1].isLocked { return }
            let lower: Int
            if let previous {
                lower = shared ? previous.lowerBound + minimumLength(at: index - 1) : previous.upperBound + 1
            } else {
                lower = document.origins[index].sourceFrames.lowerBound == 0 ? 0 : 1
            }
            let boundary = min(current.upperBound - minimumLength(at: index), max(lower, frame))
            if shared, let previous { update(index - 1, previous.lowerBound..<boundary, in: &next) }
            update(index, boundary..<current.upperBound, in: &next)
        case .end:
            let following = index + 1 < state.ranges.count ? state.ranges[index + 1] : nil
            let shared = following != nil && document.origins[index].sourceFrames.upperBound ==
                document.origins[index + 1].sourceFrames.lowerBound
            if shared && state.notes[index + 1].isLocked { return }
            let upper: Int
            if let following {
                upper = shared ? following.upperBound - minimumLength(at: index + 1) : following.lowerBound - 1
            } else {
                let trailingFrames = document.audio.samples.count - document.origins[index].sourceFrames.upperBound
                upper = max(current.upperBound, (1 << 50) - trailingFrames)
            }
            let boundary = max(current.lowerBound + minimumLength(at: index), min(upper, frame))
            if shared, let following { update(index + 1, boundary..<following.upperBound, in: &next) }
            update(index, current.lowerBound..<boundary, in: &next)
        }
        apply(next)
    }

    public func beginEdit() {
        if editStart == nil { editStart = state }
    }

    public func endEdit() {
        guard let before = editStart else { return }
        editStart = nil
        if before != state { remember(before) }
    }

    public func cancelEdit() {
        guard let before = editStart else { return }
        editStart = nil
        state = before
    }

    public func undo() {
        endEdit()
        guard let previous = undoStack.popLast() else { return }
        redoStack.append(state)
        state = previous
    }

    public func redo() {
        endEdit()
        guard let next = redoStack.popLast() else { return }
        undoStack.append(state)
        state = next
    }

    private func minimumLength(at index: Int) -> Int {
        let sourceLength = document.origins[index].sourceFrames.count
        let thirtyMilliseconds = 0.030 * document.audio.sampleRate
        return max(1, Int(min(Double(sourceLength), thirtyMilliseconds).rounded()))
    }

    private func update(_ index: Int, _ range: Range<Int>, in state: inout State) {
        state.ranges[index] = range
        state.notes[index].startTime = Double(range.lowerBound) / document.audio.sampleRate
        state.notes[index].duration = Double(range.count) / document.audio.sampleRate
    }

    private func changeUnlockedNote(_ id: UUID, _ change: (inout VocalNoteBlock, NoteOrigin) -> Void) {
        guard let index = document.noteIndices[id], !state.notes[index].isLocked else { return }
        var next = state
        change(&next.notes[index], document.origins[index])
        apply(next)
    }

    private func apply(_ next: State) {
        guard next != state else { return }
        if editStart == nil { remember(state) }
        state = next
    }

    private func remember(_ previous: State) {
        undoStack.append(previous)
        if undoStack.count > 100 { undoStack.removeFirst() }
        redoStack.removeAll()
    }
}
