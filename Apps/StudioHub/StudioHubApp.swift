import AppKit
import SwiftUI

@main
struct StudioHubApp: App {
    @NSApplicationDelegateAdaptor(StudioHubDelegate.self) private var delegate

    var body: some Scene {
        Window("StudioHub", id: "studiohub") {
            StudioWindow(model: delegate.model)
                .frame(minWidth: 850, minHeight: 580)
        }
        .defaultSize(width: 1110, height: 730)

        MenuBarExtra {
            StudioMenu(model: delegate.model)
        } label: {
            StudioMenuLabel(capture: delegate.model.capture)
        }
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
    case beats, stems, camp, settings
}

private struct StudioWindow: View {
    @Bindable var model: StudioHubModel

    var body: some View {
        TabView(selection: $model.tab) {
            Tab("Beat Finder", systemImage: "waveform", value: .beats) {
                BeatFinderView(model: model)
            }
            Tab("Stem Studio", systemImage: "slider.horizontal.3", value: .stems) {
                StemStudioView(model: model)
            }
            Tab("Camp Tools", systemImage: "music.mic", value: .camp) {
                CampToolsView(model: model)
            }
            Tab("Settings", systemImage: "gearshape", value: .settings) {
                StudioSettingsView(model: model)
            }
        }
    }
}

private struct StudioMenuLabel: View {
    let capture: LiveCapture

    var body: some View {
        if let key = capture.key, let bpm = capture.bpm {
            Label("\(key) · \(bpm.formatted(.number.precision(.fractionLength(0))))", systemImage: "waveform")
                .labelStyle(.titleAndIcon)
        } else {
            Image(systemName: "waveform").accessibilityLabel("StudioHub")
        }
    }
}

private struct StudioMenu: View {
    let model: StudioHubModel
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        Text(model.capture.musicLabel)
        Text("Short-term \(StudioReadout.level(model.capture.meter?.shortTermLUFS, unit: "LUFS"))")
        Text("Integrated \(StudioReadout.level(model.capture.meter?.integratedLUFS, unit: "LUFS"))")
        Text("True Peak \(StudioReadout.level(model.capture.meter?.truePeakDBTP, unit: "dBTP"))")
        Label(model.ssdTitle, systemImage: model.ssdRoot == nil ? "externaldrive.badge.xmark" : "externaldrive")
        Divider()
        Button("ShadowPlay    ⌘⇧S", systemImage: "record.circle") { model.capture.saveShadowPlay() }
            .disabled(model.capture.isExporting)
        Button("Bounce to Telegram    ⌘⇧B", systemImage: "paperplane") { model.camp.sendBounce() }
            .disabled(model.camp.isSending)
        if let notice = model.capture.notice { Text(notice.text) }
        if let notice = model.camp.bounceNotice { Text(notice.text) }
        Divider()
        Button(model.isHUDVisible ? "Hide Metering HUD" : "Show Metering HUD") { model.toggleHUD() }
        Button("Open StudioHub") {
            openWindow(id: "studiohub")
            NSApp.activate()
        }
        Button("Quit StudioHub") { NSApp.terminate(nil) }
            .keyboardShortcut("q")
    }
}
