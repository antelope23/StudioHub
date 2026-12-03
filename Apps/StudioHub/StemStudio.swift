import AppKit
import Observation
import StudioLibrary
import StudioMLBridge
import StudioQuickHelp
import StudioRemakeUI
import SwiftUI
import UniformTypeIdentifiers

@MainActor @Observable
final class StemStudio {
    enum Phase: Equatable {
        case idle, preparing, running, paused, cancelling, cancelled, finished, failed
    }

    struct SourceInspection {
        enum Outcome {
            case available(WorkerSource)
            case unavailable(String)
        }

        let outcome: Outcome
        let version: BeatFileVersion?

        var source: WorkerSource? {
            if case .available(let source) = outcome { return source }
            return nil
        }
    }

    struct CompletedTrack: Identifiable {
        let input: URL
        let output: WorkerSeparation?
        let outputFolder: StudioFolder?
        let notice: StudioNotice?
        var id: URL { input }

        var hasWAVOutput: Bool {
            guard let output else { return false }
            return !output.stems.isEmpty || !output.drumStems.isEmpty || output.restoredMix != nil
        }

        /// Resolve only published layers at the current mount point. Intermediate WAVs and
        /// summed mixes would play the same material twice in a synchronized audition.
        func auditionFiles(in directory: URL) -> [URL] {
            guard let output else { return [] }
            var stems = output.stems
            if !output.drumStems.isEmpty { stems.removeValue(forKey: "drums") }
            var paths = Array(stems.values) + Array(output.drumStems.values)
            if paths.isEmpty, let restored = output.restoredMix { paths = [restored] }
            let originalDirectory = URL(fileURLWithPath: output.outputDirectory, isDirectory: true).standardizedFileURL
            let files = paths.compactMap { path -> URL? in
                let file = URL(fileURLWithPath: path).standardizedFileURL
                let relative = StudioFolder.relativePath(of: file, in: originalDirectory)
                let resolved = relative.map { directory.appending(path: $0) }
                return resolved?.pathExtension.lowercased() == "wav" ? resolved : nil
            }
            return Set(files).sorted { $0.path < $1.path }
        }
    }

    var options = StemStudioOptions()
    private(set) var queue: [URL] = []
    private(set) var active: URL?
    private(set) var completed: [CompletedTrack] = []
    private(set) var inspections: [URL: SourceInspection] = [:]
    private(set) var phase: Phase = .idle
    private(set) var progress: WorkerProgress?
    private(set) var download: WorkerDownloadProgress?
    private(set) var error: StudioNotice?
    private(set) var inspectingInput: URL?

    @ObservationIgnored private var renderTask: Task<Void, Never>?
    @ObservationIgnored private var job: WorkerJob?
    @ObservationIgnored private var cancelRequested = false
    @ObservationIgnored private var activeOutput: WorkerSeparation?
    @ObservationIgnored private var activeWarnings: [String] = []
    @ObservationIgnored private var inspectionBridge: StudioMLBridge?
    @ObservationIgnored private var inspectionTask: Task<Void, Never>?
    @ObservationIgnored private var inspectionJob: WorkerJob?

    var isBusy: Bool { [.preparing, .running, .paused, .cancelling].contains(phase) }
    var currentInput: URL? { active ?? queue.first }
    var currentInspection: SourceInspection? { currentInput.flatMap { inspections[$0] } }
    var canRender: Bool { !isBusy && currentInspection != nil }

