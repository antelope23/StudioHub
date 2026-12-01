import StudioQuickHelp
import SwiftUI

@MainActor public struct CampLyricsEditor: View {
    private let session: CampLyricsSession

    public init(session: CampLyricsSession) {
        self.session = session
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack(alignment: .top) {
                VStack(alignment: .leading, spacing: 4) {
                    Text(session.project.title).font(.title2.weight(.semibold))
                    if let beat = session.project.beatTitle {
                        Text(beat).foregroundStyle(.secondary)
                    }
                }
                Spacer()
                sharingButton
            }

            if let share = session.share {
                HStack(spacing: 16) {
                    Image(decorative: share.qrCode, scale: 1)
                        .interpolation(.none)
                        .resizable()
                        .scaledToFit()
                        .frame(width: 144, height: 144)
                        .accessibilityHidden(true)
                    VStack(alignment: .leading, spacing: 6) {
                        Text("Scan with the iPhone camera").font(.headline)
                        Text("Connect both devices to the same Wi-Fi network.")
                            .foregroundStyle(.secondary)
                        Link("Open teleprompter", destination: share.url)
                            .quickHelp("Открывает страницу телесуфлёра.",
                                       "На iPhone отсканируйте QR-код из той же Wi-Fi сети.")
                    }
                }
            } else if case .failed(let message) = session.sharing {
                Label(message, systemImage: "exclamationmark.circle")
                    .foregroundStyle(.red)
            } else if case .waiting = session.sharing {
                Text("Waiting for the local network…").foregroundStyle(.secondary)
            }

            TextEditor(text: Binding(get: { session.text }, set: { session.setText($0) }))
                .font(.body)
                .accessibilityLabel("Lyrics")
                .frame(minHeight: 180)
                .border(.quaternary)
                .quickHelp("Редактирует текст сессии и обновляет его на телефоне.",
                           "Делите текст на короткие строки, чтобы удобно выбрать место для панча.")

            punchInPicker

            if let error = session.saveError {
                HStack {
                    Label(error, systemImage: "exclamationmark.circle").foregroundStyle(.red)
                    Spacer()
                    Button("Retry Save") { try? session.save() }
                        .quickHelp("Повторяет сохранение текста.", "Проверьте доступность папки проекта на SSD.")
                }
            }
        }
        .padding(20)
    }

    @ViewBuilder private var sharingButton: some View {
        switch session.sharing {
        case .starting, .waiting:
            HStack(spacing: 8) {
                ProgressView().controlSize(.small).accessibilityLabel("Starting teleprompter")
                Button("Cancel") { session.stopSharing() }
                    .quickHelp("Отменяет запуск телесуфлёра.", "Проверьте подключение к Wi-Fi перед повторной попыткой.")
            }
        case .live:
            Button("Stop Sharing") { session.stopSharing() }
                .quickHelp("Закрывает страницу телесуфлёра для устройств в сети.", "Остановите показ по окончании сессии.")
        case .stopped, .failed:
            Button("Share Teleprompter", systemImage: "qrcode") { try? session.startSharing() }
                .quickHelp("Показывает QR-код с текстом для iPhone.", "Подключите Mac и телефон к одной сети Wi-Fi.")
                .buttonStyle(.borderedProminent)
        }
    }

    private var punchInPicker: some View {
        let lines = session.lines
        return Picker("Punch-in line", selection: Binding(
            get: { session.punchInLine }, set: { session.setPunchInLine($0) }
        )) {
            Text("None").tag(nil as Int?)
            ForEach(lines.indices, id: \.self) { index in
                let line = lines[index].trimmingCharacters(in: .whitespaces)
                let label = line.isEmpty ? "Blank line" : String(line.prefix(64))
                Text("\(index + 1). \(label)").tag(Optional(index))
            }
        }
        .pickerStyle(.menu)
        .disabled(lines.isEmpty)
        .quickHelp("Выбирает строку, с которой артист начнёт дубль.",
                   "Выделите первую строку нужной фразы перед записью.")
    }
}
