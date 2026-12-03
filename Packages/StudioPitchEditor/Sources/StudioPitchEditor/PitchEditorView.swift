import StudioQuickHelp
import SwiftUI

@MainActor
public struct PitchEditorView: View {
    private let session: PitchEditorSession
    private let engine: PitchRenderEngine
    private let ssdRoot: URL?
    private let commercialSafeOnly: Bool
    private let referenceKey: PitchKey?
    private let onBouncePreparationChanged: ((Bool) -> Void)?
    private let onNeuralBounce: ((NeuralPitchBounceRequest) -> Void)?

    @State private var audition = PitchAudition()
    @State private var auditionOnEdit = true
    @State private var zoom: CGFloat = 160
    @State private var bounceTask: Task<Void, Never>?
    @State private var bounceMessage: String?
    @State private var bounceFailed = false
    @State private var keySelection: KeyScaleSelection?

    public init(
        session: PitchEditorSession, renderEngine: PitchRenderEngine = .init(), ssdRoot: URL? = nil,
        commercialSafeOnly: Bool = false, referenceKey: PitchKey? = nil,
        onBouncePreparationChanged: ((Bool) -> Void)? = nil,
        onNeuralBounce: ((NeuralPitchBounceRequest) -> Void)? = nil
    ) {
        self.session = session
        self.engine = renderEngine
        self.ssdRoot = ssdRoot
        self.commercialSafeOnly = commercialSafeOnly
        self.referenceKey = referenceKey
        self.onBouncePreparationChanged = onBouncePreparationChanged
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
                Group {
                    if audition.errorMessage != nil {
                        StudioIssueView("Не удалось воспроизвести вокал.", details: message)
                    } else if bounceFailed {
                        StudioIssueView("Не удалось подготовить вокал к рендеру.", details: message)
                    } else {
                        Text(message).font(.callout).textSelection(.enabled)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 16)
                .padding(.vertical, 8)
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
        VStack(alignment: .leading, spacing: 8) {
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 14) {
                    title
                    transport
                    Spacer(minLength: 0)
                    bounceButton
                }
                VStack(alignment: .leading, spacing: 8) {
                    HStack(spacing: 8) {
                        title
                        Spacer(minLength: 0)
                        transport
                    }
                    bounceButton.frame(maxWidth: .infinity, alignment: .trailing)
                }
            }
            keyControls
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
            .quickHelp("Прослушивает дубль с текущими правками.",
                       "Сравните начало и конец фразы, особенно после сдвига нот по времени.")
            Button {
                auditionOnEdit.toggle()
                if !auditionOnEdit && !audition.isPlayingTake { audition.stop() }
            } label: {
                Label("Audition Note Edits", systemImage: auditionOnEdit ? "speaker.wave.2" : "speaker.slash")
                    .labelStyle(.iconOnly)
            }
            .accessibilityValue(auditionOnEdit ? "On" : "Off")
            .quickHelp("Включает звук ноты при редактировании.",
                       "Оставьте включённым, пока подбираете высоту. Выключите для тихой работы с сеткой.")
            Button {
                session.undo()
                auditionSelection()
            } label: {
                Label("Undo", systemImage: "arrow.uturn.backward").labelStyle(.iconOnly)
            }
            .keyboardShortcut("z", modifiers: .command)
            .disabled(!session.canUndo)
            .quickHelp("Отменяет последнюю правку ноты (⌘Z).", "Сравните с предыдущим вариантом на слух.")
            Button {
                session.redo()
                auditionSelection()
            } label: {
                Label("Redo", systemImage: "arrow.uturn.forward").labelStyle(.iconOnly)
            }
            .keyboardShortcut("z", modifiers: [.command, .shift])
            .disabled(!session.canRedo)
            .quickHelp("Возвращает отменённую правку (⇧⌘Z).", "Верните удачный вариант после сравнения.")
        }
        .buttonStyle(.bordered)
        .fixedSize()
    }

    private var keyControls: some View {
        HStack(alignment: .top, spacing: 8) {
            KeyScalePicker(selection: Binding(get: {
                if let keySelection, keySelection.key == session.key { return keySelection }
                return .chosen(session.key)
            }, set: {
                keySelection = $0
                session.setKey($0.key)
            }), input: .constant(session.document.sourceWAV), referenceKey: referenceKey, noKeyLabel: "Хроматический")
            Button("Snap to Key") {
                session.snapToKey(noteID: session.selectedNoteID)
                auditionSelection()
            }
            .buttonStyle(.bordered)
            .disabled(session.selectedNote?.isLocked ?? !session.notes.contains { !$0.isLocked })
            .quickHelp("Привязывает ноту к ближайшей ступени выбранной гаммы.",
                       "Выберите одну ноту для точечной правки. Без выделения меняются все незаблокированные ноты.")
        }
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
        .quickHelp("Пересинтезирует голос по правкам высоты и времени.", bounceHelp)
        .fixedSize()
    }

    private var bounceHelp: String {
        if session.document.sourceWAV == nil { return "Откройте исходный WAV перед экспортом." }
        if ssdRoot == nil { return "Подключите SSD и дождитесь освобождения рендера." }
        if !session.requiresNeuralBounce { return "Доступно при сдвиге больше двух полутонов. Меньшие правки проверьте через Preview." }
        return "Используйте установленный SoulX-Singer Clean и сравните результат с Preview."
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
                .quickHelp(note.isLocked ? "Снимает защиту с ноты." : "Защищает ноту от правок.",
                           "Зафиксируйте удачные ноты перед групповой привязкой к гамме.")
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
                .quickHelp("Подтягивает центр ноты к нужной высоте.",
                           "Начните с умеренной коррекции, чтобы сохранить движение голоса.")
            slider("Vibrato Scale", keyPath: \.vibratoScale, defaultValue: 1, range: 0...2,
                   step: 0.01, unit: "×", format: { $0.formatted(.number.precision(.fractionLength(2))) },
                   apply: session.setVibratoScale)
                .quickHelp("Меняет размах вибрато на выбранной ноте.",
                           "Убавьте на слишком качающейся ноте и сравните окончание фразы.")
            slider("Formant Shift", keyPath: \.formantShift, defaultValue: 0, range: -12...12,
                   step: 0.1, unit: " st", format: { $0.formatted(.number.precision(.fractionLength(1))) },
                   apply: session.setFormantShift)
                .quickHelp("Меняет окраску голоса в Preview, сохраняя высоту ноты.",
                           "Делайте небольшие сдвиги и слушайте, сохраняется ли естественность гласных.")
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
            .quickHelp("Отдаляет шкалу времени.", "Отдалите, чтобы сравнить ритм целой фразы.")
            Button { zoom = min(1_440, zoom * 1.5) } label: {
                Label("Zoom In", systemImage: "plus.magnifyingglass").labelStyle(.iconOnly)
            }
            .disabled(zoom >= 1_440)
            .quickHelp("Приближает шкалу времени.", "Приблизьте, чтобы точнее поставить границу ноты.")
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
        onBouncePreparationChanged?(true)
        let worker = Task.detached(priority: .userInitiated) {
            try engine.exportNeuralBounce(snapshot, ssdRoot: ssdRoot, commercialSafeOnly: safe)
        }
        bounceTask = Task {
            defer { onBouncePreparationChanged?(false) }
            do {
                let request = try await withTaskCancellationHandler { try await worker.value } onCancel: { worker.cancel() }
                if Task.isCancelled {
                    request.discardStaging()
                    return
                }
                bounceFailed = false
                if onNeuralBounce == nil {
                    bounceMessage = "Файлы для рендера сохранены в \(request.inputWAV.deletingLastPathComponent().path)"
                }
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
