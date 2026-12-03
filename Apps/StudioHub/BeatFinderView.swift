import StudioLibrary
import StudioQuickHelp
import SwiftUI
import UniformTypeIdentifiers

struct BeatFinderView: View {
    let model: StudioHubModel
    @State private var search = ""
    @State private var key: BeatKey?
    @State private var minBPM = ""
    @State private var maxBPM = ""
    @State private var limit = 150
    @State private var tracks: [BeatTrack] = []
    @State private var displayedFilters: Filters?
    @State private var more = false
    @State private var queryError: StudioNotice?
    @State private var selection: String?
    @State private var audition = BeatAudition()
    @State private var auditionFileVersion: BeatFileVersion?
    @State private var sectionResult: (path: String, sections: [BeatSection], error: String?)?

    private struct Filters: Hashable {
        var search: String
        var key: BeatKey?
        var minimum: String
        var maximum: String

        func tempoRange() throws -> ClosedRange<Double>? {
            if minimum.isEmpty && maximum.isEmpty { return nil }
            let lower = minimum.isEmpty ? 0 : Double(minimum.replacingOccurrences(of: ",", with: "."))
            let upper = maximum.isEmpty ? Double.greatestFiniteMagnitude : Double(maximum.replacingOccurrences(of: ",", with: "."))
            guard let lower, let upper, lower.isFinite, upper.isFinite, lower >= 0, upper >= lower else {
                throw CocoaError(.formatting)
            }
            return lower...upper
        }
    }

    private struct Query: Equatable {
        var filters: Filters
        var revision: Int
        var limit: Int
    }

    private var filters: Filters {
        Filters(search: search, key: key, minimum: minBPM.trimmingCharacters(in: .whitespacesAndNewlines),
                maximum: maxBPM.trimmingCharacters(in: .whitespacesAndNewlines))
    }

    private var selectedTrack: BeatTrack? { tracks.first { $0.path == selection } }
    private var selectedSections: [BeatSection] {
        guard let sectionResult, sectionResult.path == selection else { return [] }
        return sectionResult.sections
    }
    private var drop: Double? {
        selectedTrack?.dropSeconds ?? selectedSections.first {
            $0.segment.label.caseInsensitiveCompare("drop") == .orderedSame
        }?.segment.startSeconds
    }
    private var rowSelection: Binding<String?> {
        Binding(get: { selection }, set: select)
    }

    var body: some View {
        if model.tab == .beats {
            workspace
        }
    }

