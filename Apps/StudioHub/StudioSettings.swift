import SwiftUI
import StudioLibrary
import StudioMLBridge
import StudioQuickHelp

struct SSDBookmark: Codable {
    let volumeUUID: UUID
    let relativePath: String
    let originalURL: URL

    init(root: URL) throws {
        let configuration = try SSDConfiguration(mountedRoot: root)
        volumeUUID = configuration.volumeUUID
        relativePath = configuration.relativeRootPath
        originalURL = root
    }

    var identity: String { "\(volumeUUID.uuidString)/\(relativePath)" }

    var configuration: SSDConfiguration {
        get throws { try SSDConfiguration(volumeUUID: volumeUUID, relativeRootPath: relativePath) }
    }
}

enum StudioFolder: Codable {
    case absolute(URL)
    case onSSD(relativePath: String, identity: String, original: URL)

    init(_ folder: URL, root: URL?, ssdIdentity: String?) {
        if let root, let ssdIdentity, let relative = Self.relativePath(of: folder, in: root) {
            self = .onSSD(relativePath: relative, identity: ssdIdentity, original: folder)
        } else {
            self = .absolute(folder)
        }
    }

    var original: URL {
        switch self {
        case .absolute(let url), .onSSD(_, _, let url): url
        }
    }

    func resolve(on root: URL?, identity: String?) -> URL? {
        switch self {
        case .absolute(let url): url
        case .onSSD(let path, let disk, _) where identity == disk:
            path.isEmpty ? root : root?.appending(path: path, directoryHint: .isDirectory)
        case .onSSD: nil
        }
    }

    static func relativePath(of folder: URL, in root: URL) -> String? {
        guard folder.pathComponents.starts(with: root.pathComponents) else { return nil }
        return folder.pathComponents.dropFirst(root.pathComponents.count).joined(separator: "/")
    }
}

struct StudioPreferences: Codable {
    private static let storageKey = "StudioHub.Preferences"
    var ssd: SSDBookmark?
    var beatsRelativePath = "Beats"
    var bounces: StudioFolder?
    var downloads: StudioFolder?
    var lyrics: StudioFolder?
    var channelID = ""
    var campChatID = ""
    var beatAnalysisMode: BeatAnalysisMode?
    var keepIntermediateStems: Bool?
    var commercialSafeOnly: Bool?

    static func load() -> Self {
        if let data = UserDefaults.standard.data(forKey: storageKey),
           let saved = try? JSONDecoder().decode(Self.self, from: data) { return saved }
        var preferences = Self()
        if let root = ProcessInfo.processInfo.environment["STUDIOHUB_SSD_ROOT"], root.hasPrefix("/") {
            preferences.ssd = try? SSDBookmark(root: URL(fileURLWithPath: root).resolvingSymlinksInPath())
        }
        return preferences
    }

    func save() {
        if let data = try? JSONEncoder().encode(self) {
            UserDefaults.standard.set(data, forKey: Self.storageKey)
        }
    }
}

enum StudioWorkerEnvironment {
    static var values: [String: String] {
        var environment = ProcessInfo.processInfo.environment
        // LaunchServices does not include the Homebrew ffprobe/ffmpeg directories.
        environment["PATH"] = [environment["PATH"], "/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin"]
            .compactMap { $0 }.joined(separator: ":")
        return environment
    }
}

struct StudioSettingsView: View {
    let model: StudioHubModel
    @State private var channel = ""
    @State private var campChat = ""
    @State private var token = ""

