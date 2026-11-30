import AVFoundation
import Observation
import StudioLibrary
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
    @State private var more = false
    @State private var queryError: String?
    @State private var selection: String?
    @State private var replayRequest = 0

    private struct Filters: Equatable {
        var search: String
        var key: BeatKey?
        var minimum: String
        var maximum: String

        func tempoRange() throws -> ClosedRange<Double>? {
            if minimum.isEmpty && maximum.isEmpty { return nil }
            let lower = minimum.isEmpty ? 0 : Double(minimum)
            let upper = maximum.isEmpty ? Double.greatestFiniteMagnitude : Double(maximum)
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
    private var rowSelection: Binding<String?> {
        Binding(get: { selection }, set: select)
    }

    var body: some View {
        let request = Query(filters: filters, revision: model.beats.revision, limit: limit)
        VStack(spacing: 0) {
            searchBar
            Divider()
            if model.beats.opening {
                ProgressView("Opening Beat Finder…").frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if model.ssdRoot == nil {
                ContentUnavailableView {
                    Label("Connect the StudioHub SSD", systemImage: "externaldrive.badge.xmark")
                } actions: {
                    Button("Open Settings") { model.tab = .settings }
                }
            } else {
                HSplitView {
                    results.frame(minWidth: 310, idealWidth: 365, maxWidth: 430, maxHeight: .infinity)
                    Group {
                        if let track = selectedTrack, model.beats.library != nil {
                            BeatDetail(model: model, track: track, replayRequest: replayRequest).id(track.path)
                        } else {
                            ContentUnavailableView("Select a beat to audition", systemImage: "headphones")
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
        .onChange(of: filters) { limit = 150 }
        .onChange(of: selectedTrack) { previous, track in
            if let track, previous?.path == track.path { model.updateActiveBeat(track) }
        }
    }

    private var searchBar: some View {
        HStack(spacing: 12) {
            TextField("Search title, artist or tags", text: $search)
                .textFieldStyle(.roundedBorder)
                .accessibilityLabel("Search beats")
            Picker("Key / Camelot", selection: $key) {
                Text("Any key").tag(nil as BeatKey?)
                Divider()
                ForEach(BeatKey.all) { key in
                    Text(key.label).tag(Optional(key))
                }
            }
            .frame(width: 245)
            HStack(spacing: 6) {
                Text("BPM").foregroundStyle(.secondary)
                TextField("Min", text: $minBPM).accessibilityLabel("Minimum BPM")
                TextField("Max", text: $maxBPM).accessibilityLabel("Maximum BPM")
            }
            .textFieldStyle(.roundedBorder)
            .frame(width: 150)
        }
        .padding(14)
    }

    @ViewBuilder private var results: some View {
        if let queryError {
            ContentUnavailableView("Beat search", systemImage: "magnifyingglass",
                                   description: Text(queryError))
        } else if tracks.isEmpty {
            let unfiltered = search.isEmpty && key == nil && minBPM.isEmpty && maxBPM.isEmpty
            ContentUnavailableView(
                unfiltered ? "No indexed beats" : "No matching beats",
                systemImage: unfiltered ? "waveform" : "magnifyingglass",
                description: Text(unfiltered ? "Add audio to the Beats folder or configure Telegram Channel Sync."
                                  : "Adjust your search or filters.")
            )
        } else {
            VStack(spacing: 0) {
                List(selection: rowSelection) {
                    ForEach(tracks, id: \.path) { track in
                        BeatRow(track: track)
                            .onDrag { beatFileProvider(track) }
                            .onTapGesture {
                                if track.path == selection { replayRequest &+= 1 }
                                else { select(track.path) }
                            }
                            .listRowInsets(EdgeInsets())
                            .onHover { if $0 { model.beats.promote(track) } }
                            .tag(track.path)
                    }
                }
                .listStyle(.inset)
                if more {
                    Divider()
                    Button("Load More Beats") { limit += 150 }.padding(10)
                }
            }
        }
    }

    private func select(_ path: String?) {
        guard path != selection else { return }
        selection = path
        if let selectedTrack { model.selectBeat(selectedTrack) }
    }

    private var statusBar: some View {
        VStack(alignment: .leading, spacing: 6) {
            if let notice = model.beats.notice { NoticeLabel(notice: notice).lineLimit(2).help(notice.text) }
            HStack {
                Label("Telegram Channel Sync", systemImage: "arrow.triangle.2.circlepath")
                    .fontWeight(.medium)
                Text(model.beats.telegramStatus)
                    .foregroundStyle(model.beats.telegramHasError ? Color.orange : Color.secondary)
                    .lineLimit(1)
                    .help(model.beats.telegramStatus)
                Spacer()
                Text(model.ssdTitle).foregroundStyle(.secondary)
            }
            .font(.callout)
        }
        .padding(.horizontal, 14).padding(.vertical, 10)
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
            queryError = "Enter a valid BPM range."
            tracks = []
            more = false
            return
        }
        do {
            try await Task.sleep(for: .milliseconds(120))
            let matches = try await library.browse(search: query.filters.search, keys: query.filters.key?.aliases ?? [],
                                                  bpm: bpm, in: model.beats.folder, limit: query.limit + 1)
            try Task.checkCancellation()
            tracks = Array(matches.prefix(query.limit))
            more = matches.count > query.limit
            queryError = nil
        } catch {
            guard !Task.isCancelled else { return }
            queryError = error.localizedDescription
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
    var camelot: String { minor ? "\(Self.minorWheel[pitch])A" : "\(Self.majorWheel[pitch])B" }
    var label: String { "\(Self.names[pitch][0]) \(mode) · \(camelot)" }

    var aliases: [String] {
        Self.names[pitch].flatMap { note in
            let unicode = note.replacingOccurrences(of: "#", with: "♯").replacingOccurrences(of: "b", with: "♭")
            return note == unicode ? ["\(note) \(mode)"] : ["\(note) \(mode)", "\(unicode) \(mode)"]
        }
    }

    static func title(_ value: String?) -> String {
        guard let value else { return "— Key" }
        guard let match = all.first(where: { $0.aliases.contains { $0.caseInsensitiveCompare(value) == .orderedSame } })
        else { return value }
        return "\(value) · \(match.camelot)"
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
                if let bitrate = lowBitrate(track) {
                    Label("\(bitrate) kbps", systemImage: "exclamationmark.circle")
                        .font(.caption.weight(.medium))
                        .foregroundStyle(.orange)
                        .padding(.horizontal, 6).padding(.vertical, 2)
                        .background(.orange.opacity(0.12), in: Capsule())
                        .accessibilityLabel("Low bitrate, \(bitrate) kilobits per second")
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

private func lowBitrate(_ track: BeatTrack) -> Int? {
    guard let bitrate = track.bitrateKbps, bitrate > 0, bitrate <= 192 else { return nil }
    return bitrate
}

private func beatFileProvider(_ track: BeatTrack) -> NSItemProvider {
    let url = URL(fileURLWithPath: track.path)
    return NSItemProvider(item: url as NSURL, typeIdentifier: UTType.fileURL.identifier)
}

private struct BeatDetail: View {
    let model: StudioHubModel
    let track: BeatTrack
    let replayRequest: Int
    @State private var audition = BeatAudition()
    @State private var wave: BeatWaveform?
    @State private var waveformError: String?
    @State private var segments: [BeatSegment] = []
    @State private var segmentsError: String?
    @State private var changingTempo = false

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                VStack(alignment: .leading, spacing: 6) {
                    Text(track.title).font(.title2.weight(.semibold)).textSelection(.enabled)
                    if let artist = track.artist { Text(artist).foregroundStyle(.secondary) }
                    HStack(spacing: 12) {
                        Text(BeatKey.title(track.musicalKey))
                        Text(StudioReadout.bpm(track.bpm)).monospacedDigit()
                        if track.tempo?.isHalfTimeCandidate == true { halfSpeedButton }
                    }
                    .font(.callout)
                }

                if let wave {
                    WaveformView(wave: wave, segments: segments, drop: track.dropSeconds, playhead: audition.playhead)
                } else if let waveformError {
                    NoticeLabel(notice: StudioNotice(text: waveformError, isError: true))
                        .frame(minHeight: 115)
                } else {
                    ProgressView("Reading waveform…").frame(maxWidth: .infinity, minHeight: 115)
                }
                if let segmentsError { NoticeLabel(notice: StudioNotice(text: segmentsError, isError: true)) }

                HStack {
                    Button(audition.isPlaying ? "Stop" : track.dropSeconds == nil ? "Play from Start" : "Play from Drop",
                           systemImage: audition.isPlaying ? "stop.fill" : "play.fill") {
                        audition.toggle(at: track.dropSeconds)
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(!audition.isReady)
                    Spacer()
                    Label("Drag to Logic", systemImage: "arrow.up.right.square")
                        .padding(6)
                        .contentShape(Rectangle())
                        .onDrag { beatFileProvider(track) }
                        .help("Drag this audio file into a Logic Pro track.")
                }
                if let error = audition.error { NoticeLabel(notice: StudioNotice(text: error, isError: true)) }
                Divider()
                Button("Send to Stem Studio", systemImage: "arrow.right", action: { model.sendToStemStudio(track) })
                    .disabled(model.stem.isBusy)
            }
            .padding(18)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .task {
            guard !Task.isCancelled else { return }
            let url = URL(fileURLWithPath: track.path)
            audition.prepare(url)
            audition.toggle(at: nil)
            let read = Task.detached(priority: .utility) { try BeatWaveform.read(url) }
            do {
                let value = try await withTaskCancellationHandler { try await read.value } onCancel: { read.cancel() }
                try Task.checkCancellation()
                wave = value
            } catch {
                if !Task.isCancelled { waveformError = "The waveform could not be read. \(error.localizedDescription)" }
            }
        }
        .onChange(of: replayRequest) {
            guard !audition.isPlaying else { return }
            if !audition.isReady { audition.prepare(URL(fileURLWithPath: track.path)) }
            audition.toggle(at: nil)
        }
        .task(id: model.beats.revision) {
            guard let id = track.id, let library = model.beats.library else { return }
            do {
                let value = try await library.segments(for: id)
                try Task.checkCancellation()
                segments = value
                segmentsError = nil
            } catch {
                if !Task.isCancelled { segmentsError = error.localizedDescription }
            }
        }
        .onDisappear { audition.stop() }
    }

    private var halfSpeedButton: some View {
        Button {
            changingTempo = true
            Task {
                await model.setHalfSpeed(!track.usesHalfSpeed, for: track)
                changingTempo = false
            }
        } label: {
            Label("½× BPM", systemImage: track.usesHalfSpeed ? "checkmark.circle.fill" : "circle")
        }
        .disabled(changingTempo)
        .help("Toggle the catalog tempo between half-time and double-time.")
        .accessibilityValue(track.usesHalfSpeed ? "Half-time enabled" : "Half-time disabled")
    }
}

@MainActor @Observable
private final class BeatAudition {
    private(set) var isReady = false
    private(set) var isPlaying = false
    private(set) var playhead: Double?
    private(set) var error: String?
    @ObservationIgnored private var player: AVAudioPlayer?
    @ObservationIgnored private var tracking: Task<Void, Never>?

    func prepare(_ url: URL) {
        do {
            let player = try AVAudioPlayer(contentsOf: url)
            guard player.prepareToPlay() else { throw CocoaError(.fileReadCorruptFile) }
            self.player = player
            isReady = true
            error = nil
        } catch {
            player = nil
            isReady = false
            self.error = "Could not open this beat for playback. \(error.localizedDescription)"
        }
    }

    func toggle(at seconds: Double?) {
        if isPlaying { stop(); return }
        guard let player else { return }
        let start = seconds.flatMap { $0.isFinite && $0 >= 0 && $0 < player.duration ? $0 : nil } ?? 0
        player.currentTime = start
        guard player.play() else {
            error = "Could not start beat playback."
            return
        }
        error = nil
        isPlaying = true
        playhead = start
        tracking = Task { [weak self] in
            while !Task.isCancelled, let self, let player = self.player, player.isPlaying {
                playhead = player.currentTime
                try? await Task.sleep(for: .milliseconds(33))
            }
            if !Task.isCancelled { self?.stop() }
        }
    }

    func stop() {
        tracking?.cancel()
        tracking = nil
        player?.stop()
        isPlaying = false
        playhead = nil
    }
}

private struct BeatWaveform: Sendable {
    let peaks: [Float]
    let duration: Double

    static func read(_ url: URL) throws -> Self {
        let file = try AVAudioFile(forReading: url, commonFormat: .pcmFormatFloat32, interleaved: false)
        let format = file.processingFormat
        guard file.length > 0, format.sampleRate > 0,
              let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 8_192) else {
            throw CocoaError(.fileReadCorruptFile)
        }
        let bins = min(360, Int(file.length))
        let framesPerBin = max(1, (file.length - 1) / Int64(bins) + 1)
        var peaks = [Float](repeating: 0, count: Int((file.length - 1) / framesPerBin + 1))
        var offset: Int64 = 0
        while offset < file.length {
            try Task.checkCancellation()
            try file.read(into: buffer)
            guard buffer.frameLength > 0, let samples = buffer.floatChannelData else { break }
            for frame in 0..<Int(buffer.frameLength) {
                let index = min(peaks.count - 1, Int((offset + Int64(frame)) / framesPerBin))
                for channel in 0..<Int(format.channelCount) {
                    let value = abs(samples[channel][frame])
                    if value.isFinite { peaks[index] = max(peaks[index], value) }
                }
            }
            offset += Int64(buffer.frameLength)
        }
        guard offset > 0 else { throw CocoaError(.fileReadCorruptFile) }
        return Self(peaks: peaks, duration: Double(file.length) / format.sampleRate)
    }
}

private struct WaveformView: View {
    let wave: BeatWaveform
    let segments: [BeatSegment]
    let drop: Double?
    let playhead: Double?

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Canvas { context, size in
                let center = size.height / 2
                let stride = size.width / CGFloat(wave.peaks.count)
                var path = Path()
                for (bin, peak) in wave.peaks.enumerated() {
                    let x = (CGFloat(bin) + 0.5) * stride
                    let amplitude = CGFloat(min(1, peak)) * (center - 3)
                    path.move(to: CGPoint(x: x, y: center - amplitude))
                    path.addLine(to: CGPoint(x: x, y: center + max(0.8, amplitude)))
                }
                context.stroke(path, with: .color(.accentColor), lineWidth: max(0.7, stride * 0.65))
                marker(drop, color: .orange, context: context, size: size)
                marker(playhead, color: .primary, context: context, size: size)
            }
            .frame(height: 112)
            .background(.quaternary.opacity(0.45), in: RoundedRectangle(cornerRadius: 6))
            .accessibilityLabel("Waveform, \(StudioReadout.clock(wave.duration)) long")
            if !segments.isEmpty { segmentBar }
            HStack {
                if let drop {
                    Label("Drop at \(StudioReadout.clock(drop))", systemImage: "flag.fill")
                        .foregroundStyle(.orange)
                }
                Spacer()
                Text("\(StudioReadout.clock(playhead ?? 0)) / \(StudioReadout.clock(wave.duration))").monospacedDigit()
            }
            .font(.caption)
            .foregroundStyle(.secondary)
        }
    }

    private var segmentBar: some View {
        GeometryReader { proxy in
            ZStack(alignment: .leading) {
                ForEach(segments.indices, id: \.self) { index in
                    let segment = segments[index]
                    let start = fraction(segment.startSeconds)
                    let width = proxy.size.width * max(0, fraction(segment.endSeconds) - start)
                    let color = tint(segment.label)
                    RoundedRectangle(cornerRadius: 3).fill(color.opacity(0.25))
                        .overlay(alignment: .top) {
                            if width > 48 {
                                Text(segment.label.capitalized).font(.caption2).lineLimit(1)
                                    .padding(.top, 3)
                            }
                        }
                        .frame(width: max(0, width - 1), height: 18)
                        .offset(x: start * proxy.size.width)
                        .accessibilityLabel("\(segment.label) at \(StudioReadout.clock(segment.startSeconds))")
                }
                if let drop {
                    Capsule().fill(.orange)
                        .frame(width: 4, height: 18)
                        .offset(x: max(0, min(proxy.size.width - 4, fraction(drop) * proxy.size.width - 2)))
                        .help("Drop at \(StudioReadout.clock(drop))")
                        .accessibilityLabel("Drop at \(StudioReadout.clock(drop))")
                }
            }
        }
        .frame(height: 18)
    }

    private func tint(_ label: String) -> Color {
        switch label.lowercased() {
        case "intro": .blue
        case "verse": .teal
        case "chorus": .purple
        case "drop": .orange
        default: .secondary
        }
    }

    private func fraction(_ seconds: Double) -> Double {
        guard seconds.isFinite else { return 0 }
        return min(1, max(0, seconds / wave.duration))
    }

    private func marker(_ time: Double?, color: Color, context: GraphicsContext, size: CGSize) {
        guard let time else { return }
        let x = fraction(time) * size.width
        var line = Path()
        line.move(to: CGPoint(x: x, y: 0))
        line.addLine(to: CGPoint(x: x, y: size.height))
        context.stroke(line, with: .color(color), lineWidth: 2)
    }
}