    @discardableResult func add(_ urls: [URL]) -> Bool {
        guard !isBusy else { return false }
        let audio = urls.map(\.standardizedFileURL).filter { url in
            url.isFileURL && (try? url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true &&
                UTType(filenameExtension: url.pathExtension)?.conforms(to: .audio) == true
        }
        for url in audio where !queue.contains(url) { queue.append(url) }
        error = audio.count == urls.count ? nil : StudioNotice(text: "Часть файлов не добавлена. Выберите доступные аудиофайлы.", isError: true)
        inspectPendingSources()
        return !audio.isEmpty
    }

    func remove(_ url: URL) {
        guard url != active else { return }
        queue.removeAll { $0 == url }
        inspections[url] = nil
    }

    func reportSelectionError(_ error: any Error) {
        guard (error as? CocoaError)?.code != .userCancelled else { return }
        self.error = StudioNotice(text: "Не удалось открыть выбранные файлы.", isError: true, details: error.localizedDescription)
    }

    func connectInspector(_ bridge: StudioMLBridge?) {
        guard inspectionBridge !== bridge else { return }
        inspectionBridge = bridge
        inspectionJob?.cancel()
        inspections.removeAll()
        inspectPendingSources()
    }

    private func sourceVersion(_ input: URL) -> BeatFileVersion? {
        try? BeatFileVersion(at: input.resolvingSymlinksInPath())
    }

    func refreshSourceInspections() {
        guard !isBusy else { return }
        for input in queue {
            if let inspection = inspections[input], inspection.version != sourceVersion(input) {
                inspections[input] = nil
            }
        }
        inspectPendingSources()
    }

    private func inspectPendingSources() {
        guard !isBusy, inspectionTask == nil, let bridge = inspectionBridge,
              queue.contains(where: { inspections[$0] == nil }) else { return }
        inspectionTask = Task(priority: .utility) {
            while !isBusy, inspectionBridge === bridge, let input = queue.first(where: { inspections[$0] == nil }) {
                inspectingInput = input
                let version = sourceVersion(input)
                let outcome: SourceInspection.Outcome?
                do {
                    let job = try await bridge.start(.inspect(input: input))
                    inspectionJob = job
                    if isBusy || inspectionBridge !== bridge { job.cancel() }
                    var source: WorkerSource?
                    for try await update in job.updates {
                        if case .event(let event) = update, case .result(.inspection(let value)) = event.payload {
                            source = value
                        }
                    }
                    outcome = source.map { .available($0) } ?? .unavailable("Не удалось получить параметры исходника.")
                } catch is CancellationError {
                    outcome = nil
                } catch {
                    outcome = .unavailable(error.localizedDescription)
                }
                inspectionJob = nil
                inspectingInput = nil
                if inspectionBridge === bridge, queue.contains(input), let outcome {
                    inspections[input] = SourceInspection(outcome: outcome, version: version)
                }
            }
            inspectionTask = nil
            inspectPendingSources()
        }
    }

    func render(using bridge: StudioMLBridge, catalog: BeatCatalog, ssdIdentity: String, keepIntermediateStems: Bool) {
        guard canRender, let first = queue.first, let inspection = inspections[first] else { return }
        guard inspection.version == sourceVersion(first) else {
            error = StudioNotice(text: "Исходник изменился. Проверьте обновлённые этапы рендера.", isError: true)
            refreshSourceInspections()
            return
        }
        var options = self.options
        options.keepIntermediateStems = keepIntermediateStems
        completed = []
        error = nil
        cancelRequested = false
        resetProgress()
        phase = .preparing
        inspectionJob?.cancel()
        renderTask = Task(priority: .utility) {
            // Both requests use the bridge's single process slot.
            await inspectionTask?.value
            await catalog.setSeparationActive(true)
            var cancelled = false
            while !cancelRequested, let input = queue.first {
                active = input
                resetProgress()
                phase = .preparing
                do {
                    guard case .online(let root) = await bridge.ssdStatus else { throw StudioMLBridgeError.ssdOffline }
                    let resolvedRoot = root.resolvingSymlinksInPath()
                    let version = sourceVersion(input)
                    let job = try await bridge.start(.separate(input: input, options: options))
                    self.job = job
                    if cancelRequested { job.cancel() }
                    for try await update in job.updates { apply(update, input: input, version: version) }
                    if cancelRequested { throw CancellationError() }
                    guard let output = activeOutput else { throw StudioMLBridgeError.missingResult(stderr: "") }
                    let directory = URL(fileURLWithPath: output.outputDirectory, isDirectory: true).standardizedFileURL
                    let folder = StudioFolder.relativePath(of: directory, in: resolvedRoot)
                        .map { StudioFolder.onSSD(relativePath: $0, identity: ssdIdentity, original: directory) }
                    let warning = activeWarnings.isEmpty ? nil : StudioNotice(
                        text: "Обработка завершена с предупреждениями.", details: activeWarnings.joined(separator: "\n")
                    )
                    completed.append(.init(input: input, output: output, outputFolder: folder, notice: warning))
                } catch is CancellationError {
                    cancelled = true
                    break
                } catch StudioMLBridgeError.ssdOffline {
                    error = StudioNotice(text: StudioMLBridgeError.ssdOffline.userMessage, isError: true,
                                         details: StudioMLBridgeError.ssdOffline.localizedDescription)
                    break
                } catch {
                    completed.append(.init(input: input, output: nil, outputFolder: nil,
                                           notice: StudioNotice(text: (error as? StudioMLBridgeError)?.userMessage ?? "Не удалось обработать файл.",
                                                                isError: true, details: error.localizedDescription)))
                }
                job = nil
                active = nil
                remove(input)
            }
            job = nil
            active = nil
            resetProgress()
            await catalog.setSeparationActive(false)
            if cancelled || cancelRequested {
                phase = .cancelled
            } else {
                phase = completed.contains { $0.output != nil } && error == nil ? .finished : .failed
            }
            renderTask = nil
            inspectPendingSources()
        }
    }

    func cancel() {
        guard isBusy, phase != .cancelling else { return }
        cancelRequested = true
        phase = .cancelling
        job?.cancel()
    }

    func waitForRender() async { await renderTask?.value }
    func waitForInspection() async { await inspectionTask?.value }

    private func resetProgress() {
        progress = nil
        download = nil
        activeOutput = nil
        activeWarnings.removeAll()
    }

    private func apply(_ update: WorkerJobUpdate, input: URL, version: BeatFileVersion?) {
        switch update {
        case .running:
            if phase != .cancelling { phase = .running }
        case .pausedForRecording:
            if phase != .cancelling { phase = .paused }
        case .cancelling:
            phase = .cancelling
        case .event(let event):
            switch event.payload {
            case .source(let source):
                inspections[input] = SourceInspection(outcome: .available(source), version: version)
            case .result(.inspection): break
            case .progress(let progress):
                self.progress = progress
                download = nil
            case .downloadProgress(let download):
                self.download = download.totalBytes == download.downloadedBytes ? nil : download
            case .warning(let warning):
                if warning.code == "source_probe_failed" {
                    inspections[input] = SourceInspection(outcome: .unavailable(warning.message), version: version)
                }
                let detail = "\(warning.code): \(warning.message)"
                if !activeWarnings.contains(detail) { activeWarnings.append(detail) }
            case .result(.separation(let result)): activeOutput = result
            case .v3Progress, .result(.v3): break
            case .error: break // The bridge throws the terminal worker error.
            }
        }
    }
}

enum StemTool: String, StudioWorkspaceTool {
    case separation = "Разделение стемов"
    case remake = "DAW Remake (Перебивка)"

