import AppKit
import Observation
import StudioAudioCapture
import SwiftUI

enum StudioReadout {
    static func level(_ value: Double?, unit: String) -> String {
        guard let value, value.isFinite else { return "— \(unit)" }
        return "\(value.formatted(.number.precision(.fractionLength(1)))) \(unit)"
    }

    static func bpm(_ value: Double?) -> String {
        guard let value, value.isFinite, value > 0 else { return "— BPM" }
        return "\(value.formatted(.number.precision(.fractionLength(0...1)))) BPM"
    }

    static func clock(_ seconds: Double) -> String {
        guard seconds.isFinite, seconds >= 0, seconds < Double(Int32.max) else { return "—" }
        let total = Int(seconds)
        return "\(total / 60):\(String(format: "%02d", total % 60))"
    }
}

@MainActor @Observable
final class LiveCapture {
    private(set) var meter: MeteringSnapshot?
    private(set) var music: LiveMusicSnapshot?
    private(set) var status: ProcessTapStatus = .stopped
    private(set) var captureError: String?
    private(set) var shortcutError: String?
    private(set) var isExporting = false
    private(set) var notice: StudioNotice?
    private(set) var musicLocked = false
    var musicMode: LiveMusicMode = .studio
    var ssdRoot: URL?

    @ObservationIgnored let engine = ProcessTapEngine()
    @ObservationIgnored private var pollTask: Task<Void, Never>?
    @ObservationIgnored private var exportTask: Task<Void, Never>?
    @ObservationIgnored private var startTask: Task<Void, Never>?
    @ObservationIgnored private var shortcut: ShadowPlayHotKey?
    @ObservationIgnored private var starting = false
    @ObservationIgnored private var stopping = false

    var key: String? { music?.key?.name }
    var bpm: Double? { music?.beatsPerMinute }
    var effectiveSampleRate: Double? {
        switch status {
        case .running(let rate), .waitingForAudio(let rate): Double(rate.effective)
        case .stopped, .reconnecting, .verifyingSampleRate, .zeroStream: nil
        }
    }
    var musicLabel: String { "\(key ?? "— Key") · \(StudioReadout.bpm(bpm?.rounded()))" }
    var canLockMusic: Bool { musicLocked || key != nil || bpm != nil }
    var integratedLUFS: Double? {
        guard let value = meter?.integratedLUFS, value.isFinite else { return nil }
        return value
    }

    func start() {
        guard pollTask == nil else { return }
        do {
            shortcut = try engine.registerShadowPlayHotKey(onTrigger: { [weak self] in self?.saveShadowPlay() })
        } catch {
            shortcutError = "Could not register global ⌘⇧S."
        }
        startCapture()
        pollTask = Task { [weak self, engine] in
            while !Task.isCancelled {
                let state = await engine.status()
                let meter = await engine.meteringSnapshot()
                let music = await engine.liveMusicSnapshot(mode: self?.musicMode ?? .studio)
                if let self {
                    status = state
                    self.meter = meter
                    if !musicLocked { self.music = music }
                    if case .running = state { captureError = nil }
                }
                try? await Task.sleep(for: .milliseconds(250))
            }
        }
    }

    func retry() { startCapture(restart: true) }

    func resetMetering() { engine.resetMetering() }

    func toggleMusicLock() {
        if canLockMusic { musicLocked.toggle() }
    }

    func stop() async {
        stopping = true
        pollTask?.cancel()
        shortcut?.cancel()
        await startTask?.value
        await exportTask?.value
        try? await engine.stop()
    }

