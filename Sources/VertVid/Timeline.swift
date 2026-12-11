import AVFoundation
import SwiftUI
import UIKit
import VertVidCore

/// An item picked up from the timeline (touch and hold), and where the drop bar's zones are.
@MainActor
final class TimelineDragState: ObservableObject {
    @Published var item: Selection?
    @Published var location: CGPoint?
    /// The delete and cancel zones, in the "editor" coordinate space.
    @Published var trashFrame: CGRect = .zero
    @Published var cancelFrame: CGRect = .zero
    var overTrash: Bool { location.map { trashFrame.insetBy(dx: -6, dy: -10).contains($0) } ?? false }
    var overCancel: Bool { location.map { cancelFrame.insetBy(dx: -6, dy: -10).contains($0) } ?? false }
}

/// iMovie-style timeline: a fixed playhead in the middle over (top to bottom) video layer lanes, the main video
/// lane with transition buttons at each cut, text lanes and audio lanes.
///
/// One gesture handles everything, so scrolling always works:
/// - drag sideways to scrub, pinch to zoom, tap to select;
/// - swipe straight down through the playhead to split the clip there;
/// - touch and hold, then drag, to move anything (or drop it on Cancel / Delete);
/// - drag the yellow handles of a selected item to trim it.
struct TimelineStrip: View {
    @ObservedObject var project: Project
    @ObservedObject var preview: PreviewModel
    @ObservedObject var dragState: TimelineDragState
    /// Zoom: points per timeline second.
    @Binding var pps: Double
    var onTransition: (Int) -> Void
    var onMessage: (String) -> Void

    @State private var mode: Mode = .idle
    /// How far the current swipe has gone down (for the scissors cue), and whether it already split.
    @State private var swipeDepth: CGFloat = 0
    @State private var swipeDone = false
    @State private var scrubFrom: Double?
    @State private var pinchFrom: Double?
    @State private var trim: TrimStart?
    @State private var carry: Carry?
    @State private var stripFrame: CGRect = .zero
    @State private var pressTask: Task<Void, Never>?
    @State private var scrollTask: Task<Void, Never>?

    private enum Mode { case idle, pending, scrub, swipe, carry, pinched }

    private let rulerHeight: CGFloat = 18
    private let rowHeight: CGFloat = 56
    private let layerHeight: CGFloat = 38
    private let laneHeight: CGFloat = 26
    private let gap: CGFloat = 4
    private let holdTime = 0.4
    private let slop: CGFloat = 10
    static let minPPS = 4.0, maxPPS = 600.0
    static let maxLanes = 6

    /// Values captured when a trim handle drag begins.
    private struct TrimStart { var a = 0.0, b = 0.0, c = 0.0, time = 0.0 }

    /// Something under the finger.
    private struct Hit { let item: Selection; let start: Double; let length: Double }

    /// The item being carried.
    private struct Carry {
        let hit: Hit
        let startLocal: CGPoint
        let startTime: Double
        var local: CGPoint
    }

    /// Where a carried item would land.
    private enum DropPlan {
        case none
        case reorder(index: Int, time: Double)
        case toMain(index: Int, time: Double)
        case layer(at: Double, lane: Int)
        case text(start: Double, lane: Int)
        case audio(start: Double, lane: Int)
    }

    // MARK: Lane geometry

    private var carrying: Selection? { carry?.hit.item }
    private func used(_ lanes: [Int]) -> Int { lanes.isEmpty ? 0 : (lanes.max() ?? 0) + 1 }
    /// While carrying, each kind gets one spare lane to drop into.
    private var layerRows: Int {
        let n = used(project.edit.overlays.map(\.lane))
        switch carrying { case .clip, .overlay: return min(n + 1, Self.maxLanes) default: return n }
    }
    private var textRows: Int {
        let n = used(project.edit.texts.map(\.lane))
        if case .text = carrying { return min(n + 1, Self.maxLanes) }
        return n
    }
    private var audioRows: Int {
        let n = used(project.edit.audio.map(\.lane))
        if case .audio = carrying { return min(n + 1, Self.maxLanes) }
        return n
    }

