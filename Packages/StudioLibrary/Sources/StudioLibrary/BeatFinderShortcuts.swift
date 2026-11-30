import AppKit
import Carbon
import SwiftUI

/// Keyboard events for the Beat Finder window while no text field is editing.
public struct BeatFinderShortcuts: NSViewRepresentable {
    public enum Action {
        case playPause, previousBeat, nextBeat, backward, forward, drop
    }

    private let isActive: Bool
    private let perform: (Action) -> Bool

    public init(isActive: Bool, perform: @escaping (Action) -> Bool) {
        self.isActive = isActive
        self.perform = perform
    }

    public func makeCoordinator() -> Coordinator { Coordinator() }

    public func makeNSView(context: Context) -> NSView {
        let view = NSView()
        let coordinator = context.coordinator
        coordinator.monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak coordinator, weak view] event in
            // AppKit delivers local monitor events on the main thread.
            guard let coordinator, let window = view?.window else { return event }
            return coordinator.handle(event, in: window)
        }
        return view
    }

    public func updateNSView(_ nsView: NSView, context: Context) {
        context.coordinator.perform = isActive ? perform : nil
    }

    public static func dismantleNSView(_ nsView: NSView, coordinator: Coordinator) {
        if let monitor = coordinator.monitor { NSEvent.removeMonitor(monitor) }
        coordinator.monitor = nil
        coordinator.perform = nil
    }

    @MainActor public final class Coordinator {
        fileprivate var monitor: Any?
        fileprivate var perform: ((Action) -> Bool)?

        fileprivate func handle(_ event: NSEvent, in window: NSWindow) -> NSEvent? {
            guard let perform, event.window === window, window.isKeyWindow,
                  event.modifierFlags.intersection([.command, .control, .option, .shift]).isEmpty,
                  (window.firstResponder as? NSTextView)?.isEditable != true,
                  (window.firstResponder as? NSTextField)?.isEditable != true else { return event }

            let action: Action
            switch Int(event.keyCode) {
            case kVK_Space: action = .playPause
            case kVK_UpArrow: action = .previousBeat
            case kVK_DownArrow: action = .nextBeat
            case kVK_LeftArrow: action = .backward
            case kVK_RightArrow: action = .forward
            default:
                // The physical D key also works with the Russian layout.
                guard let key = event.charactersIgnoringModifiers?.lowercased(), key == "d" || key == "в" else {
                    return event
                }
                action = .drop
            }

            if event.isARepeat && (action == .playPause || action == .drop) { return nil }
            return perform(action) ? nil : event
        }
    }
}
