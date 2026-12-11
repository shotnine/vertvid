import AVFoundation
import SwiftUI
import UIKit
import VertVidCore

/// An item picked up from the timeline (touch and hold), and where the trash is.
@MainActor
final class TimelineDragState: ObservableObject {
    @Published var item: Selection?
    @Published var location: CGPoint?
    /// The trash zone, in the "editor" coordinate space.
    @Published var trashFrame: CGRect = .zero
    var overTrash: Bool { location.map { trashFrame.insetBy(dx: -12, dy: -12).contains($0) } ?? false }
}

/// iMovie-style timeline: a fixed playhead in the middle over (top to bottom) video layer lanes, the main video
/// lane with transition buttons at each cut, text lanes and audio lanes.
/// Drag sideways to scrub, swipe down on a clip to split it, pinch to zoom, tap to select, drag yellow handles
/// to trim, drag a selected bar to move it (up/down changes lane), touch and hold to pick anything up
/// (drop on the trash to delete, elsewhere on the video lane to reorder, above it to make a layer).
struct TimelineStrip: View {
    @ObservedObject var project: Project
    @ObservedObject var preview: PreviewModel
    @ObservedObject var dragState: TimelineDragState
    /// Zoom: points per timeline second.
    @Binding var pps: Double
    var onTransition: (Int) -> Void
    var onMessage: (String) -> Void

    @State private var scrubFrom: Double?
    @State private var gestureMode: GestureMode = .undecided
    @State private var pinchFrom: Double?
    @State private var drag: BarDrag?
    @State private var stripFrame: CGRect = .zero

    private enum GestureMode { case undecided, scrub, swipe }

    private let rulerHeight: CGFloat = 18
    private let rowHeight: CGFloat = 56
    private let layerHeight: CGFloat = 38
    private let laneHeight: CGFloat = 26
    private let gap: CGFloat = 4
    static let minPPS = 4.0, maxPPS = 600.0
    static let maxLanes = 6

    /// Values captured when a handle or bar drag begins.
    private struct BarDrag {
        var a = 0.0, b = 0.0, c = 0.0, time = 0.0, lane = 0
    }

    // MARK: Lane geometry

    private var layerLanes: Int { project.edit.overlays.isEmpty ? 0 : (project.edit.overlays.map(\.lane).max() ?? 0) + 1 }
    private var textLanes: Int { project.edit.texts.isEmpty ? 0 : (project.edit.texts.map(\.lane).max() ?? 0) + 1 }
    private var audioLanes: Int { project.edit.audio.isEmpty ? 0 : (project.edit.audio.map(\.lane).max() ?? 0) + 1 }
    /// While a main clip is picked up, leave room above it to drop it as a layer.
    private var dropRoom: CGFloat { (dragState.item.map { if case .clip = $0 { return true } else { return false } } ?? false) && layerLanes == 0 ? layerHeight + gap : 0 }

    private var layersTop: CGFloat { rulerHeight + 6 }
    private var videoY: CGFloat { layersTop + CGFloat(layerLanes) * (layerHeight + gap) + dropRoom }
    private var textTop: CGFloat { videoY + rowHeight + gap }
    private var audioTop: CGFloat { textTop + CGFloat(textLanes) * (laneHeight + gap) }
    private var height: CGFloat { audioTop + CGFloat(audioLanes) * (laneHeight + gap) + 6 }

    private func layerY(_ lane: Int) -> CGFloat { layersTop + CGFloat(layerLanes - 1 - lane) * (layerHeight + gap) }
    private func textY(_ lane: Int) -> CGFloat { textTop + CGFloat(lane) * (laneHeight + gap) }
    private func audioY(_ lane: Int) -> CGFloat { audioTop + CGFloat(lane) * (laneHeight + gap) }

