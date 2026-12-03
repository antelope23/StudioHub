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
    public var userMessage: String {
        switch self {
        case .busy: "Дождитесь завершения текущей задачи и попробуйте ещё раз."
        case .ssdOffline, .v3WorkerError(code: "ssd_unavailable", message: _):
            "Подключите SSD StudioHub и проверьте выбранную папку в Settings."
        case .invalidSSDLocation: "Выберите папку StudioHub на внешнем SSD в Settings."
        case .tempContainsSessionPassport: "Перенесите паспорт сессии из временной папки перед очисткой."
        case .diskArbitrationUnavailable, .mountFailed: "Не удалось подключить SSD. Проверьте, виден ли диск в Finder."
        case .mountInProgress: "Диск подключается. Дождитесь его появления в Finder."
        case .workerUnavailable: "Среда обработки недоступна. Проверьте настройку Python на SSD."
        case .invalidInputURL: "Выберите исходный файл на диске и повторите задачу."
        case .v3WorkerError(code: "license_tier_blocked", message: _):
            "Эта модель недоступна в выбранном режиме лицензирования. Выберите другой профиль."
        case .v3WorkerError(code: "memory_budget_exceeded", message: _):
            "Для обработки не хватило памяти. Закройте ресурсоёмкие приложения и повторите задачу."
        case .v3WorkerError(code: "unsupported_backend", message: _):
            "Выбранный способ обработки недоступен. Проверьте модель и инструменты на SSD."
        case .v3WorkerError(code: "invalid_request", message: _):
            "Проверьте исходные файлы и параметры задачи. Подробности доступны в логе."
        case .v3WorkerError(code: "invalid_warp_map", message: _):
            "Не удалось применить карту сдвигов. Проверьте исходный дубль и правки времени."
        case .pipeFailed, .processGroupUnavailable: "Не удалось запустить обработку. Проверьте окружение на SSD."
        case .invalidProtocol, .missingResult: "Обработка не вернула готовый результат. Подробности доступны в логе."
        case .workerError, .v3WorkerError, .workerExited: "Не удалось завершить обработку. Подробности доступны в логе."
        }
    }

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
        case .v3WorkerError(let code, let message): "\(code): \(message)"
        case .workerExited(let status, let stderr): "Worker exited with status \(status). \(stderr)"
        case .missingResult(let stderr): "Worker exited without a result. \(stderr)"
        }
    }
}