    private var workspace: some View {
        let request = Query(filters: filters, revision: model.beats.revision, limit: limit)
        return VStack(spacing: 0) {
            searchBar
            Divider()
            if model.beats.opening {
                ProgressView("Открываем каталог битов…").frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if model.ssdRoot == nil {
                ContentUnavailableView {
                    Label("Подключите SSD StudioHub", systemImage: "externaldrive.badge.xmark")
                } actions: {
                    Button("Открыть настройки") { model.tab = .settings }
                        .quickHelp("Открывает настройки хранилища.", "Подключите SSD и укажите папку StudioHub в разделе «Хранилище».")
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if model.beats.library == nil {
                ContentUnavailableView {
                    Label("Каталог недоступен", systemImage: "externaldrive.badge.exclamationmark")
                } actions: {
                    Button("Повторить подключение", action: model.retryBeatCatalog)
                    Button("Открыть настройки") { model.tab = .settings }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                HSplitView {
                    results
                        .frame(minWidth: 310, idealWidth: 365, maxWidth: 430, maxHeight: .infinity)
                        .background(Color(nsColor: .controlBackgroundColor))
                    Group {
                        if let track = selectedTrack, let library = model.beats.library {
                            BeatDetail(model: model, track: track, library: library, audition: audition,
                                       sections: selectedSections, drop: drop,
                                       segmentsError: sectionResult?.path == track.path ? sectionResult?.error : nil,
                                       prepareAudition: { prepareAudition(for: track) })
                                .task(id: model.beats.revision) { await loadSections(for: track, in: library) }
                                .id(track.path)
                        } else {
                            ContentUnavailableView("Выберите бит для прослушивания", systemImage: "headphones")
                        }
                    }
                    .frame(minWidth: 370, maxWidth: .infinity, maxHeight: .infinity)
                    .layoutPriority(1)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
            Divider()
            statusBar
        }
        .task(id: request) {
            await refresh(request)
        }
        .background {
            BeatFinderShortcuts(isActive: model.tab == .beats && model.beats.library != nil, perform: handleShortcut)
        }
        .onChange(of: filters) { limit = 150 }
        .onChange(of: selectedTrack) { previous, track in
            if let track {
                if previous?.path == track.path {
                    model.updateActiveBeat(track)
                } else if model.beats.selectedBeat?.path != track.path {
                    model.selectBeat(track)
                }
            } else {
                select(nil)
            }
        }
        .onDisappear(perform: pauseAudition)
    }

    private var searchBar: some View {
        HStack(spacing: 12) {
            TextField("Название, артист или теги", text: $search)
                .textFieldStyle(.roundedBorder)
                .accessibilityLabel("Поиск битов")
                .quickHelp("Ищет по названию, артисту и тегам.", "Начните с одного слова, затем сузьте поиск по BPM и тональности.")
            Picker("Тональность", selection: $key) {
                Text("Любая").tag(nil as BeatKey?)
                Divider()
                ForEach(BeatKey.all) { key in
                    Text(key.label).tag(Optional(key))
                }
            }
            .frame(width: 245)
            .quickHelp("Оставляет биты в выбранной тональности.",
                       "Сверьте тональность с вокалом и используйте Camelot для поиска совместимых битов.")
            HStack(spacing: 6) {
                Text("BPM").foregroundStyle(.secondary)
                TextField("От", text: $minBPM).accessibilityLabel("Минимум BPM")
                    .quickHelp("Задаёт нижнюю границу темпа.", "Начните с диапазона около темпа проекта.")
                TextField("До", text: $maxBPM).accessibilityLabel("Максимум BPM")
                    .quickHelp("Задаёт верхнюю границу темпа.", "Проверьте половинный темп для трэпа, например 70 и 140 BPM.")
            }
            .textFieldStyle(.roundedBorder)
            .frame(width: 150)
        }
        .padding(.horizontal, 22)
        .padding(.vertical, 12)
    }

    @ViewBuilder private var results: some View {
        if let queryError {
            NoticeLabel(notice: queryError).padding()
        } else if tracks.isEmpty {
            let unfiltered = search.isEmpty && key == nil && minBPM.isEmpty && maxBPM.isEmpty
            ContentUnavailableView(
                unfiltered ? "Каталог пока пуст" : "Биты не найдены",
                systemImage: unfiltered ? "waveform" : "magnifyingglass",
                description: Text(unfiltered ? "Добавьте аудио в папку битов или настройте синхронизацию Telegram."
                                  : "Измените запрос или фильтры.")
            )
        } else {
            VStack(spacing: 0) {
                ScrollViewReader { scroll in
                    List(selection: rowSelection) {
                        ForEach(tracks, id: \.path) { track in
                            BeatRow(track: track)
                                .onDrag { beatFileProvider(track) }
                                .onTapGesture { play(track) }
                                .listRowInsets(EdgeInsets())
                                .onHover { if $0 { model.beats.promote(track) } }
                                .quickHelp("Выбирает бит и запускает прослушивание.",
                                           "Используйте ↑/↓ для выбора и пробел для Play/Pause. Бит можно перетащить в Logic.")
                                .id(track.path)
                                .tag(track.path)
                        }
                    }
                    // Give a different filtered result set its own native table. Reusing the
                    // table while restoring rows can reenter its AppKit selection delegate.
                    .id(displayedFilters)
                    .listStyle(.inset)
                    .scrollContentBackground(.hidden)
                    .onChange(of: selection) { _, path in
                        if let path { scroll.scrollTo(path) }
                    }
                }
                if more {
                    Divider()
                    Button("Загрузить ещё") { limit += 150 }
                        .padding(10)
                        .quickHelp("Загружает следующую страницу результатов.", "Сузьте фильтры, чтобы быстрее найти подходящий бит.")
                }
            }
        }
    }

    private func select(_ path: String?) {
        guard path != selection else { return }
        audition.close()
        sectionResult = nil
        selection = path
        model.selectBeat(selectedTrack)
    }

    private func prepareAudition(for track: BeatTrack) {
        let url = URL(fileURLWithPath: track.path)
        guard audition.fileURL != url || auditionFileVersion != track.fileVersion else { return }
        audition.prepare(url)
        auditionFileVersion = track.fileVersion
    }

    private func play(_ track: BeatTrack) {
        select(track.path)
        prepareAudition(for: track)
        guard !audition.isPlaying, !audition.isWaitingForLoudness else { return }
        audition.play(from: 0)
    }

    private func pauseAudition() {
        if audition.isPlaying || audition.isWaitingForLoudness { audition.togglePlayback() }
    }

    private func handleShortcut(_ action: BeatFinderShortcuts.Action) -> Bool {
        switch action {
        case .previousBeat: return selectAdjacentBeat(-1)
        case .nextBeat: return selectAdjacentBeat(1)
        default: break
        }
        guard audition.fileURL?.path == selection, audition.isReady else { return false }
        switch action {
        case .playPause: audition.togglePlayback()
        case .backward: audition.seek(to: audition.currentTime - 5)
        case .forward: audition.seek(to: audition.currentTime + 5)
        case .drop:
            guard let drop, (0..<audition.duration).contains(drop) else { return false }
            audition.play(from: drop)
        case .previousBeat, .nextBeat: return false
        }
        return true
    }

    private func selectAdjacentBeat(_ direction: Int) -> Bool {
        guard !tracks.isEmpty else { return false }
        let current = tracks.firstIndex { $0.path == selection }
        let next = current.map { min(tracks.count - 1, max(0, $0 + direction)) }
            ?? (direction > 0 ? 0 : tracks.count - 1)
        select(tracks[next].path)
        return true
    }

    private func loadSections(for track: BeatTrack, in library: BeatLibrary) async {
        guard let id = track.id else { return }
        do {
            let segments = try await library.segments(for: id)
            guard !Task.isCancelled, selection == track.path else { return }
            sectionResult = (track.path, BeatSection.numbered(segments), nil)
        } catch {
            guard !Task.isCancelled, selection == track.path else { return }
            sectionResult = (track.path, selectedSections, error.localizedDescription)
        }
    }

    private var statusBar: some View {
        VStack(alignment: .leading, spacing: 6) {
            if let notice = model.beats.notice { NoticeLabel(notice: notice) }
            HStack {
                Label("Синхронизация Telegram", systemImage: "arrow.triangle.2.circlepath")
                    .fontWeight(.medium)
                    .quickHelp("Отслеживает импорт новых битов из канала.",
                               "Для старых постов или больших WAV используйте папку загрузок Telegram.")
                Text(model.beats.telegramStatus)
                    .foregroundStyle(model.beats.telegramHasError ? Color.orange : Color.secondary)
                    .lineLimit(1)
                    .help(model.beats.telegramStatus)
                Spacer()
                Text(model.ssdTitle).foregroundStyle(.secondary)
                    .quickHelp("Показывает доступность библиотеки на SSD.", "Изменить путь можно в Settings → Хранилище.")
            }
            .font(.callout)
        }
        .padding(.horizontal, 22).padding(.vertical, 10)
    }

    private func refresh(_ query: Query) async {
        guard let library = model.beats.library else {
            tracks = []
            more = false
            queryError = nil
            return
        }
        let bpm: ClosedRange<Double>?
        do {
            bpm = try query.filters.tempoRange()
        } catch {
            queryError = .init(text: "Проверьте диапазон BPM. Верхняя граница должна быть не ниже нижней.", isError: true)
            tracks = []
            more = false
            return
        }
        do {
            try await Task.sleep(for: .milliseconds(120))
            let matches = try await library.browse(search: query.filters.search, keys: query.filters.key?.aliases ?? [],
                                                  bpm: bpm, in: model.beats.folder, limit: query.limit + 1)
            try Task.checkCancellation()
            displayedFilters = query.filters
            tracks = Array(matches.prefix(query.limit))
            more = matches.count > query.limit
            queryError = nil
        } catch {
            guard !Task.isCancelled else { return }
            queryError = .init(text: "Не удалось загрузить список битов.", isError: true, details: error.localizedDescription)
            tracks = []
            more = false
        }
    }
}

private struct BeatKey: Hashable, Identifiable {
    let pitch: Int
    let minor: Bool
    var id: Self { self }
    private static let names = [
        ["C", "B#"], ["Db", "C#"], ["D"], ["Eb", "D#"], ["E", "Fb"], ["F", "E#"],
        ["F#", "Gb"], ["G"], ["Ab", "G#"], ["A"], ["Bb", "A#"], ["B", "Cb"],
    ]
    private static let majorWheel = [8, 3, 10, 5, 12, 7, 2, 9, 4, 11, 6, 1]
    private static let minorWheel = [5, 12, 7, 2, 9, 4, 11, 6, 1, 8, 3, 10]
    static let all = [true, false].flatMap { minor in names.indices.map { Self(pitch: $0, minor: minor) } }

    private var mode: String { minor ? "minor" : "major" }
    private var modeTitle: String { minor ? "минор" : "мажор" }
    var camelot: String { minor ? "\(Self.minorWheel[pitch])A" : "\(Self.majorWheel[pitch])B" }
    var label: String { "\(Self.names[pitch][0]) \(modeTitle) · \(camelot)" }

    var aliases: [String] {
        Self.names[pitch].flatMap { note in
            let unicode = note.replacingOccurrences(of: "#", with: "♯").replacingOccurrences(of: "b", with: "♭")
            return note == unicode ? ["\(note) \(mode)"] : ["\(note) \(mode)", "\(unicode) \(mode)"]
        }
    }

    static func title(_ value: String?) -> String {
        guard let value else { return "Тональность —" }
        guard let match = all.first(where: { $0.aliases.contains { $0.caseInsensitiveCompare(value) == .orderedSame } })
        else { return value }
        let title = value.replacingOccurrences(of: match.mode, with: match.modeTitle, options: .caseInsensitive)
        return "\(title) · \(match.camelot)"
    }
}

private struct BeatRow: View {
    let track: BeatTrack

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            Text(track.title).font(.body.weight(.medium)).lineLimit(1)
            HStack(spacing: 8) {
                Text(StudioReadout.bpm(track.bpm)).monospacedDigit()
                Text(BeatKey.title(track.musicalKey)).lineLimit(1)
                Spacer(minLength: 6)
                if let bitrate = track.lowMP3Bitrate {
                    AudioFormatBadge(text: "MP3 · \(bitrate)k", highlighted: true)
                        .accessibilityLabel("MP3, \(bitrate) кбит/с")
                } else if let format = track.losslessFormatBadge {
                    AudioFormatBadge(text: format)
                }
            }
            .font(.caption)
            .foregroundStyle(.secondary)
        }
        .padding(.vertical, 5)
        .padding(.horizontal, 12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .contentShape(Rectangle())
    }
}

struct AudioFormatBadge: View {
    let text: String
    var highlighted = false
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        let amber = colorScheme == .dark ? Color.orange : Color(red: 0.56, green: 0.25, blue: 0.03)
        return Text(text)
            .font(.caption2.weight(.semibold))
            .monospacedDigit()
            .foregroundStyle(highlighted ? amber : Color.secondary)
            .padding(.horizontal, 6).padding(.vertical, 2)
            .background(highlighted ? Color.orange.opacity(0.15) : Color.secondary.opacity(0.10), in: Capsule())
            .fixedSize()
    }
}

private func beatFileProvider(_ track: BeatTrack) -> NSItemProvider {
    let url = URL(fileURLWithPath: track.path)
    return NSItemProvider(item: url as NSURL, typeIdentifier: UTType.fileURL.identifier)
}

private struct BeatDetail: View {
    let model: StudioHubModel
    let track: BeatTrack
    let library: BeatLibrary
    let audition: BeatAudition
    let sections: [BeatSection]
    let drop: Double?
    let segmentsError: String?
    let prepareAudition: () -> Void
    @State private var preview: BeatPreview?
    @State private var waveformError: String?
    @State private var sourceUnavailable = false
    @State private var changingTempo = false
    @State private var sendingReference = false
    @State private var referenceNotice: StudioNotice?

    private var fileURL: URL { URL(fileURLWithPath: track.path) }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                VStack(alignment: .leading, spacing: 6) {
                    Text(track.title).font(.title2.weight(.semibold)).textSelection(.enabled)
                    if let artist = track.artist { Text(artist).foregroundStyle(.secondary) }
                    HStack(spacing: 10) {
                        Text(BeatKey.title(track.musicalKey))
                        Text(StudioReadout.bpm(track.bpm)).monospacedDigit()
                        if track.id != nil, let tempo = track.tempo { halfSpeedButton(tempo) }
                    }
                    .font(.callout)
                    Text(technicalMetadata)
                        .font(.caption)
                        .monospacedDigit()
                        .foregroundStyle(.secondary)
                        .textSelection(.enabled)
                }

                if let preview {
                    WaveformView(preview: preview, sections: sections, drop: drop, audition: audition)
                } else if let waveformError {
                    NoticeLabel(notice: .init(text: sourceUnavailable ? "Аудиофайл недоступен. Проверьте путь к биту на SSD."
                                                                      : "Не удалось прочитать форму волны.",
                                              isError: true, details: waveformError))
                        .frame(minHeight: 115)
                } else {
                    ProgressView("Читаем волну…").frame(maxWidth: .infinity, minHeight: 115)
                }
                if let segmentsError {
                    NoticeLabel(notice: .init(text: "Не удалось загрузить секции бита.", isError: true, details: segmentsError))
                }

                playerControls
                if waveformError == nil, let error = audition.error {
                    NoticeLabel(notice: .init(text: "Не удалось воспроизвести бит. Проверьте файл и аудиовыход.",
                                              isError: true, details: error))
                }
                Divider()
                HStack {
                    Button("Добавить в очередь стемов", systemImage: "arrow.right", action: { model.sendToStemStudio(track) })
                        .disabled(model.stem.isBusy || track.isMissing || sourceUnavailable)
                        .quickHelp("Добавляет бит в очередь разделения стемов.",
                                   "Для первой проверки выберите «Быстрое прослушивание» или Balanced.")
                    Button("В DAW Remake", systemImage: "pianokeys") {
                        Task { await model.sendToDAWRemake(track, segments: sections.map(\.segment)) }
                    }
                    .disabled(model.isRenderingRemake || track.isMissing || sourceUnavailable)
                    .quickHelp("Открывает перебивку с выбранным битом, BPM и Key.",
                               "Если Beat Finder нашёл припев, его диапазон подставится в быстрый луп.")
                    Spacer()
                    Label("Перетащите в Logic", systemImage: "arrow.up.right.square")
                        .padding(6)
                        .contentShape(Rectangle())
                        .onDrag { beatFileProvider(track) }
                        .disabled(track.isMissing || sourceUnavailable)
                        .quickHelp("Переносит исходный аудиофайл в Logic.",
                                   "Перетащите на аудиодорожку и проверьте темп проекта перед записью.")
                }
                HStack {
                    Button("Добавить референс A/B в AUv3", systemImage: "waveform.badge.plus", action: sendReference)
                        .disabled(model.auv3.isBusy || sendingReference || track.isMissing || sourceUnavailable)
                        .quickHelp("Копирует бит в библиотеку референсов Meter.",
                                   "В Logic обновите список Reference и включите Loudness Match перед A/B.")
                    if sendingReference {
                        ProgressView().controlSize(.small).accessibilityLabel("Импорт референса A/B")
                    }
                }
                if let referenceNotice { NoticeLabel(notice: referenceNotice) }
            }
            .padding(18)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .task(id: track.fileVersion) {
            guard !Task.isCancelled else { return }
            let url = fileURL
            preview = nil
            waveformError = nil
            prepareAudition()
            sourceUnavailable = !audition.isReady && !FileManager.default.isReadableFile(atPath: url.path)
            do {
                let value = try await library.preview(for: track) { [audition] gain in
                    if !Task.isCancelled, audition.fileURL == url { audition.finishLoudness(gainDB: gain) }
                }
                try Task.checkCancellation()
                preview = value
                if audition.fileURL == url { audition.finishLoudness(gainDB: value.autoGainDB) }
            } catch {
                guard !Task.isCancelled else { return }
                sourceUnavailable = !FileManager.default.isReadableFile(atPath: url.path)
                waveformError = error.localizedDescription
                if audition.fileURL == fileURL { audition.finishLoudness(gainDB: nil) }
            }
        }
    }

    private func sendReference() {
        sendingReference = true
        referenceNotice = nil
        Task {
            defer { sendingReference = false }
            referenceNotice = await model.auv3.importAudio(fileURL, as: .reference, name: track.title)
        }
    }

    private var technicalMetadata: String {
        let format = preview?.metadata.format ?? track.audioFormat
        var fields: [String] = []
        if let format { fields.append(format.rawValue) }
        if let depth = preview?.metadata.bitDepth {
            fields.append("\(depth) бит")
        } else {
            let indexedBitrate = format == .mp3 || format == .m4a || format == .aac ? track.bitrateKbps : nil
            if let bitrate = preview?.metadata.bitrateKbps ?? indexedBitrate, bitrate > 0 {
                fields.append("\(bitrate) кбит/с")
            }
        }
        if let preview {
            let rate = preview.metadata.sampleRate / 1000
            fields.append("\(rate.formatted(.number.precision(.fractionLength(0...3)))) кГц")
            fields.append(StudioReadout.level(preview.integratedLUFS, unit: "LUFS"))
        }
        return fields.joined(separator: " · ")
    }

    private var playerControls: some View {
        @Bindable var audition = audition
        let canPause = audition.isPlaying || audition.isWaitingForLoudness
        return HStack(spacing: 10) {
            Button {
                audition.togglePlayback()
            } label: {
                Label(canPause ? "Пауза" : "Слушать", systemImage: canPause ? "pause.fill" : "play.fill")
                    .frame(minWidth: 52)
            }
            .buttonStyle(.borderedProminent)
            .disabled(!audition.isReady)
            .quickHelp("Запускает или ставит на паузу прослушивание.", "Нажимайте пробел, чтобы сравнивать биты без мыши.")

            HStack(spacing: 5) {
                Button {
                    audition.isMuted.toggle()
                } label: {
                    Image(systemName: audition.isMuted ? "speaker.slash.fill" : "speaker.wave.2.fill")
                        .frame(width: 16)
                }
                .accessibilityLabel(audition.isMuted ? "Включить звук" : "Приглушить")
                .quickHelp("Включает или выключает звук предпрослушивания.", "Приглушите бит на время прослушивания проекта в Logic.")

                Slider(value: $audition.volume, in: 0...1) { Text("Громкость") }
                    .labelsHidden()
                    .frame(minWidth: 56, idealWidth: 84, maxWidth: 100)
                    .quickHelp("Меняет уровень прослушивания в Beat Finder.", "Сравнивайте биты при комфортной одинаковой громкости.")
                Text("\((audition.volume * 100).formatted(.number.precision(.fractionLength(0))))%")
                    .font(.caption)
                    .monospacedDigit()
                    .frame(minWidth: 32, alignment: .trailing)
                    .accessibilityHidden(true)
            }
            Spacer(minLength: 0)
            Toggle(isOn: $audition.autoGain) {
                VStack(alignment: .leading, spacing: 1) {
                    Text("Auto-Gain")
                    Text("−14 LUFS").font(.caption2).foregroundStyle(.secondary)
                }
            }
            .toggleStyle(.switch)
            .fixedSize()
            .accessibilityLabel("Auto-Gain до −14 LUFS")
            .quickHelp("Выравнивает громкость предпрослушивания к −14 LUFS с запасом по пикам.",
                       preview != nil && preview?.autoGainDB == nil
                           ? "Громкость этого бита пока недоступна. Сравните уровень вручную."
                           : "Включите, чтобы сравнить биты без преимущества более громкого мастера.")
        }
        .controlSize(.small)
    }

    private func halfSpeedButton(_ tempo: BeatTempo) -> some View {
        let useHalfSpeed = !track.usesHalfSpeed
        let target = StudioReadout.bpm(tempo.bpm(useHalfSpeed: useHalfSpeed))
        return Button(useHalfSpeed ? "½×" : "×2") {
            changingTempo = true
            Task {
                await model.setHalfSpeed(useHalfSpeed, for: track)
                changingTempo = false
            }
        }
        .buttonStyle(.bordered)
        .controlSize(.small)
        .disabled(changingTempo)
        .quickHelp("Переключает счёт темпа в каталоге на \(target).",
                   "Выберите тот счёт, под который читаете или ведёте сетку. Скорость аудио сохранится.")
        .accessibilityLabel("Установить \(target)")
    }
}

private struct WaveformView: View {
    let preview: BeatPreview
    let sections: [BeatSection]
    let drop: Double?
    let audition: BeatAudition
    @GestureState private var scrubTime: Double?
    @State private var lastScrub: (time: Double, instant: ContinuousClock.Instant, keepsPlaying: Bool)?

    private var playhead: Double { scrubTime ?? audition.currentTime }
    private var duration: Double { audition.isReady ? audition.duration : preview.duration }
    private var playableDrop: Double? { drop.flatMap { (0..<duration).contains($0) ? $0 : nil } }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            wave
            if !sections.isEmpty { segmentBar }
            HStack {
                if let playableDrop {
                    Button {
                        audition.play(from: playableDrop)
                    } label: {
                        Label("Дроп · \(StudioReadout.clock(playableDrop))", systemImage: "flag.fill")
                    }
                    .buttonStyle(.borderless)
                    .foregroundStyle(.orange)
                    .disabled(!audition.isReady)
                    .quickHelp("Запускает бит с момента дропа.", "Нажмите D, чтобы быстро проверить вход ударных и 808.")
                }
                Spacer()
                Text("\(StudioReadout.clock(playhead)) / \(StudioReadout.clock(duration))")
                    .monospacedDigit()
            }
            .font(.caption)
            .foregroundStyle(.secondary)
        }
    }

