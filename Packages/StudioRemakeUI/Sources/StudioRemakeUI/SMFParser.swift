import Foundation

public struct SMFNote: Equatable, Sendable {
    public let trackIndex: Int
    /// MIDI channel, zero-based.
    public let channel: UInt8
    public let pitch: UInt8
    public let velocity: UInt8
    public let program: UInt8
    public let startSeconds: TimeInterval
    public let durationSeconds: TimeInterval
}

public struct SMFSequence: Equatable, Sendable {
    public let notes: [SMFNote]
    public let durationSeconds: TimeInterval
}

public enum SMFParser {
    public enum ParseError: LocalizedError, Equatable, Sendable {
        case invalidHeader, invalidDivision, truncated, invalidVariableLength, invalidEvent

        public var errorDescription: String? {
            switch self {
            case .invalidHeader: "Некорректный заголовок MIDI-файла."
            case .invalidDivision: "Некорректная шкала времени MIDI."
            case .truncated: "MIDI-файл обрывается до конца блока."
            case .invalidVariableLength, .invalidEvent: "Некорректное событие в MIDI-файле."
            }
        }
    }

    /// SMF formats 0 and 1 share a timeline. Format 2 patterns play in file order.
    public static func parse(_ data: Data) throws -> SMFSequence {
        var file = Cursor(Array(data))
        guard try file.integer(byteCount: 4) == 0x4D546864 else { throw ParseError.invalidHeader }
        var header = try file.take(Int(try file.integer(byteCount: 4)))
        guard header.remaining >= 6 else { throw ParseError.invalidHeader }
        let format = try header.integer(byteCount: 2)
        let trackCount = Int(try header.integer(byteCount: 2))
        guard format <= 2, trackCount > 0, format != 0 || trackCount == 1 else { throw ParseError.invalidHeader }
        let division = try Division(UInt16(header.integer(byteCount: 2)))

        var tracks: [Track] = []
        while tracks.count < trackCount {
            try Task.checkCancellation()
            let type = try file.integer(byteCount: 4)
            let length = Int(try file.integer(byteCount: 4))
            let chunk = try file.take(length)
            if type == 0x4D54726B { tracks.append(try readTrack(chunk)) }
        }

        let sharedMap = format == 2 ? nil : TempoMap(division, changes: tracks.flatMap(\.tempos))
        var notes: [SMFNote] = []
        var duration = 0.0
        for (index, track) in tracks.enumerated() {
            try Task.checkCancellation()
            let map = sharedMap ?? TempoMap(division, changes: track.tempos)
            let offset = format == 2 ? duration : 0
            for note in track.notes {
                let start = map.seconds(at: note.start)
                let end = map.seconds(at: note.end ?? track.end)
                notes.append(SMFNote(trackIndex: index, channel: note.channel, pitch: note.pitch,
                                     velocity: note.velocity, program: note.program,
                                     startSeconds: offset + start, durationSeconds: end - start))
            }
            duration = max(duration, offset + map.seconds(at: track.end))
        }
        return SMFSequence(notes: notes.sorted { $0.startSeconds < $1.startSeconds }, durationSeconds: duration)
    }

    private struct Track {
        var notes: [TickNote] = []
        var tempos: [TempoChange] = []
        var end: Int64 = 0
    }

    private struct TickNote {
        let start: Int64
        let channel: UInt8
        let pitch: UInt8
        let velocity: UInt8
        let program: UInt8
        var end: Int64?
        var nextOpenIndex: Int?
    }

    private struct TempoChange {
        let tick: Int64
        let microsecondsPerQuarter: UInt32
    }

    private static func readTrack(_ chunk: Cursor) throws -> Track {
        var cursor = chunk
        var track = Track()
        var runningStatus: UInt8?
        var programs = [UInt8](repeating: 0, count: 16)
        var openNotes: [UInt16: (first: Int, last: Int)] = [:]

        events: while cursor.remaining > 0 {
            try Task.checkCancellation()
            track.end += Int64(try cursor.variableLength())
            let first = try cursor.byte()
            let status: UInt8
            if first < 0x80 {
                guard let runningStatus else { throw ParseError.invalidEvent }
                status = runningStatus
            } else {
                status = first
            }

            switch status {
            case 0x80...0xEF:
                runningStatus = status
                let kind = status & 0xF0
                let channel = status & 0x0F
                let a = first < 0x80 ? first : try cursor.dataByte()
                if kind == 0xC0 { programs[Int(channel)] = a }
                if kind == 0xC0 || kind == 0xD0 { continue }
                let b = try cursor.dataByte()
                let key = UInt16(channel) << 8 | UInt16(a)
                if kind == 0x90 && b > 0 {
                    let index = track.notes.count
                    if let queue = openNotes[key] {
                        track.notes[queue.last].nextOpenIndex = index
                        openNotes[key] = (queue.first, index)
                    } else {
                        openNotes[key] = (index, index)
                    }
                    track.notes.append(TickNote(start: track.end, channel: channel, pitch: a,
                                                velocity: b, program: programs[Int(channel)]))
                } else if (kind == 0x80 || kind == 0x90), let queue = openNotes[key] {
                    track.notes[queue.first].end = track.end
                    openNotes[key] = track.notes[queue.first].nextOpenIndex.map { ($0, queue.last) }
                }

            case 0xFF:
                runningStatus = nil
                let metaType = try cursor.byte()
                var payload = try cursor.take(try cursor.variableLength())
                switch metaType {
                case 0x2F:
                    guard payload.remaining == 0 else { throw ParseError.invalidEvent }
                    break events
                case 0x51:
                    guard payload.remaining == 3 else { throw ParseError.invalidEvent }
                    let tempo = try payload.integer(byteCount: 3)
                    guard tempo > 0 else { throw ParseError.invalidEvent }
                    track.tempos.append(TempoChange(tick: track.end, microsecondsPerQuarter: tempo))
                default: break
                }

            case 0xF0, 0xF7:
                runningStatus = nil
                _ = try cursor.take(try cursor.variableLength())

            default:
                throw ParseError.invalidEvent
            }
        }
        return track
    }