    var title: String { rawValue }
    var systemImage: String { self == .separation ? "waveform.path" : "pianokeys" }

    var tip: QuickHelpTip {
        switch self {
        case .separation: .init("Разделяет треки на стемы и восстанавливает исходное аудио.",
                                "Добавьте файлы и выберите пресет для всей очереди.")
        case .remake: .init("Рабочая область для перебивки трека по референсу.",
                            "Добавьте исходное аудио и выберите луп припева или весь трек.")
        }
    }
}

struct StemStudioView: View {
    let model: StudioHubModel
    @State private var choosingFiles = false
    @State private var dropTargeted = false
    @State private var auditionPlayer = MultiStemAuditionPlayer()
    @State private var auditionSelection: URL?
    @State private var auditionNotice: StudioNotice?
    @Environment(QuickHelp.self) private var quickHelp: QuickHelp?

    private var stem: StemStudio { model.stem }

    var body: some View {
        if model.tab == .stems {
            workspace
        }
    }

    private var workspace: some View {
        @Bindable var model = model
        let showsSeparation = model.stemTool == .separation
        let auditionTracks = stem.completed.filter { $0.hasWAVOutput && model.resolve($0.outputFolder) != nil }
        let selectedTrack = auditionTracks.first { $0.id == auditionSelection } ?? auditionTracks.first
        let files = showsSeparation ? model.resolve(selectedTrack?.outputFolder).flatMap { selectedTrack?.auditionFiles(in: $0) } : nil

        return StudioWorkspace(sidebarLabel: "Разделы Stem & Remake", selection: $model.stemTool) {
            EmptyView()
        } content: {
            switch model.stemTool {
            case .separation: separationForm(tracks: auditionTracks, selected: selectedTrack)
            case .remake: remakeView
            }
        }
        .onChange(of: showsSeparation, initial: true) { _, visible in
            if visible { stem.refreshSourceInspections() }
        }
        .task(id: files) {
            guard !Task.isCancelled else { return }
            loadAudition(files)
        }
        .onChange(of: stem.completed.isEmpty) { _, isEmpty in
            if isEmpty { auditionSelection = nil }
        }
        .onDisappear { auditionPlayer.unload() }
    }

    private var remakeView: some View {
        let canTransfer = !model.vocalMixLab.isBusy
        let toSuno: ((URL) -> Void)? = canTransfer ? { model.openRemakeVocal($0, in: .suno) } : nil
        let toVoice: ((URL) -> Void)? = canTransfer ? { model.openRemakeVocal($0, in: .voice) } : nil
        let toMatcher: ((URL) -> Void)? = canTransfer ? { model.openRemakeOriginalInMatcher($0) } : nil
        return DAWRemakeView(
            viewModel: model.remake,
            buildUnavailable: remakeUnavailable,
            onVocalToSunoRescue: toSuno,
            onVocalToVoiceAndChoirLab: toVoice,
            onOriginalToMixMatcher: toMatcher,
            onHoverHelp: { source, tip in
                DispatchQueue.main.async { [quickHelp] in
                    if let tip { quickHelp?.enter(source, tip: .init(tip.title, tip.advice)) }
                    else { quickHelp?.leave(source) }
                }
            }
        )
    }

    private var remakeUnavailable: String? {
        if model.ssdRoot == nil { return "Подключите SSD StudioHub, чтобы собрать набор." }
        if model.renderInProgress || model.isCleaningSSDCache {
            return "Сборку можно запустить после завершения текущей задачи на SSD."
        }
        return nil
    }

