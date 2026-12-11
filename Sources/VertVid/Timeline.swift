import AVFoundation
import SwiftUI
import UIKit
import VertVidCore

/// iMovie-style timeline: a fixed playhead in the middle over a video lane (filmstrips with transition buttons
/// at each cut), a text lane and an audio lane. Drag to scrub, pinch to zoom, tap to select, drag yellow handles
/// to trim, drag a selected text or audio bar to move it.
struct TimelineStrip: View {
    @ObservedObject var project: Project
    @ObservedObject var preview: PreviewModel
    /// Zoom: points per timeline second.
    @Binding var pps: Double
    var onTransition: (Int) -> Void

    @State private var scrubFrom: Double?
    @State private var pinchFrom: Double?
    @State private var drag: BarDrag?

    private let rulerHeight: CGFloat = 18
    private let rowHeight: CGFloat = 56
    private let laneHeight: CGFloat = 26
    static let minPPS = 4.0, maxPPS = 600.0

    /// Values captured when a handle or bar drag begins.
    private struct BarDrag {
        var a = 0.0, b = 0.0, c = 0.0, time = 0.0
    }

    private var showText: Bool { !project.edit.texts.isEmpty }
    private var showAudio: Bool { !project.edit.audio.isEmpty }
    private var height: CGFloat {
        rulerHeight + 6 + rowHeight + (showText ? laneHeight + 4 : 0) + (showAudio ? laneHeight + 4 : 0) + 8
    }