    private enum Division {
        case ticksPerQuarter(Int)
        case secondsPerTick(Double)

        init(_ value: UInt16) throws {
            if value & 0x8000 == 0 {
                guard value > 0 else { throw ParseError.invalidDivision }
                self = .ticksPerQuarter(Int(value))
            } else {
                let ticksPerFrame = Double(value & 0x00FF)
                guard ticksPerFrame > 0 else { throw ParseError.invalidDivision }
                let framesPerSecond: Double
                switch Int8(bitPattern: UInt8(value >> 8)) {
                case -24: framesPerSecond = 24
                case -25: framesPerSecond = 25
                case -29: framesPerSecond = 30_000.0 / 1_001.0
                case -30: framesPerSecond = 30
                default: throw ParseError.invalidDivision
                }
                self = .secondsPerTick(1 / (framesPerSecond * ticksPerFrame))
            }
        }
    }

    private struct TempoMap {
        struct Segment {
            let tick: Int64
            let seconds: Double
            let secondsPerTick: Double

            func seconds(at target: Int64) -> Double {
                seconds + Double(target - tick) * secondsPerTick
            }
        }

        private let segments: [Segment]

        init(_ division: Division, changes: [TempoChange]) {
            switch division {
            case .secondsPerTick(let seconds):
                segments = [Segment(tick: 0, seconds: 0, secondsPerTick: seconds)]
            case .ticksPerQuarter(let ticks):
                let microsPerTickDenominator = 1_000_000 * Double(ticks)
                var current = Segment(tick: 0, seconds: 0, secondsPerTick: 0.5 / Double(ticks))
                var timeline = [current]
                for change in changes.sorted(by: { $0.tick < $1.tick }) {
                    current = Segment(tick: change.tick, seconds: current.seconds(at: change.tick),
                                      secondsPerTick: Double(change.microsecondsPerQuarter) / microsPerTickDenominator)
                    timeline.append(current)
                }
                segments = timeline
            }
        }

        func seconds(at tick: Int64) -> Double {
            var low = 0
            var high = segments.count
            while low + 1 < high {
                let middle = low + (high - low) / 2
                if segments[middle].tick <= tick { low = middle } else { high = middle }
            }
            return segments[low].seconds(at: tick)
        }
    }

    private struct Cursor {
        private let bytes: [UInt8]
        private var position: Int
        private let end: Int

        var remaining: Int { end - position }

        init(_ bytes: [UInt8], range: Range<Int>? = nil) {
            self.bytes = bytes
            position = range?.lowerBound ?? 0
            end = range?.upperBound ?? bytes.count
        }

        mutating func take(_ count: Int) throws -> Cursor {
            guard count <= remaining else { throw ParseError.truncated }
            let start = position
            position += count
            return Cursor(bytes, range: start..<position)
        }

        mutating func byte() throws -> UInt8 {
            guard remaining > 0 else { throw ParseError.truncated }
            defer { position += 1 }
            return bytes[position]
        }

        mutating func dataByte() throws -> UInt8 {
            let value = try byte()
            guard value < 0x80 else { throw ParseError.invalidEvent }
            return value
        }

        mutating func integer(byteCount: Int) throws -> UInt32 {
            var value: UInt32 = 0
            for _ in 0..<byteCount { value = (value << 8) | UInt32(try byte()) }
            return value
        }

        mutating func variableLength() throws -> Int {
            var value = 0
            for _ in 0..<4 {
                let next = try byte()
                value = (value << 7) | Int(next & 0x7F)
                if next < 0x80 { return value }
            }
            throw ParseError.invalidVariableLength
        }
    }
}