    private var layersTop: CGFloat { rulerHeight + 6 }
    private var videoY: CGFloat { layersTop + CGFloat(layerRows) * (layerHeight + gap) }
    private var textTop: CGFloat { videoY + rowHeight + gap }
    private var audioTop: CGFloat { textTop + CGFloat(textRows) * (laneHeight + gap) }
    private var height: CGFloat { audioTop + CGFloat(audioRows) * (laneHeight + gap) + 6 }

    private func layerY(_ lane: Int) -> CGFloat { layersTop + CGFloat(layerRows - 1 - lane) * (layerHeight + gap) }
    private func textY(_ lane: Int) -> CGFloat { textTop + CGFloat(lane) * (laneHeight + gap) }
    private func audioY(_ lane: Int) -> CGFloat { audioTop + CGFloat(lane) * (laneHeight + gap) }

    private func layerLane(at y: CGFloat) -> Int {
        let row = Int(((y - layersTop) / (layerHeight + gap)).rounded(.down))
        return min(max(layerRows - 1 - row, 0), max(layerRows - 1, 0))
    }
    private func textLane(at y: CGFloat) -> Int {
        min(max(Int(((y - textTop) / (laneHeight + gap)).rounded(.down)), 0), max(textRows - 1, 0))
    }
    private func audioLane(at y: CGFloat) -> Int {
        min(max(Int(((y - audioTop) / (laneHeight + gap)).rounded(.down)), 0), max(audioRows - 1, 0))
    }

    private var mid: Double { (stripFrame.width > 0 ? stripFrame.width : UIScreen.main.bounds.width) / 2 }
    private let swipeToSplit: CGFloat = 22
    private func x(_ t: Double) -> Double { mid + (t - preview.time) * pps }
    private func time(atX px: Double) -> Double { preview.time + (px - mid) / pps }

    var body: some View {
        GeometryReader { geo in
            let width = geo.size.width

            ZStack(alignment: .topLeading) {
                Color(.systemBackground)

                ruler(width: width)
                layerLanesView(width: width)
                videoLane(width: width)
                textLanesView(width: width)
                audioLanesView(width: width)
                if let c = carry { dropOutline(plan(c)) }
                if mode == .swipe {
                    Image(systemName: swipeDone ? "scissors.circle.fill" : "scissors")
                        .font(.system(size: 22, weight: .bold))
                        .foregroundStyle(swipeDone ? Color.yellow : Color.white)
                        .shadow(color: .black.opacity(0.7), radius: 2)
                        .rotationEffect(.degrees(90))
                        .offset(x: width / 2 - 12, y: videoY + min(swipeDepth, rowHeight) - 10)
                        .allowsHitTesting(false)
                }

                // Playhead.
                Rectangle()
                    .fill(Color.white)
                    .frame(width: 2, height: height - rulerHeight + 4)
                    .shadow(color: .black.opacity(0.6), radius: 1.5)
                    .offset(x: width / 2 - 1, y: rulerHeight - 4)
                    .allowsHitTesting(false)
            }
            .frame(width: width, height: geo.size.height, alignment: .topLeading)
            .clipped()
            .contentShape(Rectangle())
            .gesture(mainGesture)
            .simultaneousGesture(
                MagnifyGesture()
                    .onChanged { v in
                        if pinchFrom == nil {
                            pinchFrom = pps
                            pressTask?.cancel()
                            if mode != .carry { mode = .pinched }
                        }
                        pps = min(max(pinchFrom! * v.magnification, Self.minPPS), Self.maxPPS)
                    }
                    .onEnded { _ in pinchFrom = nil }
            )
            .onAppear { stripFrame = geo.frame(in: .named("editor")) }
            .onChange(of: geo.frame(in: .named("editor"))) { _, f in stripFrame = f }
        }
        .frame(height: height)
        .animation(.easeOut(duration: 0.15), value: layerRows)
        .animation(.easeOut(duration: 0.15), value: textRows)
        .animation(.easeOut(duration: 0.15), value: audioRows)
    }

    // MARK: Lanes

