import AppKit
import StudioQuickHelp
import SwiftUI

@MainActor
public final class RemakeFloatingPaletteController: NSObject, NSWindowDelegate {
    private var panel: NSPanel?
    private var host: PaletteHostingView?

    private weak var auditionPlayer: RemakeChipAuditionPlayer?

    public var isVisible: Bool { panel?.isVisible == true }

    public func show(
        viewModel: RemakeViewModel,
        auditionPlayer: RemakeChipAuditionPlayer,
        onHoverHelp: RemakeHoverHelp? = nil
    ) {
        guard viewModel.manifest != nil else { return }
        self.auditionPlayer = auditionPlayer
        let root = RemakeFloatingPaletteView(viewModel: viewModel, player: auditionPlayer, onHoverHelp: onHoverHelp)
        if let panel, let host {
            host.rootView = root
            panel.orderFrontRegardless()
            return
        }

        let host = PaletteHostingView(rootView: root)
        let panel = makePanel(host: host)
        self.host = host
        self.panel = panel
        panel.orderFrontRegardless()
    }

    public func close() {
        panel?.close()
    }

    public func windowWillClose(_ notification: Notification) {
        guard let closing = notification.object as? NSWindow, closing === panel else { return }
        auditionPlayer?.stop()
        auditionPlayer = nil
        host = nil
        panel = nil
    }

    private func makePanel(host: PaletteHostingView) -> NSPanel {
        let screen = NSScreen.screens.first { $0.frame.contains(NSEvent.mouseLocation) } ?? NSScreen.main
        let area = screen?.visibleFrame ?? NSRect(x: 0, y: 0, width: 900, height: 650)
        let width = min(area.width - 36, 490)
        let height = min(area.height - 60, 474)
        let panel = NSPanel(
            contentRect: NSRect(x: area.maxX - width - 18, y: area.maxY - height - 46, width: width, height: height),
            styleMask: [.titled, .closable, .resizable, .utilityWindow, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        panel.delegate = self
        panel.title = "Плавающая палитра"
        panel.isFloatingPanel = true
        panel.level = .floating
        panel.becomesKeyOnlyIfNeeded = true
        panel.hidesOnDeactivate = false
        panel.isReleasedWhenClosed = false
        panel.collectionBehavior = [.canJoinAllSpaces, .canJoinAllApplications, .fullScreenAuxiliary, .ignoresCycle]
        panel.contentMinSize = NSSize(width: 310, height: 230)
        panel.appearance = NSAppearance(named: .darkAqua)
        panel.isOpaque = false
        panel.backgroundColor = .clear

        let hud = NSVisualEffectView()
        hud.material = .hudWindow
        hud.blendingMode = .behindWindow
        hud.state = .active
        host.translatesAutoresizingMaskIntoConstraints = false
        hud.addSubview(host)
        NSLayoutConstraint.activate([
            host.leadingAnchor.constraint(equalTo: hud.leadingAnchor),
            host.trailingAnchor.constraint(equalTo: hud.trailingAnchor),
            host.topAnchor.constraint(equalTo: hud.topAnchor),
            host.bottomAnchor.constraint(equalTo: hud.bottomAnchor),
        ])
        panel.contentView = hud
        return panel
    }
}

private final class PaletteHostingView: NSHostingView<RemakeFloatingPaletteView> {
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
}

private struct RemakeFloatingPaletteView: View {
    @ObservedObject var viewModel: RemakeViewModel
    @ObservedObject var player: RemakeChipAuditionPlayer
    let onHoverHelp: RemakeHoverHelp?

    var body: some View {
        if let manifest = viewModel.manifest {
            VStack(alignment: .leading, spacing: 7) {
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Text(verbatim: manifest.tempoAndKeyText)
                        .font(.system(size: 17, weight: .semibold))
                        .monospacedDigit()
                    Spacer(minLength: 4)
                    Text(verbatim: manifest.trackTitle)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                RemakeChordStrip(manifest: manifest, compact: true, onHoverHelp: onHoverHelp)
                Divider()
                if let message = player.errorMessage, let details = player.errorDetails {
                    StudioIssueView(message, details: details)
                } else if let message = player.errorMessage {
                    Label(message, systemImage: "exclamationmark.circle")
                        .font(.caption)
                        .foregroundStyle(RemakeStyle.error)
                }
                ScrollView {
                    RemakeChipGrid(groups: manifest.chipGroups(for: viewModel.dawTarget), target: viewModel.dawTarget,
                                   player: player, compact: true, onHoverHelp: onHoverHelp)
                        .padding(.bottom, 2)
                }
            }
            .padding(12)
            .background(RemakeStyle.canvas.opacity(0.66))
            .environment(\.colorScheme, .dark)
        }
    }
}
