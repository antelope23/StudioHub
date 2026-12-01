import AppKit
import StudioMLBridge
import StudioPitchEditor
import SwiftUI
import UniformTypeIdentifiers

private enum VoiceMode: String, CaseIterable {
    case conversion = "Voice Conversion"
    case choir = "Choir & Doubles (2–8 WAV)"
    case fineTune = "Few-Shot Fine-Tune"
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
    private var unavailable: Bool { model.ssdRoot == nil || lab.isBusy || model.stem.isBusy }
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
            ViewThatFits(in: .horizontal) {
                Picker("Tool", selection: $lab.tool) {
                    ForEach(VocalMixLab.Tool.allCases) { tool in Text(tool.rawValue).tag(tool) }
                }
                .pickerStyle(.segmented)
                .fixedSize(horizontal: true, vertical: false)
                Picker("Tool", selection: $lab.tool) {
                    ForEach(VocalMixLab.Tool.allCases) { tool in Label(tool.rawValue, systemImage: tool.symbol).tag(tool) }
                }
                .pickerStyle(.menu)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .labelsHidden()
            .padding(.horizontal, 18)
            .padding(.vertical, 10)
            .frame(maxWidth: .infinity)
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
        .onChange(of: commercialOnly, initial: true) { _, _ in enforceLicenseMode() }
        .onChange(of: choir) { _, _ in
            if layers != layerCount { layers = layerCount }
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
            LabFileRow("Source audio", url: sunoInput, types: [.audio], start: model.ssdRoot) { sunoInput = $0 }
            Picker("Mode", selection: Binding(get: { sunoOptions.mode }, set: { suno.mode = $0 })) {
                if !commercialOnly {
                    Text("Suno Spectral Rescue").tag(SunoRescueMode.spectral)
                    Text("Dry Lead Extract").tag(SunoRescueMode.dryLead)
                }
                Text("Dry Rap/Speech Rescue").tag(SunoRescueMode.dryRap)
            }
            if mode == .dryRap {
                Picker("Source content", selection: $suno.speechContent) {
                    Text("Dry rap").tag(SunoSpeechContent.rap)
                    Text("Speech").tag(SunoSpeechContent.speech)
                }
                Toggle("Restore high frequencies with UniverSR", isOn: $suno.enhanceSpeechBandwidth)
            } else {
                Toggle("Source is a separated vocal", isOn: $suno.sourceIsVocals)
                Toggle("DeEffect", isOn: $suno.deEffect)
            }
            if mode == .spectral || (mode == .dryRap && suno.enhanceSpeechBandwidth) {
                Picker("De-Sand", selection: $suno.deSand) {
                    Text("De-Sand 12 kHz").tag(SunoDeSand.standard)
                    Text("Heavy 8 kHz").tag(SunoDeSand.heavy)
                }
                .pickerStyle(.segmented)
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
            LabFileRow("Dry vocal WAV", url: lab.voiceInput, types: [.wav], start: model.ssdRoot) { lab.voiceInput = $0 }
            Picker("Mode", selection: Binding(get: { voiceMode }, set: { mode in
                selectedVoiceMode = mode
                if mode == .fineTune { selectedVoiceModel = .seedVC }
            })) {
                Text(VoiceMode.conversion.rawValue).tag(VoiceMode.conversion)
                Text(VoiceMode.choir.rawValue).tag(VoiceMode.choir)
                if !commercialOnly { Text(VoiceMode.fineTune.rawValue).tag(VoiceMode.fineTune) }
            }
            if availableEngines.isEmpty {
                Text("No engine in the installed catalog matches this License Mode.")
                    .foregroundStyle(.secondary)
            } else {
                Picker("Engine", selection: Binding(get: { voiceModel }, set: { selectedVoiceModel = $0 })) {
                    ForEach(availableEngines, id: \.self) { engine in
                        Text(engineName(engine)).tag(engine)
                    }
                }
                if let terms = VoiceEngineTerms.models[voiceModel.rawValue] {
                    LabeledContent("License") {
                        Text(terms.badge(for: voiceModel))
                            .font(.callout.weight(.medium))
                            .padding(.horizontal, 8)
                            .padding(.vertical, 3)
                            .background(.quaternary, in: .capsule)
                            .help(terms.license)
                    }
                }
            }
            voiceSourcePicker
            if voiceMode == .choir {
                Picker("Choir preset", selection: $choir) {
                    Text("Tight Doubles").tag(VoiceLabChoirPreset.tightDoubles)
                    Text("Wide Harmonies").tag(VoiceLabChoirPreset.wideHarmonies)
                    Text("Gospel Choir").tag(VoiceLabChoirPreset.gospel)
                    Text("Folk / Cossack Choir (Казачий хор)").tag(VoiceLabChoirPreset.folkCossack)
                }
                Picker("Voices", selection: Binding(get: { layerCount }, set: { layers = $0 })) {
                    ForEach(Array(layerRange), id: \.self) { Text("\($0)").tag($0) }
                }
                KeyScalePicker(selection: Binding(get: { voiceKey }, set: { voiceKeyOverride = $0 }),
                               input: $lab.voiceInput, referenceKey: beatOrHUDKey)
            }
            if voiceMode == .fineTune {
                LabFileRow("Training WAVs", files: trainingTakes, types: [.wav], start: model.ssdRoot) { trainingTakes = $0 }
                Text("Supply 60–300 seconds of dry takes for Seed-VC.")
                    .font(.callout).foregroundStyle(.secondary)
            }
            Toggle("Studio Post-DSP", isOn: $postDSP)
            Toggle("Export individual dry 48k WAVs", isOn: $dryExports)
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
        return LabFileRow(title, files: choirMode ? files.wrappedValue : Array(files.wrappedValue.prefix(1)),
                          types: types, start: start, allowsMultiple: choirMode) { files.wrappedValue = $0 }
            .help(choirMode ? "Choose up to \(layerCount) voices. Fewer voices repeat across choir parts."
                  : "Choose one voice for this take.")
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
            LabFileRow("Lead WAV", url: alignmentLead, types: [.wav], start: model.ssdRoot) { alignmentLead = $0 }
            LabFileRow("Backing WAVs", files: backings, types: [.wav], start: model.ssdRoot) { backings = $0 }
            Picker("Alignment mode", selection: Binding(get: { alignMode }, set: { selectedAlignMode = $0 })) {
                Text("Textless SSL-DTW").tag(VocalAlignMode.textless)
                Text("HubertFA (EN)").tag(VocalAlignMode.hubert)
                if !commercialOnly { Text("MMS-300M (RU/EN)").tag(VocalAlignMode.mms) }
            }
            if alignMode == .mms {
                Picker("Language", selection: $alignLanguage) {
                    Text("Russian").tag(VocalAlignLanguage.russian)
                    Text("English").tag(VocalAlignLanguage.english)
                }
                .pickerStyle(.segmented)
            }
            if alignMode != .textless {
                TextField("Shared lyrics", text: $transcript, axis: .vertical)
                    .lineLimit(2...5)
            }
            LabeledContent("Tightness") {
                Slider(value: $tightness, in: 0...100, step: 1).accessibilityLabel("Tightness")
                    .frame(minWidth: 170, maxWidth: 300)
                Text(tightness, format: .number.precision(.fractionLength(0)))
                    .monospacedDigit().foregroundStyle(.secondary).frame(minWidth: 26, alignment: .trailing)
            }
            Toggle("Protect breaths", isOn: $protectBreaths)
            Toggle("Protect consonants", isOn: $protectConsonants)
            runButton("Align Backings", enabled: alignmentLead != nil && !backings.isEmpty &&
                      (alignMode == .textless || !transcript.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)) {
                guard let alignmentLead, let firstBacking = backings.first else { return }
                submit(firstBacking, .vocalAlign(.init(
                    reference: alignmentLead, backings: Array(backings.dropFirst()), mode: alignMode,
                    language: alignLanguage, transcript: transcript, tightness: tightness,
                    protectBreaths: protectBreaths, protectConsonants: protectConsonants
                )), .align)
            }
        }
    }

    private var mixMatcher: some View {
        Section("Mix & Vocal Matcher") {
            Picker("Mode", selection: $scope) {
                Text("Vocal Chain (DiffVox)").tag(StudioPresetScope.vocal)
                Text("Mastering (46-param White-Box)").tag(StudioPresetScope.mix)
            }
            LabFileRow(scope == .vocal ? "Dry vocal WAV" : "Dry mix WAV",
                       url: matcherInput, types: [.wav], start: model.ssdRoot) { matcherInput = $0 }
            LabFileRow("Reference WAV", url: matcherReference, types: [.wav], start: model.ssdRoot) { matcherReference = $0 }
            runButton("Match Reference", enabled: matcherInput != nil && matcherReference != nil) {
                guard let matcherInput, let matcherReference else { return }
                submit(matcherInput, .mixMatcher(.init(reference: matcherReference, scope: scope)), .matcher)
            }
        }
    }

    private var creativeOperation: CreativeAIOperation {
        commercialOnly ? .vocalToBGM : selectedCreativeOperation
    }

    private var creativeAI: some View {
        Section("Creative AI") {
            Picker("Operation", selection: Binding(
                get: { creativeOperation }, set: { selectedCreativeOperation = $0 }
            )) {
                Text("ACE-Step 1.5 Vocal-to-BGM").tag(CreativeAIOperation.vocalToBGM)
                if !commercialOnly { Text("SAM-Audio").tag(CreativeAIOperation.samAudio) }
            }
            LabFileRow(creativeOperation == .vocalToBGM ? "Dry hook WAV" : "Source WAV",
                       url: creativeInput, types: [.wav], start: model.ssdRoot) { creativeInput = $0 }
            TextField(creativeOperation == .vocalToBGM ? "Style prompt" : "Sound to separate",
                      text: $prompt, axis: .vertical)
                .lineLimit(2...4)
            if creativeOperation == .vocalToBGM {
                TextField("Lyrics (optional)", text: $lyrics, axis: .vertical).lineLimit(2...4)
                LabeledContent("Beat Finder", value: model.beats.selectedBeat == nil
                               ? "No beat selected" : StudioReadout.bpm(model.beats.selectedBeat?.bpm))
                KeyScalePicker(selection: Binding(get: { creativeKey }, set: { creativeKeyOverride = $0 }),
                               input: $creativeInput, referenceKey: beatOrHUDKey)
            } else {
                Picker("Output", selection: $samMode) {
                    Text("Isolate sound").tag(SAMAudioMode.isolate)
                    Text("Remove sound").tag(SAMAudioMode.remove)
                }
            }
            Label("On 16 GB, models run in sequence. Rendering pauses while the DAW is recording.",
                  systemImage: "memorychip")
                .font(.callout).foregroundStyle(.secondary)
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
        }
    }

    private var pitchEditor: some View {
        VStack(spacing: 0) {
            LabFileRow("Mono vocal WAV", url: lab.pitchSession?.document.sourceWAV,
                       types: [.wav], start: model.ssdRoot) { url in
                if let url { Task { await lab.openPitchTake(url, key: activeBeatKey ?? .chromatic) } }
            }
            .disabled(lab.pitchNotice?.isError == false || lab.isBusy)
            .padding(.horizontal, 18).padding(.vertical, 8)
            if let notice = lab.pitchNotice { NoticeLabel(notice: notice).padding(.horizontal, 18) }
            if let session = lab.pitchSession {
                PitchEditorView(session: session, ssdRoot: unavailable ? nil : model.ssdRoot,
                                commercialSafeOnly: commercialOnly, referenceKey: beatOrHUDKey,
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
                    .help("Reveal \(artifact.url.lastPathComponent) in Finder")
                }
            }
            if lab.tool == .suno, lastSunoMode == .dryLead,
               let lead = result.artifacts.first(where: { $0.role == "rescued_vocal" && $0.mediaType == .wav }) {
                Button("Send dry lead to Voice Lab", systemImage: "arrow.right.circle") {
                    lab.sendDryLeadToVoiceLab(lead.url)
                }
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
    }

    private var footer: some View {
        HStack(spacing: 12) {
            Label(model.ssdTitle, systemImage: "externaldrive")
                .foregroundStyle(.secondary)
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

    private func engineName(_ engine: VoiceLabModel) -> String {
        switch engine {
        case .yingMusic: "YingMusic-SVC Max"
        case .soulX: "SoulX-Singer Clean"
        case .rvc: "RVC-MLX 48k"
        case .seedVC: "Seed-VC"
        }
    }
}

struct LabFileRow: View {
    let title: String
    let files: [URL]
    let types: [UTType]
    let start: URL?
    let allowsMultiple: Bool
    let select: @MainActor ([URL]) -> Void

    init(_ title: String, url: URL?, types: [UTType], start: URL?, select: @escaping @MainActor (URL?) -> Void) {
        self.title = title
        self.files = url.map { [$0] } ?? []
        self.types = types
        self.start = start
        self.allowsMultiple = false
        self.select = { select($0.first) }
    }

    init(_ title: String, files: [URL], types: [UTType], start: URL?, allowsMultiple: Bool = true,
         select: @escaping @MainActor ([URL]) -> Void) {
        self.title = title
        self.files = files
        self.types = types
        self.start = start
        self.allowsMultiple = allowsMultiple
        self.select = select
    }

    var body: some View {
        LabeledContent(title) {
            Text(selectionLabel)
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .truncationMode(.middle)
                .help(files.map(\.path).joined(separator: "\n"))
            Button("Choose…", action: choose).accessibilityLabel("Choose \(title)")
        }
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
