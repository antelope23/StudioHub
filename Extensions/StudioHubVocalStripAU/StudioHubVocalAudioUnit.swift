import AudioToolbox
import AVFoundation
import Foundation
import os

@objc(StudioHubVocalAudioUnit)
final class StudioHubVocalAudioUnit: StudioHubVocalNativeUnit, @unchecked Sendable {
    enum Control: CaseIterable {
        case bypass, inputGain, outputGain, nam, peakReduction, optoGain, optoMix, dynEQ, deEsser, transient, preset

        var address: UInt32 {
            let parameter: StudioVocalParameter = switch self {
            case .bypass: STUDIO_VOCAL_BYPASS
            case .inputGain: STUDIO_VOCAL_INPUT_GAIN
            case .outputGain: STUDIO_VOCAL_OUTPUT_GAIN
            case .nam: STUDIO_VOCAL_NAM_PROFILE
            case .peakReduction: STUDIO_VOCAL_PEAK_REDUCTION
            case .optoGain: STUDIO_VOCAL_OPTO_GAIN
            case .optoMix: STUDIO_VOCAL_OPTO_MIX
            case .dynEQ: STUDIO_VOCAL_DYN_EQ
            case .deEsser: STUDIO_VOCAL_DE_ESSER
            case .transient: STUDIO_VOCAL_TRANSIENT
            case .preset: STUDIO_VOCAL_PRESET
            }
            return UInt32(parameter.rawValue)
        }

        var title: String {
            switch self {
            case .bypass: "Bypass"
            case .inputGain: "Input Gain"
            case .outputGain: "Output Gain"
            case .nam: "NAM Profile"
            case .peakReduction: "Peak Reduction"
            case .optoGain: "Opto Gain"
            case .optoMix: "Opto Mix"
            case .dynEQ: "Dynamic EQ"
            case .deEsser: "De-Esser"
            case .transient: "Transient"
            case .preset: "White-Box Preset"
            }
        }

        var identifier: String { String(cString: studio_vocal_parameter_info(address).identifier) }
        var continuous: Bool { self != .bypass && self != .nam && self != .preset }
        var range: ClosedRange<Float> {
            let info = studio_vocal_parameter_info(address)
            return info.minimum...info.maximum
        }

        var unit: AudioUnitParameterUnit {
            switch self {
            case .bypass: .boolean
            case .nam, .preset: .indexed
            case .inputGain, .outputGain, .optoGain: .decibels
            default: .percent
            }
        }

        func parameter(assets: VocalAssets) -> AUParameter {
            let values: [String]? = switch self {
            case .nam: ["Off"] + assets.captures.map(\.title)
            case .preset: ["Manual"] + assets.presets.map(\.title)
            default: nil
            }
            var flags: AudioUnitParameterOptions = [.flag_IsReadable, .flag_IsWritable]
            if values != nil { flags.insert(.flag_ValuesHaveStrings) }
            if continuous { flags.formUnion([.flag_CanRamp, .flag_IsHighResolution]) }
            if self == .nam { flags.insert(.flag_NonRealTime) }
            let parameter = AUParameterTree.createParameter(
                withIdentifier: identifier, name: title, address: AUParameterAddress(address),
                min: range.lowerBound, max: values.map { Float($0.count - 1) } ?? range.upperBound,
                unit: unit, unitName: nil, flags: flags, valueStrings: values,
                dependentParameters: self == .preset
                    ? Self.allCases.filter(\.continuous).map { NSNumber(value: $0.address) } : nil
            )
            parameter.value = studio_vocal_parameter_info(address).initial
            return parameter
        }
    }

    private struct SavedState: Codable {
        let version: Int
        let capture: String?
        let preset: String?
        let values: [String: Float]
    }

    private struct CaptureStatus: Sendable {
        var slot = 0
        var message: String?
    }

    private struct PresetStatus: Sendable {
        var requestedSlot = 0
        var lastValidSlot = 0
        var message: String?
    }

    let assets: VocalAssets
    private let inputBus: AUAudioUnitBus
    private let outputBus: AUAudioUnitBus
    private var inputs: AUAudioUnitBusArray!
    private var outputs: AUAudioUnitBusArray!
    private var strip: OpaquePointer { VocalAUStrip(vocalRender) }

    // Control-side only. The timer also sees selector changes from host automation
    // when the SwiftUI editor is closed. Render reads neither the queue nor the lock.
    private let controlQueue = DispatchQueue(label: "com.studiohub.vocal.models", qos: .userInitiated)
    private var timer: DispatchSourceTimer?
    private var lastRequestedCapture = -1
    private var lastRequestedPreset = -1
    private var usesV1Preset = false
    private let captureStatus = OSAllocatedUnfairLock(initialState: CaptureStatus())
    private let presetStatus = OSAllocatedUnfairLock(initialState: PresetStatus())

