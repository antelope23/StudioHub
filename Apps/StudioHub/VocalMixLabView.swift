import AppKit
import AVFAudio
import StudioMLBridge
import StudioPitchEditor
import StudioQuickHelp
import SwiftUI
import UniformTypeIdentifiers

private enum VoiceMode: String, CaseIterable {
    case conversion = "Voice Conversion"
    case choir = "Choir & Doubles (2–8 WAV)"
    case fineTune = "Few-Shot Fine-Tune"

    var quickHelpChoice: QuickHelpChoice<Self> {
        let tip: QuickHelpTip
        switch self {
        case .conversion: tip = .init("Меняет тембр исходной партии на выбранный голос.",
                                       "Сделайте исходный дубль сухим и возьмите референс без гармоний и реверба.")
        case .choir: tip = .init("Собирает несколько дублей или гармоний из одной партии.",
                                  "Экспортируйте сухие голоса и добавьте эффекты на общей шине в Logic.")
        case .fineTune: tip = .init("Подстраивает Seed-VC под голос по вашим дублям.",
                                     "Подберите 60–300 с чистых дублей одного исполнителя с разной подачей.")
        }
        return .init(rawValue, self, tip: tip)
    }
}

private struct VoiceEngineTerms: Decodable {
    let license: String
    let licenseTier: String

    var isCommercialSafe: Bool { licenseTier == "commercial_safe" }

    func badge(for engine: VoiceLabModel) -> String {
        let modelLicense: String
        let licenses = license.components(separatedBy: " AND ")
        switch engine {
        case .yingMusic where licenses.contains("CC-BY-NC-4.0"): modelLicense = "CC-BY-NC-4.0"
        case .soulX where licenses.contains("Apache-2.0"): modelLicense = "Apache-2.0"
        default: modelLicense = license
        }
        let tier = isCommercialSafe ? "Commercial Safe" : "Personal / Camp"
        return "\(tier) · \(modelLicense)"
    }

    private enum CodingKeys: String, CodingKey {
        case license
        case licenseTier = "license_tier"
    }

    static let models: [String: Self] = {
        struct Catalog: Decodable { let models: [String: VoiceEngineTerms] }
        guard let url = Bundle.main.resourceURL?.appending(path: "Worker/presets/models_voice_lab.json"),
              let data = try? Data(contentsOf: url),
              let catalog = try? JSONDecoder().decode(Catalog.self, from: data) else { return [:] }
        return catalog.models
    }()
}

struct VocalMixLabView: View {
    let model: StudioHubModel
    @State private var activeRecipe: VocalRecipe?

    @State private var sunoInput: URL?
    @State private var suno = SunoRescueOptions()
    @State private var lastSunoMode: SunoRescueMode?

    @State private var selectedVoiceMode = VoiceMode.conversion
    @State private var selectedVoiceModel = VoiceLabModel.yingMusic
    @State private var voiceReferences: [URL] = []
    @State private var voiceCheckpoints: [URL] = []
    @State private var trainingTakes: [URL] = []
    @State private var choir = VoiceLabChoirPreset.tightDoubles
    @State private var layers = 2
    @State private var voiceKeyOverride: KeyScaleSelection?
    @State private var postDSP = false
    @State private var dryExports = true

    @State private var alignmentLead: URL?
    @State private var backings: [URL] = []
    @State private var selectedAlignMode = VocalAlignMode.textless
    @State private var alignLanguage = VocalAlignLanguage.russian
    @State private var transcript = ""
    @State private var tightness = 85.0
    @State private var protectBreaths = true
    @State private var protectConsonants = true

    @State private var matcherInput: URL?
    @State private var matcherReference: URL?
    @State private var scope = StudioPresetScope.vocal

    @State private var creativeInput: URL?
    @State private var selectedCreativeOperation = CreativeAIOperation.vocalToBGM
    @State private var creativeKeyOverride: KeyScaleSelection?
    @State private var prompt = ""
    @State private var lyrics = ""
    @State private var samMode = SAMAudioMode.isolate

    private var lab: VocalMixLab { model.vocalMixLab }
    private var unavailable: Bool { model.ssdRoot == nil || lab.isBusy || model.stem.isBusy || model.isCleaningSSDCache }
    private var commercialOnly: Bool { model.commercialSafeOnly }
    private var activeBeatKey: PitchKey? {
        guard let name = model.beats.selectedBeat?.musicalKey,
              let key = PitchKey(beatFinderKey: name), key.workerName != nil else { return nil }
        return key
    }
    private var beatOrHUDKey: PitchKey? {
        if let activeBeatKey { return activeBeatKey }
        let capture = model.capture
        guard model.isHUDVisible, let name = capture.key else { return nil }
        if !capture.musicLocked {
            guard case .running = capture.status else { return nil }
        }
        return PitchKey(beatFinderKey: name)
    }
    private var voiceKey: KeyScaleSelection {
        voiceKeyOverride?.forInput(lab.voiceInput) ?? .chosen(activeBeatKey ?? .chromatic)
    }
    private var creativeKey: KeyScaleSelection {
        creativeKeyOverride?.forInput(creativeInput) ?? .chosen(activeBeatKey ?? .chromatic)
    }
    private var voiceDirectory: URL? { model.ssdRoot?.appending(path: "models/rvc_voices") }

