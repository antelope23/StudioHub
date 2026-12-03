import AppKit
import Observation
import StudioAudioCapture
import StudioLibrary
import StudioMLBridge
import StudioPitchEditor
import StudioRemakeUI
import Synchronization

struct StudioNotice {
    let text: String
    var isError = false
    var details: String?
}

@MainActor @Observable
final class StudioHubModel: NSObject, NSWindowDelegate {
    let capture = LiveCapture()
    let beats = BeatCatalog()
    let stem = StemStudio()
    let camp = CampTools()
    let auv3 = StudioAUv3()
    let vocalMixLab = VocalMixLab()
    let vocalStrip = VocalStripSettings()

    var tab: StudioTab = .beats
    var stemTool: StemTool = .separation
    private(set) var preferences = StudioPreferences.load()
    private(set) var ssdStatus: SSDStatus = .offline
    private(set) var recordingActive = false
    private(set) var settingsNotice: StudioNotice?
    private(set) var exportingDiagnostics = false
    private(set) var isHUDVisible = false
    private(set) var isCleaningSSDCache = false
    private(set) var isRenderingRemake = false
    private(set) var cacheNotice: StudioNotice?
    private var pitchBouncesPreparing = 0

    @ObservationIgnored private let tokenStore = TelegramBotTokenStore()
    @ObservationIgnored private let recordingRoute = RecordingRoute()
    @ObservationIgnored private var monitor: DAWRecordingMonitor?
    @ObservationIgnored private var recordingTask: Task<Void, Never>?
    @ObservationIgnored private var bridge: StudioMLBridge?
    @ObservationIgnored private var ssdTask: Task<Void, Never>?
    @ObservationIgnored private var hudPanel: NSPanel?
    @ObservationIgnored private var isQuitting = false
    @ObservationIgnored private var cacheCleanupTask: Task<Void, Never>?
    @ObservationIgnored lazy var remake = RemakeViewModel { [weak self] request, report in
        guard let self else { throw CancellationError() }
        return try await self.renderRemake(request, progress: report)
    }

    var commercialSafeOnly: Bool { preferences.commercialSafeOnly ?? false }
    var renderInProgress: Bool { stem.isBusy || vocalMixLab.isBusy || isRenderingRemake || pitchBouncesPreparing > 0 }

    var hasConfiguredFolderInTemp: Bool {
        guard let ssdRoot else { return false }
        let temp = ssdRoot.appending(path: "tmp", directoryHint: .isDirectory)
        return [beatsFolder, resolve(preferences.bounces), resolve(preferences.downloads), resolve(preferences.lyrics)]
            .compactMap { $0 }
            .contains { folder in
                var relationship = FileManager.URLRelationship.other
                try? FileManager.default.getRelationship(&relationship, ofDirectoryAt: temp, toItemAt: folder)
                return relationship != .other
            }
    }

    var ssdRoot: URL? {
        if case .online(let root) = ssdStatus { return root }
        return nil
    }

    var ssdTitle: String {
        switch ssdStatus {
        case .offline: "SSD не настроен"
        case .unmounted: "SSD отключён"
        case .online: "SSD подключён"
        }
    }

    func start() {
        guard monitor == nil else { return }
        StudioDiagnostics.startSession()
        let route = recordingRoute
        let monitor = DAWRecordingMonitor(setMLJobsPaused: route.recordingChanged)
        self.monitor = monitor
        camp.configure(chatID: preferences.campChatID)
        camp.setProjectFolder(resolve(preferences.lyrics))
        configureBounce()
        vocalStrip.startMeterBroker()
        capture.start()
        recordingTask = Task { [weak self] in
            await monitor.start()
            guard let self, !Task.isCancelled else { return }
            recordingActive = route.isRecording
            configureSSD()
            for await active in route.changes {
                recordingActive = active
                await beats.setRecordingActive(active)
            }
        }
    }

