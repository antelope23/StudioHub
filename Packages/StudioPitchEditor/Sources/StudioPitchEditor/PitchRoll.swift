import AppKit
import StudioQuickHelp
import SwiftUI

enum PitchEditorColors {
    static let panel = Color(red: 0.115, green: 0.133, blue: 0.151)
    static let grid = Color(red: 0.064, green: 0.081, blue: 0.097)
    static let whiteKey = Color(red: 0.192, green: 0.216, blue: 0.239)
    static let blackKey = Color(red: 0.098, green: 0.116, blue: 0.135)
    static let text = Color(red: 0.92, green: 0.95, blue: 0.97)
    static let secondary = Color(red: 0.64, green: 0.70, blue: 0.74)
    static let accent = Color(red: 0.37, green: 0.88, blue: 0.77)
    static let trace = Color(red: 1, green: 0.79, blue: 0.52)
}

@MainActor
struct PitchRoll: View {
    private static let keyboardWidth: CGFloat = 58
    private static let rulerHeight: CGFloat = 31
    private static let rowHeight: CGFloat = 25
    private static let leftMargin: CGFloat = 12
    private static let coordinateSpace = "pitch-roll-grid"

    let session: PitchEditorSession
    let pointsPerSecond: CGFloat
    let audition: (UUID) -> Void

    @State private var scroll = ScrollPosition()
    @State private var offset = CGPoint.zero
    @State private var positioned = false
    @State private var drag: NoteDrag?
    @State private var hovered: UUID?

    private struct NoteDrag {
        enum Kind { case pitch, boundary(NoteBoundary) }
        let id: UUID
        let kind: Kind
        let initial: Double
    }

    var body: some View {
        GeometryReader { geometry in
            let width = max(1, geometry.size.width - Self.keyboardWidth)
            let height = max(1, geometry.size.height - Self.rulerHeight)
            let viewport = CGRect(origin: offset, size: CGSize(width: width, height: height))
            let notes = session.notes
            let visible = visibleIndices(in: notes, viewport: viewport)
            VStack(spacing: 0) {
                HStack(spacing: 0) {
                    Image(systemName: "pianokeys")
                        .font(.system(size: 16))
                        .foregroundStyle(PitchEditorColors.secondary)
                        .frame(width: Self.keyboardWidth, height: Self.rulerHeight)
                        .accessibilityHidden(true)
                    ruler(viewport: viewport)
                        .frame(height: Self.rulerHeight)
                        .quickHelp("Показывает время от начала дубля.", "Сверяйте атаку фразы с исходной позицией в Logic.")
                }
                .background(PitchEditorColors.panel)
                HStack(spacing: 0) {
                    keyboard()
                        .frame(width: Self.keyboardWidth, height: height)
                        .quickHelp("Показывает высоту нот на сетке.", "Сверяйте целевую ноту с тональностью бита.")
                        .accessibilityHidden(true)
                    ScrollView([.horizontal, .vertical]) {
                        ZStack(alignment: .topLeading) {
                            Rectangle().fill(PitchEditorColors.grid)
                                .contentShape(Rectangle())
                                .onTapGesture { session.selectNote(nil) }
                            grid(viewport: viewport)
                                .frame(width: width, height: height)
                                .offset(x: offset.x, y: offset.y)
                                .allowsHitTesting(false)
                            ForEach(visible, id: \.self) { index in
                                noteTarget(notes[index])
                            }
                            pitchTrace(notes: notes, visible: visible, viewport: viewport)
                                .frame(width: width, height: height)
                                .offset(x: offset.x, y: offset.y)
                                .allowsHitTesting(false)
                                .zIndex(3)
                        }
                        .frame(width: max(width, x(session.duration) + 120), height: 128 * Self.rowHeight, alignment: .topLeading)
                        .coordinateSpace(.named(Self.coordinateSpace))
                    }
                    .scrollPosition($scroll)
                    .onScrollGeometryChange(for: CGPoint.self) { info in
                        CGPoint(
                            x: max(0, info.contentOffset.x + info.contentInsets.leading),
                            y: max(0, info.contentOffset.y + info.contentInsets.top)
                        )
                    } action: { _, newOffset in
                        offset = newOffset
                    }
                    .overlay {
                        if notes.isEmpty {
                            Text("No voiced notes detected")
                                .font(.callout)
                                .foregroundStyle(PitchEditorColors.secondary)
                                .padding(10)
                                .background(PitchEditorColors.panel, in: RoundedRectangle(cornerRadius: 6))
                                .allowsHitTesting(false)
                        }
                    }
                }
            }
            .task {
                guard !positioned else { return }
                positioned = true
                let pitches = notes.map { session.centerPitch(of: $0) }
                let middle = ((pitches.min() ?? 60) + (pitches.max() ?? 60)) / 2
                let center = session.selectedNote.map { session.centerPitch(of: $0) } ?? middle
                let origin = min(128 * Self.rowHeight - height, y(center) - height / 2)
                scroll.scrollTo(x: 0, y: max(0, origin))
            }
        }
        .onExitCommand { cancelDrag() }
        .onDisappear { cancelDrag() }
        .accessibilityLabel("Vocal piano roll")
    }

