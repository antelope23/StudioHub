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
                    Button("Back to History", systemImage: "chevron.left") { self.selected = nil }
                        .padding(.horizontal, 20)
                        .padding(.vertical, 8)
                        .quickHelp("Возвращает к списку паспортов.", "Используйте поиск для другой версии трека.")
                    SessionPassportDetailView(passport: selected, ssdRoot: ssdRoot)
                }
            } else {
                let request = SearchRequest(root: ssdRoot, query: query, limit: limit, refresh: refresh)
                VStack(spacing: 0) {
                    HStack {
                        TextField("Search track titles", text: $query, prompt: Text("Search track titles"))
                            .labelsHidden()
                            .textFieldStyle(.roundedBorder)
                            .quickHelp("Ищет сохранённые паспорта по названию трека.",
                                       "Введите часть названия, чтобы найти все версии.")
                        Button("Refresh History", systemImage: "arrow.clockwise") { refresh += 1 }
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
                "StudioHub SSD required", systemImage: "externaldrive",
                description: Text("Connect the StudioHub SSD to browse saved passports.")
            )
        }
    }

    @ViewBuilder private var resultList: some View {
        switch results {
        case .loading:
            ProgressView("Loading passports…").frame(maxWidth: .infinity, maxHeight: .infinity)
        case .failed(let message):
            ContentUnavailableView("History unavailable", systemImage: "exclamationmark.circle", description: Text(message))
        case .ready(let passports, _) where passports.isEmpty:
            if query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                ContentUnavailableView(
                    "No passports yet", systemImage: "doc.text",
                    description: Text("Saved passports will appear here.")
                )
            } else {
                ContentUnavailableView.search(text: query)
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
                    Button("Load More Passports") { limit += Self.pageSize }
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
                LabeledContent("Captured") {
                    Text(passport.createdAt, format: .dateTime.year().month().day().hour().minute())
                }
                LabeledContent("Project folder", value: passport.projectFolderPath).textSelection(.enabled)
            }

            Section("Window screenshot") { screenshot }

            Section("Recording") {
                LabeledContent("Key", value: passport.key ?? "—")
                LabeledContent("Tempo", value: passport.bpm.map { "\($0.formatted(.number.grouping(.never))) BPM" } ?? "—")
                LabeledContent("Sample rate", value: passport.sampleRate.map { "\($0.formatted(.number)) Hz" } ?? "—")
                LabeledContent("Microphone", value: passport.micModel.isEmpty ? "—" : passport.micModel)
                LabeledContent("Preamp gain", value: passport.preampGain.isEmpty ? "—" : passport.preampGain)
            }

            notes("UAD chain", passport.uadChainNotes)
            notes("DAW chain", passport.dawChainNotes)
            notes("Delivery notes", passport.deliveryNotes)
            if let lyrics = assets?.lyricsText {
                Section("Camp Lyrics snapshot") {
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
                Text("The full-size screenshot is unreadable.").foregroundStyle(.secondary)
            }
            Button(showFullSize ? "Fit Preview" : "View Full Size") { showFullSize.toggle() }
                .task(id: showFullSize) { await loadFullSize() }
                .quickHelp("Переключает размер снимка цепочки.", "Откройте полный размер, чтобы прочитать значения плагинов.")
        } else if let loadError {
            Label(loadError, systemImage: "exclamationmark.circle").foregroundStyle(.secondary)
        } else if let assets {
            Text(assets.screenshotPNG == nil ? "No screenshot saved" : "Screenshot preview is unreadable.")
                .foregroundStyle(.secondary)
        } else {
            ProgressView("Loading saved assets…").controlSize(.small)
        }
    }

    private func chainImage(_ image: CGImage) -> Image {
        Image(image, scale: 1, label: Text("Saved plug-in chain screenshot"))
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
            loadError = loaded == nil ? "The saved assets are unavailable." : nil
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