    private var wave: some View {
        GeometryReader { proxy in
            let width = max(0, proxy.size.width - 6)
            ZStack(alignment: .leading) {
                Canvas { context, size in
                    let center = size.height / 2
                    let stride = size.width / CGFloat(preview.peaks.count)
                    var path = Path()
                    for (bin, peak) in preview.peaks.enumerated() {
                        let x = (CGFloat(bin) + 0.5) * stride
                        let amplitude = max(0.8, CGFloat(min(1, peak)) * (center - 3))
                        path.move(to: CGPoint(x: x, y: center - amplitude))
                        path.addLine(to: CGPoint(x: x, y: center + amplitude))
                    }
                    context.stroke(path, with: .color(.accentColor.opacity(0.8)), lineWidth: max(0.7, stride * 0.65))
                }
                .allowsHitTesting(false)

                if let playableDrop {
                    Rectangle().fill(.orange.opacity(0.8))
                        .frame(width: 1)
                        .offset(x: max(0, min(width - 1, fraction(playableDrop) * width)))
                }
                if audition.isReady {
                    Rectangle().fill(.primary)
                        .frame(width: 1.5)
                        .overlay(alignment: .top) { Circle().fill(.primary).frame(width: 6, height: 6) }
                        .offset(x: max(0, min(width - 1.5, fraction(playhead) * width)))
                }
            }
            .padding(.horizontal, 3)
            .background(.quaternary.opacity(0.45), in: RoundedRectangle(cornerRadius: 6))
            .allowsHitTesting(false)
            .overlay {
                Rectangle().fill(.clear)
                    .contentShape(Rectangle())
                    .gesture(scrubGesture(width: proxy.size.width), isEnabled: audition.isReady)
                    .simultaneousGesture(tapToSeek(width: proxy.size.width), isEnabled: audition.isReady)
            }
        }
        .frame(height: 112)
        .onChange(of: scrubTime == nil) { _, ended in
            if ended { lastScrub = nil }
        }
        .quickHelp("Перематывает бит щелчком или перетаскиванием.",
                   "На паузе найдите нужную атаку, затем запустите прослушивание с выбранной позиции.")
        .accessibilityElement()
        .accessibilityLabel("Позиция воспроизведения")
        .accessibilityValue("\(StudioReadout.clock(playhead)) из \(StudioReadout.clock(duration))")
        .accessibilityAdjustableAction { direction in
            switch direction {
            case .decrement: audition.seek(to: playhead - 5)
            case .increment: audition.seek(to: playhead + 5)
            @unknown default: break
            }
        }
    }