    var body: some View {
        GeometryReader { geo in
            let width = geo.size.width
            let mid = width / 2
            let time = preview.time
            let x: (Double) -> Double = { mid + ($0 - time) * pps }

            ZStack(alignment: .topLeading) {
                Color(.systemBackground).contentShape(Rectangle())
                    .onTapGesture { project.selection = nil }

                ruler(width: width, mid: mid, time: time)
                if dropRoom > 0 {
                    RoundedRectangle(cornerRadius: 6)
                        .strokeBorder(Color.accentColor, style: StrokeStyle(lineWidth: 1.5, dash: [5, 4]))
                        .overlay(Text("Drop here for a layer").font(.caption2).foregroundStyle(Color.accentColor))
                        .frame(width: width - 16, height: layerHeight)
                        .offset(x: 8, y: layersTop)
                }
                layerLanesView(width: width, x: x)
                videoLane(width: width, x: x)
                textLanesView(width: width, x: x)
                audioLanesView(width: width, x: x)

                // Playhead.
                Rectangle()
                    .fill(Color.white)
                    .frame(width: 2, height: height - rulerHeight + 4)
                    .shadow(color: .black.opacity(0.6), radius: 1.5)
                    .offset(x: mid - 1, y: rulerHeight - 4)
                    .allowsHitTesting(false)
            }
            .frame(width: width, height: geo.size.height, alignment: .topLeading)
            .clipped()
            .contentShape(Rectangle())
            .gesture(scrubGesture(total: project.edit.totalDuration, mid: mid))
            .simultaneousGesture(
                MagnifyGesture()
                    .onChanged { v in
                        if pinchFrom == nil { pinchFrom = pps }
                        pps = min(max(pinchFrom! * v.magnification, Self.minPPS), Self.maxPPS)
                    }
                    .onEnded { _ in pinchFrom = nil }
            )
            .onAppear { stripFrame = geo.frame(in: .named("editor")) }
            .onChange(of: geo.frame(in: .named("editor"))) { _, f in stripFrame = f }
        }
        .frame(height: height)
        .animation(.easeOut(duration: 0.15), value: dropRoom)
    }

    // MARK: Main video lane

    @ViewBuilder
    private func videoLane(width: Double, x: @escaping (Double) -> Double) -> some View {
        let clips = project.edit.clips
        let places = project.edit.placements
        ForEach(Array(clips.enumerated()), id: \.element.id) { i, clip in
            let pl = places[i]
            let left = x(pl.visibleStart)
            let w = max((pl.visibleEnd - pl.visibleStart) * pps, 2)
            if left + w > -40, left < width + 40 {
                let selected = project.selection == .clip(clip.id)
                ClipFilm(clip: clip, width: w, height: rowHeight, pps: pps, timeOffset: pl.overlapIn / 2,
                         visible: (-left - 20)...(width - left + 20), selected: selected)
                    .frame(width: w, height: rowHeight)
                    .opacity(dragState.item == .clip(clip.id) ? 0.35 : 1)
                    .contentShape(Rectangle())
                    .onTapGesture { select(.clip(clip.id), from: pl.start, length: pl.length) }
                    .simultaneousGesture(pickUp(.clip(clip.id)))
                    .overlay(alignment: .leading) {
                        if selected { handle(height: rowHeight) { trimClip(i, left: true, dx: $0) } end: { trimClipEnded(i, left: true) } }
                    }
                    .overlay(alignment: .trailing) {
                        if selected { handle(height: rowHeight) { trimClip(i, left: false, dx: $0) } end: { trimClipEnded(i, left: false) } }
                    }
                    .offset(x: left, y: videoY)
            }
        }
        // Transition buttons at each cut.
        ForEach(Array(clips.enumerated().dropLast()), id: \.element.id) { i, clip in
            let cx = x(places[i].visibleEnd)
            if cx > -20, cx < width + 20 {
                let on = clip.transition.kind != .none
                Button { onTransition(i) } label: {
                    Image(systemName: on ? "square.split.2x1.fill" : "square.split.2x1")
                        .font(.system(size: 11, weight: .bold))
                        .foregroundStyle(on ? Color.white : Color.black)
                        .frame(width: 22, height: 22)
                        .background(on ? Color.accentColor : Color.white, in: RoundedRectangle(cornerRadius: 5))
                        .overlay(RoundedRectangle(cornerRadius: 5).strokeBorder(Color.black.opacity(0.4), lineWidth: 1))
                }
                .buttonStyle(.plain)
                .offset(x: cx - 11, y: videoY + rowHeight / 2 - 11)
                .accessibilityLabel("Transition")
            }
        }
    }

