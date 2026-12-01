import SwiftUI

public struct QuickHelpChoice<Value: Hashable>: Identifiable {
    public let value: Value
    let title: String
    let tip: QuickHelpTip
    public var id: Value { value }

    public init(_ title: String, _ value: Value, tip: QuickHelpTip) {
        self.title = title
        self.value = value
        self.tip = tip
    }
}

/// A popover keeps the choices in SwiftUI so each one can update Quick Help before selection.
public struct QuickHelpPicker<Value: Hashable>: View {
    let title: String
    @Binding var selection: Value
    let choices: [QuickHelpChoice<Value>]
    @State private var isPresented = false
    @FocusState private var focusedChoice: Value?

    public init(_ title: String, selection: Binding<Value>, choices: [QuickHelpChoice<Value>]) {
        self.title = title
        _selection = selection
        self.choices = choices
    }

    public var body: some View {
        let current = choices.first { $0.value == selection }
        LabeledContent(title) {
            Button {
                isPresented.toggle()
            } label: {
                HStack(spacing: 7) {
                    Text(current?.title ?? "—")
                    Image(systemName: "chevron.up.chevron.down")
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(.secondary)
                }
            }
            .accessibilityLabel(title)
            .accessibilityValue(current?.title ?? "")
            .popover(isPresented: $isPresented, arrowEdge: .bottom) {
                options
            }
        }
        .quickHelp(current?.tip ?? QuickHelpTip("Выбирает режим работы.", "Откройте список и наведите на вариант."))
    }

    private var options: some View {
        VStack(spacing: 2) {
            ForEach(choices) { choice in
                Button {
                    selection = choice.value
                    isPresented = false
                } label: {
                    HStack(spacing: 9) {
                        Image(systemName: "checkmark")
                            .font(.caption.weight(.semibold))
                            .opacity(selection == choice.value ? 1 : 0)
                            .accessibilityHidden(true)
                        Text(choice.title)
                        Spacer(minLength: 0)
                    }
                    .padding(.horizontal, 8)
                    .padding(.vertical, 5)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .background(selection == choice.value ? Color.accentColor.opacity(0.13) : Color.clear,
                            in: RoundedRectangle(cornerRadius: 5))
                .focused($focusedChoice, equals: choice.value)
                .accessibilityAddTraits(selection == choice.value ? .isSelected : [])
                .quickHelp(choice.tip)
            }
        }
        .padding(6)
        .frame(minWidth: 240)
        .fixedSize(horizontal: true, vertical: false)
        .onAppear { focusedChoice = selection }
        .onMoveCommand { direction in
            guard direction == .up || direction == .down,
                  let index = choices.firstIndex(where: { $0.value == (focusedChoice ?? selection) }) else { return }
            let nextIndex = index + (direction == .down ? 1 : -1)
            if choices.indices.contains(nextIndex) { focusedChoice = choices[nextIndex].value }
        }
    }
}

public struct QuickHelpSegments<Value: Hashable>: View {
    let title: String
    @Binding var selection: Value
    let choices: [QuickHelpChoice<Value>]

    public init(_ title: String, selection: Binding<Value>, choices: [QuickHelpChoice<Value>]) {
        self.title = title
        _selection = selection
        self.choices = choices
    }

    public var body: some View {
        HStack(spacing: 2) {
            ForEach(choices) { choice in
                let selected = selection == choice.value
                Button {
                    selection = choice.value
                } label: {
                    Text(choice.title)
                        .font(.callout.weight(selected ? .semibold : .regular))
                        .padding(.horizontal, 9)
                        .padding(.vertical, 4)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .background(selected ? Color.accentColor.opacity(0.18) : Color.clear,
                            in: RoundedRectangle(cornerRadius: 4))
                .accessibilityAddTraits(selected ? .isSelected : [])
                .quickHelp(choice.tip)
            }
        }
        .padding(2)
        .background(.quaternary, in: RoundedRectangle(cornerRadius: 6))
        .fixedSize(horizontal: true, vertical: false)
        .accessibilityElement(children: .contain)
        .accessibilityLabel(title)
    }
}
