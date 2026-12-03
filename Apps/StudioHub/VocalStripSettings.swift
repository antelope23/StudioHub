import AppKit
import AudioToolbox
import CStudioVocalDSP
import Darwin
import Observation
import StudioDSPCore
import StudioMLBridge
import StudioQuickHelp
import SwiftUI
import UniformTypeIdentifiers

@MainActor @Observable
final class VocalStripSettings {
    struct Preset: Identifiable, Sendable {
        let name: String
        let url: URL
        var id: URL { url }
    }

    private struct Snapshot: Sendable {
        let registered: Bool
        let audioCLI: Bool
        let stretchCLI: Bool
        let presets: [Preset]
    }

    private(set) var registered: Bool?
    private(set) var audioCLIReady = false
    private(set) var stretchCLIReady = false
    private(set) var presets: [Preset] = []
    private(set) var notice: StudioNotice?
    private(set) var isImporting = false
    @ObservationIgnored private var broker: VocalMeterBroker?
    @ObservationIgnored private var refreshGeneration = 0

    func startMeterBroker() {
        guard broker == nil, let group = try? StudioHubSharedStore.appGroupContainerURL() else { return }
        broker = VocalMeterBroker(container: group)
    }

    func stopMeterBroker() { broker = nil }

    func peakSnapshot() -> (input: Float, output: Float)? {
        broker?.snapshot()
    }

    func refresh(ssdRoot: URL?) async {
        refreshGeneration += 1
        let generation = refreshGeneration
        let snapshot = await Task.detached(priority: .utility) {
            var description = AudioComponentDescription(
                componentType: kAudioUnitType_Effect, componentSubType: 0x53545653, // STVS
                componentManufacturer: 0x53544842, componentFlags: 0, componentFlagsMask: 0 // STHB
            )
            let registered = AudioComponentFindNext(nil, &description) != nil
            let audioCLI = Self.executable("audio-cli", on: ssdRoot)
            let stretchCLI = Self.executable("studio-stretch-cli", on: ssdRoot)
            let presets = (try? Self.listPresets()) ?? []
            return Snapshot(registered: registered, audioCLI: audioCLI, stretchCLI: stretchCLI, presets: presets)
        }.value
        guard refreshGeneration == generation, !Task.isCancelled else { return }
        registered = snapshot.registered
        audioCLIReady = snapshot.audioCLI
        stretchCLIReady = snapshot.stretchCLI
        presets = snapshot.presets
    }

    func importNAM(_ source: URL) async {
        guard !isImporting else { return }
        isImporting = true
        notice = nil
        defer { isImporting = false }
        do {
            let file = try await Task.detached(priority: .userInitiated) {
                try Self.installNAM(source)
            }.value
            notice = .init(text: "Профиль \(file.lastPathComponent) импортирован. Заново вставьте Vocal Strip, чтобы обновить список.")
        } catch {
            notice = .init(text: "Не удалось импортировать профиль NAM. Проверьте формат A1 или A2.",
                           isError: true, details: error.localizedDescription)
        }
    }