    func prepareToQuit() async {
        isQuitting = true
        camp.prepareToQuit()
        stem.cancel()
        remake.cancelBuild()
        stem.connectInspector(nil)
        ssdTask?.cancel()
        recordingTask?.cancel()
        recordingRoute.install(nil)
        beats.connect(root: nil, folder: nil, downloads: nil, recording: false)
        await vocalMixLab.cancelAndWait()
        await remake.waitForBuild()
        await beats.waitForConnection()
        await stem.waitForRender()
        await stem.waitForInspection()
        await cacheCleanupTask?.value
        await auv3.cancelImportAndWait()
        vocalStrip.stopMeterBroker()
        await monitor?.stop()
        await capture.stop()
    }

    func chooseSSD() {
        chooseFolder(title: "Выберите папку StudioHub на SSD", startingAt: ssdRoot) { [weak self] folder in
            guard let self, !renderInProgress, !isCleaningSSDCache else { return }
            do {
                let location = try SSDBookmark(root: folder)
                if preferences.ssd?.identity != location.identity { preferences.beatsRelativePath = "Beats" }
                preferences.ssd = location
                preferences.save()
                settingsNotice = nil
                configureSSD()
            } catch {
                settingsNotice = .init(text: (error as? StudioMLBridgeError)?.userMessage ?? "Не удалось открыть выбранную папку SSD.",
                                       isError: true, details: error.localizedDescription)
            }
        }
    }

    func chooseBeats() {
        guard let root = ssdRoot else { return }
        chooseFolder(title: "Выберите папку битов на SSD", startingAt: beatsFolder) { [weak self] folder in
            guard let self, ssdRoot == root, !stem.isBusy, !isCleaningSSDCache else { return }
            guard let relative = StudioFolder.relativePath(of: folder, in: root), !relative.isEmpty,
                  (try? SSDBookmark(root: folder).volumeUUID) == preferences.ssd?.volumeUUID else {
                settingsNotice = StudioNotice(text: "Выберите папку внутри каталога StudioHub на SSD.", isError: true)
                return
            }
            preferences.beatsRelativePath = relative
            preferences.save()
            settingsNotice = nil
            configureBeats()
        }
    }

    var beatsFolder: URL? {
        ssdRoot?.appending(path: preferences.beatsRelativePath, directoryHint: .isDirectory)
    }

    func chooseDownloads() {
        chooseFolder(title: "Выберите папку загрузок Telegram", startingAt: resolve(preferences.downloads)) { [weak self] folder in
            guard let self, !stem.isBusy, !isCleaningSSDCache else { return }
            preferences.downloads = remember(folder)
            preferences.save()
            settingsNotice = nil
            configureBeats()
        }
    }

    func chooseBounces() {
        chooseFolder(title: "Выберите папку баунсов Logic", startingAt: resolve(preferences.bounces)) { [weak self] folder in
            guard let self, !isCleaningSSDCache else { return }
            preferences.bounces = remember(folder)
            preferences.save()
            configureBounce()
        }
    }

    func setBeatAnalysisMode(_ mode: BeatAnalysisMode) {
        guard !stem.isBusy, mode != preferences.beatAnalysisMode else { return }
        preferences.beatAnalysisMode = mode
        preferences.save()
        configureBeats()
    }

    func setKeepIntermediateStems(_ keep: Bool) {
        guard !stem.isBusy else { return }
        preferences.keepIntermediateStems = keep
        preferences.save()
    }

    func exportDiagnostics() {
        guard !exportingDiagnostics else { return }
        exportingDiagnostics = true
        let panel = NSSavePanel()
        panel.title = "Экспорт журнала диагностики"
        panel.nameFieldStringValue = "StudioHub Diagnostics.log"
        panel.begin { [weak self] response in
            guard let self else { return }
            guard response == .OK, let destination = panel.url else {
                exportingDiagnostics = false
                return
            }
            Task {
                defer { exportingDiagnostics = false }
                do {
                    try await StudioDiagnostics.export(to: destination)
                    settingsNotice = StudioNotice(text: "Сохранён файл \(destination.lastPathComponent)")
                } catch {
                    settingsNotice = .init(text: "Не удалось сохранить журнал. Проверьте выбранную папку.",
                                           isError: true, details: error.localizedDescription)
                }
            }
        }
    }

