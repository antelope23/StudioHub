import AudioToolbox
import AVFAudio
import Observation
import StudioDSPCore
import SwiftUI
import UniformTypeIdentifiers

@MainActor @Observable
final class StudioAUv3 {
    // These IDs are read by StudioHubMeterAudioUnit when it prepares the emulation profiles.
    enum IRSlot: String, CaseIterable, Identifiable {
        case carCabin = "car-cabin"
        case iPhoneSpeaker = "iphone-speaker"
        case airPods = "airpods"
        case clubSub = "club-sub"
        case monoCube = "mono-cube"

        var id: String { rawValue }

        var title: String {
            switch self {
            case .carCabin: "Car Cabin"
            case .iPhoneSpeaker: "iPhone Speaker"
            case .airPods: "AirPods"
            case .clubSub: "Club Sub"
            case .monoCube: "Mono Cube"
            }
        }
    }

    enum ImportTarget: Sendable {
        case reference
        case impulseResponse(IRSlot)

        var contentTypes: [UTType] {
            switch self {
            case .reference: [.wav, .mp3] + [UTType(filenameExtension: "flac", conformingTo: .audio)].compactMap { $0 }
            case .impulseResponse: [.wav]
            }
        }
    }

    private enum Imported {
        case reference(StudioHubSharedStore.Reference)
        case impulseResponse(IRSlot)
    }

    private(set) var isRegistered: Bool?
    private(set) var references: [StudioHubSharedStore.Reference] = []
    private(set) var customIRs: Set<IRSlot> = []
    private(set) var storeNotice: StudioNotice?
    private var importTask: Task<Imported, any Error>?
    private(set) var isRefreshing = false

    var isImporting: Bool { importTask != nil }
    var isBusy: Bool { isImporting || isRefreshing }

    func refresh() async {
        guard !isBusy else { return }
        isRefreshing = true
        defer { isRefreshing = false }
        let snapshot = await Task.detached(priority: .utility) {
            var description = AudioComponentDescription(componentType: kAudioUnitType_Effect,
                                                        componentSubType: 0x5354484D, // STHM
                                                        componentManufacturer: 0x53544842, // STHB
                                                        componentFlags: 0, componentFlagsMask: 0)
            let registered = AudioComponentFindNext(nil, &description) != nil
            let contents = Result {
                let store = try StudioHubSharedStore()
                let slots = IRSlot.allCases.filter { (try? store.readImpulseResponse(id: $0.rawValue)) != nil }
                return (references: try store.references(), customIRs: Set(slots))
            }
            return (registered, contents)
        }.value
        isRegistered = snapshot.0
        switch snapshot.1 {
        case .success(let contents):
            references = contents.references
            customIRs = contents.customIRs
            storeNotice = nil
        case .failure(let error):
            references = []
            customIRs = []
            storeNotice = StudioNotice(text: error.localizedDescription, isError: true)
        }
    }

    func importAudio(_ url: URL, as target: ImportTarget, name: String? = nil) async -> StudioNotice {
        guard !isBusy else { return StudioNotice(text: "Wait for the current AUv3 operation to finish.", isError: true) }
        let task = Task.detached(priority: .utility) {
            let scoped = url.startAccessingSecurityScopedResource()
            defer { if scoped { url.stopAccessingSecurityScopedResource() } }
            try Task.checkCancellation()
            let store = try StudioHubSharedStore()
            switch target {
            case .reference:
                let title = name?.trimmingCharacters(in: .whitespacesAndNewlines)
                let filename = url.deletingPathExtension().lastPathComponent
                let reference = try store.importReference(name: title.flatMap { $0.isEmpty ? nil : $0 } ?? filename,
                                                          audioAt: url)
                return Imported.reference(reference)
            case .impulseResponse(let slot):
                let response = try Self.readImpulseResponse(url)
                try Task.checkCancellation()
                try store.writeImpulseResponse(response, id: slot.rawValue)
                return Imported.impulseResponse(slot)
            }
        }
        importTask = task
        defer { importTask = nil }
        do {
            let imported = try await task.value
            storeNotice = nil
            switch imported {
            case .reference(let reference):
                references.append(reference)
                references.sort { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
                return StudioNotice(text: "Added \(reference.name) to AUv3 references.")
            case .impulseResponse(let slot):
                customIRs.insert(slot)
                return StudioNotice(text: "Imported \(slot.title) IR. Reinsert the plug-in in Logic to load it.")
            }
        } catch {
            return StudioNotice(text: error.localizedDescription, isError: true)
        }
    }

    func cancelImportAndWait() async {
        let task = importTask
        task?.cancel()
        _ = await task?.result
    }

    private enum IRImportError: LocalizedError {
        case unsupportedFormat
        case tooLong

        var errorDescription: String? {
            switch self {
            case .unsupportedFormat: "Choose a readable mono or stereo WAV with a sample rate from 8 to 384 kHz."
            case .tooLong: "Choose an impulse response up to 250 ms long."
            }
        }
    }

    private nonisolated static func readImpulseResponse(_ url: URL) throws -> StudioHubSharedStore.ImpulseResponse {
        guard url.pathExtension.lowercased() == "wav" else { throw IRImportError.unsupportedFormat }
        let file = try AVAudioFile(forReading: url, commonFormat: .pcmFormatFloat32, interleaved: false)
        let format = file.processingFormat
        let length = file.length
        guard (1...2).contains(format.channelCount), let rate = UInt32(exactly: format.sampleRate),
              (8_000...384_000).contains(rate), length > 0 else { throw IRImportError.unsupportedFormat }
        // The convolution limit is 250 ms from the first sample to the last.
        guard length <= Int64(rate / 4) + 1 else { throw IRImportError.tooLong }
        guard let pcm = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(length)) else {
            throw IRImportError.unsupportedFormat
        }
        try file.read(into: pcm)
        guard pcm.frameLength == pcm.frameCapacity, let channels = pcm.floatChannelData else {
            throw CocoaError(.fileReadCorruptFile)
        }
        let count = Int(pcm.frameLength)
        let left = Array(UnsafeBufferPointer(start: channels[0], count: count))
        let right = format.channelCount == 2 ? Array(UnsafeBufferPointer(start: channels[1], count: count)) : nil
        return StudioHubSharedStore.ImpulseResponse(sampleRate: format.sampleRate, left: left, right: right)
    }
}

