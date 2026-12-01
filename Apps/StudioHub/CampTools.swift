import Observation
import StudioAudioCapture
import StudioCampTools
import StudioLibrary
import StudioQuickHelp
import SwiftUI

@MainActor @Observable
final class CampTools {
    var bounceNote = ""
    private(set) var readyBounce: URL?
    private(set) var isSending = false
    private(set) var bounceNotice: StudioNotice?
    private(set) var shortcutNotice: StudioNotice?
    private(set) var lyrics: CampLyricsSession?
    private(set) var lyricsError: String?
    private(set) var lyricsAvailable = false
    private(set) var activeBeat: BeatTrack?

    @ObservationIgnored private var bounceFolder: URL?
    @ObservationIgnored private var bot: CampBounceBot?
    @ObservationIgnored private var watchTask: Task<Void, Never>?
    @ObservationIgnored private var chatID = ""
    @ObservationIgnored private var beatID: String?

    func configure(chatID: String) {
        self.chatID = chatID
    }

    func watch(_ folder: URL?, tokenStore: CampBounceTokenStore) {
        if folder == bounceFolder, bot != nil { return }
        watchTask?.cancel()
        bot?.stop()
        bot = nil
        bounceFolder = folder
        readyBounce = nil
        isSending = false
        bounceNotice = nil
        shortcutNotice = nil
        guard let folder else { return }
        let bot = CampBounceBot(bouncesFolder: folder, tokenStore: tokenStore, analyzeBounce: Self.analyzeBounce)
        do {
            try bot.start()
            self.bot = bot
        } catch {
            bounceNotice = StudioNotice(text: error.localizedDescription, isError: true)
            return
        }
        do {
            try bot.registerGlobalHotKey(delivery: { [weak self] _ in self?.beginDelivery() },
                                         onResult: { [weak self] result in self?.finishDelivery(result) })
        } catch {
            shortcutNotice = StudioNotice(text: error.localizedDescription, isError: true)
        }
        watchTask = Task { [weak self, weak bot] in
            while !Task.isCancelled, let self, let bot {
                readyBounce = bot.readyBounce
                try? await Task.sleep(for: .milliseconds(500))
            }
        }
    }

    func sendBounce() {
        guard let bot else {
            bounceNotice = StudioNotice(text: "Choose the Logic Bounces folder in Camp Tools.", isError: true)
            return
        }
        guard let delivery = beginDelivery() else { return }
        Task { [weak self, bot] in
            let result: Result<CampBounceReceipt, any Error>
            do { result = .success(try await bot.sendLatest(delivery)) }
            catch { result = .failure(error) }
            if let self, self.bot === bot { finishDelivery(result) }
        }
    }

    private func beginDelivery() -> CampBounceDelivery? {
        guard !isSending else { return nil }
        guard !chatID.isEmpty else {
            bounceNotice = StudioNotice(text: "Set the camp chat ID in Settings.", isError: true)
            return nil
        }
        isSending = true
        bounceNotice = nil
        return CampBounceDelivery(chatID: chatID, note: bounceNote)
    }

    private func finishDelivery(_ result: Result<CampBounceReceipt, any Error>) {
        isSending = false
        switch result {
        case .success(let receipt):
            bounceNotice = StudioNotice(text: "Sent \(receipt.bounce.lastPathComponent) to Telegram.")
        case .failure(let error):
            bounceNotice = StudioNotice(text: error.localizedDescription, isError: true)
        }
    }

    func setBeat(_ beat: BeatTrack, id: String) {
        activeBeat = beat
        beatID = id
        if lyricsAvailable, let folder = lyrics?.project.folder { setProjectFolder(folder) }
    }

    @discardableResult func setProjectFolder(_ folder: URL?) -> Bool {
        guard let folder else { return false }
        let project = CampLyricsProject(folder: folder, title: folder.lastPathComponent,
                                       beatID: beatID, beatTitle: activeBeat?.title)
        do {
            if let lyrics {
                try lyrics.openProject(project)
            } else {
                lyrics = try CampLyricsSession(project: project)
            }
            lyricsAvailable = true
            lyricsError = nil
            return true
        } catch {
            lyricsError = error.localizedDescription
            return false
        }
    }

