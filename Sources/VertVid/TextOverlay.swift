import SwiftUI
import UIKit
import VertVidCore

/// Where the canvas sits inside the preview view.
struct CanvasFit {
    let rect: CGRect
    let canvas: Size2
    var scale: Double { rect.width / canvas.w }

    init(size: CGSize, canvas: Size2) {
        let s = min(size.width / canvas.w, size.height / canvas.h)
        rect = CGRect(x: (size.width - canvas.w * s) / 2, y: (size.height - canvas.h * s) / 2,
                      width: canvas.w * s, height: canvas.h * s)
        self.canvas = canvas
    }

    /// A text's centre, size (before rotation) and rotation, in view points.
    func frame(of item: TextItem) -> (center: CGPoint, size: CGSize, angle: Double) {
        let s = TextRenderer.size(item, canvas: canvas)
        return (CGPoint(x: rect.minX + item.centerX * rect.width, y: rect.minY + item.centerY * rect.height),
                CGSize(width: s.width * item.scale * scale, height: s.height * item.scale * scale), item.rotation)
    }

    func hits(_ item: TextItem, _ p: CGPoint, slop: Double = 10) -> Bool {
        let f = frame(of: item)
        // Undo the rotation, then test against the upright box.
        let dx = p.x - f.center.x, dy = p.y - f.center.y
        let c = cos(-f.angle), s = sin(-f.angle)
        let x = dx * c - dy * s, y = dx * s + dy * c
        return abs(x) <= f.size.width / 2 + slop && abs(y) <= f.size.height / 2 + slop
    }
}

/// Over the preview when nothing (or a clip) isn't being framed: tap a text to select it, tap elsewhere to play/pause.
struct PreviewTapLayer: View {
    @ObservedObject var project: Project
    @ObservedObject var preview: PreviewModel
    let canvas: Size2

    var body: some View {
        GeometryReader { geo in
            let fit = CanvasFit(size: geo.size, canvas: canvas)
            Color.clear
                .contentShape(Rectangle())
                .onTapGesture(coordinateSpace: .local) { p in
                    let t = preview.time
                    let hit = project.edit.texts.last { item in
                        TextMotion.state(at: t, start: item.start, length: item.length, animIn: .none, animOut: .none).visible
                            && fit.hits(item, p)
                    }
                    if let hit { project.selection = .text(hit.id) } else { preview.togglePlay() }
                }
        }
    }
}

/// Drawn over the preview while a text is selected: drag to move, pinch to resize, twist to rotate,
/// tap the text to edit it. Snaps to the centre lines and to upright.
struct TextOverlay: View {
    @ObservedObject var project: Project
    @ObservedObject var preview: PreviewModel
    let textID: UUID
    /// Looked up by id each time: the text may have been deleted since this view was made.
    private var index: Int { project.edit.texts.firstIndex { $0.id == textID } ?? -1 }
    private var exists: Bool { project.edit.texts.indices.contains(index) }
    let canvas: Size2
    var onEdit: () -> Void

    @State private var base: TextItem?
    @State private var dragging = false
    @State private var pinching = false
    @State private var rotating = false
    @State private var snapX = false
    @State private var snapY = false

    var body: some View {
        if exists { overlay }
    }

    private var overlay: some View {
        GeometryReader { geo in
            let fit = CanvasFit(size: geo.size, canvas: canvas)
            let item = project.edit.texts[index]
            let f = fit.frame(of: item)
            let shown = TextMotion.state(at: preview.time, start: item.start, length: item.length,
                                         animIn: .none, animOut: .none).visible

            ZStack(alignment: .topLeading) {
                Color.clear.contentShape(Rectangle())
                RoundedRectangle(cornerRadius: 4)
                    .strokeBorder(Color.yellow, style: StrokeStyle(lineWidth: 1.5, dash: [5, 3]))
                    .frame(width: f.size.width + 12, height: f.size.height + 12)
                    .rotationEffect(.radians(f.angle))
                    .position(f.center)
                    .opacity(shown ? 1 : 0.4)
                if (dragging || pinching) && snapX {
                    Rectangle().fill(Color.yellow).frame(width: 1, height: fit.rect.height)
                        .position(x: fit.rect.midX, y: fit.rect.midY)
                }
                if (dragging || pinching) && snapY {
                    Rectangle().fill(Color.yellow).frame(width: fit.rect.width, height: 1)
                        .position(x: fit.rect.midX, y: fit.rect.midY)
                }
                if !shown {
                    Text("This text isn't showing at the playhead")
                        .font(.caption).padding(.horizontal, 10).padding(.vertical, 5)
                        .background(.ultraThinMaterial, in: Capsule())
                        .frame(width: geo.size.width).offset(y: 8)
                }
            }
            .gesture(
                DragGesture(minimumDistance: 2)
                    .onChanged { v in
                        begin(); dragging = true
                        guard let b = base else { return }
                        var x = b.centerX + v.translation.width / fit.rect.width
                        var y = b.centerY + v.translation.height / fit.rect.height
                        let nx = abs(x - 0.5) < 0.015, ny = abs(y - 0.5) < 0.015
                        if (nx && !snapX) || (ny && !snapY) { UISelectionFeedbackGenerator().selectionChanged() }
                        snapX = nx; snapY = ny
                        if nx { x = 0.5 }
                        if ny { y = 0.5 }
                        if exists { project.edit.texts[index].centerX = min(max(x, -0.2), 1.2) }
                        if exists { project.edit.texts[index].centerY = min(max(y, -0.2), 1.2) }
                    }
                    .onEnded { _ in dragging = false; end() }
            )
            .simultaneousGesture(
                MagnifyGesture()
                    .onChanged { v in
                        begin(); pinching = true
                        guard let b = base else { return }
                        if exists { project.edit.texts[index].scale = min(max(b.scale * v.magnification, 0.15), 8) }
                    }
                    .onEnded { _ in pinching = false; end() }
            )
            .simultaneousGesture(
                RotateGesture()
                    .onChanged { v in
                        begin(); rotating = true
                        guard let b = base else { return }
                        var a = b.rotation + v.rotation.radians
                        // Snap to upright and right angles.
                        for target in [0.0, .pi / 2, -.pi / 2, .pi, -.pi] where abs(a - target) < 0.07 { a = target }
                        if exists { project.edit.texts[index].rotation = a }
                    }
                    .onEnded { _ in rotating = false; end() }
            )
            .onTapGesture(coordinateSpace: .local) { p in
                if fit.hits(item, p) { onEdit() } else { project.selection = nil }
            }
        }
    }

    private func begin() {
        guard base == nil, project.edit.texts.indices.contains(index) else { return }
        base = project.edit.texts[index]
        project.interacting = true
        preview.pause()
    }

    private func end() {
        guard !dragging, !pinching, !rotating else { return }
        base = nil
        snapX = false; snapY = false
        project.interacting = false
    }
}
