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
        case finishing = "Завершение"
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
                clearResult(for: .suno)
            }
        }
    }
    var voiceInput: URL? {
        didSet {
            if oldValue != voiceInput {
                voiceRemakeMetadata = nil
                clearResult(for: .voice)
            }
        }
    }
    var matcherReference: URL? {
        didSet {
            if oldValue != matcherReference {
                clearResult(for: .matcher)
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
    private var warnings: [WorkerWarning] = []
    private(set) var results: [Tool: VocalRenderResult] = [:]
    private(set) var notices: [Tool: StudioNotice] = [:]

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
            clearResult(for: .pitch)
            pitchNotice = nil
        } catch is CancellationError {
            pitchNotice = nil
        } catch {
            pitchNotice = StudioNotice(text: "Не удалось открыть вокал. Проверьте, что это монофайл WAV.",
                                       isError: true, details: error.localizedDescription)
        }
    }

    func clearResult(for tool: Tool) {
        results[tool] = nil
        notices[tool] = nil
    }

    func report(_ error: any Error, for tool: Tool) {
        let summary = (error as? StudioMLBridgeError)?.userMessage ?? "Не удалось завершить обработку аудио."
        notices[tool] = .init(text: summary, isError: true, details: error.localizedDescription)
    }

    func render(_ request: WorkerV3Request, tool: Tool, using bridge: StudioMLBridge,
                before: @escaping @MainActor () async -> Void,
                after: @escaping @MainActor () async -> Void,
                cleanup: @escaping @MainActor () -> Void) {
        activeTool = tool
        phase = .preparing
        progress = nil
        download = nil
        warnings.removeAll()
        clearResult(for: tool)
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
                    case .event(let event): apply(event, request: request, tool: tool)
                    }
                }
            } catch is CancellationError {
                notices[tool] = .init(text: "Рендер отменён.")
            } catch {
                report(error, for: tool)
            }
            if !warnings.isEmpty, notices[tool] == nil {
                let log = warnings.map { "\($0.code): \($0.message)" }.joined(separator: "\n")
                notices[tool] = .init(text: "Обработка завершена с предупреждением.", details: log)
            }
            phase = .finishing
            job = nil
            cleanup()
            await after()
            activeTool = nil
            renderTask = nil
        }
    }

    func cancel() {
        guard isBusy, phase != .finishing, phase != .cancelling else { return }
        phase = .cancelling
        job?.cancel()
    }

    func cancelAndWait() async {
        cancel()
        await renderTask?.value
    }

    func clearSSDResults() {
        if sunoRemakeMetadata != nil { sunoInput = nil }
        if voiceRemakeMetadata != nil { voiceInput = nil }
        results.removeAll()
        if !isBusy { notices.removeAll() }
    }

    private func apply(_ event: WorkerEvent, request: WorkerV3Request, tool: Tool) {
        switch event.payload {
        case .v3Progress(let value):
            progress = value
            download = nil
        case .downloadProgress(let value):
            download = value
        case .warning(let value):
            if !warnings.contains(value) { warnings.append(value) }
        case .result(.v3(let result)):
            results[tool] = VocalRenderResult(result: result, request: request)
        default:
            break
        }
    }
}
