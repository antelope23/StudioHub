import AppKit
import Observation
import StudioMLBridge
import SwiftUI
import UniformTypeIdentifiers

@MainActor @Observable
final class StemStudio {
    enum Phase: Equatable {
        case idle, preparing, running, paused, cancelling, cancelled, finished, failed
    }

    struct CompletedTrack: Identifiable {
        let input: URL
        let output: WorkerSeparation?
        let outputFolder: StudioFolder?
        let notice: StudioNotice?
        var id: URL { input }

        var hasWAVStems: Bool {
            guard let output else { return false }
            return !output.stems.isEmpty || !output.drumStems.isEmpty || output.restoredMix != nil
        }
    }

    var options = StemStudioOptions()
    private(set) var queue: [URL] = []
    private(set) var active: URL?
    private(set) var completed: [CompletedTrack] = []
    private(set) var source: WorkerSource?
    private(set) var phase: Phase = .idle
    private(set) var progress: WorkerProgress?
    private(set) var download: WorkerDownloadProgress?
    private(set) var error: String?

    @ObservationIgnored private var renderTask: Task<Void, Never>?
    @ObservationIgnored private var job: WorkerJob?
    @ObservationIgnored private var cancelRequested = false
    @ObservationIgnored private var activeOutput: WorkerSeparation?
    @ObservationIgnored private var activeWarning: String?

    var isBusy: Bool { [.preparing, .running, .paused, .cancelling].contains(phase) }
    var isLossless: Bool {
        if let source, active != nil { return source.lossless }
        guard queue.count == 1, let file = queue.first else { return false }
        return ["wav", "aif", "aiff", "flac", "caf"].contains(file.pathExtension.lowercased())
    }

