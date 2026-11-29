import AppKit
import AVFoundation
import Observation
import StudioMLBridge
import SwiftUI
import UniformTypeIdentifiers

@MainActor @Observable
final class StemStudio {
    enum Phase: Equatable {
        case idle, preparing, running, paused, cancelling, cancelled, finished, failed
    }

    var options = StemStudioOptions()
    private(set) var input: URL?
    private(set) var isLossless = false
    private(set) var source: WorkerSource?
    private(set) var phase: Phase = .idle
    private(set) var progress: WorkerProgress?
    private(set) var seenStages: Set<WorkerStage> = []
    private(set) var warnings: [String] = []
    private(set) var error: String?
    private(set) var output: WorkerSeparation?

    @ObservationIgnored private var selectionTask: Task<Void, Never>?
    @ObservationIgnored private var renderTask: Task<Void, Never>?
    @ObservationIgnored private var job: WorkerJob?

    var isBusy: Bool { [.preparing, .running, .paused, .cancelling].contains(phase) }

    func select(_ url: URL) {
        guard !isBusy else { return }
        guard url.isFileURL, (try? url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true,
              UTType(filenameExtension: url.pathExtension)?.conforms(to: .audio) == true else {
            error = "Choose a readable audio file."
            return
        }
        clearResult()
        input = url
        phase = .idle
        isLossless = ["wav", "aif", "aiff", "flac", "caf"].contains(url.pathExtension.lowercased())
        selectionTask?.cancel()
        selectionTask = Task { [weak self] in
            let lossless = await Task.detached(priority: .utility) {
                guard let file = try? AVAudioFile(forReading: url) else { return nil as Bool? }
                let format = file.fileFormat.streamDescription.pointee.mFormatID
                return [kAudioFormatLinearPCM, kAudioFormatAppleLossless, kAudioFormatFLAC].contains(format)
            }.value
            guard !Task.isCancelled, let self, self.input == url, let lossless else { return }
            isLossless = lossless || source?.lossless == true
        }
    }

    func reportSelectionError(_ error: any Error) { self.error = error.localizedDescription }

    func render(using bridge: StudioMLBridge, catalog: BeatCatalog) {
        guard !isBusy, let input else { return }
        let options = options
        clearResult()
        phase = .preparing
        renderTask = Task {
            await catalog.setSeparationActive(true)
            let completion: Phase
            do {
                if phase == .cancelling { throw CancellationError() }
                let job = try bridge.start(.separate(input: input, options: options))
                self.job = job
                for try await update in job.updates { apply(update) }
                completion = .finished
            } catch is CancellationError {
                completion = .cancelled
            } catch {
                self.error = error.localizedDescription
                completion = .failed
            }
            job = nil
            await catalog.setSeparationActive(false)
            phase = completion
            renderTask = nil
        }
    }

    func cancel() {
        guard isBusy, phase != .cancelling else { return }
        phase = .cancelling
        job?.cancel()
    }

    func waitForRender() async { await renderTask?.value }

    private func clearResult() {
        source = nil
        progress = nil
        seenStages = []
        warnings = []
        error = nil
        output = nil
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
            case .source(let source), .result(.inspection(let source)):
                self.source = source
                isLossless = source.lossless
            case .progress(let progress):
                self.progress = progress
                seenStages.insert(progress.stage)
            case .warning(let warning): warnings.append(warning.message)
            case .result(.separation(let result)): output = result
            case .error(let message): error = message
            }
        }
    }
}

struct StemStudioView: View {
    let model: StudioHubModel
    @State private var choosingFile = false
    @State private var dropTargeted = false

    private var stem: StemStudio { model.stem }

    var body: some View {
        @Bindable var stem = stem
        Form {
            Section("Source") {
                dropzone
                if let source = stem.source {
                    let bitrate = source.bitrateBPS.map { " · \($0 / 1000) kbps" } ?? ""
                    Text(source.codec.uppercased() + bitrate).font(.callout).foregroundStyle(.secondary)
                }
            }
            Section("Separation") {
                Picker("Preset", selection: $stem.options.preset) {
                    ForEach(StemStudioPreset.allCases, id: \.rawValue) { preset in
                        Text(preset.title).tag(preset)
                    }
                }
                Picker("Quality", selection: Binding(
                    get: { stem.options.quality.mode },
                    set: { stem.options.quality = $0 == .balanced ? .balanced : .ultra() }
                )) {
                    Text("Balanced").tag(StemQuality.Mode.balanced)
                    Text("Ultra").tag(StemQuality.Mode.ultra)
                }
                .pickerStyle(.segmented)
                Toggle("Drum-to-MIDI", isOn: Binding(
                    get: { stem.options.drumOutput != .none },
                    set: { stem.options.drumOutput = $0 ? .midi() : .none }
                ))
            }
            .disabled(stem.isBusy)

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

            Section("Render") { renderSection }
        }
        .formStyle(.grouped)
        .fileImporter(isPresented: $choosingFile, allowedContentTypes: [.audio]) { result in
            switch result {
            case .success(let url): stem.select(url)
            case .failure(let error): stem.reportSelectionError(error)
            }
        }
    }