    private func visibleIndices(in notes: [VocalNoteBlock], viewport: CGRect) -> [Int] {
        let first = notes.firstIndexAfter { x($0.endTime) < viewport.minX - 30 }
        let last = notes.firstIndexAfter { x($0.startTime) < viewport.maxX + 30 }
        var indices = Array(first..<max(first, last))
        if let id = drag?.id, let index = session.document.noteIndices[id], !indices.contains(index) {
            indices.append(index)
        }
        return indices
    }

    private func keyboard() -> some View {
        Canvas { context, size in
            for row in rows(from: offset.y, height: size.height) {
                let midi = 127 - row
                let key = session.key
                let black = isBlackKey(midi)
                let inKey = key.scale != .chromatic && key.contains(midi)
                let tonic = inKey && key.tonic == PitchKey.pitchClass(midi)
                let top = CGFloat(row) * Self.rowHeight - offset.y
                let entire = CGRect(x: 0, y: top, width: size.width, height: Self.rowHeight - 1)
                context.fill(Path(entire), with: .color(PitchEditorColors.whiteKey))
                let face = CGRect(
                    x: 0, y: top, width: black ? size.width - 10 : size.width, height: Self.rowHeight - 1
                )
                if black { context.fill(Path(face), with: .color(PitchEditorColors.blackKey)) }
                if inKey {
                    context.fill(Path(face), with: .color(PitchEditorColors.accent.opacity(tonic ? 0.26 : 0.13)))
                }
                let text = Text(PitchKey.noteName(midi))
                    .font(.system(size: 10, weight: tonic ? .bold : .medium, design: .monospaced))
                    .foregroundStyle(tonic ? PitchEditorColors.accent : PitchEditorColors.text)
                context.draw(text, at: CGPoint(x: 10, y: top + Self.rowHeight / 2), anchor: .leading)
            }
        }
        .background(PitchEditorColors.grid)
        .clipped()
    }

    private func grid(viewport: CGRect) -> some View {
        Canvas { context, size in
            for row in rows(from: viewport.minY, height: size.height) {
                let midi = 127 - row
                let top = CGFloat(row) * Self.rowHeight - viewport.minY
                if isBlackKey(midi) {
                    let rowRect = CGRect(x: 0, y: top, width: size.width, height: Self.rowHeight)
                    context.fill(Path(rowRect), with: .color(.black.opacity(0.16)))
                }
                let opacity = midi.isMultiple(of: 12) ? 0.21 : 0.085
                context.stroke(line(from: CGPoint(x: 0, y: top), to: CGPoint(x: size.width, y: top)),
                               with: .color(PitchEditorColors.secondary.opacity(opacity)), lineWidth: 1)
            }
            for tick in ticks(viewport: viewport) {
                let column = x(Double(tick) / 4) - viewport.minX
                context.stroke(line(from: CGPoint(x: column, y: 0), to: CGPoint(x: column, y: size.height)),
                               with: .color(PitchEditorColors.secondary.opacity(tick.isMultiple(of: 4) ? 0.22 : 0.07)),
                               lineWidth: 1)
            }
            let end = x(session.duration) - viewport.minX
            if (0...size.width).contains(end) {
                context.stroke(line(from: CGPoint(x: end, y: 0), to: CGPoint(x: end, y: size.height)),
                               with: .color(PitchEditorColors.secondary.opacity(0.4)), lineWidth: 1)
            }
        }
        .accessibilityHidden(true)
    }

