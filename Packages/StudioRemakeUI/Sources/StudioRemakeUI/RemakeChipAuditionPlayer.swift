import AVFoundation
import Combine
import Foundation
import RemakeSynth

@MainActor
public final class RemakeChipAuditionPlayer: ObservableObject {
    @Published public private(set) var activeChipID: String?
    @Published public private(set) var errorMessage: String?
    public private(set) var errorDetails: String?

    private let engine: AVAudioEngine
    private let wavNode = AVAudioPlayerNode()
    private var wavFile: AVAudioFile?
    private var midiNode: AVAudioSourceNode?
    private var playbackID: UUID?
    private var midiTask: Task<Void, Never>?
    private var routeObserver: AnyCancellable?

    public convenience init() { self.init(engine: AVAudioEngine()) }

    init(engine: AVAudioEngine) {
        self.engine = engine
        engine.attach(wavNode)
        routeObserver = NotificationCenter.default.publisher(for: .AVAudioEngineConfigurationChange, object: engine)
            .sink { @Sendable [weak self] _ in
                Task { @MainActor in
                    guard let self, let id = self.playbackID, !self.engine.isRunning,
                          self.wavFile != nil || self.midiNode != nil else { return }
                    self.finish(id, message: "Аудиовыход изменился. Запустите прослушку ещё раз.")
                }
            }
    }

    deinit { midiTask?.cancel() }

    public func toggle(_ chip: RemakeChip) {
        let wasActive = activeChipID == chip.id
        stop()
        if wasActive { return }

        let id = UUID()
        playbackID = id
        activeChipID = chip.id
        let url = chip.fileURL
        switch url.pathExtension.lowercased() {
        case "wav":
            do {
                try playWAV(url, id: id)
            } catch {
                finish(id, message: "Не удалось проиграть WAV «\(url.lastPathComponent)».", details: error.localizedDescription)
            }
        case "mid", "midi":
            playMIDI(url, role: chip.role, id: id)
        default:
            finish(id, message: "Для прослушки нужен файл WAV или MIDI.")
        }
    }

    public func stop() {
        endPlayback()
        errorDetails = nil
        errorMessage = nil
    }

    private func endPlayback() {
        playbackID = nil
        midiTask?.cancel()
        midiTask = nil
        if wavFile != nil { wavNode.stop() }
        if engine.isRunning { engine.stop() }
        if wavFile != nil { engine.disconnectNodeOutput(wavNode) }
        if let midiNode { engine.detach(midiNode) }
        wavFile = nil
        midiNode = nil
        activeChipID = nil
    }

    private func finish(_ id: UUID, message: String? = nil, details: String? = nil) {
        guard playbackID == id else { return }
        endPlayback()
        errorDetails = details
        errorMessage = message
    }

    private func playWAV(_ url: URL, id: UUID) throws {
        let file = try AVAudioFile(forReading: url)
        guard file.length > 0 else { throw AuditionError.emptyWAV }
        wavFile = file
        engine.connect(wavNode, to: engine.mainMixerNode, format: file.processingFormat)
        wavNode.scheduleFile(file, at: nil, completionCallbackType: engine.isInManualRenderingMode ? .dataRendered : .dataPlayedBack) {
            @Sendable [weak self] _ in
            Task { @MainActor in self?.finish(id) }
        }
        engine.prepare()
        try engine.start()
        wavNode.play()
    }

    private func playMIDI(_ url: URL, role: RemakeChip.Role, id: UUID) {
        let read = Task.detached(priority: .userInitiated) { try SMFParser.parse(Data(contentsOf: url)) }
        midiTask = Task { [weak self] in
            do {
                let sequence = try await withTaskCancellationHandler {
                    try await read.value
                } onCancel: {
                    read.cancel()
                }
                try Task.checkCancellation()
                guard let renderer = try self?.startMIDI(sequence, role: role) else { return }
                while !renderer.isFinished { try await Task.sleep(for: .milliseconds(20)) }
                if let latency = self?.midiNode?.outputPresentationLatency, latency.isFinite, latency > 0 {
                    try await Task.sleep(for: .seconds(latency))
                }
                self?.finish(id)
            } catch is CancellationError {
                self?.finish(id)
            } catch {
                self?.finish(id, message: "Не удалось проиграть MIDI «\(url.lastPathComponent)».", details: error.localizedDescription)
            }
        }
    }

    private func startMIDI(_ sequence: SMFSequence, role: RemakeChip.Role) throws -> RemakeMIDIRenderer {
        guard !sequence.notes.isEmpty else { throw AuditionError.emptyMIDI }
        let format = AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 1)!
        let notes = sequence.notes.map {
            RemakeSynthNote(startSeconds: $0.startSeconds, durationSeconds: $0.durationSeconds,
                            pitch: $0.pitch, velocity: $0.velocity, voice: voice(for: $0, role: role))
        }
        let renderer = notes.withUnsafeBufferPointer {
            RemakeMIDIRenderer(notes: $0.baseAddress!, count: UInt($0.count), format: format)
        }
        guard let renderer else { throw AuditionError.unavailableSynth }
        let node = renderer.sourceNode
        midiNode = node
        engine.attach(node)
        engine.connect(node, to: engine.mainMixerNode, format: format)
        engine.prepare()
        try engine.start()
        return renderer
    }

    private func voice(for note: SMFNote, role: RemakeChip.Role) -> RemakeVoice {
        switch role {
        case .bass808: .subBass
        case .kickMIDI: .kick
        case .snareMIDI: .snare
        case .hihatMIDI: .hiHat
        case .percMIDI: .percussion
        case .allMIDI where note.channel == 9:
            switch note.pitch {
            case 35, 36: .kick
            case 37...40: .snare
            case 42, 44, 46: .hiHat
            default: .percussion
            }
        case .allMIDI where (32...39).contains(note.program): .subBass
        default: .piano
        }
    }

    private enum AuditionError: LocalizedError {
        case emptyWAV, emptyMIDI, unavailableSynth

        var errorDescription: String? {
            switch self {
            case .emptyWAV: "В WAV-файле нет аудиоданных."
            case .emptyMIDI: "В MIDI-файле нет нот."
            case .unavailableSynth: "Не удалось подготовить синтезатор."
            }
        }
    }
}
