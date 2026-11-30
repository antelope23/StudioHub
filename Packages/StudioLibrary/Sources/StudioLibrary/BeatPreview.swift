import Accelerate
import AudioToolbox
import AVFoundation
import CStudioDSP
import GRDB

public struct BeatPreview: Sendable {
    public let peaks: [Float]
    public let duration: Double
    public let metadata: BeatFileMetadata
    public var integratedLUFS: Double? { levels.integratedLUFS }
    public var autoGainDB: Float? { levels.autoGainDB }
    let levels: BeatPreviewLevels

    static func read(_ url: URL, cachedLevels: BeatPreviewLevels?) throws -> Self {
        let file = try AVAudioFile(forReading: url, commonFormat: .pcmFormatFloat32, interleaved: true)
        let format = file.processingFormat
        let length = file.length
        let channels = Int(format.channelCount)
        guard length > 0, format.sampleRate > 0, channels > 0,
              let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 8_192) else {
            throw CocoaError(.fileReadCorruptFile)
        }
        let duration = Double(length) / format.sampleRate
        var meter = cachedLevels == nil ? BeatPreviewMeter(format: format, duration: duration) : nil
        let framesPerBin = (length - 1) / 360 + 1
        var peaks = [Float](repeating: 0, count: Int((length - 1) / framesPerBin + 1))
        var offset: Int64 = 0
        while offset < length {
            try Task.checkCancellation()
            try file.read(into: buffer, frameCount: AVAudioFrameCount(min(length - offset, Int64(buffer.frameCapacity))))
            guard buffer.frameLength > 0, let samples = buffer.floatChannelData?.pointee else { break }
            if meter?.consume(buffer) == false { meter = nil }
            let count = Int64(buffer.frameLength)
            var frame: Int64 = 0
            while frame < count {
                let bin = (offset + frame) / framesPerBin
                let frames = min(count - frame, (bin + 1) * framesPerBin - offset - frame)
                var peak: Float = 0
                vDSP_maxmgv(samples + Int(frame) * channels, 1, &peak, vDSP_Length(Int(frames) * channels))
                if peak.isFinite { peaks[Int(bin)] = max(peaks[Int(bin)], peak) }
                frame += frames
            }
            offset += count
        }
        guard offset > 0 else { throw CocoaError(.fileReadCorruptFile) }
        let levels = cachedLevels ?? meter?.finish(samplePeak: peaks.max() ?? 0)
            ?? BeatPreviewLevels(integratedLUFS: nil, truePeakDBTP: nil)
        return Self(peaks: peaks, duration: duration, metadata: BeatFileMetadata(file: file), levels: levels)
    }
}

struct BeatPreviewLevels: Decodable, FetchableRecord, Sendable {
    let integratedLUFS: Double?
    let truePeakDBTP: Double?

    var autoGainDB: Float? {
        guard let integratedLUFS, integratedLUFS.isFinite,
              let truePeakDBTP, truePeakDBTP.isFinite else { return nil }
        let gain = min(-14 - integratedLUFS, -1 - truePeakDBTP)
        return Float(min(24, max(-96, gain))) // AVAudioUnitEQ global gain range.
    }
}

private final class BeatPreviewMeter {
    private let meter: OpaquePointer
    private let converter: AVAudioConverter?
    private let converted: AVAudioPCMBuffer?