    func saveShadowPlay() {
        guard !stopping, !isExporting else { return }
        guard let ssdRoot else {
            notice = StudioNotice(text: "Connect the StudioHub SSD to save ShadowPlay.", isError: true)
            return
        }
        let metadata = ShadowPlayMetadata(key: key, bpm: bpm, integratedLUFS: integratedLUFS)
        isExporting = true
        notice = nil
        exportTask = Task {
            defer {
                isExporting = false
                exportTask = nil
            }
            do {
                let file = try await engine.exportShadowPlay(to: ssdRoot, metadata: metadata)
                notice = StudioNotice(text: "Saved \(file.lastPathComponent)")
            } catch {
                let message: String
                switch error {
                case ShadowPlayError.noBufferedAudio: message = "Play audio to fill the ShadowPlay buffer."
                case ShadowPlayError.ssdUnavailable: message = "The ShadowPlay SSD is unavailable."
                case ShadowPlayError.waveWriteFailed(let code): message = "Could not write the ShadowPlay WAV (\(code))."
                default: message = "Could not save ShadowPlay."
                }
                notice = StudioNotice(text: message, isError: true)
            }
        }
    }

    private func startCapture(restart: Bool = false) {
        guard !stopping, !starting else { return }
        starting = true
        captureError = nil
        startTask = Task {
            defer {
                starting = false
                startTask = nil
            }
            do {
                if restart { try await engine.stop() }
                try await engine.start()
            } catch {
                captureError = "System audio capture could not start (\(error))."
            }
        }
    }
}

@MainActor
func makeMeteringPanel(_ capture: LiveCapture, delegate: any NSWindowDelegate) -> NSPanel {
    let panel = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 438, height: 282),
                        styleMask: [.titled, .closable, .utilityWindow, .nonactivatingPanel],
                        backing: .buffered, defer: false)
    panel.title = "Metering HUD"
    panel.isFloatingPanel = true
    panel.level = .floating
    panel.hidesOnDeactivate = false
    panel.becomesKeyOnlyIfNeeded = true
    panel.isReleasedWhenClosed = false
    panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
    panel.delegate = delegate
    let controller = NSHostingController(rootView: MeteringHUD(capture: capture))
    panel.contentViewController = controller
    panel.center()
    panel.setFrameAutosaveName("StudioHub.MeteringHUD")
    return panel
}

