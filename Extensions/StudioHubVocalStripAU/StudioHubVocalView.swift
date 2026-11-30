import AppKit
import SwiftUI

@MainActor
@objc(StudioHubVocalInterface)
final class StudioHubVocalInterface: NSObject {
    @objc static func view(with unit: StudioHubVocalAudioUnit) -> NSView {
        NSHostingView(rootView: VocalStripView(unit: unit))
    }
}

private struct VocalStripView: View {
    typealias Control = StudioHubVocalAudioUnit.Control
    let unit: StudioHubVocalAudioUnit

    private let surface = Color(red: 0.074, green: 0.09, blue: 0.10)
    private let inset = Color(red: 0.104, green: 0.123, blue: 0.134)
    private let accent = Color(red: 0.48, green: 0.85, blue: 0.76)
    private let quiet = Color(red: 0.69, green: 0.74, blue: 0.76)
    private let caution = Color(red: 1.0, green: 0.68, blue: 0.43)

    var body: some View {
        TimelineView(.animation(minimumInterval: 1.0 / 24)) { _ in
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    title
                    profiles
                    HStack(alignment: .top, spacing: 18) {
                        section("Optical compressor") {
                            slider(.peakReduction)
                            slider(.optoGain, label: "Gain")
                            slider(.optoMix, label: "Mix")
                        }
                        section("Vocal cleanup") {
                            slider(.dynEQ)
                            slider(.deEsser)
                            slider(.transient)
                        }
                    }
                    HStack(alignment: .top, spacing: 18) {
                        slider(.inputGain)
                        slider(.outputGain)
                    }
                    phaseMeter
                }
                .padding(20)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .background(surface)
        .foregroundStyle(Color(red: 0.92, green: 0.95, blue: 0.95))
        .environment(\.colorScheme, .dark)
        .tint(accent)
    }

    private var title: some View {
        HStack {
            Text("Vocal Strip")
                .font(.system(size: 25, weight: .semibold))
                .accessibilityAddTraits(.isHeader)
            Spacer()
            Toggle("Bypass", isOn: Binding(
                get: { unit.value(.bypass) > 0 },
                set: { unit.set(.bypass, $0 ? 1 : 0) }
            ))
            .toggleStyle(.switch)
            .controlSize(.small)
        }
    }

    private var profiles: some View {
        VStack(alignment: .leading, spacing: 7) {
            HStack(alignment: .top, spacing: 18) {
                picker(.nam, labels: ["Off"] + unit.assets.captures.map(\.title))
                picker(.preset, labels: ["Manual"] + unit.assets.presets.map(\.title))
            }
            if let message = unit.presetMessage() ?? unit.captureMessage() {
                Text(message)
                    .font(.caption)
                    .foregroundStyle(quiet)
                    .lineLimit(2)
            } else if !unit.assets.sharedFolderAvailable {
                Text("Shared StudioHub folder unavailable.")
                    .font(.caption)
                    .foregroundStyle(quiet)
            } else if unit.assets.captures.isEmpty && unit.assets.presets.isEmpty {
                Text("Add JSON presets to vocal_presets or presets in the StudioHub App Group, then reinsert Vocal Strip.")
                    .font(.caption)
                    .foregroundStyle(quiet)
            }
        }
    }

    private func section<Content: View>(_ label: String, @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 9) {
            Text(label)
                .font(.subheadline.weight(.semibold))
                .accessibilityAddTraits(.isHeader)
            content()
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(inset, in: RoundedRectangle(cornerRadius: 10))
    }

    private func picker(_ control: Control, labels: [String]) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(control.title).font(.caption).foregroundStyle(quiet)
            Picker(control.title, selection: Binding(
                get: { min(Int(unit.value(control)), labels.count - 1) },
                set: { unit.set(control, Float($0)) }
            )) {
                ForEach(labels.indices, id: \.self) { index in
                    Text(labels[index]).tag(index)
                }
            }
            .labelsHidden()
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func slider(_ control: Control, label: String? = nil) -> some View {
        let name = label ?? control.title
        let value = unit.value(control)
        let measurement = control.unit == .decibels
            ? "\(value.formatted(.number.precision(.fractionLength(1)))) dB"
            : "\(value.formatted(.number.precision(.fractionLength(0))))%"
        return VStack(alignment: .leading, spacing: 2) {
            HStack {
                Text(name).font(.caption).foregroundStyle(quiet)
                Spacer()
                Text(measurement).font(.caption.monospacedDigit())
            }
            .accessibilityHidden(true)
            Slider(value: Binding(get: { unit.value(control) }, set: { unit.set(control, $0) }),
                   in: control.range) {
                Text(name)
            }
            .labelsHidden()
            .accessibilityLabel(name)
            .accessibilityValue(measurement)
            .controlSize(.small)
        }
    }

    private var phaseMeter: some View {
        let phase = unit.correlation()
        let reading = unit.isStereo
            ? phase.formatted(.number.precision(.fractionLength(2)).sign(strategy: .always()))
            : "Mono"
        return VStack(alignment: .leading, spacing: 5) {
            HStack {
                Text("Phase correlation").font(.caption).foregroundStyle(quiet)
                Spacer()
                Text(reading)
                    .font(.caption.monospacedDigit())
            }
            GeometryReader { geometry in
                let half = geometry.size.width / 2
                ZStack(alignment: .leading) {
                    Capsule().fill(inset)
                    Capsule().fill(phase < 0 ? caution : accent)
                        .frame(width: half * CGFloat(abs(phase)))
                        .offset(x: phase < 0 ? half * CGFloat(1 + phase) : half)
                    Rectangle().fill(quiet)
                        .frame(width: 1)
                        .offset(x: half)
                }
            }
            .frame(height: 5)
            HStack {
                Text("−1")
                Spacer()
                Text("0")
                Spacer()
                Text("+1")
            }
            .font(.caption2.monospacedDigit())
            .foregroundStyle(quiet)
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Phase correlation")
        .accessibilityValue(reading)
    }
}