    private func separationForm(tracks: [StemStudio.CompletedTrack], selected: StemStudio.CompletedTrack?) -> some View {
        @Bindable var stem = stem
        let preset = stem.options.preset
        return StudioWorkspaceForm {
            Section("Очередь") {
                dropzone
                ForEach(stem.queue, id: \.self) { url in
                    HStack(spacing: 10) {
                        Image(systemName: url == stem.active ? "waveform" : "music.note")
                            .foregroundStyle(url == stem.active ? Color.accentColor : Color.secondary)
                            .accessibilityHidden(true)
                        Text(url.lastPathComponent).lineLimit(1).truncationMode(.middle)
                            .quickHelp("Файл ждёт обработки выбранным пресетом.",
                                       "Проверьте формат и битрейт перед запуском очереди.", detail: url.path(percentEncoded: false))
                        Spacer()
                        sourceBadge(for: url)
                        if url != stem.active {
                            Button { stem.remove(url) } label: {
                                Image(systemName: "xmark.circle.fill").foregroundStyle(.secondary)
                            }
                            .buttonStyle(.borderless)
                            .accessibilityLabel("Убрать из очереди \(url.lastPathComponent)")
                            .quickHelp("Убирает файл из очереди рендера.", "Добавьте его снова, если понадобится другой пресет.")
                        }
                    }
                }
            }
            Section("Схема обработки") {
                HStack(spacing: 8) {
                    QuickHelpPicker("Пресет", selection: $stem.options.preset, choices: StemStudioPreset.allCases.map {
                        QuickHelpChoice($0.displayTitle, $0, tip: $0.quickHelpTip)
                    })
                    StemOptionHelp(label: preset.displayTitle, tip: preset.quickHelpTip)
                }
                Text(stem.options.effectiveOptions.pipelineSummary)
                    .font(.callout).foregroundStyle(.secondary).lineLimit(1)
                    .quickHelp("Показывает цепочку выбранного пресета.", "Перед рендером сверьте этапы и ожидаемые файлы.")
                if preset != .fastPreview {
                    LabeledContent("Качество") {
                        QuickHelpSegments("Качество", selection: Binding(
                            get: { stem.options.quality.mode },
                            set: { stem.options.quality = $0 == .balanced ? .balanced : .ultra() }
                        ), choices: [
                            .init("Balanced", .balanced, tip: .init("Быстрее разделяет трек и меньше нагружает память.",
                                                                   "Выберите для большинства задач и первого рендера.")),
                            .init("Ultra", .ultra, tip: .init("Даёт моделям больше времени на детали разделения.",
                                                             "Сравните на финальном релизном стеме, если Balanced потерял детали."))
                        ])
                        StemOptionHelp(label: "Качество", tip: .init("Управляет временем и точностью разделения.",
                                                                    "Начните с Balanced. Сравните Ultra на финальном стеме."),
                                       explanation: Self.qualityHelp)
                    }
                }
                switch preset {
                case .cleanAcapella:
                    Toggle("Экспортировать instrumental.wav", isOn: $stem.options.includeInstrumental)
                        .quickHelp("Добавляет минус к акапелле.", "Сохраните оба WAV с общей точки старта для повторного сведения.")
                case .proBeat:
                    Toggle("Экспортировать MIDI ударных", isOn: Binding(
                        get: { stem.options.drumOutput != .none },
                        set: { stem.options.drumOutput = $0 ? .midi() : .none }
                    ))
                    .quickHelp("Добавляет MIDI-партию ударных к стемам.", "В Logic назначьте свой набор и сверьте атаки с WAV.")
                case .drumToMIDIOnly:
                    Toggle("Исходник содержит только ударные", isOn: $stem.options.sourceIsDrums)
                        .quickHelp("Пропускает выделение ударных из микса.", "Включите, если загружен отдельный стем ударных.")
                default: EmptyView()
                }
            }
            .disabled(stem.isBusy)

            Section("Восстановление и очистка") {
                LabeledContent("Apollo") {
                    QuickHelpSegments("Apollo", selection: $stem.options.restoration.apollo, choices: [
                        .init("Выкл.", .off, tip: .init("Пропускает восстановление сжатого аудио.", "Отключите для чистого источника.")),
                        .init("Авто", .auto, tip: .init("Включает Apollo для сжатых файлов до 192 кбит/с.",
                                                       "Начните с «Авто» для MP3 из чата.")),
                        .init("Вкл.", .on, tip: .init("Обрабатывает сжатое аудио независимо от битрейта.",
                                                     "Попробуйте на MP3 с артефактами, которые пропустил режим «Авто»."))
                    ])
                    StemOptionHelp(label: "Apollo", tip: .init("Восстанавливает детали сжатого аудио.",
                                                               "Начните с «Авто» для MP3 с низким битрейтом."),
                                   explanation: Self.apolloHelp)
                }
                if stem.currentInspection?.source?.lossless == true {
                    Text("Для аудио без потерь Apollo пропускается").font(.caption).foregroundStyle(.secondary)
                }
                Toggle("Delimit", isOn: $stem.options.restoration.delimit)
                    .quickHelp("Возвращает атаки пережатого микса.",
                               "Включите, если после лимитера бочка и снейр стали плоскими. Работает и с WAV или FLAC.")
                let allowsInvertClean = preset.supportsInvertClean(includeInstrumental: stem.options.includeInstrumental)
                optionToggle("Invert-clean", isOn: $stem.options.restoration.invertClean,
                             unavailable: allowsInvertClean ? nil : invertCleanReason,
                             tip: .init("Очищает оценку вокала перед вычитанием из микса.",
                                        "Включите при щелчках или остатках инструментала в выделенном вокале."))
            }
            .disabled(stem.isBusy)

            Section("Post-FX и фаза") {
                optionToggle("Phase Fix", isOn: $stem.options.phaseFix,
                             unavailable: preset.supportsPhaseFix ? nil : "Нужен совместимый фазовый референс.",
                             tip: .init("Берёт уровень частот у одной модели, фазу у другой.",
                                        "Сравните при фазовых артефактах. Послушайте, стали ли атаки и низ чище."))
                optionToggle("DeReverb", isOn: $stem.options.postFX.dereverb,
                             unavailable: preset.supportsVocalPostFX ? nil : "Нужен вокальный стем.",
                             tip: .init("Убирает часть записанного пространства вокруг вокала.",
                                        "Включите для сухого лида. Проверьте окончания слов и дыхание."))
                optionToggle("DeNoise / DeBleed", isOn: $stem.options.postFX.denoise,
                             unavailable: preset.supportsDenoise ? nil : "Нужен выходной аудиостем.",
                             tip: .init("Убирает шум и протечки соседних дорожек.", preset.supportsVocalPostFX
                                 ? "Включите, если в вокальном стеме слышен шум или просачивается бит."
                                 : "Включите на инструментале, если после разделения остались шум или вокальные призвуки."))
                optionToggle("Караоке · лид и бэки", isOn: $stem.options.postFX.karaoke,
                             unavailable: preset.supportsVocalPostFX ? nil : "Нужен вокальный стем.",
                             tip: .init("Разделяет лид и бэки на отдельные WAV.",
                                        "Включите, чтобы сводить лид, бэки и адлибы на разных дорожках."))
            }
            .disabled(stem.isBusy)

            Section("Рендер") { renderSection }
            if !stem.completed.isEmpty {
                resultsSection
            }
            if stem.completed.contains(where: \.hasWAVOutput) {
                auditionSection(tracks: tracks, selected: selected)
            }
        }
        .fileImporter(isPresented: $choosingFiles, allowedContentTypes: [.audio], allowsMultipleSelection: true) { result in
            switch result {
            case .success(let urls): stem.add(urls)
            case .failure(let error): stem.reportSelectionError(error)
            }
        }
    }

