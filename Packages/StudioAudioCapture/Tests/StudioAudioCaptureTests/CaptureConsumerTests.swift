import AVFoundation
import CStudioCapture
import CoreAudio
import Foundation
import Testing
@testable import StudioAudioCapture

@Test func ioProcCopiesOnlyTheSelectedBuffer() throws {
    let source = try CaptureSource(bufferIndex: 1)
    let context = try source.attach()
    let inputs = AudioBufferList.allocate(maximumBuffers: 2)
    defer { inputs.unsafeMutablePointer.deallocate() }
    inputs.count = 2
    var hardware: [Float] = [0.75, 0.8, 0.9, 1]
    var tap: [Float] = [0.25, -0.25, 0.5, -0.5]
    hardware.withUnsafeMutableBytes { hardwareBytes in
        tap.withUnsafeMutableBytes { tapBytes in
            inputs[0] = AudioBuffer(mNumberChannels: 2, mDataByteSize: 16, mData: hardwareBytes.baseAddress)
            inputs[1] = AudioBuffer(mNumberChannels: 2, mDataByteSize: 16, mData: tapBytes.baseAddress)
            var output = AudioBufferList()
            let timestamp = AudioTimeStamp()
            withUnsafePointer(to: timestamp) { time in
                _ = studio_capture_io_proc(22, time, inputs.unsafeMutablePointer, time, &output, time, context)
            }
        }
    }
    var copied = [Float](repeating: 0, count: 4)
    let result = studio_capture_source_read(source.storage, CaptureReader.shadowPlay.rawValue, &copied, 2)
    #expect(result.frames_read == 2)
    #expect(copied == tap)
}

@Test func theVerifiedStereoTapFeedsAllThreeConsumers() async throws {
    let hal = MockHAL()
    let engine = ProcessTapEngine(hal: hal)
    try await engine.start()
    let context = try #require(hal.callbackContext)
    let hostFrequency = AudioGetHostClockFrequency()
    let samples = stereoSignal(frames: 8_000) { index in
        0.25 * sin(2 * .pi * 480 * Double(index) / 48_000)
    }
    for block in 0..<3 {
        feedPCM(context: context, samples: samples, sampleTime: Double(block * 8_000),
                hostTime: 100 + UInt64(Double(block) * hostFrequency / 6))
    }
    _ = await engine.status()

    let meter = try #require(await engine.meteringSnapshot())
    #expect(meter.sampleRate == 48_000)
    #expect(meter.momentaryLUFS?.isFinite == true)
    #expect(meter.integratedLUFS?.isFinite == true)
    #expect(abs((meter.truePeakDBTP ?? 0) - (-12.04)) < 0.3)
    #expect(meter.stereoCorrelation > 0.999)

    engine.resetMetering()
    let cleared = try #require(await engine.meteringSnapshot())
    #expect(cleared.integratedLUFS == nil)
    #expect(cleared.truePeakDBTP == -.infinity)
    #expect(cleared.momentaryLUFS == meter.momentaryLUFS)

    let music = try #require(await engine.liveMusicSnapshot())
    #expect(music.sampleRate == 48_000)

    let history = try #require(await engine.shadowPlaySnapshot())
    #expect(history.frameCount == 24_000)
    let block = samples.withUnsafeBytes { Data($0) }
    #expect(history.pcm == block + block + block)
    try await engine.stop()
}

@Test(arguments: [LiveMusicMode.fast, .studio, .locked])
func liveMusicModeRejectsBriefKeyAndTempoChanges(mode: LiveMusicMode) throws {
    var stabilizer = LiveMusicStabilizer(mode: mode)
    let c = LiveKey(tonic: .c, mode: .major, confidence: 0.3)
    let d = LiveKey(tonic: .d, mode: .minor, confidence: 0.4)
    let hold = Int(mode.seconds)
    for _ in 0..<hold { _ = stabilizer.update(key: c, bpm: 120, interval: 1) }
    for _ in 1..<hold {
        let briefJump = stabilizer.update(key: d, bpm: 60, interval: 1)
        #expect(briefJump.key == c)
        #expect(briefJump.bpm == 120)
    }
    let back = stabilizer.update(key: c, bpm: 121, interval: 1)
    #expect(back.key == c)
    #expect((120...121).contains(try #require(back.bpm)))
    for _ in 1..<hold { _ = stabilizer.update(key: d, bpm: 60, interval: 1) }
    let stable = stabilizer.update(key: d, bpm: 60, interval: 1)
    #expect(stable.key == d)
    #expect(stable.bpm == 60)
}