    private func ruler(viewport: CGRect) -> some View {
        Canvas { context, size in
            for tick in ticks(viewport: viewport) {
                let column = x(Double(tick) / 4) - viewport.minX
                let major = tick.isMultiple(of: 4)
                let length: CGFloat = major ? 8 : 4
                context.stroke(line(from: CGPoint(x: column, y: size.height - length),
                                    to: CGPoint(x: column, y: size.height)),
                               with: .color(PitchEditorColors.secondary.opacity(major ? 0.7 : 0.35)), lineWidth: 1)
                if major {
                    let text = Text(timeLabel(seconds: tick / 4))
                        .font(.system(size: 11, weight: .medium, design: .monospaced))
                        .foregroundStyle(PitchEditorColors.secondary)
                    context.draw(text, at: CGPoint(x: column + 5, y: 12), anchor: .leading)
                }
            }
        }
        .clipped()
        .accessibilityHidden(true)
    }

    private func pitchTrace(notes: [VocalNoteBlock], visible: [Int], viewport: CGRect) -> some View {
        Canvas { context, _ in
            let analysis = session.document.analysis
            for index in visible {
                let origin = session.document.origins[index]
                let note = notes[index]
                let timeRatio = note.duration / origin.note.duration
                let sourceToView = pointsPerSecond * timeRatio
                let firstX = x(note.startTime) - viewport.minX
                let range = origin.frameIndices
                let first = analysis.frames[range].firstIndexAfter {
                    firstX + ($0.time - origin.note.startTime) * sourceToView < 0
                }
                let last = analysis.frames[range].firstIndexAfter {
                    firstX + ($0.time - origin.note.startTime) * sourceToView <= viewport.width
                }
                let lower = max(range.lowerBound, first - 1)
                let upper = min(range.upperBound, last + 1)
                var path = Path()
                for frameIndex in lower..<upper {
                    let frame = analysis.frames[frameIndex]
                    let column = firstX + (frame.time - origin.note.startTime) * sourceToView
                    let pitch = frame.midiPitch + origin.shift(for: frame, edited: note)
                    let point = CGPoint(x: column, y: y(pitch) - viewport.minY)
                    if frameIndex == lower { path.move(to: point) } else { path.addLine(to: point) }
                    if upper == lower + 1 {
                        let dot = CGRect(x: point.x - 1.5, y: point.y - 1.5, width: 3, height: 3)
                        context.fill(Path(ellipseIn: dot), with: .color(PitchEditorColors.trace))
                    }
                }
                context.stroke(path, with: .color(PitchEditorColors.grid.opacity(0.8)),
                               style: StrokeStyle(lineWidth: 3, lineCap: .round, lineJoin: .round))
                context.stroke(path, with: .color(PitchEditorColors.trace),
                               style: StrokeStyle(lineWidth: 1.4, lineCap: .round, lineJoin: .round))
            }
        }
        .accessibilityHidden(true)
    }

    private func noteTarget(_ note: VocalNoteBlock) -> some View {
        let selected = note.id == session.selectedNoteID
        let isHovering = note.id == hovered
        let pitch = session.centerPitch(of: note)
        let name = PitchKey.noteName(Int(min(127, max(0, pitch.rounded()))))
        let width = max(5, note.duration * pointsPerSecond)
        let height = Self.rowHeight - 4
        let handle = handleWidth(of: width)
        let outline = selected ? PitchEditorColors.accent : PitchEditorColors.accent.opacity(isHovering ? 0.85 : 0.36)
        return ZStack(alignment: .topLeading) {
            RoundedRectangle(cornerRadius: 4)
                .fill(PitchEditorColors.accent.opacity(selected ? 0.36 : 0.18))
                .overlay { RoundedRectangle(cornerRadius: 4).strokeBorder(outline, lineWidth: selected ? 1.5 : 1) }
            if width > 42 {
                Text(name)
                    .font(.system(size: 9, weight: .semibold, design: .monospaced))
                    .foregroundStyle(PitchEditorColors.text)
                    .padding(.leading, 9)
                    .padding(.top, 1)
            }
            if handle > 0, (selected || isHovering), !note.isLocked {
                HStack {
                    Capsule().frame(width: 2, height: 9)
                    Spacer(minLength: 0)
                    Capsule().frame(width: 2, height: 9)
                }
                .foregroundStyle(outline)
                .padding(.horizontal, 4)
                .frame(height: height)
            }
            if note.isLocked, width >= 23 {
                Image(systemName: "lock.fill")
                    .font(.system(size: 9))
                    .foregroundStyle(PitchEditorColors.text)
                    .padding(4)
                    .frame(maxWidth: .infinity, alignment: .trailing)
            }
        }
        .frame(width: width, height: height)
        .contentShape(Rectangle())
        .onHover { over in
            if over { hovered = note.id } else if hovered == note.id { hovered = nil }
        }
        .onTapGesture {
            session.selectNote(note.id)
            audition(note.id)
        }
        .gesture(DragGesture(minimumDistance: 2, coordinateSpace: .named(Self.coordinateSpace))
            .onChanged { value in dragNote(note, width: width, value: value) }
            .onEnded { _ in
                if drag?.id == note.id {
                    session.endEdit()
                    drag = nil
                }
            }
        )
        .offset(x: x(note.startTime), y: y(pitch) - height / 2)
        .zIndex(selected ? 2 : 1)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("\(name), \(note.startTime.formatted(.number.precision(.fractionLength(2)))) seconds")
        .accessibilityValue(note.isLocked ? "Locked" : "\(Int(((pitch - pitch.rounded()) * 100).rounded())) cents")
        .accessibilityAddTraits(selected ? [.isButton, .isSelected] : .isButton)
        .accessibilityAction {
            session.selectNote(note.id)
            audition(note.id)
        }
        .accessibilityAdjustableAction { direction in
            guard !note.isLocked else { return }
            switch direction {
            case .increment: session.setPitch(of: note.id, to: pitch + 1)
            case .decrement: session.setPitch(of: note.id, to: pitch - 1)
            @unknown default: return
            }
            audition(note.id)
        }
        .quickHelp("Перетаскивание меняет высоту или длительность ноты.",
                   "Удерживайте Option для плавной подстройки. Потяните за край для коррекции длины.")
    }