    private var dropzone: some View {
        HStack(spacing: 12) {
            Image(systemName: "waveform.badge.plus")
                .font(.title2).foregroundStyle(.secondary)
            VStack(alignment: .leading, spacing: 4) {
                Text(stem.input?.lastPathComponent ?? "Drop an audio file")
                    .font(.headline).lineLimit(1).truncationMode(.middle)
                if let input = stem.input {
                    Text(input.deletingLastPathComponent().path(percentEncoded: false))
                        .font(.caption).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
                }
            }
            Spacer()
            Button("Choose Audio…") { choosingFile = true }
        }
        .padding(14)
        .background(dropTargeted ? Color.accentColor.opacity(0.13) : Color.primary.opacity(0.035),
                    in: RoundedRectangle(cornerRadius: 8))
        .contentShape(Rectangle())
        .onDrop(of: [.fileURL], isTargeted: $dropTargeted) { items in
            guard !stem.isBusy, let item = items.first else { return false }
            item.loadDataRepresentation(forTypeIdentifier: UTType.fileURL.identifier) { data, error in
                let file = data.flatMap { URL(dataRepresentation: $0, relativeTo: nil) }
                Task { @MainActor in
                    if let file { stem.select(file) }
                    else if let error { stem.reportSelectionError(error) }
                }
            }
            return true
        }
        .disabled(stem.isBusy)
    }

    private var renderSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 9) {
                Label(model.ssdTitle, systemImage: model.ssdRoot == nil ? "externaldrive.badge.xmark" : "externaldrive")
                if model.recordingActive || stem.phase == .paused {
                    Label("Auto-paused · DAW input active", systemImage: "pause.circle.fill")
                        .foregroundStyle(.orange)
                }
                Spacer()
                if stem.isBusy {
                    Button("Cancel", role: .cancel, action: stem.cancel).disabled(stem.phase == .cancelling)
                } else {
                    Button("Render Stems", systemImage: "play.fill", action: model.renderStems)
                        .buttonStyle(.borderedProminent)
                        .disabled(model.ssdRoot == nil || stem.input == nil)
                }
            }
            if stem.isBusy || stem.progress != nil || stem.output != nil {
                ProgressView(value: stem.phase == .finished ? 1 : min(1, max(0, stem.progress?.fraction ?? 0))) {
                    Text(phaseLabel)
                }
                ForEach(WorkerStage.renderOrder.filter { stem.seenStages.contains($0) }, id: \.rawValue) { stage in
                    let completed = stem.phase == .finished || stage != stem.progress?.stage
                    Label(stage.title, systemImage: completed ? "checkmark.circle.fill" : "circle.dotted")
                        .font(.callout)
                        .foregroundStyle(completed ? Color.secondary : Color.primary)
                }
                if let stage = stem.progress, let model = stage.model, stem.isBusy {
                    let count = stage.totalModels.map { " · \((stage.completedModels ?? 0) + 1)/\($0)" } ?? ""
                    Text(model + count).font(.caption).foregroundStyle(.secondary)
                }
            } else if stem.phase == .cancelled {
                Text(phaseLabel).foregroundStyle(.secondary)
            }

            ForEach(stem.warnings.indices, id: \.self) { index in
                NoticeLabel(notice: StudioNotice(text: stem.warnings[index], isError: true))
            }
            if let error = stem.error {
                NoticeLabel(notice: StudioNotice(text: error, isError: true)).lineLimit(4).help(error)
            }
            if let output = stem.output {
                Button("Show Output in Finder", systemImage: "folder") {
                    NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: output.outputDirectory)])
                }
                if let midi = output.drumsMIDI {
                    Text(URL(fileURLWithPath: midi).lastPathComponent).font(.callout).foregroundStyle(.secondary)
                }
            }
        }
    }

    private var phaseLabel: String {
        switch stem.phase {
        case .idle: "Ready"
        case .preparing: "Waiting for the indexer…"
        case .running: stem.progress?.stage.title ?? "Starting worker…"
        case .paused: "Paused for DAW recording"
        case .cancelling: "Cancelling…"
        case .cancelled: "Render cancelled"
        case .finished: "Render complete"
        case .failed: "Render failed"
        }
    }
}

private extension WorkerStage {
    static let renderOrder: [Self] = [.decode, .restoration, .vocals, .drums, .remaining, .drumsep, .drumToMIDI]

    var title: String {
        switch self {
        case .decode: "Decode source"
        case .restoration: "Restore mix"
        case .vocals: "Separate vocals"
        case .drums: "Separate drums"
        case .remaining: "Render remaining instruments"
        case .drumsep: "Split drum stems"
        case .drumToMIDI: "Export Drum-to-MIDI"
        }
    }
}