struct AUv3SettingsSection: View {
    let plugin: StudioAUv3
    @State private var slot = StudioAUv3.IRSlot.carCabin
    @State private var target = StudioAUv3.ImportTarget.reference
    @State private var choosingFile = false
    @State private var showingReferences = true
    @State private var notice: StudioNotice?

    var body: some View {
        Section("AUv3 Plugin (Logic Pro)") {
            HStack {
                registration
                Spacer()
                Button("Refresh Status", systemImage: "arrow.clockwise") {
                    Task { await plugin.refresh() }
                }
                .disabled(plugin.isBusy)
            }

            if plugin.references.isEmpty, plugin.storeNotice == nil {
                Text("No A/B references").foregroundStyle(.secondary)
            } else if !plugin.references.isEmpty {
                DisclosureGroup("A/B References (\(plugin.references.count))", isExpanded: $showingReferences) {
                    ForEach(plugin.references) { reference in
                        LabeledContent {
                            Text(StudioReadout.level(reference.integratedLUFS, unit: "LUFS"))
                                .monospacedDigit()
                                .help("Integrated loudness")
                        } label: {
                            Text(reference.name).lineLimit(1).truncationMode(.middle).help(reference.name)
                        }
                    }
                }
            }
            Button("Add Reference…", systemImage: "plus") { choose(.reference) }
                .help("Copy and measure a WAV, MP3, or FLAC reference.")
                .disabled(plugin.isBusy)

            Picker("IR profile", selection: $slot) {
                ForEach(StudioAUv3.IRSlot.allCases) { slot in
                    Text(slot.title).tag(slot)
                }
            }
            Button(plugin.customIRs.contains(slot) ? "Replace WAV IR…" : "Import WAV IR…",
                   systemImage: "waveform.badge.plus") { choose(.impulseResponse(slot)) }
                .help("Use a WAV impulse response up to 250 ms in the selected profile.")
                .disabled(plugin.isBusy)
            if plugin.isImporting { ProgressView("Importing audio…").controlSize(.small) }
            if let notice = plugin.storeNotice { NoticeLabel(notice: notice) }
            if let notice { NoticeLabel(notice: notice) }
        }
        .task(id: plugin.isImporting) {
            if !plugin.isImporting { await plugin.refresh() }
        }
        .fileImporter(isPresented: $choosingFile, allowedContentTypes: target.contentTypes) { result in
            switch result {
            case .success(let url):
                let target = target
                Task { notice = await plugin.importAudio(url, as: target) }
            case .failure(let error):
                notice = StudioNotice(text: error.localizedDescription, isError: true)
            }
        }
    }

    private var registration: some View {
        let registered = plugin.isRegistered
        return Label(registered.map { $0 ? "Registered with macOS" : "Awaiting registration" } ?? "Checking registration…",
                     systemImage: registered == true ? "checkmark.circle" : "circle.dotted")
            .foregroundStyle(registered == true ? Color.green : Color.secondary)
    }

    private func choose(_ target: StudioAUv3.ImportTarget) {
        self.target = target
        notice = nil
        choosingFile = true
    }
}