    private func scrubGesture(width: CGFloat) -> some Gesture {
        DragGesture(minimumDistance: 0)
            .updating($scrubTime) { value, position, _ in
                position = time(at: value.location.x, width: width)
            }
            .onChanged { value in
                let now = ContinuousClock.now
                if let lastScrub, now - lastScrub.instant < .milliseconds(45) { return }
                let position = time(at: value.location.x, width: width)
                let keepsPlaying = lastScrub?.keepsPlaying ?? audition.isPlaying
                scrub(to: position, keepsPlaying: keepsPlaying)
                lastScrub = (position, now, keepsPlaying)
            }
            .onEnded { value in
                let position = time(at: value.location.x, width: width)
                if lastScrub?.time != position {
                    scrub(to: position, keepsPlaying: lastScrub?.keepsPlaying ?? audition.isPlaying)
                }
                lastScrub = nil
            }
    }

    private func tapToSeek(width: CGFloat) -> some Gesture {
        SpatialTapGesture().onEnded { value in
            let position = time(at: value.location.x, width: width)
            if lastScrub?.time != position && abs(audition.currentTime - position) > 0.001 {
                audition.seek(to: position)
            }
        }
    }

    private func scrub(to position: Double, keepsPlaying: Bool) {
        if keepsPlaying && !audition.isPlaying && position < duration {
            audition.play(from: position)
        } else {
            audition.seek(to: position)
        }
    }

