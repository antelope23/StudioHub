import CoreGraphics
import Foundation
import ImageIO
import ScreenCaptureKit
import UniformTypeIdentifiers

public struct SessionPassportWindow: Identifiable, Hashable, Sendable {
    public let id: CGWindowID
    public let processID: pid_t
    public let applicationName: String
    public let title: String

    public init(id: CGWindowID, processID: pid_t, applicationName: String, title: String) {
        self.id = id
        self.processID = processID
        self.applicationName = applicationName
        self.title = title
    }
}

public protocol SessionPassportWindowCapturing: Sendable {
    /// Call in response to an explicit user action.
    @MainActor func requestPermission() -> Bool
    func availableWindows() async throws -> [SessionPassportWindow]
    func capturePNG(of window: SessionPassportWindow) async throws -> Data
}

public enum SessionPassportCaptureError: LocalizedError, Equatable {
    case permissionDenied
    case windowUnavailable
    case screenshotEncodingFailed

    public var errorDescription: String? {
        switch self {
        case .permissionDenied:
            "Разрешите StudioHub запись экрана в разделе «Системные настройки → Конфиденциальность и безопасность → Запись экрана и системного аудио». Затем обновите список окон."
        case .windowUnavailable:
            "Выбранное окно недоступно. Откройте его и обновите список или выберите другое окно."
        case .screenshotEncodingFailed:
            "Не удалось сохранить снимок окна в PNG."
        }
    }
}

public struct ScreenCaptureKitWindowCaptureService: SessionPassportWindowCapturing {
    public init() {}

    @MainActor public func requestPermission() -> Bool {
        CGPreflightScreenCaptureAccess() || CGRequestScreenCaptureAccess()
    }

    public func availableWindows() async throws -> [SessionPassportWindow] {
        try await shareableWindows().compactMap { window -> SessionPassportWindow? in
            guard let application = window.owningApplication,
                  window.frame.width > 0, window.frame.height > 0 else { return nil }
            let title = window.title?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            guard window.isOnScreen || !title.isEmpty else { return nil }
            return SessionPassportWindow(
                id: window.windowID, processID: application.processID,
                applicationName: application.applicationName.isEmpty ? application.bundleIdentifier : application.applicationName,
                title: title.isEmpty ? "Окно без названия (\(window.windowID))" : title
            )
        }.sorted {
            let lhs = "\($0.applicationName) \($0.title)"
            let rhs = "\($1.applicationName) \($1.title)"
            let order = lhs.localizedStandardCompare(rhs)
            return order == .orderedSame ? $0.id < $1.id : order == .orderedAscending
        }
    }

    public func capturePNG(of window: SessionPassportWindow) async throws -> Data {
        let windows = try await shareableWindows()
        guard let target = windows.first(where: {
            $0.windowID == window.id && $0.owningApplication?.processID == window.processID
        }) else {
            throw SessionPassportCaptureError.windowUnavailable
        }

        let filter = SCContentFilter(desktopIndependentWindow: target)
        let size = filter.contentRect.isEmpty ? target.frame.size : filter.contentRect.size
        guard size.width.isFinite, size.width > 0, size.height.isFinite, size.height > 0 else {
            throw SessionPassportCaptureError.windowUnavailable
        }
        let pixelScale = CGFloat(filter.pointPixelScale)
        let displayScale = pixelScale.isFinite && pixelScale > 0 ? pixelScale : 1
        let scale = min(displayScale, 5120 / max(size.width, size.height))
        let configuration = SCStreamConfiguration()
        configuration.width = max(1, Int((size.width * scale).rounded(.up)))
        configuration.height = max(1, Int((size.height * scale).rounded(.up)))
        configuration.ignoreShadowsSingleWindow = true
        configuration.includeChildWindows = false
        configuration.capturesAudio = false

        let image: CGImage
        do {
            image = try await SCScreenshotManager.captureImage(contentFilter: filter, configuration: configuration)
        } catch let error as SCStreamError where error.code == .noWindowList || error.code == .noCaptureSource {
            throw SessionPassportCaptureError.windowUnavailable
        } catch {
            throw Self.captureError(error)
        }
        let data = NSMutableData()
        guard let output = CGImageDestinationCreateWithData(data, UTType.png.identifier as CFString, 1, nil) else {
            throw SessionPassportCaptureError.screenshotEncodingFailed
        }
        CGImageDestinationAddImage(output, image, nil)
        guard CGImageDestinationFinalize(output) else {
            throw SessionPassportCaptureError.screenshotEncodingFailed
        }
        return data as Data
    }

    private func shareableWindows() async throws -> [SCWindow] {
        guard CGPreflightScreenCaptureAccess() else {
            throw SessionPassportCaptureError.permissionDenied
        }
        do {
            // Include titled windows on other Spaces, including floating plug-in panels.
            return try await SCShareableContent.excludingDesktopWindows(true, onScreenWindowsOnly: false).windows
        } catch {
            throw Self.captureError(error)
        }
    }

    private static func captureError(_ error: any Error) -> any Error {
        if let error = error as? SCStreamError,
           error.code == .userDeclined || error.code == .missingEntitlements {
            return SessionPassportCaptureError.permissionDenied
        }
        return CGPreflightScreenCaptureAccess() ? error : SessionPassportCaptureError.permissionDenied
    }
}
