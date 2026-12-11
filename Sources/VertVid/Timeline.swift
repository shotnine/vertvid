import AVFoundation
import SwiftUI
import UIKit
import VertVidCore

/// iMovie-style timeline: clips laid out as filmstrips under a fixed playhead in the middle.
/// Drag to scrub, pinch to zoom, tap a clip to select it, drag its yellow handles to trim.
struct TimelineStrip: View {
    @ObservedObject var project: Project
    @ObservedObject var preview: PreviewModel
    /// Zoom: points per timeline second.
    @Binding var pps: Double

    @State private var scrubFrom: Double?
    @State private var pinchFrom: Double?
    @State private var trim: TrimDrag?

    private let rulerHeight: CGFloat = 18
    private let rowHeight: CGFloat = 58
    static let minPPS = 4.0, maxPPS = 600.0

    private struct TrimDrag {
        let index: Int
        let start: Double, end: Double, time: Double
    }

    var body: some View {
        GeometryReader { geo in
            let width = geo.size.width
            let mid = width / 2
            let clips = project.edit.clips
            let starts = project.edit.clipStarts
            let time = preview.time

            ZStack(alignment: .topLeading) {
                Color(.systemBackground).contentShape(Rectangle())
                    .onTapGesture { project.selection = nil }

                ruler(width: width, mid: mid, time: time)

                ForEach(Array(clips.enumerated()), id: \.element.id) { i, clip in
                    let x = mid + (starts[i] - time) * pps
                    let w = max(clip.timelineDuration * pps, 2)
                    if x + w > -40, x < width + 40 {
                        let selected = project.selection == clip.id
                        ClipFilm(clip: clip, width: w, height: rowHeight, pps: pps,
                                 visible: (-x - 20)...(width - x + 20), selected: selected)
                            .frame(width: w, height: rowHeight)
                            .contentShape(Rectangle())
                            .onTapGesture {
                                project.selection = selected ? nil : clip.id
                                // Bring the playhead into the clip so the preview shows what you're framing.
                                if !selected, time < starts[i] || time >= starts[i] + clip.timelineDuration {
                                    preview.pause()
                                    let t = starts[i] + min(0.1, clip.timelineDuration / 2)
                                    withAnimation(.easeOut(duration: 0.2)) { preview.time = t }
                                    preview.seek(to: t)
                                }
                            }
                            .overlay(alignment: .leading) { if selected { handle(i, left: true) } }
                            .overlay(alignment: .trailing) { if selected { handle(i, left: false) } }
                            .offset(x: x, y: rulerHeight + 6)
                    }
                }

                // Playhead.
                Rectangle()
                    .fill(Color.white)
                    .frame(width: 2, height: rowHeight + 22)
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
        .frame(height: rulerHeight + rowHeight + 18)
    }

    // MARK: Scrubbing

    private func scrubGesture(total: Double) -> some Gesture {
        DragGesture(minimumDistance: 4)
            .onChanged { v in
                guard trim == nil, pinchFrom == nil else { return }
                if scrubFrom == nil { scrubFrom = preview.time; preview.pause() }
                let t = min(max(scrubFrom! - v.translation.width / pps, 0), total)
                preview.seek(to: t, exact: false)
            }
            .onEnded { v in
                guard let from = scrubFrom else { return }
                scrubFrom = nil
                // A little momentum after a flick.
                let flick = (v.predictedEndTranslation.width - v.translation.width) * 0.4
                let t = min(max(from - (v.translation.width + flick) / pps, 0), total)
                withAnimation(.easeOut(duration: 0.25)) { preview.time = t }
                preview.seek(to: t)
            }
    }

    // MARK: Trim handles

    private func handle(_ i: Int, left: Bool) -> some View {
        ZStack {
            RoundedRectangle(cornerRadius: 4).fill(Color.yellow)
            Image(systemName: left ? "chevron.compact.left" : "chevron.compact.right")
                .font(.system(size: 14, weight: .heavy))
                .foregroundStyle(.black)
        }
        .frame(width: 16, height: rowHeight)
        .contentShape(Rectangle().inset(by: -12))
        .highPriorityGesture(
            DragGesture(minimumDistance: 0, coordinateSpace: .global)
                .onChanged { v in trimChanged(i, left: left, dx: v.translation.width) }
                .onEnded { _ in trimEnded(left: left) }
        )
    }

    private func trimChanged(_ i: Int, left: Bool, dx: Double) {
        guard project.edit.clips.indices.contains(i) else { return }
        if trim == nil {
            let c = project.edit.clips[i]
            trim = TrimDrag(index: i, start: c.start, end: c.end, time: preview.time)
            project.interacting = true
            preview.pause()
        }
        guard let d = trim else { return }
        let clip = project.edit.clips[d.index]
        let speed = clip.speed
        if left {
            let s = min(max(d.start + dx / pps * speed, 0), d.end - TimelineMath.minLength)
            project.edit.clips[d.index].start = s
            // Shift the view so the left edge follows the finger and the right edge stays put.
            preview.time = d.time - (s - d.start) / speed
        } else {
            project.edit.clips[d.index].end = min(max(d.end + dx / pps * speed, d.start + TimelineMath.minLength), clip.duration)
        }
    }

    private func trimEnded(left: Bool) {
        guard let d = trim else { return }
        trim = nil
        project.interacting = false
        guard project.edit.clips.indices.contains(d.index) else { return }
        let start = project.edit.clipStarts[d.index]
        let len = project.edit.clips[d.index].timelineDuration
        // Show the new first or last frame.
        let t = left ? start : max(start, start + len - 1.0 / 30)
        withAnimation(.easeOut(duration: 0.2)) { preview.time = t }
        preview.seek(to: t)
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

/// One clip drawn as a strip of frames, with badges for speed and sound.
struct ClipFilm: View {
    let clip: Clip
    let width: Double
    let height: Double
    let pps: Double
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
                    let t = clip.start + (Double(k) + 0.5) * tile / pps * clip.speed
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

    @ViewBuilder private var badges: some View {
        if width > 34 {
            HStack(spacing: 3) {
                if clip.muted || clip.volume == 0 { Image(systemName: "speaker.slash.fill") }
                else if clip.volume < 1 { Image(systemName: "speaker.wave.1.fill") }
                if clip.speed != 1 { Text(speedLabel(clip.speed)) }
                if clip.layout.mode == .fill { Image(systemName: "crop") }
            }
            .font(.system(size: 10, weight: .bold))
            .foregroundStyle(.white)
            .padding(.horizontal, 4).padding(.vertical, 2)
            .background(.black.opacity(0.55), in: Capsule())
            .opacity(clip.muted || clip.volume < 1 || clip.speed != 1 || clip.layout.mode == .fill ? 1 : 0)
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