@Test(arguments: [LiveKeyProfile.edma, .bgate])
func resolvesDetunedCMajorAndClickTempo(profile: LiveKeyProfile) throws {
    let analysis = try #require(LiveMusicAnalysis(sampleRate: 48_000, profile: profile))
    let samples = stereoSignal(frames: 8 * 48_000) { index in
        let time = Double(index) / 48_000
        let detune = pow(2.0, 14.0 / 1_200.0)
        let chord = 0.35 * sin(2 * .pi * 261.626 * detune * time)
            + 0.19 * sin(2 * .pi * 329.628 * detune * time)
            + 0.26 * sin(2 * .pi * 391.995 * detune * time)
        let beatPhase = time.truncatingRemainder(dividingBy: 0.48)
        let pulse = 0.45 * exp(-beatPhase * 180) * sin(2 * .pi * 120 * time)
        return chord + pulse
    }
    samples.withUnsafeBufferPointer(analysis.consume)
    let result = analysis.snapshot
    #expect(result.key?.tonic == .c)
    #expect(result.key?.mode == .major)
    let bpm = try #require(result.beatsPerMinute)
    #expect(abs(bpm - 125) < 3)
}

@Test func shadowPlayKeepsRAMBudgetsForStudioRates() {
    #expect(ShadowHistory.byteCapacity(for: 44_100) == 32 * 1_024 * 1_024)
    #expect(ShadowHistory.byteCapacity(for: 48_000) == 32 * 1_024 * 1_024)
    #expect(ShadowHistory.byteCapacity(for: 96_000) == 64 * 1_024 * 1_024)
}

@Test(arguments: [1, 2])
func fileAnalysisMeasuresOnlyTheBouncePCM(channels: UInt32) throws {
    try inWAVDirectory { directory in
        let url = directory.appending(path: "Bounce.wav")
        let format = try #require(AVAudioFormat(commonFormat: .pcmFormatFloat32,
                                               sampleRate: 48_000, channels: channels, interleaved: true))
        do {
            let file = try AVAudioFile(forWriting: url, settings: format.settings,
                                       commonFormat: .pcmFormatFloat32, interleaved: true)
            let pcm = try #require(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 48_000))
            pcm.frameLength = pcm.frameCapacity
            let samples = try #require(pcm.floatChannelData?.pointee)
            for second in 0..<8 {
                for frame in 0..<48_000 {
                    let time = Double(second) + Double(frame) / 48_000
                    let beat = time.truncatingRemainder(dividingBy: 0.48)
                    let value = Float(0.35 * sin(2 * .pi * 261.626 * time) + 0.19 * sin(2 * .pi * 329.628 * time)
                        + 0.26 * sin(2 * .pi * 391.995 * time) + 0.45 * exp(-beat * 180) * sin(2 * .pi * 120 * time))
                    for channel in 0..<Int(channels) { samples[frame * Int(channels) + channel] = value }
                }
                try file.write(from: pcm)
            }
        }
        let measured = try AudioFileAnalysis.read(url)
        #expect(measured.key?.name == "C major")
        let bpm = try #require(measured.bpm)
        #expect(abs(bpm - 125) < 3)
        #expect(measured.integratedLUFS?.isFinite == true)
    }
}

@Test(arguments: [1, 2])
func fileKeyAnalysisDetectsGSharpMinorInAShortWAV(channels: UInt32) throws {
    try inWAVDirectory { directory in
        let url = directory.appending(path: "Chord.wav")
        try writeKeyFixture(to: url, channels: channels) { time in
            0.45 * sin(2 * .pi * 207.652 * time)
                + 0.27 * sin(2 * .pi * 246.942 * time)
                + 0.27 * sin(2 * .pi * 311.127 * time)
        }

        let result = try #require(try AudioFileAnalysis.readKey(url))
        #expect(result.key.tonic == .gSharp)
        #expect(result.key.mode == .minor)
        #expect((0.65...1).contains(result.confidence))
    }
}

@Test func fileKeyAnalysisReportsLowConfidenceForASinglePitch() throws {
    try inWAVDirectory { directory in
        let url = directory.appending(path: "Single note.wav")
        try writeKeyFixture(to: url, channels: 1) { 0.5 * sin(2 * .pi * 440 * $0) }

        let result = try #require(try AudioFileAnalysis.readKey(url))
        #expect((0..<0.65).contains(result.confidence))
    }
}

@Test func fileKeyAnalysisFindsNoKeyInSilence() throws {
    try inWAVDirectory { directory in
        let url = directory.appending(path: "Silence.wav")
        try writeKeyFixture(to: url, channels: 1) { _ in 0 }

        #expect(try AudioFileAnalysis.readKey(url) == nil)
    }
}

