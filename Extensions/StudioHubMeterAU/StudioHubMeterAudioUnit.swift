import AVFoundation
import AudioToolbox
import Foundation
import StudioDSPCore

// The host owns bus/resource lifecycle. Parameter access and meter snapshots go through
// the native atomics, so the view may use this instance while the host is rendering.
@objc(StudioHubMeterAudioUnit)
final class StudioHubMeterAudioUnit: AUAudioUnit, @unchecked Sendable {
    enum Parameter: CaseIterable {
        case bypass, ab, loudnessMatch, irProfile, mono, sideSolo

        var address: AUParameterAddress {
            let parameter: StudioDSPEffectParameter = switch self {
            case .bypass: STUDIO_DSP_EFFECT_BYPASS
            case .ab: STUDIO_DSP_EFFECT_AB
            case .loudnessMatch: STUDIO_DSP_EFFECT_LOUDNESS_MATCH
            case .irProfile: STUDIO_DSP_EFFECT_IR_PROFILE
            case .mono: STUDIO_DSP_EFFECT_MONO
            case .sideSolo: STUDIO_DSP_EFFECT_SIDE_SOLO
            }
            return AUParameterAddress(parameter.rawValue)
        }

        func makeAUParameter() -> AUParameter {
            let (identifier, name): (String, String) = switch self {
            case .bypass: ("bypass", "Bypass")
            case .ab: ("ab", "A/B Toggle")
            case .loudnessMatch: ("loudnessMatch", "Loudness Match")
            case .irProfile: ("irProfile", "IR Profile")
            case .mono: ("mono", "Mono")
            case .sideSolo: ("sideSolo", "Side-Solo")
            }
            let labels = self == .irProfile ? Profile.allCases.map(\.title) : nil
            var flags: AudioUnitParameterOptions = [.flag_IsReadable, .flag_IsWritable]
            if labels != nil {
                flags.insert(.flag_ValuesHaveStrings)
            }
            return AUParameterTree.createParameter(
                withIdentifier: identifier, name: name, address: address,
                min: 0, max: AUValue(labels.map { $0.count - 1 } ?? 1),
                unit: labels == nil ? .boolean : .indexed, unitName: nil, flags: flags,
                valueStrings: labels, dependentParameters: nil
            )
        }
    }

    enum Profile: Int, CaseIterable {
        case off, carCabin, iPhone, airPods, clubSub, monoCube

        var title: String {
            switch self {
            case .off: "Off"
            case .carCabin: "Car Cabin"
            case .iPhone: "iPhone Speaker"
            case .airPods: "AirPods"
            case .clubSub: "Club Sub"
            case .monoCube: "Mono Cube"
            }
        }

        var storeID: String? {
            switch self {
            case .off: nil
            case .carCabin: "car-cabin"
            case .iPhone: "iphone-speaker"
            case .airPods: "airpods"
            case .clubSub: "club-sub"
            case .monoCube: "mono-cube"
            }
        }
    }

    private let render: OpaquePointer
    private var effect: OpaquePointer { StudioHubAUEffect(render) }
    private let nativeRenderBlock: AUInternalRenderBlock
    private let inputBus: AUAudioUnitBus
    private let outputBus: AUAudioUnitBus
    private var inputs: AUAudioUnitBusArray!
    private var outputs: AUAudioUnitBusArray!
    private static let stateKey = "StudioHubState"

    override init(componentDescription: AudioComponentDescription,
                  options: AudioComponentInstantiationOptions = []) throws {
        let format = AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 2)!
        inputBus = try AUAudioUnitBus(format: format)
        outputBus = try AUAudioUnitBus(format: format)
        guard let native = StudioHubAUCreateRender() else {
            throw Self.error(kAudio_MemFullError)
        }
        render = native
        nativeRenderBlock = StudioHubAUMakeRenderBlock(native)
        do {
            try super.init(componentDescription: componentDescription, options: options)
        } catch {
            StudioHubAUDestroyRender(native)
            throw error
        }