    func saveMatcherPreset(_ source: URL) async throws -> Preset {
        let preset = try await Task.detached(priority: .userInitiated) {
            try Self.installPreset(source)
        }.value
        if preset.url.deletingLastPathComponent().lastPathComponent == StudioPresetScope.vocal.appGroupDirectory {
            presets.removeAll { $0.url == preset.url }
            presets.append(preset)
            presets.sort { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
        }
        return preset
    }

    private nonisolated static func executable(_ name: String, on root: URL?) -> Bool {
        guard let root = root?.resolvingSymlinksInPath() else { return false }
        let file = root.appending(path: "bin/\(name)").resolvingSymlinksInPath()
        let values = try? file.resourceValues(forKeys: [.isRegularFileKey, .volumeIdentifierKey])
        let volume = try? root.resourceValues(forKeys: [.volumeIdentifierKey]).volumeIdentifier as? NSObject
        return file.pathComponents.starts(with: root.pathComponents) && values?.isRegularFile == true &&
            volume?.isEqual(values?.volumeIdentifier as? NSObject) == true &&
            FileManager.default.isExecutableFile(atPath: file.path)
    }

    private nonisolated static func listPresets() throws -> [Preset] {
        let group = try StudioHubSharedStore.appGroupContainerURL()
        let folder = group.appending(path: StudioPresetScope.vocal.appGroupDirectory, directoryHint: .isDirectory)
        let manager = FileManager.default
        let files = try manager.contentsOfDirectory(at: folder, includingPropertiesForKeys: [.isRegularFileKey],
                                                    options: .skipsHiddenFiles)
        let presets = files.compactMap { file -> Preset? in
            guard file.pathExtension.lowercased() == "json",
                  (try? file.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true,
                  let data = try? smallFile(file, limit: 1 << 20),
                  let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let name = object["name"] as? String, !name.isEmpty else { return nil }
            return Preset(name: name, url: file)
        }
        return presets.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }

    nonisolated static func savedNAMProfiles() throws -> [URL] {
        let group = try StudioHubSharedStore.appGroupContainerURL()
        let folder = group.appending(path: "nam_profiles", directoryHint: .isDirectory)
        let keys: Set<URLResourceKey> = [.isDirectoryKey, .isRegularFileKey, .isSymbolicLinkKey]
        do {
            let values = try folder.resourceValues(forKeys: keys)
            guard values.isDirectory == true, values.isSymbolicLink == false else {
                throw VocalStripAssetError.invalid("Недоступна папка группы приложений.")
            }
            return try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: Array(keys),
                                                               options: .skipsHiddenFiles)
                .filter { $0.pathExtension.lowercased() == "nam" &&
                    (try? $0.resourceValues(forKeys: keys).isRegularFile) == true
                }
                .sorted { $0.lastPathComponent.localizedStandardCompare($1.lastPathComponent) == .orderedAscending }
        } catch CocoaError.fileReadNoSuchFile {
            return []
        }
    }

    private nonisolated static func installNAM(_ source: URL) throws -> URL {
        guard source.pathExtension.lowercased() == "nam" else {
            throw VocalStripAssetError.invalid("Выберите профиль A1 или A2 в формате .nam.")
        }
        let data = try smallFile(source, limit: 16 << 20)
        let folder = try groupChild("nam_profiles")
        let candidate = folder.appending(path: ".\(UUID().uuidString).nam")
        try data.write(to: candidate, options: .withoutOverwriting)
        defer { try? FileManager.default.removeItem(at: candidate) }

        var message = [CChar](repeating: 0, count: 512)
        guard let model = studio_vocal_nam_load(candidate.path, 48_000, 1, 512, 18, 0, 0, false,
                                               &message, message.count) else {
            throw VocalStripAssetError.invalid(errorMessage(message, fallback: "Этот профиль NAM не поддерживается."))
        }
        studio_vocal_nam_destroy(model)

        let stem = source.deletingPathExtension().lastPathComponent
        var dest = folder.appending(path: "\(stem).nam")
        var suffix = 2
        while FileManager.default.fileExists(atPath: dest.path) {
            dest = folder.appending(path: "\(stem) \(suffix).nam")
            suffix += 1
        }
        try FileManager.default.moveItem(at: candidate, to: dest)
        return dest
    }

    private nonisolated static func installPreset(_ source: URL) throws -> Preset {
        let data = try smallFile(source, limit: 1 << 20)
        let group = try StudioHubSharedStore.appGroupContainerURL()
        let candidate = group.appending(path: ".preset-\(UUID().uuidString).json")
        try data.write(to: candidate, options: .withoutOverwriting)
        defer { try? FileManager.default.removeItem(at: candidate) }

        var message = [CChar](repeating: 0, count: 512)
        guard let handle = studio_vocal_preset_open(candidate.path, 48_000, &message, message.count) else {
            throw VocalStripAssetError.invalid(errorMessage(message, fallback: "Не удалось прочитать пресет StudioHub."))
        }
        defer { studio_vocal_preset_destroy(handle) }
        let id = String(cString: studio_vocal_preset_id(handle))
        let name = String(cString: studio_vocal_preset_name(handle))
        guard let scope = StudioPresetScope(rawValue: String(cString: studio_vocal_preset_scope(handle))),
              id != "state", id == source.deletingPathExtension().lastPathComponent else {
            throw VocalStripAssetError.invalid("ID пресета должен совпадать с именем файла.")
        }
        let models = group.appending(path: "vocal_models", directoryHint: .isDirectory)
        guard studio_vocal_preset_validate_model(handle, models.path, 48_000, &message, message.count) else {
            throw VocalStripAssetError.invalid(errorMessage(message, fallback: "Для пресета нужна модель из группы приложений."))
        }
        let dest = try groupChild(scope.appGroupDirectory).appending(path: "\(id).json")
        guard rename(candidate.path, dest.path) == 0 else {
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
        }
        return Preset(name: name, url: dest)
    }

    private nonisolated static func groupChild(_ name: String) throws -> URL {
        let group = try StudioHubSharedStore.appGroupContainerURL().resolvingSymlinksInPath()
        let child = group.appending(path: name, directoryHint: .isDirectory)
        guard child.resolvingSymlinksInPath().path == child.path else {
            throw VocalStripAssetError.invalid("Недоступна папка группы приложений.")
        }
        try FileManager.default.createDirectory(at: child, withIntermediateDirectories: true)
        guard (try child.resourceValues(forKeys: [.isDirectoryKey])).isDirectory == true else {
            throw VocalStripAssetError.invalid("Недоступна папка группы приложений.")
        }
        return child
    }

    private nonisolated static func smallFile(_ source: URL, limit: Int) throws -> Data {
        let size = try source.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0
        guard (1...limit).contains(size) else {
            throw VocalStripAssetError.invalid("Файл пуст или превышает ограничение Vocal Strip.")
        }
        return try Data(contentsOf: source)
    }

    private nonisolated static func errorMessage(_ text: [CChar], fallback: String) -> String {
        let message = text.withUnsafeBufferPointer { $0.baseAddress.flatMap(String.init(validatingCString:)) }
        return message.flatMap { $0.isEmpty ? nil : $0 } ?? fallback
    }
}

private enum VocalStripAssetError: LocalizedError {
    case invalid(String)

