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
        case failed
    }

    public init(selection: Binding<KeyScaleSelection>, input: Binding<URL?>, referenceKey: PitchKey?,
                noKeyLabel: String = "None") {
        _selection = selection
        _input = input
        self.referenceKey = referenceKey
        self.noKeyLabel = noKeyLabel
    }

    private var key: PitchKey { selection.key }

    public var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 8) {
                HStack(spacing: 4) {
                    Text("Root").font(.callout).accessibilityHidden(true)
                    Picker("Root", selection: Binding(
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
                    Text("Scale").font(.callout).accessibilityHidden(true)
                    Picker("Scale", selection: Binding(
                        get: { key.scale },
                        set: { select(PitchKey(tonic: key.tonic, scale: $0)) }
                    )) {
                        Text(noKeyLabel).tag(PitchScale.chromatic)
                        if key.scale != .chromatic, key.workerName == nil {
                            Text(key.scale.rawValue).tag(key.scale)
                        }
                        ForEach(PitchKey.pickerScales, id: \.self) { scale in
                            Text(scale.rawValue).tag(scale)
                        }
                    }
                    .labelsHidden()
                }
                .quickHelp("Задаёт гамму для текущей задачи.", "Сверьте мажор или минор перед привязкой нот или построением хора.")
                Button("From Beat/HUD") {
                    if let referenceKey { select(referenceKey) }
                }
                .disabled(referenceKey == nil)
                .quickHelp("Берёт тональность из Beat Finder или Metering HUD.",
                           "Выберите проверенный бит, особенно если сухой голос трудно проанализировать.")

                Button("Auto", action: startAnalysis)
                    .disabled(input == nil || analysisTask != nil)
                    .quickHelp("Определяет тональность выбранного WAV.", "При уверенности ниже 65% сверьте результат с битом.")
            }
            .pickerStyle(.menu)
            .buttonStyle(.bordered)
            .controlSize(.small)
            .fixedSize(horizontal: true, vertical: false)

            status.font(.caption)
        }
        .onChange(of: input) { clearAnalysis() }
        .onDisappear(perform: clearAnalysis)
    }

    @ViewBuilder private var status: some View {
        if analysisTask != nil {
            HStack(spacing: 5) {
                ProgressView().controlSize(.mini)
                Text("Analyzing WAV…").foregroundStyle(.secondary)
            }
        } else if let failure {
            switch failure {
            case .noKey:
                Label("No key detected. Try From Beat/HUD.", systemImage: "exclamationmark.triangle")
                    .foregroundStyle(.secondary)
            case .failed:
                Label("Couldn’t analyze this WAV.", systemImage: "exclamationmark.triangle")
                    .foregroundStyle(.secondary)
            }
        } else if case .detected(let key, _, let confidence) = selection.forInput(input),
                  let name = key.workerName, (0...1).contains(confidence) {
            Text("Auto: \(name) · \(Int(confidence * 100))%")
                .monospacedDigit()
                .foregroundStyle(.secondary)
            if confidence < 0.65 {
                Label("Low confidence. For dry vocals, check against the beat.",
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
                if !Task.isCancelled, input == source { failure = .failed }
            }
        }
    }
}
