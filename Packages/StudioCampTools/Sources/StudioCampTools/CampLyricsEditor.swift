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
                Text(session.project.title).font(.title2.weight(.semibold))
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
                        Text("Отсканируйте QR-код камерой iPhone").font(.headline)
                        Text("Подключите iPhone и Mac к одной сети Wi-Fi.")
                            .foregroundStyle(.secondary)
                        Link("Открыть телесуфлёр", destination: share.url)
                            .quickHelp("Открывает страницу телесуфлёра.",
                                       "По этой ссылке можно читать и редактировать текст сессии.")
                    }
                }
            } else if case .failed(let message) = session.sharing {
                Label("Не удалось запустить телесуфлёр", systemImage: "exclamationmark.circle")
                    .foregroundStyle(.red)
                    .help(message)
            } else if case .waiting = session.sharing {
                Text("Ожидаем подключения к локальной сети…").foregroundStyle(.secondary)
            }

            TextEditor(text: Binding(get: { session.text }, set: { session.setText($0) }))
                .font(.body)
                .accessibilityLabel("Текст песни")
                .frame(minHeight: 180)
                .border(.quaternary)
                .quickHelp("Правки на Mac и телефоне появляются в общем тексте сессии.",
                           "Выделяйте разделы заголовками в квадратных скобках, например [Куплет] или [Припев].")

            if let error = session.saveError {
                HStack {
                    Label("Не удалось сохранить текст", systemImage: "exclamationmark.circle")
                        .foregroundStyle(.red)
                        .help(error)
                    Spacer()
                    Button("Повторить") { try? session.save() }
                        .quickHelp("Повторяет сохранение текста.", "Проверьте доступность папки проекта на SSD.")
                }
            } else {
                Text(session.isSaving ? "Сохранение…" : "Сохранено")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }
        }
        .padding(20)
    }

    @ViewBuilder private var sharingButton: some View {
        switch session.sharing {
        case .starting, .waiting:
            HStack(spacing: 8) {
                ProgressView().controlSize(.small).accessibilityLabel("Запуск телесуфлёра")
                Button("Отменить") { session.stopSharing() }
                    .quickHelp("Отменяет запуск телесуфлёра.", "Проверьте подключение к Wi-Fi перед повторной попыткой.")
            }
        case .live:
            Button("Закрыть доступ") { session.stopSharing() }
                .quickHelp("Закрывает страницу телесуфлёра для устройств в сети.", "Остановите показ по окончании сессии.")
        case .stopped, .failed:
            Button("Включить телесуфлёр", systemImage: "qrcode") { try? session.startSharing() }
                .quickHelp("Показывает QR-код для доступа к тексту с iPhone.",
                           "Подключите Mac и телефон к одной сети Wi-Fi.")
                .buttonStyle(.borderedProminent)
        }
    }
}