    var body: some View {
        @Bindable var lab = lab
        VStack(spacing: 0) {
            VStack(alignment: .leading, spacing: 9) {
                recipes
                QuickHelpSegments("Tool", selection: $lab.tool, choices: VocalMixLab.Tool.allCases.map(\.quickHelpChoice))
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 18)
            .padding(.vertical, 10)
            .background(.bar)

            Divider()

            if lab.tool == .pitch {
                pitchEditor
            } else {
                Form {
                    Group {
                        switch lab.tool {
                        case .suno: sunoRescue
                        case .voice: voiceLab
                        case .align: autoAlign
                        case .matcher: mixMatcher
                        case .creative: creativeAI
                        case .pitch: EmptyView()
                        }
                    }
                    .disabled(lab.isBusy)
                    if let notice = lab.notices[lab.tool] { NoticeLabel(notice: notice) }
                    if let result = lab.results[lab.tool] { outputs(result) }
                }
                .formStyle(.grouped)
            }

            Divider()
            footer
        }
        .onChange(of: commercialOnly, initial: true) { _, _ in
            activeRecipe = nil
            enforceLicenseMode()
        }
        .onChange(of: lab.tool) { _, tool in
            if activeRecipe?.tool != tool { activeRecipe = nil }
        }
        .onChange(of: choir) { _, _ in
            if layers != layerCount { layers = layerCount }
        }
    }