    func chooseLyricsProject() {
        chooseFolder(title: "Выберите папку проекта для текстов", startingAt: camp.lyrics?.project.folder) { [weak self] folder in
            guard let self, !isCleaningSSDCache, camp.setProjectFolder(folder) else { return }
            preferences.lyrics = remember(folder)
            preferences.save()
        }
    }

    func saveTelegram(channel: String, campChat: String, token: String) -> Bool {
        let channel = channel.trimmingCharacters(in: .whitespacesAndNewlines)
        let campChat = campChat.trimmingCharacters(in: .whitespacesAndNewlines)
        guard channel.isEmpty || (Int64(channel).map { $0 < 0 } == true) else {
            settingsNotice = StudioNotice(text: "Введите отрицательный числовой ID канала битов.", isError: true)
            return false
        }
        guard campChat.isEmpty || Int64(campChat).map({ $0 != 0 }) == true ||
                campChat.wholeMatch(of: /@[a-zA-Z0-9_]+/) != nil else {
            settingsNotice = StudioNotice(text: "Введите числовой ID чата кэмпа или @username.", isError: true)
            return false
        }
        let updatedToken = !token.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        if updatedToken {
            do { try tokenStore.save(token) } catch {
                settingsNotice = StudioNotice(text: telegramError(error), isError: true)
                return false
            }
        }
        preferences.channelID = channel
        preferences.campChatID = campChat
        preferences.save()
        camp.configure(chatID: campChat)
        beats.setTelegramChannel(Int64(channel), tokenStore: tokenStore)
        settingsNotice = StudioNotice(text: updatedToken ? "Настройки Telegram сохранены. Токен записан в Связку ключей." : "Настройки Telegram сохранены.")
        return true
    }

    func selectBeat(_ track: BeatTrack?) {
        beats.selectedBeat = track
        guard let track else { return }
        beats.promote(track)
        updateActiveBeat(track)
    }

    func setHalfSpeed(_ enabled: Bool, for track: BeatTrack) async {
        if let updated = await beats.changeHalfSpeed(enabled, track: track), camp.activeBeat?.path == track.path {
            updateActiveBeat(updated)
        }
    }

    func updateActiveBeat(_ track: BeatTrack) {
        if beats.selectedBeat?.path == track.path { beats.selectedBeat = track }
        let identity = preferences.ssd?.identity ?? ""
        camp.setBeat(track, id: "\(identity):\(track.id.map(String.init) ?? track.path)")
    }

    func sendToStemStudio(_ track: BeatTrack) {
        guard !stem.isBusy else { return }
        let url = URL(fileURLWithPath: track.path)
        guard stem.add([url]) else {
            beats.reportUnavailableAudio(url)
            return
        }
        stemTool = .separation
        tab = .stems
    }

    func sendToDAWRemake(_ track: BeatTrack, segments: [BeatSegment]) async {
        var segments = segments
        let root = ssdRoot
        if segments.isEmpty, let id = track.id, let library = beats.library {
            segments = (try? await library.segments(for: id)) ?? []
        }
        guard !Task.isCancelled, tab == .beats, ssdRoot == root, beats.selectedBeat?.path == track.path,
              !remake.isBuilding else { return }
        let pitchKey = track.musicalKey.flatMap(PitchKey.init(beatFinderKey:))
        let key = pitchKey.flatMap { $0.scale == .minor || $0.scale == .major ? $0.workerName : nil }
        let metadata = RemakeSourceMetadata(title: track.title, bpm: track.bpm, key: key, segments: segments.map {
            .init(startSeconds: $0.startSeconds, endSeconds: $0.endSeconds, label: $0.label)
        })
        let url = URL(fileURLWithPath: track.path)
        guard remake.selectSource(url, metadata: metadata) else {
            beats.reportUnavailableAudio(url)
            return
        }
        remake.scope = .hookLoop
        remake.hookBars = nil
        stemTool = .remake
        tab = .stems
    }