    // MARK: Layer, text and audio lanes

    @ViewBuilder
    private func layerLanesView(width: Double, x: @escaping (Double) -> Double) -> some View {
        ForEach(Array(project.edit.overlays.enumerated()), id: \.element.id) { i, clip in
            let left = x(clip.at)
            let w = max(clip.timelineDuration * pps, 6)
            if left + w > -40, left < width + 40 {
                let selected = project.selection == .overlay(clip.id)
                ClipFilm(clip: clip, width: w, height: layerHeight, pps: pps, timeOffset: 0,
                         visible: (-left - 20)...(width - left + 20), selected: selected)
                    .frame(width: w, height: layerHeight)
                    .overlay(alignment: .topTrailing) {
                        Image(systemName: "square.2.layers.3d.top.filled").font(.system(size: 9, weight: .bold))
                            .foregroundStyle(.white).padding(3).background(.black.opacity(0.5), in: Circle()).padding(3)
                            .allowsHitTesting(false)
                    }
                    .opacity(dragState.item == .overlay(clip.id) ? 0.35 : 1)
                    .contentShape(Rectangle())
                    .onTapGesture { select(.overlay(clip.id), from: clip.at, length: clip.timelineDuration) }
                    .highPriorityGesture(moveGesture { moveOverlay(i, $0) }, including: selected ? .all : .subviews)
                    .simultaneousGesture(pickUp(.overlay(clip.id)))
                    .overlay(alignment: .leading) {
                        if selected { handle(height: layerHeight) { trimOverlay(i, left: true, dx: $0) } end: { endDrag() } }
                    }
                    .overlay(alignment: .trailing) {
                        if selected { handle(height: layerHeight) { trimOverlay(i, left: false, dx: $0) } end: { endDrag() } }
                    }
                    .offset(x: left, y: layerY(clip.lane))
            }
        }
    }

    @ViewBuilder
    private func textLanesView(width: Double, x: @escaping (Double) -> Double) -> some View {
        ForEach(Array(project.edit.texts.enumerated()), id: \.element.id) { i, item in
            let left = x(item.start)
            let w = max(item.length * pps, 6)
            if left + w > -40, left < width + 40 {
                let selected = project.selection == .text(item.id)
                LaneBar(title: item.text.replacingOccurrences(of: "\n", with: " "), icon: "textformat",
                        color: .purple, width: w, height: laneHeight, selected: selected)
                    .opacity(dragState.item == .text(item.id) ? 0.35 : 1)
                    .onTapGesture { select(.text(item.id), from: item.start, length: item.length) }
                    .highPriorityGesture(moveGesture { moveText(i, $0) }, including: selected ? .all : .subviews)
                    .simultaneousGesture(pickUp(.text(item.id)))
                    .overlay(alignment: .leading) {
                        if selected { handle(height: laneHeight) { trimText(i, left: true, dx: $0) } end: { endDrag() } }
                    }
                    .overlay(alignment: .trailing) {
                        if selected { handle(height: laneHeight) { trimText(i, left: false, dx: $0) } end: { endDrag() } }
                    }
                    .offset(x: left, y: textY(item.lane))
            }
        }
    }

    @ViewBuilder
    private func audioLanesView(width: Double, x: @escaping (Double) -> Double) -> some View {
        ForEach(Array(project.edit.audio.enumerated()), id: \.element.id) { i, item in
            let left = x(item.start)
            let w = max(item.length * pps, 6)
            if left + w > -40, left < width + 40 {
                let selected = project.selection == .audio(item.id)
                LaneBar(title: item.name, icon: item.kind.icon, color: item.kind == .voice ? .orange : .green,
                        width: w, height: laneHeight, selected: selected)
                    .opacity(dragState.item == .audio(item.id) ? 0.35 : 1)
                    .onTapGesture { select(.audio(item.id), from: item.start, length: item.length) }
                    .highPriorityGesture(moveGesture { moveAudio(i, $0) }, including: selected ? .all : .subviews)
                    .simultaneousGesture(pickUp(.audio(item.id)))
                    .overlay(alignment: .leading) {
                        if selected { handle(height: laneHeight) { trimAudio(i, left: true, dx: $0) } end: { endDrag() } }
                    }
                    .overlay(alignment: .trailing) {
                        if selected { handle(height: laneHeight) { trimAudio(i, left: false, dx: $0) } end: { endDrag() } }
                    }
                    .offset(x: left, y: audioY(item.lane))
            }
        }
    }