    private var recipes: some View {
        VStack(alignment: .leading, spacing: 5) {
            Text("Рецепты в 1 клик")
                .font(.caption.weight(.medium))
                .foregroundStyle(.secondary)
            HStack(spacing: 6) {
                ForEach(VocalRecipe.allCases) { recipe in
                    Button { apply(recipe) } label: {
                        Text(recipe.rawValue).lineLimit(1).minimumScaleFactor(0.82)
                    }
                    .accessibilityAddTraits(activeRecipe == recipe && matches(recipe) ? .isSelected : [])
                    .quickHelp(recipe.summary, recipe.licenseHint(commercialOnly: commercialOnly) ?? recipe.inputHint)
                }
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
            .disabled(lab.isBusy)
            if let activeRecipe, let restriction = activeRecipe.licenseHint(commercialOnly: commercialOnly) {
                recipeMessage(restriction).foregroundStyle(.orange)
            } else if let activeRecipe, matches(activeRecipe) {
                recipeMessage(activeRecipe.inputHint).foregroundStyle(.secondary)
            }
        }
    }

    private func recipeMessage(_ text: String) -> some View {
        Text(text)
            .font(.callout)
            .lineLimit(1)
            .minimumScaleFactor(0.85)
    }

    private func matches(_ recipe: VocalRecipe) -> Bool {
        guard lab.tool == recipe.tool, recipe.licenseHint(commercialOnly: commercialOnly) == nil else { return false }
        switch recipe {
        case .suno: return sunoOptions.mode == .spectral && suno.deSand == .standard && !suno.sourceIsVocals
        case .choir: return voiceMode == .choir && choir == .folkCossack && layerCount == 6 && dryExports
        case .conversion: return voiceMode == .conversion && voiceModel == recommendedVoiceModel && postDSP
        case .align: return alignMode == .mms && alignLanguage == .russian && protectBreaths && protectConsonants
        case .matcher: return scope == .vocal
        }
    }

    private var recommendedVoiceModel: VoiceLabModel { commercialOnly ? .soulX : .yingMusic }

    private func apply(_ recipe: VocalRecipe) {
        guard !lab.isBusy else { return }
        activeRecipe = recipe
        lab.tool = recipe.tool
        guard recipe.licenseHint(commercialOnly: commercialOnly) == nil else { return }
        switch recipe {
        case .suno:
            suno = SunoRescueOptions(mode: .spectral, deSand: .standard)
        case .choir:
            selectedVoiceMode = .choir
            selectedVoiceModel = recommendedVoiceModel
            choir = .folkCossack
            layers = 6
            dryExports = true
        case .conversion:
            selectedVoiceMode = .conversion
            selectedVoiceModel = recommendedVoiceModel
            postDSP = true
        case .align:
            selectedAlignMode = .mms
            alignLanguage = .russian
            protectBreaths = true
            protectConsonants = true
        case .matcher:
            scope = .vocal
        }
    }

    private var sunoOptions: SunoRescueOptions {
        var options = suno
        if commercialOnly {
            options.mode = .dryRap
            options.deEffect = false
        }
        return options
    }

    private var sunoRescue: some View {
        let mode = sunoOptions.mode
        return Section("Suno Rescue") {
            LabFileRow("Source audio", url: sunoInput, types: [.audio], start: model.ssdRoot,
                       tip: .init("Выбирает запись для очистки.", "Начните с WAV одного припева или короткого сухого рэп-куплета.")) {
                sunoInput = $0
            }
            QuickHelpPicker("Mode", selection: Binding(get: { sunoOptions.mode }, set: { suno.mode = $0 }),
                            choices: (commercialOnly ? [.dryRap] : SunoRescueMode.allCases).map(\.quickHelpChoice))
            if mode == .dryRap {
                Label("MossFormer2 подходит только для рэпа и речи. Протяжное пение может вырезать.",
                      systemImage: "exclamationmark.triangle")
                    .font(.callout)
                    .foregroundStyle(.orange)
                QuickHelpPicker("Source content", selection: $suno.speechContent, choices: [
                    .init("Dry rap", .rap, tip: .init("Подбирает очистку для ритмичного рэп-вокала.",
                                                     "Проверьте резкие согласные и короткие окончания слов.")),
                    .init("Speech", .speech, tip: .init("Подбирает очистку для разговорного голоса.",
                                                        "Начните с фрагмента, где голос хорошо слышен на фоне шума."))
                ])
                Toggle("Restore high frequencies with UniverSR", isOn: $suno.enhanceSpeechBandwidth)
                    .quickHelp("Восстанавливает верхние частоты после очистки.",
                               "Включите, если голос потерял яркость, и проверьте шипящие на коротком кусочке.")
            } else {
                Toggle("Source is a separated vocal", isOn: $suno.sourceIsVocals)
                    .quickHelp("Пропускает отделение вокала от минуса.", "Включите для готовой акапеллы или вокальной шины.")
                Toggle("DeEffect", isOn: $suno.deEffect)
                    .quickHelp("Уменьшает остатки эха и дублей.", "Добавьте, если они слышны после очистки, и проверьте окончания слов.")
            }
            if mode == .spectral || (mode == .dryRap && suno.enhanceSpeechBandwidth) {
                LabeledContent("De-Sand") {
                    QuickHelpSegments("De-Sand", selection: $suno.deSand, choices: SunoDeSand.allCases.map(\.quickHelpChoice))
                }
            }
            if commercialOnly {
                Text("Suno Spectral Rescue and Dry Lead Extract use Personal / Camp models.")
                    .font(.callout).foregroundStyle(.secondary)
            }
            runButton("Run Rescue", enabled: sunoInput != nil) {
                guard let sunoInput else { return }
                let options = sunoOptions
                lastSunoMode = options.mode
                submit(sunoInput, .sunoRescue(options), .suno)
            }
            .quickHelp("Запускает выбранную цепочку очистки на SSD.",
                       "Сравните первые согласные и дыхание с исходником перед обработкой всего трека.")
        }
    }

    private var voiceMode: VoiceMode {
        commercialOnly && selectedVoiceMode == .fineTune ? .conversion : selectedVoiceMode
    }

    private var availableEngines: [VoiceLabModel] {
        if voiceMode == .fineTune { return [.seedVC] }
        return VoiceLabModel.allCases.filter { model in
            !commercialOnly || VoiceEngineTerms.models[model.rawValue]?.isCommercialSafe == true
        }
    }

    private var voiceModel: VoiceLabModel {
        let engines = availableEngines
        return engines.contains(selectedVoiceModel) ? selectedVoiceModel : engines.first ?? .soulX
    }

    private var layerRange: ClosedRange<Int> {
        switch choir {
        case .tightDoubles: 2...4
        case .wideHarmonies: 6...6
        case .gospel: 8...8
        case .folkCossack: 6...8
        }
    }

    private var layerCount: Int {
        min(max(layers, layerRange.lowerBound), layerRange.upperBound)
    }

    private var voiceSources: [VoiceLabSource] {
        if voiceModel == .rvc {
            return voiceCheckpoints.map { .rvcVoice(checkpoint: $0) }
        }
        return voiceReferences.map(VoiceLabSource.reference)
    }

    private var voiceLab: some View {
        @Bindable var lab = lab
        return Section("Voice & Choir Lab") {
            LabFileRow("Dry vocal WAV", url: lab.voiceInput, types: [.wav], start: model.ssdRoot,
                       tip: .init("Выбирает партию, которую нужно исполнить другим голосом.",
                                  "Возьмите один сухой дубль с чёткой интонацией и без бэков.")) { lab.voiceInput = $0 }
            QuickHelpPicker("Mode", selection: Binding(get: { voiceMode }, set: { mode in
                selectedVoiceMode = mode
                if mode == .fineTune { selectedVoiceModel = .seedVC }
            }), choices: (commercialOnly ? [.conversion, .choir] : VoiceMode.allCases).map(\.quickHelpChoice))
            if availableEngines.isEmpty {
                Text("No engine in the installed catalog matches this License Mode.")
                    .foregroundStyle(.secondary)
            } else {
                QuickHelpPicker("Engine", selection: Binding(get: { voiceModel }, set: { selectedVoiceModel = $0 }),
                                choices: availableEngines.map(\.quickHelpChoice))
                if let terms = VoiceEngineTerms.models[voiceModel.rawValue] {
                    LabeledContent("License") {
                        Text(terms.badge(for: voiceModel))
                            .font(.callout.weight(.medium))
                            .padding(.horizontal, 8)
                            .padding(.vertical, 3)
                            .background(.quaternary, in: .capsule)
                            .quickHelp("Показывает условия выбранного движка.",
                                       "Перед релизом сверьте условия весов, голоса и остальных стадий.", detail: terms.license)
                    }
                }
            }
            voiceSourcePicker
            if voiceMode == .choir {
                QuickHelpPicker("Choir preset", selection: $choir, choices: VoiceLabChoirPreset.allCases.map(\.quickHelpChoice))
                Picker("Voices", selection: Binding(get: { layerCount }, set: { layers = $0 })) {
                    ForEach(Array(layerRange), id: \.self) { Text("\($0)").tag($0) }
                }
                .quickHelp("Задаёт число партий в хоре.", "Начните с минимума для пресета. Добавляйте голоса, если нужно больше ширины.")
                KeyScalePicker(selection: Binding(get: { voiceKey }, set: { voiceKeyOverride = $0 }),
                               input: $lab.voiceInput, referenceKey: beatOrHUDKey)
            }
            if voiceMode == .fineTune {
                LabFileRow("Training WAVs", files: trainingTakes, types: [.wav], start: model.ssdRoot,
                           tip: .init("Загружает материал для адаптации Seed-VC.",
                                      "Соберите 60–300 с чистых сухих записей одного голоса.")) { trainingTakes = $0 }
                Text("Supply 60–300 seconds of dry takes for Seed-VC.")
                    .font(.callout).foregroundStyle(.secondary)
            }
            Toggle("Studio Post-DSP", isOn: $postDSP)
                .quickHelp("Применяет студийную обработку после смены тембра.",
                           "Включите для готового звучания, затем сравните с сухой партией на равной громкости.")
            Toggle("Export individual dry 48k WAVs", isOn: $dryExports)
                .quickHelp("Сохраняет отдельные сухие партии в WAV 48 кГц.",
                           "Оставьте включённым для сведения. В Logic разложите партии с одной точки старта.")
            runButton(voiceMode == .choir ? "Render Choir" : "Render Voice", enabled: voiceReady) {
                guard let input = lab.voiceInput, let voiceSource = voiceSources.first else { return }
                submit(input, .voiceLab(.init(
                    model: voiceModel, source: voiceSource,
                    additionalChoirVoices: voiceMode == .choir ? Array(voiceSources.dropFirst()) : [],
                    choirPreset: voiceMode == .choir ? choir : nil,
                    layerCount: voiceMode == .choir ? layerCount : nil,
                    key: voiceMode == .choir ? voiceKey.key.workerName : nil,
                    fewShotInputs: voiceMode == .fineTune ? trainingTakes : [],
                    applyStudioPostDSP: postDSP, exportIndividualDry: dryExports
                )), .voice)
            }
            .quickHelp("Рендерит новый тембр или партии хора.",
                       "Для гармоний сначала сверьте тональность с битом, затем проверьте каждую партию соло.")
        }
    }

    private var voiceSourcePicker: some View {
        let choirMode = voiceMode == .choir
        let rvc = voiceModel == .rvc
        let title: String
        switch (rvc, choirMode) {
        case (true, true): title = "SSD voice checkpoints"
        case (true, false): title = "SSD voice checkpoint"
        case (false, true): title = "Short reference WAVs"
        case (false, false): title = "Short reference WAV"
        }
        let types: [UTType] = rvc ? [UTType(filenameExtension: "pth") ?? .data] : [.wav]
        let start = rvc ? voiceDirectory : model.ssdRoot
        let files = rvc ? $voiceCheckpoints : $voiceReferences
        let selected = choirMode ? files.wrappedValue : Array(files.wrappedValue.prefix(1))
        let tip = rvc
            ? QuickHelpTip("Выбирает тембр из локального файла .pth.",
                           "Возьмите голос 48 кГц. Для хора можно добавить до \(layerCount) голосов.")
            : QuickHelpTip("Выбирает WAV, по которому модель перенесёт тембр.",
                           "Лучше 10–25 с сухого сольного голоса без реверба.")
        return Group {
            LabFileRow(title, files: selected, types: types, start: start, allowsMultiple: choirMode, tip: tip) {
                files.wrappedValue = $0
            }
            if !rvc { VoiceReferenceHint(files: selected) }
        }
    }

    private var voiceReady: Bool {
        lab.voiceInput != nil && !voiceSources.isEmpty && availableEngines.contains(voiceModel) &&
            (voiceMode != .choir || voiceSources.count <= layerCount) &&
            (voiceMode != .fineTune || !trainingTakes.isEmpty) &&
            (voiceMode != .choir || choir == .tightDoubles || voiceKey.key.workerName != nil)
    }

    private var alignMode: VocalAlignMode {
        commercialOnly && selectedAlignMode == .mms ? .textless : selectedAlignMode
    }

    private var autoAlign: some View {
        Section("Auto-Aligner") {
            LabFileRow("Lead WAV", url: alignmentLead, types: [.wav], start: model.ssdRoot,
                       tip: .init("Задаёт лид, по которому выравниваются дубли.",
                                  "Экспортируйте чистый лид и бэки с одной начальной позиции в Logic.")) { alignmentLead = $0 }
            LabFileRow("Backing WAVs", files: backings, types: [.wav], start: model.ssdRoot,
                       tip: .init("Добавляет дорожки, которые нужно подтянуть к лиду.",
                                  "Загрузите отдельные сухие дубли с теми же словами и общей точкой старта.")) { backings = $0 }
            QuickHelpPicker("Alignment mode", selection: Binding(get: { alignMode }, set: { selectedAlignMode = $0 }),
                            choices: (commercialOnly ? [.textless, .hubert] : VocalAlignMode.allCases).map(\.quickHelpChoice))
            if alignMode == .mms {
                LabeledContent("Language") {
                    QuickHelpSegments("Language", selection: $alignLanguage, choices: [
                        .init("Russian", .russian, tip: .init("Разбирает слова по правилам русского произношения.",
                                                             "Вставьте общий текст кириллицей, сохранив повторы.")),
                        .init("English", .english, tip: .init("Разбирает слова по правилам английского произношения.",
                                                             "Вставьте точные английские слова, которые звучат в дублях."))
                    ])
                }
            }
            if alignMode != .textless {
                TextField("Shared lyrics", text: $transcript, axis: .vertical)
                    .lineLimit(2...5)
                    .quickHelp("Даёт модели слова для поиска слогов и согласных.",
                               "Вставьте общие слова точно по записи, включая повторы.")
            }
            LabeledContent("Tightness") {
                Slider(value: $tightness, in: 0...100, step: 1).accessibilityLabel("Tightness")
                    .frame(minWidth: 170, maxWidth: 300)
                Text(tightness, format: .number.precision(.fractionLength(0)))
                    .monospacedDigit().foregroundStyle(.secondary).frame(minWidth: 26, alignment: .trailing)
            }
            .quickHelp("Задаёт, насколько плотно бэки следуют за лидом.",
                       "Начните с 85. Снизьте, если гармонии потеряли естественную ширину.")
            Toggle("Protect breaths", isOn: $protectBreaths)
                .quickHelp("Защищает вдохи при сдвиге дублей.", "Оставьте включённым, чтобы вдохи звучали естественно.")
            Toggle("Protect consonants", isOn: $protectConsonants)
                .quickHelp("Защищает согласные от деформации.", "Оставьте включённым для быстрых, резко артикулированных фраз.")
            runButton("Align Backings", enabled: alignmentLead != nil && !backings.isEmpty &&
                      (alignMode == .textless || !transcript.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)) {
                guard let alignmentLead, let firstBacking = backings.first else { return }
                submit(firstBacking, .vocalAlign(.init(
                    reference: alignmentLead, backings: Array(backings.dropFirst()), mode: alignMode,
                    language: alignLanguage, transcript: transcript, tightness: tightness,
                    protectBreaths: protectBreaths, protectConsonants: protectConsonants
                )), .align)
            }
            .quickHelp("Сохраняет выровненные бэки и карту сдвигов.",
                       "Сравните атаки и вдохи в паузах и верните WAV в Logic с исходной точки старта.")
        }
    }

    private var mixMatcher: some View {
        Section("Mix & Vocal Matcher") {
            QuickHelpPicker("Mode", selection: $scope, choices: StudioPresetScope.allCases.map(\.quickHelpChoice))
            LabFileRow(scope == .vocal ? "Dry vocal WAV" : "Dry mix WAV",
                       url: matcherInput, types: [.wav], start: model.ssdRoot,
                       tip: .init("Выбирает материал, к которому применится цепочка.",
                                  "Возьмите сухой лид или микс без финального лимитера.")) { matcherInput = $0 }
            LabFileRow("Reference WAV", url: matcherReference, types: [.wav], start: model.ssdRoot,
                       tip: .init("Задаёт целевое звучание для подгонки.",
                                  "Для вокала дайте сольную фразу с похожей подачей. Для микса сравните одинаковые части трека.")) {
                matcherReference = $0
            }
            runButton("Match Reference", enabled: matcherInput != nil && matcherReference != nil) {
                guard let matcherInput, let matcherReference else { return }
                submit(matcherInput, .mixMatcher(.init(reference: matcherReference, scope: scope)), .matcher)
            }
            .quickHelp("Рассчитывает цепочку и делает контрольный рендер.",
                       "Перед сохранением пресета сравните результат с референсом на равной громкости.")
        }
    }

    private var creativeOperation: CreativeAIOperation {
        commercialOnly ? .vocalToBGM : selectedCreativeOperation
    }

    private var creativeAI: some View {
        let generatesBGM = creativeOperation == .vocalToBGM
        let operations: [CreativeAIOperation] = commercialOnly ? [.vocalToBGM] : CreativeAIOperation.allCases
        return Section("Creative AI") {
            QuickHelpPicker("Operation", selection: Binding(
                get: { creativeOperation }, set: { selectedCreativeOperation = $0 }
            ), choices: operations.map(\.quickHelpChoice))
            LabFileRow(generatesBGM ? "Dry hook WAV" : "Source WAV",
                       url: creativeInput, types: [.wav], start: model.ssdRoot,
                       tip: generatesBGM
                           ? .init("Даёт ACE-Step вокал, под который он напишет минус.",
                                   "Загрузите до 30 с сухого припева с чётким ритмом.")
                           : .init("Выбирает запись, в которой SAM-Audio будет искать звук.",
                                   "Возьмите короткий фрагмент, где цель хорошо слышна.")) { creativeInput = $0 }
            TextField(generatesBGM ? "Style prompt" : "Sound to separate", text: $prompt, axis: .vertical)
                .lineLimit(2...4)
                .quickHelp(generatesBGM ? "Задаёт жанр и характер минуса." : "Описывает, какой звук нужно найти.",
                           generatesBGM ? "Попробуйте dark trap, sparse piano, deep 808."
                               : "Укажите один конкретный звук, например hand claps.")
            if generatesBGM {
                TextField("Lyrics (optional)", text: $lyrics, axis: .vertical).lineLimit(2...4)
                    .quickHelp("Передаёт слова хука в ACE-Step.", "Вставьте текст так, как он спет в WAV, с повторами.")
                LabeledContent("Beat Finder", value: model.beats.selectedBeat == nil
                               ? "No beat selected" : StudioReadout.bpm(model.beats.selectedBeat?.bpm))
                    .quickHelp("Показывает BPM, который получит генератор.",
                               "Выберите бит с нужным темпом в Beat Finder перед запуском.")
                KeyScalePicker(selection: Binding(get: { creativeKey }, set: { creativeKeyOverride = $0 }),
                               input: $creativeInput, referenceKey: beatOrHUDKey)
            } else {
                QuickHelpPicker("Output", selection: $samMode, choices: [
                    .init("Isolate sound", .isolate, tip: .init("Выдаёт отдельную дорожку выбранного звука.",
                                                               "Проверьте, остались ли в ней посторонние инструменты.")),
                    .init("Remove sound", .remove, tip: .init("Убирает выбранный звук из исходного микса.",
                                                             "Сверьте переходы, где удалённый звук перекрывался с вокалом или ударными."))
                ])
            }
            if generatesBGM {
                Label("16 GB RAM. Для ACE-Step 1.5 закройте Xcode и тяжёлые вкладки браузера.",
                      systemImage: "memorychip")
                    .font(.callout).foregroundStyle(.secondary)
            }
            runButton("Run Creative AI", enabled: creativeInput != nil &&
                      !prompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty) {
                guard let creativeInput else { return }
                let bgm = creativeOperation == .vocalToBGM
                submit(creativeInput, .creativeAI(.init(
                    operation: creativeOperation, prompt: prompt,
                    bpm: bgm ? model.beats.selectedBeat?.bpm : nil, key: bgm ? creativeKey.key.workerName : nil,
                    lyrics: bgm && !lyrics.isEmpty ? lyrics : nil, mode: bgm ? nil : samMode
                )), .creative)
            }
            .quickHelp("Запускает выбранную модель на SSD.",
                       "Начните с короткого WAV. При записи в DAW рендер встанет на паузу.")
        }
    }

    private var pitchEditor: some View {
        VStack(spacing: 0) {
            LabFileRow("Mono vocal WAV", url: lab.pitchSession?.document.sourceWAV,
                       types: [.wav], start: model.ssdRoot,
                       tip: .init("Загружает моно WAV и строит ноты для редактора.",
                                  "Экспортируйте один сухой дубль с минимальным фоновым шумом.")) { url in
                if let url { Task { await lab.openPitchTake(url, key: activeBeatKey ?? .chromatic) } }
            }
            .disabled(lab.pitchNotice?.isError == false || lab.isBusy)
            .padding(.horizontal, 18).padding(.vertical, 8)
            if let notice = lab.pitchNotice { NoticeLabel(notice: notice).padding(.horizontal, 18) }
            if let session = lab.pitchSession {
                PitchEditorView(session: session, ssdRoot: unavailable ? nil : model.ssdRoot,
                                commercialSafeOnly: commercialOnly, referenceKey: beatOrHUDKey,
                                onBouncePreparationChanged: model.pitchBouncePreparationChanged,
                                onNeuralBounce: model.renderPitchBounce)
                    .id(ObjectIdentifier(session))
            } else {
                ContentUnavailableView("Choose a mono vocal take", systemImage: "pianokeys")
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
            if let notice = lab.notices[.pitch] {
                NoticeLabel(notice: notice).padding(.horizontal, 18).padding(.vertical, 8)
            }
            if let result = lab.results[.pitch] {
                HStack {
                    Label("HQ bounce ready", systemImage: "checkmark.circle")
                    Spacer()
                    revealButton(result)
                }
                .padding(.horizontal, 18).padding(.vertical, 8)
            }
        }
    }

    @ViewBuilder private func outputs(_ result: WorkerV3Result) -> some View {
        let dryVoices = result.artifacts.filter { $0.role == "dry_voice" && $0.mediaType == .wav }.map(\.url)
        Section("Output") {
            ForEach(result.artifacts.filter { $0.role != "dry_voice" || dryVoices.count <= 1 }) { artifact in
                LabeledContent(artifact.url.lastPathComponent) {
                    Button("Reveal", systemImage: "folder") {
                        NSWorkspace.shared.activateFileViewerSelecting([artifact.url])
                    }
                    .labelStyle(.iconOnly)
                    .quickHelp("Показывает файл в Finder.", "Перетащите WAV в Logic с исходной точки старта.",
                               detail: artifact.url.lastPathComponent)
                }
            }
            if lab.tool == .suno, lastSunoMode == .dryLead,
               let lead = result.artifacts.first(where: { $0.role == "rescued_vocal" && $0.mediaType == .wav }) {
                Button("Send dry lead to Voice Lab", systemImage: "arrow.right.circle") {
                    lab.sendDryLeadToVoiceLab(lead.url)
                }
                .quickHelp("Подставляет очищенный лид как исходник Voice Lab.",
                           "Добавьте сухой сольный референс тембра перед рендером.")
            }
            if let preset = result.artifacts.first(where: { $0.role == "preset" && $0.mediaType == .json }) {
                let report = result.artifacts.first { $0.role == "fit_report" && $0.mediaType == .json }?.url
                MatcherPresetView(preset: preset.url, report: report, vocalStrip: model.vocalStrip)
            }
            if lab.tool == .voice && dryVoices.count > 1 {
                MultiStemAuditionView(player: lab.audition)
                    .task(id: dryVoices) {
                        do { try lab.audition.load(files: dryVoices) }
                        catch { lab.report(error.localizedDescription, for: .voice) }
                    }
            }
            revealButton(result)
        }
    }

    private func revealButton(_ result: WorkerV3Result) -> some View {
        Button("Reveal Output in Finder", systemImage: "folder") {
            NSWorkspace.shared.activateFileViewerSelecting([result.outputDirectory])
        }
        .quickHelp("Открывает папку результата на SSD.", "Импортируйте связанные WAV вместе, чтобы сохранить синхронность.")
    }

    private var footer: some View {
        HStack(spacing: 12) {
            Label(model.ssdTitle, systemImage: "externaldrive")
                .foregroundStyle(.secondary)
                .quickHelp("Показывает доступность SSD для рендера.", "Меняйте корень в Settings → Storage.")
            if let tool = lab.activeTool {
                Divider().frame(height: 14)
                VStack(alignment: .leading, spacing: 3) {
                    Text("\(tool.rawValue) · \(lab.phase.rawValue)")
                        .lineLimit(1)
                    if let download = lab.download {
                        if let total = download.totalBytes, total > 0 {
                            ProgressView(value: min(Double(download.downloadedBytes) / Double(total), 1))
                        } else {
                            ProgressView()
                        }
                    } else if let progress = lab.progress {
                        ProgressView(value: progress.fraction)
                            .accessibilityLabel(progress.modelName ?? progress.stage)
                    }
                }
                if let progress = lab.progress {
                    Text(progress.fraction, format: .percent.precision(.fractionLength(0)))
                        .monospacedDigit().foregroundStyle(.secondary)
                }
                Button("Cancel", role: .cancel, action: lab.cancel)
                    .disabled(lab.phase == .cancelling)
                    .quickHelp("Останавливает текущий рендер.", "Дождитесь окончания отмены перед повторным запуском.")
            } else {
                Spacer()
                if model.recordingActive {
                    Label("DAW recording", systemImage: "record.circle").foregroundStyle(.secondary)
                }
            }
        }
        .font(.callout)
        .padding(.horizontal, 18).padding(.vertical, 9)
        .background(.bar)
    }

    private func runButton(_ title: String, enabled: Bool, run: @escaping () -> Void) -> some View {
        Button(title, systemImage: "play.fill") {
            // End editing before the render disables the form and AppKit aborts it during layout.
            if let window = NSApp.keyWindow, window.firstResponder is NSTextView {
                window.makeFirstResponder(nil)
            }
            run()
        }
        .buttonStyle(.borderedProminent)
        .disabled(unavailable || !enabled)
    }

    private func submit(_ input: URL, _ operation: WorkerV3Operation, _ tool: VocalMixLab.Tool) {
        model.renderV3(.init(input: input, operation: operation, commercialSafeOnly: commercialOnly), tool: tool)
    }

    private func enforceLicenseMode() {
        if commercialOnly {
            if suno.mode != .dryRap || suno.deEffect { suno = sunoOptions }
            if selectedVoiceMode == .fineTune { selectedVoiceMode = voiceMode }
            if selectedAlignMode == .mms { selectedAlignMode = alignMode }
            if selectedCreativeOperation == .samAudio { selectedCreativeOperation = creativeOperation }
        }
        if selectedVoiceModel != voiceModel { selectedVoiceModel = voiceModel }
    }

}

struct LabFileRow: View {
    let title: String
    let files: [URL]
    let types: [UTType]
    let start: URL?
    let allowsMultiple: Bool
    let tip: QuickHelpTip
    let select: @MainActor ([URL]) -> Void

    init(_ title: String, url: URL?, types: [UTType], start: URL?, tip: QuickHelpTip,
         select: @escaping @MainActor (URL?) -> Void) {
        self.title = title
        self.files = url.map { [$0] } ?? []
        self.types = types
        self.start = start
        self.allowsMultiple = false
        self.tip = tip
        self.select = { select($0.first) }
    }

    init(_ title: String, files: [URL], types: [UTType], start: URL?, allowsMultiple: Bool = true, tip: QuickHelpTip,
         select: @escaping @MainActor ([URL]) -> Void) {
        self.title = title
        self.files = files
        self.types = types
        self.start = start
        self.allowsMultiple = allowsMultiple
        self.tip = tip
        self.select = select
    }

    var body: some View {
        LabeledContent(title) {
            Text(selectionLabel)
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .truncationMode(.middle)
            Button("Choose…", action: choose).accessibilityLabel("Choose \(title)")
        }
        .quickHelp(tip, detail: files.isEmpty ? nil : files.map(\.path).joined(separator: "\n"))
    }

    private var selectionLabel: String {
        switch files.count {
        case 0: "No file selected"
        case 1: files[0].lastPathComponent
        default: "\(files.count) files"
        }
    }

    private func choose() {
        let panel = NSOpenPanel()
        panel.title = title
        panel.directoryURL = files.first?.deletingLastPathComponent() ?? start
        panel.allowedContentTypes = types
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = allowsMultiple
        panel.begin { response in
            if response == .OK { select(panel.urls) }
        }
    }
}

private struct VoiceReferenceHint: View {
    let files: [URL]
    @State private var longReference: URL?
    @Environment(\.colorScheme) private var colorScheme

    private var warningColor: Color {
        colorScheme == .dark ? Color(red: 0.94, green: 0.79, blue: 0.48)
            : Color(red: 0.45, green: 0.32, blue: 0.07)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text("Лучше 10–25 с сухого сольного голоса без реверба.")
                .foregroundStyle(.secondary)
            if let longReference, files.contains(longReference) {
                Label("Референс длиннее 45 с. Лучше вырезать короткий чистый фрагмент.",
                      systemImage: "exclamationmark.triangle")
                    .foregroundStyle(warningColor)
                    .help(longReference.lastPathComponent)
            }
        }
        .font(.callout)
        .task(id: files) {
            longReference = nil
            let files = files
            let scan = Task.detached(priority: .utility) {
                files.first { url in
                    guard !Task.isCancelled, let file = try? AVAudioFile(forReading: url) else { return false }
                    let rate = file.fileFormat.sampleRate
                    return rate > 0 && Double(file.length) / rate > 45
                }
            }
            let result = await withTaskCancellationHandler { await scan.value } onCancel: { scan.cancel() }
            if !Task.isCancelled { longReference = result }
        }
    }
}
