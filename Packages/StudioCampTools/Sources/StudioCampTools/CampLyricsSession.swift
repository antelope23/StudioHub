import CoreImage
import CoreImage.CIFilterBuiltins
import Foundation
import Observation
import SystemConfiguration

public struct CampLyricsShare: Sendable {
    public let url: URL
    public let qrCode: CGImage
}

public enum CampLyricsSharingState {
    case stopped
    case starting
    case waiting
    case live(CampLyricsShare)
    case failed(String)
}

/// Owns the lyrics for the active project and publishes edits to its teleprompters.
@MainActor @Observable public final class CampLyricsSession {
    public static let bonjourServiceType = "_studiohub._tcp"
    private static let saveQueue = DispatchQueue(label: "StudioHub.CampLyrics.Save", qos: .utility)

    public private(set) var project: CampLyricsProject
    public private(set) var sharing: CampLyricsSharingState = .stopped
    public private(set) var saveError: String?
    private var draft: CampLyricsDraft
    private var needsSave = false
    @ObservationIgnored private var projectID = UUID()
    @ObservationIgnored private var revision = UUID()
    @ObservationIgnored private var autosaveID: UUID?
    @ObservationIgnored private var autosave: Task<Void, Never>?
    @ObservationIgnored private let server = CampLyricsServer()

    public init(project: CampLyricsProject) throws {
        self.project = project
        draft = try CampLyricsDraft.load(for: project)
        server.publish(snapshot)
        server.onShare = { [weak self] event in self?.didUpdateShare(event) }
        server.onEdit = { [weak self] edit in self?.receive(edit) }
    }

    public var text: String { draft.text }
    public var lines: [String] { draft.lines }

    /// The zero-based cue retained in existing project drafts.
    public var punchInLine: Int? { draft.punchInLine }

    public var isSaving: Bool { needsSave && saveError == nil }

    public var share: CampLyricsShare? {
        if case .live(let share) = sharing { return share }
        return nil
    }

    public func openProject(_ project: CampLyricsProject) throws {
        guard project != self.project else { return }
        try save()
        let nextDraft = try CampLyricsDraft.load(for: project)
        self.project = project
        draft = nextDraft
        publishNewProject()
    }

    /// Keep the draft in memory while its project volume is disconnected.
    public func suspendProjectStorage() {
        autosave?.cancel()
        autosave = nil
        autosaveID = nil
        stopSharing()
    }

    /// Rebind the same project after remounting, retaining any unsaved text.
    public func resumeProjectStorage(at folder: URL) throws {
        let restored = CampLyricsProject(folder: folder, title: project.title,
                                         beatID: project.beatID, beatTitle: project.beatTitle)
        guard try restored.folder.resourceValues(forKeys: [.isDirectoryKey]).isDirectory == true else {
            throw CampLyricsError.projectFolderUnavailable
        }
        if !needsSave { draft = try CampLyricsDraft.load(for: restored) }
        project = restored
        try save()
        publishNewProject()
    }

    public func setText(_ text: String) {
        let edited = CampLyricsDraft(text: text, punchInLine: punchInLine)
        guard edited != draft else { return }
        apply(edited)
    }

    public func setPunchInLine(_ index: Int?) {
        let edited = CampLyricsDraft(text: text, punchInLine: index)
        guard edited != draft else { return }
        apply(edited)
    }

    public func save() throws {
        guard needsSave else { return }
        autosave?.cancel()
        autosave = nil
        autosaveID = nil
        let draft = draft
        let project = project
        let result = Result { try Self.saveQueue.sync { try draft.save(for: project) } }
        didSave(result)
        try result.get()
    }

    private func didSave(_ result: Result<Void, any Error>) {
        switch result {
        case .success:
            needsSave = false
            saveError = nil
        case .failure(let error):
            saveError = error.localizedDescription
        }
        server.publish(snapshot)
    }

    public func startSharing() throws {
        guard !server.isRunning else { return }
        guard let name = SCDynamicStoreCopyLocalHostName(nil) as String?, !name.isEmpty else {
            let error = CampLyricsError.localHostnameUnavailable
            sharing = .failed(error.localizedDescription)
            throw error
        }
        try startSharing(using: CampLyricsNetworkConfiguration(host: "\(name).local"))
    }

    public func stopSharing() {
        server.stop()
        sharing = .stopped
    }