    private func select(_ s: Selection, from start: Double, length: Double) {
        let was = project.selection == s
        project.selection = was ? nil : s
        // Bring the playhead into the item so the preview shows it.
        let t = preview.time
        if !was, t < start || t >= start + length {
            preview.pause()
            let target = start + min(0.1, length / 2)
            withAnimation(.easeOut(duration: 0.2)) { preview.time = target }
            preview.seek(to: target)
        }
    }

    // MARK: Scrubbing and swipe-to-split

    private func scrubGesture(total: Double, mid: Double) -> some Gesture {
        DragGesture(minimumDistance: 4)
            .onChanged { v in
                guard drag == nil, pinchFrom == nil, dragState.item == nil else { return }
                if gestureMode == .undecided {
                    let dx = abs(v.translation.width), dy = v.translation.height
                    guard max(dx, abs(dy)) > 6 else { return }
                    // Mostly downward on a clip = split; anything else scrubs.
                    let onClip = v.startLocation.y >= layersTop && v.startLocation.y <= videoY + rowHeight
                    gestureMode = dy > dx * 1.3 && onClip ? .swipe : .scrub
                }
                guard gestureMode == .scrub else { return }
                if scrubFrom == nil { scrubFrom = preview.time; preview.pause() }
                let t = min(max(scrubFrom! - v.translation.width / pps, 0), total)
                preview.seek(to: t, exact: false)
            }
            .onEnded { v in
                defer { gestureMode = .undecided }
                if gestureMode == .swipe {
                    if v.translation.height > 28 { swipeSplit(at: preview.time + (v.startLocation.x - mid) / pps, y: v.startLocation.y) }
                    return
                }
                guard let from = scrubFrom else { return }
                scrubFrom = nil
                let flick = (v.predictedEndTranslation.width - v.translation.width) * 0.4
                let t = min(max(from - (v.translation.width + flick) / pps, 0), total)
                withAnimation(.easeOut(duration: 0.25)) { preview.time = t }
                preview.seek(to: t)
            }
    }

    private func swipeSplit(at t: Double, y: CGFloat) {
        preview.pause()
        let ok: Bool
        if y < videoY, let i = project.edit.overlays.lastIndex(where: { t > $0.at && t < $0.atEnd && y >= layerY($0.lane) && y <= layerY($0.lane) + layerHeight }) {
            ok = project.splitOverlay(i, at: t)
        } else {
            ok = project.split(at: t)
        }
        if ok {
            UIImpactFeedbackGenerator(style: .medium).impactOccurred()
            withAnimation(.easeOut(duration: 0.2)) { preview.time = t }
            preview.seek(to: t)
            onMessage("Split")
        } else {
            onMessage("Too close to the edge of a clip to split")
        }
    }

    // MARK: Pick up, move to trash, reorder

    private func pickUp(_ item: Selection) -> some Gesture {
        LongPressGesture(minimumDuration: 0.35)
            .sequenced(before: DragGesture(minimumDistance: 0, coordinateSpace: .named("editor")))
            .onChanged { value in
                switch value {
                case .first(true):
                    if dragState.item == nil {
                        dragState.item = item
                        dragState.location = nil
                        preview.pause()
                        UIImpactFeedbackGenerator(style: .medium).impactOccurred()
                    }
                case let .second(true, d?):
                    if dragState.item == nil { dragState.item = item }
                    let wasOver = dragState.overTrash
                    dragState.location = d.location
                    if dragState.overTrash != wasOver { UISelectionFeedbackGenerator().selectionChanged() }
                default: break
                }
            }
            .onEnded { value in
                defer { dragState.item = nil; dragState.location = nil }
                guard case let .second(true, d?) = value, let item = dragState.item else { return }
                drop(item, at: d.location)
            }
    }

