import StudioAudioCapture
import StudioQuickHelp
import SwiftUI

public enum KeyScaleSelection: Equatable, Sendable {
    case chosen(PitchKey)
    case detected(PitchKey, source: URL, confidence: Double)

    public var key: PitchKey {
        switch self {
        case .chosen(let key), .detected(let key, _, _): key
        }
    }

    public func forInput(_ input: URL?) -> Self? {
        if case .detected(_, let source, _) = self, source != input { return nil }
        return self
    }
}

@MainActor
public struct KeyScalePicker: View {
    @Binding private var selection: KeyScaleSelection
    @Binding private var input: URL?
    private let referenceKey: PitchKey?
    private let noKeyLabel: String

    @State private var analysisTask: Task<Void, Never>?
    @State private var failure: AnalysisFailure?

    private enum AnalysisFailure {
        case noKey
        case failed(String)
    }

    public init(selection: Binding<KeyScaleSelection>, input: Binding<URL?>, referenceKey: PitchKey?,
                noKeyLabel: String = "Без тональности") {
        _selection = selection
        _input = input
        self.referenceKey = referenceKey
        self.noKeyLabel = noKeyLabel
    }

    private var key: PitchKey { selection.key }

    public var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 8) {
                    keyPickers
                    keyActions
                }
                VStack(alignment: .leading, spacing: 6) {
                    keyPickers
                    keyActions
                }
            }
            .pickerStyle(.menu)
            .buttonStyle(.bordered)
            .controlSize(.small)

            status.font(.caption)
        }
        .onChange(of: input) { clearAnalysis() }
        .onDisappear(perform: clearAnalysis)
    }

    private var keyPickers: some View {
        HStack(spacing: 8) {
            HStack(spacing: 4) {
                Text("Тоника").font(.callout).accessibilityHidden(true)
                Picker("Тоника", selection: Binding(
                    get: { key.tonic },
                    set: { select(PitchKey(tonic: $0, scale: key.scale)) }
                )) {
                    ForEach(PitchKey.pickerRoots.indices, id: \.self) { index in
                        Text(PitchKey.pickerRoots[index]).tag(index)
                    }
                }
                .labelsHidden()
            }
            .quickHelp("Задаёт основную ноту тональности.", "Возьмите тональность бита или проекта Logic.")
            HStack(spacing: 4) {
                Text("Лад").font(.callout).accessibilityHidden(true)
                Picker("Лад", selection: Binding(
                    get: { key.scale },
                    set: { select(PitchKey(tonic: key.tonic, scale: $0)) }
                )) {
                    Text(noKeyLabel).tag(PitchScale.chromatic)
                    if key.scale != .chromatic, key.workerName == nil {
                        Text(key.scale.pickerTitle).tag(key.scale)
                    }
                    ForEach(PitchKey.pickerScales, id: \.self) { scale in
                        Text(scale.pickerTitle).tag(scale)
                    }
                }
                .labelsHidden()
            }
            .quickHelp("Задаёт гамму для текущей задачи.", "Сверьте мажор или минор перед привязкой нот или построением хора.")
        }
        .fixedSize()
    }

    private var keyActions: some View {
        HStack(spacing: 8) {
            Button("Из Beat Finder / HUD") {
                if let referenceKey { select(referenceKey) }
            }
            .disabled(referenceKey == nil)
            .quickHelp("Берёт тональность из Beat Finder или Metering HUD.",
                       "Выберите проверенный бит, особенно если сухой голос трудно проанализировать.")

            Button("Определить Key", action: startAnalysis)
                .disabled(input == nil || analysisTask != nil)
                .quickHelp("Определяет тональность выбранного WAV.", "При уверенности ниже 65% сверьте результат с битом.")
        }
        .fixedSize()
    }

    @ViewBuilder private var status: some View {
        if analysisTask != nil {
            HStack(spacing: 5) {
                ProgressView().controlSize(.mini)
                Text("Анализируем WAV…").foregroundStyle(.secondary)
                Button("Отменить", action: clearAnalysis).controlSize(.small)
            }
        } else if let failure {
            switch failure {
            case .noKey:
                Label("Тональность не определилась. Возьмите её из Beat Finder или HUD.", systemImage: "exclamationmark.triangle")
                    .foregroundStyle(.secondary)
            case .failed(let details):
                StudioIssueView("Не удалось определить тональность. Проверьте исходный WAV.", details: details)
            }
        } else if case .detected(let key, _, let confidence) = selection.forInput(input),
                  (0...1).contains(confidence) {
            let name = "\(PitchKey.pitchClassNames[key.tonic]) \(key.scale.pickerTitle.lowercased())"
            Text("Результат анализа · \(name) · \(Int(confidence * 100))%")
                .monospacedDigit()
                .foregroundStyle(.secondary)
            if confidence < 0.65 {
                Label("Низкая уверенность. Для сухого вокала сверьте Key с битом.",
                      systemImage: "exclamationmark.triangle")
                    .foregroundStyle(.orange)
            }
        }
    }

    private func select(_ key: PitchKey) {
        clearAnalysis()
        selection = .chosen(key)
    }

    private func clearAnalysis() {
        analysisTask?.cancel()
        analysisTask = nil
        failure = nil
    }

    private func startAnalysis() {
        guard let source = input, analysisTask == nil else { return }
        let previousSelection = selection
        failure = nil
        analysisTask = Task {
            let job = Task.detached(priority: .userInitiated) { try AudioFileAnalysis.readKey(source) }
            defer { if !Task.isCancelled { analysisTask = nil } }
            do {
                let estimate = try await withTaskCancellationHandler {
                    try await job.value
                } onCancel: { job.cancel() }
                try Task.checkCancellation()
                guard input == source, selection == previousSelection else { return }
                if let estimate {
                    let key = PitchKey(tonic: estimate.key.tonic.rawValue, scale: estimate.key.mode == .major ? .major : .minor)
                    selection = .detected(key, source: source, confidence: estimate.confidence)
                } else {
                    failure = .noKey
                }
            } catch {
                if !Task.isCancelled, input == source { failure = .failed(error.localizedDescription) }
            }
        }
    }
}

private extension PitchScale {
    var pickerTitle: String {
        switch self {
        case .chromatic: "Хроматический"
        case .major: "Мажор"
        case .minor: "Минор"
        case .harmonicMinor: "Гармонический минор"
        case .melodicMinor: "Мелодический минор"
        case .dorian: "Дорийский"
        case .phrygian: "Фригийский"
        case .lydian: "Лидийский"
        case .mixolydian: "Миксолидийский"
        case .locrian: "Локрийский"
        case .majorPentatonic: "Мажорная пентатоника"
        case .minorPentatonic: "Минорная пентатоника"
        case .blues: "Блюзовый"
        }
    }
}