    var body: some View {
        GeometryReader { geo in
            let width = geo.size.width
            let mid = width / 2
            let time = preview.time
            let x: (Double) -> Double = { mid + ($0 - time) * pps }
            let videoY = rulerHeight + 6
            let textY = videoY + rowHeight + 4
            let audioY = textY + (showText ? laneHeight + 4 : 0)

            ZStack(alignment: .topLeading) {
                Color(.systemBackground).contentShape(Rectangle())
                    .onTapGesture { project.selection = nil }

                ruler(width: width, mid: mid, time: time)
                videoLane(width: width, x: x, y: videoY)
                if showText { textLane(width: width, x: x, y: textY) }
                if showAudio { audioLane(width: width, x: x, y: audioY) }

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
            .gesture(scrubGesture(total: project.edit.totalDuration))
            .simultaneousGesture(
                MagnifyGesture()
                    .onChanged { v in
                        if pinchFrom == nil { pinchFrom = pps }
                        pps = min(max(pinchFrom! * v.magnification, Self.minPPS), Self.maxPPS)
                    }
                    .onEnded { _ in pinchFrom = nil }
            )
        }
        .frame(height: height)
    }

    // MARK: Video lane

    @ViewBuilder
    private func videoLane(width: Double, x: @escaping (Double) -> Double, y: Double) -> some View {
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
                    .contentShape(Rectangle())
                    .onTapGesture { select(.clip(clip.id), from: pl.start, length: pl.length) }
                    .overlay(alignment: .leading) {
                        if selected { handle(height: rowHeight) { trimClip(i, left: true, dx: $0) } end: { trimClipEnded(i, left: true) } }
                    }
                    .overlay(alignment: .trailing) {
                        if selected { handle(height: rowHeight) { trimClip(i, left: false, dx: $0) } end: { trimClipEnded(i, left: false) } }
                    }
                    .offset(x: left, y: y)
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
                .offset(x: cx - 11, y: y + rowHeight / 2 - 11)
                .accessibilityLabel("Transition")
            }
        }
    }

    // MARK: Text and audio lanes

    @ViewBuilder
    private func textLane(width: Double, x: @escaping (Double) -> Double, y: Double) -> some View {
        ForEach(Array(project.edit.texts.enumerated()), id: \.element.id) { i, item in
            let left = x(item.start)
            let w = max(item.length * pps, 6)
            if left + w > -40, left < width + 40 {
                let selected = project.selection == .text(item.id)
                LaneBar(title: item.text.replacingOccurrences(of: "\n", with: " "), icon: "textformat",
                        color: .purple, width: w, height: laneHeight, selected: selected)
                    .onTapGesture { select(.text(item.id), from: item.start, length: item.length) }
                    .highPriorityGesture(moveGesture(enabled: selected) { moveText(i, dx: $0) })
                    .overlay(alignment: .leading) {
                        if selected { handle(height: laneHeight) { trimText(i, left: true, dx: $0) } end: { endDrag() } }
                    }
                    .overlay(alignment: .trailing) {
                        if selected { handle(height: laneHeight) { trimText(i, left: false, dx: $0) } end: { endDrag() } }
                    }
                    .offset(x: left, y: y)
            }
        }
    }

    @ViewBuilder
    private func audioLane(width: Double, x: @escaping (Double) -> Double, y: Double) -> some View {
        ForEach(Array(project.edit.audio.enumerated()), id: \.element.id) { i, item in
            let left = x(item.start)
            let w = max(item.length * pps, 6)
            if left + w > -40, left < width + 40 {
                let selected = project.selection == .audio(item.id)
                LaneBar(title: item.name, icon: item.kind.icon, color: item.kind == .voice ? .orange : .green,
                        width: w, height: laneHeight, selected: selected)
                    .onTapGesture { select(.audio(item.id), from: item.start, length: item.length) }
                    .highPriorityGesture(moveGesture(enabled: selected) { moveAudio(i, dx: $0) })
                    .overlay(alignment: .leading) {
                        if selected { handle(height: laneHeight) { trimAudio(i, left: true, dx: $0) } end: { endDrag() } }
                    }
                    .overlay(alignment: .trailing) {
                        if selected { handle(height: laneHeight) { trimAudio(i, left: false, dx: $0) } end: { endDrag() } }
                    }
                    .offset(x: left, y: y)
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

    // MARK: Scrubbing

    private func scrubGesture(total: Double) -> some Gesture {
        DragGesture(minimumDistance: 4)
            .onChanged { v in
                guard drag == nil, pinchFrom == nil else { return }
                if scrubFrom == nil { scrubFrom = preview.time; preview.pause() }
                let t = min(max(scrubFrom! - v.translation.width / pps, 0), total)
                preview.seek(to: t, exact: false)
            }
            .onEnded { v in
                guard let from = scrubFrom else { return }
                scrubFrom = nil
                let flick = (v.predictedEndTranslation.width - v.translation.width) * 0.4
                let t = min(max(from - (v.translation.width + flick) / pps, 0), total)
                withAnimation(.easeOut(duration: 0.25)) { preview.time = t }
                preview.seek(to: t)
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

    private func moveGesture(enabled: Bool, _ change: @escaping (Double) -> Void) -> some Gesture {
        DragGesture(minimumDistance: enabled ? 3 : 100_000, coordinateSpace: .global)
            .onChanged { if enabled { change($0.translation.width) } }
            .onEnded { _ in if enabled { endDrag() } }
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

    private func moveText(_ i: Int, dx: Double) {
        guard project.edit.texts.indices.contains(i) else { return }
        let it = project.edit.texts[i]
        beginDrag(BarDrag(a: it.start, b: it.length))
        guard let d = drag else { return }
        project.edit.texts[i].start = min(max(d.a + dx / pps, 0), max(project.edit.totalDuration - it.length, 0))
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

    private func moveAudio(_ i: Int, dx: Double) {
        guard project.edit.audio.indices.contains(i) else { return }
        let it = project.edit.audio[i]
        beginDrag(BarDrag(a: it.start, b: it.length))
        guard let d = drag else { return }
        project.edit.audio[i].start = min(max(d.a + dx / pps, 0), max(project.edit.totalDuration - 0.1, 0))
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
            g.maximumSize = CGSize(width: 160, height: 160)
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
