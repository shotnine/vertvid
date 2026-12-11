import AVFoundation
import VertVidCore
import SwiftUI
import UIKit

/// One imported video and how it's used in the edit.
struct Clip: Identifiable, Equatable {
    let id = UUID()
    let url: URL
    let name: String
    /// Length of the video track, in seconds.
    let duration: Double
    let naturalSize: CGSize
    let preferredTransform: CGAffineTransform
    let hasAudio: Bool
    let frameRate: Float
    var thumbnail: UIImage?

    var start: Double = 0
    var end: Double
    var muted = false
    var layout = ClipLayout()
    /// Playback speed (0.25…4).
    var speed: Double = 1
    /// Sound level, 0…1 (1 = as recorded; AVFoundation mixes cannot boost).
    var volume: Float = 1

    /// Length of the part of the source that's used.
    var trimmedDuration: Double { max(end - start, 0) }
    /// Length on the timeline, after speed.
    var timelineDuration: Double { segment.length }
    var segment: Segment { Segment(start: start, end: end, speed: speed) }
    var isTrimmed: Bool { start > 0.05 || end < duration - 0.05 }

    /// A copy with a new identity (for duplicating and splitting).
    func cloned() -> Clip {
        var c = Clip(url: url, name: name, duration: duration, naturalSize: naturalSize,
                     preferredTransform: preferredTransform, hasAudio: hasAudio, frameRate: frameRate,
                     thumbnail: thumbnail, end: end)
        c.start = start; c.muted = muted; c.layout = layout; c.speed = speed; c.volume = volume
        return c
    }
    var natural2: Size2 { Size2(naturalSize.width, naturalSize.height) }
    var preferred2: Affine { Affine(preferredTransform) }
    /// Display size after the recorded orientation and the user's rotation.
    var displaySize: Size2 { Layout.displaySize(natural: natural2, preferred: preferred2, quarterTurns: layout.quarterTurns) }

    static func == (l: Clip, r: Clip) -> Bool {
        l.id == r.id && l.start == r.start && l.end == r.end && l.muted == r.muted && l.layout == r.layout
            && l.speed == r.speed && l.volume == r.volume
            && l.thumbnail === r.thumbnail
    }

    /// Reads a video file's properties and makes a thumbnail.
    static func load(url: URL, name: String) async throws -> Clip {
        let asset = AVURLAsset(url: url, options: [AVURLAssetPreferPreciseDurationAndTimingKey: true])
        guard let track = try await asset.loadTracks(withMediaType: .video).first else {
            throw ClipError.noVideo(name)
        }
        let (size, transform, range, fps) = try await track.load(.naturalSize, .preferredTransform, .timeRange, .nominalFrameRate)
        let audio = try await asset.loadTracks(withMediaType: .audio)
        let duration = range.duration.seconds
        guard duration.isFinite, duration > 0 else { throw ClipError.noVideo(name) }

        let gen = AVAssetImageGenerator(asset: asset)
        gen.appliesPreferredTrackTransform = true
        gen.maximumSize = CGSize(width: 240, height: 240)
        let thumb = try? await gen.image(at: CMTime(seconds: min(0.5, duration / 2), preferredTimescale: 600)).image

        return Clip(url: url, name: name, duration: duration, naturalSize: size, preferredTransform: transform,
                    hasAudio: !audio.isEmpty, frameRate: fps, thumbnail: thumb.map { UIImage(cgImage: $0) }, end: duration)
    }
}

enum ClipError: LocalizedError {
    case noVideo(String)
    case noClips
    case exportFailed(String)
    var errorDescription: String? {
        switch self {
        case let .noVideo(n): return "\(n) has no video track the app can read."
        case .noClips: return "Add some clips first."
        case let .exportFailed(m): return "Export failed: \(m)"
        }
    }
}

enum Codec: String, CaseIterable, Identifiable {
    case hevc, h264
    var id: String { rawValue }
    var label: String { self == .hevc ? "HEVC (smaller)" : "H.264 (plays anywhere)" }
}

