import AudioToolbox
import AVFAudio
import Observation
import StudioDSPCore
import StudioQuickHelp
import SwiftUI
import UniformTypeIdentifiers

@MainActor @Observable
final class StudioAUv3 {
    // These IDs are read by StudioHubMeterAudioUnit when it prepares the emulation profiles.
    enum IRSlot: String, CaseIterable, Identifiable {
        case carCabin = "car-cabin"
        case iPhoneSpeaker = "iphone-speaker"
        case airPods = "airpods"
        case clubSub = "club-sub"
        case monoCube = "mono-cube"

        var id: String { rawValue }

        var title: String {
            switch self {
            case .carCabin: "Салон автомобиля"
            case .iPhoneSpeaker: "Динамик iPhone"
            case .airPods: "AirPods"
            case .clubSub: "Клубный сабвуфер"
            case .monoCube: "Моно-монитор"
            }
        }

        var quickHelpChoice: QuickHelpChoice<Self> {
            let advice: String
            switch self {
            case .carCabin: advice = "Загрузите отклик салона для проверки баса и разборчивости вокала."
            case .iPhoneSpeaker: advice = "Проверьте, как читаются лид и снейр на небольшом динамике телефона."
            case .airPods: advice = "Проверьте шипящие, панораму и громкость вокала в наушниках."
            case .clubSub: advice = "Сравните баланс бочки и 808 при клубной проверке низа."
            case .monoCube: advice = "Сверьте разборчивость и уровень лида на небольшом моно-мониторе."
            }
            return .init(title, self, tip: .init("Выбирает слот \(title) для своего WAV IR.", advice))
        }
    }

    enum ImportTarget: Sendable {
        case reference
        case impulseResponse(IRSlot)

        var contentTypes: [UTType] {
            switch self {
            case .reference: [.wav, .mp3] + [UTType(filenameExtension: "flac", conformingTo: .audio)].compactMap { $0 }
            case .impulseResponse: [.wav]
            }
        }
    }

    private enum Imported {
        case reference(StudioHubSharedStore.Reference)
        case impulseResponse(IRSlot)
    }

    private(set) var isRegistered: Bool?
    private(set) var references: [StudioHubSharedStore.Reference] = []
    private(set) var customIRs: Set<IRSlot> = []
    private(set) var storeNotice: StudioNotice?
    private var importTask: Task<Imported, any Error>?
    private(set) var isRefreshing = false

    var isImporting: Bool { importTask != nil }
    var isBusy: Bool { isImporting || isRefreshing }

    func refresh() async {
        guard !isBusy else { return }
        isRefreshing = true
        defer { isRefreshing = false }
        let snapshot = await Task.detached(priority: .utility) {
            var description = AudioComponentDescription(componentType: kAudioUnitType_Effect,
                                                        componentSubType: 0x5354484D, // STHM
                                                        componentManufacturer: 0x53544842, // STHB
                                                        componentFlags: 0, componentFlagsMask: 0)
            let registered = AudioComponentFindNext(nil, &description) != nil
            let contents = Result {
                let store = try StudioHubSharedStore()
                let slots = IRSlot.allCases.filter { (try? store.readImpulseResponse(id: $0.rawValue)) != nil }
                return (references: try store.references(), customIRs: Set(slots))
            }
            return (registered, contents)
        }.value
        isRegistered = snapshot.0
        switch snapshot.1 {
        case .success(let contents):
            references = contents.references
            customIRs = contents.customIRs
            storeNotice = nil
        case .failure(let error):
            references = []
            customIRs = []
            storeNotice = .init(text: "Не удалось прочитать библиотеку референсов AUv3.",
                                isError: true, details: error.localizedDescription)
        }
    }

    func importAudio(_ url: URL, as target: ImportTarget, name: String? = nil) async -> StudioNotice {
        guard !isBusy else { return StudioNotice(text: "Дождитесь завершения операции AUv3.", isError: true) }
        let task = Task.detached(priority: .utility) {
            let scoped = url.startAccessingSecurityScopedResource()
            defer { if scoped { url.stopAccessingSecurityScopedResource() } }
            try Task.checkCancellation()
            let store = try StudioHubSharedStore()
            switch target {
            case .reference:
                let title = name?.trimmingCharacters(in: .whitespacesAndNewlines)
                let filename = url.deletingPathExtension().lastPathComponent
                let reference = try store.importReference(name: title.flatMap { $0.isEmpty ? nil : $0 } ?? filename,
                                                          audioAt: url)
                return Imported.reference(reference)
            case .impulseResponse(let slot):
                let response = try Self.readImpulseResponse(url)
                try Task.checkCancellation()
                try store.writeImpulseResponse(response, id: slot.rawValue)
                return Imported.impulseResponse(slot)
            }
        }
        importTask = task
        defer { importTask = nil }
        do {
            let imported = try await task.value
            storeNotice = nil
            switch imported {
            case .reference(let reference):
                references.append(reference)
                references.sort { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
                return StudioNotice(text: "Референс \(reference.name) добавлен в AUv3.")
            case .impulseResponse(let slot):
                customIRs.insert(slot)
                return StudioNotice(text: "Загружен IR «\(slot.title)». Заново вставьте плагин в Logic.")
            }
        } catch {
            if let reason = error as? IRImportError {
                return StudioNotice(text: reason.localizedDescription, isError: true)
            }
            return .init(text: "Не удалось импортировать аудио в AUv3.", isError: true, details: error.localizedDescription)
        }
    }

    func cancelImportAndWait() async {
        let task = importTask
        task?.cancel()
        _ = await task?.result
    }

    private enum IRImportError: LocalizedError {
        case unsupportedFormat
        case tooLong

        var errorDescription: String? {
            switch self {
            case .unsupportedFormat: "Выберите доступный моно или стерео WAV с частотой от 8 до 384 кГц."
            case .tooLong: "Выберите импульсный отклик до 250 мс."
            }
        }
    }

    private nonisolated static func readImpulseResponse(_ url: URL) throws -> StudioHubSharedStore.ImpulseResponse {
        guard url.pathExtension.lowercased() == "wav" else { throw IRImportError.unsupportedFormat }
        let file = try AVAudioFile(forReading: url, commonFormat: .pcmFormatFloat32, interleaved: false)
        let format = file.processingFormat
        let length = file.length
        guard (1...2).contains(format.channelCount), let rate = UInt32(exactly: format.sampleRate),
              (8_000...384_000).contains(rate), length > 0 else { throw IRImportError.unsupportedFormat }
        // The convolution limit is 250 ms from the first sample to the last.
        guard length <= Int64(rate / 4) + 1 else { throw IRImportError.tooLong }
        guard let pcm = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(length)) else {
            throw IRImportError.unsupportedFormat
        }
        try file.read(into: pcm)
        guard pcm.frameLength == pcm.frameCapacity, let channels = pcm.floatChannelData else {
            throw CocoaError(.fileReadCorruptFile)
        }
        let count = Int(pcm.frameLength)
        let left = Array(UnsafeBufferPointer(start: channels[0], count: count))
        let right = format.channelCount == 2 ? Array(UnsafeBufferPointer(start: channels[1], count: count)) : nil
        return StudioHubSharedStore.ImpulseResponse(sampleRate: format.sampleRate, left: left, right: right)
    }
}