    private static let qualityHelp = """
        Начните с Balanced. Он использует FP16 на совместимых моделях и четыре перекрытия.
        Сравните детали в Ultra для финального рендера. FP32 и восемь перекрытий требуют больше времени и памяти.
        """
    private static let apolloHelp = """
        «Авто» обрабатывает аудио со сжатием до 192 кбит/с, например MP3 из чата.
        «Вкл.» обрабатывает все распознанные файлы со сжатием с потерями.
        «Выкл.» отключает Apollo. WAV и FLAC без потерь всегда пропускаются.
        """

    private var invertCleanReason: String {
        stem.options.preset == .cleanAcapella ? "Включите экспорт инструментала для Invert-clean."
            : "Нужен пресет с фазовым вычитанием."
    }

    private func optionToggle(_ title: String, isOn: Binding<Bool>, unavailable: String?, tip: QuickHelpTip) -> some View {
        Toggle(isOn: unavailable == nil ? isOn : .constant(false)) {
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                if let unavailable {
                    Text(unavailable).font(.caption).foregroundStyle(.secondary)
                }
            }
        }
        .disabled(unavailable != nil)
        .quickHelp(tip, detail: unavailable)
    }

    @ViewBuilder private func sourceBadge(for url: URL) -> some View {
        switch stem.inspections[url]?.outcome {
        case .available(let source):
            AudioFormatBadge(text: source.badge, highlighted: source.codec == "mp3" && source.restorationAvailable)
                .quickHelp("Показывает формат, частоту или битрейт источника.",
                           "Для MP3 до 192 кбит/с начните с режима «Авто» в Apollo.")
        case .unavailable(let reason):
            StudioIssueView("Формат неизвестен", details: reason)
                .quickHelp("Не удалось прочитать параметры файла.", "Можно запустить рендер без данных о формате.")
        case nil:
            let isChecking = url == stem.inspectingInput || url == stem.active
            Text(isChecking ? "Проверка формата…" : "Ожидает проверки")
                .font(.caption).foregroundStyle(.secondary)
        }
    }

    private var resultsSection: some View {
        Section("Результаты") {
            ForEach(stem.completed) { completed in
                HStack(spacing: 10) {
                    Image(systemName: completed.output == nil ? "exclamationmark.circle" : "checkmark.circle")
                        .foregroundStyle(completed.output == nil ? Color.orange : Color.green)
                        .accessibilityHidden(true)
                    VStack(alignment: .leading, spacing: 3) {
                        Text(completed.input.lastPathComponent).lineLimit(1).truncationMode(.middle)
                        if let notice = completed.notice {
                            NoticeLabel(notice: notice)
                        }
                    }
                    Spacer()
                    if completed.output != nil {
                        let directory = model.resolve(completed.outputFolder)
                        Button("Показать в Finder", systemImage: "folder") {
                            guard let directory else { return }
                            NSWorkspace.shared.activateFileViewerSelecting([directory])
                        }
                        .disabled(directory == nil)
                        .accessibilityLabel("Показать результат для \(completed.input.lastPathComponent) в Finder")
                        .quickHelp("Открывает готовый результат на SSD.", "Перетащите стемы в Logic с одной общей точки старта.")
                    }
                }
            }
        }
    }