    @discardableResult func add(_ urls: [URL]) -> Bool {
        guard !isBusy else { return false }
        let audio = urls.map(\.standardizedFileURL).filter { url in
            url.isFileURL && (try? url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true &&
                UTType(filenameExtension: url.pathExtension)?.conforms(to: .audio) == true
        }
        for url in audio where !queue.contains(url) { queue.append(url) }
        error = audio.count == urls.count ? nil : "Some files couldn’t be added. Choose readable audio files."
        return !audio.isEmpty
    }

    func remove(_ url: URL) {
        guard url != active else { return }
        queue.removeAll { $0 == url }
    }

    func reportSelectionError(_ error: any Error) { self.error = error.localizedDescription }

    func render(using bridge: StudioMLBridge, catalog: BeatCatalog, ssdIdentity: String, keepIntermediateStems: Bool) {
        guard !isBusy, !queue.isEmpty else { return }
        var options = self.options
        let preset = options.preset
        options.keepIntermediateStems = keepIntermediateStems
        options.phaseFix = options.phaseFix && preset.supportsPhaseFix
        options.postFX.dereverb = options.postFX.dereverb && preset.supportsVocalPostFX
        options.postFX.denoise = options.postFX.denoise && preset.supportsDenoise
        options.postFX.karaoke = options.postFX.karaoke && preset.supportsVocalPostFX
        completed = []
        error = nil
        cancelRequested = false
        resetProgress()
        phase = .preparing
        renderTask = Task(priority: .utility) {
            await catalog.setSeparationActive(true)
            var cancelled = false
            while !cancelRequested, let input = queue.first {
                active = input
                resetProgress()
                phase = .preparing
                do {
                    guard case .online(let root) = await bridge.ssdStatus else { throw StudioMLBridgeError.ssdOffline }
                    let resolvedRoot = root.resolvingSymlinksInPath()
                    let job = try await bridge.start(.separate(input: input, options: options))
                    self.job = job
                    if cancelRequested { job.cancel() }
                    for try await update in job.updates { apply(update) }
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
                queue.removeAll { $0 == input }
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
        }
    }

    func cancel() {
        guard isBusy, phase != .cancelling else { return }
        cancelRequested = true
        phase = .cancelling
        job?.cancel()
    }

    func waitForRender() async { await renderTask?.value }

    private func resetProgress() {
        source = nil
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

    private func apply(_ update: WorkerJobUpdate) {
        switch update {
        case .running:
            if phase != .cancelling { phase = .running }
        case .pausedForRecording:
            if phase != .cancelling { phase = .paused }
        case .cancelling:
            phase = .cancelling
        case .event(let event):
            switch event.payload {
            case .source(let source), .result(.inspection(let source)): self.source = source
            case .progress(let progress):
                self.progress = progress
                download = nil
            case .downloadProgress(let download):
                self.download = download.totalBytes == download.downloadedBytes ? nil : download
            case .warning(let warning): activeWarning = warning.message
            case .result(.separation(let result)): activeOutput = result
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
        let auditionTracks = stem.completed.filter { $0.hasWAVStems && model.resolve($0.outputFolder) != nil }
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
                            .help(url.path(percentEncoded: false))
                        Spacer()
                        if url == stem.active {
                            if let source = stem.source {
                                let bitrate = source.bitrateBPS.map { " · \($0 / 1_000) kbps" } ?? ""
                                Text(source.codec.uppercased() + bitrate)
                                    .font(.caption).foregroundStyle(.secondary).monospacedDigit()
                            }
                        } else {
                            Button { stem.remove(url) } label: {
                                Image(systemName: "xmark.circle.fill").foregroundStyle(.secondary)
                            }
                            .buttonStyle(.borderless)
                            .accessibilityLabel("Remove \(url.lastPathComponent)")
                            .help("Remove from queue")
                        }
                    }
                }
            }
            Section("Separation") {
                Picker("Preset", selection: $stem.options.preset) {
                    ForEach(StemStudioPreset.allCases, id: \.rawValue) { preset in
                        Text(preset.title).tag(preset)
                    }
                }
                Text(stem.options.pipelineSummary)
                    .font(.callout).foregroundStyle(.secondary).lineLimit(1)
                if preset != .fastPreview {
                    Picker("Quality", selection: Binding(
                        get: { stem.options.quality.mode },
                        set: { stem.options.quality = $0 == .balanced ? .balanced : .ultra() }
                    )) {
                        Text("Balanced").tag(StemQuality.Mode.balanced)
                        Text("Ultra").tag(StemQuality.Mode.ultra)
                    }
                    .pickerStyle(.segmented)
                }
                switch preset {
                case .cleanAcapella:
                    Toggle("Also export instrumental.wav", isOn: $stem.options.includeInstrumental)
                case .proBeat:
                    Toggle("Export Drum-to-MIDI", isOn: Binding(
                        get: { stem.options.drumOutput != .none },
                        set: { stem.options.drumOutput = $0 ? .midi() : .none }
                    ))
                case .drumToMIDIOnly:
                    Toggle("Source is already drums", isOn: $stem.options.sourceIsDrums)
                default: EmptyView()
                }
            }
            .disabled(stem.isBusy)

            if preset.supportsRestoration {
                Section("MP3 Restoration") {
                    Toggle("Apollo", isOn: $stem.options.restoration.apollo)
                    if stem.options.restoration.apollo && stem.isLossless {
                        Label("Lossless source. Apollo will be skipped.", systemImage: "exclamationmark.triangle")
                            .foregroundStyle(.orange)
                    }
                    Toggle("Delimit", isOn: $stem.options.restoration.delimit)
                        .disabled(!stem.options.restoration.apollo)
                    Toggle("Invert-clean", isOn: $stem.options.restoration.invertClean)
                        .disabled(!stem.options.restoration.apollo)
                }
                .disabled(stem.isBusy)
            }

            if preset.supportsPhaseFix || preset.supportsDenoise || preset.supportsVocalPostFX {
                Section("Post-FX / Phase") {
                    if preset.supportsPhaseFix {
                        Toggle("Phase Fix (STFT Phase Swapper)", isOn: $stem.options.phaseFix)
                            .help("Use the fuller stem’s magnitude and the reference stem’s phase.")
                    }
                    if preset.supportsVocalPostFX {
                        Toggle("DeReverb", isOn: $stem.options.postFX.dereverb)
                            .help("Reduce reverb in the vocal stem.")
                    }
                    if preset.supportsDenoise {
                        Toggle("DeNoise / DeBleed", isOn: $stem.options.postFX.denoise)
                            .help(preset.supportsVocalPostFX ? "Clean up the vocal stem." : "Clean up the instrumental stem.")
                    }
                    if preset.supportsVocalPostFX {
                        Toggle("Karaoke Lead / Back", isOn: $stem.options.postFX.karaoke)
                            .help("Split the vocal stem into lead and backing vocals.")
                    }
                }
                .disabled(stem.isBusy)
            }

            Section("Render") { renderSection }
            if !stem.completed.isEmpty {
                resultsSection
            }
            if stem.completed.contains(where: { $0.output != nil }) {
                auditionSection(tracks: auditionTracks, selected: selectedTrack)
            }
        }
        .formStyle(.grouped)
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
                            if completed.hasWAVStems { auditionSelection = completed.id }
                            NSWorkspace.shared.activateFileViewerSelecting([directory])
                        }
                        .disabled(directory == nil)
                        .accessibilityLabel("Show output for \(completed.input.lastPathComponent) in Finder")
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
            } else if let selected {
                Text(selected.input.lastPathComponent).lineLimit(1).truncationMode(.middle)
            }

            if selected == nil && stem.completed.contains(where: \.hasWAVStems) {
                Text("Connect the StudioHub SSD used for these renders to audition their stems.")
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
            auditionNotice = StudioNotice(text: "Couldn’t open the WAV stems. \(error.localizedDescription)", isError: true)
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
    }

    private var renderSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 9) {
                Label(model.ssdTitle, systemImage: model.ssdRoot == nil ? "externaldrive.badge.xmark" : "externaldrive")
                if model.recordingActive {
                    Label("DAW input active", systemImage: "pause.circle.fill").foregroundStyle(.orange)
                }
                Spacer()
                if stem.isBusy {
                    Button("Cancel", role: .cancel, action: stem.cancel).disabled(stem.phase == .cancelling)
                } else {
                    Button(stem.queue.count > 1 ? "Render Queue" : "Render", systemImage: "play.fill", action: model.renderStems)
                        .buttonStyle(.borderedProminent)
                        .disabled(model.ssdRoot == nil || stem.queue.isEmpty)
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
        }
    }
}

private extension WorkerEffect {
    var title: String {
        switch self {
        case .phaseFix: "Phase Fix"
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
