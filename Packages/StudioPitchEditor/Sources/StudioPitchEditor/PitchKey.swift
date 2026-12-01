import Foundation

public enum PitchScale: String, CaseIterable, Codable, Sendable {
    case chromatic = "Chromatic"
    case major = "Major"
    case minor = "Minor"
    case harmonicMinor = "Harmonic Minor"
    case melodicMinor = "Melodic Minor"
    case dorian = "Dorian"
    case phrygian = "Phrygian"
    case lydian = "Lydian"
    case mixolydian = "Mixolydian"
    case locrian = "Locrian"
    case majorPentatonic = "Major Pentatonic"
    case minorPentatonic = "Minor Pentatonic"
    case blues = "Blues"

    private var degrees: [Int] {
        switch self {
        case .chromatic: Array(0..<12)
        case .major: [0, 2, 4, 5, 7, 9, 11]
        case .minor: [0, 2, 3, 5, 7, 8, 10]
        case .harmonicMinor: [0, 2, 3, 5, 7, 8, 11]
        case .melodicMinor: [0, 2, 3, 5, 7, 9, 11]
        case .dorian: [0, 2, 3, 5, 7, 9, 10]
        case .phrygian: [0, 1, 3, 5, 7, 8, 10]
        case .lydian: [0, 2, 4, 6, 7, 9, 11]
        case .mixolydian: [0, 2, 4, 5, 7, 9, 10]
        case .locrian: [0, 1, 3, 5, 6, 8, 10]
        case .majorPentatonic: [0, 2, 4, 7, 9]
        case .minorPentatonic: [0, 3, 5, 7, 10]
        case .blues: [0, 3, 5, 6, 7, 10]
        }
    }

    fileprivate func includes(_ degree: Int) -> Bool {
        self == .chromatic || degrees.contains(degree)
    }
}

public struct PitchKey: Equatable, Sendable {
    public let tonic: Int
    public let scale: PitchScale

    public static let chromatic = PitchKey(tonic: 0, scale: .chromatic)
    public static let pitchClassNames = ["C", "C♯", "D", "E♭", "E", "F", "F♯", "G", "A♭", "A", "B♭", "B"]
    static let pickerScales: [PitchScale] = [.minor, .major, .harmonicMinor, .dorian, .phrygian, .mixolydian]
    private static let workerRoots = ["C", "C#", "D", "D#", "E", "F", "F#", "G", "G#", "A", "A#", "B"]
    private static let flatRoots = [1: "Db", 3: "Eb", 6: "Gb", 8: "Ab", 10: "Bb"]

    static let pickerRoots = workerRoots.enumerated().map { index, root in
        flatRoots[index].map { "\(root) / \($0)" } ?? root
    }

    /// The note and scale understood by the worker, with ASCII sharps and a lowercase scale.
    public var workerName: String? {
        guard Self.pickerScales.contains(scale) else { return nil }
        return "\(Self.workerRoots[tonic]) \(scale.rawValue.lowercased())"
    }

    public init(tonic: Int, scale: PitchScale) {
        self.tonic = Self.pitchClass(tonic)
        self.scale = scale
    }

    /// Accepts Beat Finder's note and mode, including enharmonic spellings and Unicode accidentals.
    public init?(beatFinderKey: String) {
        let words = beatFinderKey.lowercased()
            .replacingOccurrences(of: "♯", with: "#")
            .replacingOccurrences(of: "♭", with: "b")
            .split(whereSeparator: \.isWhitespace)
        let natural = ["c": 0, "d": 2, "e": 4, "f": 5, "g": 7, "a": 9, "b": 11]
        guard let root = words.first, let letter = root.first,
              let base = natural[String(letter)] else { return nil }
        let accidental: Int
        switch root.dropFirst() {
        case "": accidental = 0
        case "#": accidental = 1
        case "b": accidental = -1
        default: return nil
        }
        let mode = words.dropFirst().joined(separator: " ")
        guard let scale = PitchScale.allCases.first(where: { $0.rawValue.lowercased() == mode }) else {
            return nil
        }
        self.init(tonic: base + accidental, scale: scale)
    }

    public func contains(_ midiNote: Int) -> Bool {
        scale.includes(Self.pitchClass(Self.pitchClass(midiNote) - tonic))
    }

    /// Equidistant ties resolve to the lower note.
    public func nearestNote(to midiPitch: Double) -> Int {
        let pitch = midiPitch.isFinite ? min(max(0, midiPitch), 127) : Double(tonic)
        let base = Int(pitch.rounded(.down))
        var nearest = tonic
        var distance = Double.infinity
        for candidate in max(0, base - 12)...min(127, base + 12) where contains(candidate) {
            let difference = abs(Double(candidate) - pitch)
            if difference < distance {
                nearest = candidate
                distance = difference
            }
        }
        return nearest
    }

    static func pitchClass(_ midiNote: Int) -> Int { (midiNote % 12 + 12) % 12 }

    static func noteName(_ midiNote: Int) -> String {
        "\(pitchClassNames[pitchClass(midiNote)])\(midiNote / 12 - 1)"
    }
}