    private func auditionSection(tracks: [StemStudio.CompletedTrack], selected: StemStudio.CompletedTrack?) -> some View {
        Section("Прослушивание") {
            if tracks.count > 1, let selected {
                Picker("Трек", selection: Binding(
                    get: { selected.id },
                    set: { auditionSelection = $0 }
                )) {
                    ForEach(tracks) { track in
                        Text(track.input.lastPathComponent).tag(track.id)
                    }
                }
                .quickHelp("Переключает результат для прослушивания.",
                           "Проверьте каждый рендер отдельно перед переносом в Logic.")
            } else if let selected {
                Text(selected.input.lastPathComponent).lineLimit(1).truncationMode(.middle)
            }

            if selected == nil && stem.completed.contains(where: \.hasWAVOutput) {
                Text("Для прослушивания подключите SSD, на котором сохранены результаты.")
                    .foregroundStyle(.secondary)
            } else if let auditionNotice {
                NoticeLabel(notice: auditionNotice)
            } else {
                MultiStemAuditionView(player: auditionPlayer)
            }
        }
    }

    private func loadAudition(_ files: [URL]?) {
        auditionNotice = nil
        guard let files else {
            auditionPlayer.unload()
            return
        }
        do {
            try auditionPlayer.load(files: files)
        } catch {
            auditionPlayer.unload()
            auditionNotice = StudioNotice(text: "Не удалось открыть WAV для прослушивания.", isError: true, details: error.localizedDescription)
        }
    }

    private var dropzone: some View {
        HStack(spacing: 12) {
            Image(systemName: "waveform.badge.plus").font(.title2).foregroundStyle(.secondary)
            Text("Перетащите аудиофайлы").font(.headline)
            Spacer()
            Button("Добавить файлы…") { choosingFiles = true }
        }
        .padding(14)
        .background(dropTargeted ? Color.accentColor.opacity(0.13) : Color.primary.opacity(0.035),
                    in: RoundedRectangle(cornerRadius: 8))
        .contentShape(Rectangle())
        .dropDestination(for: URL.self) { urls, _ in
            stem.add(urls)
        } isTargeted: { dropTargeted = $0 && !stem.isBusy }
        .disabled(stem.isBusy)
        .quickHelp("Добавляет аудиофайлы в общую очередь.",
                   "Перетащите WAV, FLAC или MP3. Выбранный пресет применится ко всей очереди.")
    }

