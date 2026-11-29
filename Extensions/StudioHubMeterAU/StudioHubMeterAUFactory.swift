import AudioToolbox
import Foundation

final class StudioHubMeterAUFactory: NSObject, AUAudioUnitFactory {
    func beginRequest(with context: NSExtensionContext) {}

    func createAudioUnit(with componentDescription: AudioComponentDescription) throws -> AUAudioUnit {
        try StudioHubMeterAudioUnit(componentDescription: componentDescription, options: [])
    }
}

// Buses, parameters, and rendering are added in T2.1.2.
private final class StudioHubMeterAudioUnit: AUAudioUnit {}
