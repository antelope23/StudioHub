import AppKit
import SwiftUI

enum RemakeStyle {
    static let canvas = Color(red: 0.076, green: 0.086, blue: 0.100)
    static let surface = Color(red: 0.111, green: 0.128, blue: 0.151)
    static let tile = Color(red: 0.145, green: 0.163, blue: 0.188)
    static let accent = Color(red: 0.57, green: 0.88, blue: 0.76)
    static let action = Color(red: 0.16, green: 0.43, blue: 0.34)
    static let error = Color(red: 1, green: 0.67, blue: 0.65)
    static let border = Color.white.opacity(0.13)
}

extension View {
    @MainActor
    func remakeHelp(_ title: String, _ detail: String, _ callback: RemakeHoverHelp?) -> some View {
        modifier(RemakeHelpModifier(title: title, detail: detail, callback: callback))
    }
}

private struct RemakeHelpModifier: ViewModifier {
    let title: String
    let detail: String
    let callback: RemakeHoverHelp?
    @State private var source = UUID()

    func body(content: Content) -> some View {
        content.help(detail)
            .onHover { callback?(source, $0 ? (title, detail) : nil) }
            .onDisappear { callback?(source, nil) }
    }
}

struct RemakeChordStrip: View {
    let manifest: RemakeManifest
    let compact: Bool
    let onHoverHelp: RemakeHoverHelp?

    var body: some View {
        let bars = manifest.chordBars
        if bars.isEmpty {
            Text("Аккорды не определены")
                .font(.subheadline)
                .foregroundStyle(.secondary)
        } else {
            ScrollView(.horizontal) {
                LazyHStack(spacing: 1) {
                    ForEach(bars, id: \.bar) { bar in
                        VStack(alignment: .leading, spacing: 2) {
                            Text("Такт \(bar.bar)")
                                .font(.system(size: 10, weight: .medium))
                                .foregroundStyle(.secondary)
                                .monospacedDigit()
                            Text(verbatim: bar.chords)
                                .font(.system(size: compact ? 13 : 15, weight: .semibold, design: .monospaced))
                                .foregroundStyle(RemakeStyle.accent)
                                .fixedSize()
                        }
                        .padding(.horizontal, compact ? 8 : 10)
                        .padding(.vertical, compact ? 5 : 6)
                        .frame(minWidth: compact ? 48 : 62, alignment: .leading)
                        .background(RemakeStyle.tile)
                        .accessibilityElement(children: .combine)
                    }
                }
                .clipShape(.rect(cornerRadius: 7))
            }
            .fixedSize(horizontal: false, vertical: true)
            .remakeHelp("Аккорды по тактам", "Прокрутите полосу, чтобы увидеть продолжение прогрессии.", onHoverHelp)
        }
    }
}

struct RemakeChipGrid: View {
    let groups: [RemakeChipGroup]
    let target: DAWTargetMode
    @ObservedObject var player: RemakeChipAuditionPlayer
    let compact: Bool
    let onHoverHelp: RemakeHoverHelp?

    var body: some View {
        VStack(alignment: .leading, spacing: compact ? 10 : 16) {
            ForEach(groups) { group in
                if group.category == .masterMIDI {
                    ForEach(group.chips) { chip in tile(chip, preferred: group.isPreferred) }
                } else {
                    VStack(alignment: .leading, spacing: compact ? 5 : 7) {
                        Label(group.category.title, systemImage: group.category.symbol)
                            .font(compact ? .caption.weight(.semibold) : .subheadline.weight(.semibold))
                            .foregroundStyle(group.isPreferred ? RemakeStyle.accent : .secondary)
                            .accessibilityAddTraits(.isHeader)
                        LazyVGrid(
                            columns: [
                                GridItem(.adaptive(minimum: columnWidth(for: group.category)), spacing: compact ? 5 : 8),
                            ],
                            spacing: compact ? 5 : 8
                        ) {
                            ForEach(group.chips) { chip in tile(chip, preferred: group.isPreferred) }
                        }
                    }
                }
            }
        }
    }

    private func columnWidth(for category: RemakeChip.Category) -> CGFloat {
        if compact { return 130 }
        return category == .audioGuide ? 216 : 174
    }

    private func tile(_ chip: RemakeChip, preferred: Bool) -> some View {
        RemakeChipTile(
            chip: chip,
            isPlaying: player.activeChipID == chip.id,
            preferred: preferred,
            compact: compact,
            target: target,
            onHoverHelp: onHoverHelp
        ) { player.toggle(chip) }
    }
}

private struct RemakeChipTile: View {
    let chip: RemakeChip
    let isPlaying: Bool
    let preferred: Bool
    let compact: Bool
    let target: DAWTargetMode
    let onHoverHelp: RemakeHoverHelp?
    let toggle: () -> Void

    @State private var hovered = false
    @State private var helpSource = UUID()

    private var title: String { chip.role.title(for: target) }
    private var master: Bool { chip.category == .masterMIDI }
    private var audioGuide: Bool { chip.category == .audioGuide }
    private var height: CGFloat {
        if audioGuide { return compact ? 51 : 55 }
        return compact ? 36 : 49
    }
    private var details: String {
        if chip.role == .vocalLogicRaw { return "Без выравнивания" }
        return [chip.noteHint, chip.subtitle]
            .compactMap { $0 }
            .filter { !$0.isEmpty }
            .joined(separator: " · ")
    }
    private var playTitle: String { isPlaying ? "Остановить прослушку" : "Прослушать" }