    private var renderSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            if !stem.isBusy {
                let summary = renderSummary
                Text(summary)
                    .font(.callout).foregroundStyle(.secondary).lineLimit(1)
                    .minimumScaleFactor(0.9)
                    .quickHelp("Показывает, какие этапы пройдёт текущий файл.",
                               "Проверьте, нужны ли Apollo и Delimit именно этому исходнику.", detail: summary)
            }
            HStack(spacing: 9) {
                Label(model.ssdTitle, systemImage: model.ssdRoot == nil ? "externaldrive.badge.xmark" : "externaldrive")
                if model.recordingActive {
                    Label("Запись в DAW", systemImage: "pause.circle.fill").foregroundStyle(.orange)
                }
                Spacer()
                if stem.isBusy {
                    Button("Отменить", role: .cancel, action: stem.cancel).disabled(stem.phase == .cancelling)
                        .quickHelp("Отменяет текущий рендер и оставляет ожидающие файлы в очереди.",
                                   "Дождитесь остановки воркера перед сменой пресета.")
                } else {
                    Button(stem.queue.count > 1 ? "Запустить очередь" : "Рендер", systemImage: "play.fill", action: model.renderStems)
                        .buttonStyle(.borderedProminent)
                        .disabled(model.ssdRoot == nil || !stem.canRender || model.renderInProgress || model.isCleaningSSDCache)
                        .quickHelp("Запускает последовательный рендер очереди на SSD.",
                                   "Проверьте пресет и сводку. Во время записи в DAW рендер подождёт.")
                }
            }
            if stem.isBusy {
                if let download = stem.download, download.totalBytes == nil, stem.phase == .running {
                    ProgressView { phaseLabel }
                } else {
                    ProgressView(value: progressFraction) { phaseLabel }
                }
            } else if stem.phase != .idle {
                phaseLabel.foregroundStyle(.secondary)
            }
            if let error = stem.error {
                NoticeLabel(notice: error)
            }
        }
    }

    private var renderSummary: String {
        guard stem.currentInput != nil else { return "Добавьте аудиофайл, чтобы увидеть этапы рендера." }
        guard let inspection = stem.currentInspection else {
            if model.ssdRoot == nil { return "Подключите SSD StudioHub для проверки формата." }
            return stem.currentInput == stem.inspectingInput ? "Проверяем формат…" : "Файл ожидает проверки формата."
        }
        let options = stem.options.effectiveOptions
        let disposition = options.restoration.apollo.disposition(for: inspection.source)
        var steps: [String] = []
        if disposition == .run { steps.append("Apollo") }
        if options.restoration.delimit { steps.append("Delimit") }
        if options.preset == .restoreOnly {
            steps.append(steps.isEmpty ? "Декодирование → restored.wav" : "restored.wav")
        } else {
            var settings: [String] = []
            if options.preset != .fastPreview {
                settings.append(options.quality.mode == .balanced ? "Balanced" : "Ultra")
            }
            if options.phaseFix { settings.append("Phase Fix") }
            if options.restoration.invertClean { settings.append("Invert-clean") }
            var pipeline = options.preset.displayTitle
            if !settings.isEmpty {
                pipeline += " (\(settings.joined(separator: ", ")))"
            }
            if options.sourceIsDrums { pipeline += " · DrumSep → drums.mid" }
            if options.includeInstrumental { pipeline += " + instrumental.wav" }
            if options.preset == .proBeat, case .midi = options.drumOutput { pipeline += " + MIDI" }
            steps.append(pipeline)
            if options.postFX.dereverb { steps.append("DeReverb") }
            if options.postFX.denoise { steps.append("DeNoise") }
            if options.postFX.karaoke { steps.append("Karaoke") }
        }

        let skip: String? = switch disposition {
        case .off, .run: nil
        case .lossless: "Apollo пропущен · аудио без потерь"
        case .unknownSource: "Apollo пропущен · тип сжатия неизвестен"
        case .unknownBitrate: "Apollo пропущен · битрейт неизвестен"
        case .aboveAutoLimit: "Apollo пропущен · более 192 кбит/с"
        }
        let prefix = stem.queue.count > 1 ? "Следующий файл · " : ""
        let plan = steps.joined(separator: " → ")
        return prefix + [skip, plan].compactMap { $0 }.joined(separator: " · ")
    }

    private var progressFraction: Double {
        if let download = stem.download, let total = download.totalBytes, total > 0 {
            return min(1, Double(download.downloadedBytes) / Double(total))
        }
        return stem.progress.map { min(1, max(0, $0.fraction)) } ?? 0
    }

    private var phaseLabel: some View {
        let track = stem.active != nil && stem.completed.count + stem.queue.count > 1
            ? "Трек \(stem.completed.count + 1)/\(stem.completed.count + stem.queue.count) · " : ""
        return Text(track + phaseTitle).monospacedDigit().lineLimit(1).truncationMode(.tail)
            .help(track + phaseTitle)
    }

    private var phaseTitle: String {
        switch stem.phase {
        case .idle: return "Готово к рендеру"
        case .preparing: return "Подготовка рендера…"
        case .paused: return "Пауза на время записи в DAW"
        case .cancelling: return "Отмена рендера…"
        case .cancelled: return "Рендер отменён"
        case .finished:
            let failed = stem.completed.count { $0.output == nil }
            return failed == 0 ? "Рендер завершён" : "Готово: \(stem.completed.count - failed) · Ошибок: \(failed)"
        case .failed: return "Ошибка рендера"
        case .running: break
        }
        if let download = stem.download {
            let amount = megabytes(Double(download.downloadedBytes))
            let total = download.totalBytes.map { " / \(megabytes(Double($0)))" } ?? ""
            let speed = download.speedBPS > 0 ? " · \(megabytes(download.speedBPS))/с" : ""
            return "Загрузка \(download.modelName ?? download.modelID) · \(amount)\(total)\(speed)\(etaLabel(download.etaSeconds))"
        }
        guard let progress = stem.progress else { return "Запуск обработки…" }
        let title = progress.effect?.title ?? progress.stage.title
        guard let model = progress.modelName ?? progress.model else { return title }
        let position = progress.totalModels.map { "Модель \((progress.completedModels ?? 0) + 1)/\($0)" } ?? model
        guard let complete = progress.completedChunks, let total = progress.totalChunks, total > 0 else {
            return progress.effect == nil ? "Загрузка \(model)…" : "\(title) · Загрузка \(model)…"
        }
        let percent = (Double(complete) / Double(total)).formatted(.percent.precision(.fractionLength(0)))
        return "\(title) · \(position) · \(percent)\(etaLabel(progress.etaSeconds))"
    }

    private func megabytes(_ bytes: Double) -> String {
        "\((bytes / 1_000_000).formatted(.number.precision(.fractionLength(0...1)))) МБ"
    }

    private func etaLabel(_ seconds: Double?) -> String {
        guard let seconds, seconds.isFinite, seconds > 0 else { return "" }
        return " · ~\(StudioReadout.clock(seconds.rounded(.up)))"
    }
}

private extension StemStudioOptions {
    var pipelineSummary: String {
        switch preset {
        case .fastPreview:
            return "BS-RoFormer-SW FP16 · перекрытие 2× · \(postFX.karaoke ? 7 : 6) стемов WAV"
        case .cleanInstrumental:
            return phaseFix ? "Две модели · Phase Fix · instrumental.wav"
                : "Becruily Deux · фазовое вычитание · instrumental.wav"
        case .studioInstrumental:
            return phaseFix ? "Две модели · Phase Fix · instrumental.wav"
                : "Три модели · avg_wave · instrumental.wav"
        case .cleanAcapella:
            let method = phaseFix ? "STFT Phase Swapper" : "avg_wave"
            let vocals = postFX.karaoke ? "лид и бэки" : "vocals.wav"
            let instrumental = includeInstrumental ? " + instrumental.wav" : ""
            return "Две модели вокала · \(method) · \(vocals)\(instrumental)"
        case .fullBeat:
            let vocals = postFX.karaoke ? "лид, бэки" : "вокал"
            return "BS-RoFormer-SW · бас, ударные, гитара, фортепиано, \(vocals), прочее"
        case .proBeat:
            let vocals = phaseFix ? "Вокал с Phase Fix" : "Ансамбль моделей вокала"
            let midi = drumOutput != .none ? " + MIDI" : ""
            return "\(vocals) → ансамбль моделей ударных → DrumSep · \(postFX.karaoke ? 11 : 10) стемов WAV\(midi)"
        case .drumToMIDIOnly:
            return "\(sourceIsDrums ? "DrumSep" : "Выделение ударных → DrumSep") → drums.mid"
        case .restoreOnly:
            return "Восстановление исходника · restored.wav"
        }
    }
}