        inputs = AUAudioUnitBusArray(audioUnit: self, busType: .input, busses: [inputBus])
        outputs = AUAudioUnitBusArray(audioUnit: self, busType: .output, busses: [outputBus])
        let tree = AUParameterTree.createTree(withChildren: Parameter.allCases.map { $0.makeAUParameter() })
        tree.parameter(withAddress: Parameter.loudnessMatch.address)?.value = 1
        StudioHubAUConnectParameters(render, tree)
        parameterTree = tree
        if let state = try? Self.openSharedStore().readState() {
            apply(state)
        }
    }

    deinit { StudioHubAUDestroyRender(render) }

    override var inputBusses: AUAudioUnitBusArray { inputs }
    override var outputBusses: AUAudioUnitBusArray { outputs }
    override var channelCapabilities: [NSNumber]? { [1, 1, 2, 2] }
    override var canProcessInPlace: Bool { true }
    override var latency: TimeInterval { 0 }
    override var tailTime: TimeInterval { studio_dsp_effect_tail_time(effect) }
    override var internalRenderBlock: AUInternalRenderBlock { nativeRenderBlock }

    override var shouldBypassEffect: Bool {
        get { value(.bypass) != 0 }
        set { set(.bypass, newValue ? 1 : 0) }
    }

    override func shouldChange(to format: AVAudioFormat, for bus: AUAudioUnitBus) -> Bool {
        Self.supports(format)
    }

    override func allocateRenderResources() throws {
        let input = inputBus.format
        let output = outputBus.format
        guard Self.supports(input), Self.supports(output), input.sampleRate == output.sampleRate,
              input.channelCount == output.channelCount else {
            throw Self.error(kAudioUnitErr_FormatNotSupported)
        }

        try super.allocateRenderResources()
        guard StudioHubAUPrepare(render, UInt32(output.sampleRate), output.channelCount, maximumFramesToRender,
                                 input.isInterleaved, output.isInterleaved) else {
            super.deallocateRenderResources()
            throw Self.error(kAudio_MemFullError)
        }
        loadImpulseResponses()
    }

    override func deallocateRenderResources() {
        StudioHubAURelease(render)
        super.deallocateRenderResources()
    }

    override func reset() {
        super.reset()
        studio_dsp_effect_request_reset(effect)
    }

    override var fullState: [String: Any]? {
        get {
            var state = super.fullState ?? [:]
            state[Self.stateKey] = try? JSONEncoder().encode(snapshot())
            return state
        }
        set {
            super.fullState = newValue
            if let payload = newValue?[Self.stateKey] as? Data,
               let state = try? JSONDecoder().decode(StudioHubSharedStore.State.self, from: payload) {
                apply(state)
            }
        }
    }

    func value(_ parameter: Parameter) -> AUValue {
        studio_dsp_effect_get_parameter(effect, parameter.address)
    }

    func set(_ parameter: Parameter, _ value: AUValue) {
        parameterTree?.parameter(withAddress: parameter.address)?.value = value
    }

    func levels() -> StudioDSPEffectLevels { studio_dsp_effect_read_levels(effect) }
    func resetMeters() { studio_dsp_effect_request_meter_reset(effect) }

    func saveDefaults() throws { try Self.openSharedStore().writeState(snapshot()) }

    static func openSharedStore() throws -> StudioHubSharedStore {
        try StudioHubSharedStore(bundle: Bundle(for: StudioHubMeterAudioUnit.self))
    }

    private func loadImpulseResponses() {
        guard let store = try? Self.openSharedStore() else { return }
        for profile in Profile.allCases {
            guard let id = profile.storeID, let response = try? store.readImpulseResponse(id: id),
                  (8_000...384_000).contains(response.sampleRate),
                  response.sampleRate.rounded() == response.sampleRate else { continue }
            _ = studio_dsp_effect_set_ir(effect, UInt32(profile.rawValue), UInt32(response.sampleRate),
                                         response.left, response.right ?? response.left, response.left.count)
        }
    }

    private static func supports(_ format: AVAudioFormat) -> Bool {
        format.commonFormat == .pcmFormatFloat32 && (1...2).contains(format.channelCount)
            && (8_000...384_000).contains(format.sampleRate) && format.sampleRate.rounded() == format.sampleRate
    }

    private static func error(_ status: OSStatus) -> NSError {
        NSError(domain: NSOSStatusErrorDomain, code: Int(status))
    }

    private func snapshot() -> StudioHubSharedStore.State {
        var state = StudioHubSharedStore.State()
        state.bypass = value(.bypass) != 0
        state.auditionReference = value(.ab) != 0
        state.loudnessMatch = value(.loudnessMatch) != 0
        state.irProfile = Int(value(.irProfile))
        state.mono = value(.mono) != 0
        state.sideSolo = value(.sideSolo) != 0
        return state
    }

    private func apply(_ state: StudioHubSharedStore.State) {
        set(.bypass, state.bypass ? 1 : 0)
        set(.ab, state.auditionReference ? 1 : 0)
        set(.loudnessMatch, state.loudnessMatch ? 1 : 0)
        set(.irProfile, AUValue(state.irProfile))
        set(.mono, state.mono ? 1 : 0)
        set(.sideSolo, state.sideSolo ? 1 : 0)
    }
}