struct AUv3SettingsSection: View {
    let plugin: StudioAUv3
    @State private var slot = StudioAUv3.IRSlot.carCabin
    @State private var target = StudioAUv3.ImportTarget.reference
    @State private var choosingFile = false
    @State private var showingReferences = true
    @State private var notice: StudioNotice?

    var body: some View {
        Section("AUv3 Meter для Logic Pro") {
            HStack {
                registration
                Spacer()
                Button("Обновить статус", systemImage: "arrow.clockwise") {
                    notice = nil
                    Task { await plugin.refresh() }
                }
                .disabled(plugin.isBusy)
                .quickHelp("Проверяет, видит ли macOS StudioHub Meter.",
                           "После запуска подписанного StudioHub проверьте статус перед открытием Meter в Logic.")
            }

            if plugin.references.isEmpty, plugin.storeNotice == nil {
                Text("Нет референсов A/B").foregroundStyle(.secondary)
            } else if !plugin.references.isEmpty {
                DisclosureGroup(isExpanded: $showingReferences) {
                    ForEach(plugin.references) { reference in
                        LabeledContent {
                            Text(StudioReadout.level(reference.integratedLUFS, unit: "LUFS"))
                                .monospacedDigit()
                                .quickHelp("Показывает среднюю громкость всего референса.",
                                           "В Meter включите Loudness Match перед сравнением A/B.")
                        } label: {
                            Text(reference.name).lineLimit(1).truncationMode(.middle).help(reference.name)
                        }
                    }
                } label: {
                    Text("Референсы A/B (\(plugin.references.count))")
                        .quickHelp("Раскрывает библиотеку треков для сравнения в Meter.",
                                   "Добавьте референс с похожим жанром и плотностью аранжировки.")
                }
            }
            Button("Добавить референс…", systemImage: "plus") { choose(.reference) }
                .disabled(plugin.isBusy)
                .quickHelp("Копирует WAV, MP3 или FLAC в библиотеку A/B и измеряет его громкость.",
                           "Возьмите короткий эталонный отрывок, чтобы он помещался в буфер Meter.")

            QuickHelpPicker("Профиль IR", selection: $slot, choices: StudioAUv3.IRSlot.allCases.map(\.quickHelpChoice))
            Button(plugin.customIRs.contains(slot) ? "Заменить IR…" : "Импортировать IR из WAV…",
                   systemImage: "waveform.badge.plus") { choose(.impulseResponse(slot)) }
                .disabled(plugin.isBusy)
                .quickHelp("Загружает WAV-отклик в выбранный профиль Meter.",
                           "Возьмите моно или стерео WAV до 250 мс и заново вставьте Meter в Logic.")
            if plugin.isImporting { ProgressView("Импорт аудио…").controlSize(.small) }
            if let current = notice ?? plugin.storeNotice { NoticeLabel(notice: current) }
        }
        .task(id: plugin.isImporting) {
            if !plugin.isImporting { await plugin.refresh() }
        }
        .fileImporter(isPresented: $choosingFile, allowedContentTypes: target.contentTypes) { result in
            switch result {
            case .success(let url):
                let target = target
                Task { notice = await plugin.importAudio(url, as: target) }
            case .failure(let error as CocoaError) where error.code == .userCancelled: break
            case .failure(let error):
                notice = .init(text: "Не удалось открыть выбранный файл.", isError: true, details: error.localizedDescription)
            }
        }
    }

    private var registration: some View {
        let registered = plugin.isRegistered
        return Label(registered.map { $0 ? "Зарегистрирован в macOS" : "Ожидает регистрации" } ?? "Проверка регистрации…",
                     systemImage: registered == true ? "checkmark.circle" : "circle.dotted")
            .foregroundStyle(registered == true ? Color.green : Color.secondary)
            .quickHelp("Отображает регистрацию AUv3 Meter в macOS.",
                       "При сбое выберите StudioHub: Meter в Plug-In Manager и повторите проверку выбранного плагина.")
    }

    private func choose(_ target: StudioAUv3.ImportTarget) {
        self.target = target
        notice = nil
        choosingFile = true
    }
}