    func openRemakeVocal(_ url: URL, in tool: VocalMixLab.Tool) {
        guard !vocalMixLab.isBusy, let manifest = remake.manifest, manifest.vocalBridgeURL == url else { return }
        let metadata = VocalMixLab.RemakeVocalMetadata(input: url, bpm: manifest.bpm,
                                                        key: PitchKey(beatFinderKey: manifest.key))
        switch tool {
        case .suno: vocalMixLab.sendRemakeVocalToSuno(metadata)
        case .voice: vocalMixLab.sendDryLeadToVoiceLab(url, metadata: metadata)
        default: return
        }
        tab = .vocalMix
    }

    func openRemakeOriginalInMatcher(_ url: URL) {
        guard !vocalMixLab.isBusy, remake.manifest?.sourceURL == url else { return }
        vocalMixLab.matcherReference = url
        vocalMixLab.matcherScope = .mix
        vocalMixLab.tool = .matcher
        tab = .vocalMix
    }

    func renderStems() {
        guard !isQuitting, !isCleaningSSDCache, !renderInProgress, !remake.isBuilding, let bridge, ssdRoot != nil,
              let identity = preferences.ssd?.identity else { return }
        stem.render(using: bridge, catalog: beats, ssdIdentity: identity,
                    keepIntermediateStems: preferences.keepIntermediateStems ?? false)
    }

    private func renderRemake(
        _ request: RemakeRequestConfig, progress: @escaping @Sendable (RemakeBuildProgress) async -> Void
    ) async throws -> RemakeManifest {
        guard !isQuitting, let bridge, let root = ssdRoot else { throw StudioMLBridgeError.ssdOffline }
        guard !renderInProgress, !isCleaningSSDCache else { throw StudioMLBridgeError.busy }
        isRenderingRemake = true
        stem.connectInspector(nil)
        await stem.waitForInspection()
        await beats.setSeparationActive(true)
        let result: Result<RemakeManifest, Error>
        do {
            guard self.bridge === bridge, ssdRoot == root else { throw StudioMLBridgeError.ssdOffline }
            let options = RemakeOptions(scope: request.scope, hookBars: request.hookBars, metadata: request.metadata)
            result = .success(try await bridge.buildRemake(input: request.sourceURL, options: options) { update in
                switch update {
                case .running: await progress(.init())
                case .pausedForRecording: await progress(.init(status: "Пауза на время записи в DAW"))
                case .cancelling: break
                case .event(let event):
                    if case .v3Progress(let value) = event.payload {
                        let status = value.stage == "daw_remake.waiting_for_ssd" ? "Ожидаем освобождения SSD…" : nil
                        await progress(.init(fractionCompleted: value.fraction, estimatedTimeRemaining: value.etaSeconds,
                                             status: status))
                    }
                }
            })
        } catch { result = .failure(error) }
        await beats.setSeparationActive(false)
        isRenderingRemake = false
        if !isQuitting, ssdRoot != nil { stem.connectInspector(self.bridge) }
        let manifest = try result.get()
        guard self.bridge === bridge, ssdRoot == root else { throw StudioMLBridgeError.ssdOffline }
        return manifest
    }

    func setCommercialSafeOnly(_ enabled: Bool) {
        preferences.commercialSafeOnly = enabled
        preferences.save()
        bridge?.setCommercialSafeOnly(enabled)
    }

    func pitchBouncePreparationChanged(_ preparing: Bool) {
        pitchBouncesPreparing += preparing ? 1 : -1
    }

