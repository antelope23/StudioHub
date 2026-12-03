import AppKit
import SwiftUI

/// Keeps the recovery message visible while making the original diagnostic available for support.
public struct StudioIssueView: View {
    let message: String
    let details: String
    @State private var expanded = false

    public init(_ message: String, details: String) {
        self.message = message
        self.details = details
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            Label(message, systemImage: "exclamationmark.triangle")
                .foregroundStyle(.orange)
                .fixedSize(horizontal: false, vertical: true)
            Button {
                expanded.toggle()
            } label: {
                Label(expanded ? "Скрыть лог" : "Показать лог", systemImage: expanded ? "chevron.down" : "chevron.right")
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
            .accessibilityValue(expanded ? "Раскрыт" : "Свёрнут")
            if expanded {
                VStack(alignment: .leading, spacing: 6) {
                    ScrollView {
                        Text(verbatim: details)
                            .font(.system(.caption, design: .monospaced))
                            .textSelection(.enabled)
                            .lineLimit(nil)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .frame(maxHeight: 116)
                    Button("Скопировать лог", systemImage: "doc.on.doc") {
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(details, forType: .string)
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                }
                .padding(.top, 4)
            }
        }
        .font(.callout)
        .onChange(of: details) { expanded = false }
    }
}
