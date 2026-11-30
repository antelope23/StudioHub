import Foundation

public struct VocalNoteBlock: Identifiable, Equatable, Sendable {
    public let id: UUID
    public var startTime: Double
    public var duration: Double
    public var midiNote: Int
    public var centsOffset: Double
    /// RMS pitch variation around a linear drift, in cents.
    public let vibratoDepth: Double
    /// Fitted change in pitch across the note, in cents.
    public let pitchDrift: Double
    /// Formant change in semitones, independent of the pitch shift.
    public var formantShift: Double
    public var gainDb: Double
    public var isLocked: Bool
    /// Fraction of the detected center detuning to remove.
    public var pitchCorrection: Double
    public var vibratoScale: Double

    public init(
        id: UUID = UUID(), startTime: Double, duration: Double, midiNote: Int,
        centsOffset: Double = 0, vibratoDepth: Double = 0, pitchDrift: Double = 0,
        formantShift: Double = 0, gainDb: Double = 0, isLocked: Bool = false,
        pitchCorrection: Double = 0, vibratoScale: Double = 1
    ) {
        self.id = id
        self.startTime = startTime
        self.duration = duration
        self.midiNote = midiNote
        self.centsOffset = centsOffset
        self.vibratoDepth = vibratoDepth
        self.pitchDrift = pitchDrift
        self.formantShift = formantShift
        self.gainDb = gainDb
        self.isLocked = isLocked
        self.pitchCorrection = pitchCorrection
        self.vibratoScale = vibratoScale
    }

    public var endTime: Double { startTime + duration }
}
