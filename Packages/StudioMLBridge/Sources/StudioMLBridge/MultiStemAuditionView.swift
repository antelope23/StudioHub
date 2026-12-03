import StudioQuickHelp
import SwiftUI

/// Audition controls for a player loaded with `load(directory:)`.
/// Use the worker result's `outputDirectory` as the directory URL.
@MainActor
public struct MultiStemAuditionView: View {
    private let player: MultiStemAuditionPlayer
    private let titles: [URL: String]
    private let willPlay: () -> Void
    @State private var scrubPosition: TimeInterval?
    @State private var playbackError: String?

    public init(player: MultiStemAuditionPlayer, titles: [URL: String] = [:], willPlay: @escaping () -> Void = {}) {
        self.player = player
        self.titles = titles
        self.willPlay = willPlay
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            if player.stems.isEmpty {
                Text("В результате нет WAV для прослушивания.")
                    .foregroundStyle(.secondary)
            } else {
                transport
                Divider()
                ForEach(player.stems) { stem in
                    stemControls(stem)
                }
                if let playbackError {
                    StudioIssueView("Не удалось воспроизвести стемы.", details: playbackError)
                }
            }
        }
        .onChange(of: player.stems.map(\.id)) {
            scrubPosition = nil
            playbackError = nil
        }
        .onDisappear { player.pause() }
    }

    private var transport: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Button {
                    perform {
                        if player.isPlaying {
                            player.pause()
                        } else {
                            willPlay()
                            try player.play()
                        }
                    }
                } label: {
                    Label(player.isPlaying ? "Пауза" : "Слушать", systemImage: player.isPlaying ? "pause.fill" : "play.fill")
                        .labelStyle(.iconOnly)
                }
                .quickHelp("Запускает или останавливает все стемы на общей шкале.",
                           "Слушайте партии вместе, чтобы проверить синхронность.")
                Text(clock(scrubPosition ?? player.position))
                    .monospacedDigit()
                Slider(value: seek, in: 0...max(player.duration, .ulpOfOne), onEditingChanged: editingSeek)
                    .accessibilityLabel("Позиция воспроизведения")
                    .accessibilityValue(clock(scrubPosition ?? player.position))
                    .quickHelp("Перематывает все партии на одну позицию.",
                               "Найдите переход или атаку и послушайте, как сошлись слои.")
                Text(clock(player.duration))
                    .monospacedDigit()
            }
            HStack {
                Image(systemName: "speaker.wave.2")
                    .accessibilityHidden(true)
                Slider(value: Binding(get: { player.volume }, set: { player.setVolume($0) }), in: 0...1)
                    .frame(maxWidth: 140)
                    .accessibilityLabel("Общая громкость")
                    .accessibilityValue(percent(player.volume))
                    .quickHelp("Меняет общий уровень предпрослушивания.",
                               "Сравнивайте при одинаковой громкости, прежде чем выбрать лучший рендер.")
            }
            .controlSize(.small)
        }
    }

    private func stemControls(_ stem: MultiStemAuditionPlayer.Stem) -> some View {
        let name = titles[stem.id] ?? stem.name
        return HStack(spacing: 8) {
            Text(name)
                .lineLimit(1)
                .truncationMode(.middle)
                .help(stem.id.path(percentEncoded: false))
                .frame(maxWidth: .infinity, alignment: .leading)
            Toggle("Solo", isOn: Binding(get: { stem.isSoloed }, set: { player.setSolo($0, for: stem.id) }))
                .accessibilityLabel("Соло · \(name)")
                .quickHelp("Оставляет слышимыми выбранные соло-партии.", "Проверьте стем отдельно на шум, остатки бита и артефакты.")
            Toggle("Mute", isOn: Binding(get: { stem.isMuted }, set: { player.setMute($0, for: stem.id) }))
                .accessibilityLabel("Заглушить · \(name)")
                .quickHelp("Выключает стем в предпрослушивании.", "Уберите одну партию и оцените её вклад в общий звук.")
            Slider(value: Binding(get: { stem.gain }, set: { player.setGain($0, for: stem.id) }), in: 0...1) {
                Text("Уровень")
            }
            .frame(maxWidth: 120)
            .accessibilityLabel("Громкость · \(stem.name)")
            .accessibilityValue(percent(stem.gain))
            .quickHelp("Меняет уровень одного стема для прослушивания.", "Подстройте баланс перед сведением в Logic.")
        }
        .toggleStyle(.button)
        .controlSize(.small)
    }

    private var seek: Binding<TimeInterval> {
        Binding(get: { scrubPosition ?? player.position }, set: { time in
            if scrubPosition != nil {
                scrubPosition = time
            } else {
                perform { try player.seek(to: time) }
            }
        })
    }

    private func editingSeek(_ editing: Bool) {
        if editing {
            scrubPosition = player.position
        } else if let time = scrubPosition {
            scrubPosition = nil
            perform { try player.seek(to: time) }
        }
    }

    private func perform(_ action: () throws -> Void) {
        do {
            try action()
            playbackError = nil
        } catch {
            playbackError = error.localizedDescription
        }
    }

    private func clock(_ seconds: TimeInterval) -> String {
        let whole = Int(seconds)
        return String(format: "%d:%02d", whole / 60, whole % 60)
    }

    private func percent(_ level: Float) -> String {
        level.formatted(.percent.precision(.fractionLength(0)))
    }
}
