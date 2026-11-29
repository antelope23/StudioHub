import Foundation

public enum SSDStatus: Equatable, Sendable {
    case offline
    case unmounted
    case online(rootURL: URL)
}

struct SSDStateMachine {
    struct Volume: Equatable, Sendable {
        let deviceName: String
        let wholeDiskNames: Set<String>
        let isMounted: Bool
        let rootURL: URL?
    }

    private(set) var volume: Volume?
    private var renderVolume: Volume?

    var status: SSDStatus {
        if let rootURL = volume?.rootURL { return .online(rootURL: rootURL) }
        if volume?.isMounted == false { return .unmounted }
        return .offline
    }

    @discardableResult
    mutating func observe(_ volume: Volume) -> Bool {
        let interrupted = guardingRenderVolume && !volumeIsRendering(volume)
        self.volume = volume
        return interrupted
    }

    @discardableResult
    mutating func disappear(_ deviceName: String) -> Bool {
        guard let volume, deviceName == volume.deviceName || volume.wholeDiskNames.contains(deviceName) else {
            return false
        }
        let interrupted = guardingRenderVolume
        self.volume = nil
        return interrupted
    }

    @discardableResult
    mutating func beginRender() throws -> URL {
        guard renderVolume == nil else { throw StudioMLBridgeError.busy }
        guard let volume, let rootURL = volume.rootURL else { throw StudioMLBridgeError.ssdOffline }
        renderVolume = volume
        return rootURL
    }

    mutating func endRender() {
        renderVolume = nil
    }

    func allowsUnmount(_ deviceName: String) -> Bool {
        !guardingRenderVolume || renderVolume?.deviceName != deviceName
    }

    func allowsEject(_ deviceName: String) -> Bool {
        !guardingRenderVolume || (volume?.wholeDiskNames.contains(deviceName) != true && volume?.deviceName != deviceName)
    }

    private var guardingRenderVolume: Bool {
        volume.map(volumeIsRendering) ?? false
    }

    private func volumeIsRendering(_ volume: Volume) -> Bool {
        renderVolume?.deviceName == volume.deviceName && renderVolume?.rootURL == volume.rootURL
    }
}
