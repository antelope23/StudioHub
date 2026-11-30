import SwiftUI
import StudioLibrary
import StudioMLBridge

struct SSDBookmark: Codable {
    let volumeUUID: UUID
    let relativePath: String
    let originalURL: URL

    init(root: URL) throws {
        let configuration = try SSDConfiguration(mountedRoot: root)
        volumeUUID = configuration.volumeUUID
        relativePath = configuration.relativeRootPath
        originalURL = root
    }

    var identity: String { "\(volumeUUID.uuidString)/\(relativePath)" }

    var configuration: SSDConfiguration {
        get throws { try SSDConfiguration(volumeUUID: volumeUUID, relativeRootPath: relativePath) }
    }
}

enum StudioFolder: Codable {
    case absolute(URL)
    case onSSD(relativePath: String, identity: String, original: URL)

    init(_ folder: URL, root: URL?, ssdIdentity: String?) {
        if let root, let ssdIdentity, let relative = Self.relativePath(of: folder, in: root) {
            self = .onSSD(relativePath: relative, identity: ssdIdentity, original: folder)
        } else {
            self = .absolute(folder)
        }
    }

    var original: URL {
        switch self {
        case .absolute(let url), .onSSD(_, _, let url): url
        }
    }

    func resolve(on root: URL?, identity: String?) -> URL? {
        switch self {
        case .absolute(let url): url
        case .onSSD(let path, let disk, _) where identity == disk:
            path.isEmpty ? root : root?.appending(path: path, directoryHint: .isDirectory)
        case .onSSD: nil
        }
    }

    static func relativePath(of folder: URL, in root: URL) -> String? {
        guard folder.pathComponents.starts(with: root.pathComponents) else { return nil }
        return folder.pathComponents.dropFirst(root.pathComponents.count).joined(separator: "/")
    }
}

struct StudioPreferences: Codable {
    private static let storageKey = "StudioHub.Preferences"
    var ssd: SSDBookmark?
    var beatsRelativePath = "Beats"
    var bounces: StudioFolder?
    var downloads: StudioFolder?
    var lyrics: StudioFolder?
    var channelID = ""
    var campChatID = ""
    var beatAnalysisMode: BeatAnalysisMode?
    var keepIntermediateStems: Bool?
    var commercialSafeOnly: Bool?

    static func load() -> Self {
        if let data = UserDefaults.standard.data(forKey: storageKey),
           let saved = try? JSONDecoder().decode(Self.self, from: data) { return saved }
        var preferences = Self()
        if let root = ProcessInfo.processInfo.environment["STUDIOHUB_SSD_ROOT"], root.hasPrefix("/") {
            preferences.ssd = try? SSDBookmark(root: URL(fileURLWithPath: root).resolvingSymlinksInPath())
        }
        return preferences
    }

    func save() {
        if let data = try? JSONEncoder().encode(self) {
            UserDefaults.standard.set(data, forKey: Self.storageKey)
        }
    }
}

enum StudioWorkerEnvironment {
    static var values: [String: String] {
        var environment = ProcessInfo.processInfo.environment
        // LaunchServices does not include the Homebrew ffprobe/ffmpeg directories.
        environment["PATH"] = [environment["PATH"], "/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin"]
            .compactMap { $0 }.joined(separator: ":")
        return environment
    }
}

struct StudioSettingsView: View {
    let model: StudioHubModel
    @State private var channel = ""
    @State private var campChat = ""
    @State private var token = ""