    override init(componentDescription: AudioComponentDescription,
                  options: AudioComponentInstantiationOptions = []) throws {
        let format = AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 2)!
        inputBus = try AUAudioUnitBus(format: format)
        outputBus = try AUAudioUnitBus(format: format)
        assets = VocalAssets(bundle: Bundle(for: StudioHubVocalAudioUnit.self))
        try super.init(componentDescription: componentDescription, options: options)

        inputs = AUAudioUnitBusArray(audioUnit: self, busType: .input, busses: [inputBus])
        outputs = AUAudioUnitBusArray(audioUnit: self, busType: .output, busses: [outputBus])
        for (index, preset) in assets.presets.enumerated() {
            if case let .legacy(mask, values) = preset.settings {
                _ = studio_vocal_register_preset(strip, UInt32(index + 1), mask, values)
            }
        }
        let tree = AUParameterTree.createTree(withChildren: Control.allCases.map { $0.parameter(assets: assets) })
        VocalAUConnectParameters(vocalRender, tree)
        parameterTree = tree
    }

    deinit { timer?.cancel() }

    override var inputBusses: AUAudioUnitBusArray { inputs }
    override var outputBusses: AUAudioUnitBusArray { outputs }
    override var channelCapabilities: [NSNumber]? { [1, 1, 2, 2] }
    override var canProcessInPlace: Bool { true }

    override var latency: TimeInterval {
        let rate = outputBus.format.sampleRate
        return rate > 0 ? Double(studio_vocal_latency_for_rate(rate)) / rate : 0
    }

    override var tailTime: TimeInterval { VocalAUTailTime(vocalRender) }

    override var shouldBypassEffect: Bool {
        get { value(.bypass) > 0 }
        set { set(.bypass, newValue ? 1 : 0) }
    }

    override func shouldChange(to format: AVAudioFormat, for bus: AUAudioUnitBus) -> Bool {
        Self.supports(format)
    }

    override func allocateRenderResources() throws {
        let input = inputBus.format
        let output = outputBus.format
        guard Self.supports(input), Self.supports(output),
              input.sampleRate == output.sampleRate, input.channelCount == output.channelCount else {
            throw NSError(domain: NSOSStatusErrorDomain, code: Int(kAudioUnitErr_FormatNotSupported))
        }
        try super.allocateRenderResources()
        let prepared = controlQueue.sync {
            guard VocalAUPrepare(vocalRender, output.sampleRate, output.channelCount, maximumFramesToRender,
                                 input.isInterleaved, output.isInterleaved) else { return false }
            if assets.sharedFolderAvailable {
                // Hosts can start a bounce immediately after this method returns.
                lastRequestedCapture = -1
                lastRequestedPreset = -1
                pollPreset(rate: output.sampleRate)
                pollCapture()
                let monitor = DispatchSource.makeTimerSource(queue: controlQueue)
                let rate = output.sampleRate
                monitor.setEventHandler { [weak self] in self?.pollControl(rate: rate) }
                monitor.schedule(deadline: .now(), repeating: .milliseconds(25), leeway: .milliseconds(5))
                timer = monitor
                monitor.activate()
            }
            return true
        }
        guard prepared else {
            super.deallocateRenderResources()
            throw NSError(domain: NSOSStatusErrorDomain, code: Int(kAudio_MemFullError))
        }
    }

    override func deallocateRenderResources() {
        controlQueue.sync {
            timer?.cancel()
            timer = nil
            VocalAURelease(vocalRender)
            captureStatus.withLock { $0 = CaptureStatus() }
            presetStatus.withLock { $0 = PresetStatus() }
            usesV1Preset = false
        }
        super.deallocateRenderResources()
    }

    override var fullState: [String: Any]? {
        get {
            let captureSlot = Int(value(.nam)) - 1
            let requested = Int(value(.preset))
            let presetSlot = presetStatus.withLock { status in
                status.requestedSlot == requested && status.message != nil ? status.lastValidSlot : requested
            } - 1
            let saved = SavedState(
                version: 1,
                capture: assets.captures.indices.contains(captureSlot) ? assets.captures[captureSlot].id : nil,
                preset: assets.presets.indices.contains(presetSlot) ? assets.presets[presetSlot].id : nil,
                values: Dictionary(uniqueKeysWithValues: Control.allCases.filter { $0 != .nam && $0 != .preset }
                    .map { ($0.identifier, value($0)) })
            )
            var state = super.fullState ?? [:]
            state["StudioHubVocalState"] = try? JSONEncoder().encode(saved)
            return state
        }
        set {
            super.fullState = newValue
            guard let data = newValue?["StudioHubVocalState"] as? Data,
                  let saved = try? JSONDecoder().decode(SavedState.self, from: data),
                  saved.version == 1 else { return }
            let capture = assets.captures.firstIndex { $0.id == saved.capture }.map { $0 + 1 } ?? 0
            let preset = assets.presets.firstIndex { $0.id == saved.preset }.map { $0 + 1 } ?? 0
            set(.nam, Float(capture))
            set(.preset, Float(preset))
            for control in Control.allCases where control != .nam && control != .preset {
                if let value = saved.values[control.identifier] { set(control, value) }
            }
            // Some hosts restore session state after allocation, immediately before rendering.
            controlQueue.sync {
                if timer != nil {
                    lastRequestedPreset = -1
                    pollPreset(rate: outputBus.format.sampleRate)
                    pollCapture()
                }
            }
        }
    }

    func value(_ control: Control) -> Float { studio_vocal_get_parameter(strip, control.address) }

    func set(_ control: Control, _ value: Float) {
        parameterTree?.parameter(withAddress: AUParameterAddress(control.address))?.value = value
    }

    var isStereo: Bool { outputBus.format.channelCount == 2 }
    func correlation() -> Float { VocalAUCorrelation(vocalRender) }

    func captureMessage() -> String? {
        let requested = Int(value(.nam))
        guard requested > 0 else { return nil }
        return captureStatus.withLock { status in
            status.slot == requested ? status.message : "Preparing NAM profile…"
        }
    }

    func presetMessage() -> String? {
        let requested = Int(value(.preset))
        return presetStatus.withLock { $0.requestedSlot == requested ? $0.message : nil }
    }

    private func pollControl(rate: Double) {
        pollPreset(rate: rate)
        pollCapture()
        if let socket = assets.ipcSocket { VocalAUPollIPC(vocalRender, socket.path) }
    }

    private func pollPreset(rate: Double) {
        VocalAUReclaimPreset(vocalRender)
        let requested = Int(value(.preset))
        guard requested != lastRequestedPreset else { return }
        lastRequestedPreset = requested
        if assets.presets.indices.contains(requested - 1),
           case let .v1(file, scope) = assets.presets[requested - 1].settings {
            var error = [CChar](repeating: 0, count: 512)
            guard let preset = studio_vocal_preset_open(file.path, rate, &error, error.count) else {
                updatePresetStatus(requested, error: Self.diagnostic(error))
                return
            }
            defer { studio_vocal_preset_destroy(preset) }
            guard VocalAssets.matches(preset, file: file, scope: scope), let models = assets.modelDirectory else {
                updatePresetStatus(requested, error: "Preset ID or scope does not match its filename and folder.")
                return
            }
            guard VocalAULoadPreset(vocalRender, preset, models.path, rate, &error, error.count) else {
                updatePresetStatus(requested, error: Self.diagnostic(error))
                return
            }
            usesV1Preset = true
        } else if usesV1Preset {
            guard VocalAUUseManualPreset(vocalRender) else {
                updatePresetStatus(requested, error: "Could not switch to manual controls.")
                return
            }
            usesV1Preset = false
        }
        updatePresetStatus(requested, error: nil)
    }

    private func updatePresetStatus(_ slot: Int, error: String?) {
        presetStatus.withLock {
            $0.requestedSlot = slot
            if error == nil { $0.lastValidSlot = slot }
            $0.message = error
        }
    }

    private static func diagnostic(_ error: [CChar]) -> String {
        let message = String(decoding: error.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self)
        return message.isEmpty ? "Could not prepare this preset." : message
    }

    private func pollCapture() {
        studio_vocal_reclaim_nam(strip)
        let requested = Int(value(.nam))
        guard requested != lastRequestedCapture else { return }
        lastRequestedCapture = requested
        guard assets.captures.indices.contains(requested - 1) else {
            captureStatus.withLock { $0 = CaptureStatus() }
            return
        }

        captureStatus.withLock { $0 = CaptureStatus(slot: requested, message: "Preparing NAM profile…") }
        let capture = assets.captures[requested - 1]
        var error = [CChar](repeating: 0, count: 512)
        let loaded = capture.url.withUnsafeFileSystemRepresentation { path in
            error.withUnsafeMutableBufferPointer {
                studio_vocal_load_nam(strip, UInt32(requested), path, 18, 0, 0, $0.baseAddress, $0.count)
            }
        }
        let message = loaded ? nil : String(decoding: error.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self)
        captureStatus.withLock { $0 = CaptureStatus(slot: requested, message: message) }
    }

    private static func supports(_ format: AVAudioFormat) -> Bool {
        format.commonFormat == .pcmFormatFloat32 && (1...2).contains(format.channelCount)
            && (8_000...384_000).contains(format.sampleRate) && format.sampleRate.rounded() == format.sampleRate
    }
}
