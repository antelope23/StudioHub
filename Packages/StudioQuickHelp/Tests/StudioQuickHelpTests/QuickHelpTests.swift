import Foundation
@testable import StudioQuickHelp
import Testing

@MainActor @Test func aLateExitDoesNotClearTheNewHoverTarget() {
    let inspector = QuickHelp()
    let previous = UUID()
    let current = UUID()
    let tip = QuickHelpTip("Current", "Advice")
    inspector.enter(previous, tip: .init("Previous", "Advice"))
    inspector.enter(current, tip: tip)
    inspector.leave(previous)

    #expect(inspector.tip == tip)
    inspector.leave(current)
    #expect(inspector.tip == nil)
}

@MainActor @Test func changingAValueRefreshesTheHoveredControlOnly() {
    let inspector = QuickHelp()
    let current = UUID()
    let changed = QuickHelpTip("Selected", "Advice")
    inspector.enter(current, tip: .init("Initial", "Advice"))
    inspector.update(current, tip: changed)
    inspector.update(UUID(), tip: .init("Another control", "Advice"))

    #expect(inspector.tip == changed)
}
