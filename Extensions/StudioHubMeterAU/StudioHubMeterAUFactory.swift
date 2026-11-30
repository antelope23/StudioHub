import AudioToolbox
import Foundation
import StudioDSPCore

final class StudioHubMeterAUFactory: NSObject, AUAudioUnitFactory {
    func beginRequest(with context: NSExtensionContext) {}

    func createAudioUnit(with componentDescription: AudioComponentDescription) throws -> AUAudioUnit {
        try StudioHubMeterAudioUnit(componentDescription: componentDescription, options: [])
    }
}

private final class StudioHubMeterAudioUnit: AUAudioUnit {
    static func openSharedStore() throws -> StudioHubSharedStore {
        try StudioHubSharedStore(bundle: Bundle(for: Self.self))
    }
}
