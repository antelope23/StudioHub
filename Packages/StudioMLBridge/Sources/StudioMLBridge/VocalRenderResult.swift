import Foundation

/// A snapshot of the submitted inputs and verified outputs. Editing a form later
/// must never change which take is identified as the original.
public struct VocalRenderResult: Sendable {
    public struct File: Identifiable, Sendable {
        public let artifact: WorkerV3Artifact
        public let title: String
        public let original: URL?
        public var id: URL { artifact.url }
    }

    public let result: WorkerV3Result
    public let request: WorkerV3Request
    public let main: File
    public let layers: [File]
    public let documents: [File]

    public init(result: WorkerV3Result, request: WorkerV3Request) {
        self.result = result
        self.request = request
        let preferredRole: String
        var sources = [request.input]
        var isChoir = false
        switch request.operation {
        case .sunoRescue: preferredRole = "rescued_vocal"
        case .voiceLab(let options):
            preferredRole = "voice_mix"
            isChoir = options.choirPreset != nil
        case .vocalAlign(let options):
            preferredRole = "aligned_vocal"
            sources += options.backings
        case .mixMatcher: preferredRole = "mix_preview"
        case .creativeAI(let options): preferredRole = options.operation == .vocalToBGM ? "background_music" : "separated_audio"
        case .pitchEditor: preferredRole = "pitch_bounce"
        case .dawRemake: preferredRole = "remake_manifest"
        }

        // Aligner numbers outputs by input order. Other modules can publish
        // repeated roles (notably dry voices) in the same list as their mix.
        let aligned = result.artifacts.filter { $0.role == "aligned_vocal" }
            .sorted { $0.url.lastPathComponent.localizedStandardCompare($1.url.lastPathComponent) == .orderedAscending }
        var counts: [String: Int] = [:]
        let files = result.artifacts.map { artifact -> File in
            counts[artifact.role, default: 0] += 1
            let number = counts[artifact.role, default: 1]
            var original = artifact.mediaType == .wav ? request.input : nil
            let title: String
            switch artifact.role {
            case "rescued_vocal": title = "Очищенный вокал"
            case "vocals_backing": title = "Бэк-вокал"
            case "instrumental": title = "Инструментал"
            case "voice_mix": title = isChoir ? "Сведённый хор" : "Вокал с новым тембром"
            case "dry_voice": title = "Сухая партия \(number)"
            case "voice_layout": title = "Панорама и уровни партий"
            case "aligned_vocal":
                let index = aligned.firstIndex(of: artifact) ?? 0
                original = sources.indices.contains(index) ? sources[index] : nil
                title = "Выровненный бэк \(index + 1)" + (original.map { " · " + $0.deletingPathExtension().lastPathComponent } ?? "")
            case "warp_map": title = "Карта сдвигов · бэк \(number)"
            case "mix_preview": title = "Обработанный фрагмент"
            case "preset": title = "Пресет обработки AUv3"
            case "fit_report": title = "Отчёт подгонки"
            case "separated_audio": title = "Результат разделения"
            case "target_audio": title = "Выделенный звук"
            case "residual_audio": title = "Остаток микса"
            case "background_music": title = "Инструментал под вокал"
            case "pitch_bounce": title = "Вокал после коррекции"
            default:
                let kind = artifact.mediaType == .wav ? "Аудиодорожка" : "Данные обработки"
                title = "\(kind) · \(artifact.url.deletingPathExtension().lastPathComponent)"
            }
            return File(artifact: artifact, title: title, original: original)
        }
        let preferred = aligned.first?.url
        // WorkerV3Result validates that at least one artifact was published.
        let primary = files.first { $0.artifact.role == preferredRole && (preferred == nil || $0.id == preferred) }
            ?? files.first { $0.artifact.mediaType == .wav }
            ?? files.first { $0.artifact.role == "preset" }
            ?? files[0]
        main = primary
        layers = files.filter { $0.id != primary.id && $0.artifact.mediaType == .wav }
        documents = files.filter { $0.id != primary.id && $0.artifact.mediaType == .json }
    }
}

extension VocalRenderResult {
    /// Optional worker layout gives repeated dry_voice roles their musical names.
    public func voiceLayerTitles() -> [URL: String] {
        struct Layout: Decodable {
            struct Part: Decodable { let path: String; let name: String }
            let layers: [Part]
        }
        let voices = layers.filter { $0.artifact.role == "dry_voice" }
        var titles = Dictionary(uniqueKeysWithValues: voices.map { ($0.id, $0.title) })
        guard let layout = documents.first(where: { $0.artifact.role == "voice_layout" }),
              let size = try? layout.id.resourceValues(forKeys: [.fileSizeKey]).fileSize,
              size <= 1 << 20, let data = try? Data(contentsOf: layout.id),
              let parts = try? JSONDecoder().decode(Layout.self, from: data).layers else { return titles }
        let names = [
            "lead": "Сухой лид", "unison": "Унисон", "unison_L": "Унисон слева", "unison_R": "Унисон справа",
            "octave_low": "Нижняя октава", "octave_high": "Верхняя октава",
            "third_L": "Терция слева", "third_R": "Терция справа", "seventh": "Септима",
            "air_falsetto": "Воздушный фальцет", "fifth": "Квинта", "upper_choir": "Верхний голос",
            "bass_drone": "Басовый голос", "fifth_L": "Квинта слева", "fifth_R": "Квинта справа",
            "descant_L": "Дискант слева", "descant_R": "Дискант справа", "chest_unison": "Грудной унисон"
        ]
        for file in voices {
            if let part = parts.first(where: { $0.path == file.id.lastPathComponent }),
               let name = names[part.name] {
                titles[file.id] = name
            }
        }
        return titles
    }
}

extension VocalRenderResult {
    /// Returns the original-file diagnostic if only the processed audio could be loaded.
    /// Throws when the published audio itself cannot be auditioned.
    @MainActor public func prepareAudition(_ player: MultiStemAuditionPlayer) async throws -> String? {
        var diagnostic: String?
        if let original = main.original {
            do {
                var range: Range<Int64>?
                if request.operation.module == .mixMatcher {
                    let analysis = Task.detached(priority: .userInitiated) { try MatcherExcerpt.frames(in: original) }
                    range = try await withTaskCancellationHandler { try await analysis.value } onCancel: { analysis.cancel() }
                }
                try Task.checkCancellation()
                try player.loadComparison(original: original, result: main.id, originalFrames: range)
                return nil
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                diagnostic = "\(original.path)\n\(error.localizedDescription)"
            }
        }
        try Task.checkCancellation()
        try player.load(files: [main.id])
        return diagnostic
    }
}
