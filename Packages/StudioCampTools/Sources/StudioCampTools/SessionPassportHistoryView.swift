import ImageIO
import StudioQuickHelp
import SwiftUI

@MainActor struct SessionPassportHistoryView: View {
    let ssdRoot: URL?

    private static let pageSize = 60
    @State private var query = ""
    @State private var limit = pageSize
    @State private var refresh = 0
    @State private var results = Results.loading
    @State private var selected: SessionPassport?

    var body: some View {
        if let ssdRoot {
            if let selected {
                VStack(alignment: .leading, spacing: 0) {
                    Button("К истории", systemImage: "chevron.left") { self.selected = nil }
                        .padding(.horizontal, 20)
                        .padding(.vertical, 8)
                        .quickHelp("Возвращает к списку паспортов.", "Используйте поиск для другой версии трека.")
                    SessionPassportDetailView(passport: selected, ssdRoot: ssdRoot)
                }
            } else {
                let request = SearchRequest(root: ssdRoot, query: query, limit: limit, refresh: refresh)
                VStack(spacing: 0) {
                    HStack {
                        TextField("Поиск по названию трека", text: $query)
                            .labelsHidden()
                            .textFieldStyle(.roundedBorder)
                            .quickHelp("Ищет сохранённые паспорта по названию трека.",
                                       "Введите часть названия, чтобы найти все версии.")
                        Button("Обновить историю", systemImage: "arrow.clockwise") { refresh += 1 }
                            .labelStyle(.iconOnly)
                            .quickHelp("Обновляет список паспортов на SSD.",
                                       "Обновите после возвращения с другого компьютера или копирования сессии.")
                    }
                    .padding(.horizontal, 20)
                    .padding(.vertical, 8)
                    resultList
                }
                .onChange(of: query) { limit = Self.pageSize }
                .task(id: request) { await search(request) }
            }
        } else {
            ContentUnavailableView(
                "Подключите SSD StudioHub", systemImage: "externaldrive",
                description: Text("На нём хранится история паспортов сессий.")
            )
        }
    }

    @ViewBuilder private var resultList: some View {
        switch results {
        case .loading:
            ProgressView("Загружаем паспорта…").frame(maxWidth: .infinity, maxHeight: .infinity)
        case .failed(let message):
            StudioIssueView("Не удалось загрузить историю. Проверьте SSD и обновите список.", details: message)
                .padding()
        case .ready(let passports, _) where passports.isEmpty:
            if query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                ContentUnavailableView(
                    "Паспортов пока нет", systemImage: "doc.text",
                    description: Text("Здесь появятся сохранённые паспорта сессий.")
                )
            } else {
                ContentUnavailableView("Паспорта не найдены", systemImage: "magnifyingglass",
                                       description: Text("Измените запрос поиска."))
            }
        case .ready(let passports, let hasMore):
            List {
                ForEach(passports) { passport in
                    Button {
                        selected = passport
                    } label: {
                        HStack {
                            VStack(alignment: .leading, spacing: 3) {
                                Text(passport.trackTitle).font(.headline).lineLimit(2)
                                Text(passport.createdAt, format: .dateTime.year().month().day().hour().minute())
                                    .font(.subheadline)
                                    .foregroundStyle(.secondary)
                            }
                            Spacer()
                            Image(systemName: "chevron.right")
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(.tertiary)
                                .accessibilityHidden(true)
                        }
                        .padding(.vertical, 4)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .quickHelp("Открывает параметры и материалы сохранённой сессии.",
                               "Сверьте дату, если в истории несколько версий трека.")
                }
                if hasMore {
                    Button("Показать ещё паспорта") { limit += Self.pageSize }
                        .quickHelp("Показывает более ранние паспорта.", "Для конкретного трека воспользуйтесь поиском.")
                }
            }
            .listStyle(.inset)
        }
    }

    private func search(_ request: SearchRequest) async {
        do {
            if !request.query.isEmpty { try await Task.sleep(for: .milliseconds(170)) }
            let passports = try await SessionPassportStore(ssdRoot: request.root).search(request.query, limit: request.limit + 1)
            try Task.checkCancellation()
            results = .ready(Array(passports.prefix(request.limit)), hasMore: passports.count > request.limit)
        } catch {
            guard !Task.isCancelled else { return }
            results = .failed(error.localizedDescription)
        }
    }

    private struct SearchRequest: Equatable {
        let root: URL
        let query: String
        let limit: Int
        let refresh: Int
    }

    private enum Results {
        case loading
        case ready([SessionPassport], hasMore: Bool)
        case failed(String)
    }
}

@MainActor struct SessionPassportDetailView: View {
    let passport: SessionPassport
    let ssdRoot: URL