    private func dragNote(_ note: VocalNoteBlock, width: CGFloat, value: DragGesture.Value) {
        guard !note.isLocked else { return }
        if drag == nil {
            let hit = value.startLocation.x - x(note.startTime)
            let handle = handleWidth(of: width)
            session.selectNote(note.id)
            session.beginEdit()
            if handle > 0 && hit <= handle {
                drag = NoteDrag(id: note.id, kind: .boundary(.start), initial: note.startTime)
            } else if handle > 0 && hit >= width - handle {
                drag = NoteDrag(id: note.id, kind: .boundary(.end), initial: note.endTime)
            } else {
                drag = NoteDrag(id: note.id, kind: .pitch, initial: session.centerPitch(of: note))
            }
        }
        guard let drag, drag.id == note.id, let index = session.document.noteIndices[note.id] else { return }
        let previous = session.notes[index]
        switch drag.kind {
        case .pitch:
            let displacement = -value.translation.height / Self.rowHeight
            let modifiers = NSApp.currentEvent?.modifierFlags ?? NSEvent.modifierFlags
            let delta = modifiers.contains(.option) ? displacement : displacement.rounded()
            session.setPitch(of: note.id, to: drag.initial + delta)
        case .boundary(let edge):
            session.setBoundary(of: note.id, edge: edge, to: drag.initial + value.translation.width / pointsPerSecond)
        }
        if session.notes[index] != previous { audition(note.id) }
    }

    private func cancelDrag() {
        if drag != nil {
            session.cancelEdit()
            drag = nil
        }
    }

    private func handleWidth(of width: CGFloat) -> CGFloat { width >= 15 ? min(7, width / 4) : 0 }
    private func x(_ seconds: Double) -> CGFloat { Self.leftMargin + seconds * pointsPerSecond }
    private func y(_ pitch: Double) -> CGFloat { (127.5 - pitch) * Self.rowHeight }
    private func isBlackKey(_ note: Int) -> Bool { [1, 3, 6, 8, 10].contains(PitchKey.pitchClass(note)) }

    private func rows(from offset: CGFloat, height: CGFloat) -> Range<Int> {
        let first = min(128, max(0, Int(offset / Self.rowHeight)))
        let last = min(128, max(first, Int(((offset + height) / Self.rowHeight).rounded(.up))))
        return first..<last
    }

    private func ticks(viewport: CGRect) -> Range<Int> {
        let start = max(0, Int(((viewport.minX - Self.leftMargin) * 4 / pointsPerSecond).rounded(.down)))
        let end = max(start, Int(((viewport.maxX - Self.leftMargin) * 4 / pointsPerSecond).rounded(.up)) + 1)
        return start..<end
    }

    private func timeLabel(seconds: Int) -> String {
        "\(seconds / 60):\(String(format: "%02d", seconds % 60))"
    }

    private func line(from: CGPoint, to: CGPoint) -> Path {
        var path = Path()
        path.move(to: from)
        path.addLine(to: to)
        return path
    }
}