    private func drop(_ item: Selection, at p: CGPoint) {
        if dragState.overTrash {
            project.delete(item)
            preview.time = min(preview.time, project.edit.totalDuration)
            UINotificationFeedbackGenerator().notificationOccurred(.success)
            onMessage("Deleted")
            return
        }
        let local = CGPoint(x: p.x - stripFrame.minX, y: p.y - stripFrame.minY)
        guard local.y > 0, local.y < stripFrame.height, local.x > 0, local.x < stripFrame.width else { return }
        let t = max(0, preview.time + (local.x - stripFrame.width / 2) / pps)
        let onVideo = local.y >= videoY - 8 && local.y <= videoY + rowHeight + 8
        let aboveVideo = local.y < videoY - 8
        switch item {
        case let .clip(id):
            if onVideo { project.moveClip(id, to: t) }
            else if aboveVideo { project.moveToOverlay(id, at: t); onMessage("Moved to a layer") }
        case let .overlay(id):
            if onVideo { project.moveToMain(id, at: t); onMessage("Moved into the main video") }
        case .text, .audio:
            break
        }
    }

    // MARK: Handles and bar drags

    private func handle(height: CGFloat, change: @escaping (Double) -> Void, end: @escaping () -> Void) -> some View {
        ZStack {
            RoundedRectangle(cornerRadius: 4).fill(Color.yellow)
            Rectangle().fill(Color.black.opacity(0.7)).frame(width: 2, height: height * 0.4)
        }
        .frame(width: 14, height: height)
        .contentShape(Rectangle().inset(by: -12))
        .highPriorityGesture(
            DragGesture(minimumDistance: 0, coordinateSpace: .global)
                .onChanged { change($0.translation.width) }
                .onEnded { _ in end() }
        )
    }

    private func moveGesture(_ change: @escaping (CGSize) -> Void) -> some Gesture {
        DragGesture(minimumDistance: 3, coordinateSpace: .global)
            .onChanged { if dragState.item == nil { change($0.translation) } }
            .onEnded { _ in endDrag() }
    }

    private func beginDrag(_ d: BarDrag) {
        guard drag == nil else { return }
        drag = d
        project.interacting = true
        preview.pause()
    }

    private func endDrag() {
        drag = nil
        project.interacting = false
    }

    private func laneShift(_ base: Int, _ dy: Double, step: CGFloat, up: Bool) -> Int {
        let steps = Int((dy / Double(step)).rounded())
        return min(max(base + (up ? -steps : steps), 0), Self.maxLanes - 1)
    }

    private func trimClip(_ i: Int, left: Bool, dx: Double) {
        guard project.edit.clips.indices.contains(i) else { return }
        let c = project.edit.clips[i]
        beginDrag(BarDrag(a: c.start, b: c.end, time: preview.time))
        guard let d = drag else { return }
        if left {
            let s = min(max(d.a + dx / pps * c.speed, 0), d.b - TimelineMath.minLength)
            project.edit.clips[i].start = s
            // Shift the view so the left edge follows the finger and the right edge stays put.
            preview.time = d.time - (s - d.a) / c.speed
        } else {
            project.edit.clips[i].end = min(max(d.b + dx / pps * c.speed, d.a + TimelineMath.minLength), c.duration)
        }
    }

    private func trimClipEnded(_ i: Int, left: Bool) {
        endDrag()
        guard project.edit.clips.indices.contains(i) else { return }
        let pl = project.edit.placements[i]
        // Show the new first or last frame.
        let t = left ? pl.visibleStart : max(pl.visibleStart, pl.visibleEnd - 1.0 / 30)
        withAnimation(.easeOut(duration: 0.2)) { preview.time = t }
        preview.seek(to: t)
    }

    private func moveOverlay(_ i: Int, _ tr: CGSize) {
        guard project.edit.overlays.indices.contains(i) else { return }
        let c = project.edit.overlays[i]
        beginDrag(BarDrag(a: c.at, lane: c.lane))
        guard let d = drag else { return }
        project.edit.overlays[i].at = min(max(d.a + tr.width / pps, 0), max(project.edit.totalDuration - 0.1, 0))
        project.edit.overlays[i].lane = laneShift(d.lane, tr.height, step: layerHeight + gap, up: true)
    }