private extension StemStudioPreset {
    var displayTitle: String {
        switch self {
        case .fastPreview: "Быстрое прослушивание"
        case .cleanInstrumental: "Чистый инструментал"
        case .studioInstrumental: "Студийный инструментал"
        case .cleanAcapella: "Чистая акапелла"
        case .fullBeat: "Бит · 6 стемов"
        case .proBeat: "Бит и ударные · 10 стемов"
        case .drumToMIDIOnly: "Только MIDI ударных"
        case .restoreOnly: title
        }
    }

    var quickHelpTip: QuickHelpTip {
        switch self {
        case .fastPreview:
            .init("Быстро выделяет шесть стемов для прослушивания.", "Выберите для оценки материала перед финальным рендером.")
        case .cleanInstrumental:
            .init("Убирает вокал и выдаёт один инструментал.", "Начните с этого пресета, если нужен быстрый минус.")
        case .studioInstrumental:
            .init("Объединяет три оценки, чтобы получить более полный минус.",
                  "Сравните для финального экспорта, если одной модели не хватает деталей.")
        case .cleanAcapella:
            .init("Выделяет вокал из полного микса.", "Включите экспорт инструментала, если нужен и минус.")
        case .fullBeat:
            .init("Делит микс на шесть музыкальных дорожек.", "Используйте для перестройки аранжировки или сведения.")
        case .proBeat:
            .init("Разделяет музыку и пять частей ударной установки.",
                  "Сведите ударные по отдельности. Добавьте MIDI для замены сэмплов.")
        case .drumToMIDIOnly:
            .init("Переводит удары в ноты MIDI.",
                  "Для готового стема включите «Исходник содержит только ударные» и проверьте сетку в Logic.")
        case .restoreOnly:
            .init("Обрабатывает цельный микс и сохраняет restored.wav.",
                  "Включите Apollo для сжатого источника или Delimit, если потерялись атаки.")
        }
    }
}

private struct StemOptionHelp: View {
    let label: String
    let tip: QuickHelpTip
    var explanation: String?
    @State private var isPresented = false

    var body: some View {
        Button { isPresented.toggle() } label: {
            Image(systemName: "info.circle").foregroundStyle(.secondary)
        }
        .buttonStyle(.borderless)
        .accessibilityLabel("Справка · \(label)")
        .quickHelp(tip)
        .popover(isPresented: $isPresented, arrowEdge: .trailing) {
            Text(explanation ?? "\(tip.summary)\n\n\(tip.advice)")
                .font(.callout)
                .frame(width: 260, alignment: .leading)
                .fixedSize(horizontal: false, vertical: true)
                .padding(14)
        }
    }
}

private extension WorkerSource {
    var badge: String {
        let format: String
        switch (codec, formatName) {
        case ("mp3", _): format = "MP3"
        case ("flac", _): format = "FLAC"
        case (_, "wav"): format = "WAV"
        case (_, "aiff"): format = "AIFF"
        case (_, "caf"): format = "CAF"
        default: format = codec.uppercased()
        }
        if lossless {
            if ["WAV", "AIFF", "CAF"].contains(format), let sampleRateHz {
                let rate = (Double(sampleRateHz) / 1_000).formatted(.number.precision(.fractionLength(0...3)))
                return "\(format) · \(rate)k"
            }
        } else if let bitrateBPS {
            let rate = Int((Double(bitrateBPS) / 1_000).rounded())
            return "\(format) · \(rate)k"
        }
        return format
    }
}

private extension WorkerEffect {
    var title: String {
        switch self {
        case .phaseFix: "Phase Fix"
        case .invertClean: "Invert-clean"
        case .apollo: "Apollo"
        case .delimit: "Delimit"
        case .dereverb: "DeReverb"
        case .denoise: "DeNoise / DeBleed"
        case .karaoke: "Караоке · лид и бэки"
        }
    }
}

private extension WorkerStage {
    var title: String {
        switch self {
        case .decode: "Декодирование исходника"
        case .restoration: "Восстановление микса"
        case .vocals: "Выделение вокала"
        case .instrumental: "Выделение инструментала"
        case .drums: "Выделение ударных"
        case .remaining: "Выделение инструментов"
        case .fullMix: "Разделение микса"
        case .drumsep: "Разделение установки"
        case .drumToMIDI: "Экспортировать MIDI ударных"
        }
    }
}