    func cleanSSDTempCache() {
        guard !isQuitting, !renderInProgress, !isCleaningSSDCache, !hasConfiguredFolderInTemp,
              let bridge, let root = ssdRoot else { return }
        isCleaningSSDCache = true
        cacheNotice = nil
        stem.connectInspector(nil)
        cacheCleanupTask = Task {
            defer {
                isCleaningSSDCache = false
                cacheCleanupTask = nil
                if !isQuitting, self.bridge === bridge, ssdRoot != nil { stem.connectInspector(bridge) }
            }
            await stem.waitForInspection()
            do {
                guard self.bridge === bridge, ssdRoot == root else { throw StudioMLBridgeError.ssdOffline }
                try await bridge.cleanTempCache()
                cacheNotice = StudioNotice(text: "Временные файлы очищены.")
            } catch StudioMLBridgeError.busy {
                cacheNotice = StudioNotice(text: "На SSD уже идёт обработка. Повторите после её завершения.", isError: true)
            } catch StudioMLBridgeError.tempContainsSessionPassport {
                cacheNotice = StudioNotice(text: "В tmp/ сохранён паспорт сессии. Перенесите его перед очисткой.",
                                           isError: true)
            } catch {
                cacheNotice = .init(text: "Не удалось очистить временные файлы на SSD.", isError: true, details: error.localizedDescription)
            }
        }
    }

    func renderV3(_ request: WorkerV3Request, tool: VocalMixLab.Tool,
                  cleanup: @escaping @MainActor () -> Void = {}) {
        guard !isQuitting, let bridge, ssdRoot != nil else {
            vocalMixLab.report(StudioMLBridgeError.ssdOffline, for: tool)
            cleanup()
            return
        }
        guard !vocalMixLab.isBusy, !stem.isBusy, !remake.isBuilding, !isRenderingRemake, !isCleaningSSDCache,
              tool == .pitch || pitchBouncesPreparing == 0 else {
            vocalMixLab.report(StudioMLBridgeError.busy, for: tool)
            cleanup()
            return
        }
        stem.connectInspector(nil)
        vocalMixLab.render(request, tool: tool, using: bridge, before: {
            await self.stem.waitForInspection()
            await self.beats.setSeparationActive(true)
        }, after: {
            await self.beats.setSeparationActive(false)
            if !self.isQuitting, self.bridge === bridge, self.ssdRoot != nil {
                self.stem.connectInspector(bridge)
            }
        }, cleanup: cleanup)
    }

    func renderPitchBounce(_ bounce: NeuralPitchBounceRequest) {
        renderV3(.init(
            input: bounce.inputWAV,
            operation: .pitchEditor(.init(pitchCurve: bounce.pitchCurve, modifiedF0: bounce.modifiedF0,
                                          warpMap: bounce.warpMap, key: bounce.key)),
            commercialSafeOnly: commercialSafeOnly, id: bounce.id
        ), tool: .pitch, cleanup: bounce.discardStaging)
    }

    func openUserGuide() {
        guard let url = Bundle.main.url(forResource: "StudioHub-Guide-RU", withExtension: "html"),
              NSWorkspace.shared.open(url) else {
            tab = .settings
            settingsNotice = StudioNotice(text: "Не удалось открыть руководство StudioHub.", isError: true)
            return
        }
    }

    func toggleHUD() {
        if isHUDVisible {
            hudPanel?.close()
            return
        }
        if hudPanel == nil { hudPanel = makeMeteringPanel(capture, delegate: self) }
        hudPanel?.orderFrontRegardless()
        isHUDVisible = true
    }

    func windowWillClose(_ notification: Notification) {
        isHUDVisible = false
        hudPanel = nil
    }