private func writeKeyFixture(to url: URL, channels: UInt32, sample: (Double) -> Double) throws {
    let rate = 48_000.0
    let format = try #require(AVAudioFormat(commonFormat: .pcmFormatFloat32,
                                           sampleRate: rate, channels: channels, interleaved: true))
    let file = try AVAudioFile(forWriting: url, settings: format.settings,
                               commonFormat: .pcmFormatFloat32, interleaved: true)
    let pcm = try #require(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 9_600))
    pcm.frameLength = pcm.frameCapacity
    let samples = try #require(pcm.floatChannelData?.pointee)
    for frame in 0..<Int(pcm.frameLength) {
        let value = Float(sample(Double(frame) / rate))
        for channel in 0..<Int(channels) { samples[frame * Int(channels) + channel] = value }
    }
    try file.write(from: pcm)
}

@Test func shadowPlayExportsAtMostTheLatestMinute() throws {
    let history = ShadowHistory(sampleRate: 10, byteCapacity: 8_000)
    let samples = (0..<650).flatMap { [Float($0), Float(-$0)] }
    samples.withUnsafeBufferPointer(history.consume)
    let snapshot = try #require(history.snapshot())
    #expect(snapshot.frameCount == 600)
    #expect(snapshot.pcm.withUnsafeBytes { Array($0.bindMemory(to: Float.self).prefix(2)) } == [50, -50])
}

@Test func keySurvivesOppositePolarityStereoChannels() throws {
    let analysis = try #require(LiveMusicAnalysis(sampleRate: 48_000, profile: .bgate))
    var samples = stereoSignal(frames: 48_000) { index in
        let time = Double(index) / 48_000
        return 0.35 * sin(2 * .pi * 261.626 * time)
            + 0.19 * sin(2 * .pi * 329.628 * time)
            + 0.26 * sin(2 * .pi * 391.995 * time)
    }
    for index in stride(from: 1, to: samples.count, by: 2) { samples[index].negate() }
    samples.withUnsafeBufferPointer(analysis.consume)
    #expect(analysis.snapshot.key?.tonic == .c)
    #expect(analysis.snapshot.key?.mode == .major)
}

@Test func wrappedShadowHistoryExportsNewestFramesInOrder() throws {
    let history = ShadowHistory(sampleRate: 48_000, byteCapacity: 32)
    let first: [Float] = [1, -1, 2, -2, 3, -3]
    let second: [Float] = [4, -4, 5, -5, 6, -6]
    first.withUnsafeBufferPointer(history.consume)
    second.withUnsafeBufferPointer(history.consume)
    let snapshot = try #require(history.snapshot())
    try inWAVDirectory { directory in
        let url = try ShadowPlayWAV.write(snapshot, to: directory,
            metadata: ShadowPlayMetadata(key: "C minor", bpm: 140, integratedLUFS: -12.5))
        let wav = try Data(contentsOf: url)
        #expect(wav.range(of: Data("LIST".utf8)) != nil)
        #expect(wav.range(of: Data("Key C minor\n140 BPM\nCapture -12.5 LUFS".utf8)) != nil)
        let file = try AVAudioFile(forReading: url)
        #expect(file.fileFormat.sampleRate == 48_000)
        #expect(file.fileFormat.channelCount == 2)
        #expect(file.length == 4)
        let pcm = try #require(AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: 4))
        try file.read(into: pcm)
        let channels = try #require(pcm.floatChannelData)
        #expect(Array(UnsafeBufferPointer(start: channels[0], count: 4)) == [3, 4, 5, 6])
        #expect(Array(UnsafeBufferPointer(start: channels[1], count: 4)) == [-3, -4, -5, -6])
    }
}

@Test func unmountDuringWAVWriteLeavesNoOutputOrPartialFile() throws {
    let history = ShadowHistory(sampleRate: 48_000, byteCapacity: 32)
    let samples: [Float] = [0.25, -0.5]
    samples.withUnsafeBufferPointer(history.consume)
    let snapshot = try #require(history.snapshot())
    try inWAVDirectory { directory in
        var checks = 0
        #expect(throws: ShadowPlayError.ssdUnavailable) {
            try ShadowPlayWAV.write(snapshot, to: directory, checkAvailable: {
                checks += 1
                if checks == 2 { throw ShadowPlayError.ssdUnavailable }
            })
        }
        let files = try FileManager.default.contentsOfDirectory(atPath: directory.path)
        #expect(files.isEmpty)
    }
}

private func stereoSignal(frames: Int, sample: (Int) -> Double) -> [Float] {
    var result: [Float] = []
    result.reserveCapacity(frames * 2)
    for index in 0..<frames {
        let value = Float(sample(index))
        result.append(value)
        result.append(value)
    }
    return result
}

private func inWAVDirectory(_ body: (URL) throws -> Void) throws {
    let package = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        .deletingLastPathComponent()
    let directory = package.appendingPathComponent(".build").appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: directory) }
    try body(directory)
}