    private func trimOverlay(_ i: Int, left: Bool, dx: Double) {
        guard project.edit.overlays.indices.contains(i) else { return }
        let c = project.edit.overlays[i]
        beginDrag(BarDrag(a: c.start, b: c.end, c: c.at))
        guard let d = drag else { return }
        if left {
            // Trim the front; the end stays where it is on the timeline.
            let lo = max(0, d.a - d.c * c.speed)
            let s = min(max(d.a + dx / pps * c.speed, lo), d.b - TimelineMath.minLength)
            project.edit.overlays[i].start = s
            project.edit.overlays[i].at = d.c + (s - d.a) / c.speed
        } else {
            project.edit.overlays[i].end = min(max(d.b + dx / pps * c.speed, d.a + TimelineMath.minLength), c.duration)
        }
    }

    private func moveText(_ i: Int, _ tr: CGSize) {
        guard project.edit.texts.indices.contains(i) else { return }
        let it = project.edit.texts[i]
        beginDrag(BarDrag(a: it.start, b: it.length, lane: it.lane))
        guard let d = drag else { return }
        project.edit.texts[i].start = min(max(d.a + tr.width / pps, 0), max(project.edit.totalDuration - it.length, 0))
        project.edit.texts[i].lane = laneShift(d.lane, tr.height, step: laneHeight + gap, up: false)
    }

    private func trimText(_ i: Int, left: Bool, dx: Double) {
        guard project.edit.texts.indices.contains(i) else { return }
        let it = project.edit.texts[i]
        beginDrag(BarDrag(a: it.start, b: it.length))
        guard let d = drag else { return }
        if left {
            let s = min(max(d.a + dx / pps, 0), d.a + d.b - 0.2)
            project.edit.texts[i].start = s
            project.edit.texts[i].length = d.a + d.b - s
        } else {
            project.edit.texts[i].length = min(max(d.b + dx / pps, 0.2), max(project.edit.totalDuration - d.a, 0.2))
        }
    }

    private func moveAudio(_ i: Int, _ tr: CGSize) {
        guard project.edit.audio.indices.contains(i) else { return }
        let it = project.edit.audio[i]
        beginDrag(BarDrag(a: it.start, b: it.length, lane: it.lane))
        guard let d = drag else { return }
        project.edit.audio[i].start = min(max(d.a + tr.width / pps, 0), max(project.edit.totalDuration - 0.1, 0))
        project.edit.audio[i].lane = laneShift(d.lane, tr.height, step: laneHeight + gap, up: false)
    }

    private func trimAudio(_ i: Int, left: Bool, dx: Double) {
        guard project.edit.audio.indices.contains(i) else { return }
        let it = project.edit.audio[i]
        beginDrag(BarDrag(a: it.start, b: it.length, c: it.sourceStart))
        guard let d = drag else { return }
        if left {
            // Move the start and cut the beginning of the song by the same amount.
            let minDelta = it.loop ? -d.a : max(-d.a, -d.c)
            let delta = min(max(dx / pps, minDelta), d.b - 0.2)
            project.edit.audio[i].start = d.a + delta
            project.edit.audio[i].length = d.b - delta
            if !it.loop { project.edit.audio[i].sourceStart = d.c + delta }
        } else {
            project.edit.audio[i].length = min(max(d.b + dx / pps, 0.2), it.maxLength)
        }
    }

    // MARK: Ruler

    private func ruler(width: Double, mid: Double, time: Double) -> some View {
        let steps: [Double] = [0.25, 0.5, 1, 2, 5, 10, 15, 30, 60, 120, 300]
        let step = steps.first { $0 * pps >= 64 } ?? 600
        let first = max(0, ((time - mid / pps) / step).rounded(.down) * step)
        let last = min(project.edit.totalDuration, time + (width - mid) / pps)
        let marks = first > last ? [] : Array(stride(from: first, through: last, by: step))
        return ZStack(alignment: .topLeading) {
            ForEach(marks, id: \.self) { t in
                HStack(spacing: 3) {
                    Rectangle().fill(Color.secondary.opacity(0.6)).frame(width: 1, height: 8)
                    Text(rulerLabel(t, step: step)).font(.system(size: 10).monospacedDigit()).foregroundStyle(.secondary)
                }
                .offset(x: mid + (t - time) * pps, y: 4)
            }
        }
        .allowsHitTesting(false)
    }

