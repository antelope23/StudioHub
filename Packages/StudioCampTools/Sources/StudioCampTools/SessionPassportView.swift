import AppKit
import StudioQuickHelp
import SwiftUI
import UniformTypeIdentifiers

@MainActor public struct SessionPassportView: View {
    private let ssdRoot: URL?
    private let lyricsSession: CampLyricsSession?
    private let key: String?
    private let bpm: Double?
    private let sampleRate: Double?
    private let captureService: any SessionPassportWindowCapturing

    @State private var page = Page.newPassport
    @State private var draft = Draft()
    @State private var choosingFolder = false
    @State private var windows: [SessionPassportWindow] = []
    @State private var selectedWindow: SessionPassportWindow?
    @State private var windowError: (any Error)?
    @State private var refreshingWindows = false
    @State private var isSaving = false
    @State private var saveStatus: SaveStatus?

    /// Pass the host's live key, tempo and sample rate along with its active Camp Lyrics session.
    public init(
        ssdRoot: URL?,
        lyricsSession: CampLyricsSession? = nil,
        key: String? = nil,
        bpm: Double? = nil,
        sampleRate: Double? = nil,
        captureService: any SessionPassportWindowCapturing = ScreenCaptureKitWindowCaptureService()
    ) {
        self.ssdRoot = ssdRoot
        self.lyricsSession = lyricsSession
        self.key = key
        self.bpm = bpm
        self.sampleRate = sampleRate
        self.captureService = captureService
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            QuickHelpSegments("Паспорт сессии", selection: $page, choices: [
                .init("Новый паспорт", .newPassport, tip: .init("Открывает форму паспорта сессии.",
                                                              "Сохраните темп, частоту и тракт перед завершением записи.")),
                .init("История", .history, tip: .init("Открывает паспорта с подключённого SSD.",
                                                      "Ищите по названию трека, чтобы восстановить настройки прошлой сессии."))
            ])
            .padding(.horizontal, 20)
            .padding(.top, 12)
            .padding(.bottom, 8)

            switch page {
            case .newPassport:
                editor
            case .history:
                SessionPassportHistoryView(ssdRoot: ssdRoot)
                    .id(ssdRoot)
            }
        }
        .background(Color(nsColor: .windowBackgroundColor))
        .onChange(of: lyricsSession?.project) {
            draft = Draft()
            saveStatus = nil
        }
        .onChange(of: selectedWindow) {
            if (windowError as? SessionPassportCaptureError) == .windowUnavailable { windowError = nil }
        }
        .task { await refreshWindowList() }
    }

    private var projectFolder: URL? { draft.folder ?? lyricsSession?.project.folder }
    private var suggestedTitle: String {
        lyricsSession?.project.beatTitle ?? lyricsSession?.project.title ?? ""
    }
    private var trackTitle: String {
        (draft.title ?? suggestedTitle).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var editor: some View {
        VStack(spacing: 0) {
            Form {
                projectFields
                recordingFields
                captureFields
                Section("Заметки к сессии") {
                    TextField("Цепочка UAD", text: $draft.uadNotes, axis: .vertical).lineLimit(1...4)
                        .quickHelp("Записывает цепочку мониторинга для истории сессии.",
                                   "Укажите названия и порядок плагинов, которые использовали в записи.")
                    TextField("Цепочка в DAW", text: $draft.dawNotes, axis: .vertical).lineLimit(1...4)
                        .quickHelp("Сохраняет заметки о цепочке в Logic.", "Укажите ключевые настройки, которые нужно восстановить.")
                    TextField("Заметки по сдаче", text: $draft.deliveryNotes, axis: .vertical).lineLimit(1...4)
                        .quickHelp("Хранит договорённости по сдаче.", "Запишите формат стемов, версию и что требуется проверить.")
                }
                if let lyrics = lyricsSession?.text, !lyrics.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    Section {
                        DisclosureGroup("Текст из Camp Lyrics") {
                            ScrollView {
                                Text(lyrics)
                                    .textSelection(.enabled)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                            }
                            .frame(maxHeight: 152)
                            .padding(.vertical, 4)
                        }
                        .quickHelp("Показывает текст из Camp Lyrics, который попадёт в паспорт.",
                                   "Сверьте черновик с версией, записанной в этой сессии.")
                    }
                }
            }
            .formStyle(.grouped)
            .disabled(isSaving)

            Divider()
            saveBar
        }
        .fileImporter(isPresented: $choosingFolder, allowedContentTypes: [.folder]) { result in
            switch result {
            case .success(let folder):
                draft.folder = folder
                saveStatus = nil
            case .failure(let error):
                guard (error as? CocoaError)?.code != .userCancelled else { return }
                saveStatus = .failed("Не удалось выбрать папку проекта.", details: error.localizedDescription)
            }
        }
    }

    private var projectFields: some View {
        Section("Проект") {
            TextField("Название трека", text: autofill($draft.title, with: suggestedTitle))
                .quickHelp("Задаёт имя паспорта в истории.", "Добавьте имя проекта или версию, чтобы потом легко найти дубль.")
            LabeledContent("Папка проекта") {
                HStack {
                    if let projectFolder {
                        Text(projectFolder.lastPathComponent)
                            .lineLimit(1)
                            .truncationMode(.middle)
                            .help(projectFolder.path)
                    }
                    Button(projectFolder == nil ? "Выбрать папку…" : "Сменить папку…") {
                        choosingFolder = true
                    }
                    .quickHelp("Указывает, куда сохранить паспорт.", "Выберите папку с проектом Logic, к которому относится запись.")
                }
            }
        }
    }

    private var recordingFields: some View {
        Section("Запись") {
            TextField("Тональность (Key)", text: autofill($draft.key, with: key ?? ""), prompt: Text("Например, F♯ минор"))
                .quickHelp("Записывает тональность сессии.", "Сверьте её с битом, если детектор слушал только вокал.")
            TextField("Темп (BPM)", text: autofill($draft.bpm, with: bpm.map { $0.formatted(Self.numberFormat) } ?? ""))
                .quickHelp("Записывает темп сессии.", "Используйте BPM проекта Logic, особенно если счёт в половинном темпе.")
            TextField("Частота дискретизации (Гц)", text: autofill(
                $draft.sampleRate, with: sampleRate.map { $0.formatted(Self.numberFormat) } ?? ""
            ))
            .quickHelp("Записывает частоту дискретизации сессии.", "Возьмите значение из проекта для экспорта в той же частоте.")
            TextField("Микрофон", text: $draft.micModel)
                .quickHelp("Сохраняет модель микрофона.", "Укажите также позицию или расстояние в заметках, если важно повторить звук.")
            TextField("Гейн предусилителя", text: $draft.preampGain, prompt: Text("Например, +34 дБ"))
                .quickHelp("Сохраняет гейн предусилителя.", "Запишите фактическое значение в дБ для следующего дубля.")
        }
    }

    private var captureFields: some View {
        Section("Снимок окна") {
            Picker("Окно для снимка", selection: $selectedWindow) {
                Text("Без снимка").tag(nil as SessionPassportWindow?)
                if let selectedWindow, !windows.contains(selectedWindow) {
                    Text("\(selectedWindow.applicationName) — \(selectedWindow.title) (недоступно)")
                        .tag(Optional(selectedWindow))
                }
                ForEach(windows) { window in
                    Text("\(window.applicationName) — \(window.title)").tag(Optional(window))
                }
            }
            .pickerStyle(.menu)
            .quickHelp("Выбирает окно для снимка в паспорте.",
                       "Откройте видимую цепочку плагинов и обновите список окон.")

            if let windowError = windowError as? SessionPassportCaptureError {
                Label(windowError.localizedDescription, systemImage: "exclamationmark.circle")
                    .foregroundStyle(.secondary)
            } else if let windowError {
                StudioIssueView("Не удалось получить список окон.", details: windowError.localizedDescription)
            } else if windows.isEmpty && !refreshingWindows {
                Text("Откройте нужное окно UAD Console, Logic Pro или другого приложения и обновите список.")
                    .foregroundStyle(.secondary)
            }

            HStack {
                if (windowError as? SessionPassportCaptureError) == .permissionDenied {
                    Button("Запросить доступ") {
                        _ = captureService.requestPermission()
                        Task { await refreshWindowList() }
                    }
                    .quickHelp("Запрашивает у macOS доступ к снимку окна.",
                               "Разрешите запись экрана для StudioHub, затем обновите список.")
                }
                Button("Обновить список окон", systemImage: "arrow.clockwise") {
                    Task { await refreshWindowList() }
                }
                .quickHelp("Перечитывает список доступных окон.", "Откройте нужное окно перед обновлением списка.")
                if refreshingWindows {
                    ProgressView().controlSize(.small).accessibilityLabel("Обновляем список окон")
                }
            }
            .disabled(refreshingWindows)
        }
    }

    private var saveBar: some View {
        HStack(spacing: 12) {
            if let saveStatus {
                switch saveStatus {
                case .saved(let track):
                    Label("Паспорт «\(track)» сохранён", systemImage: "checkmark.circle").foregroundStyle(.secondary)
                case .failed(let message, let details):
                    if let details {
                        StudioIssueView(message, details: details)
                    } else {
                        Label(message, systemImage: "exclamationmark.circle").foregroundStyle(.red)
                    }
                }
            } else if ssdRoot == nil {
                Text("Подключите SSD StudioHub для сохранения паспорта.").foregroundStyle(.secondary)
            }
            Spacer()
            if isSaving {
                ProgressView().controlSize(.small).accessibilityLabel("Сохраняем паспорт")
            }
            Button("Сохранить паспорт", systemImage: "square.and.arrow.down") { save() }
                .buttonStyle(.borderedProminent)
                .keyboardShortcut(.defaultAction)
                .disabled(isSaving || refreshingWindows || ssdRoot == nil || projectFolder == nil || trackTitle.isEmpty)
            .quickHelp("Сохраняет параметры, заметки и доступные материалы сессии.",
                       "Перед сохранением сверьте название трека и папку проекта.")
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 12)
    }

    private func autofill(_ field: Binding<String?>, with value: String) -> Binding<String> {
        Binding(get: { field.wrappedValue ?? value }, set: { field.wrappedValue = $0 })
    }

    private func refreshWindowList() async {
        guard !refreshingWindows else { return }
        refreshingWindows = true
        defer { refreshingWindows = false }
        do {
            let available = try await captureService.availableWindows()
            try Task.checkCancellation()
            windows = available
            if let selectedWindow {
                guard let refreshed = available.first(where: {
                    $0.id == selectedWindow.id && $0.processID == selectedWindow.processID
                }) else {
                    windowError = SessionPassportCaptureError.windowUnavailable
                    return
                }
                self.selectedWindow = refreshed
            }
            windowError = nil
        } catch {
            guard !Task.isCancelled else { return }
            windowError = error
        }
    }

    private func save() {
        guard let ssdRoot, let folder = projectFolder, !isSaving else { return }
        let passport: SessionPassport
        do {
            let musicalKey = (draft.key ?? key ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            passport = SessionPassport(
                trackTitle: trackTitle, key: musicalKey.isEmpty ? nil : musicalKey,
                bpm: try Self.value(draft.bpm, fallback: bpm, invalid: .invalidBPM),
                sampleRate: try Self.value(draft.sampleRate, fallback: sampleRate, invalid: .invalidSampleRate),
                micModel: draft.micModel, preampGain: draft.preampGain,
                uadChainNotes: draft.uadNotes, dawChainNotes: draft.dawNotes, deliveryNotes: draft.deliveryNotes,
                projectFolderPath: folder.path
            )
        } catch {
            saveStatus = .failed(error.localizedDescription)
            return
        }

        let lyrics = lyricsSession?.text
        let window = selectedWindow
        let store = SessionPassportStore(ssdRoot: ssdRoot)
        saveStatus = nil
        isSaving = true
        Task {
            defer { isSaving = false }
            let scoped = folder.startAccessingSecurityScopedResource()
            defer { if scoped { folder.stopAccessingSecurityScopedResource() } }
            do {
                let saved = try await store.captureAndSave(passport, window: window, lyricsText: lyrics, using: captureService)
                saveStatus = .saved(saved.trackTitle)
            } catch let error as SessionPassportCaptureError {
                saveStatus = .failed(error.localizedDescription)
            } catch let error as SessionPassportStoreError {
                saveStatus = .failed(error.localizedDescription)
            } catch {
                saveStatus = .failed("Не удалось сохранить паспорт. Проверьте папку проекта и SSD.",
                                     details: error.localizedDescription)
            }
        }
    }

    private static let numberFormat = FloatingPointFormatStyle<Double>.number.grouping(.never)

    private static func value(_ input: String?, fallback: Double?, invalid: SessionPassportStoreError) throws -> Double? {
        guard let input else { return fallback }
        let trimmed = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let canonical = trimmed.replacingOccurrences(of: Locale.current.decimalSeparator ?? ".", with: ".")
        guard let number = Double(canonical), number.isFinite, number > 0 else { throw invalid }
        return number
    }

    private enum Page: Hashable { case newPassport, history }
    private enum SaveStatus { case saved(String), failed(String, details: String? = nil) }

    private struct Draft {
        var folder: URL?
        var title: String?
        var key: String?
        var bpm: String?
        var sampleRate: String?
        var micModel = ""
        var preampGain = ""
        var uadNotes = ""
        var dawNotes = ""
        var deliveryNotes = ""
    }
}
