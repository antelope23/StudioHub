import AppKit
import StudioQuickHelp
import SwiftUI
import UniformTypeIdentifiers

public typealias RemakeHoverHelp = @MainActor (UUID, (title: String, advice: String)?) -> Void

@MainActor
public struct DAWRemakeView: View {
    @ObservedObject private var viewModel: RemakeViewModel
    @StateObject private var player: RemakeChipAuditionPlayer
    @State private var palette = RemakeFloatingPaletteController()
    @State private var showsFileImporter = false
    @State private var isDropTargeted = false
    @State private var chordsCopied = false

    private let onVocalToSunoRescue: ((URL) -> Void)?
    private let onVocalToVoiceAndChoirLab: ((URL) -> Void)?
    private let onOriginalToMixMatcher: ((URL) -> Void)?
    private let onHoverHelp: RemakeHoverHelp?
    private let buildUnavailable: String?

    /// Quick Help receives a control ID and its tip. A nil tip ends that control's hover.
    public init(
        viewModel: RemakeViewModel,
        auditionPlayer: RemakeChipAuditionPlayer? = nil,
        buildUnavailable: String? = nil,
        onVocalToSunoRescue: ((URL) -> Void)? = nil,
        onVocalToVoiceAndChoirLab: ((URL) -> Void)? = nil,
        onOriginalToMixMatcher: ((URL) -> Void)? = nil,
        onHoverHelp: RemakeHoverHelp? = nil
    ) {
        self.viewModel = viewModel
        _player = StateObject(wrappedValue: auditionPlayer ?? RemakeChipAuditionPlayer())
        self.buildUnavailable = buildUnavailable
        self.onVocalToSunoRescue = onVocalToSunoRescue
        self.onVocalToVoiceAndChoirLab = onVocalToVoiceAndChoirLab
        self.onOriginalToMixMatcher = onOriginalToMixMatcher
        self.onHoverHelp = onHoverHelp
    }

