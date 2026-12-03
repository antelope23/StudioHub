import AppKit
import AVFAudio
import StudioMLBridge
import StudioPitchEditor
import StudioQuickHelp
import StudioRemakeUI
import SwiftUI
import UniformTypeIdentifiers

private enum VoiceMode: String, CaseIterable {
    case conversion = "Смена тембра"
    case choir = "Хор и даблы · 2–8 WAV"
    case fineTune = "Дообучение по дублям"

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

    @State private var creativeInput: URL?
    @State private var selectedCreativeOperation = CreativeAIOperation.vocalToBGM
    @State private var creativeKeyOverride: KeyScaleSelection?
    @State private var prompt = ""
    @State private var lyrics = ""
    @State private var samMode = SAMAudioMode.isolate

    private var lab: VocalMixLab { model.vocalMixLab }
    private var unavailable: Bool {
        let renderBusy = lab.tool == .pitch
            ? lab.isBusy || model.stem.isBusy || model.isRenderingRemake : model.renderInProgress
        return model.ssdRoot == nil || renderBusy || model.remake.isBuilding || model.isCleaningSSDCache
    }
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
        voiceKeyOverride?.forInput(lab.voiceInput) ?? .chosen(lab.voiceRemakeMetadata?.key ?? activeBeatKey ?? .chromatic)
    }
    private var creativeKey: KeyScaleSelection {
        creativeKeyOverride?.forInput(creativeInput) ?? .chosen(activeBeatKey ?? .chromatic)
    }
    private var voiceDirectory: URL? { model.ssdRoot?.appending(path: "models/rvc_voices") }

    var body: some View {
        @Bindable var lab = lab
        Group {
            if model.tab == .vocalMix {
                StudioWorkspace(sidebarLabel: "Инструменты Vocal & Mix Lab", selection: $lab.tool) {
                    recipesMenu
                } content: {
                    VStack(spacing: 0) {
                        if let recipe = activeRecipe, recipe.tool == lab.tool,
                           let restriction = recipe.licenseHint(commercialOnly: commercialOnly) {
                            HStack {
                                Label(restriction, systemImage: "exclamationmark.triangle")
                                Spacer()
                                Button("Снять рецепт") { activeRecipe = nil }
                            }
                                .font(.callout)
                                .foregroundStyle(.secondary)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .padding(.horizontal, 22)
                                .padding(.vertical, 9)
                                .background(.bar)
                            Divider()
                        }
                        if lab.tool == .pitch {
                            pitchEditor
                        } else {
                            ScrollViewReader { reader in
                                StudioWorkspaceForm {
                                    if let result = lab.results[lab.tool] {
                                        VocalResultView(render: result, model: model)
                                            .id(result.result.outputDirectory)
                                    }
                                    if let notice = lab.notices[lab.tool] { NoticeLabel(notice: notice) }
                                    recipeGuidance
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
                                }
                                .onChange(of: lab.results[lab.tool]?.result.outputDirectory) { _, output in
                                    if let output { reader.scrollTo(output, anchor: .top) }
                                }
                            }
                            .id(lab.tool)
                        }
                        Divider()
                        footer
                    }
                }
            }
        }
        .onChange(of: commercialOnly, initial: true) { previous, current in
            if previous != current { activeRecipe = nil }
            enforceLicenseMode()
        }
        .onChange(of: lab.tool) { _, tool in
            if activeRecipe?.tool != tool { activeRecipe = nil }
        }
        .onChange(of: lab.voiceRemakeMetadata) { _, _ in voiceKeyOverride = nil }
        .onChange(of: choir) { _, _ in
            if layers != layerCount { layers = layerCount }
        }
    }

    private var recipesMenu: some View {
        Menu("Рецепты") {
            ForEach(VocalRecipe.allCases) { recipe in
                Button { apply(recipe) } label: {
                    if activeRecipe == recipe && matches(recipe) {
                        Label(recipe.rawValue, systemImage: "checkmark")
                    } else if recipe.licenseHint(commercialOnly: commercialOnly) != nil {
                        Label(recipe.rawValue + " · Personal / Camp", systemImage: "lock")
                    } else {
                        Text(recipe.rawValue)
                    }
                }
                .help(recipe.licenseHint(commercialOnly: commercialOnly) ?? recipe.summary)
            }
        }
        .menuStyle(.borderedButton)
        .fixedSize()
        .disabled(lab.isBusy)
        .quickHelp("Применяет настройки для готового сценария.",
                   "Выберите рецепт и добавьте исходные файлы в открывшемся инструменте.")
    }

    @ViewBuilder private var recipeGuidance: some View {
        if let recipe = activeRecipe, matches(recipe), !hasRecipeInputs(recipe) {
            Section {
                VStack(alignment: .leading, spacing: 4) {
                    Text(recipe.rawValue).font(.callout.weight(.semibold))
                    Text(recipe.inputHint).font(.callout).foregroundStyle(.secondary)
                }
                .quickHelp(recipe.summary, recipe.inputHint)
            }
        }
    }

    private func hasRecipeInputs(_ recipe: VocalRecipe) -> Bool {
        switch recipe {
        case .suno: lab.sunoInput != nil
        case .choir, .conversion: voiceReady
        case .align: alignmentReady
        case .matcher: matcherInput != nil && lab.matcherReference != nil
        }
    }

    private func matches(_ recipe: VocalRecipe) -> Bool {
        guard lab.tool == recipe.tool, recipe.licenseHint(commercialOnly: commercialOnly) == nil else { return false }
        switch recipe {
        case .suno: return sunoOptions.mode == .spectral && sunoOptions.deSand == .standard && !sunoOptions.sourceIsVocals
        case .choir: return voiceMode == .choir && choir == .folkCossack && layerCount == 6 && dryExports
        case .conversion: return voiceMode == .conversion && voiceModel == recommendedVoiceModel && postDSP
        case .align: return alignMode == .mms && alignLanguage == .russian && protectBreaths && protectConsonants
        case .matcher: return lab.matcherScope == .vocal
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
            lab.sunoSettings = SunoRescueOptions(mode: .spectral, deSand: .standard)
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
            lab.matcherScope = .vocal
        }
    }

    private var sunoOptions: SunoRescueOptions {
        var options = lab.sunoSettings
        if commercialOnly {
            options.mode = .dryRap
            options.deEffect = false
        }
        return options
    }

    private var sunoRescue: some View {
        @Bindable var lab = lab
        let mode = sunoOptions.mode
        return Section {
            LabFileRow("Исходное аудио", url: lab.sunoInput, types: [.audio], start: model.ssdRoot,
                       tip: .init("Выбирает запись для очистки.", "Начните с WAV одного припева или короткого сухого рэп-куплета.")) {
                lab.sunoInput = $0
            }
            if let metadata = lab.sunoRemakeMetadata {
                LabeledContent("DAW Remake", value: metadata.readout)
            }
            QuickHelpPicker("Режим", selection: Binding(get: { sunoOptions.mode }, set: { lab.sunoSettings.mode = $0 }),
                            choices: (commercialOnly ? [.dryRap] : SunoRescueMode.allCases).map(\.quickHelpChoice))
            if mode == .dryRap {
                Label("MossFormer2 подходит только для рэпа и речи. Протяжное пение может вырезать.",
                      systemImage: "exclamationmark.triangle")
                    .font(.callout)
                    .foregroundStyle(.orange)
                QuickHelpPicker("Материал", selection: $lab.sunoSettings.speechContent, choices: [
                    .init("Сухой рэп-вокал", .rap, tip: .init("Подбирает очистку для ритмичного рэп-вокала.",
                                                     "Проверьте резкие согласные и короткие окончания слов.")),
                    .init("Речь", .speech, tip: .init("Подбирает очистку для разговорного голоса.",
                                                        "Начните с фрагмента, где голос хорошо слышен на фоне шума."))
                ])
                Toggle("Восстановить верх · UniverSR", isOn: $lab.sunoSettings.enhanceSpeechBandwidth)
                    .quickHelp("Восстанавливает верхние частоты после очистки.",
                               "Включите, если голос потерял яркость, и проверьте шипящие на коротком кусочке.")
            } else {
                Toggle("Исходник уже отделён от минуса", isOn: $lab.sunoSettings.sourceIsVocals)
                    .quickHelp("Пропускает отделение вокала от минуса.", "Включите для готовой акапеллы или вокальной шины.")
                Toggle("DeEffect", isOn: $lab.sunoSettings.deEffect)
                    .quickHelp("Уменьшает остатки эха и дублей.", "Добавьте, если они слышны после очистки, и проверьте окончания слов.")
            }
            if mode == .spectral || (mode == .dryRap && sunoOptions.enhanceSpeechBandwidth) {
                LabeledContent("De-Sand") {
                    QuickHelpSegments("De-Sand", selection: $lab.sunoSettings.deSand, choices: SunoDeSand.allCases.map(\.quickHelpChoice))
                }
            }
            if commercialOnly {
                Text("Для спектрального восстановления и выделения лида выберите Personal / Camp.")
                    .font(.callout).foregroundStyle(.secondary)
            }
            runButton("Запустить очистку", enabled: lab.sunoInput != nil) {
                guard let sunoInput = lab.sunoInput else { return }
                let options = sunoOptions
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
        return Section {
            LabFileRow("Сухой вокал · WAV", url: lab.voiceInput, types: [.wav], start: model.ssdRoot,
                       tip: .init("Выбирает партию, которую нужно исполнить другим голосом.",
                                  "Возьмите один сухой дубль с чёткой интонацией и без бэков.")) { lab.voiceInput = $0 }
            if let metadata = lab.voiceRemakeMetadata {
                LabeledContent("DAW Remake", value: metadata.readout)
            }
            QuickHelpPicker("Режим", selection: Binding(get: { voiceMode }, set: { mode in
                selectedVoiceMode = mode
                if mode == .fineTune { selectedVoiceModel = .seedVC }
            }), choices: (commercialOnly ? [.conversion, .choir] : VoiceMode.allCases).map(\.quickHelpChoice))
            if availableEngines.isEmpty {
                Text("В каталоге нет моделей для этого режима лицензирования.")
                    .foregroundStyle(.secondary)
            } else {
                QuickHelpPicker("Модель", selection: Binding(get: { voiceModel }, set: { selectedVoiceModel = $0 }),
                                choices: availableEngines.map(\.quickHelpChoice))
                if let terms = VoiceEngineTerms.models[voiceModel.rawValue] {
                    LabeledContent("Лицензия") {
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
                QuickHelpPicker("Пресет хора", selection: $choir, choices: VoiceLabChoirPreset.allCases.map(\.quickHelpChoice))
                Picker("Число партий", selection: Binding(get: { layerCount }, set: { layers = $0 })) {
                    ForEach(Array(layerRange), id: \.self) { Text("\($0)").tag($0) }
                }
                .quickHelp("Задаёт число партий в хоре.", "Начните с минимума для пресета. Добавляйте голоса, если нужно больше ширины.")
                KeyScalePicker(selection: Binding(get: { voiceKey }, set: { voiceKeyOverride = $0 }),
                               input: $lab.voiceInput, referenceKey: beatOrHUDKey, noKeyLabel: "Без тональности")
            }
            if voiceMode == .fineTune {
                LabFileRow("Дубли для обучения · WAV", files: trainingTakes, types: [.wav], start: model.ssdRoot,
                           tip: .init("Загружает материал для адаптации Seed-VC.",
                                      "Соберите 60–300 с чистых сухих записей одного голоса.")) { trainingTakes = $0 }
                Text("Для Seed-VC подготовьте 60–300 с сухих дублей.")
                    .font(.callout).foregroundStyle(.secondary)
            }
            Toggle("Обработка Studio Post-DSP", isOn: $postDSP)
                .quickHelp("Применяет студийную обработку после смены тембра.",
                           "Включите для готового звучания, затем сравните с сухой партией на равной громкости.")
            Toggle("Экспортировать сухие партии · WAV 48 кГц", isOn: $dryExports)
                .quickHelp("Сохраняет отдельные сухие партии в WAV 48 кГц.",
                           "Оставьте включённым для сведения. В Logic разложите партии с одной точки старта.")
            runButton(voiceMode == .choir ? "Рендер хора" : "Рендер голоса", enabled: voiceReady) {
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
        case (true, true): title = "Модели голосов на SSD"
        case (true, false): title = "Модель голоса на SSD"
        case (false, true): title = "Референсы тембра · WAV"
        case (false, false): title = "Референс тембра · WAV"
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

    private var alignmentReady: Bool {
        alignmentLead != nil && !backings.isEmpty &&
            (alignMode == .textless || !transcript.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
    }

    private var autoAlign: some View {
        Section {
            LabFileRow("Лид · WAV", url: alignmentLead, types: [.wav], start: model.ssdRoot,
                       tip: .init("Задаёт лид, по которому выравниваются дубли.",
                                  "Экспортируйте чистый лид и бэки с одной начальной позиции в Logic.")) { url in
                if alignmentLead != url { lab.clearResult(for: .align); alignmentLead = url }
            }
            LabFileRow("Бэки · WAV", files: backings, types: [.wav], start: model.ssdRoot,
                       tip: .init("Добавляет дорожки, которые нужно подтянуть к лиду.",
                                  "Загрузите отдельные сухие дубли с теми же словами и общей точкой старта.")) { files in
                if backings != files { lab.clearResult(for: .align); backings = files }
            }
            QuickHelpPicker("Режим выравнивания", selection: Binding(get: { alignMode }, set: { selectedAlignMode = $0 }),
                            choices: (commercialOnly ? [.textless, .hubert] : VocalAlignMode.allCases).map(\.quickHelpChoice))
            if alignMode == .mms {
                LabeledContent("Язык") {
                    QuickHelpSegments("Язык", selection: $alignLanguage, choices: [
                        .init("Русский", .russian, tip: .init("Разбирает слова по правилам русского произношения.",
                                                             "Вставьте общий текст кириллицей, сохранив повторы.")),
                        .init("Английский", .english, tip: .init("Разбирает слова по правилам английского произношения.",
                                                             "Вставьте точные английские слова, которые звучат в дублях."))
                    ])
                }
            }
            if alignMode != .textless {
                TextField("Общий текст лида и бэков", text: $transcript, axis: .vertical)
                    .lineLimit(2...5)
                    .quickHelp("Даёт модели слова для поиска слогов и согласных.",
                               "Вставьте общие слова точно по записи, включая повторы.")
            }
            LabeledContent("Плотность выравнивания") {
                Slider(value: $tightness, in: 0...100, step: 1).accessibilityLabel("Плотность выравнивания")
                    .frame(minWidth: 170, maxWidth: 300)
                Text(tightness, format: .number.precision(.fractionLength(0)))
                    .monospacedDigit().foregroundStyle(.secondary).frame(minWidth: 26, alignment: .trailing)
            }
            .quickHelp("Задаёт, насколько плотно бэки следуют за лидом.",
                       "Начните с 85. Снизьте, если гармонии потеряли естественную ширину.")
            Toggle("Сохранять вдохи", isOn: $protectBreaths)
                .quickHelp("Защищает вдохи при сдвиге дублей.", "Оставьте включённым, чтобы вдохи звучали естественно.")
            Toggle("Сохранять согласные", isOn: $protectConsonants)
                .quickHelp("Защищает согласные от деформации.", "Оставьте включённым для быстрых, резко артикулированных фраз.")
            runButton("Выровнять бэки", enabled: alignmentReady) {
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
        @Bindable var lab = lab
        let scope = lab.matcherScope
        return Section {
            QuickHelpPicker("Режим", selection: $lab.matcherScope, choices: StudioPresetScope.allCases.map(\.quickHelpChoice))
            LabFileRow(scope == .vocal ? "Сухой вокал · WAV" : "Сухой микс · WAV",
                       url: matcherInput, types: [.wav], start: model.ssdRoot,
                       tip: .init("Выбирает материал, к которому применится цепочка.",
                                  "Возьмите сухой лид или микс без финального лимитера.")) { url in
                if matcherInput != url { lab.clearResult(for: .matcher); matcherInput = url }
            }
            LabFileRow("Аудиореференс", url: lab.matcherReference, types: [.audio], start: model.ssdRoot,
                       tip: .init("Задаёт целевое звучание для подгонки.",
                                  "Для вокала дайте сольную фразу с похожей подачей. Для микса сравните одинаковые части трека.")) {
                lab.matcherReference = $0
            }
            runButton("Подобрать обработку", enabled: matcherInput != nil && lab.matcherReference != nil) {
                guard let matcherInput, let matcherReference = lab.matcherReference else { return }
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
        return Section {
            QuickHelpPicker("Операция", selection: Binding(
                get: { creativeOperation }, set: { selectedCreativeOperation = $0 }
            ), choices: operations.map(\.quickHelpChoice))
            LabFileRow(generatesBGM ? "Сухой хук · WAV" : "Исходник · WAV",
                       url: creativeInput, types: [.wav], start: model.ssdRoot,
                       tip: generatesBGM
                           ? .init("Даёт ACE-Step вокал, под который он напишет минус.",
                                   "Загрузите до 30 с сухого припева с чётким ритмом.")
                           : .init("Выбирает запись, в которой SAM-Audio будет искать звук.",
                                   "Возьмите короткий фрагмент, где цель хорошо слышна.")) { creativeInput = $0 }
            TextField(generatesBGM ? "Описание стиля" : "Описание звука", text: $prompt, axis: .vertical)
                .lineLimit(2...4)
                .quickHelp(generatesBGM ? "Задаёт жанр и характер минуса." : "Описывает, какой звук нужно найти.",
                           generatesBGM ? "Попробуйте dark trap, sparse piano, deep 808."
                               : "Укажите один конкретный звук, например hand claps.")
            if generatesBGM {
                TextField("Слова хука (необязательно)", text: $lyrics, axis: .vertical).lineLimit(2...4)
                    .quickHelp("Передаёт слова хука в ACE-Step.", "Вставьте текст так, как он спет в WAV, с повторами.")
                LabeledContent("Beat Finder", value: model.beats.selectedBeat == nil
                               ? "Бит не выбран" : StudioReadout.bpm(model.beats.selectedBeat?.bpm))
                    .quickHelp("Показывает BPM, который получит генератор.",
                               "Выберите бит с нужным темпом в Beat Finder перед запуском.")
                KeyScalePicker(selection: Binding(get: { creativeKey }, set: { creativeKeyOverride = $0 }),
                               input: $creativeInput, referenceKey: beatOrHUDKey, noKeyLabel: "Без тональности")
            } else {
                QuickHelpPicker("Результат", selection: $samMode, choices: [
                    .init("Выделить звук", .isolate, tip: .init("Выдаёт отдельную дорожку выбранного звука.",
                                                               "Проверьте, остались ли в ней посторонние инструменты.")),
                    .init("Убрать звук", .remove, tip: .init("Убирает выбранный звук из исходного микса.",
                                                             "Сверьте переходы, где удалённый звук перекрывался с вокалом или ударными."))
                ])
            }
            if generatesBGM {
                Label("Для ACE-Step 1.5 на Mac с 16 ГБ памяти закройте ресурсоёмкие приложения.",
                      systemImage: "memorychip")
                    .font(.callout).foregroundStyle(.secondary)
            }
            runButton("Запустить обработку", enabled: creativeInput != nil &&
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
            LabFileRow("Монофайл вокала · WAV", url: lab.pitchSession?.document.sourceWAV,
                       types: [.wav], start: model.ssdRoot,
                       tip: .init("Загружает моно WAV и строит ноты для редактора.",
                                  "Экспортируйте один сухой дубль с минимальным фоновым шумом.")) { url in
                if let url { Task { await lab.openPitchTake(url, key: activeBeatKey ?? .chromatic) } }
            }
            .disabled(lab.pitchNotice?.isError == false || lab.isBusy)
            .padding(.horizontal, 22).padding(.vertical, 10)
            if let notice = lab.pitchNotice { NoticeLabel(notice: notice).padding(.horizontal, 22) }
            if let session = lab.pitchSession {
                PitchEditorView(session: session, ssdRoot: unavailable ? nil : model.ssdRoot,
                                commercialSafeOnly: commercialOnly, referenceKey: beatOrHUDKey,
                                onBouncePreparationChanged: model.pitchBouncePreparationChanged,
                                onNeuralBounce: model.renderPitchBounce)
                    .id(ObjectIdentifier(session))
            } else {
                ContentUnavailableView("Выберите монофайл вокала", systemImage: "pianokeys")
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
            if let notice = lab.notices[.pitch] {
                NoticeLabel(notice: notice).padding(.horizontal, 22).padding(.vertical, 8)
            }
            if let result = lab.results[.pitch] {
                HStack {
                    Label("Баунс HQ готов", systemImage: "checkmark.circle")
                    Spacer()
                    Button("В Finder", systemImage: "folder") {
                        NSWorkspace.shared.activateFileViewerSelecting([result.main.id])
                    }
                }
                .padding(.horizontal, 22).padding(.vertical, 8)
            }
        }
    }

    private var footer: some View {
        HStack(spacing: 12) {
            Label(model.ssdTitle, systemImage: model.ssdRoot == nil ? "externaldrive.badge.xmark" : "externaldrive")
                .foregroundStyle(.secondary)
                .quickHelp("Показывает доступность SSD для рендера.", "Папку StudioHub можно изменить в Settings → Хранилище.")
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
                Button("Отменить", role: .cancel, action: lab.cancel)
                    .disabled(lab.phase == .cancelling || lab.phase == .finishing)
                    .quickHelp("Останавливает текущий рендер.", "Дождитесь окончания отмены перед повторным запуском.")
            } else {
                Spacer()
                if model.recordingActive {
                    Label("Запись в DAW", systemImage: "record.circle").foregroundStyle(.secondary)
                }
            }
        }
        .font(.callout)
        .padding(.horizontal, 22).padding(.vertical, 9)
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
        .disabled(unavailable || !enabled || activeRecipe?.licenseHint(commercialOnly: commercialOnly) != nil)
    }

    private func submit(_ input: URL, _ operation: WorkerV3Operation, _ tool: VocalMixLab.Tool) {
        model.renderV3(.init(input: input, operation: operation, commercialSafeOnly: commercialOnly), tool: tool)
    }

    private func enforceLicenseMode() {
        if commercialOnly {
            if lab.sunoSettings.mode != .dryRap || lab.sunoSettings.deEffect { lab.sunoSettings = sunoOptions }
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
            Button("Выбрать…", action: choose).accessibilityLabel("Выбрать файл · \(title)")
        }
        .quickHelp(tip, detail: files.isEmpty ? nil : files.map(\.path).joined(separator: "\n"))
    }

    private var selectionLabel: String {
        switch files.count {
        case 0: "Файл не выбран"
        case 1: files[0].lastPathComponent
        default: "Файлов выбрано: \(files.count)"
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

private struct VocalResultView: View {
    let render: VocalRenderResult
    let model: StudioHubModel

    @State private var player = MultiStemAuditionPlayer()
    @State private var mixer = MultiStemAuditionPlayer()
    @State private var layerTitles: [URL: String] = [:]
    @State private var loadNotice: StudioNotice?
    @State private var playbackError: String?
    @State private var scrub: TimeInterval?
    @State private var showsLayers = true
    @State private var mixerExpanded = false
    @State private var mixerError: String?

    private var main: VocalRenderResult.File { render.main }
    private var dryLayers: [URL] { render.layers.filter { $0.artifact.role == "dry_voice" }.map(\.id) }
    private var isMatcher: Bool { render.request.operation.module == .mixMatcher }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Главный результат").font(.headline).foregroundStyle(.secondary)
            HStack(alignment: .center) {
                fileLabel(main, primary: true)
                Spacer(minLength: 8)
                finderButton(main)
            }
            if main.artifact.mediaType == .wav {
                transport
                if player.stems.isEmpty && loadNotice == nil {
                    HStack {
                        ProgressView().controlSize(.small)
                        Text("Готовим прослушивание и сравнение…").foregroundStyle(.secondary)
                    }
                    .font(.caption)
                }
                if let original = main.original {
                    Text("Оригинал · " + original.lastPathComponent)
                        .font(.caption).foregroundStyle(.secondary)
                        .lineLimit(1).truncationMode(.middle).help(original.path)
                }
                if let loadNotice { NoticeLabel(notice: loadNotice) }
                if let playbackError { StudioIssueView("Не удалось воспроизвести аудио.", details: playbackError) }
            }
            if case .sunoRescue(let options) = render.request.operation, options.mode == .dryLead,
               main.artifact.role == "rescued_vocal" {
                Button("Открыть лид в Voice & Choir Lab", systemImage: "arrow.right.circle") {
                    model.vocalMixLab.sendDryLeadToVoiceLab(main.id)
                }
            }
            if !render.layers.isEmpty {
                Divider()
                DisclosureGroup("Дополнительные стемы / слои · \(render.layers.count)", isExpanded: $showsLayers) {
                    VStack(alignment: .leading, spacing: 8) {
                        ForEach(render.layers) { file in fileRow(file) }
                        if dryLayers.count > 1 { layerMixer }
                    }
                    .padding(.top, 6)
                }
            }
            if let preset = render.result.artifacts.first(where: { $0.role == "preset" && $0.mediaType == .json }) {
                MatcherPresetView(preset: preset.url, report: render.documents.first { $0.artifact.role == "fit_report" }?.id,
                                  vocalStrip: model.vocalStrip)
            }
            if !render.documents.isEmpty {
                DisclosureGroup("Пресеты и данные обработки · \(render.documents.count)") {
                    ForEach(render.documents) { file in fileRow(file) }
                }
            }
        }
        .padding(.vertical, 8)
        .disclosureGroupStyle(ResultDisclosureStyle())
        .onChange(of: showsLayers) { _, visible in
            if !visible {
                mixerExpanded = false
                mixer.unload()
            }
        }
        .task {
            await preparePlayback()
            guard !Task.isCancelled else { return }
            let render = render
            let titles = await Task.detached(priority: .utility) { render.voiceLayerTitles() }.value
            if !Task.isCancelled { layerTitles = titles }
        }
        .onDisappear {
            mixerExpanded = false
            player.unload()
            mixer.unload()
        }
    }

    private func fileLabel(_ file: VocalRenderResult.File, primary: Bool = false) -> some View {
        Button { reveal(file) } label: {
            HStack(spacing: 10) {
                Image(systemName: file.artifact.mediaType == .wav ? "waveform" : "doc.text")
                    .foregroundStyle(Color.accentColor)
                VStack(alignment: .leading, spacing: 3) {
                    Text(layerTitles[file.id] ?? file.title)
                        .font(primary ? .title3.weight(.semibold) : .body)
                    Text(file.id.lastPathComponent)
                        .font(.caption).foregroundStyle(.secondary)
                        .lineLimit(1).truncationMode(.middle)
                    if primary && file.artifact.mediaType == .wav {
                        Label("Перетащите в Logic или FL Studio", systemImage: "hand.draw")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .dawFileDrag(file.id) { reveal(file) }
        .accessibilityHint("Показать в Finder. Файл можно перетащить в DAW.")
        .quickHelp("Файл результата на SSD.", "Перетащите его в Logic или FL Studio.", detail: file.id.path)
    }

    private func fileRow(_ file: VocalRenderResult.File) -> some View {
        HStack {
            fileLabel(file)
            Spacer()
            finderButton(file)
        }
    }

    private func reveal(_ file: VocalRenderResult.File) {
        NSWorkspace.shared.activateFileViewerSelecting([file.id])
    }

    private func finderButton(_ file: VocalRenderResult.File) -> some View {
        Button("В Finder", systemImage: "folder") { reveal(file) }
            .accessibilityLabel("В Finder · \(file.title)")
    }

    private var transport: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 12) {
                Button(player.isPlaying ? "Пауза" : "Слушать", systemImage: player.isPlaying ? "pause.fill" : "play.fill") {
                    if player.isPlaying { player.pause() } else { startPlayback() }
                }
                .buttonStyle(.borderedProminent)
                .disabled(player.stems.isEmpty)
                if let original = main.original, player.stems.count == 2 {
                    Picker("A/B с оригиналом", selection: Binding(
                        get: { player.stems.first(where: \.isSoloed)?.id ?? main.id },
                        set: { choice in
                            player.soloOnly(choice)
                            startPlayback()
                        }
                    )) {
                        Text("Оригинал").tag(original)
                        Text("После обработки").tag(main.id)
                    }
                    .pickerStyle(.segmented)
                    .fixedSize()
                    .quickHelp("Переключает оригинал и результат в той же точке записи.",
                               isMatcher ? "Сравнивайте обработанный фрагмент с тем же отрывком исходника."
                                         : "Слушайте одну и ту же фразу, переключая A/B на ходу.")
                }
            }
            if player.duration > 0 {
                HStack {
                    Text(time(scrub ?? player.position))
                    Slider(value: Binding(get: { scrub ?? player.position }, set: { value in
                        if scrub != nil { scrub = value } else { seek(value) }
                    }), in: 0...player.duration, onEditingChanged: { editing in
                        if editing { scrub = player.position }
                        else if let value = scrub { scrub = nil; seek(value) }
                    })
                    .accessibilityLabel("Позиция прослушивания")
                    Text(time(player.duration))
                }
                .font(.caption.monospacedDigit())
            }
        }
    }

    private var layerMixer: some View {
        DisclosureGroup("Микшер сухих партий", isExpanded: $mixerExpanded) {
            if let mixerError { StudioIssueView("Не удалось открыть сухие партии.", details: mixerError) }
            else {
                MultiStemAuditionView(player: mixer, titles: layerTitles, willPlay: player.pause)
            }
        }
        .disclosureGroupStyle(ResultDisclosureStyle())
        .onChange(of: mixerExpanded) { _, expanded in
            if expanded {
                do { try mixer.load(files: dryLayers); mixerError = nil }
                catch { mixerError = error.localizedDescription }
            } else { mixer.unload() }
        }
    }

    private func preparePlayback() async {
        guard main.artifact.mediaType == .wav else { return }
        loadNotice = nil
        playbackError = nil
        do {
            if let diagnostic = try await render.prepareAudition(player) {
                loadNotice = .init(text: "Оригинал недоступен для A/B. Можно слушать результат.",
                                   isError: true, details: diagnostic)
            }
        } catch is CancellationError {
            return
        } catch {
            loadNotice = .init(text: "Не удалось открыть файл результата. Проверьте подключение SSD.",
                               isError: true, details: error.localizedDescription)
        }
    }

    private func seek(_ value: TimeInterval) {
        do { try player.seek(to: value); playbackError = nil }
        catch { playbackError = error.localizedDescription }
    }

    private func startPlayback() {
        mixer.pause()
        do { try player.play(); playbackError = nil }
        catch { playbackError = error.localizedDescription }
    }

    private func time(_ seconds: TimeInterval) -> String {
        String(format: "%d:%02d", Int(seconds) / 60, Int(seconds) % 60)
    }
}

/// Lists can omit the native disclosure triangle on a group nested inside a row.
private struct ResultDisclosureStyle: DisclosureGroupStyle {
    func makeBody(configuration: Configuration) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            Button { configuration.isExpanded.toggle() } label: {
                HStack(spacing: 5) {
                    Image(systemName: configuration.isExpanded ? "chevron.down" : "chevron.right")
                        .font(.caption.weight(.semibold))
                        .frame(width: 12)
                        .accessibilityHidden(true)
                    configuration.label
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityValue(configuration.isExpanded ? "Развёрнуто" : "Свёрнуто")
            if configuration.isExpanded {
                configuration.content.padding(.leading, 17)
            }
        }
    }
}