    func updateLyricsStorage(_ folder: URL?) {
        guard let folder else {
            lyricsAvailable = false
            lyrics?.suspendProjectStorage()
            return
        }
        do {
            if let lyrics, !lyricsAvailable || lyrics.project.folder != folder {
                try lyrics.resumeProjectStorage(at: folder)
            }
            setProjectFolder(folder)
        } catch {
            lyricsAvailable = false
            lyricsError = error.localizedDescription
        }
    }

    func prepareToQuit() {
        if lyricsAvailable { try? lyrics?.save() }
        lyrics?.stopSharing()
        bot?.stop()
    }
    nonisolated private static func analyzeBounce(_ url: URL) async -> CampBounceMetadata {
        let analysis = Task.detached(priority: .utility) { try? AudioFileAnalysis.read(url) }
        let result = await withTaskCancellationHandler { await analysis.value } onCancel: { analysis.cancel() }
        return CampBounceMetadata(bpm: result?.bpm.map { $0.rounded() }, key: result?.key?.name,
                                  lufs: result?.integratedLUFS)
    }
}

struct CampToolsView: View {
    let model: StudioHubModel

    @State private var section = Section.bounceAndLyrics
    @State private var hasOpenedPassport = false

    var body: some View {
        VStack(spacing: 0) {
            QuickHelpSegments("Camp Tools", selection: $section, choices: [
                .init("Bounce & Lyrics", .bounceAndLyrics, tip: .init("Отправляет баунсы и показывает текст артисту.",
                                                                     "Заранее выберите папку баунсов и папку текущей сессии.")),
                .init("Session Passport", .passport, tip: .init("Сохраняет параметры сессии для следующего захода.",
                                                               "Запишите тракт и сделайте снимок нужного окна до закрытия проекта."))
            ])
            .frame(maxWidth: 820, alignment: .leading)
            .padding(.horizontal, 18)
            .padding(.vertical, 10)
            .frame(maxWidth: .infinity)

            Divider()

            ZStack {
                CampBounceLyricsView(model: model)
                    .opacity(section == .bounceAndLyrics ? 1 : 0)
                    .disabled(section != .bounceAndLyrics)
                    .allowsHitTesting(section == .bounceAndLyrics)
                    .accessibilityHidden(section != .bounceAndLyrics)

                if section == .passport || hasOpenedPassport {
                    SessionPassportView(
                        ssdRoot: model.ssdRoot,
                        lyricsSession: lyricsSession,
                        key: model.capture.key,
                        bpm: model.capture.bpm,
                        sampleRate: model.capture.effectiveSampleRate
                    )
                    .frame(maxWidth: 820, maxHeight: .infinity)
                    .opacity(section == .passport ? 1 : 0)
                    .disabled(section != .passport)
                    .allowsHitTesting(section == .passport)
                    .accessibilityHidden(section != .passport)
                }
            }
        }
        .onChange(of: section) {
            // Keep the form mounted after the first visit so switching sections preserves its draft.
            if section == .passport { hasOpenedPassport = true }
        }
    }

    private var lyricsSession: CampLyricsSession? {
        // Keep the project identity stable while the SSD is temporarily offline.
        model.camp.lyricsAvailable || model.ssdRoot == nil ? model.camp.lyrics : nil
    }

    private enum Section: Hashable {
        case bounceAndLyrics, passport
    }
}

private struct CampBounceLyricsView: View {
    let model: StudioHubModel
    private var camp: CampTools { model.camp }

