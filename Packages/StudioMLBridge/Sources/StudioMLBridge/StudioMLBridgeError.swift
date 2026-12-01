import Foundation

public enum StudioMLBridgeError: Error, Equatable, Sendable {
    case busy
    case ssdOffline
    case invalidSSDLocation(String)
    case tempContainsSessionPassport
    case diskArbitrationUnavailable
    case mountInProgress
    case mountFailed(status: Int32, message: String?)
    case workerUnavailable(String)
    case invalidInputURL
    case pipeFailed(operation: String, code: Int32)
    case processGroupUnavailable
    case invalidProtocol(String)
    case workerError(String)
    case v3WorkerError(code: String, message: String)
    case workerExited(status: Int32, stderr: String)
    case missingResult(stderr: String)
}

extension StudioMLBridgeError: LocalizedError {
    public var errorDescription: String? {
        switch self {
        case .busy: "The worker already has an active job."
        case .ssdOffline: "SSD Offline"
        case .invalidSSDLocation(let path): "Invalid external SSD location: \(path)"
        case .tempContainsSessionPassport: "Move the Session Passport out of tmp/ before clearing the cache."
        case .diskArbitrationUnavailable: "Disk Arbitration is unavailable."
        case .mountInProgress: "An SSD mount request is already in progress."
        case .mountFailed(let status, let message): message ?? "Mount failed with status \(status)."
        case .workerUnavailable(let path): "Worker Python unavailable at \(path). Run Scripts/setup_ssd_env.sh first."
        case .invalidInputURL: "The worker input must be a file URL."
        case .pipeFailed(let operation, let code): "Worker \(operation) failed (errno \(code))."
        case .processGroupUnavailable: "The worker could not start in a private process group."
        case .invalidProtocol(let message): "Invalid worker NDJSON: \(message)"
        case .workerError(let message): message
        case .v3WorkerError(_, let message): message
        case .workerExited(let status, let stderr): "Worker exited with status \(status). \(stderr)"
        case .missingResult(let stderr): "Worker exited without a result. \(stderr)"
        }
    }
}