    var errorDescription: String? {
        switch self {
        case .invalid(let detail): detail
        }
    }
}

private final class VocalMeterBroker {
    private let handle: OpaquePointer

    init?(container: URL) {
        guard let handle = studio_vocal_meter_broker_start(container.path) else { return nil }
        self.handle = handle
    }

    deinit { studio_vocal_meter_broker_stop(handle) }

    func snapshot() -> (input: Float, output: Float)? {
        var input: Float = 0
        var output: Float = 0
        guard studio_vocal_meter_broker_snapshot(handle, &input, &output) else { return nil }
        return (input, output)
    }
}

struct VocalStripSettingsSection: View {
    let model: StudioHubModel
    @State private var choosingNAM = false
    @State private var importerNotice: StudioNotice?

    private var plugin: VocalStripSettings { model.vocalStrip }

    var body: some View {
        Section("AUv3 Vocal Strip (Logic Pro)") {
            LabeledContent("aufx / STVS / STHB") {
                let registered = plugin.registered
                Label(registered.map { $0 ? "Зарегистрирован" : "Ожидает регистрации" } ?? "Проверка…",
                      systemImage: registered == true ? "checkmark.circle" : "circle.dotted")
                    .foregroundStyle(registered == true ? Color.green : Color.secondary)
                .quickHelp("Показывает, зарегистрирован ли StudioHub Vocal Strip.",
                           "В Logic ищите Audio Units → StudioHub → Vocal Strip.")
                Button("Обновить статус", systemImage: "arrow.clockwise") {
                    Task { await plugin.refresh(ssdRoot: model.ssdRoot) }
                }
                .quickHelp("Обновляет регистрацию плагина, пресеты и инструменты на SSD.",
                           "Обновите после установки CLI или после первой загрузки плагина.")
            }
            Button("Импортировать .nam…", systemImage: "square.and.arrow.down") {
                importerNotice = nil
                choosingNAM = true
            }
            .disabled(plugin.isImporting)
            .quickHelp("Импортирует модель насыщения WaveNet A1/A2 в Vocal Strip.",
                       "Возьмите моно .nam до 16 МиБ. Сравняйте громкость входа и выхода при проверке.")
            if plugin.isImporting { ProgressView("Проверка профиля NAM…").controlSize(.small) }
            if let notice = importerNotice ?? plugin.notice { NoticeLabel(notice: notice) }
            DisclosureGroup {
                if plugin.presets.isEmpty {
                    Text("Сохраните цепочку вокала из Mix & Vocal Matcher, чтобы добавить пресет.")
                        .foregroundStyle(.secondary)
                }
                ForEach(plugin.presets) { preset in
                    LabeledContent(preset.name) {
                        Button("Показать в Finder", systemImage: "folder") {
                            NSWorkspace.shared.activateFileViewerSelecting([preset.url])
                        }
                        .labelStyle(.iconOnly)
                        .quickHelp("Показывает файл сохранённого пресета.",
                                   "В Logic заново вставьте Vocal Strip и выберите пресет из White-Box Preset.",
                                   detail: preset.url.lastPathComponent)
                    }
                }
            } label: {
                Text("Пресеты вокала (\(plugin.presets.count))")
                    .quickHelp("Раскрывает сохранённые пресеты вокальной цепочки.",
                               "Сохраните Vocal Chain из Mix & Vocal Matcher, чтобы он появился в AUv3.")
            }
            TimelineView(.periodic(from: .now, by: 0.25)) { _ in
                if let peak = plugin.peakSnapshot() {
                    LabeledContent("Пики Vocal Strip") {
                        Text("Вход \(decibels(peak.input)) · Выход \(decibels(peak.output))").monospacedDigit()
                    }
                }
            }
        }
        .fileImporter(isPresented: $choosingNAM,
                      allowedContentTypes: [UTType(filenameExtension: "nam") ?? .data]) { response in
            switch response {
            case .success(let source):
                Task { await plugin.importNAM(source) }
            case .failure(let error as CocoaError) where error.code == .userCancelled: break
            case .failure(let error):
                importerNotice = .init(text: "Не удалось открыть профиль NAM.", isError: true, details: error.localizedDescription)
            }
        }

        Section("Инструменты на SSD") {
            readiness("audio-cli", plugin.audioCLIReady)
            readiness("studio-stretch-cli", plugin.stretchCLIReady)
        }
        .task(id: model.ssdRoot) { await plugin.refresh(ssdRoot: model.ssdRoot) }
    }

