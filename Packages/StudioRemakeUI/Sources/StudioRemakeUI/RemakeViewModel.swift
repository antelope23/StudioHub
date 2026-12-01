import Combine
import Foundation
import UniformTypeIdentifiers

public enum RemakeHookBars: Int, CaseIterable, Sendable {
    case eight = 8
    case sixteen = 16
}

public struct RemakeRequestConfig: Equatable, Sendable {
    public let sourceURL: URL
    public let scope: RemakeScope
    public let dawTarget: DAWTargetMode
    /// A nil value lets the builder choose the hook length.
    public let hookBars: RemakeHookBars?

    public init(sourceURL: URL, scope: RemakeScope, dawTarget: DAWTargetMode, hookBars: RemakeHookBars? = nil) {
        self.sourceURL = sourceURL
        self.scope = scope
        self.dawTarget = dawTarget
        self.hookBars = scope == .hookLoop ? hookBars : nil
    }
}

public struct RemakeBuildProgress: Equatable, Sendable {
    public let fractionCompleted: Double?
    public let estimatedTimeRemaining: TimeInterval?

    public init(fractionCompleted: Double? = nil, estimatedTimeRemaining: TimeInterval? = nil) {
        self.fractionCompleted = fractionCompleted.flatMap { $0.isFinite ? min(max($0, 0), 1) : nil }
        self.estimatedTimeRemaining = estimatedTimeRemaining.flatMap { $0.isFinite && $0 >= 0 ? $0 : nil }
    }
}

/// Return the decoded manifest when the kit is ready. Observe task cancellation
/// and stop the render before returning so a subsequent build can start safely.
public typealias RemakeBuildHandler = @Sendable (
    RemakeRequestConfig,
    _ reportProgress: @escaping @Sendable (RemakeBuildProgress) async -> Void
) async throws -> RemakeManifest

@MainActor
public final class RemakeViewModel: ObservableObject {
    @Published public private(set) var sourceURL: URL?
    @Published public var scope: RemakeScope
    @Published public var dawTarget: DAWTargetMode
    @Published public var hookBars: RemakeHookBars?
    @Published public private(set) var manifest: RemakeManifest?
    @Published public private(set) var progress: RemakeBuildProgress?
    @Published public private(set) var isBuilding = false
    @Published public private(set) var isCancelling = false
    @Published public private(set) var errorMessage: String?

    private let build: RemakeBuildHandler
    private var buildTask: Task<Void, Never>?
    private var buildID: UUID?

    public init(
        sourceURL: URL? = nil,
        scope: RemakeScope? = nil,
        dawTarget: DAWTargetMode = .logicPro,
        hookBars: RemakeHookBars? = nil,
        manifest: RemakeManifest? = nil,
        build: @escaping RemakeBuildHandler
    ) {
        self.sourceURL = sourceURL ?? manifest?.sourceURL
        self.scope = scope ?? manifest?.scope ?? .hookLoop
        self.dawTarget = dawTarget
        self.hookBars = hookBars
        self.manifest = manifest
        self.build = build
    }

    deinit { buildTask?.cancel() }

    public var canBuild: Bool { sourceURL != nil && !isBuilding }

    public func selectSource(_ url: URL) {
        guard !isBuilding else { return }
        guard url.isFileURL,
              let values = try? url.resolvingSymlinksInPath().resourceValues(forKeys: [.isRegularFileKey, .contentTypeKey]),
              values.isRegularFile == true,
              (values.contentType ?? UTType(filenameExtension: url.pathExtension))?.conforms(to: .audio) == true else {
            errorMessage = "Выберите доступный локальный аудиофайл."
            return
        }
        sourceURL = url
        errorMessage = nil
    }

    public func startBuild() {
        guard canBuild, let sourceURL else { return }
        let request = RemakeRequestConfig(sourceURL: sourceURL, scope: scope, dawTarget: dawTarget, hookBars: hookBars)
        let id = UUID()
        let startedAt = ContinuousClock.now
        buildID = id
        isBuilding = true
        progress = RemakeBuildProgress()
        errorMessage = nil

        buildTask = Task { [weak self, build] in
            do {
                try Task.checkCancellation()
                let manifest = try await build(request) { [weak self] progress in
                    await self?.receive(progress, for: id, startedAt: startedAt)
                }
                try Task.checkCancellation()
                self?.finish(id, manifest: manifest)
            } catch is CancellationError {
                self?.finish(id)
            } catch {
                self?.finish(id, message: error.localizedDescription)
            }
        }
    }

    public func cancelBuild() {
        guard isBuilding, !isCancelling else { return }
        isCancelling = true
        buildTask?.cancel()
    }

    func reportInputError(_ message: String) {
        if !isBuilding { errorMessage = message }
    }

    private func receive(_ update: RemakeBuildProgress, for id: UUID, startedAt: ContinuousClock.Instant) {
        guard buildID == id, !isCancelling else { return }
        if update.estimatedTimeRemaining == nil, let fraction = update.fractionCompleted, fraction > 0 {
            let elapsed = startedAt.duration(to: .now).components
            let seconds = Double(elapsed.seconds) + Double(elapsed.attoseconds) / 1e18
            progress = RemakeBuildProgress(fractionCompleted: fraction, estimatedTimeRemaining: seconds * (1 - fraction) / fraction)
        } else {
            progress = update
        }
    }

    private func finish(_ id: UUID, manifest: RemakeManifest? = nil, message: String? = nil) {
        guard buildID == id else { return }
        if !isCancelling {
            if let manifest { self.manifest = manifest }
            errorMessage = message
        }
        buildTask = nil
        buildID = nil
        progress = nil
        isCancelling = false
        isBuilding = false
    }
}