    private func configureSSD() {
        ssdTask?.cancel()
        recordingRoute.install(nil)
        bridge = nil
        updateSSD(.offline)
        guard let location = preferences.ssd else { return }
        ssdTask = Task { [weak self] in
            do {
                guard let resources = Bundle.main.resourceURL else { throw CocoaError(.fileReadNoSuchFile) }
                let bridge = try await StudioMLBridge(workerDirectory: resources.appending(path: "Worker"),
                                                     ssd: location.configuration,
                                                     environment: StudioWorkerEnvironment.values)
                guard !Task.isCancelled else { return }
                self?.bridge = bridge
                bridge.setCommercialSafeOnly(self?.commercialSafeOnly ?? false)
                self?.recordingRoute.install(bridge)
                let updates = await bridge.ssdStatuses()
                for await status in updates {
                    guard !Task.isCancelled, let self else { break }
                    if ssdStatus != status { updateSSD(status) }
                }
            } catch {
                guard !Task.isCancelled else { return }
                self?.settingsNotice = .init(text: (error as? StudioMLBridgeError)?.userMessage ?? "Не удалось подключить хранилище StudioHub.",
                                             isError: true, details: error.localizedDescription)
            }
        }
    }

    private func updateSSD(_ status: SSDStatus) {
        if status != ssdStatus {
            vocalMixLab.clearSSDResults()
            remake.clearResult()
            cacheNotice = nil
        }
        ssdStatus = status
        stem.connectInspector(ssdRoot == nil || vocalMixLab.isBusy || isRenderingRemake || isCleaningSSDCache ? nil : bridge)
        capture.ssdRoot = ssdRoot
        configureBeats()
        configureBounce()
        if case .onSSD = preferences.lyrics {
            camp.updateLyricsStorage(resolve(preferences.lyrics))
        }
    }

    func retryBeatCatalog() {
        guard ssdRoot != nil, beats.library == nil, !beats.opening else { return }
        configureBeats()
    }

    private func configureBeats() {
        beats.connect(root: ssdRoot, folder: beatsFolder, downloads: resolve(preferences.downloads),
                      mode: preferences.beatAnalysisMode ?? .balanced,
                      recording: recordingRoute.isRecording)
        beats.setTelegramChannel(Int64(preferences.channelID), tokenStore: tokenStore)
    }

    private func configureBounce() {
        camp.watch(resolve(preferences.bounces),
                   tokenStore: .init(account: tokenStore.account, service: TelegramBotTokenStore.service))
    }

    private func remember(_ folder: URL) -> StudioFolder {
        StudioFolder(folder, root: ssdRoot, ssdIdentity: preferences.ssd?.identity)
    }

    func resolve(_ folder: StudioFolder?) -> URL? {
        folder?.resolve(on: ssdRoot, identity: preferences.ssd?.identity)
    }

    private func chooseFolder(title: String, startingAt: URL?, selected: @escaping @MainActor (URL) -> Void) {
        let panel = NSOpenPanel()
        panel.title = title
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = true
        panel.directoryURL = startingAt
        panel.begin { response in
            if response == .OK, let folder = panel.url {
                selected(folder.resolvingSymlinksInPath().standardizedFileURL)
            }
        }
    }
}

// The recording monitor calls this on its control queue. Setting the bridge's
// pause state stays on that path even when SwiftUI is busy.
private final class RecordingRoute: Sendable {
    private struct State {
        var bridge: StudioMLBridge?
        var recording = false
    }

    private let state = Mutex(State())
    private let updates = AsyncStream.makeStream(of: Bool.self)

    var isRecording: Bool { state.withLock { $0.recording } }
    var changes: AsyncStream<Bool> { updates.stream }

    func install(_ bridge: StudioMLBridge?) {
        state.withLock {
            $0.bridge = bridge
            bridge?.setDAWRecordingActive($0.recording)
        }
    }

    func recordingChanged(_ active: Bool) {
        state.withLock {
            $0.recording = active
            $0.bridge?.setDAWRecordingActive(active)
            updates.continuation.yield(active)
        }
    }
}