    private func readiness(_ title: String, _ installed: Bool) -> some View {
        LabeledContent(title) {
            Label(model.ssdRoot == nil ? "SSD недоступен" : installed ? "Готов" : "Отсутствует",
                  systemImage: installed ? "checkmark.circle" : "circle.dotted")
                .foregroundStyle(installed ? Color.green : Color.secondary)
        }
        .quickHelp("Проверяет, установлен ли \(title) на текущем SSD.",
                   "Подготовьте SSD скриптом из руководства перед рендером, который использует этот инструмент.")
    }

    private func decibels(_ value: Float) -> String {
        guard value.isFinite, value > 0 else { return "−∞ dBFS" }
        let number = (20 * log10(value)).formatted(.number.precision(.fractionLength(1)))
        return "\(number) dBFS"
    }
}

struct MatcherPresetView: View {
    let preset: URL
    let report: URL?
    let vocalStrip: VocalStripSettings
    @State private var details: String?
    @State private var fitDetails: String?
    @State private var notice: StudioNotice?
    @State private var saving = false

    var body: some View {
        if let fitDetails { disclosure("Результаты подгонки и измерений", fitDetails) }
        if let details { disclosure("Параметры пресета AUv3", details) }
        Button("Сохранить пресет в AUv3", systemImage: "square.and.arrow.down") {
            saving = true
            Task {
                defer { saving = false }
                do {
                    let saved = try await vocalStrip.saveMatcherPreset(preset)
                    notice = .init(text: "Пресет \(saved.name) сохранён. Заново вставьте Vocal Strip, чтобы обновить список.")
                } catch {
                    notice = .init(text: "Не удалось сохранить пресет в AUv3.", isError: true, details: error.localizedDescription)
                }
            }
        }
        .disabled(saving || details == nil)
        .quickHelp("Копирует проверенный JSON-пресет в общую папку AUv3.",
                   "Заново вставьте плагин в Logic, чтобы обновить список пресетов.")
        .task(id: preset) {
            details = nil
            fitDetails = nil
            notice = nil
            do {
                let contents = try await Self.formattedPreset(preset)
                try Task.checkCancellation()
                details = contents
                if let report {
                    let contents = try await Self.formattedPreset(report)
                    try Task.checkCancellation()
                    fitDetails = contents
                }
            } catch {
                if !Task.isCancelled {
                    notice = .init(text: "Не удалось прочитать данные подгонки.", isError: true, details: error.localizedDescription)
                }
            }
        }
        if let notice { NoticeLabel(notice: notice) }
    }

    private func disclosure(_ title: String, _ contents: String) -> some View {
        DisclosureGroup(title) {
            ScrollView([.horizontal, .vertical]) {
                Text(contents)
                    .font(.system(.callout, design: .monospaced))
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(8)
            }
            .frame(height: 230)
        }
        .quickHelp("Показывает параметры цепочки и данные подгонки.",
                   "Проверьте LUFS и true peak в замерах перед сохранением пресета.")
    }

    private static func formattedPreset(_ file: URL) async throws -> String {
        try await Task.detached(priority: .utility) {
            let data = try Data(contentsOf: file)
            let object = try JSONSerialization.jsonObject(with: data)
            let formatted = try JSONSerialization.data(withJSONObject: object, options: [.prettyPrinted, .sortedKeys])
            return String(decoding: formatted, as: UTF8.self)
        }.value
    }
}
