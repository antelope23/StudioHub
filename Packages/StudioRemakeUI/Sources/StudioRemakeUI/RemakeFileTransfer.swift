import AppKit
import Foundation
import SwiftUI
import UniformTypeIdentifiers

@MainActor
func receiveRemakeAudioDrop(_ providers: [NSItemProvider], in model: RemakeViewModel) -> Bool {
    guard !model.isBuilding, let provider = providers.first else { return false }
    _ = provider.loadDataRepresentation(forTypeIdentifier: UTType.fileURL.identifier) { @Sendable [weak model] data, _ in
        let url = data.flatMap { URL(dataRepresentation: $0, relativeTo: nil) }
        Task { @MainActor in
            if let url { model?.selectSource(url) }
            else { model?.reportInputError("Не удалось прочитать путь к аудиофайлу.") }
        }
    }
    return true
}

@MainActor
struct RemakeFileDragSurface: NSViewRepresentable {
    let fileURL: URL
    let help: String
    let onPress: () -> Void
    let onHover: (Bool) -> Void

    func makeNSView(context: Context) -> RemakeFileDragView {
        RemakeFileDragView()
    }

    func updateNSView(_ view: RemakeFileDragView, context: Context) {
        view.fileURL = fileURL
        view.toolTip = help
        view.onPress = onPress
        view.onHover = onHover
    }
}

@MainActor
final class RemakeFileDragView: NSView, NSDraggingSource {
    var fileURL: URL?
    var onPress: (() -> Void)?
    var onHover: ((Bool) -> Void)?

    private var press: (origin: NSPoint, url: URL)?
    private var tracking: NSTrackingArea?

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let tracking { removeTrackingArea(tracking) }
        let area = NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect],
                                  owner: self, userInfo: nil)
        addTrackingArea(area)
        tracking = area
    }

    override func mouseEntered(with event: NSEvent) { onHover?(true) }
    override func mouseExited(with event: NSEvent) { onHover?(false) }

    override func mouseDown(with event: NSEvent) {
        guard let fileURL else { return }
        press = (convert(event.locationInWindow, from: nil), fileURL)
    }

    override func mouseUp(with event: NSEvent) {
        guard press != nil else { return }
        press = nil
        if bounds.contains(convert(event.locationInWindow, from: nil)) { onPress?() }
    }

    override func mouseDragged(with event: NSEvent) {
        guard let press else { return }
        let point = convert(event.locationInWindow, from: nil)
        guard hypot(point.x - press.origin.x, point.y - press.origin.y) >= 4 else { return }
        self.press = nil

        let item = Self.draggingItem(for: press.url)
        let type = UTType(filenameExtension: press.url.pathExtension) ?? .data
        item.setDraggingFrame(NSRect(x: point.x - 16, y: point.y - 16, width: 32, height: 32),
                              contents: NSWorkspace.shared.icon(for: type))
        beginDraggingSession(with: [item], event: event, source: self)
    }

    static func draggingItem(for url: URL) -> NSDraggingItem {
        // SwiftUI materializes an existing file in its drag cache. NSURL's native
        // pasteboard writer hands the destination the original public.file-url.
        NSDraggingItem(pasteboardWriter: url as NSURL)
    }

    func draggingSession(_ session: NSDraggingSession, sourceOperationMaskFor context: NSDraggingContext) -> NSDragOperation {
        .copy
    }
}

public extension View {
    /// Drag the existing SSD file to a DAW using AppKit's file-URL pasteboard representation.
    func dawFileDrag(_ url: URL, onClick: @escaping () -> Void) -> some View {
        overlay {
            RemakeFileDragSurface(fileURL: url, help: "Перетащите файл в Logic или FL Studio.",
                                  onPress: onClick, onHover: { _ in })
                .accessibilityHidden(true)
        }
    }
}
