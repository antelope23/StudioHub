import SwiftUI

@MainActor
public struct PitchEditorView: View {
    private let session: PitchEditorSession
    private let engine: PitchRenderEngine
    private let ssdRoot: URL?
    private let commercialSafeOnly: Bool
    private let onNeuralBounce: ((NeuralPitchBounceRequest) -> Void)?

    @State private var audition = PitchAudition()
    @State private var auditionOnEdit = true
    @State private var zoom: CGFloat = 160
    @State private var bounceTask: Task<Void, Never>?
    @State private var bounceMessage: String?
    @State private var bounceFailed = false

    public init(
        session: PitchEditorSession, renderEngine: PitchRenderEngine = .init(), ssdRoot: URL? = nil,
        commercialSafeOnly: Bool = false, onNeuralBounce: ((NeuralPitchBounceRequest) -> Void)? = nil
    ) {
        self.session = session
        self.engine = renderEngine
        self.ssdRoot = ssdRoot
        self.commercialSafeOnly = commercialSafeOnly
        self.onNeuralBounce = onNeuralBounce
    }

    public var body: some View {
        VStack(spacing: 0) {
            toolbar
            Divider()
            PitchRoll(session: session, pointsPerSecond: zoom, audition: auditionNote)
                .id(ObjectIdentifier(session))
                .frame(minHeight: 160)
            Divider()
            inspector
            if let message = audition.errorMessage ?? bounceMessage {
                Divider()
                Text(message)
                    .font(.callout)
                    .foregroundStyle(audition.errorMessage != nil || bounceFailed ? PitchEditorColors.trace : PitchEditorColors.text)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 16)
                    .padding(.vertical, 8)
                    .textSelection(.enabled)
            }
        }
        .background(PitchEditorColors.panel)
        .foregroundStyle(PitchEditorColors.text)
        .tint(PitchEditorColors.accent)
        .environment(\.colorScheme, .dark)
        .onDisappear {
            audition.stop()
            bounceTask?.cancel()
            bounceTask = nil
            session.cancelEdit()
        }
    }

    private var toolbar: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 14) {
                title
                transport
                Spacer(minLength: 0)
                keyControls
                bounceButton
            }
            VStack(alignment: .leading, spacing: 10) {
                HStack(spacing: 14) {
                    title
                    Spacer(minLength: 0)
                    transport
                }
                HStack(spacing: 14) {
                    keyControls
                    Spacer(minLength: 0)
                    bounceButton
                }
            }
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 8) {
                    title
                    Spacer(minLength: 0)
                    transport
                }
                keyControls
                bounceButton.frame(maxWidth: .infinity, alignment: .trailing)
            }
        }
        .controlSize(.small)
        .padding(.horizontal, 14)
        .padding(.vertical, 11)
    }

    private var title: some View {
        Text("Pitch Editor")
            .font(.system(size: 15, weight: .semibold))
            .fixedSize()
            .help(session.document.sourceWAV?.lastPathComponent ?? "Vocal Pitch Editor")
    }

    private var transport: some View {
        HStack(spacing: 5) {
            Button {
                if audition.isPlayingTake {
                    audition.stop()
                } else {
                    audition.playTake(session.snapshot(), engine: engine)
                }
            } label: {
                Label(audition.isPlayingTake ? "Stop" : "Preview",
                      systemImage: audition.isPlayingTake ? "stop.fill" : "play.fill")
            }
            .help(audition.isPlayingTake ? "Stop preview" : "Play the edited take")
            Button {
                auditionOnEdit.toggle()
                if !auditionOnEdit && !audition.isPlayingTake { audition.stop() }
            } label: {
                Label("Audition Note Edits", systemImage: auditionOnEdit ? "speaker.wave.2" : "speaker.slash")
                    .labelStyle(.iconOnly)
            }
            .accessibilityValue(auditionOnEdit ? "On" : "Off")
            .help(auditionOnEdit ? "Mute note auditions" : "Hear note edits as you drag")
            Button {
                session.undo()
                auditionSelection()
            } label: {
                Label("Undo", systemImage: "arrow.uturn.backward").labelStyle(.iconOnly)
            }
            .keyboardShortcut("z", modifiers: .command)
            .disabled(!session.canUndo)
            .help("Undo the last edit (⌘Z)")
            Button {
                session.redo()
                auditionSelection()
            } label: {
                Label("Redo", systemImage: "arrow.uturn.forward").labelStyle(.iconOnly)
            }
            .keyboardShortcut("z", modifiers: [.command, .shift])
            .disabled(!session.canRedo)
            .help("Redo the last edit (⇧⌘Z)")
        }
        .buttonStyle(.bordered)
        .fixedSize()
    }

    private var keyControls: some View {
        HStack(spacing: 6) {
            Picker("Root Note", selection: Binding(
                get: { session.key.tonic },
                set: { session.setKey(PitchKey(tonic: $0, scale: session.key.scale)) }
            )) {
                ForEach(PitchKey.pitchClassNames.indices, id: \.self) { index in
                    Text(PitchKey.pitchClassNames[index]).tag(index)
                }
            }
            .labelsHidden()
            .fixedSize()
            Picker("Scale", selection: Binding(
                get: { session.key.scale },
                set: { session.setKey(PitchKey(tonic: session.key.tonic, scale: $0)) }
            )) {
                ForEach(PitchScale.allCases, id: \.self) { scale in Text(scale.rawValue).tag(scale) }
            }
            .labelsHidden()
            .fixedSize()
            Button("Snap to Key") {
                session.snapToKey(noteID: session.selectedNoteID)
                auditionSelection()
            }
            .disabled(session.selectedNote?.isLocked ?? !session.notes.contains { !$0.isLocked })
            .help("Snap the selected note or all unlocked notes if nothing is selected")
        }
        .pickerStyle(.menu)
        .fixedSize()
    }

    private var bounceButton: some View {
        Button(action: exportBounce) {
            if bounceTask == nil {
                Label("HQ Neural Bounce", systemImage: "waveform")
            } else {
                HStack(spacing: 6) {
                    ProgressView().controlSize(.mini)
                    Text("Preparing Bounce…")
                }
            }
        }
        .buttonStyle(.borderedProminent)
        .disabled(ssdRoot == nil || session.document.sourceWAV == nil || !session.requiresNeuralBounce || bounceTask != nil)
        .help(bounceHelp)
        .fixedSize()
    }

    private var bounceHelp: String {
        if session.document.sourceWAV == nil { return "Open the original WAV to export a bounce." }
        if ssdRoot == nil { return "Choose an export SSD in StudioHub to prepare the bounce." }
        if !session.requiresNeuralBounce { return "Available for pitch shifts greater than two semitones." }
        return "Prepare the original WAV, target F0 and warp map for neural resynthesis."
    }

    private var inspector: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 18) {
                selection
                editSliders
                zoomControls
            }
            VStack(alignment: .leading, spacing: 10) {
                HStack {
                    selection
                    Spacer(minLength: 0)
                    zoomControls
                }
                editSliders
            }
        }
        .controlSize(.small)
        .padding(.horizontal, 14)
        .padding(.vertical, 11)
    }

    private var selection: some View {
        HStack(spacing: 10) {
            if let note = session.selectedNote {
                let pitch = session.centerPitch(of: note)
                let nearest = min(127, max(0, Int(pitch.rounded())))
                let cents = Int(((pitch - Double(nearest)) * 100).rounded())
                VStack(alignment: .leading, spacing: 3) {
                    Text("\(PitchKey.noteName(nearest))  \(String(format: "%+d", cents))¢")
                        .font(.system(size: 12, weight: .semibold, design: .monospaced))
                    Text("\(note.duration.formatted(.number.precision(.fractionLength(3)))) s")
                        .font(.system(size: 10, design: .monospaced))
                        .foregroundStyle(PitchEditorColors.secondary)
                }
                Button {
                    session.setLocked(!note.isLocked, for: note.id)
                } label: {
                    Label(note.isLocked ? "Unlock Note" : "Lock Note",
                          systemImage: note.isLocked ? "lock.fill" : "lock.open")
                        .labelStyle(.iconOnly)
                }
                .buttonStyle(.bordered)
                .help(note.isLocked ? "Unlock selected note" : "Protect selected note from edits")
            } else {
                Text("Select a note")
                    .font(.callout)
                    .foregroundStyle(PitchEditorColors.secondary)
            }
        }
        .frame(minWidth: 108, alignment: .leading)
        .fixedSize(horizontal: true, vertical: false)
    }

    private var editSliders: some View {
        HStack(spacing: 16) {
            slider("Pitch Center", keyPath: \.pitchCorrection, defaultValue: 0, range: 0...1,
                   step: 0.01, unit: "%", format: { String(Int(($0 * 100).rounded())) },
                   apply: session.setPitchCorrection)
                .help("Correct detected center detuning while preserving pitch drift.")
            slider("Vibrato Scale", keyPath: \.vibratoScale, defaultValue: 1, range: 0...2,
                   step: 0.01, unit: "×", format: { $0.formatted(.number.precision(.fractionLength(2))) },
                   apply: session.setVibratoScale)
                .help("Scale the pitch variation around the note's drift.")
            slider("Formant Shift", keyPath: \.formantShift, defaultValue: 0, range: -12...12,
                   step: 0.1, unit: " st", format: { $0.formatted(.number.precision(.fractionLength(1))) },
                   apply: session.setFormantShift)
                .help("Shift the vocal formants independently of pitch in preview.")
        }
    }

    private func slider(
        _ title: String, keyPath: KeyPath<VocalNoteBlock, Double>, defaultValue: Double,
        range: ClosedRange<Double>, step: Double, unit: String, format: (Double) -> String,
        apply: @escaping (Double, UUID) -> Void
    ) -> some View {
        let note = session.selectedNote
        let value = note?[keyPath: keyPath] ?? defaultValue
        return VStack(alignment: .leading, spacing: 4) {
            HStack(alignment: .firstTextBaseline, spacing: 7) {
                Text(title)
                    .font(.system(size: 11, weight: .medium))
                    .fixedSize()
                Spacer(minLength: 0)
                Text(format(value) + unit)
                    .font(.system(size: 10, design: .monospaced))
                    .foregroundStyle(PitchEditorColors.secondary)
                    .fixedSize()
            }
            Slider(value: Binding(
                get: { session.selectedNote?[keyPath: keyPath] ?? defaultValue },
                set: {
                    guard let id = session.selectedNoteID else { return }
                    apply(($0 / step).rounded() * step, id)
                    auditionNote(id)
                }
            ), in: range, label: { Text(title) }, onEditingChanged: { editing in
                if editing { session.beginEdit() } else { session.endEdit() }
            })
            .labelsHidden()
            .accessibilityValue(format(value) + unit)
        }
        .frame(minWidth: 110, maxWidth: .infinity)
        .disabled(note == nil || note?.isLocked == true)
    }

    private var zoomControls: some View {
        HStack(spacing: 5) {
            Button { zoom = max(80, zoom / 1.5) } label: {
                Label("Zoom Out", systemImage: "minus.magnifyingglass").labelStyle(.iconOnly)
            }
            .disabled(zoom <= 80)
            .help("Zoom out on the time axis")
            Button { zoom = min(1_440, zoom * 1.5) } label: {
                Label("Zoom In", systemImage: "plus.magnifyingglass").labelStyle(.iconOnly)
            }
            .disabled(zoom >= 1_440)
            .help("Zoom in on the time axis")
        }
        .buttonStyle(.bordered)
        .fixedSize()
    }

    private func auditionSelection() {
        if let id = session.selectedNoteID { auditionNote(id) }
    }

    private func auditionNote(_ id: UUID) {
        guard auditionOnEdit else { return }
        audition.audition(id, in: session.snapshot(), engine: engine)
    }

    private func exportBounce() {
        guard let ssdRoot, bounceTask == nil else { return }
        let snapshot = session.snapshot()
        let engine = self.engine
        let safe = commercialSafeOnly
        bounceMessage = nil
        let worker = Task.detached(priority: .userInitiated) {
            try engine.exportNeuralBounce(snapshot, ssdRoot: ssdRoot, commercialSafeOnly: safe)
        }
        bounceTask = Task {
            do {
                let request = try await withTaskCancellationHandler { try await worker.value } onCancel: { worker.cancel() }
                try Task.checkCancellation()
                bounceFailed = false
                bounceMessage = "Bounce inputs prepared in \(request.inputWAV.deletingLastPathComponent().path)"
                onNeuralBounce?(request)
            } catch {
                guard !Task.isCancelled else { return }
                bounceFailed = true
                bounceMessage = error.localizedDescription
            }
            bounceTask = nil
        }
    }
}