    var body: some View {
        Form {
            Section("Storage") {
                folder("External SSD root", url: model.ssdRoot ?? model.preferences.ssd?.originalURL,
                       action: model.chooseSSD)
                    .disabled(model.stem.isBusy || model.vocalMixLab.isBusy)
                Label(model.ssdTitle, systemImage: model.ssdRoot == nil ? "externaldrive.badge.xmark" : "externaldrive")
                    .foregroundStyle(model.ssdRoot == nil ? Color.secondary : Color.green)
                folder("Beats", url: model.beatsFolder ?? model.preferences.ssd?.originalURL
                    .appending(path: model.preferences.beatsRelativePath), action: model.chooseBeats)
                    .disabled(model.ssdRoot == nil || model.stem.isBusy)
                folder("Bounces", url: model.resolve(model.preferences.bounces) ?? model.preferences.bounces?.original,
                       action: model.chooseBounces)
                folder("Telegram Downloads", url: model.resolve(model.preferences.downloads) ?? model.preferences.downloads?.original,
                       action: model.chooseDownloads)
                    .disabled(model.stem.isBusy)
                Picker("Beat analysis", selection: Binding(
                    get: { model.preferences.beatAnalysisMode ?? .balanced }, set: model.setBeatAnalysisMode
                )) {
                    Text("Balanced").tag(BeatAnalysisMode.balanced)
                    Text("Ultra").tag(BeatAnalysisMode.ultra)
                }
                .disabled(model.stem.isBusy)
            }

            Section("Stem Studio") {
                Toggle("Keep intermediate stems", isOn: Binding(
                    get: { model.preferences.keepIntermediateStems ?? false }, set: model.setKeepIntermediateStems
                ))
                .disabled(model.stem.isBusy)
            }

            Section("AI Models") {
                Picker("License Mode", selection: Binding(
                    get: { model.commercialSafeOnly }, set: model.setCommercialSafeOnly
                )) {
                    Text("Personal / Camp (Max Quality)").tag(false)
                    Text("Commercial Safe Only").tag(true)
                }
            }

            VocalStripSettingsSection(model: model)

            AUv3SettingsSection(plugin: model.auv3)

            Section("Telegram") {
                TextField("Beats channel chat ID", text: $channel, prompt: Text("-100…"))
                TextField("Camp chat ID", text: $campChat, prompt: Text("Chat ID or @username"))
                SecureField("Bot token", text: $token, prompt: Text("Token from BotFather"))
                HStack {
                    Text("Leave the token field empty to keep the Keychain entry.")
                        .font(.caption).foregroundStyle(.secondary)
                    Spacer()
                    Button("Save Telegram Settings", action: save)
                        .buttonStyle(.borderedProminent)
                }
            }
            Section("Diagnostics") {
                HStack {
                    Button("Export Diagnostics Log", systemImage: "square.and.arrow.up", action: model.exportDiagnostics)
                        .disabled(model.exportingDiagnostics)
                    if model.exportingDiagnostics { ProgressView().controlSize(.small) }
                }
            }
            if let notice = model.settingsNotice { NoticeLabel(notice: notice) }
            Section {
                Button("Open User Guide (HTML)", systemImage: "book", action: model.openUserGuide)
                    .help("Открыть руководство StudioHub на русском.")
            }
        }
        .formStyle(.grouped)
        .safeAreaInset(edge: .top, spacing: 0) {
            if model.stem.isBusy {
                Label("Locked while Stem Studio render is running", systemImage: "lock")
                    .font(.callout).foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 18)
                    .padding(.vertical, 8)
                    .background(.bar)
            }
        }
        .onAppear {
            channel = model.preferences.channelID
            campChat = model.preferences.campChatID
        }
        .onDisappear { token = "" }
    }

    private func folder(_ title: String, url: URL?, action: @escaping () -> Void) -> some View {
        HStack {
            Text(title).fixedSize(horizontal: true, vertical: false)
            Spacer()
            if let url {
                Text(url.path(percentEncoded: false))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .help(url.path(percentEncoded: false))
            }
            Button("Choose…", action: action)
                .accessibilityLabel("Choose \(title)")
        }
    }

    private func save() {
        if model.saveTelegram(channel: channel, campChat: campChat, token: token) { token = "" }
    }
}

struct NoticeLabel: View {
    let notice: StudioNotice

    var body: some View {
        Label(notice.text, systemImage: notice.isError ? "exclamationmark.circle" : "info.circle")
            .font(.callout)
            .foregroundStyle(notice.isError ? Color.orange : Color.secondary)
            .textSelection(.enabled)
    }
}
