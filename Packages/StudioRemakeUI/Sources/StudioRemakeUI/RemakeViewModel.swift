import Combine
import Foundation
import StudioMLBridge
import UniformTypeIdentifiers

public struct RemakeRequestConfig: Equatable, Sendable {
    public let sourceURL: URL
    public let scope: RemakeScope
    public let dawTarget: DAWTargetMode
    /// A nil value lets the builder choose the hook length.
    public let hookBars: RemakeHookBars?
    public let metadata: RemakeSourceMetadata?

    public init(sourceURL: URL, scope: RemakeScope, dawTarget: DAWTargetMode, hookBars: RemakeHookBars? = nil,
                metadata: RemakeSourceMetadata? = nil) {
        self.sourceURL = sourceURL
        self.scope = scope
        self.dawTarget = dawTarget
        self.hookBars = scope == .hookLoop ? hookBars : nil
        self.metadata = metadata
    }
}

public struct RemakeBuildProgress: Equatable, Sendable {
    public let fractionCompleted: Double?
    public let estimatedTimeRemaining: TimeInterval?
    public let status: String?

    public init(fractionCompleted: Double? = nil, estimatedTimeRemaining: TimeInterval? = nil, status: String? = nil) {
        self.fractionCompleted = fractionCompleted.flatMap { $0.isFinite ? min(max($0, 0), 1) : nil }
        self.estimatedTimeRemaining = estimatedTimeRemaining.flatMap { $0.isFinite && $0 >= 0 ? $0 : nil }
        self.status = status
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
    @Published public private(set) var sourceMetadata: RemakeSourceMetadata?
    @Published public var scope: RemakeScope
    @Published public var dawTarget: DAWTargetMode
    @Published public var hookBars: RemakeHookBars?
    @Published public private(set) var manifest: RemakeManifest?
    @Published public private(set) var progress: RemakeBuildProgress?
    @Published public private(set) var isBuilding = false
    @Published public private(set) var isCancelling = false
    @Published public private(set) var errorMessage: String?
    public private(set) var errorDetails: String?

    private let build: RemakeBuildHandler
    private var buildTask: Task<Void, Never>?
    private var buildID: UUID?
    private var acceptsBuildResult = true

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

    @discardableResult
    public func selectSource(_ url: URL, metadata: RemakeSourceMetadata? = nil) -> Bool {
        guard !isBuilding else { return false }
        guard url.isFileURL,
              let values = try? url.resolvingSymlinksInPath().resourceValues(forKeys: [.isRegularFileKey, .contentTypeKey]),
              values.isRegularFile == true,
              (values.contentType ?? UTType(filenameExtension: url.pathExtension))?.conforms(to: .audio) == true else {
            reportInputError("Выберите доступный локальный аудиофайл.")
            return false
        }
        if sourceURL != url { clearResult() }
        sourceURL = url
        sourceMetadata = metadata
        errorDetails = nil
        errorMessage = nil
        return true
    }

    public func startBuild() {
        guard canBuild, let sourceURL else { return }
        let request = RemakeRequestConfig(sourceURL: sourceURL, scope: scope, dawTarget: dawTarget, hookBars: hookBars,
                                          metadata: sourceMetadata)
        let id = UUID()
        let startedAt = ContinuousClock.now
        buildID = id
        acceptsBuildResult = true
        isBuilding = true
        manifest = nil
        errorDetails = nil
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
                let summary = (error as? StudioMLBridgeError)?.userMessage ?? "Не удалось собрать Remake Kit."
                self?.finish(id, message: summary, details: error.localizedDescription)
            }
        }
    }

    public func cancelBuild() {
        guard isBuilding, !isCancelling else { return }
        isCancelling = true
        buildTask?.cancel()
    }

    public func waitForBuild() async { await buildTask?.value }

    public func clearResult() {
        acceptsBuildResult = false
        manifest = nil
    }

    func reportInputError(_ message: String, details: String? = nil) {
        guard !isBuilding else { return }
        errorDetails = details
        errorMessage = message
    }

    private func receive(_ update: RemakeBuildProgress, for id: UUID, startedAt: ContinuousClock.Instant) {
        guard buildID == id, !isCancelling else { return }
        if update.estimatedTimeRemaining == nil, let fraction = update.fractionCompleted, fraction > 0 {
            let elapsed = startedAt.duration(to: .now).components
            let seconds = Double(elapsed.seconds) + Double(elapsed.attoseconds) / 1e18
            progress = RemakeBuildProgress(fractionCompleted: fraction, estimatedTimeRemaining: seconds * (1 - fraction) / fraction,
                                           status: update.status)
        } else {
            progress = update
        }
    }

    private func finish(_ id: UUID, manifest: RemakeManifest? = nil, message: String? = nil, details: String? = nil) {
        guard buildID == id else { return }
        if !isCancelling {
            if acceptsBuildResult, let manifest { self.manifest = manifest }
            errorDetails = details
            errorMessage = message
        }
        buildTask = nil
        buildID = nil
        progress = nil
        isCancelling = false
        isBuilding = false
    }
}