enum FrameRateChoice: Int, CaseIterable, Identifiable {
    case auto = 0, fps24 = 24, fps30 = 30, fps60 = 60
    var id: Int { rawValue }
    var label: String { self == .auto ? "Auto" : "\(rawValue) fps" }
}

/// Everything that decides what the output looks like.
struct EditSettings: Equatable {
    var clips: [Clip] = []
    var aspect: AspectChoice = .original
    var removeAudio = false
    /// Add a silent sound track when the video would otherwise have none (App Store previews need one).
    var silentAudio = false
    var background: CGColor = UIColor.black.cgColor

    static func == (l: EditSettings, r: EditSettings) -> Bool {
        l.clips == r.clips && l.aspect == r.aspect && l.removeAudio == r.removeAudio && l.silentAudio == r.silentAudio && l.background == r.background
    }

    /// The same edit with framing and bar colour stripped: when only those change, the preview
    /// re-frames in place instead of rebuilding.
    var structural: EditSettings {
        var e = self
        for i in e.clips.indices {
            let turns = e.clips[i].layout.quarterTurns
            e.clips[i].layout = ClipLayout()
            e.clips[i].layout.quarterTurns = turns
        }
        e.background = UIColor.black.cgColor
        return e
    }

    /// The first clip's shape is the reference for "Original" and for the source resolution.
    var reference: Size2 { clips.first?.displaySize ?? Size2(1080, 1920) }

    func canvas(_ resolution: Resolution) -> Size2 {
        Canvas.size(aspect: aspect, reference: reference, resolution: resolution)
    }

    var totalDuration: Double { TimelineMath.total(segments) }
    var segments: [Segment] { clips.map(\.segment) }
    var clipStarts: [Double] { TimelineMath.starts(segments) }

    /// Highest clip frame rate, rounded to a standard rate (screen recordings are often variable, up to 60).
    var autoFrameRate: Int32 {
        let top = clips.map(\.frameRate).max() ?? 30
        if top > 48 { return 60 }
        if top > 0, top < 26 { return 24 }
        return 30
    }
}

@MainActor
final class Project: ObservableObject {
    @Published var edit = EditSettings() {
        didSet { if !restoring { scheduleCommit() } }
    }
    @Published var resolution: Resolution = .source
    @Published var codec: Codec = .hevc
    @Published var frameRate: FrameRateChoice = .auto
    @Published var importing = 0
    @Published var error: String?
    @Published var selection: UUID?

    var backgroundColor: Color {
        get { Color(cgColor: edit.background) }
        set { edit.background = UIColor(newValue).cgColor }
    }

    var selectedIndex: Int? { selection.flatMap { id in edit.clips.firstIndex { $0.id == id } } }

