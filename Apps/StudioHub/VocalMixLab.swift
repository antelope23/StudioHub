import AppKit
import Observation
import StudioMLBridge
import StudioPitchEditor

@MainActor @Observable
final class VocalMixLab {
    enum Tool: String, CaseIterable, Identifiable {
        case suno = "Suno Rescue"
        case voice = "Voice & Choir Lab"
        case align = "Auto-Aligner"
        case pitch = "Pitch Editor"
        case matcher = "Mix & Vocal Matcher"
        case creative = "Creative AI"

        var id: Self { self }
    }

    enum Phase: String {
        case preparing = "Подготовка"
        case running = "Обработка"
        case paused = "Пауза на время записи в DAW"
        case cancelling = "Отмена"
    }

    struct RemakeVocalMetadata: Equatable {
        let input: URL
        let bpm: Double
        let key: PitchKey?

        var readout: String {
            [StudioReadout.bpm(bpm), key?.workerName.map { "Key \($0)" }].compactMap { $0 }.joined(separator: " · ")
        }
    }

    var tool = Tool.suno
    var sunoSettings = SunoRescueOptions()
    var sunoInput: URL? {
        didSet {
            if oldValue != sunoInput {
                if sunoRemakeMetadata != nil { sunoSettings.sourceIsVocals = false }
                sunoRemakeMetadata = nil
                results[.suno] = nil
                notices[.suno] = nil
            }
        }
    }
    var voiceInput: URL? {
        didSet {
            if oldValue != voiceInput {
                voiceRemakeMetadata = nil
                results[.voice] = nil
                notices[.voice] = nil
                audition.unload()
            }
        }
    }
    var matcherReference: URL? {
        didSet {
            if oldValue != matcherReference {
                results[.matcher] = nil
                notices[.matcher] = nil
            }
        }
    }
    var matcherScope = StudioPresetScope.vocal
    private(set) var sunoRemakeMetadata: RemakeVocalMetadata?
    private(set) var voiceRemakeMetadata: RemakeVocalMetadata?
    var pitchSession: PitchEditorSession?
    var pitchNotice: StudioNotice?
    private(set) var activeTool: Tool?
    private(set) var phase = Phase.preparing
    private(set) var progress: WorkerV3Progress?
    private(set) var download: WorkerDownloadProgress?
    private(set) var warning: WorkerWarning?
    private(set) var results: [Tool: WorkerV3Result] = [:]
    private(set) var notices: [Tool: StudioNotice] = [:]
    let audition = MultiStemAuditionPlayer()

    @ObservationIgnored private var renderTask: Task<Void, Never>?
    @ObservationIgnored private var job: WorkerJob?

    var isBusy: Bool { activeTool != nil }

    func sendRemakeVocalToSuno(_ metadata: RemakeVocalMetadata) {
        sunoInput = metadata.input
        sunoRemakeMetadata = metadata
        sunoSettings.sourceIsVocals = true
        tool = .suno
    }

    func sendDryLeadToVoiceLab(_ file: URL, metadata: RemakeVocalMetadata? = nil) {
        voiceInput = file
        voiceRemakeMetadata = metadata
        tool = .voice
    }

    func openPitchTake(_ input: URL, key: PitchKey) async {
        pitchNotice = StudioNotice(text: "Анализируем высоту нот…")
        let analysis = Task.detached(priority: .userInitiated) {
            try PitchEditorDocument.openWAV(at: input)
        }
        do {
            let document = try await withTaskCancellationHandler {
                try await analysis.value
            } onCancel: { analysis.cancel() }
            try Task.checkCancellation()
            pitchSession = PitchEditorSession(document: document, key: key)
            results[.pitch] = nil
            notices[.pitch] = nil
            pitchNotice = nil
        } catch is CancellationError {
            pitchNotice = nil
        } catch {
            pitchNotice = StudioNotice(text: error.localizedDescription, isError: true)
        }
    }

    func report(_ message: String, for tool: Tool, isError: Bool = true) {
        notices[tool] = .init(text: message, isError: isError)
    }

    func render(_ request: WorkerV3Request, tool: Tool, using bridge: StudioMLBridge,
                before: @escaping @MainActor () async -> Void,
                after: @escaping @MainActor () async -> Void,
                cleanup: @escaping @MainActor () -> Void) {
        activeTool = tool
        phase = .preparing
        progress = nil
        download = nil
        warning = nil
        notices[tool] = nil
        results[tool] = nil
        audition.pause()
        renderTask = Task {
            await before()
            do {
                guard phase != .cancelling else { throw CancellationError() }
                let running = try await bridge.start(request)
                job = running
                if phase == .cancelling { running.cancel() }
                for try await update in running.updates {
                    switch update {
                    case .running: if phase != .cancelling { phase = .running }
                    case .pausedForRecording: if phase != .cancelling { phase = .paused }
                    case .cancelling: phase = .cancelling
                    case .event(let event): apply(event, tool: tool)
                    }
                }
            } catch is CancellationError {
                report("Рендер отменён.", for: tool, isError: false)
            } catch {
                report(error.localizedDescription, for: tool)
            }
            if let warning, notices[tool] == nil {
                report(warning.message, for: tool, isError: false)
            }
            job = nil
            cleanup()
            await after()
            activeTool = nil
            renderTask = nil
        }
    }

    func cancel() {
        guard isBusy else { return }
        phase = .cancelling
        job?.cancel()
    }

    func cancelAndWait() async {
        cancel()
        await renderTask?.value
    }

    func clearSSDResults() {
        audition.unload()
        if sunoRemakeMetadata != nil { sunoInput = nil }
        if voiceRemakeMetadata != nil { voiceInput = nil }
        results.removeAll()
        if !isBusy { notices.removeAll() }
    }

    private func apply(_ event: WorkerEvent, tool: Tool) {
        switch event.payload {
        case .v3Progress(let value):
            progress = value
            download = nil
        case .downloadProgress(let value):
            download = value
        case .warning(let value):
            warning = value
        case .result(.v3(let result)):
            results[tool] = result
        default:
            break
        }
    }
}