    private var segmentBar: some View {
        let active = sections.lastIndex {
            ($0.segment.startSeconds..<$0.segment.endSeconds).contains(playhead)
        }
        return GeometryReader { proxy in
            ZStack(alignment: .leading) {
                ForEach(sections.indices, id: \.self) { index in
                    let section = sections[index]
                    let start = fraction(section.segment.startSeconds)
                    let width = proxy.size.width * max(0, fraction(section.segment.endSeconds) - start)
                    if width > 0 {
                        sectionButton(section, width: width, active: active == index)
                            .offset(x: start * proxy.size.width)
                    }
                }
            }
            .frame(width: proxy.size.width, alignment: .leading)
        }
        .frame(height: 24)
        .padding(.horizontal, 3)
    }

    private func sectionButton(_ section: BeatSection, width: CGFloat, active: Bool) -> some View {
        let position = section.segment.startSeconds
        let color = tint(section.segment.label)
        let shape = RoundedRectangle(cornerRadius: 4)
        return Button {
            audition.play(from: position)
        } label: {
            Text(section.title)
                .font(.caption2.weight(active ? .semibold : .medium))
                .lineLimit(1)
                .minimumScaleFactor(0.75)
                .padding(.horizontal, 2)
                .frame(width: width > 4 ? width - 1 : width, height: 24)
                .background(color.opacity(active ? 0.38 : 0.18), in: shape)
                .overlay { shape.strokeBorder(color.opacity(active ? 0.95 : 0.25), lineWidth: active ? 1.5 : 0.5) }
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(!audition.isReady)
        .quickHelp("Запускает \(section.title) с \(StudioReadout.clock(position)).",
                   "Щёлкните по припеву или куплету, чтобы проверить место для вокала.")
        .accessibilityLabel("\(section.title), \(StudioReadout.clock(position))")
        .accessibilityAddTraits(active ? .isSelected : [])
    }

    private func tint(_ label: String) -> Color {
        switch label.lowercased() {
        case "intro": .blue
        case "verse": .teal
        case "chorus": .purple
        case "drop": .orange
        case "outro", "end": .indigo
        default: .secondary
        }
    }

    private func fraction(_ seconds: Double) -> Double {
        min(1, max(0, seconds / duration))
    }

    private func time(at x: CGFloat, width: CGFloat) -> Double {
        guard width > 6 else { return 0 }
        return min(1, max(0, (x - 3) / (width - 6))) * duration
    }
}