    private func rulerLabel(_ t: Double, step: Double) -> String {
        let m = Int(t) / 60
        let s = t - Double(m * 60)
        if step < 1 { return m > 0 ? String(format: "%d:%04.1f", m, s) : String(format: "%.1f", s) }
        return String(format: "%d:%02d", m, Int(s.rounded()))
    }
}

/// Shown in place of the tool bar while something is picked up from the timeline.
struct TrashZone: View {
    @ObservedObject var dragState: TimelineDragState

    var body: some View {
        let over = dragState.overTrash
        HStack(spacing: 10) {
            Image(systemName: over ? "trash.fill" : "trash")
                .font(.system(size: over ? 26 : 22, weight: .semibold))
            Text(over ? "Release to delete" : "Drag here to delete")
                .font(.subheadline.weight(.semibold))
        }
        .foregroundStyle(over ? Color.white : Color.red)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(over ? Color.red : Color.red.opacity(0.12))
        .animation(.easeOut(duration: 0.12), value: over)
        .background(
            GeometryReader { g in
                Color.clear
                    .onAppear { dragState.trashFrame = g.frame(in: .named("editor")) }
                    .onChange(of: g.frame(in: .named("editor"))) { _, f in dragState.trashFrame = f }
            }
        )
    }
}

/// The picked-up item, following the finger.
struct DragGhost: View {
    @ObservedObject var project: Project
    @ObservedObject var dragState: TimelineDragState

    var body: some View {
        if let item = dragState.item, let p = dragState.location {
            ghost(item)
                .scaleEffect(dragState.overTrash ? 0.8 : 1)
                .opacity(dragState.overTrash ? 0.6 : 0.95)
                .shadow(radius: 6)
                .position(x: p.x, y: p.y - 30)
                .allowsHitTesting(false)
        }
    }

    @ViewBuilder private func ghost(_ item: Selection) -> some View {
        switch item {
        case let .clip(id), let .overlay(id):
            if let ref = project.ref(for: id) {
                let c = project[ref]
                ThumbTile(url: c.url, time: min(c.start + 0.5, c.end))
                    .frame(width: 64, height: 64)
                    .clipShape(RoundedRectangle(cornerRadius: 8))
                    .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(Color.yellow, lineWidth: 2))
            }
        case let .text(id):
            if let t = project.edit.texts.first(where: { $0.id == id }) {
                LaneBar(title: t.text, icon: "textformat", color: .purple, width: 140, height: 28, selected: true)
            }
        case let .audio(id):
            if let a = project.edit.audio.first(where: { $0.id == id }) {
                LaneBar(title: a.name, icon: a.kind.icon, color: .green, width: 140, height: 28, selected: true)
            }
        }
    }
}

/// A text or audio item on its lane.
struct LaneBar: View {
    let title: String
    let icon: String
    let color: Color
    let width: Double
    let height: Double
    let selected: Bool

    var body: some View {
        HStack(spacing: 4) {
            Image(systemName: icon).font(.system(size: 10, weight: .bold))
            Text(title).font(.system(size: 11, weight: .semibold)).lineLimit(1)
            Spacer(minLength: 0)
        }
        .padding(.horizontal, selected ? 18 : 6)
        .foregroundStyle(.white)
        .frame(width: width, height: height, alignment: .leading)
        .background(color.opacity(selected ? 1 : 0.8), in: RoundedRectangle(cornerRadius: 6))
        .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(selected ? Color.yellow : .clear, lineWidth: 2.5))
        .contentShape(Rectangle())
    }
}

/// One clip drawn as a strip of frames, with badges for speed, sound and looks.
struct ClipFilm: View {
    let clip: Clip
    let width: Double
    let height: Double
    let pps: Double
    /// Timeline seconds between the clip's real start and the start of its strip (half the incoming transition).
    let timeOffset: Double
    /// Part of the strip (in its own points) that's on screen; only those frames are drawn.
    let visible: ClosedRange<Double>
    let selected: Bool

