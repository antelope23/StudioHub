import AppKit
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
            Picker("Session Passport", selection: $page) {
                Text("New Passport").tag(Page.newPassport)
                Text("History").tag(Page.history)
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .frame(maxWidth: 260)
            .padding(.horizontal, 20)
            .padding(.top, 12)
            .padding(.bottom, 8)

            switch page {
            case .newPassport:
                editor
            case .history:
                SessionPassportHistoryView(ssdRoot: ssdRoot)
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
                Section("Recall notes") {
                    TextField("UAD chain", text: $draft.uadNotes, axis: .vertical).lineLimit(1...4)
                    TextField("DAW chain", text: $draft.dawNotes, axis: .vertical).lineLimit(1...4)
                    TextField("Delivery notes", text: $draft.deliveryNotes, axis: .vertical).lineLimit(1...4)
                }
                if let lyrics = lyricsSession?.text, !lyrics.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    Section {
                        DisclosureGroup("Camp Lyrics snapshot") {
                            ScrollView {
                                Text(lyrics)
                                    .textSelection(.enabled)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                            }
                            .frame(maxHeight: 152)
                            .padding(.vertical, 4)
                        }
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
                saveStatus = .failed(error.localizedDescription)
            }
        }
    }

    private var projectFields: some View {
        Section("Project") {
            TextField("Track title", text: autofill($draft.title, with: suggestedTitle))
            LabeledContent("Project folder") {
                HStack {
                    if let projectFolder {
                        Text(projectFolder.lastPathComponent)
                            .lineLimit(1)
                            .truncationMode(.middle)
                            .help(projectFolder.path)
                    }
                    Button(projectFolder == nil ? "Choose Folder…" : "Change Folder…") {
                        choosingFolder = true
                    }
                }
            }
        }
    }

    private var recordingFields: some View {
        Section("Recording") {
            TextField("Key", text: autofill($draft.key, with: key ?? ""), prompt: Text("e.g. F♯ minor"))
            TextField("Tempo (BPM)", text: autofill($draft.bpm, with: bpm.map { $0.formatted(Self.numberFormat) } ?? ""))
            TextField("Sample rate (Hz)", text: autofill(
                $draft.sampleRate, with: sampleRate.map { $0.formatted(Self.numberFormat) } ?? ""
            ))
            TextField("Microphone", text: $draft.micModel)
            TextField("Preamp gain", text: $draft.preampGain, prompt: Text("e.g. +34 dB"))
        }
    }

    private var captureFields: some View {
        Section("Window screenshot") {
            Picker("Capture window", selection: $selectedWindow) {
                Text("No screenshot").tag(nil as SessionPassportWindow?)
                if let selectedWindow, !windows.contains(selectedWindow) {
                    Text("\(selectedWindow.applicationName) — \(selectedWindow.title) (Unavailable)")
                        .tag(Optional(selectedWindow))
                }
                ForEach(windows) { window in
                    Text("\(window.applicationName) — \(window.title)").tag(Optional(window))
                }
            }
            .pickerStyle(.menu)

            if let windowError {
                Label(windowError.localizedDescription, systemImage: "exclamationmark.circle")
                    .foregroundStyle(.secondary)
            } else if windows.isEmpty && !refreshingWindows {
                Text("Open the UAD Console, Logic Pro, or another window, then refresh.")
                    .foregroundStyle(.secondary)
            }

            HStack {
                if (windowError as? SessionPassportCaptureError) == .permissionDenied {
                    Button("Request Access") {
                        _ = captureService.requestPermission()
                        Task { await refreshWindowList() }
                    }
                }
                Button("Refresh Windows", systemImage: "arrow.clockwise") {
                    Task { await refreshWindowList() }
                }
                if refreshingWindows {
                    ProgressView().controlSize(.small).accessibilityLabel("Refreshing windows")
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
                    Label("Saved \(track)", systemImage: "checkmark.circle").foregroundStyle(.secondary)
                case .failed(let message):
                    Label(message, systemImage: "exclamationmark.circle").foregroundStyle(.red)
                }
            } else if ssdRoot == nil {
                Text("Connect the StudioHub SSD to save passports.").foregroundStyle(.secondary)
            }
            Spacer()
            if isSaving {
                ProgressView().controlSize(.small).accessibilityLabel("Saving passport")
            }
            Button("Save Passport", systemImage: "square.and.arrow.down") { save() }
                .buttonStyle(.borderedProminent)
                .keyboardShortcut(.defaultAction)
                .disabled(isSaving || refreshingWindows || ssdRoot == nil || projectFolder == nil || trackTitle.isEmpty)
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
                windowError = error
                saveStatus = .failed("Passport could not be saved. Check the window screenshot settings.")
            } catch {
                saveStatus = .failed(error.localizedDescription)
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
    private enum SaveStatus { case saved(String), failed(String) }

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