    @ViewBuilder
    private func videoLane(width: Double) -> some View {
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
                    .opacity(carrying == .clip(clip.id) ? 0.35 : 1)
                    .overlay(alignment: .leading) {
                        if selected { handle(height: rowHeight) { trimClip(i, left: true, dx: $0) } end: { trimClipEnded(i, left: true) } }
                    }
                    .overlay(alignment: .trailing) {
                        if selected { handle(height: rowHeight) { trimClip(i, left: false, dx: $0) } end: { trimClipEnded(i, left: false) } }
                    }
                    .offset(x: left, y: videoY)
            }
        }
        // Transition buttons at each cut (tapped through the main gesture).
        ForEach(Array(clips.enumerated().dropLast()), id: \.element.id) { i, clip in
            let cx = x(places[i].visibleEnd)
            if cx > -20, cx < width + 20 {
                let on = clip.transition.kind != .none
                Image(systemName: on ? "square.split.2x1.fill" : "square.split.2x1")
                    .font(.system(size: 11, weight: .bold))
                    .foregroundStyle(on ? Color.white : Color.black)
                    .frame(width: 22, height: 22)
                    .background(on ? Color.accentColor : Color.white, in: RoundedRectangle(cornerRadius: 5))
                    .overlay(RoundedRectangle(cornerRadius: 5).strokeBorder(Color.black.opacity(0.4), lineWidth: 1))
                    .offset(x: cx - 11, y: videoY + rowHeight / 2 - 11)
                    .allowsHitTesting(false)
                    .accessibilityLabel("Transition")
            }
        }
    }

    @ViewBuilder
    private func layerLanesView(width: Double) -> some View {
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
                    .opacity(carrying == .overlay(clip.id) ? 0.35 : 1)
                    .overlay(alignment: .leading) {
                        if selected { handle(height: layerHeight) { trimOverlay(i, left: true, dx: $0) } end: { endTrim() } }
                    }
                    .overlay(alignment: .trailing) {
                        if selected { handle(height: layerHeight) { trimOverlay(i, left: false, dx: $0) } end: { endTrim() } }
                    }
                    .offset(x: left, y: layerY(clip.lane))
            }
        }
    }

    @ViewBuilder
    private func textLanesView(width: Double) -> some View {
        ForEach(Array(project.edit.texts.enumerated()), id: \.element.id) { i, item in
            let left = x(item.start)
            let w = max(item.length * pps, 6)
            if left + w > -40, left < width + 40 {
                let selected = project.selection == .text(item.id)
                LaneBar(title: item.text.replacingOccurrences(of: "\n", with: " "), icon: "textformat",
                        color: .purple, width: w, height: laneHeight, selected: selected)
                    .opacity(carrying == .text(item.id) ? 0.35 : 1)
                    .overlay(alignment: .leading) {
                        if selected { handle(height: laneHeight) { trimText(i, left: true, dx: $0) } end: { endTrim() } }
                    }
                    .overlay(alignment: .trailing) {
                        if selected { handle(height: laneHeight) { trimText(i, left: false, dx: $0) } end: { endTrim() } }
                    }
                    .offset(x: left, y: textY(item.lane))
            }
        }
    }

    @ViewBuilder
    private func audioLanesView(width: Double) -> some View {
        ForEach(Array(project.edit.audio.enumerated()), id: \.element.id) { i, item in
            let left = x(item.start)
            let w = max(item.length * pps, 6)
            if left + w > -40, left < width + 40 {
                let selected = project.selection == .audio(item.id)
                LaneBar(title: item.name, icon: item.kind.icon, color: item.kind == .voice ? .orange : .green,
                        width: w, height: laneHeight, selected: selected)
                    .opacity(carrying == .audio(item.id) ? 0.35 : 1)
                    .overlay(alignment: .leading) {
                        if selected { handle(height: laneHeight) { trimAudio(i, left: true, dx: $0) } end: { endTrim() } }
                    }
                    .overlay(alignment: .trailing) {
                        if selected { handle(height: laneHeight) { trimAudio(i, left: false, dx: $0) } end: { endTrim() } }
                    }
                    .offset(x: left, y: audioY(item.lane))
            }
        }
    }

    // MARK: Hit testing

    private func hit(_ p: CGPoint) -> Hit? {
        let t = time(atX: p.x)
        let pad = 8 / pps
        if p.y >= layersTop, p.y < videoY {
            let lane = layerLane(at: p.y)
            if let c = project.edit.overlays.last(where: { $0.lane == lane && t >= $0.at - pad && t <= $0.atEnd + pad }) {
                return Hit(item: .overlay(c.id), start: c.at, length: c.timelineDuration)
            }
            return nil
        }
        if p.y >= videoY, p.y <= videoY + rowHeight {
            let places = project.edit.placements
            if let i = places.indices.first(where: { t >= places[$0].visibleStart && t < places[$0].visibleEnd }) {
                return Hit(item: .clip(project.edit.clips[i].id), start: places[i].start, length: places[i].length)
            }
            return nil
        }
        if p.y >= textTop, p.y < audioTop {
            let lane = textLane(at: p.y)
            if let it = project.edit.texts.last(where: { $0.lane == lane && t >= $0.start - pad && t <= $0.start + $0.length + pad }) {
                return Hit(item: .text(it.id), start: it.start, length: it.length)
            }
            return nil
        }
        if p.y >= audioTop {
            let lane = audioLane(at: p.y)
            if let it = project.edit.audio.last(where: { $0.lane == lane && t >= $0.start - pad && t <= $0.start + $0.length + pad }) {
                return Hit(item: .audio(it.id), start: it.start, length: it.length)
            }
        }
        return nil
    }

    /// The transition button under a point, if any.
    private func transitionCut(at p: CGPoint) -> Int? {
        guard abs(p.y - (videoY + rowHeight / 2)) < 18 else { return nil }
        let places = project.edit.placements
        return places.indices.dropLast().first { abs(x(places[$0].visibleEnd) - p.x) < 15 }
    }

    private func tap(at p: CGPoint) {
        if let cut = transitionCut(at: p) { onTransition(cut); return }
        if let h = hit(p) { select(h.item, from: h.start, length: h.length) }
        else { project.selection = nil }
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

    // MARK: The one gesture

    private func local(_ p: CGPoint) -> CGPoint { CGPoint(x: p.x - stripFrame.minX, y: p.y - stripFrame.minY) }

    private var mainGesture: some Gesture {
        DragGesture(minimumDistance: 0, coordinateSpace: .named("editor"))
            .onChanged { v in changed(v) }
            .onEnded { v in ended(v) }
    }

    private func changed(_ v: DragGesture.Value) {
        guard trim == nil else { return }
        let start = local(v.startLocation)
        switch mode {
        case .idle:
            mode = .pending
            pressTask?.cancel()
            pressTask = Task { @MainActor in
                try? await Task.sleep(for: .seconds(holdTime))
                guard !Task.isCancelled, mode == .pending, pinchFrom == nil, let h = hit(start) else { return }
                beginCarry(h, at: start)
            }
        case .pending:
            let dx = v.translation.width, dy = v.translation.height
            guard hypot(dx, dy) > slop else { return }
            pressTask?.cancel()
            // A downward swipe through the playhead (above the text lanes) splits; anything else scrolls.
            let onClip = start.y <= videoY + rowHeight + 8
            let atPlayhead = abs(start.x - mid) < 48
            if dy > 0, dy > abs(dx) * 1.2, onClip, atPlayhead {
                mode = .swipe
                swipeDone = false
                swipeDepth = dy
                swipeStep(v)
            } else {
                mode = .scrub
                scrubFrom = preview.time + dx / pps
                preview.pause()
                scrub(v)
            }
        case .scrub:
            scrub(v)
        case .carry:
            carry?.local = local(v.location)
            let wasOver = dragState.overTrash || dragState.overCancel
            dragState.location = v.location
            if (dragState.overTrash || dragState.overCancel) != wasOver { UISelectionFeedbackGenerator().selectionChanged() }
        case .swipe:
            swipeStep(v)
        case .pinched:
            break
        }
    }

    /// Splits as soon as the swipe has gone far enough, like iMovie, without waiting for the finger to lift.
    private func swipeStep(_ v: DragGesture.Value) {
        swipeDepth = max(v.translation.height, 0)
        guard !swipeDone, v.translation.height > swipeToSplit else { return }
        swipeDone = true
        swipeSplit(at: preview.time, y: local(v.startLocation).y)
    }

    private func scrub(_ v: DragGesture.Value) {
        guard pinchFrom == nil, let from = scrubFrom else { return }
        let t = min(max(from - v.translation.width / pps, 0), project.edit.totalDuration)
        preview.seek(to: t, exact: false)
    }

    private func ended(_ v: DragGesture.Value) {
        pressTask?.cancel()
        defer { mode = .idle; scrubFrom = nil }
        guard trim == nil else { return }
        let start = local(v.startLocation)
        switch mode {
        case .idle, .pending:
            tap(at: start)
        case .scrub:
            guard let from = scrubFrom else { return }
            let flick = (v.predictedEndTranslation.width - v.translation.width) * 0.4
            let t = min(max(from - (v.translation.width + flick) / pps, 0), project.edit.totalDuration)
            withAnimation(.easeOut(duration: 0.25)) { preview.time = t }
            preview.seek(to: t)
        case .swipe:
            if !swipeDone, v.translation.height > swipeToSplit * 0.7 { swipeSplit(at: preview.time, y: start.y) }
            swipeDone = false
            swipeDepth = 0
        case .carry:
            finishCarry()
        case .pinched:
            break
        }
    }

    private func swipeSplit(at t: Double, y: CGFloat) {
        preview.pause()
        let ok: Bool
        if y < videoY {
            let lane = layerLane(at: y)
            if let i = project.edit.overlays.lastIndex(where: { $0.lane == lane && t > $0.at && t < $0.atEnd }) {
                ok = project.splitOverlay(i, at: t)
            } else {
                ok = project.split(at: t)
            }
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

    // MARK: Carrying (touch and hold, then drag)

    private func beginCarry(_ h: Hit, at p: CGPoint) {
        mode = .carry
        preview.pause()
        carry = Carry(hit: h, startLocal: p, startTime: preview.time, local: p)
        dragState.item = h.item
        dragState.location = CGPoint(x: p.x + stripFrame.minX, y: p.y + stripFrame.minY)
        UIImpactFeedbackGenerator(style: .medium).impactOccurred()
        startAutoScroll()
    }

    /// Near the left or right edge, the timeline scrolls so things can be carried further.
    private func startAutoScroll() {
        scrollTask?.cancel()
        scrollTask = Task { @MainActor in
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(33))
                guard let c = carry else { return }
                let w = stripFrame.width, px = c.local.x, edge: CGFloat = 48
                guard c.local.y > -30, c.local.y < height + 30 else { continue }
                var v = 0.0
                if px < edge { v = -Double(edge - max(px, 0)) / Double(edge) }
                else if px > w - edge { v = Double(min(px, w) - (w - edge)) / Double(edge) }
                guard v != 0 else { continue }
                let t = min(max(preview.time + v * 420 * 0.033 / pps, 0), project.edit.totalDuration)
                preview.time = t
                preview.seek(to: t, exact: false)
            }
        }
    }

    private func plan(_ c: Carry) -> DropPlan {
        if dragState.overTrash || dragState.overCancel { return .none }
        let p = c.local
        guard p.x >= 0, p.x <= stripFrame.width, p.y >= 0, p.y <= height + 12 else { return .none }
        let total = project.edit.totalDuration
        let moved = Double(p.x - c.startLocal.x) / pps + (preview.time - c.startTime)
        let newStart = max(0, c.hit.start + moved)
        let fingerT = time(atX: p.x)
        let latest = max(total - 0.1, 0)
        switch c.hit.item {
        case let .clip(id):
            if p.y >= videoY - 6 {
                return .reorder(index: project.insertionIndex(at: fingerT, excluding: id), time: fingerT)
            }
            return .layer(at: min(newStart, latest), lane: layerLane(at: p.y))
        case .overlay:
            if p.y < videoY - 6 { return .layer(at: min(newStart, latest), lane: layerLane(at: p.y)) }
            if p.y <= videoY + rowHeight + 10 { return .toMain(index: project.insertionIndex(at: fingerT), time: fingerT) }
            return .none
        case .text:
            return .text(start: min(newStart, max(total - c.hit.length, 0)), lane: textLane(at: p.y))
        case .audio:
            return .audio(start: min(newStart, latest), lane: audioLane(at: p.y))
        }
    }

    /// Shows where the carried item will land.
    @ViewBuilder
    private func dropOutline(_ plan: DropPlan) -> some View {
        let length = carry?.hit.length ?? 0
        switch plan {
        case .none:
            EmptyView()
        case let .reorder(index, _), let .toMain(index, _):
            insertionBar(index)
        case let .layer(at, lane):
            outline(x: x(at), y: layerY(lane), w: length * pps, h: layerHeight)
        case let .text(start, lane):
            outline(x: x(start), y: textY(lane), w: length * pps, h: laneHeight)
        case let .audio(start, lane):
            outline(x: x(start), y: audioY(lane), w: length * pps, h: laneHeight)
        }
    }

    private func outline(x: Double, y: CGFloat, w: Double, h: CGFloat) -> some View {
        RoundedRectangle(cornerRadius: 6)
            .fill(Color.yellow.opacity(0.18))
            .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(Color.yellow, style: StrokeStyle(lineWidth: 2, dash: [6, 4])))
            .frame(width: max(w, 8), height: h)
            .offset(x: x, y: y)
            .allowsHitTesting(false)
    }

    /// A bar at the cut where a clip would be inserted into the main video.
    private func insertionBar(_ index: Int) -> some View {
        let excluding: UUID? = { if case let .clip(id)? = carrying { return id } else { return nil } }()
        let places = project.edit.placements
        let others = project.edit.clips.indices.filter { project.edit.clips[$0].id != excluding }
        let t: Double
        if others.isEmpty { t = 0 }
        else if index < others.count { t = places[others[index]].visibleStart }
        else { t = places[others.last!].visibleEnd }
        return Capsule()
            .fill(Color.yellow)
            .frame(width: 5, height: rowHeight + 12)
            .shadow(color: .black.opacity(0.5), radius: 2)
            .offset(x: x(t) - 2.5, y: videoY - 6)
            .allowsHitTesting(false)
    }

    private func finishCarry() {
        scrollTask?.cancel()
        defer {
            carry = nil
            dragState.item = nil
            dragState.location = nil
        }
        guard let c = carry else { return }
        if dragState.overTrash {
            project.delete(c.hit.item)
            preview.time = min(preview.time, project.edit.totalDuration)
            UINotificationFeedbackGenerator().notificationOccurred(.success)
            onMessage("Deleted")
            return
        }
        switch plan(c) {
        case .none:
            break
        case let .reorder(_, t):
            if case let .clip(id) = c.hit.item { project.moveClip(id, to: t) }
        case let .toMain(_, t):
            if case let .overlay(id) = c.hit.item {
                project.moveToMain(id, at: t)
                onMessage("Moved into the main video")
            }
        case let .layer(at, lane):
            switch c.hit.item {
            case let .clip(id):
                project.moveToOverlay(id, at: at)
                if let i = project.edit.overlays.firstIndex(where: { $0.id == id }) { project.edit.overlays[i].lane = lane }
                onMessage("Moved to a layer")
            case let .overlay(id):
                if let i = project.edit.overlays.firstIndex(where: { $0.id == id }) {
                    project.edit.overlays[i].at = at
                    project.edit.overlays[i].lane = lane
                }
            default: break
            }
        case let .text(start, lane):
            if case let .text(id) = c.hit.item, let i = project.edit.texts.firstIndex(where: { $0.id == id }) {
                project.edit.texts[i].start = start
                project.edit.texts[i].lane = lane
            }
        case let .audio(start, lane):
            if case let .audio(id) = c.hit.item, let i = project.edit.audio.firstIndex(where: { $0.id == id }) {
                project.edit.audio[i].start = start
                project.edit.audio[i].lane = lane
            }
        }
    }

    // MARK: Trim handles

    private func handle(height: CGFloat, change: @escaping (Double) -> Void, end: @escaping () -> Void) -> some View {
        ZStack {
            RoundedRectangle(cornerRadius: 4).fill(Color.yellow)
            Rectangle().fill(Color.black.opacity(0.7)).frame(width: 2, height: height * 0.4)
        }
        .frame(width: 14, height: height)
        .contentShape(Rectangle().inset(by: -6))
        .highPriorityGesture(
            DragGesture(minimumDistance: 0, coordinateSpace: .global)
                .onChanged { change($0.translation.width) }
                .onEnded { _ in end() }
        )
    }

    private func beginTrim(_ d: TrimStart) {
        guard trim == nil else { return }
        trim = d
        pressTask?.cancel()
        mode = .idle
        project.interacting = true
        preview.pause()
    }

    private func endTrim() {
        trim = nil
        project.interacting = false
    }

    private func trimClip(_ i: Int, left: Bool, dx: Double) {
        guard project.edit.clips.indices.contains(i) else { return }
        let c = project.edit.clips[i]
        beginTrim(TrimStart(a: c.start, b: c.end, time: preview.time))
        guard let d = trim else { return }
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
        endTrim()
        guard project.edit.clips.indices.contains(i) else { return }
        let pl = project.edit.placements[i]
        // Show the new first or last frame.
        let t = left ? pl.visibleStart : max(pl.visibleStart, pl.visibleEnd - 1.0 / 30)
        withAnimation(.easeOut(duration: 0.2)) { preview.time = t }
        preview.seek(to: t)
    }

    private func trimOverlay(_ i: Int, left: Bool, dx: Double) {
        guard project.edit.overlays.indices.contains(i) else { return }
        let c = project.edit.overlays[i]
        beginTrim(TrimStart(a: c.start, b: c.end, c: c.at))
        guard let d = trim else { return }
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

    private func trimText(_ i: Int, left: Bool, dx: Double) {
        guard project.edit.texts.indices.contains(i) else { return }
        let it = project.edit.texts[i]
        beginTrim(TrimStart(a: it.start, b: it.length))
        guard let d = trim else { return }
        if left {
            let s = min(max(d.a + dx / pps, 0), d.a + d.b - 0.2)
            project.edit.texts[i].start = s
            project.edit.texts[i].length = d.a + d.b - s
        } else {
            project.edit.texts[i].length = min(max(d.b + dx / pps, 0.2), max(project.edit.totalDuration - d.a, 0.2))
        }
    }

    private func trimAudio(_ i: Int, left: Bool, dx: Double) {
        guard project.edit.audio.indices.contains(i) else { return }
        let it = project.edit.audio[i]
        beginTrim(TrimStart(a: it.start, b: it.length, c: it.sourceStart))
        guard let d = trim else { return }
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

    private func ruler(width: Double) -> some View {
        let time = preview.time
        let mid = width / 2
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

/// Shown in place of the tool bar while something is carried: drop on Cancel to put it back, on Delete to remove it.
struct TrashZone: View {
    @ObservedObject var dragState: TimelineDragState

    var body: some View {
        HStack(spacing: 10) {
            zone(over: dragState.overCancel, icon: "xmark", title: "Cancel", color: .gray)
                .background(frameReader { dragState.cancelFrame = $0 })
            zone(over: dragState.overTrash, icon: "trash", title: "Delete", color: .red)
                .background(frameReader { dragState.trashFrame = $0 })
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
    }

    private func zone(over: Bool, icon: String, title: String, color: Color) -> some View {
        HStack(spacing: 8) {
            Image(systemName: over && icon == "trash" ? "trash.fill" : icon)
                .font(.system(size: over ? 22 : 18, weight: .semibold))
            Text(over ? (icon == "trash" ? "Release to delete" : "Release to cancel") : title)
                .font(.subheadline.weight(.semibold))
        }
        .foregroundStyle(over ? Color.white : color)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(over ? color : color.opacity(0.14), in: RoundedRectangle(cornerRadius: 12))
        .animation(.easeOut(duration: 0.12), value: over)
    }

    private func frameReader(_ set: @escaping (CGRect) -> Void) -> some View {
        GeometryReader { g in
            Color.clear
                .onAppear { set(g.frame(in: .named("editor"))) }
                .onChange(of: g.frame(in: .named("editor"))) { _, f in set(f) }
        }
    }
}

/// The picked-up item, following the finger.
struct DragGhost: View {
    @ObservedObject var project: Project
    @ObservedObject var dragState: TimelineDragState

    var body: some View {
        if let item = dragState.item, let p = dragState.location {
            let away = dragState.overTrash || dragState.overCancel
            ghost(item)
                .scaleEffect(away ? 0.8 : 1)
                .opacity(away ? 0.6 : 0.95)
                .shadow(radius: 6)
                .position(x: p.x, y: p.y - 44)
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