    @State private var assets: SessionPassportAssets?
    @State private var preview: CGImage?
    @State private var loadError: String?
    @State private var showFullSize = false
    @State private var fullSize: CGImage?
    @State private var fullSizeUnavailable = false

    var body: some View {
        Form {
            Section {
                Text(passport.trackTitle).font(.title2.weight(.semibold)).textSelection(.enabled)
                LabeledContent("Дата сохранения") {
                    Text(passport.createdAt, format: .dateTime.year().month().day().hour().minute())
                }
                LabeledContent("Папка проекта", value: passport.projectFolderPath).textSelection(.enabled)
            }

            Section("Снимок окна") { screenshot }

            Section("Запись") {
                LabeledContent("Тональность (Key)", value: passport.key ?? "—")
                LabeledContent("Темп", value: passport.bpm.map { "\($0.formatted(.number.grouping(.never))) BPM" } ?? "—")
                LabeledContent("Частота дискретизации", value: passport.sampleRate.map { "\($0.formatted(.number)) Гц" } ?? "—")
                LabeledContent("Микрофон", value: passport.micModel.isEmpty ? "—" : passport.micModel)
                LabeledContent("Гейн предусилителя", value: passport.preampGain.isEmpty ? "—" : passport.preampGain)
            }

            notes("Цепочка UAD", passport.uadChainNotes)
            notes("Цепочка в DAW", passport.dawChainNotes)
            notes("Заметки по сдаче", passport.deliveryNotes)
            if let lyrics = assets?.lyricsText {
                Section("Текст из Camp Lyrics") {
                    Text(lyrics).textSelection(.enabled)
                }
            }
        }
        .formStyle(.grouped)
        .task(id: ssdRoot) { await loadAssets() }
    }

    @ViewBuilder private var screenshot: some View {
        if let preview {
            if showFullSize, let fullSize {
                ScrollView([.horizontal, .vertical]) {
                    chainImage(fullSize)
                }
                .frame(height: 360)
            } else {
                chainImage(preview)
                    .resizable()
                    .scaledToFit()
                    .frame(maxWidth: .infinity, maxHeight: 360, alignment: .leading)
            }
            if fullSizeUnavailable {
                Text("Не удалось открыть снимок в полном размере.").foregroundStyle(.secondary)
            }
            Button(showFullSize ? "Вписать снимок" : "Полный размер") { showFullSize.toggle() }
                .task(id: showFullSize) { await loadFullSize() }
                .quickHelp("Переключает размер снимка цепочки.", "Откройте полный размер, чтобы прочитать значения плагинов.")
        } else if let loadError {
            StudioIssueView("Не удалось открыть сохранённые материалы сессии.", details: loadError)
        } else if let assets {
            Text(assets.screenshotPNG == nil ? "Снимок не сохранён" : "Не удалось прочитать снимок.")
                .foregroundStyle(.secondary)
        } else {
            ProgressView("Загружаем материалы сессии…").controlSize(.small)
        }
    }

    private func chainImage(_ image: CGImage) -> Image {
        Image(image, scale: 1, label: Text("Сохранённый снимок цепочки плагинов"))
    }

    @ViewBuilder private func notes(_ heading: String, _ text: String) -> some View {
        if !text.isEmpty {
            Section(heading) { Text(text).textSelection(.enabled) }
        }
    }

    private func loadAssets() async {
        assets = nil
        preview = nil
        loadError = nil
        showFullSize = false
        fullSize = nil
        fullSizeUnavailable = false
        do {
            let loaded = try await SessionPassportStore(ssdRoot: ssdRoot).assets(for: passport.id)
            let thumbnail = await Task.detached(priority: .userInitiated) {
                loaded?.screenshotPNG.flatMap(Self.thumbnail)
            }.value
            try Task.checkCancellation()
            assets = loaded
            preview = thumbnail
            loadError = loaded == nil ? "Сохранённые материалы недоступны." : nil
        } catch {
            guard !Task.isCancelled else { return }
            loadError = error.localizedDescription
        }
    }

    private func loadFullSize() async {
        guard showFullSize, fullSize == nil, let png = assets?.screenshotPNG else { return }
        fullSizeUnavailable = false
        let image = await Task.detached(priority: .userInitiated) {
            guard let source = CGImageSourceCreateWithData(png as CFData, nil) else { return nil as CGImage? }
            return CGImageSourceCreateImageAtIndex(source, 0, nil)
        }.value
        guard !Task.isCancelled else { return }
        fullSize = image
        if image == nil {
            showFullSize = false
            fullSizeUnavailable = true
        }
    }

    nonisolated private static func thumbnail(_ data: Data) -> CGImage? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil) else { return nil }
        let options = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: 1600,
        ] as CFDictionary
        return CGImageSourceCreateThumbnailAtIndex(source, 0, options)
    }
}