    var body: some View {
        let d = clip.displaySize
        let tile = height * min(max(d.w / max(d.h, 1), 0.5), 1.8)
        let count = max(Int((width / tile).rounded(.up)), 1)
        let lo = max(Int((visible.lowerBound / tile).rounded(.down)), 0)
        let hi = min(Int((visible.upperBound / tile).rounded(.up)), count - 1)
        // Snap frame times to a grid so zooming reuses cached thumbnails.
        let grain = max(tile / pps * clip.speed, 0.2)

        ZStack(alignment: .topLeading) {
            Color(.secondarySystemFill)
            if lo <= hi {
                ForEach(lo...hi, id: \.self) { k in
                    let t = clip.start + (timeOffset + (Double(k) + 0.5) * tile / pps) * clip.speed
                    let snapped = min((t / grain).rounded() * grain, max(clip.end - 0.05, 0))
                    ThumbTile(url: clip.url, time: snapped)
                        .frame(width: tile, height: height)
                        .clipped()
                        .offset(x: Double(k) * tile)
                }
            }
        }
        .frame(width: width, height: height, alignment: .leading)
        .clipped()
        .overlay(alignment: .bottomLeading) { badges.padding(4) }
        .clipShape(RoundedRectangle(cornerRadius: 6))
        .overlay(
            RoundedRectangle(cornerRadius: 6)
                .strokeBorder(selected ? Color.yellow : Color.black.opacity(0.55), lineWidth: selected ? 3 : 1)
        )
    }

    private var hasBadges: Bool {
        clip.muted || clip.volume < 1 || clip.speed != 1 || clip.filter != .none || clip.kenBurns != .none || !clip.adjust.isDefault
    }

    @ViewBuilder private var badges: some View {
        if width > 34, hasBadges {
            HStack(spacing: 3) {
                if clip.muted || clip.volume == 0 { Image(systemName: "speaker.slash.fill") }
                else if clip.volume < 1 { Image(systemName: "speaker.wave.1.fill") }
                if clip.speed != 1 { Text(speedLabel(clip.speed)) }
                if clip.filter != .none || !clip.adjust.isDefault { Image(systemName: "camera.filters") }
                if clip.kenBurns != .none { Image(systemName: "arrow.up.left.and.arrow.down.right") }
            }
            .font(.system(size: 10, weight: .bold))
            .foregroundStyle(.white)
            .padding(.horizontal, 4).padding(.vertical, 2)
            .background(.black.opacity(0.55), in: Capsule())
        }
    }
}

func speedLabel(_ s: Double) -> String {
    s == s.rounded() ? "\(Int(s))×" : String(format: "%g×", s)
}

struct ThumbTile: View {
    let url: URL
    let time: Double
    @State private var image: UIImage?

    var body: some View {
        ZStack {
            if let image {
                Image(uiImage: image).resizable().scaledToFill()
            } else {
                Color(.tertiarySystemFill)
            }
        }
        .task(id: "\(url.lastPathComponent)@\(time)") {
            image = await ThumbStore.shared.image(url: url, time: time)
        }
    }
}

/// Frame thumbnails for the timeline, cached by file and time.
@MainActor
final class ThumbStore {
    static let shared = ThumbStore()
    private var cache: [String: UIImage] = [:]
    private var order: [String] = []
    private var generators: [URL: AVAssetImageGenerator] = [:]

    func image(url: URL, time: Double) async -> UIImage? {
        let key = "\(url.lastPathComponent)@\(time)"
        if let hit = cache[key] { return hit }
        let gen = generators[url] ?? {
            let g = AVAssetImageGenerator(asset: AVURLAsset(url: url))
            g.appliesPreferredTrackTransform = true
            g.maximumSize = CGSize(width: 260, height: 260)
            g.requestedTimeToleranceBefore = CMTime(value: 1, timescale: 4)
            g.requestedTimeToleranceAfter = CMTime(value: 1, timescale: 4)
            generators[url] = g
            return g
        }()
        guard let cg = try? await gen.image(at: CMTime(seconds: time, preferredTimescale: 600)).image else { return nil }
        let img = UIImage(cgImage: cg)
        cache[key] = img
        order.append(key)
        if order.count > 800 {
            for k in order.prefix(200) { cache[k] = nil }
            order.removeFirst(200)
        }
        return img
    }
}
