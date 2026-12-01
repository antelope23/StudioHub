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
        .windowResizability(.contentMinSize)
        .windowToolbarStyle(.unified(showsTitle: false))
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

enum StudioTab: String, CaseIterable {
    case beats = "Beat Finder"
    case stems = "Stem & Remake"
    case vocalMix = "Vocal & Mix Lab"
    case camp = "Camp Tools"
    case settings = "Settings"
}

private struct StudioWindow: View {
    @Bindable var model: StudioHubModel
    @Binding var showsQuickHelp: Bool
    @State private var quickHelp = QuickHelp()
    @State private var visitedTabs: Set<StudioTab> = [.beats]

    var body: some View {
        VStack(spacing: 0) {
            ZStack {
                ForEach(StudioTab.allCases, id: \.self) { tab in
                    let isSelected = model.tab == tab
                    if isSelected || visitedTabs.contains(tab) {
                        workspace(for: tab)
                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                            .opacity(isSelected ? 1 : 0)
                            .allowsHitTesting(isSelected)
                            .accessibilityHidden(!isSelected)
                            .disabled(!isSelected)
                            .zIndex(isSelected ? 1 : 0)
                    }
                }
            }
            if showsQuickHelp { QuickHelpInspector(quickHelp: quickHelp) }
        }
        .onChange(of: model.tab, initial: true) { _, tab in
            // Settings unmounts so its unsaved token is cleared when leaving the tab.
            if tab != .settings { visitedTabs.insert(tab) }
        }
        .toolbar {
            let tabs = ToolbarItem(placement: .principal) {
                Picker("Раздел StudioHub", selection: $model.tab) {
                    ForEach(StudioTab.allCases, id: \.self) { tab in
                        Text(tab.rawValue).tag(tab)
                    }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .fixedSize()
            }
            let help = ToolbarItem(placement: .primaryAction) {
                Button {
                    showsQuickHelp.toggle()
                } label: {
                    Label("Quick Help", systemImage: "questionmark.circle")
                        .symbolRenderingMode(.monochrome)
                        .foregroundStyle(showsQuickHelp ? Color.accentColor : Color.primary)
                }
                .labelStyle(.iconOnly)
                .accessibilityValue(showsQuickHelp ? "Включена" : "Выключена")
                .help(showsQuickHelp ? "Скрыть Quick Help (⌘/)" : "Показать Quick Help (⌘/)")
            }
            if #available(macOS 26, *) {
                tabs.sharedBackgroundVisibility(.hidden)
                help.sharedBackgroundVisibility(.hidden)
            } else {
                tabs
                help
            }
        }
        .environment(quickHelp)
    }

    @ViewBuilder private func workspace(for tab: StudioTab) -> some View {
        switch tab {
        case .beats: BeatFinderView(model: model)
        case .stems: StemStudioView(model: model)
        case .vocalMix: VocalMixLabView(model: model)
        case .camp: CampToolsView(model: model)
        case .settings: StudioSettingsView(model: model)
        }
    }
}

protocol StudioWorkspaceTool: CaseIterable, Hashable {
    var title: String { get }
    var systemImage: String { get }
    var tip: QuickHelpTip { get }
}

struct StudioWorkspace<Tool: StudioWorkspaceTool, Actions: View, Content: View>: View {
    let sidebarLabel: String
    @Binding var selection: Tool
    @ViewBuilder let actions: Actions
    @ViewBuilder let content: Content

    var body: some View {
        HStack(spacing: 0) {
            List(selection: $selection) {
                ForEach(Array(Tool.allCases), id: \.self) { tool in
                    Label {
                        Text(tool.title)
                    } icon: {
                        Image(systemName: tool.systemImage)
                            .foregroundStyle(.secondary)
                    }
                    .font(.callout)
                    .lineLimit(2)
                    .padding(.vertical, 4)
                    .quickHelp(tool.tip)
                    .listRowSeparator(.hidden)
                    .tag(tool)
                }
            }
            .listStyle(.inset)
            .scrollContentBackground(.hidden)
            .background(Color(nsColor: .controlBackgroundColor))
            .frame(width: 216)
            .accessibilityLabel(sidebarLabel)

            Divider()

            VStack(spacing: 0) {
                HStack(spacing: 12) {
                    Text(selection.title)
                        .font(.title2.weight(.semibold))
                        .accessibilityAddTraits(.isHeader)
                    Spacer(minLength: 8)
                    actions
                }
                .frame(minHeight: 26)
                .padding(.horizontal, 22)
                .padding(.vertical, 12)

                Divider()
                content.frame(maxWidth: .infinity, maxHeight: .infinity)
            }
            .background(Color(nsColor: .windowBackgroundColor))
        }
    }
}

struct StudioWorkspaceForm<Content: View>: View {
    @ViewBuilder let content: Content

    var body: some View {
        List { content }
            .listStyle(.inset)
            .scrollContentBackground(.hidden)
            .contentMargins(.horizontal, 18, for: .scrollContent)
            .buttonStyle(.bordered)
            .toggleStyle(.switch)
    }
}

private struct QuickHelpInspector: View {
    let quickHelp: QuickHelp

    var body: some View {
        let tip = quickHelp.tip ?? QuickHelpTip(
            "Quick Help",
            "Наведите курсор на элемент, чтобы узнать, что он делает и как его настроить."
        )
        HStack(spacing: 12) {
            Image(systemName: "questionmark.circle")
                .font(.title3)
                .foregroundStyle(.secondary)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text(tip.summary)
                    .font(.callout.weight(.semibold))
                    .lineLimit(1)
                Text(tip.advice)
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
            }
            .accessibilityElement(children: .combine)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 22)
        .frame(height: 58)
        .background(.bar)
        .overlay(alignment: .top) { Divider() }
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
            Picker("Анализ тональности и BPM", selection: $capture.musicMode) {
                Text("Быстрый · 2 с").tag(LiveMusicMode.fast)
                Text("Студийный · 6 с").tag(LiveMusicMode.studio)
                Text("Стабильный · 12 с").tag(LiveMusicMode.locked)
            }
            Divider()
            readout("Кратковременные", value: capture.meter?.shortTermLUFS, unit: "LUFS")
            readout("Интегральные", value: capture.meter?.integratedLUFS, unit: "LUFS")
            readout("True Peak", value: capture.meter?.truePeakDBTP, unit: "dBTP")
            Label(model.ssdTitle, systemImage: model.ssdRoot == nil ? "externaldrive.badge.xmark" : "externaldrive")
                .foregroundStyle(.secondary)
            Divider()
            Button("ShadowPlay   ⌘⇧S", systemImage: "record.circle", action: capture.saveShadowPlay)
                .disabled(capture.isExporting)
            Button("Баунс в Telegram   ⌘⇧B", systemImage: "paperplane", action: model.camp.sendBounce)
                .disabled(model.camp.isSending)
            if let notice = capture.notice { NoticeLabel(notice: notice).lineLimit(1).help(notice.text) }
            if let notice = model.camp.bounceNotice { NoticeLabel(notice: notice).lineLimit(1).help(notice.text) }
            Divider()
            Button(model.isHUDVisible ? "Скрыть Metering HUD" : "Показать Metering HUD") { model.toggleHUD() }
            Button("Открыть StudioHub") {
                openWindow(id: "studiohub")
                NSApp.activate()
            }
            Button("Выйти из StudioHub") { NSApp.terminate(nil) }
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
