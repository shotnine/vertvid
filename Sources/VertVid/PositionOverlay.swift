import SwiftUI
import UIKit
import VertVidCore

/// Drawn over the preview while a clip is selected: shows where the clip sits on the canvas, and lets you
/// drag it to move, pinch to zoom and twist to turn it in quarter turns. Snaps to the centre and to the canvas edges.
struct PositionOverlay: View {
    @ObservedObject var project: Project
    @ObservedObject var preview: PreviewModel
    let clipID: UUID
    /// Looked up by id each time: the clip may have moved or been deleted since this view was made.
    private var index: ClipRef { project.ref(for: clipID) ?? .main(-1) }
    /// Full-size output canvas.
    let canvas: Size2

    @State private var base: ClipLayout?
    @State private var dragging = false
    @State private var pinching = false
    @State private var rotating = false
    /// Quarter turns when the twist began.
    @State private var baseTurns: Int?
    @State private var snappedX = false
    @State private var snappedY = false
    @State private var showHint = true

    private let snapDistance = 0.015 // of the canvas

    var body: some View {
        if project.has(index) { overlay }
    }

    private var overlay: some View {
        GeometryReader { geo in
            let scale = min(geo.size.width / canvas.w, geo.size.height / canvas.h)
            let rect = CGRect(x: (geo.size.width - canvas.w * scale) / 2, y: (geo.size.height - canvas.h * scale) / 2,
                              width: canvas.w * scale, height: canvas.h * scale)
            let clip = project[index]
            let f = Layout.frame(natural: clip.natural2, preferred: clip.preferred2, layout: clip.layout, canvas: canvas)
            let active = dragging || pinching || rotating

            ZStack(alignment: .topLeading) {
                Color.clear.contentShape(Rectangle())
                // The clip's outline (can run past the canvas when filling or zoomed in).
                Rectangle()
                    .strokeBorder(Color.yellow, style: StrokeStyle(lineWidth: 2, dash: active ? [] : [6, 4]))
                    .frame(width: f.w * scale, height: f.h * scale)
                    .offset(x: rect.minX + f.x * scale, y: rect.minY + f.y * scale)
                // Centre guides while snapped.
                if active && snappedX {
                    Rectangle().fill(Color.yellow.opacity(0.9)).frame(width: 1, height: rect.height)
                        .offset(x: rect.midX, y: rect.minY)
                }
                if active && snappedY {
                    Rectangle().fill(Color.yellow.opacity(0.9)).frame(width: rect.width, height: 1)
                        .offset(x: rect.minX, y: rect.midY)
                }
                if showHint {
                    Text("Drag to move · pinch to zoom · twist to rotate")
                        .font(.caption.weight(.medium))
                        .padding(.horizontal, 10).padding(.vertical, 5)
                        .background(.ultraThinMaterial, in: Capsule())
                        .frame(width: geo.size.width)
                        .offset(y: 8)
                        .allowsHitTesting(false)
                }
            }
            .clipped()
            .gesture(
                DragGesture(minimumDistance: 3)
                    .onChanged { v in
                        begin(); dragging = true
                        move(dx: v.translation.width / rect.width, dy: v.translation.height / rect.height)
                    }
                    .onEnded { _ in dragging = false; end() }
            )
            .simultaneousGesture(
                MagnifyGesture()
                    .onChanged { v in
                        begin(); pinching = true
                        zoom(v.magnification)
                    }
                    .onEnded { _ in pinching = false; end() }
            )
            .simultaneousGesture(
                RotateGesture(minimumAngleDelta: .degrees(6))
                    .onChanged { v in
                        begin(); rotating = true
                        twist(v.rotation.degrees)
                    }
                    .onEnded { _ in rotating = false; baseTurns = nil; end() }
            )
            .onTapGesture { preview.togglePlay() }
        }
        .task {
            try? await Task.sleep(nanoseconds: 2_500_000_000)
            withAnimation { showHint = false }
        }
    }

    private var clip: Clip { project[index] }

    private func begin() {
        guard base == nil, project.has(index) else { return }
        // Start from what's on screen, so leaving Auto doesn't make the picture jump.
        base = clip.effectiveLayout(canvas)
        project.interacting = true
        preview.pause()
        withAnimation { showHint = false }
    }

    private func end() {
        guard !dragging, !pinching, !rotating else { return }
        base = nil
        snappedX = false; snappedY = false
        project.interacting = false
    }

    private func move(dx: Double, dy: Double) {
        guard var l = base, project.has(index) else { return }
        let current = project[index].layout
        if !current.auto { l.zoom = current.zoom }
        let scaled = Layout.scaledSize(natural: clip.natural2, preferred: clip.preferred2, layout: l, canvas: canvas)
        var x = (base?.offsetX ?? 0) + dx
        var y = (base?.offsetY ?? 0) + dy
        let (sx, hitX) = snap(x, [0, Layout.offset(aligning: .left, scaled: scaled, canvas: canvas),
                                   Layout.offset(aligning: .right, scaled: scaled, canvas: canvas)])
        let (sy, hitY) = snap(y, [0, Layout.offset(aligning: .top, scaled: scaled, canvas: canvas),
                                   Layout.offset(aligning: .bottom, scaled: scaled, canvas: canvas)])
        x = min(max(sx, -Layout.maxOffset), Layout.maxOffset)
        y = min(max(sy, -Layout.maxOffset), Layout.maxOffset)
        if (hitX && !snappedX) || (hitY && !snappedY) { UISelectionFeedbackGenerator().selectionChanged() }
        snappedX = hitX && abs(sx) < 1e-9
        snappedY = hitY && abs(sy) < 1e-9
        l.offsetX = x
        l.offsetY = y
        l.quarterTurns = current.quarterTurns   // a twist may be turning it at the same time
        project[index].layout = l
    }

    private func zoom(_ magnification: Double) {
        guard let b = base, project.has(index) else { return }
        var l = project[index].layout.auto ? b : project[index].layout
        var z = min(max(b.zoom * magnification, 0.2), 5)
        if abs(z - 1) < 0.03 { z = 1 } // snap back to exact fit/fill
        l.auto = false
        l.zoom = z
        l.quarterTurns = project[index].layout.quarterTurns   // a twist may be turning it at the same time
        project[index].layout = l
    }

    /// Turns the clip a quarter turn each time the twist passes 45°, 135°… either way.
    private func twist(_ degrees: Double) {
        guard project.has(index) else { return }
        if baseTurns == nil { baseTurns = project[index].layout.quarterTurns }
        let steps = Int((degrees / 90).rounded())
        let turns = (((baseTurns ?? 0) + steps) % 4 + 4) % 4
        guard turns != project[index].layout.quarterTurns else { return }
        project[index].layout.quarterTurns = turns
        UIImpactFeedbackGenerator(style: .medium).impactOccurred()
    }

    /// Snaps `v` to the nearest target within reach.
    private func snap(_ v: Double, _ targets: [Double]) -> (Double, Bool) {
        guard let t = targets.min(by: { abs($0 - v) < abs($1 - v) }), abs(t - v) < snapDistance else { return (v, false) }
        return (t, true)
    }
}
