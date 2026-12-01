import Foundation
import StudioMLBridge

public struct RemakeChipGroup: Identifiable, Equatable, Sendable {
    public let category: RemakeChip.Category
    public let chips: [RemakeChip]
    public let isPreferred: Bool

    public var id: RemakeChip.Category { category }
}

extension RemakeManifest {
    public var chordProgressionText: String {
        let bars = chordBars
        guard !bars.isEmpty else { return "" }
        let contiguous = bars.enumerated().allSatisfy { $0.offset + 1 == $0.element.bar }
        let chords = bars.map { contiguous ? $0.chords : "\($0.bar): \($0.chords)" }
        return "| " + chords.joined(separator: " | ") + " |"
    }

    public var tempoAndKeyText: String {
        let tempo = bpm.formatted(.number.precision(.fractionLength(0...2)).locale(Locale(identifier: "ru_RU")))
        return "\(tempo) BPM · \(key)"
    }

    public var summaryText: String {
        let barUnit: String
        switch (barsCount % 100, barsCount % 10) {
        case (11...14, _): barUnit = "тактов"
        case (_, 1): barUnit = "такт"
        case (_, 2...4): barUnit = "такта"
        default: barUnit = "тактов"
        }
        return "\(tempoAndKeyText) · \(barsCount) \(barUnit)"
    }

    /// The constant-BPM vocal guide, with the original-timing export as a fallback for older kits.
    public var vocalBridgeURL: URL? {
        (chips.first { $0.role == .vocalBar1 } ?? chips.first { $0.role == .vocalLogicRaw })?.fileURL
    }

    public func chipGroups(for target: DAWTargetMode) -> [RemakeChipGroup] {
        let preferred: RemakeChip.Category = target == .logicPro ? .masterMIDI : .midi
        let alternate: RemakeChip.Category = target == .logicPro ? .midi : .masterMIDI
        let categories: [RemakeChip.Category] = [preferred, alternate, .audioGuide, .oneShot]
        let matchingChips = chips.filter { $0.dawHint == .both || $0.dawHint.rawValue == target.rawValue }

        return categories.compactMap { category in
            let chips = matchingChips.filter { $0.category == category }
            guard !chips.isEmpty else { return nil }
            // Keep the worker's order within each role, including ranked one-shots.
            let ordered = RemakeChip.Role.allCases.flatMap { role in chips.filter { $0.role == role } }
            return RemakeChipGroup(category: category, chips: ordered, isPreferred: category == preferred)
        }
    }

    var chordBars: [(bar: Int, chords: String)] {
        Dictionary(grouping: chordProgression, by: \.bar).sorted { $0.key < $1.key }.map { bar, entries in
            (bar, entries.sorted { $0.beat < $1.beat }.map(\.chord).joined(separator: " "))
        }
    }
}
