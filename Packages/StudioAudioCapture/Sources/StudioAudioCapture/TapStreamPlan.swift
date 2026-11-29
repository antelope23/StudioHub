import CoreAudio

struct TapStreamPlan {
    struct Layout: Equatable {
        let channels: UInt32
        let terminalType: UInt32
    }

    struct Input {
        let layout: Layout
        let startingChannel: UInt32
        let stereoFloatPCM: Bool
    }

    let tapIndex: Int
    let inputUsage: [Bool]
    let outputUsage: [Bool]

    init(hardwareInputs: [Layout], aggregateInputs: [Input], outputCount: Int, activeTapCount: Int) throws {
        // Removing the tap must leave an exact match for the member input layout.
        // Starting channel numbers may contain gaps for inactive hardware channels.
        guard activeTapCount == 1, aggregateInputs.count == hardwareInputs.count + 1,
              zip(aggregateInputs, aggregateInputs.dropFirst()).allSatisfy({
                  UInt64($0.startingChannel) + UInt64($0.layout.channels) <= UInt64($1.startingChannel)
              }) else {
            throw AudioCaptureError.tapStreamUnavailable
        }
        let candidates = aggregateInputs.indices.filter { index in
            let stream = aggregateInputs[index]
            guard stream.stereoFloatPCM, stream.layout.terminalType == kAudioStreamTerminalTypeUnknown else {
                return false
            }
            return aggregateInputs.indices.lazy.filter { $0 != index }.map { aggregateInputs[$0].layout }
                .elementsEqual(hardwareInputs)
        }
        guard candidates.count == 1, let selected = candidates.first else {
            throw AudioCaptureError.tapStreamUnavailable
        }
        tapIndex = selected
        inputUsage = aggregateInputs.indices.map { $0 == selected }
        outputUsage = Array(repeating: false, count: outputCount)
    }
}

extension CoreAudioHAL {
    func tapStreamPlan(device: AudioObjectID) throws -> TapStreamPlan {
        let activeDevices = try objectIDs(device, kAudioAggregateDevicePropertyActiveSubDeviceList)
        let subTaps = try objectIDs(device, kAudioAggregateDevicePropertySubTapList)
        let input = kAudioObjectPropertyScopeInput
        let hardwareInputs = try activeDevices.flatMap { member in
            try objectIDs(member, kAudioDevicePropertyStreams, scope: input).map { try describeInput($0).layout }
        }
        let inputs = try objectIDs(device, kAudioDevicePropertyStreams, scope: input).map { try describeInput($0) }
        guard try streamConfigurationChannels(device) == inputs.map(\.layout.channels) else {
            throw AudioCaptureError.tapStreamUnavailable
        }
        let outputs = try objectIDs(device, kAudioDevicePropertyStreams, scope: kAudioObjectPropertyScopeOutput)
        return try TapStreamPlan(
            hardwareInputs: hardwareInputs, aggregateInputs: inputs,
            outputCount: outputs.count, activeTapCount: subTaps.count
        )
    }

    private func describeInput(_ stream: AudioObjectID) throws -> TapStreamPlan.Input {
        let format = try property(stream, kAudioStreamPropertyVirtualFormat, initial: AudioStreamBasicDescription())
        let terminal = try property(stream, kAudioStreamPropertyTerminalType, initial: UInt32(0))
        let channel = try property(stream, kAudioStreamPropertyStartingChannel, initial: UInt32(0))
        return .init(
            layout: .init(channels: format.mChannelsPerFrame, terminalType: terminal),
            startingChannel: channel, stereoFloatPCM: isStereoFloatPCM(format)
        )
    }

    private func streamConfigurationChannels(_ device: AudioObjectID) throws -> [UInt32] {
        let selector = kAudioDevicePropertyStreamConfiguration
        var address = halAddress(selector, scope: kAudioObjectPropertyScopeInput)
        var size: UInt32 = 0
        try check(AudioObjectGetPropertyDataSize(device, &address, 0, nil, &size))
        let bufferOffset = MemoryLayout<AudioBufferList>.offset(of: \.mBuffers)!
        guard size >= bufferOffset else { throw AudioCaptureError.invalidHALProperty(selector) }
        let data = UnsafeMutableRawPointer.allocate(byteCount: Int(size), alignment: MemoryLayout<AudioBufferList>.alignment)
        defer { data.deallocate() }
        try check(AudioObjectGetPropertyData(device, &address, 0, nil, &size, data))
        let list = data.assumingMemoryBound(to: AudioBufferList.self)
        let count = Int(list.pointee.mNumberBuffers)
        guard count <= (Int(size) - bufferOffset) / MemoryLayout<AudioBuffer>.stride else {
            throw AudioCaptureError.invalidHALProperty(selector)
        }
        return UnsafeMutableAudioBufferListPointer(list).map(\.mNumberChannels)
    }
}
