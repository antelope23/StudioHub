import SwiftUI

public struct QuickHelpTip: Equatable, Sendable {
    public let summary: String
    public let advice: String

    public init(_ summary: String, _ advice: String) {
        self.summary = summary
        self.advice = advice
    }
}

@MainActor @Observable
public final class QuickHelp {
    public private(set) var tip: QuickHelpTip?
    @ObservationIgnored private var hovered: [(id: UUID, tip: QuickHelpTip)] = []

    public init() {}

    public func enter(_ source: UUID, tip: QuickHelpTip) {
        hovered.removeAll { $0.id == source }
        hovered.append((source, tip))
        if self.tip != tip { self.tip = tip }
    }

    func update(_ source: UUID, tip: QuickHelpTip) {
        guard let index = hovered.firstIndex(where: { $0.id == source }) else { return }
        hovered[index].tip = tip
        if index == hovered.count - 1, self.tip != tip { self.tip = tip }
    }

    public func leave(_ source: UUID) {
        hovered.removeAll { $0.id == source }
        if tip != hovered.last?.tip { tip = hovered.last?.tip }
    }
}

extension View {
    public func quickHelp(_ tip: QuickHelpTip, detail: String? = nil) -> some View {
        modifier(QuickHelpModifier(tip: tip, detail: detail))
    }

    public func quickHelp(_ summary: String, _ advice: String, detail: String? = nil) -> some View {
        quickHelp(QuickHelpTip(summary, advice), detail: detail)
    }
}

private struct QuickHelpModifier: ViewModifier {
    let tip: QuickHelpTip
    let detail: String?
    @Environment(QuickHelp.self) private var quickHelp: QuickHelp?
    @State private var source = UUID()

    func body(content: Content) -> some View {
        content
            .help([tip.summary, tip.advice, detail].compactMap { $0 }.joined(separator: "\n"))
            .accessibilityHint("\(tip.summary) \(tip.advice)")
            .onHover { inside in
                // AppKit can update its tracking areas during SwiftUI layout.
                DispatchQueue.main.async { [quickHelp, source, tip] in
                    if inside {
                        quickHelp?.enter(source, tip: tip)
                    } else {
                        quickHelp?.leave(source)
                    }
                }
            }
            .onChange(of: tip) { _, tip in
                DispatchQueue.main.async { [quickHelp, source] in quickHelp?.update(source, tip: tip) }
            }
            .onDisappear {
                DispatchQueue.main.async { [quickHelp, source] in quickHelp?.leave(source) }
            }
    }
}
