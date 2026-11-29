import CoreAudio
import CStudioCapture
import Foundation

public enum AudioCaptureError: Error, Equatable, Sendable {
    case missingAudioCaptureUsageDescription
    case hostProcessUnavailable
    case outputDeviceUnavailable
    case unsupportedTapFormat
    case tapStreamUnavailable
    case captureStorageUnavailable
    case invalidHALProperty(AudioObjectPropertySelector)
    case coreAudio(OSStatus)
}

/// Owns a private system audio tap. All calls into the HAL run on its serial control queue.
public final class ProcessTapEngine: @unchecked Sendable {
    private let hal: any ProcessTapHAL
    private let hasUsageDescription: @Sendable () -> Bool
    private let controlQueue = DispatchQueue(label: "com.studiohub.capture.control")
    private let queueKey = DispatchSpecificKey<UInt8>()
    private var session = Session()
    private var capturing = false

    public convenience init() {
        self.init(hal: CoreAudioHAL()) {
            guard let description = Bundle.main.object(forInfoDictionaryKey: "NSAudioCaptureUsageDescription") as? String
            else { return false }
            return !description.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }
    }

    init(hal: any ProcessTapHAL, hasUsageDescription: @escaping @Sendable () -> Bool = { true }) {
        self.hal = hal
        self.hasUsageDescription = hasUsageDescription
        controlQueue.setSpecific(key: queueKey, value: 1)
    }

    deinit {
        if DispatchQueue.getSpecific(key: queueKey) == nil {
            controlQueue.sync { try? closeSession() }
        } else {
            try? closeSession()
        }
    }

    public func start() async throws {
        try await onControlQueue {
            guard !self.capturing else { return }
            guard self.hasUsageDescription() else { throw AudioCaptureError.missingAudioCaptureUsageDescription }
            try self.closeSession()
            do {
                try self.openSession()
            } catch {
                try? self.closeSession()
                throw error
            }
        }
    }

    public func stop() async throws {
        try await onControlQueue { try self.closeSession() }
    }

    private func onControlQueue<T: Sendable>(
        _ operation: @escaping @Sendable () throws -> T
    ) async throws -> T {
        try await withCheckedThrowingContinuation { continuation in
            controlQueue.async { continuation.resume(with: Result(catching: operation)) }
        }
    }

    private func openSession() throws {
        dispatchPrecondition(condition: .onQueue(controlQueue))
        let ownProcess = try hal.processObject(for: getpid())
        guard ownProcess != kAudioObjectUnknown else { throw AudioCaptureError.hostProcessUnavailable }
        let output = try hal.defaultOutputDevice()
        let subdeviceUIDs = try flattenedSubdeviceUIDs(output)

        let tap = try hal.createTap(excluding: ownProcess)
        session.tap = tap
        let format = try hal.tapFormat(tap)
        guard isStereoFloatPCM(format) else { throw AudioCaptureError.unsupportedTapFormat }
        let configuration = CaptureAggregateConfiguration(
            tapUID: try hal.tapUID(tap),
            subdeviceUIDs: subdeviceUIDs
        )
        let aggregate = try hal.createAggregate(configuration)
        session.aggregate = aggregate

        let streams = try hal.tapStreamPlan(device: aggregate)
        let source = try CaptureSource(bufferIndex: streams.tapIndex)
        session.source = source
        let ioProc = try hal.createIOProc(device: aggregate, context: source.attach())
        session.ioProc = ioProc
        if !streams.outputUsage.isEmpty {
            try hal.setStreamUsage(device: aggregate, ioProc: ioProc, scope: kAudioObjectPropertyScopeOutput,
                                   enabled: streams.outputUsage)
        }
        try hal.setStreamUsage(device: aggregate, ioProc: ioProc, scope: kAudioObjectPropertyScopeInput,
                               enabled: streams.inputUsage)
        try hal.start(device: aggregate, ioProc: ioProc)
        session.started = true
        capturing = true
    }

    private func flattenedSubdeviceUIDs(_ output: AudioObjectID) throws -> [String] {
        var visited = Set<AudioObjectID>()
        var seenUIDs = Set<String>()
        var uids: [String] = []

        func visit(_ device: AudioObjectID) throws {
            guard device != kAudioObjectUnknown, visited.insert(device).inserted else { return }
            if let children = try hal.activeSubdevices(of: device) {
                for child in children { try visit(child) }
            } else {
                let uid = try hal.deviceUID(device)
                if seenUIDs.insert(uid).inserted { uids.append(uid) }
            }
        }

        try visit(output)
        guard !uids.isEmpty else { throw AudioCaptureError.outputDeviceUnavailable }
        return uids
    }

    private func closeSession() throws {
        dispatchPrecondition(condition: .onQueue(controlQueue))
        capturing = false
        session.source?.detach()
        if let device = session.aggregate {
            if let ioProc = session.ioProc {
                if session.started {
                    try hal.stop(device: device, ioProc: ioProc)
                    session.started = false
                }
                try hal.destroyIOProc(device: device, ioProc: ioProc)
                session.ioProc = nil
            }
            try hal.destroyAggregate(device)
            session.aggregate = nil
        }
        if let tap = session.tap {
            try hal.destroyTap(tap)
            session.tap = nil
        }
        session.source = nil
    }

    private struct Session {
        var tap: AudioObjectID?
        var aggregate: AudioObjectID?
        var source: CaptureSource?
        var ioProc: AudioDeviceIOProcID?
        var started = false
    }
}

final class CaptureSource: @unchecked Sendable {
    let storage: OpaquePointer

    init(bufferIndex: Int) throws {
        guard let index = UInt32(exactly: bufferIndex), let storage = studio_capture_source_create(index) else {
            throw AudioCaptureError.captureStorageUnavailable
        }
        self.storage = storage
    }

    deinit { studio_capture_source_destroy(storage) }

    func attach() throws -> UnsafeMutableRawPointer {
        guard let context = studio_capture_source_attach(storage) else {
            throw AudioCaptureError.captureStorageUnavailable
        }
        return context
    }

    func detach() { studio_capture_source_detach(storage) }
}