    nonisolated static let importDir: URL = {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("Imports", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }()

    /// Adds already-copied files after the selected clip (or at the end), keeping their order.
    func add(urls: [(URL, String)]) async {
        importing += urls.count
        var loaded: [Clip] = []
        for (url, name) in urls {
            do { loaded.append(try await Clip.load(url: url, name: name)) }
            catch { self.error = error.localizedDescription }
            importing -= 1
        }
        let at = selectedIndex.map { $0 + 1 } ?? edit.clips.count
        edit.clips.insert(contentsOf: loaded, at: at)
    }

    func remove(_ clip: Clip) {
        edit.clips.removeAll { $0.id == clip.id }
        if selection == clip.id { selection = nil }
    }

    func duplicate(_ clip: Clip) {
        guard let i = edit.clips.firstIndex(where: { $0.id == clip.id }) else { return }
        let copy = clip.cloned()
        edit.clips.insert(copy, at: i + 1)
        selection = copy.id
    }

    /// Cuts the clip under the playhead in two. Returns false if the playhead is too close to a cut.
    @discardableResult
    func split(at time: Double) -> Bool {
        guard let (i, offset) = TimelineMath.locate(edit.segments, time: time),
              let cut = TimelineMath.splitPoint(edit.clips[i].segment, offset: offset) else { return false }
        var right = edit.clips[i].cloned()
        right.start = cut
        edit.clips[i].end = cut
        edit.clips.insert(right, at: i + 1)
        selection = right.id
        return true
    }

    func clear() {
        edit.clips = []
        selection = nil
    }

    /// Picks a shape; App Store preview sizes also switch export to what App Store Connect accepts.
    func setAspect(_ choice: AspectChoice) {
        edit.aspect = choice
        if choice.isAppStorePreview {
            codec = .h264
            frameRate = .fps30
            edit.silentAudio = true
        }
    }

    /// Back to automatic best fit, centred.
    func autoFitAll() {
        for i in edit.clips.indices { edit.clips[i].layout.resetFraming() }
    }

    func setModeForAll(_ mode: FitMode) {
        for i in edit.clips.indices {
            edit.clips[i].layout.auto = false
            edit.clips[i].layout.mode = mode
            edit.clips[i].layout.zoom = 1
            edit.clips[i].layout.offsetX = 0
            edit.clips[i].layout.offsetY = 0
        }
    }

    // MARK: Undo
    // Every change to `edit` becomes an undo step once it settles (or when a drag ends), so slider drags
    // and handle drags undo in one go. Imported files stay in tmp until next launch so undo can bring clips back.

    @Published private(set) var canUndo = false
    @Published private(set) var canRedo = false
    private var undoStack: [EditSettings] = []
    private var redoStack: [EditSettings] = []
    private var committed = EditSettings()
    private var restoring = false
    private var commitTask: Task<Void, Never>?

    /// While true (a drag is in progress) changes are not committed.
    var interacting = false {
        didSet { if !interacting { commitNow() } }
    }

    private func scheduleCommit() {
        commitTask?.cancel()
        commitTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 600_000_000)
            guard !Task.isCancelled else { return }
            self?.commitNow()
        }
    }

    func commitNow() {
        commitTask?.cancel()
        guard !interacting, edit != committed else { return }
        undoStack.append(committed)
        if undoStack.count > 200 { undoStack.removeFirst() }
        committed = edit
        redoStack = []
        refreshFlags()
    }

    func undo() {
        commitNow()
        guard let previous = undoStack.popLast() else { return }
        redoStack.append(edit)
        restore(previous)
    }

    func redo() {
        guard let next = redoStack.popLast() else { return }
        undoStack.append(edit)
        restore(next)
    }

    private func restore(_ s: EditSettings) {
        restoring = true
        edit = s
        committed = s
        restoring = false
        if let sel = selection, !s.clips.contains(where: { $0.id == sel }) { selection = nil }
        refreshFlags()
    }

    private func refreshFlags() {
        canUndo = !undoStack.isEmpty
        canRedo = !redoStack.isEmpty
    }
}

extension ClipLayout {
    /// Auto best fit, centred, keeping rotation and flip.
    mutating func resetFraming() {
        auto = true; mode = .fit; zoom = 1; offsetX = 0; offsetY = 0
    }
}

extension Clip {
    /// This clip's framing with Auto resolved for the canvas.
    func effectiveLayout(_ canvas: Size2) -> ClipLayout {
        Layout.effective(layout, natural: natural2, preferred: preferred2, canvas: canvas)
    }
    func scaledSize(_ canvas: Size2) -> Size2 {
        Layout.scaledSize(natural: natural2, preferred: preferred2, layout: layout, canvas: canvas)
    }
}

extension Affine {
    init(_ t: CGAffineTransform) {
        self.init(a: t.a, b: t.b, c: t.c, d: t.d, tx: t.tx, ty: t.ty)
    }
    var cg: CGAffineTransform { CGAffineTransform(a: a, b: b, c: c, d: d, tx: tx, ty: ty) }
}

extension Size2 {
    var cg: CGSize { CGSize(width: w, height: h) }
}

func formatTime(_ s: Double) -> String {
    guard s.isFinite else { return "0:00" }
    let t = max(s, 0)
    let m = Int(t) / 60, sec = t - Double(m * 60)
    return m > 0 ? String(format: "%d:%04.1f", m, sec) : String(format: "%.1fs", sec)
}