    init?(format: AVAudioFormat, duration: Double) {
        let layout: StudioDSPMeterLayout
        let channelLayout = format.channelLayout
        switch (format.channelCount, channelLayout?.layoutTag) {
        case (1, _): layout = STUDIO_DSP_METER_MONO
        case (2, _): layout = STUDIO_DSP_METER_STEREO
        case (5, kAudioChannelLayoutTag_WAVE_5_0_A), (5, kAudioChannelLayoutTag_WAVE_5_0_B):
            layout = STUDIO_DSP_METER_5_0
        case (6, kAudioChannelLayoutTag_WAVE_5_1_A), (6, kAudioChannelLayoutTag_WAVE_5_1_B):
            layout = STUDIO_DSP_METER_5_1
        default: return nil
        }
        let rate: UInt32
        switch format.sampleRate {
        case 44_100, 48_000, 88_200, 96_000:
            rate = UInt32(format.sampleRate)
            converter = nil
            converted = nil
        default:
            rate = 48_000
            let target: AVAudioFormat? = if let channelLayout {
                AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: Double(rate),
                              interleaved: true, channelLayout: channelLayout)
            } else {
                AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: Double(rate),
                              channels: format.channelCount, interleaved: true)
            }
            guard let target,
                  let converter = AVAudioConverter(from: format, to: target),
                  let buffer = AVAudioPCMBuffer(pcmFormat: target, frameCapacity: 8_192) else { return nil }
            self.converter = converter
            converted = buffer
        }
        let blocks = Int(min(8 * 60 * 60 * 10, duration * 10 + 1))
        guard let meter = studio_dsp_meter_create(rate, layout, blocks) else { return nil }
        self.meter = meter
    }

    deinit { studio_dsp_meter_destroy(meter) }

    func consume(_ buffer: AVAudioPCMBuffer?) -> Bool {
        guard let converter, let converted else {
            if let buffer { meterPCM(buffer) }
            return true
        }
        var input = buffer
        while true {
            let status = converter.convert(to: converted, error: nil) { _, outStatus in
                if let next = input {
                    input = nil
                    outStatus.pointee = .haveData
                    return next
                }
                outStatus.pointee = buffer == nil ? .endOfStream : .noDataNow
                return nil
            }
            if status == .error { return false }
            meterPCM(converted)
            if status != .haveData { return true }
        }
    }

    private func meterPCM(_ buffer: AVAudioPCMBuffer) {
        guard buffer.frameLength > 0, let samples = buffer.floatChannelData?.pointee else { return }
        studio_dsp_meter_process(meter, samples, Int(buffer.frameLength))
    }

    func finish(samplePeak: Float) -> BeatPreviewLevels? {
        guard consume(nil) else { return nil }
        let loudness = studio_dsp_meter_read_integrated_loudness(meter)
        let peak = max(studio_dsp_meter_read_true_peak(meter, true), 20 * log10(Double(samplePeak)))
        return BeatPreviewLevels(integratedLUFS: loudness.lufs.isFinite && !loudness.history_truncated ? loudness.lufs : nil,
                                 truePeakDBTP: peak.isFinite ? peak : nil)
    }
}

extension BeatLibrary {
    /// Meter the waveform pass once per file version, including tracks indexed before loudness was available.
    public func preview(
        for track: BeatTrack, onCachedGain: (@MainActor @Sendable (Float?) -> Void)? = nil
    ) async throws -> BeatPreview {
        let read = Task.detached(priority: .utility) {
            let url = URL(fileURLWithPath: track.path)
            let version = try BeatFileVersion(at: url)
            let cached: BeatPreviewLevels? = try? await pool.read { db in
                try BeatPreviewLevels.fetchOne(db, sql: """
                    SELECT integratedLUFS, truePeakDBTP FROM beat_preview
                    WHERE trackID = ? AND fileSize = ? AND modifiedAt = ?
                    """, arguments: [track.id, version.size, version.modifiedAt])
            }
            try Task.checkCancellation()
            if let cached, let onCachedGain { await onCachedGain(cached.autoGainDB) }
            let preview = try BeatPreview.read(url, cachedLevels: cached)
            try Task.checkCancellation()
            guard try BeatFileVersion(at: url) == version else {
                throw BeatIndexError.fileChangedDuringAnalysis
            }
            if cached == nil, let id = track.id {
                try? await pool.write { db in
                    guard (try? BeatFileVersion(at: url)) == version else { return }
                    try db.execute(sql: """
                        INSERT INTO beat_preview (trackID, fileSize, modifiedAt, integratedLUFS, truePeakDBTP)
                        SELECT id, ?, ?, ?, ? FROM tracks WHERE id = ? AND path = ? AND fileMissing IS NOT 1
                        ON CONFLICT(trackID) DO UPDATE SET fileSize = excluded.fileSize, modifiedAt = excluded.modifiedAt,
                            integratedLUFS = excluded.integratedLUFS, truePeakDBTP = excluded.truePeakDBTP
                        """, arguments: [version.size, version.modifiedAt, preview.levels.integratedLUFS,
                                         preview.levels.truePeakDBTP, id, track.path])
                }
            }
            return preview
        }
        return try await withTaskCancellationHandler { try await read.value } onCancel: { read.cancel() }
    }
}