    var body: some View {
        Form {
            Section("Хранилище") {
                folder("Папка StudioHub на SSD", url: model.ssdRoot ?? model.preferences.ssd?.originalURL,
                       tip: .init("Выбирает корень StudioHub на внешнем SSD.",
                                  "Укажите папку StudioHub на диске с моделями, окружением и результатами."),
                       action: model.chooseSSD)
                    .disabled(model.renderInProgress || model.isCleaningSSDCache)
                Label(model.ssdTitle, systemImage: model.ssdRoot == nil ? "externaldrive.badge.xmark" : "externaldrive")
                    .foregroundStyle(model.ssdRoot == nil ? Color.secondary : Color.green)
                    .quickHelp("Показывает, подключён ли настроенный SSD.",
                               "Держите диск подключённым до завершения рендера и сохранения WAV.")
                folder("Папка битов", url: model.beatsFolder ?? model.preferences.ssd?.originalURL
                    .appending(path: model.preferences.beatsRelativePath),
                       tip: .init("Задаёт папку, которую сканирует Beat Finder.",
                                  "Храните биты внутри корня StudioHub, чтобы каталог работал после переподключения SSD."),
                       action: model.chooseBeats)
                    .disabled(model.ssdRoot == nil || model.stem.isBusy || model.isCleaningSSDCache)
                folder("Баунсы Logic", url: model.resolve(model.preferences.bounces) ?? model.preferences.bounces?.original,
                       tip: .init("Задаёт папку WAV для Camp Bounce Bot.", "Выберите папку, куда Logic пишет готовые баунсы."),
                       action: model.chooseBounces)
                    .disabled(model.isCleaningSSDCache)
                folder("Загрузки Telegram", url: model.resolve(model.preferences.downloads) ?? model.preferences.downloads?.original,
                       tip: .init("Подхватывает аудио, скачанное через Telegram Desktop.",
                                  "Выберите папку загрузок для старых постов, WAV и крупных файлов."),
                       action: model.chooseDownloads)
                    .disabled(model.stem.isBusy || model.isCleaningSSDCache)
                QuickHelpPicker("Анализ битов", selection: Binding(
                    get: { model.preferences.beatAnalysisMode ?? .balanced }, set: model.setBeatAnalysisMode
                ), choices: [
                    .init("Balanced", .balanced, tip: .init("Быстро находит основные BPM и тональность бита.",
                                                             "Начните с Balanced для большой библиотеки.")),
                    .init("Ultra", .ultra, tip: .init("Включает более подробный анализ бита.",
                                                       "Выберите для структурных секций, когда есть время проиндексировать каталог."))
                ])
                .disabled(model.stem.isBusy)
            }

            SSDManagerView(model: model)

            Section("Разделение стемов") {
                Toggle("Сохранять промежуточные стемы", isOn: Binding(
                    get: { model.preferences.keepIntermediateStems ?? false }, set: model.setKeepIntermediateStems
                ))
                .disabled(model.stem.isBusy)
                .quickHelp("Оставляет промежуточные WAV стемов и восстановленного микса.",
                           "Включите, если хотите сравнить этапы. На SSD потребуется больше места.")
            }

            Section("Модели ИИ") {
                QuickHelpPicker("Режим лицензирования", selection: Binding(
                    get: { model.commercialSafeOnly }, set: model.setCommercialSafeOnly
                ), choices: [
                    .init("Personal / Camp", false,
                          tip: .init("Открывает модели для личных проектов и кэмпа.",
                                     "Для релизного проекта проверьте условия весов либо включите Commercial Safe.")),
                    .init("Commercial Safe", true,
                          tip: .init("Оставляет профили с подтверждёнными разрешительными условиями.",
                                     "Перед релизом сверьте условия конкретных весов, голоса и референса."))
                ])
            }

            VocalStripSettingsSection(model: model)

            AUv3SettingsSection(plugin: model.auv3)

            Section("Telegram") {
                TextField("ID канала битов", text: $channel, prompt: Text("-100…"))
                    .quickHelp("Указывает, откуда бот получает новые биты.", "Введите отрицательный числовой ID канала и добавьте бота админом.")
                TextField("ID чата кэмпа", text: $campChat, prompt: Text("ID чата или @username"))
                    .quickHelp("Указывает чат для отправки баунсов.", "Для закрытого чата введите числовой ID и проверьте права бота.")
                SecureField("Токен бота", text: $token, prompt: Text("Токен от BotFather"))
                    .quickHelp("Сохраняет токен Telegram-бота в Связке ключей.",
                               "При смене ID оставьте поле пустым, чтобы сохранить текущий токен.")
                HStack {
                    Text("Пустое поле оставит токен из Связки ключей.")
                        .font(.caption).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                    Spacer()
                    Button("Сохранить", action: save)
                        .buttonStyle(.borderedProminent)
                        .quickHelp("Применяет настройки канала и чата.", "Перед отправкой проверьте нужный чат и имя последнего WAV в Camp Tools.")
                }
            }
            Section("Диагностика") {
                HStack {
                    Button("Экспортировать журнал", systemImage: "square.and.arrow.up", action: model.exportDiagnostics)
                        .disabled(model.exportingDiagnostics)
                        .quickHelp("Сохраняет журнал этой сессии StudioHub.",
                                   "При сбое приложите журнал вместе с названием пресета и форматом файла.")
                    if model.exportingDiagnostics { ProgressView().controlSize(.small) }
                }
            }
            Section {
                Button("Открыть руководство", systemImage: "book", action: model.openUserGuide)
                    .quickHelp("Открывает руководство StudioHub на русском.",
                               "Используйте оглавление, чтобы перейти к настройке SSD, Logic или Telegram.")
            }
        }
        .formStyle(.grouped)
        .safeAreaInset(edge: .top, spacing: 0) {
            if model.renderInProgress {
                Label("Часть настроек недоступна до завершения обработки.", systemImage: "lock")
                    .font(.callout).foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 22)
                    .padding(.vertical, 8)
                    .background(.bar)
            }
        }
        .safeAreaInset(edge: .bottom, spacing: 0) {
            if let notice = model.settingsNotice {
                NoticeLabel(notice: notice)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 22)
                    .padding(.vertical, 8)
                    .background(.bar)
            }
        }
        .onAppear {
            channel = model.preferences.channelID
            campChat = model.preferences.campChatID
        }
        .onDisappear { token = "" }
    }

    private func folder(_ title: String, url: URL?, tip: QuickHelpTip, action: @escaping () -> Void) -> some View {
        HStack {
            Text(title).fixedSize(horizontal: true, vertical: false)
            Spacer()
            if let url {
                Text(url.path(percentEncoded: false))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
            Button("Выбрать…", action: action)
                .accessibilityLabel("Выбрать · \(title)")
        }
        .quickHelp(tip, detail: url?.path(percentEncoded: false))
    }

    private func save() {
        if model.saveTelegram(channel: channel, campChat: campChat, token: token) { token = "" }
    }
}

struct NoticeLabel: View {
    let notice: StudioNotice

    var body: some View {
        if let details = notice.details, !details.isEmpty {
            StudioIssueView(notice.text, details: details)
        } else {
            Label(notice.text, systemImage: notice.isError ? "exclamationmark.circle" : "info.circle")
                .font(.callout)
                .foregroundStyle(notice.isError ? Color.orange : Color.secondary)
                .textSelection(.enabled)
        }
    }
}
