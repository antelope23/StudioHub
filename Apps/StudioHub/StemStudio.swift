import AppKit
import Observation
import StudioLibrary
import StudioMLBridge
import StudioQuickHelp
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
    }

    var options = StemStudioOptions()
    private(set) var queue: [URL] = []
    private(set) var active: URL?
    private(set) var completed: [CompletedTrack] = []
    private(set) var inspections: [URL: SourceInspection] = [:]
    private(set) var phase: Phase = .idle
    private(set) var progress: WorkerProgress?
    private(set) var download: WorkerDownloadProgress?
    private(set) var error: String?

    @ObservationIgnored private var renderTask: Task<Void, Never>?
    @ObservationIgnored private var job: WorkerJob?
    @ObservationIgnored private var cancelRequested = false
    @ObservationIgnored private var activeOutput: WorkerSeparation?
    @ObservationIgnored private var activeWarning: String?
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
        error = audio.count == urls.count ? nil : "Some files couldn’t be added. Choose readable audio files."
        inspectPendingSources()
        return !audio.isEmpty
    }

    func remove(_ url: URL) {
        guard url != active else { return }
        queue.removeAll { $0 == url }
        inspections[url] = nil
    }

    func reportSelectionError(_ error: any Error) { self.error = error.localizedDescription }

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
                    outcome = source.map { .available($0) } ?? .unavailable("The worker returned no source metadata.")
                } catch is CancellationError {
                    outcome = nil
                } catch {
                    outcome = .unavailable(error.localizedDescription)
                }
                inspectionJob = nil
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
            error = "The source file changed. Review the updated render plan."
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
                    guard let output = activeOutput else { throw StudioMLBridgeError.missingResult(stderr: "") }
                    let directory = URL(fileURLWithPath: output.outputDirectory, isDirectory: true).standardizedFileURL
                    let folder = StudioFolder.relativePath(of: directory, in: resolvedRoot)
                        .map { StudioFolder.onSSD(relativePath: $0, identity: ssdIdentity, original: directory) }
                    completed.append(.init(input: input, output: output, outputFolder: folder,
                                           notice: activeWarning.map { StudioNotice(text: $0) }))
                } catch is CancellationError {
                    cancelled = true
                    break
                } catch StudioMLBridgeError.ssdOffline {
                    error = StudioMLBridgeError.ssdOffline.localizedDescription
                    break
                } catch {
                    completed.append(.init(input: input, output: nil, outputFolder: nil,
                                           notice: StudioNotice(text: renderError(error), isError: true)))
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
        activeWarning = nil
    }

    private func renderError(_ error: any Error) -> String {
        switch error {
        case StudioMLBridgeError.workerExited(let status, _):
            "Worker exited with status \(status). Export diagnostics in Settings for details."
        case StudioMLBridgeError.missingResult:
            "Worker exited without a result. Export diagnostics in Settings for details."
        default: error.localizedDescription
        }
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
                activeWarning = warning.message
            case .result(.separation(let result)): activeOutput = result
            case .v3Progress, .result(.v3): break
            case .error: break // The bridge throws the terminal worker error.
            }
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

    private var stem: StemStudio { model.stem }

    var body: some View {
        @Bindable var stem = stem
        let preset = stem.options.preset
        let auditionTracks = stem.completed.filter { $0.hasWAVOutput && model.resolve($0.outputFolder) != nil }
        let selectedTrack = auditionTracks.first { $0.id == auditionSelection } ?? auditionTracks.first
        let auditionDirectory = model.tab == .stems ? model.resolve(selectedTrack?.outputFolder) : nil
        Form {
            Section("Batch Queue") {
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
                            .accessibilityLabel("Remove \(url.lastPathComponent)")
                            .quickHelp("Убирает файл из очереди рендера.", "Добавьте его снова, если понадобится другой пресет.")
                        }
                    }
                }
            }
            Section("Pipeline") {
                HStack(spacing: 8) {
                    QuickHelpPicker("Preset", selection: $stem.options.preset, choices: StemStudioPreset.allCases.map {
                        QuickHelpChoice($0.title, $0, tip: $0.quickHelpTip)
                    })
                    StemOptionHelp(label: preset.title, tip: preset.quickHelpTip)
                }
                Text(stem.options.effectiveOptions.pipelineSummary)
                    .font(.callout).foregroundStyle(.secondary).lineLimit(1)
                    .quickHelp("Показывает цепочку выбранного пресета.", "Перед рендером сверьте этапы и ожидаемые файлы.")
                if preset != .fastPreview {
                    LabeledContent("Quality") {
                        QuickHelpSegments("Quality", selection: Binding(
                            get: { stem.options.quality.mode },
                            set: { stem.options.quality = $0 == .balanced ? .balanced : .ultra() }
                        ), choices: [
                            .init("Balanced", .balanced, tip: .init("Быстрее разделяет трек и меньше нагружает память.",
                                                                   "Выберите для большинства задач и первого рендера.")),
                            .init("Ultra", .ultra, tip: .init("Даёт моделям больше времени на детали разделения.",
                                                             "Сравните на финальном релизном стеме, если Balanced потерял детали."))
                        ])
                        StemOptionHelp(label: "Quality", tip: .init("Управляет временем и точностью разделения.",
                                                                    "Начните с Balanced. Сравните Ultra на финальном стеме."),
                                       explanation: Self.qualityHelp)
                    }
                }
                switch preset {
                case .cleanAcapella:
                    Toggle("Also export instrumental.wav", isOn: $stem.options.includeInstrumental)
                        .quickHelp("Добавляет минус к акапелле.", "Сохраните оба WAV с общей точки старта для повторного сведения.")
                case .proBeat:
                    Toggle("Export Drum-to-MIDI", isOn: Binding(
                        get: { stem.options.drumOutput != .none },
                        set: { stem.options.drumOutput = $0 ? .midi() : .none }
                    ))
                    .quickHelp("Добавляет MIDI-партию ударных к стемам.", "В Logic назначьте свой набор и сверьте атаки с WAV.")
                case .drumToMIDIOnly:
                    Toggle("Source is already drums", isOn: $stem.options.sourceIsDrums)
                        .quickHelp("Пропускает выделение ударных из микса.", "Включите, если загружен отдельный стем ударных.")
                default: EmptyView()
                }
            }
            .disabled(stem.isBusy)

            Section("Restoration & Cleanup") {
                LabeledContent("Apollo") {
                    QuickHelpSegments("Apollo", selection: $stem.options.restoration.apollo, choices: [
                        .init("Off", .off, tip: .init("Пропускает восстановление сжатого аудио.", "Отключите для чистого источника.")),
                        .init("Auto", .auto, tip: .init("Включает Apollo для lossy-файлов до 192 кбит/с.",
                                                       "Начните с Auto для MP3 из чата.")),
                        .init("On", .on, tip: .init("Обрабатывает распознанное lossy-аудио независимо от битрейта.",
                                                   "Попробуйте на MP3, если слышите артефакты и Auto их пропустил."))
                    ])
                    StemOptionHelp(label: "Apollo", tip: .init("Восстанавливает детали сжатого аудио.",
                                                               "Начните с Auto для низкобитрейтного MP3."),
                                   explanation: Self.apolloHelp)
                }
                if stem.currentInspection?.source?.lossless == true {
                    Text("Skipped for lossless").font(.caption).foregroundStyle(.secondary)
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

            Section("Post-FX / Phase") {
                optionToggle("Phase Fix (STFT Phase Swapper)", isOn: $stem.options.phaseFix,
                             unavailable: preset.supportsPhaseFix ? nil : "Needs a compatible phase reference.",
                             tip: .init("Берёт уровень частот у одной модели, фазу у другой.",
                                        "Сравните при фазовых артефактах. Послушайте, стали ли атаки и низ чище."))
                optionToggle("DeReverb", isOn: $stem.options.postFX.dereverb,
                             unavailable: preset.supportsVocalPostFX ? nil : "Needs a vocal stem.",
                             tip: .init("Убирает часть записанного пространства вокруг вокала.",
                                        "Включите для сухого лида. Проверьте окончания слов и дыхание."))
                optionToggle("DeNoise / DeBleed", isOn: $stem.options.postFX.denoise,
                             unavailable: preset.supportsDenoise ? nil : "Needs an exported audio stem.",
                             tip: .init("Убирает шум и протечки соседних дорожек.", preset.supportsVocalPostFX
                                 ? "Включите, если в вокальном стеме слышен шум или просачивается бит."
                                 : "Включите на инструментале, если после разделения остались шум или вокальные призвуки."))
                optionToggle("Karaoke Lead / Back", isOn: $stem.options.postFX.karaoke,
                             unavailable: preset.supportsVocalPostFX ? nil : "Needs a vocal stem.",
                             tip: .init("Разделяет лид и бэки на отдельные WAV.",
                                        "Включите, чтобы сводить лид, бэки и адлибы на разных дорожках."))
            }
            .disabled(stem.isBusy)

            Section("Render") { renderSection }
            if !stem.completed.isEmpty {
                resultsSection
            }
            if stem.completed.contains(where: { $0.output != nil }) {
                auditionSection(tracks: auditionTracks, selected: selectedTrack)
            }
        }
        .formStyle(.grouped)
        .onChange(of: model.tab, initial: true) { _, tab in
            if tab == .stems { stem.refreshSourceInspections() }
        }
        .task(id: auditionDirectory) {
            guard !Task.isCancelled else { return }
            loadAudition(auditionDirectory)
        }
        .onChange(of: stem.completed.isEmpty) { _, isEmpty in
            if isEmpty { auditionSelection = nil }
        }
        .onDisappear { auditionPlayer.unload() }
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
        Auto обрабатывает lossy-аудио до 192 кбит/с, например MP3 из чата.
        On включает обработку для любого распознанного lossy-файла.
        Off отключает Apollo. Lossless WAV и FLAC всегда пропускаются.
        """

    private var invertCleanReason: String {
        stem.options.preset == .cleanAcapella ? "Enable instrumental export to use Invert-clean."
            : "Needs a preset with phase subtraction."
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
                           "Для MP3 до 192 кбит/с начните с Apollo Auto.")
        case .unavailable(let reason):
            AudioFormatBadge(text: "Format unavailable")
                .quickHelp("Воркер не смог прочитать параметры файла.",
                           "Проверьте, что файл читается и ffprobe установлен.", detail: reason)
        case nil:
            let isChecking = model.ssdRoot != nil && (!stem.isBusy || url == stem.active)
            Text(isChecking ? "Checking format…" : "Format pending")
                .font(.caption).foregroundStyle(.secondary)
        }
    }

    private var resultsSection: some View {
        Section("Results") {
            ForEach(stem.completed) { completed in
                HStack(spacing: 10) {
                    Image(systemName: completed.output == nil ? "exclamationmark.circle" : "checkmark.circle")
                        .foregroundStyle(completed.output == nil ? Color.orange : Color.green)
                        .accessibilityHidden(true)
                    VStack(alignment: .leading, spacing: 3) {
                        Text(completed.input.lastPathComponent).lineLimit(1).truncationMode(.middle)
                        if let notice = completed.notice {
                            NoticeLabel(notice: notice).lineLimit(2).help(notice.text)
                        }
                    }
                    Spacer()
                    if completed.output != nil {
                        let directory = model.resolve(completed.outputFolder)
                        Button("Show in Finder", systemImage: "folder") {
                            guard let directory else { return }
                            if completed.hasWAVOutput { auditionSelection = completed.id }
                            NSWorkspace.shared.activateFileViewerSelecting([directory])
                        }
                        .disabled(directory == nil)
                        .accessibilityLabel("Show output for \(completed.input.lastPathComponent) in Finder")
                        .quickHelp("Открывает готовый результат на SSD.", "Перетащите стемы в Logic с одной общей точки старта.")
                    }
                }
            }
        }
    }

    private func auditionSection(tracks: [StemStudio.CompletedTrack], selected: StemStudio.CompletedTrack?) -> some View {
        Section("Audition") {
            if tracks.count > 1 {
                Picker("Track", selection: Binding(
                    get: { selected?.id },
                    set: { auditionSelection = $0 }
                )) {
                    ForEach(tracks) { track in
                        Text(track.input.lastPathComponent).tag(Optional(track.id))
                    }
                }
                .quickHelp("Переключает результат для прослушивания.",
                           "Проверьте каждый рендер отдельно перед переносом в Logic.")
            } else if let selected {
                Text(selected.input.lastPathComponent).lineLimit(1).truncationMode(.middle)
            }

            if selected == nil && stem.completed.contains(where: \.hasWAVOutput) {
                Text("Connect the StudioHub SSD used for these renders to audition the audio.")
                    .foregroundStyle(.secondary)
            } else if let auditionNotice {
                NoticeLabel(notice: auditionNotice)
            } else {
                MultiStemAuditionView(player: auditionPlayer)
            }
        }
    }

    private func loadAudition(_ directory: URL?) {
        auditionNotice = nil
        guard let directory else {
            auditionPlayer.unload()
            return
        }
        do {
            try auditionPlayer.load(directory: directory)
        } catch {
            auditionPlayer.unload()
            auditionNotice = StudioNotice(text: "Couldn’t open the WAV output. \(error.localizedDescription)", isError: true)
        }
    }

    private var dropzone: some View {
        HStack(spacing: 12) {
            Image(systemName: "waveform.badge.plus").font(.title2).foregroundStyle(.secondary)
            Text("Drop audio files here").font(.headline)
            Spacer()
            Button("Choose Audio…") { choosingFiles = true }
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
                    Label("DAW input active", systemImage: "pause.circle.fill").foregroundStyle(.orange)
                }
                Spacer()
                if stem.isBusy {
                    Button("Cancel", role: .cancel, action: stem.cancel).disabled(stem.phase == .cancelling)
                        .quickHelp("Отменяет текущий рендер и оставляет ожидающие файлы в очереди.",
                                   "Дождитесь остановки воркера перед сменой пресета.")
                } else {
                    Button(stem.queue.count > 1 ? "Render Queue" : "Render", systemImage: "play.fill", action: model.renderStems)
                        .buttonStyle(.borderedProminent)
                        .disabled(model.ssdRoot == nil || !stem.canRender || model.vocalMixLab.isBusy || model.isCleaningSSDCache)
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
                NoticeLabel(notice: StudioNotice(text: error, isError: true)).lineLimit(2).help(error)
            }
        }
    }

    private var renderSummary: String {
        guard stem.currentInput != nil else { return "Add an audio file to preview the render." }
        guard let inspection = stem.currentInspection else {
            return model.ssdRoot == nil ? "Connect the StudioHub SSD to check the source format."
                : "Checking the source format…"
        }
        let options = stem.options.effectiveOptions
        let disposition = options.restoration.apollo.disposition(for: inspection.source)
        var steps: [String] = []
        if disposition == .run { steps.append("Apollo") }
        if options.restoration.delimit { steps.append("Delimit") }
        if options.preset == .restoreOnly {
            steps.append(steps.isEmpty ? "Decode only → restored.wav" : "restored.wav")
        } else {
            var settings: [String] = []
            if options.preset != .fastPreview {
                settings.append(options.quality.mode == .balanced ? "Balanced" : "Ultra")
            }
            if options.phaseFix { settings.append("Phase Fix") }
            if options.restoration.invertClean { settings.append("Invert-clean") }
            var pipeline = options.preset == .proBeat ? "Pro Beat 10-Stem" : options.preset.title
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
        case .lossless: "Apollo skipped (lossless)"
        case .unknownSource: "Apollo skipped (lossy status unknown)"
        case .unknownBitrate: "Apollo skipped (bitrate unknown)"
        case .aboveAutoLimit: "Apollo skipped (>192 kbps)"
        }
        let prefix = stem.queue.count > 1 ? "Next file · " : ""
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
            ? "Track \(stem.completed.count + 1)/\(stem.completed.count + stem.queue.count) · " : ""
        return Text(track + phaseTitle).monospacedDigit().lineLimit(1).truncationMode(.tail)
            .help(track + phaseTitle)
    }

    private var phaseTitle: String {
        switch stem.phase {
        case .idle: return "Ready"
        case .preparing: return "Preparing render…"
        case .paused: return "Paused for DAW recording"
        case .cancelling: return "Cancelling…"
        case .cancelled: return "Render cancelled"
        case .finished:
            let failed = stem.completed.count { $0.output == nil }
            return failed == 0 ? "Render complete" : "\(stem.completed.count - failed) rendered · \(failed) failed"
        case .failed: return "Render failed"
        case .running: break
        }
        if let download = stem.download {
            let amount = megabytes(Double(download.downloadedBytes))
            let total = download.totalBytes.map { " / \(megabytes(Double($0)))" } ?? ""
            let speed = download.speedBPS > 0 ? " · \(megabytes(download.speedBPS))/s" : ""
            return "Downloading \(download.modelName ?? download.modelID) · \(amount)\(total)\(speed)\(etaLabel(download.etaSeconds))"
        }
        guard let progress = stem.progress else { return "Starting worker…" }
        let title = progress.effect?.title ?? progress.stage.title
        guard let model = progress.modelName ?? progress.model else { return title }
        let position = progress.totalModels.map { "Model \((progress.completedModels ?? 0) + 1)/\($0)" } ?? model
        guard let complete = progress.completedChunks, let total = progress.totalChunks, total > 0 else {
            return progress.effect == nil ? "Loading \(model)…" : "\(title) · Loading \(model)…"
        }
        let percent = (Double(complete) / Double(total)).formatted(.percent.precision(.fractionLength(0)))
        return "\(title) · \(position) · \(percent)\(etaLabel(progress.etaSeconds))"
    }

    private func megabytes(_ bytes: Double) -> String {
        "\((bytes / 1_000_000).formatted(.number.precision(.fractionLength(0...1)))) MB"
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
            return "BS-RoFormer-SW FP16 · 2× overlap · \(postFX.karaoke ? 7 : 6) WAV stems"
        case .cleanInstrumental:
            return phaseFix ? "2 models · STFT Phase Swapper · instrumental.wav"
                : "Becruily Deux · phase subtraction · instrumental.wav"
        case .studioInstrumental:
            return phaseFix ? "2 models · STFT Phase Swapper · instrumental.wav"
                : "3 models · avg_wave · instrumental.wav"
        case .cleanAcapella:
            let method = phaseFix ? "STFT Phase Swapper" : "avg_wave"
            let vocals = postFX.karaoke ? "lead and backing vocals" : "vocals.wav"
            let instrumental = includeInstrumental ? " + instrumental.wav" : ""
            return "2 vocal models · \(method) · \(vocals)\(instrumental)"
        case .fullBeat:
            let vocals = postFX.karaoke ? "lead, backing" : "vocals"
            return "BS-RoFormer-SW · bass, drums, guitar, piano, \(vocals), other"
        case .proBeat:
            let vocals = phaseFix ? "Phase-fixed vocals" : "Vocals ensemble"
            let midi = drumOutput != .none ? " + MIDI" : ""
            return "\(vocals) → drums ensemble → DrumSep · \(postFX.karaoke ? 11 : 10) WAV stems\(midi)"
        case .drumToMIDIOnly:
            return "\(sourceIsDrums ? "DrumSep" : "Drum isolation → DrumSep") → drums.mid"
        case .restoreOnly:
            return "Input cleanup · restored.wav"
        }
    }
}

private extension StemStudioPreset {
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
                  "Для готового стема ударных включите Source is already drums и проверьте сетку в Logic.")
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
        .accessibilityLabel("About \(label)")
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
        case .karaoke: "Karaoke Lead / Back"
        }
    }
}

private extension WorkerStage {
    var title: String {
        switch self {
        case .decode: "Decode source"
        case .restoration: "Restore mix"
        case .vocals: "Separate vocals"
        case .instrumental: "Separate instrumental"
        case .drums: "Separate drums"
        case .remaining: "Separate instruments"
        case .fullMix: "Separate full mix"
        case .drumsep: "Split drum kit"
        case .drumToMIDI: "Export Drum-to-MIDI"
        }
    }
}
