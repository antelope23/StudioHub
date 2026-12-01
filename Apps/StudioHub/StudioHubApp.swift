import AppKit
import StudioAudioCapture
import StudioQuickHelp
import SwiftUI

@main
struct StudioHubApp: App {
    @NSApplicationDelegateAdaptor(StudioHubDelegate.self) private var delegate
    @AppStorage("StudioHub.QuickHelpEnabled") private var showsQuickHelp = true

    var body: some Scene {
        Window("StudioHub", id: "studiohub") {
            StudioWindow(model: delegate.model, showsQuickHelp: $showsQuickHelp)
                .frame(minWidth: 850, minHeight: 580)
        }
        .defaultSize(width: 1110, height: 730)
        .commands {
            CommandGroup(replacing: .help) {
                Toggle("Quick Help", isOn: $showsQuickHelp)
                    .keyboardShortcut("/", modifiers: .command)
                Divider()
                Button("Руководство StudioHub", action: delegate.model.openUserGuide)
                    .keyboardShortcut("?", modifiers: .command)
            }
        }

        MenuBarExtra {
            StudioMenu(model: delegate.model)
        } label: {
            StudioMenuLabel(capture: delegate.model.capture)
        }
        .menuBarExtraStyle(.window)
    }
}

@MainActor
final class StudioHubDelegate: NSObject, NSApplicationDelegate {
    let model = StudioHubModel()

    func applicationDidFinishLaunching(_ notification: Notification) {
        model.start()
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        Task {
            await model.prepareToQuit()
            sender.reply(toApplicationShouldTerminate: true)
        }
        return .terminateLater
    }
}

enum StudioTab: Hashable {
    case beats, stems, vocalMix, camp, settings
}

private struct StudioWindow: View {
    @Bindable var model: StudioHubModel
    @Binding var showsQuickHelp: Bool
    @State private var quickHelp = QuickHelp()

    var body: some View {
        VStack(spacing: 0) {
            TabView(selection: $model.tab) {
                Tab("Beat Finder", systemImage: "waveform", value: .beats) {
                    BeatFinderView(model: model)
                }
                Tab("Stem Studio", systemImage: "slider.horizontal.3", value: .stems) {
                    StemStudioView(model: model)
                }
                Tab("Vocal & Mix Lab", systemImage: "waveform.and.mic", value: .vocalMix) {
                    VocalMixLabView(model: model)
                }
                Tab("Camp Tools", systemImage: "music.mic", value: .camp) {
                    CampToolsView(model: model)
                }
                Tab("Settings", systemImage: "gearshape", value: .settings) {
                    StudioSettingsView(model: model)
                }
            }
            if showsQuickHelp { QuickHelpInspector(quickHelp: quickHelp) }
        }
        .toolbar {
            ToolbarItem(placement: .primaryAction) {
                Toggle(isOn: $showsQuickHelp) {
                    Label("Quick Help", systemImage: "questionmark")
                        .labelStyle(.iconOnly)
                }
                .toggleStyle(.button)
                .help("Включить или свернуть Quick Help (⌘/).")
            }
        }
        .environment(quickHelp)
    }
}

private struct QuickHelpInspector: View {
    let quickHelp: QuickHelp

    var body: some View {
        let tip = quickHelp.tip ?? QuickHelpTip(
            "Quick Help",
            "Наведите курсор на элемент, чтобы узнать, что он делает и как его настроить."
        )
        HStack(spacing: 10) {
            Image(systemName: "questionmark.circle")
                .font(.system(size: 16, weight: .medium))
                .foregroundStyle(Color.white.opacity(0.7))
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 3) {
                Text(tip.summary)
                    .font(.callout.bold())
                    .foregroundStyle(.white)
                Text(tip.advice)
                    .font(.callout)
                    .foregroundStyle(Color.white.opacity(0.76))
            }
            .lineLimit(1)
            .minimumScaleFactor(0.8)
            .accessibilityElement(children: .combine)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 18)
        .frame(height: 52)
        .background(Color(red: 0.11, green: 0.13, blue: 0.15))
        .overlay(alignment: .top) { Divider().environment(\.colorScheme, .dark) }
    }
}

private struct StudioMenuLabel: View {
    let capture: LiveCapture

    var body: some View {
        if let key = capture.key, let bpm = capture.bpm {
            Label("\(key) · \(bpm.formatted(.number.precision(.fractionLength(0))))", systemImage: "waveform")
                .labelStyle(.titleAndIcon)
                .monospacedDigit()
        } else {
            Image(systemName: "waveform").accessibilityLabel("StudioHub")
        }
    }
}

private struct StudioMenu: View {
    let model: StudioHubModel
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        @Bindable var capture = model.capture
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text(capture.musicLabel).font(.headline).lineLimit(1)
                Spacer()
                MusicLockButton(capture: capture)
            }
            Picker("Key & BPM response", selection: $capture.musicMode) {
                Text("Fast (2s)").tag(LiveMusicMode.fast)
                Text("Studio (6s)").tag(LiveMusicMode.studio)
                Text("Locked (12s)").tag(LiveMusicMode.locked)
            }
            Divider()
            readout("Short-term", value: capture.meter?.shortTermLUFS, unit: "LUFS")
            readout("Integrated", value: capture.meter?.integratedLUFS, unit: "LUFS")
            readout("True Peak", value: capture.meter?.truePeakDBTP, unit: "dBTP")
            Label(model.ssdTitle, systemImage: model.ssdRoot == nil ? "externaldrive.badge.xmark" : "externaldrive")
                .foregroundStyle(.secondary)
            Divider()
            Button("ShadowPlay   ⌘⇧S", systemImage: "record.circle", action: capture.saveShadowPlay)
                .disabled(capture.isExporting)
            Button("Bounce to Telegram   ⌘⇧B", systemImage: "paperplane", action: model.camp.sendBounce)
                .disabled(model.camp.isSending)
            if let notice = capture.notice { NoticeLabel(notice: notice).lineLimit(1).help(notice.text) }
            if let notice = model.camp.bounceNotice { NoticeLabel(notice: notice).lineLimit(1).help(notice.text) }
            Divider()
            Button(model.isHUDVisible ? "Hide Metering HUD" : "Show Metering HUD") { model.toggleHUD() }
            Button("Open StudioHub") {
                openWindow(id: "studiohub")
                NSApp.activate()
            }
            Button("Quit StudioHub") { NSApp.terminate(nil) }
                .keyboardShortcut("q")
        }
        .monospacedDigit()
        .padding(14)
        .frame(width: 310)
        .fixedSize(horizontal: true, vertical: true)
    }

    private func readout(_ title: String, value: Double?, unit: String) -> some View {
        HStack {
            Text(title).foregroundStyle(.secondary)
            Spacer()
            Text(StudioReadout.level(value, unit: unit)).lineLimit(1)
        }
    }
}
