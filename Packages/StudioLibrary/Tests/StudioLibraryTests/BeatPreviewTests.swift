import AVFoundation
import Foundation
import GRDB
@testable import StudioLibrary
import Testing

@Test(arguments: [48_000.0, 22_050.0])
func previewMeasuresAndCachesLoudnessForTheCurrentAudioFile(sampleRate: Double) async throws {
    try await withTestDirectory { root in
        let url = root.appending(path: "Fixture.wav")
        try writeTone(to: url, sampleRate: sampleRate, amplitude: 0.125)
        let library = try BeatLibrary(ssdRoot: root)
        let track = try await library.upsert(BeatTrack(path: url.path, title: "Fixture"))

        let original = try await library.preview(for: track)
        #expect(original.metadata.format == .wav)
        #expect(original.metadata.bitDepth == 24)
        #expect(original.metadata.bitrateKbps == nil)
        #expect(original.metadata.sampleRate == sampleRate)
        #expect(original.duration == 2)
        #expect(abs((original.peaks.max() ?? 0) - 0.125) < 0.001)
        let lufs = try #require(original.integratedLUFS)
        #expect(abs(lufs - (-21.07)) < 0.1)
        #expect(abs((original.autoGainDB ?? 0) - 7.07) < 0.1)
        let saved = try await library.pool.read { db in
            try Double.fetchOne(db, sql: "SELECT integratedLUFS FROM beat_preview WHERE trackID = ?",
                                arguments: [track.id])
        }
        #expect(saved == lufs)
        try await confirmation("Cached normalization gain is delivered during repeat auditions") { delivered in
            _ = try await library.preview(for: track) { gain in
                #expect(gain == original.autoGainDB)
                delivered()
            }
        }

        // A same-length replacement must be measured again.
        try writeTone(to: url, sampleRate: sampleRate, amplitude: 0.25)
        try FileManager.default.setAttributes([.modificationDate: Date.now.addingTimeInterval(-60)],
                                              ofItemAtPath: url.path)
        let reopened = try BeatLibrary(ssdRoot: root)
        let replacement = try await reopened.preview(for: track)
        #expect(abs((replacement.integratedLUFS ?? 0) - lufs - 6.02) < 0.1)
    }
}

@Test func autoGainAttenuatesLoudBeatsAndLimitsBoostToTruePeakHeadroom() {
    #expect(BeatPreviewLevels(integratedLUFS: -7, truePeakDBTP: 0).autoGainDB == -7)
    #expect(BeatPreviewLevels(integratedLUFS: -20, truePeakDBTP: -12).autoGainDB == 6)
    #expect(BeatPreviewLevels(integratedLUFS: -20, truePeakDBTP: -2).autoGainDB == 1)
    #expect(BeatPreviewLevels(integratedLUFS: nil, truePeakDBTP: nil).autoGainDB == nil)
}

@Test func rowBadgesDistinguishLosslessAndLowBitrateMP3() {
    let wav = BeatTrack(path: "/beats/Take.WAV", title: "Take", bitrateKbps: 128)
    let flac = BeatTrack(path: "/beats/Take.flac", title: "Take")
    let low = BeatTrack(path: "/beats/Low.MP3", title: "Low", bitrateKbps: 192)
    let high = BeatTrack(path: "/beats/High.mp3", title: "High", bitrateKbps: 256)
    let aac = BeatTrack(path: "/beats/AAC.m4a", title: "AAC", bitrateKbps: 128)
    #expect(wav.losslessFormatBadge == "WAV")
    #expect(flac.losslessFormatBadge == "FLAC")
    #expect(wav.lowMP3Bitrate == nil)
    #expect(low.lowMP3Bitrate == 192)
    #expect(high.lowMP3Bitrate == nil && high.losslessFormatBadge == nil)
    #expect(aac.lowMP3Bitrate == nil && aac.losslessFormatBadge == nil)
}

@Test func registrationIdentifiesALACBeforeIndexingAndTracksReplacements() async throws {
    try await withTestDirectory { root in
        let url = root.appending(path: "Fixture.m4a")
        try writeTone(to: url, sampleRate: 48_000, amplitude: 0.125, formatID: kAudioFormatAppleLossless)
        let library = try BeatLibrary(ssdRoot: root)
        try await library.registerFiles([url])
        let track = try #require(try await library.track(atPath: url.path))
        #expect(track.losslessFormatBadge == "ALAC")
        #expect(track.analysisMode == nil)
        let alac = try await library.preview(for: track)
        #expect(alac.metadata.format == .alac)
        #expect(alac.metadata.bitDepth == 24)

        try writeTone(to: url, sampleRate: 48_000, amplitude: 0.25, formatID: kAudioFormatMPEG4AAC)
        try await library.registerFiles([url])
        let replacement = try #require(try await library.track(atPath: url.path))
        #expect(replacement.id == track.id)
        #expect(replacement.fileVersion != track.fileVersion)
        #expect(replacement.losslessFormatBadge == nil)
        let aac = try await library.preview(for: replacement)
        #expect(aac.metadata.format == .aac)
        #expect(aac.metadata.bitDepth == nil)
        #expect(aac.metadata.bitrateKbps != nil)
    }
}

@Test func pausedScrubAndPendingAutoplayKeepTheChosenPosition() async throws {
    try await withTestDirectory { root in
        let url = root.appending(path: "Fixture.wav")
        try writeTone(to: url, sampleRate: 48_000, amplitude: 0.125)
        await MainActor.run {
            let audition = BeatAudition()
            audition.volume = 0.42
            audition.isMuted = true
            audition.autoGain = true
            audition.prepare(url)
            audition.play()
            #expect(audition.isWaitingForLoudness && !audition.isPlaying)

            audition.seek(to: 1.25)
            audition.togglePlayback()
            audition.finishLoudness(gainDB: 7)
            #expect(!audition.isWaitingForLoudness && !audition.isPlaying)
            #expect(audition.currentTime == 1.25)
            audition.seek(to: -5)
            #expect(audition.currentTime == 0)
            audition.seek(to: 5)
            #expect(audition.currentTime == 2)

            audition.close()
            #expect(!audition.isReady && audition.currentTime == 0)
            #expect(audition.volume == 0.42 && audition.isMuted && audition.autoGain)
        }
    }
}

private func writeTone(to url: URL, sampleRate: Double, amplitude: Double,
                       formatID: AudioFormatID = kAudioFormatLinearPCM) throws {
    let format = try #require(AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: sampleRate,
                                           channels: 1, interleaved: true))
    var settings = format.settings
    if formatID == kAudioFormatLinearPCM {
        settings[AVLinearPCMBitDepthKey] = 24
        settings[AVLinearPCMIsFloatKey] = false
    } else {
        settings = [AVFormatIDKey: formatID, AVSampleRateKey: sampleRate,
                    AVNumberOfChannelsKey: 1, AVEncoderBitDepthHintKey: 24]
    }
    let file = try AVAudioFile(forWriting: url, settings: settings,
                               commonFormat: .pcmFormatFloat32, interleaved: true)
    let buffer = try #require(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: UInt32(sampleRate * 2)))
    buffer.frameLength = buffer.frameCapacity
    let samples = try #require(buffer.floatChannelData?.pointee)
    for frame in 0..<Int(buffer.frameLength) {
        samples[frame] = Float(amplitude * sin(2 * .pi * 1000 * Double(frame) / sampleRate))
    }
    try file.write(from: buffer)
}