    func startSharing(using configuration: CampLyricsNetworkConfiguration) throws {
        guard !server.isRunning else { return }
        sharing = .starting
        do {
            try server.start(using: configuration)
        } catch {
            sharing = .failed(error.localizedDescription)
            throw error
        }
    }

    private var snapshot: CampLyricsSnapshot {
        CampLyricsSnapshot(projectID: projectID, revision: revision, projectTitle: project.title,
                           text: text, saveState: saveError != nil ? .failed : isSaving ? .saving : .saved)
    }

    private func publishNewProject() {
        projectID = UUID()
        revision = UUID()
        server.publish(snapshot)
    }

    private func receive(_ edit: CampLyricsEdit) -> CampLyricsUpdate {
        guard edit.revision == revision else { return CampLyricsUpdate(snapshot: snapshot, accepted: false) }
        setText(edit.text)
        if saveError != nil { scheduleSave() }
        return CampLyricsUpdate(snapshot: snapshot, accepted: true)
    }

    private func apply(_ draft: CampLyricsDraft) {
        self.draft = draft
        revision = UUID()
        scheduleSave()
    }

    private func scheduleSave() {
        needsSave = true
        saveError = nil
        server.publish(snapshot)
        autosave?.cancel()
        let id = UUID()
        let draft = draft
        let project = project
        autosaveID = id
        autosave = Task { @MainActor [weak self] in
            do {
                try await Task.sleep(for: .milliseconds(250))
                try Task.checkCancellation()
            } catch {
                return
            }
            let result: Result<Void, any Error> = await withCheckedContinuation { completion in
                Self.saveQueue.async {
                    completion.resume(returning: Result { try draft.save(for: project) })
                }
            }
            guard let self, self.autosaveID == id else { return }
            self.autosave = nil
            self.autosaveID = nil
            self.didSave(result)
        }
    }

    private func didUpdateShare(_ event: CampLyricsServer.ShareEvent) {
        switch event {
        case .waiting:
            if share == nil { sharing = .waiting }
        case .ready(let url):
            do {
                sharing = .live(CampLyricsShare(url: url, qrCode: try CampLyricsQRCode.image(for: url)))
            } catch {
                server.stop()
                sharing = .failed(error.localizedDescription)
            }
        case .failed(let error):
            sharing = .failed(error.localizedDescription)
        }
    }
}

enum CampLyricsError: LocalizedError {
    case projectFolderUnavailable
    case localHostnameUnavailable
    case teleprompterPageUnavailable
    case invalidShareURL
    case qrCodeUnavailable

    var errorDescription: String? {
        switch self {
        case .projectFolderUnavailable: "Папка проекта недоступна."
        case .localHostnameUnavailable: "У Mac не задано имя в локальной сети."
        case .teleprompterPageUnavailable: "Не удалось загрузить страницу телесуфлёра."
        case .invalidShareURL: "Не удалось создать ссылку на телесуфлёр."
        case .qrCodeUnavailable: "Не удалось создать QR-код телесуфлёра."
        }
    }
}

struct CampLyricsSnapshot: Codable, Equatable, Sendable {
    enum SaveState: String, Codable, Sendable { case saving, saved, failed }

    let projectID: UUID
    let revision: UUID
    let projectTitle: String
    let text: String
    let saveState: SaveState
}

struct CampLyricsEdit: Codable, Sendable {
    let revision: UUID
    let text: String
}

struct CampLyricsUpdate: Codable, Sendable {
    let snapshot: CampLyricsSnapshot
    var accepted: Bool? = nil
}

private enum CampLyricsQRCode {
    static func image(for url: URL) throws -> CGImage {
        let filter = CIFilter.qrCodeGenerator()
        filter.message = Data(url.absoluteString.utf8)
        filter.correctionLevel = "M"
        guard let modules = filter.outputImage else { throw CampLyricsError.qrCodeUnavailable }

        let scale = CGAffineTransform(scaleX: 8, y: 8)
        let bounds = modules.extent.insetBy(dx: -4, dy: -4)
        let background = CIImage(color: .white).cropped(to: bounds)
        let image = modules.composited(over: background).transformed(by: scale)
        guard let qr = CIContext().createCGImage(image, from: image.extent) else {
            throw CampLyricsError.qrCodeUnavailable
        }
        return qr
    }
}
