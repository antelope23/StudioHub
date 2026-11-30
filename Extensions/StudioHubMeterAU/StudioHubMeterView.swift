import AppKit
import SwiftUI

@MainActor
@objc(StudioHubMeterInterface)
final class StudioHubMeterInterface: NSObject {
    @objc(viewWithUnit:)
    static func view(with unit: StudioHubMeterAudioUnit) -> NSView {
        NSHostingView(rootView: StudioHubMeterView(unit: unit))
    }
}

struct StudioHubMeterView: View {
    let unit: StudioHubMeterAudioUnit
    @State private var status: String?

    var body: some View {
        TimelineView(.periodic(from: .now, by: 0.1)) { _ in
            VStack(alignment: .leading, spacing: 14) {
                HStack(alignment: .firstTextBaseline, spacing: 20) {
                    let levels = unit.levels()
                    reading("Short-Term LUFS", levels.short_term_lufs)
                    reading("True Peak (dBTP)", levels.true_peak_dbtp,
                            clipping: levels.true_peak_dbtp > 0)
                    Spacer()
                    Button("Reset", action: unit.resetMeters)
                        .help("Reset the true-peak hold")
                }
                Divider()
                Picker("Audition", selection: toggle(.ab)) {
                    Text("A  Mix").tag(false)
                    Text("B  Reference").tag(true)
                }
                .pickerStyle(.segmented)

                Picker("Emulation", selection: Binding(
                    get: { Int(unit.value(.irProfile)) },
                    set: { unit.set(.irProfile, Float($0)) }
                )) {
                    ForEach(StudioHubMeterAudioUnit.Profile.allCases, id: \.rawValue) { profile in
                        Text(profile.title).tag(profile.rawValue)
                    }
                }

                HStack(spacing: 14) {
                    Toggle("Loudness Match", isOn: toggle(.loudnessMatch))
                    Toggle("Mono", isOn: toggle(.mono))
                    Toggle("Side-Solo", isOn: toggle(.sideSolo))
                    Toggle("Bypass", isOn: toggle(.bypass))
                }
                .toggleStyle(.checkbox)

                HStack {
                    if let status {
                        Text(status).font(.caption).foregroundStyle(.secondary)
                    }
                    Spacer()
                    Button("Save Defaults") {
                        do {
                            try unit.saveDefaults()
                            status = "Defaults saved"
                        } catch {
                            status = "Shared defaults unavailable"
                        }
                    }
                }
            }
            .padding(20)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        }
    }

    private func toggle(_ parameter: StudioHubMeterAudioUnit.Parameter) -> Binding<Bool> {
        Binding(get: { unit.value(parameter) != 0 }, set: { unit.set(parameter, $0 ? 1 : 0) })
    }

    private func reading(_ label: String, _ value: Float, clipping: Bool = false) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            Text(label).font(.caption).foregroundStyle(.secondary)
            Text(value.isFinite ? value.formatted(.number.precision(.fractionLength(1))) : "—")
                .font(.title2.monospacedDigit())
                .foregroundStyle(clipping ? Color.red : Color.primary)
                .accessibilityLabel(value.isFinite ? "\(label), \(value)" : "\(label), no reading")
        }
    }
}