    var body: some View {
        HStack(spacing: 0) {
            Button(action: toggle) {
                HStack(spacing: compact ? 6 : 9) {
                    if !compact || master {
                        Image(systemName: master ? "square.stack" : "line.3.horizontal")
                            .font(.system(size: master ? 16 : 11, weight: .medium))
                            .foregroundStyle(preferred ? RemakeStyle.accent : .secondary)
                            .accessibilityHidden(true)
                    }
                    VStack(alignment: .leading, spacing: 2) {
                        Text(verbatim: title)
                            .font(.system(size: master ? (compact ? 12 : 14) : (compact ? 11 : 13), weight: .semibold))
                            .lineLimit(master || audioGuide ? 2 : 1)
                            .fixedSize(horizontal: false, vertical: true)
                        if !details.isEmpty {
                            Text(verbatim: details)
                                .font(compact ? .system(size: 10) : .caption)
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                        }
                    }
                }
                .padding(.leading, compact ? 8 : 11)
                .padding(.vertical, compact ? 4 : 7)
                .frame(maxWidth: .infinity, minHeight: height, alignment: .leading)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .overlay {
                RemakeFileDragSurface(fileURL: chip.fileURL, help: dragHelp, onPress: toggle) { inside in
                    hovered = inside
                    onHoverHelp?(helpSource, inside ? (title, dragHelp) : nil)
                }
                .accessibilityHidden(true)
            }
            .accessibilityLabel(title)
            .accessibilityHint("Нажмите для прослушки или перетащите файл в DAW.")

            Button(action: toggle) {
                Image(systemName: isPlaying ? "stop.fill" : "play.fill")
                    .font(.system(size: compact ? 9 : 11, weight: .semibold))
                    .frame(width: compact ? 23 : 29, height: compact ? 26 : 32)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.borderless)
            .foregroundStyle(isPlaying ? RemakeStyle.accent : .primary)
            .accessibilityLabel("\(playTitle) · \(title)")
            .remakeHelp(playTitle, isPlaying ? "Остановите текущий чип." : "Запустите прослушку этого чипа.", onHoverHelp)
            .padding(.trailing, compact ? 3 : 6)
        }
        .background(fill, in: .rect(cornerRadius: 8))
        .overlay {
            RoundedRectangle(cornerRadius: 8)
                .strokeBorder(outline)
                .allowsHitTesting(false)
        }
        .onDisappear { onHoverHelp?(helpSource, nil) }
    }

    private var dragHelp: String {
        switch (target, chip.category) {
        case (.logicPro, .masterMIDI):
            "Перетащите MIDI в область дорожек. Для нового проекта с темпом и маркерами откройте MIDI через «Файл» → «Открыть»."
        case (.logicPro, _):
            "Перетащите файл в область дорожек Logic Pro. Нажмите для прослушки."
        case (.flStudio, .masterMIDI):
            "Импортируйте мастер через File → Import → MIDI file, чтобы загрузить все партии и постоянный BPM."
        case (.flStudio, .midi):
            "Перетащите MIDI в Channel Rack или Piano Roll. Нажмите для прослушки."
        case (.flStudio, .audioGuide), (.flStudio, .oneShot):
            "Перетащите WAV в Playlist или на канал сэмплера. Нажмите для прослушки."
        }
    }

    private var fill: Color {
        if isPlaying { return RemakeStyle.accent.opacity(0.18) }
        if hovered { return RemakeStyle.tile.opacity(0.74) }
        return preferred ? RemakeStyle.accent.opacity(master ? 0.12 : 0.07) : RemakeStyle.tile
    }

    private var outline: Color {
        if isPlaying { return RemakeStyle.accent.opacity(0.8) }
        if preferred { return RemakeStyle.accent.opacity(master ? 0.48 : 0.31) }
        return RemakeStyle.border
    }
}

private extension RemakeChip.Category {
    var title: String {
        switch self {
        case .masterMIDI: "Весь проект"
        case .midi: "MIDI-дорожки"
        case .audioGuide: "Аудиогиды"
        case .oneShot: "Ваншоты-ориентиры · Топ-3"
        }
    }

    var symbol: String {
        switch self {
        case .masterMIDI: "square.stack"
        case .midi: "pianokeys"
        case .audioGuide: "waveform"
        case .oneShot: "waveform.path"
        }
    }
}

private extension RemakeChip.Role {
    func title(for target: DAWTargetMode) -> String {
        switch self {
        case .allMIDI: target == .logicPro ? "Весь проект · MIDI с картой темпа" : "Весь проект · MIDI с постоянным BPM"
        case .chords: "Аккорды"
        case .melody: "Мелодия"
        case .bass808: "808 Бас"
        case .kickMIDI: "Kick"
        case .snareMIDI: "Snare"
        case .hihatMIDI: "Hi-Hat"
        case .percMIDI: "Perc"
        case .vocalBar1: "Вокал (Bar 1)"
        case .instrumentalBar1: "Инструментал (Bar 1)"
        case .vocalLogicRaw: "Исходный вокал"
        case .kickShot: "Kick Shot"
        case .snareShot: "Snare Shot"
        case .hihatShot: "Hi-Hat Shot"
        }
    }
}
