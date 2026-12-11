import AVFoundation
import ClipStackCore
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

    var trimmedDuration: Double { max(end - start, 0) }
    var natural2: Size2 { Size2(naturalSize.width, naturalSize.height) }
    var preferred2: Affine { Affine(preferredTransform) }
    /// Display size after the recorded orientation and the user's rotation.
    var displaySize: Size2 { Layout.displaySize(natural: natural2, preferred: preferred2, quarterTurns: layout.quarterTurns) }

    static func == (l: Clip, r: Clip) -> Bool {
        l.id == r.id && l.start == r.start && l.end == r.end && l.muted == r.muted && l.layout == r.layout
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
        case let .noVideo(n): return "\(n) has no video track ClipStack can read."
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
    var background: CGColor = UIColor.black.cgColor

    static func == (l: EditSettings, r: EditSettings) -> Bool {
        l.clips == r.clips && l.aspect == r.aspect && l.removeAudio == r.removeAudio && l.background == r.background
    }

    /// The first clip's shape is the reference for "Original" and for the source resolution.
    var reference: Size2 { clips.first?.displaySize ?? Size2(1080, 1920) }

    func canvas(_ resolution: Resolution) -> Size2 {
        Canvas.size(aspect: aspect, reference: reference, resolution: resolution)
    }

    var totalDuration: Double { clips.reduce(0) { $0 + $1.trimmedDuration } }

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
    @Published var edit = EditSettings()
    @Published var resolution: Resolution = .source
    @Published var codec: Codec = .hevc
    @Published var frameRate: FrameRateChoice = .auto
    @Published var importing = 0
    @Published var error: String?

    var backgroundColor: Color {
        get { Color(cgColor: edit.background) }
        set { edit.background = UIColor(newValue).cgColor }
    }

    nonisolated static let importDir: URL = {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("Imports", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }()

    /// Adds already-copied files, keeping their order.
    func add(urls: [(URL, String)]) async {
        importing += urls.count
        var loaded: [Clip] = []
        for (url, name) in urls {
            do { loaded.append(try await Clip.load(url: url, name: name)) }
            catch { self.error = error.localizedDescription }
            importing -= 1
        }
        edit.clips.append(contentsOf: loaded)
    }

    func remove(_ clip: Clip) {
        edit.clips.removeAll { $0.id == clip.id }
        removeFileIfUnused(clip.url)
    }

    func duplicate(_ clip: Clip) {
        guard let i = edit.clips.firstIndex(where: { $0.id == clip.id }) else { return }
        var copy = Clip(url: clip.url, name: clip.name, duration: clip.duration, naturalSize: clip.naturalSize,
                        preferredTransform: clip.preferredTransform, hasAudio: clip.hasAudio,
                        frameRate: clip.frameRate, thumbnail: clip.thumbnail, end: clip.end)
        copy.start = clip.start; copy.muted = clip.muted; copy.layout = clip.layout
        edit.clips.insert(copy, at: i + 1)
    }

    func clear() {
        let urls = edit.clips.map(\.url)
        edit.clips = []
        urls.forEach(removeFileIfUnused)
    }

    func setModeForAll(_ mode: FitMode) {
        for i in edit.clips.indices {
            edit.clips[i].layout.mode = mode
            edit.clips[i].layout.zoom = 1
            edit.clips[i].layout.offsetX = 0
            edit.clips[i].layout.offsetY = 0
        }
    }

    private func removeFileIfUnused(_ url: URL) {
        guard !edit.clips.contains(where: { $0.url == url }) else { return }
        try? FileManager.default.removeItem(at: url)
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