    var body: some View {
        @Bindable var camp = camp
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                GroupBox("Camp Bounce Bot") {
                    VStack(alignment: .leading, spacing: 12) {
                        HStack {
                            folderLabel("Bounces", url: model.resolve(model.preferences.bounces))
                            Spacer()
                            Button("Choose Bounces…", action: model.chooseBounces)
                                .disabled(model.isCleaningSSDCache)
                                .quickHelp("Задаёт папку с готовыми баунсами Logic.",
                                           "Укажите ту же папку, куда Logic экспортирует WAV.")
                        }
                        Text(camp.readyBounce?.lastPathComponent ?? "Waiting for a finished WAV bounce")
                            .font(.headline).lineLimit(1).truncationMode(.middle)
                            .quickHelp("Показывает последний готовый WAV для отправки.",
                                       "Сверьте имя версии и дождитесь, пока Logic допишет файл.")
                        Text("Measures key, tempo and integrated LUFS from the WAV when you send.")
                            .font(.callout).foregroundStyle(.secondary)
                        TextField("Optional note", text: $camp.bounceNote)
                            .textFieldStyle(.roundedBorder)
                            .quickHelp("Добавляет пометку к сообщению в чате кэмпа.",
                                       "Укажите версию и что послушать, например «v3, новый припев».")
                        HStack {
                            Button("Send Latest Bounce", systemImage: "paperplane", action: camp.sendBounce)
                                .buttonStyle(.borderedProminent)
                                .disabled(camp.isSending || camp.readyBounce == nil)
                                .quickHelp("Отправляет M4A текущего баунса в Telegram.",
                                           "Проверьте имя файла и настроенный чат перед отправкой или нажатием ⌘⇧B.")
                            if camp.isSending {
                                ProgressView().controlSize(.small)
                                Text("Sending…").foregroundStyle(.secondary)
                            } else {
                                Text("⌘⇧B").foregroundStyle(.secondary)
                            }
                        }
                        if let notice = camp.bounceNotice { NoticeLabel(notice: notice) }
                        if let notice = camp.shortcutNotice { NoticeLabel(notice: notice) }
                    }
                    .padding(8)
                }

                GroupBox {
                    VStack(alignment: .leading, spacing: 10) {
                        HStack {
                            folderLabel("Project folder", url: camp.lyrics?.project.folder)
                            Spacer()
                            Button("Choose Project…", action: model.chooseLyricsProject)
                                .disabled(model.isCleaningSSDCache)
                                .quickHelp("Выбирает папку, в которой сохраняется текст.",
                                           "Укажите папку сессии и выберите нужный бит для отдельного черновика.")
                        }
                        .padding(.horizontal, 8).padding(.top, 8)
                        if let error = camp.lyricsError {
                            NoticeLabel(notice: StudioNotice(text: error, isError: true)).padding(.horizontal, 8)
                        }
                        if let session = camp.lyrics, camp.lyricsAvailable {
                            CampLyricsEditor(session: session)
                            if let index = session.punchInLine, session.lines.indices.contains(index) {
                                Label(session.lines[index].isEmpty ? "Punch-in on blank line" : session.lines[index],
                                      systemImage: "record.circle")
                                    .font(.callout.weight(.medium))
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                    .padding(10)
                                    .background(.orange.opacity(0.15), in: RoundedRectangle(cornerRadius: 8))
                                    .accessibilityLabel("Punch-in line \(index + 1), \(session.lines[index])")
                                    .quickHelp("Показывает строку, с которой начнётся дубль.",
                                               "Выберите первую строку нужной фразы перед записью.")
                                    .padding([.horizontal, .bottom], 8)
                            }
                        } else if camp.lyrics != nil {
                            Text("Reconnect the project folder to resume editing and sharing.")
                                .foregroundStyle(.secondary).padding(8)
                        } else {
                            Text("Choose the project folder to edit lyrics and share the teleprompter.")
                                .foregroundStyle(.secondary)
                                .padding(8)
                        }
                    }
                } label: {
                    Label("Camp Lyrics Sync", systemImage: "text.alignleft")
                }
            }
            .frame(maxWidth: 820)
            .padding(18)
            .frame(maxWidth: .infinity)
        }
    }

    private func folderLabel(_ title: String, url: URL?) -> some View {
        Label(url?.path(percentEncoded: false) ?? title, systemImage: "folder")
            .font(.callout).foregroundStyle(.secondary)
            .lineLimit(1).truncationMode(.middle)
            .help(url?.path(percentEncoded: false) ?? title)
    }
}