    public var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                launchSection
                if let manifest = viewModel.manifest {
                    projectCard(manifest)
                    if let message = player.errorMessage { errorLabel(message, details: player.errorDetails) }
                    RemakeChipGrid(groups: manifest.chipGroups(for: viewModel.dawTarget), target: viewModel.dawTarget,
                                   player: player, compact: false, onHoverHelp: onHoverHelp)
                    bridgeSection(manifest)
                }
            }
            .padding(22)
            .frame(maxWidth: 960, alignment: .leading)
            .frame(maxWidth: .infinity)
        }
        .background(RemakeStyle.canvas)
        .environment(\.colorScheme, .dark)
        .fileImporter(isPresented: $showsFileImporter, allowedContentTypes: [.audio]) { result in
            switch result {
            case .success(let url): viewModel.selectSource(url)
            case .failure(let error):
                if (error as? CocoaError)?.code != .userCancelled {
                    viewModel.reportInputError("Не удалось выбрать аудио.", details: error.localizedDescription)
                }
            }
        }
        .onChange(of: viewModel.manifest) {
            chordsCopied = false
            player.stop()
            if viewModel.manifest == nil { palette.close() }
        }
        .onChange(of: viewModel.dawTarget) { _, target in
            if let active = player.activeChipID, let manifest = viewModel.manifest,
               !manifest.chipGroups(for: target).contains(where: { $0.chips.contains { $0.id == active } }) {
                player.stop()
            }
        }
        .onDisappear {
            palette.close()
            player.stop()
        }
    }

    private var launchSection: some View {
        VStack(alignment: .leading, spacing: 12) {
            sourceDropZone
            ViewThatFits(in: .horizontal) {
                HStack(alignment: .top, spacing: 16) {
                    scopePicker.frame(minWidth: 380)
                    dawPicker.frame(width: 212)
                }
                VStack(alignment: .leading, spacing: 12) {
                    scopePicker
                    dawPicker
                }
            }
            .disabled(viewModel.isBuilding)

            if viewModel.isBuilding {
                renderProgress
            } else {
                Button {
                    viewModel.startBuild()
                } label: {
                    Label("Собрать Remake Kit", systemImage: "square.stack.3d.up")
                }
                .buttonStyle(.borderedProminent)
                .tint(RemakeStyle.action)
                .controlSize(.large)
                .disabled(!viewModel.canBuild || buildUnavailable != nil)
                .remakeHelp("Собрать Remake Kit", "Подготовьте MIDI, аудиогиды и ваншоты из выбранного аудио.", onHoverHelp)
                if let buildUnavailable {
                    Text(buildUnavailable).font(.callout).foregroundStyle(.secondary)
                }
            }
            if let message = viewModel.errorMessage { errorLabel(message, details: viewModel.errorDetails) }
        }
    }

    private var sourceDropZone: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 14) {
                sourceLabel
                Spacer(minLength: 0)
                filePickerButton
            }
            VStack(alignment: .leading, spacing: 10) {
                sourceLabel
                filePickerButton
            }
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(isDropTargeted ? RemakeStyle.accent.opacity(0.13) : RemakeStyle.surface, in: .rect(cornerRadius: 12))
        .overlay {
            RoundedRectangle(cornerRadius: 12)
                .strokeBorder(isDropTargeted ? RemakeStyle.accent : RemakeStyle.border,
                              style: StrokeStyle(lineWidth: 1, dash: viewModel.sourceURL == nil ? [5, 4] : []))
                .allowsHitTesting(false)
        }
        .contentShape(Rectangle())
        .onDrop(of: [.fileURL], isTargeted: $isDropTargeted) { receiveRemakeAudioDrop($0, in: viewModel) }
        .disabled(viewModel.isBuilding)
        .remakeHelp("Исходное аудио", "Перетащите аудиофайл из Finder или выберите его в диалоге.", onHoverHelp)
    }

    private var sourceLabel: some View {
        HStack(spacing: 10) {
            Image(systemName: "waveform")
                .font(.system(size: 18, weight: .medium))
                .foregroundStyle(RemakeStyle.accent)
                .frame(width: 34)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 3) {
                Text(viewModel.sourceURL?.lastPathComponent ?? "Перетащите аудиофайл")
                    .font(.system(size: 14, weight: .semibold))
                    .lineLimit(1)
                    .truncationMode(.middle)
                if let sourceURL = viewModel.sourceURL {
                    Text(verbatim: sourceURL.deletingLastPathComponent().path)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
                if let metadata = viewModel.sourceMetadata, metadata.bpm != nil || metadata.key != nil {
                    let bpm = metadata.bpm.map { "\($0.formatted(.number.precision(.fractionLength(0...2)))) BPM" }
                    let key = metadata.key.map { "Key \($0)" }
                    Text([bpm, key].compactMap { $0 }.joined(separator: " · "))
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.secondary)
                }
            }
        }
    }

    private var filePickerButton: some View {
        Button("Выбрать аудио…") { showsFileImporter = true }
            .buttonStyle(.bordered)
            .fixedSize()
            .remakeHelp("Выбрать аудио", "Откройте диалог выбора локального аудиофайла.", onHoverHelp)
    }

    private var scopePicker: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("Охват").font(.caption.weight(.semibold)).foregroundStyle(.secondary)
            Picker("Охват", selection: $viewModel.scope) {
                Text("Быстрый луп припева").tag(RemakeScope.hookLoop)
                Text("Весь трек").tag(RemakeScope.fullTrack)
            }
            .labelsHidden()
            .pickerStyle(.segmented)
            .remakeHelp("Охват", "Выберите луп припева или перебивку всего трека.", onHoverHelp)

            if viewModel.scope == .hookLoop {
                Picker("Длина лупа", selection: $viewModel.hookBars) {
                    Text("Авто").tag(Optional<RemakeHookBars>.none)
                    Text("8 тактов").tag(Optional(RemakeHookBars.eight))
                    Text("16 тактов").tag(Optional(RemakeHookBars.sixteen))
                }
                .pickerStyle(.menu)
                .controlSize(.small)
                .fixedSize()
                .remakeHelp("Длина лупа", "Задайте 8 или 16 тактов либо доверьте выбор сборщику.", onHoverHelp)
                if viewModel.hookBars == nil, let chorus = viewModel.sourceMetadata?.chorus {
                    let start = Duration.seconds(chorus.startSeconds).formatted(.time(pattern: .minuteSecond))
                    let end = Duration.seconds(chorus.endSeconds).formatted(.time(pattern: .minuteSecond))
                    Text("Припев из Beat Finder · \(start)–\(end)")
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.secondary)
                }
            }
        }
    }

    private var dawPicker: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("Приоритетная DAW").font(.caption.weight(.semibold)).foregroundStyle(.secondary)
            Picker("Приоритетная DAW", selection: $viewModel.dawTarget) {
                Text("Logic Pro 13").tag(DAWTargetMode.logicPro)
                Text("FL Studio").tag(DAWTargetMode.flStudio)
            }
            .labelsHidden()
            .pickerStyle(.segmented)
            .remakeHelp("Приоритетная DAW", "Для Logic Pro первым показывается общий MIDI. Для FL Studio первыми идут отдельные MIDI-дорожки.", onHoverHelp)
        }
    }

    private var renderProgress: some View {
        HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 5) {
                HStack {
                    Text(progressTitle).font(.subheadline.weight(.medium))
                    Spacer(minLength: 8)
                    if let fraction = viewModel.progress?.fractionCompleted {
                        Text(fraction.formatted(.percent.precision(.fractionLength(0)).locale(Locale(identifier: "ru_RU"))))
                            .font(.subheadline.monospacedDigit())
                            .foregroundStyle(.secondary)
                    }
                }
                ProgressView(value: viewModel.progress?.fractionCompleted)
                    .progressViewStyle(RemakeProgressStyle())
                    .accessibilityLabel("Прогресс сборки")
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .remakeHelp("Сборка Remake Kit", "Здесь отображаются прогресс и оценка оставшегося времени.", onHoverHelp)

            Button("Отменить", role: .cancel, action: viewModel.cancelBuild)
                .disabled(viewModel.isCancelling)
                .remakeHelp("Отменить сборку", "Остановите текущую сборку.", onHoverHelp)
        }
    }

    private var progressTitle: String {
        if viewModel.isCancelling { return "Отмена сборки…" }
        if let status = viewModel.progress?.status { return status }
        guard let remaining = viewModel.progress?.estimatedTimeRemaining else {
            return "Сборка… Оценка времени уточняется"
        }
        let seconds = min(remaining.rounded(.up), 359_999)
        let pattern: Duration.TimeFormatStyle.Pattern = seconds >= 3_600 ? .hourMinuteSecond : .minuteSecond
        return "Осталось ≈ \(Duration.seconds(seconds).formatted(.time(pattern: pattern)))"
    }

    private func projectCard(_ manifest: RemakeManifest) -> some View {
        VStack(alignment: .leading, spacing: 9) {
            Text(verbatim: manifest.trackTitle)
                .font(.subheadline.weight(.medium))
                .foregroundStyle(.secondary)
                .textSelection(.enabled)
            Text(verbatim: manifest.summaryText)
                .font(.system(size: 24, weight: .semibold))
                .monospacedDigit()
                .accessibilityAddTraits(.isHeader)
            if manifest.isVariableTempo {
                Text("Переменный темп")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            RemakeChordStrip(manifest: manifest, compact: false, onHoverHelp: onHoverHelp)
                .padding(.vertical, 3)
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 8) { projectActions(manifest) }
                VStack(alignment: .leading, spacing: 6) { projectActions(manifest) }
            }
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RemakeStyle.surface, in: .rect(cornerRadius: 13))
    }

    @ViewBuilder
    private func projectActions(_ manifest: RemakeManifest) -> some View {
        Button {
            let pasteboard = NSPasteboard.general
            pasteboard.clearContents()
            chordsCopied = pasteboard.setString(manifest.chordProgressionText, forType: .string)
        } label: {
            Label(chordsCopied ? "Аккорды скопированы" : "Копировать аккорды", systemImage: chordsCopied ? "checkmark" : "doc.on.doc")
        }
        .disabled(manifest.chordProgressionText.isEmpty)
        .fixedSize()
        .remakeHelp("Копировать аккорды", "Скопируйте прогрессию с разделителями тактов в буфер обмена.", onHoverHelp)

        Button {
            if !NSWorkspace.shared.open(manifest.outputDirectoryURL) {
                viewModel.reportInputError("Не удалось открыть папку Remake Kit.")
            }
        } label: {
            Label("Открыть папку", systemImage: "folder")
        }
        .fixedSize()
        .remakeHelp("Открыть папку", "Покажите файлы готового набора в Finder.", onHoverHelp)

        Button {
            palette.show(viewModel: viewModel, auditionPlayer: player, onHoverHelp: onHoverHelp)
        } label: {
            Label("Плавающая палитра", systemImage: "macwindow.on.rectangle")
        }
        .fixedSize()
        .remakeHelp("Плавающая палитра", "Откройте компактную панель с чипами поверх DAW.", onHoverHelp)
    }

    private func bridgeSection(_ manifest: RemakeManifest) -> some View {
        VStack(alignment: .leading, spacing: 7) {
            Text("Передать в StudioHub")
                .font(.subheadline.weight(.semibold))
                .accessibilityAddTraits(.isHeader)
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 8) { bridgeActions(manifest) }
                VStack(alignment: .leading, spacing: 6) { bridgeActions(manifest) }
            }
        }
    }

    @ViewBuilder
    private func bridgeActions(_ manifest: RemakeManifest) -> some View {
        bridgeButton("Вокал → Suno Rescue", url: manifest.vocalBridgeURL, action: onVocalToSunoRescue,
                     help: "Откройте выровненный вокал с BPM и Key для очистки.")
        bridgeButton("Вокал → Voice & Choir Lab", url: manifest.vocalBridgeURL, action: onVocalToVoiceAndChoirLab,
                     help: "Откройте выровненный вокал с BPM и Key для смены тембра или построения хора.")
        bridgeButton("Оригинал → Mix & Vocal Matcher", url: manifest.sourceURL, action: onOriginalToMixMatcher,
                     help: "Подставьте исходный трек как референс для подбора обработки микса.")
    }

    private func bridgeButton(_ title: String, url: URL?, action: ((URL) -> Void)?, help: String) -> some View {
        Button {
            if let url { action?(url) }
        } label: {
            Label(title, systemImage: "arrow.turn.up.right")
        }
        .disabled(url == nil || action == nil)
        .fixedSize()
        .remakeHelp(title, help, onHoverHelp)
    }

    @ViewBuilder private func errorLabel(_ message: String, details: String?) -> some View {
        if let details {
            StudioIssueView(message, details: details)
        } else {
            Label(message, systemImage: "exclamationmark.circle")
                .font(.subheadline)
                .foregroundStyle(RemakeStyle.error)
        }
    }
}

private struct RemakeProgressStyle: ProgressViewStyle {
    func makeBody(configuration: Configuration) -> some View {
        if let fraction = configuration.fractionCompleted {
            GeometryReader { proxy in
                Capsule()
                    .fill(RemakeStyle.border)
                    .overlay(alignment: .leading) {
                        Capsule().fill(RemakeStyle.accent).frame(width: proxy.size.width * fraction)
                    }
            }
            .frame(height: 5)
        } else {
            ProgressView().progressViewStyle(.linear)
        }
    }
}