private struct MeteringHUD: View {
    let capture: LiveCapture
    @State private var meter: MeteringSnapshot?

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Label(capture.musicLabel, systemImage: "music.note")
                    .font(.headline)
                    .monospacedDigit()
                Spacer()
                Text(health).font(.caption).foregroundStyle(.secondary)
                MusicLockButton(capture: capture)
            }
            Divider()
            level("Short-term", value: meter?.shortTermLUFS, unit: "LUFS", range: -60...0)
            level("Integrated", value: meter?.integratedLUFS, unit: "LUFS", range: -60...0, resets: true)
            level("True Peak", value: meter?.truePeakDBTP, unit: "dBTP", range: -36...0, resets: true)
            level("Phase correlation", value: meter?.stereoCorrelation, unit: "", range: -1...1)
            if meter?.integratedHistoryTruncated == true {
                Text("Integrated LUFS covers the first 8 hours of capture.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            captureWarning
            HStack {
                Button("ShadowPlay", systemImage: "record.circle", action: capture.saveShadowPlay)
                    .disabled(capture.isExporting)
                    .help("Save up to 60 seconds to the SSD (⌘⇧S)")
                if capture.isExporting { ProgressView().controlSize(.small) }
                if let notice = capture.notice {
                    NoticeLabel(notice: notice).lineLimit(1).help(notice.text)
                }
                Spacer(minLength: 8)
                Button("Reset", systemImage: "arrow.counterclockwise", action: capture.resetMetering)
                    .help("Reset Integrated LUFS and True Peak max hold")
            }
        }
        .padding(16)
        .frame(width: 438)
        .fixedSize(horizontal: true, vertical: true)
        .task {
            let clock = ContinuousClock()
            let interval = Duration.nanoseconds(1_000_000_000 / 60)
            while !Task.isCancelled {
                let next = clock.now.advanced(by: interval)
                meter = await capture.engine.meteringSnapshot()
                try? await clock.sleep(until: next, tolerance: .milliseconds(1))
            }
        }
    }

    private var health: String {
        switch capture.status {
        case .running(let rate):
            "\((Double(rate.effective) / 1000).formatted(.number.precision(.fractionLength(0...1)))) kHz"
        case .waitingForAudio: "Waiting for audio"
        case .verifyingSampleRate: "Verifying sample rate"
        case .reconnecting: "Reconnecting"
        case .zeroStream: "Zero stream"
        case .stopped: "Capture stopped"
        }
    }

    @ViewBuilder private var captureWarning: some View {
        if case .zeroStream(let cause) = capture.status {
            VStack(alignment: .leading, spacing: 6) {
                Label("Check system audio recording access", systemImage: "exclamationmark.triangle")
                    .font(.callout.weight(.semibold))
                Text(cause == .noFrames ? "StudioHub received no audio frames for 2 seconds."
                     : "Active audio apps have produced silence for 2 seconds.")
                    .font(.caption)
                HStack {
                    if let settings = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture") {
                        Link("Open Privacy Settings", destination: settings)
                    }
                    Button("Retry Capture", action: capture.retry)
                }
            }
            .padding(10)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(.orange.opacity(0.14), in: RoundedRectangle(cornerRadius: 8))
        } else if let error = capture.captureError {
            HStack {
                NoticeLabel(notice: StudioNotice(text: error, isError: true))
                Button("Retry Capture", action: capture.retry)
            }
        }
        if let error = capture.shortcutError {
            NoticeLabel(notice: StudioNotice(text: error, isError: true))
        }
    }

    private func level(_ title: String, value: Double?, unit: String, range: ClosedRange<Double>,
                       resets: Bool = false) -> some View {
        let finite = value.flatMap { $0.isFinite ? $0 : nil }
        let readout = unit.isEmpty
            ? finite?.formatted(.number.precision(.fractionLength(2))) ?? "—"
            : StudioReadout.level(finite, unit: unit)
        let limit = finite.map { min(max($0, range.lowerBound), range.upperBound) }
        let fraction = limit.map { ($0 - range.lowerBound) / (range.upperBound - range.lowerBound) } ?? 0
        let isPhase = unit.isEmpty
        let warning = (isPhase && (finite ?? 0) < 0) || (unit == "dBTP" && (finite ?? -100) > -1)
        let color = warning ? Color.orange : Color.accentColor
        return HStack(spacing: 10) {
            Text(title).frame(width: 116, alignment: .leading)
            GeometryReader { proxy in
                Capsule().fill(.quaternary)
                    .overlay(alignment: .leading) {
                        if isPhase {
                            Rectangle().fill(.secondary.opacity(0.7)).frame(width: 1)
                                .offset(x: proxy.size.width / 2)
                            if finite != nil {
                                Capsule().fill(color)
                                    .frame(width: proxy.size.width * abs(fraction - 0.5))
                                    .offset(x: proxy.size.width * min(0.5, fraction))
                            }
                        } else {
                            Capsule().fill(color).frame(width: proxy.size.width * fraction)
                        }
                    }
            }
            .frame(height: 6)
            .accessibilityHidden(true)
            if resets {
                Button(action: capture.resetMetering) {
                    Text(readout).monospacedDigit().frame(width: 99, alignment: .trailing)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help("Reset Integrated LUFS and True Peak max hold")
                .accessibilityLabel("Reset \(title), current value \(readout)")
            } else {
                Text(readout).monospacedDigit().frame(width: 99, alignment: .trailing)
            }
        }
        .font(.callout)
        .accessibilityElement(children: .contain)
    }
}

struct MusicLockButton: View {
    let capture: LiveCapture

    var body: some View {
        Button(capture.musicLocked ? "Unlock" : "Lock",
               systemImage: capture.musicLocked ? "lock.fill" : "lock.open", action: capture.toggleMusicLock)
            .controlSize(.small)
            .disabled(!capture.canLockMusic)
            .help(capture.musicLocked ? "Resume live key and BPM" : "Hold the current key and BPM")
    }
}
