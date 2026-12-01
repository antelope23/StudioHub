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
    @ObservationIgnored private var source: UUID?

    public init() {}

    public func enter(_ source: UUID, tip: QuickHelpTip) {
        self.source = source
        self.tip = tip
    }

    func update(_ source: UUID, tip: QuickHelpTip) {
        if self.source == source { self.tip = tip }
    }

    public func leave(_ source: UUID) {
        guard self.source == source else { return }
        self.source = nil
        tip = nil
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
            .onHover { inside in
                if inside {
                    quickHelp?.enter(source, tip: tip)
                } else {
                    quickHelp?.leave(source)
                }
            }
            .onChange(of: tip) { _, tip in quickHelp?.update(source, tip: tip) }
            .onDisappear { quickHelp?.leave(source) }
    }
}
