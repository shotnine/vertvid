import AVFoundation
import SwiftUI
import UIKit
import VertVidCore

// MARK: - Media storage

enum Media {
    /// Imported videos, music and voiceovers. Kept between launches so projects survive.
    static let dir: URL = {
        let d = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Media", isDirectory: true)
        try? FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
        return d
    }()

    static func url(_ fileName: String) -> URL { dir.appendingPathComponent(fileName) }

    static let projectFile = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("project.json")

    /// Copies a file into the media folder under a unique name and returns the new file name.
    static func copyIn(_ source: URL, defaultExtension: String = "mov") throws -> String {
        let ext = source.pathExtension.isEmpty ? defaultExtension : source.pathExtension
        let name = "\(UUID().uuidString).\(ext)"
        try FileManager.default.copyItem(at: source, to: url(name))
        return name
    }

    /// Deletes media files no edit (current state or undo history) refers to.
    static func removeUnused(keeping names: Set<String>) {
        let files = (try? FileManager.default.contentsOfDirectory(atPath: dir.path)) ?? []
        for f in files where !names.contains(f) {
            try? FileManager.default.removeItem(at: url(f))
        }
    }
}

// MARK: - Colour

struct RGBA: Equatable, Hashable, Codable {
    var r: Double, g: Double, b: Double, a: Double = 1

    static let white = RGBA(r: 1, g: 1, b: 1)
    static let black = RGBA(r: 0, g: 0, b: 0)

    init(r: Double, g: Double, b: Double, a: Double = 1) { self.r = r; self.g = g; self.b = b; self.a = a }
    init(_ color: Color) { self.init(UIColor(color)) }
    init(_ ui: UIColor) {
        var r: CGFloat = 0, g: CGFloat = 0, b: CGFloat = 0, a: CGFloat = 0
        ui.getRed(&r, green: &g, blue: &b, alpha: &a)
        self.init(r: Double(r), g: Double(g), b: Double(b), a: Double(a))
    }
    init(hex: UInt32) {
        self.init(r: Double((hex >> 16) & 0xFF) / 255, g: Double((hex >> 8) & 0xFF) / 255, b: Double(hex & 0xFF) / 255)
    }

    var ui: UIColor { UIColor(red: r, green: g, blue: b, alpha: a) }
    var cg: CGColor { ui.cgColor }
    var color: Color { Color(ui) }
    /// Black or white, whichever reads better on this colour.
    var contrasting: RGBA { (0.299 * r + 0.587 * g + 0.114 * b) > 0.6 ? .black : .white }
}

// MARK: - Clips

enum FilterKind: String, Codable, CaseIterable {
    case none, vivid, warm, cool, mono, noir, fade, chrome, instant, process, tonal, transfer, sepia, dramatic

    var label: String {
        switch self {
        case .none: return "None"
        default: return rawValue.prefix(1).uppercased() + rawValue.dropFirst()
        }
    }
}

struct Adjustments: Equatable, Codable {
    var brightness = 0.0   // -0.5…0.5
    var contrast = 1.0     // 0.5…1.5
    var saturation = 1.0   // 0…2
    var warmth = 0.0       // -1…1
    var vignette = 0.0     // 0…2
    var isDefault: Bool { self == Adjustments() }
}

/// One imported video and how it's used in the edit.
struct Clip: Identifiable, Equatable, Codable {
    var id = UUID()
    var fileName: String
    var name: String
    /// Length of the video track, in seconds.
    var duration: Double
    var naturalSize: CGSize
    var preferredTransform: CGAffineTransform
    var hasAudio: Bool
    var frameRate: Float

    var start: Double = 0
    var end: Double
    var muted = false
    var layout = ClipLayout()
    /// Playback speed (0.25…4).
    var speed: Double = 1
    /// Sound level, 0…1 (1 = as recorded; AVFoundation mixes cannot boost).
    var volume: Float = 1
    var filter: FilterKind = .none
    var filterAmount = 1.0
    var adjust = Adjustments()
    var kenBurns: KenBurns = .none
    /// Transition into the next clip (main track only).
    var transition = ClipTransition()
    /// Layer clips only: where on the timeline it starts, which layer (0 = just above the main video), opacity.
    var at: Double = 0
    var lane = 0
    var opacity: Double = 1
    /// Layer clips: only show inside this part of the frame (fractions of the canvas), e.g. half for split screen.
    var box: CanvasBox?
    /// Vocal polish for this clip's sound (a singing take's mic).
    var voiceFX = VoiceFX()

    var url: URL { Media.url(fileName) }
    /// Layer clips: where it ends on the timeline.
    var atEnd: Double { at + timelineDuration }
    /// Length of the part of the source that's used.
    var trimmedDuration: Double { max(end - start, 0) }
    /// Length on its own, after speed (before transitions overlap it).
    var timelineDuration: Double { segment.length }
    var segment: Segment { Segment(start: start, end: end, speed: speed, transitionOut: transition.length) }
    var isTrimmed: Bool { start > 0.05 || end < duration - 0.05 }
    var natural2: Size2 { Size2(naturalSize.width, naturalSize.height) }
    var preferred2: Affine { Affine(preferredTransform) }
    /// Display size after the recorded orientation and the user's rotation.
    var displaySize: Size2 { Layout.displaySize(natural: natural2, preferred: preferred2, quarterTurns: layout.quarterTurns) }

    /// A copy with a new identity (for duplicating and splitting).
    func cloned() -> Clip {
        var c = self
        c.id = UUID()
        return c
    }

    /// Reads a video file in the media folder.
    static func load(fileName: String, name: String) async throws -> Clip {
        let asset = AVURLAsset(url: Media.url(fileName), options: [AVURLAssetPreferPreciseDurationAndTimingKey: true])
        guard let track = try await asset.loadTracks(withMediaType: .video).first else {
            throw ClipError.noVideo(name)
        }
        let (size, transform, range, fps) = try await track.load(.naturalSize, .preferredTransform, .timeRange, .nominalFrameRate)
        let audio = try await asset.loadTracks(withMediaType: .audio)
        let duration = range.duration.seconds
        guard duration.isFinite, duration > 0 else { throw ClipError.noVideo(name) }
        return Clip(fileName: fileName, name: name, duration: duration, naturalSize: size, preferredTransform: transform,
                    hasAudio: !audio.isEmpty, frameRate: fps, end: duration)
    }
}

// MARK: - Text

enum TextFont: String, Codable, CaseIterable {
    case classic, bold, heavy, rounded, serif, mono, condensed, typewriter, marker, chalk, script, futura, didot, noteworthy

    var label: String {
        switch self {
        case .classic: return "Classic"
        case .bold: return "Bold"
        case .heavy: return "Strong"
        case .rounded: return "Rounded"
        case .serif: return "Serif"
        case .mono: return "Mono"
        case .condensed: return "Condensed"
        case .typewriter: return "Typewriter"
        case .marker: return "Marker"
        case .chalk: return "Chalk"
        case .script: return "Script"
        case .futura: return "Modern"
        case .didot: return "Elegant"
        case .noteworthy: return "Note"
        }
    }

    func font(size: CGFloat) -> UIFont {
        func system(_ w: UIFont.Weight, _ design: UIFontDescriptor.SystemDesign = .default) -> UIFont {
            let base = UIFont.systemFont(ofSize: size, weight: w)
            return base.fontDescriptor.withDesign(design).map { UIFont(descriptor: $0, size: size) } ?? base
        }
        func named(_ n: String, fallback: UIFont.Weight = .bold) -> UIFont {
            UIFont(name: n, size: size) ?? UIFont.systemFont(ofSize: size, weight: fallback)
        }
        switch self {
        case .classic: return system(.medium)
        case .bold: return system(.bold)
        case .heavy: return system(.black)
        case .rounded: return system(.heavy, .rounded)
        case .serif: return system(.semibold, .serif)
        case .mono: return system(.semibold, .monospaced)
        case .condensed: return named("AvenirNextCondensed-Heavy")
        case .typewriter: return named("AmericanTypewriter-Semibold")
        case .marker: return named("MarkerFelt-Wide")
        case .chalk: return named("ChalkboardSE-Bold")
        case .script: return named("SnellRoundhand-Black")
        case .futura: return named("Futura-Bold")
        case .didot: return named("Didot-Bold")
        case .noteworthy: return named("Noteworthy-Bold")
        }
    }
}

enum TextBackground: String, Codable, CaseIterable {
    case none, solid, soft
    var label: String { ["none": "No box", "solid": "Box", "soft": "See-through box"][rawValue] ?? rawValue }
}

enum TextAlign: String, Codable, CaseIterable {
    case left, center, right
    var ns: NSTextAlignment { self == .left ? .left : self == .right ? .right : .center }
    var icon: String { self == .left ? "text.alignleft" : self == .right ? "text.alignright" : "text.aligncenter" }
}

struct TextItem: Identifiable, Equatable, Codable {
    var id = UUID()
    var text = "Your text"
    var font: TextFont = .bold
    var color: RGBA = .white
    var background: TextBackground = .none
    /// Box colour (when there's a box).
    var boxColor: RGBA = .black
    var outline = false
    var shadow = true
    var glow = false
    var align: TextAlign = .center
    /// Font size in points on a 1080-pixel-wide (short side) canvas.
    var size = 72.0
    /// Centre, as fractions of the canvas.
    var centerX = 0.5
    var centerY = 0.5
    var scale = 1.0
    /// Radians, clockwise.
    var rotation = 0.0
    /// Timeline time and length in seconds.
    var start = 0.0
    var length = 3.0
    var animIn: TextAnimation = .fade
    var animOut: TextAnimation = .fade
    /// Row on the timeline (and stacking: higher rows draw on top).
    var lane = 0
    /// Made by Auto Captions (so they can be restyled or replaced together).
    var caption = false
    /// The translated line under an auto caption (`caption` is true as well).
    var translation = false

    var end: Double { start + length }

    /// Everything that changes how the text looks (not where or when), for caching rendered images.
    var styleKey: String {
        "\(text)|\(font.rawValue)|\(color)|\(background.rawValue)|\(boxColor)|\(outline)|\(shadow)|\(glow)|\(align.rawValue)|\(size)"
    }
}

// MARK: - Audio

enum AudioKind: String, Codable {
    case music, voice, extracted
    var icon: String { self == .voice ? "mic.fill" : "music.note" }
}

/// A rectangle as fractions of the canvas (top-left origin).
struct CanvasBox: Equatable, Codable {
    var x: Double, y: Double, w: Double, h: Double
    static let topHalf = CanvasBox(x: 0, y: 0, w: 1, h: 0.5)
    static let bottomHalf = CanvasBox(x: 0, y: 0.5, w: 1, h: 0.5)
    static let leftHalf = CanvasBox(x: 0, y: 0, w: 0.5, h: 1)
    static let rightHalf = CanvasBox(x: 0.5, y: 0, w: 0.5, h: 1)
}

/// Points at a clip on the main track or on a layer.
enum ClipRef: Equatable {
    case main(Int)
    case overlay(Int)
}

struct AudioItem: Identifiable, Equatable, Codable {
    var id = UUID()
    var fileName: String
    var name: String
    var kind: AudioKind = .music
    /// Length of the audio file.
    var sourceDuration: Double
    /// Where in the file to begin.
    var sourceStart = 0.0
    /// Timeline position and length.
    var start = 0.0
    var length: Double
    var volume: Float = 1
    var fadeIn = 0.0
    var fadeOut = 0.0
    /// Repeat the song to fill the length.
    var loop = false
    /// Row on the timeline.
    var lane = 0
    /// Voiceovers: vocal polish. Songs: room for the voice.
    var voiceFX = VoiceFX()
    var songFX = SongFX()

    var url: URL { Media.url(fileName) }
    var end: Double { start + length }
    /// Longest it can be without looping.
    var maxLength: Double { loop ? .infinity : max(sourceDuration - sourceStart, 0.1) }

    func cloned() -> AudioItem { var c = self; c.id = UUID(); return c }

    static func load(fileName: String, name: String, kind: AudioKind) async throws -> AudioItem {
        let asset = AVURLAsset(url: Media.url(fileName))
        guard let track = try await asset.loadTracks(withMediaType: .audio).first else {
            throw ClipError.noAudio(name)
        }
        let d = try await track.load(.timeRange).duration.seconds
        guard d.isFinite, d > 0 else { throw ClipError.noAudio(name) }
        return AudioItem(fileName: fileName, name: name, kind: kind, sourceDuration: d, length: d)
    }
}

// MARK: - Errors and settings

enum ClipError: LocalizedError {
    case noVideo(String)
    case noAudio(String)
    case noClips
    case exportFailed(String)
    var errorDescription: String? {
        switch self {
        case let .noVideo(n): return "\(n) has no video track the app can read."
        case let .noAudio(n): return "\(n) has no sound the app can read."
        case .noClips: return "Add some clips first."
        case let .exportFailed(m): return "Export failed: \(m)"
        }
    }
}

enum Codec: String, CaseIterable, Identifiable, Codable {
    case hevc, h264
    var id: String { rawValue }
    var label: String { self == .hevc ? "HEVC (smaller)" : "H.264 (plays anywhere)" }
}

enum FrameRateChoice: Int, CaseIterable, Identifiable, Codable {
    case auto = 0, fps24 = 24, fps30 = 30, fps60 = 60
    var id: Int { rawValue }
    var label: String { self == .auto ? "Auto" : "\(rawValue) fps" }
}

/// Everything that decides what the output looks like.
struct EditSettings: Equatable, Codable {
    var clips: [Clip] = []
    /// Clips on video layers above the main track (picture in picture, cutaways).
    var overlays: [Clip] = []
    var texts: [TextItem] = []
    var audio: [AudioItem] = []
    var aspect: AspectChoice = .original
    /// Turns off the clips' own sound (music and voiceover still play).
    var removeAudio = false
    /// Add a silent sound track when the video would otherwise have none (App Store previews need one).
    var silentAudio = false
    var background: RGBA = .black
    /// Lyrics or script pasted in Auto Captions: captions follow its words and lines.
    var captionScript = ""

    /// The same edit with everything that the compositor can change in place stripped out (framing, looks, text,
    /// bar colour). When only those change, the preview re-renders instead of rebuilding the timeline.
    var structural: EditSettings {
        var e = self
        for i in e.clips.indices {
            let c = e.clips[i]
            e.clips[i].layout = ClipLayout()
            e.clips[i].layout.quarterTurns = c.layout.quarterTurns
            e.clips[i].filter = .none
            e.clips[i].filterAmount = 1
            e.clips[i].adjust = Adjustments()
            e.clips[i].kenBurns = .none
            e.clips[i].transition.kind = c.transition.kind == .none ? .none : .dissolve
        }
        for i in e.overlays.indices {
            e.overlays[i].layout = ClipLayout()
            e.overlays[i].filter = .none
            e.overlays[i].filterAmount = 1
            e.overlays[i].adjust = Adjustments()
            e.overlays[i].kenBurns = .none
            e.overlays[i].opacity = 1
            e.overlays[i].lane = 0
            e.overlays[i].box = nil
        }
        e.texts = []
        e.background = .black
        e.captionScript = ""
        return e
    }

    /// The first clip's shape is the reference for "Original" and for the source resolution.
    var reference: Size2 { clips.first?.displaySize ?? Size2(1080, 1920) }

    func canvas(_ resolution: Resolution) -> Size2 {
        Canvas.size(aspect: aspect, reference: reference, resolution: resolution)
    }

    var segments: [Segment] { clips.map(\.segment) }
    var placements: [Placement] { TimelineMath.placements(segments) }
    var totalDuration: Double { TimelineMath.total(segments) }

    /// Highest clip frame rate, rounded to a standard rate (screen recordings are often variable, up to 60).
    var autoFrameRate: Int32 {
        let top = clips.map(\.frameRate).max() ?? 30
        if top > 48 { return 60 }
        if top > 0, top < 26 { return 24 }
        return 30
    }

    var mediaNames: Set<String> { Set(clips.map(\.fileName) + overlays.map(\.fileName) + audio.map(\.fileName)) }
}

enum Selection: Equatable {
    case clip(UUID)
    case overlay(UUID)
    case text(UUID)
    case audio(UUID)
}

// MARK: - Project

@MainActor
final class Project: ObservableObject {
    @Published var edit = EditSettings() {
        didSet {
            guard !restoring else { return }
            scheduleCommit()
            scheduleSave()
        }
    }
    @Published var resolution: Resolution = .source { didSet { scheduleSave() } }
    @Published var codec: Codec = .hevc { didSet { scheduleSave() } }
    @Published var frameRate: FrameRateChoice = .auto { didSet { scheduleSave() } }
    @Published var importing = 0
    @Published var error: String?
    @Published var selection: Selection? {
        didSet { if case let .text(id)? = selection { lastTextID = id } }
    }
    /// The text worked on most recently (added or selected), for "Text Like Last".
    private(set) var lastTextID: UUID?

    let id: UUID
    @Published var name: String { didSet { scheduleSave() } }
    let created: Date
    /// Where the playhead and zoom were, to resume there.
    var playhead: Double = 0
    var zoom: Double?

    init(id: UUID) {
        self.id = id
        let saved = ProjectStore.load(id)
        name = saved?.name ?? "Untitled"
        created = saved?.created ?? Date()
        if let saved {
            // Drop anything whose file has gone missing.
            var e = saved.edit
            e.clips.removeAll { !FileManager.default.fileExists(atPath: $0.url.path) }
            e.overlays.removeAll { !FileManager.default.fileExists(atPath: $0.url.path) }
            e.audio.removeAll { !FileManager.default.fileExists(atPath: $0.url.path) }
            restoring = true
            edit = e
            committed = e
            restoring = false
            playhead = saved.playhead
            zoom = saved.zoom
            resolution = saved.resolution ?? .source
            codec = saved.codec ?? .hevc
            frameRate = saved.frameRate ?? .auto
        }
    }

    var backgroundColor: Color {
        get { edit.background.color }
        set { edit.background = RGBA(newValue) }
    }

    var selectedClipIndex: Int? {
        if case let .clip(id) = selection { return edit.clips.firstIndex { $0.id == id } }
        return nil
    }
    var selectedOverlayIndex: Int? {
        if case let .overlay(id) = selection { return edit.overlays.firstIndex { $0.id == id } }
        return nil
    }
    /// The selected clip, main or layer.
    var selectedClipRef: ClipRef? {
        if let i = selectedClipIndex { return .main(i) }
        if let i = selectedOverlayIndex { return .overlay(i) }
        return nil
    }

    func ref(for id: UUID) -> ClipRef? {
        if let i = edit.clips.firstIndex(where: { $0.id == id }) { return .main(i) }
        if let i = edit.overlays.firstIndex(where: { $0.id == id }) { return .overlay(i) }
        return nil
    }

    func has(_ ref: ClipRef) -> Bool {
        switch ref {
        case let .main(i): return edit.clips.indices.contains(i)
        case let .overlay(i): return edit.overlays.indices.contains(i)
        }
    }

    subscript(ref: ClipRef) -> Clip {
        get {
            switch ref {
            case let .main(i): return edit.clips[i]
            case let .overlay(i): return edit.overlays[i]
            }
        }
        set {
            switch ref {
            case let .main(i): edit.clips[i] = newValue
            case let .overlay(i): edit.overlays[i] = newValue
            }
        }
    }

    var selectedTextIndex: Int? {
        if case let .text(id) = selection { return edit.texts.firstIndex { $0.id == id } }
        return nil
    }
    var selectedAudioIndex: Int? {
        if case let .audio(id) = selection { return edit.audio.firstIndex { $0.id == id } }
        return nil
    }

    // MARK: Clips

    /// Adds files already in the media folder after the selected clip (or at the end), keeping their order.
    /// As layers, they're placed one after another from `time` on the first free layer.
    func add(files: [(String, String)], asOverlay: Bool = false, at time: Double = 0) async {
        importing += files.count
        var loaded: [Clip] = []
        for (file, name) in files {
            do { loaded.append(try await Clip.load(fileName: file, name: name)) }
            catch { self.error = error.localizedDescription }
            importing -= 1
        }
        guard !loaded.isEmpty else { return }
        if asOverlay {
            var t = time
            for var c in loaded {
                c.layout = .pictureInPicture
                c.at = t
                c.lane = freeLane(edit.overlays.map { ($0.at, $0.atEnd, $0.lane) }, from: t, to: t + c.timelineDuration)
                t += c.timelineDuration
                edit.overlays.append(c)
            }
            if let last = edit.overlays.last { selection = .overlay(last.id) }
        } else {
            let at = selectedClipIndex.map { $0 + 1 } ?? edit.clips.count
            edit.clips.insert(contentsOf: loaded, at: at)
        }
    }

    /// Lowest row with nothing overlapping [from, to).
    func freeLane(_ items: [(Double, Double, Int)], from: Double, to: Double) -> Int {
        var lane = 0
        while items.contains(where: { $0.2 == lane && $0.0 < to && $0.1 > from }) { lane += 1 }
        return lane
    }

    // MARK: Layers

    func removeOverlay(_ id: UUID) {
        edit.overlays.removeAll { $0.id == id }
        if selection == .overlay(id) { selection = nil }
    }

    func duplicateOverlay(_ c: Clip) {
        var copy = c.cloned()
        copy.at = c.atEnd
        copy.lane = freeLane(edit.overlays.map { ($0.at, $0.atEnd, $0.lane) }, from: copy.at, to: copy.atEnd)
        edit.overlays.append(copy)
        selection = .overlay(copy.id)
    }

    /// Cuts a layer clip at a timeline time.
    @discardableResult
    func splitOverlay(_ i: Int, at time: Double) -> Bool {
        let c = edit.overlays[i]
        guard time > c.at, time < c.atEnd,
              let cut = TimelineMath.splitPoint(c.segment, offset: time - c.at) else { return false }
        var right = c.cloned()
        right.start = cut
        right.at = time
        edit.overlays[i].end = cut
        edit.overlays.insert(right, at: i + 1)
        selection = .overlay(right.id)
        return true
    }

    /// Moves a main clip up onto a layer, keeping it where it was on the timeline.
    func moveToOverlay(_ id: UUID, at time: Double? = nil) {
        guard let i = edit.clips.firstIndex(where: { $0.id == id }) else { return }
        var c = edit.clips[i]
        let startTime = time ?? edit.placements[i].start
        remove(c)
        c.transition = ClipTransition()
        c.layout = .pictureInPicture
        c.at = max(0, min(startTime, max(edit.totalDuration - 0.1, 0)))
        c.lane = freeLane(edit.overlays.map { ($0.at, $0.atEnd, $0.lane) }, from: c.at, to: c.atEnd)
        edit.overlays.append(c)
        selection = .overlay(c.id)
    }

    /// Moves a layer clip into the main track at the cut nearest `time`.
    func moveToMain(_ id: UUID, at time: Double) {
        guard let i = edit.overlays.firstIndex(where: { $0.id == id }) else { return }
        var c = edit.overlays.remove(at: i)
        c.layout.resetFraming()
        c.opacity = 1
        let index = insertionIndex(at: time)
        edit.clips.insert(c, at: index)
        selection = .clip(c.id)
    }

    /// Where a clip dropped at `time` goes in the main track (ignoring `excluding`).
    func insertionIndex(at time: Double, excluding: UUID? = nil) -> Int {
        let places = edit.placements
        var n = 0
        for (i, c) in edit.clips.enumerated() where c.id != excluding {
            if (places[i].visibleStart + places[i].visibleEnd) / 2 < time { n += 1 }
        }
        return n
    }

    /// Reorders a main clip by dropping it at a timeline time.
    func moveClip(_ id: UUID, to time: Double) {
        guard let from = edit.clips.firstIndex(where: { $0.id == id }) else { return }
        let to = insertionIndex(at: time, excluding: id)
        let c = edit.clips.remove(at: from)
        edit.clips.insert(c, at: min(to, edit.clips.count))
        // A transition can't hang off the new last clip.
        if let last = edit.clips.indices.last { edit.clips[last].transition = ClipTransition() }
    }

    /// Deletes whatever a selection points at.
    func delete(_ s: Selection) {
        switch s {
        case let .clip(id): if let c = edit.clips.first(where: { $0.id == id }) { remove(c) }
        case let .overlay(id): removeOverlay(id)
        case let .text(id): removeText(id)
        case let .audio(id): removeAudioItem(id)
        }
    }

    func remove(_ clip: Clip) {
        if let i = edit.clips.firstIndex(where: { $0.id == clip.id }) {
            edit.clips.remove(at: i)
            // The clip before it keeps no transition into nothing.
            if i == edit.clips.count, i > 0 { edit.clips[i - 1].transition = ClipTransition() }
        }
        if selection == .clip(clip.id) { selection = nil }
    }

    func duplicate(_ clip: Clip) {
        guard let i = edit.clips.firstIndex(where: { $0.id == clip.id }) else { return }
        let copy = clip.cloned()
        edit.clips.insert(copy, at: i + 1)
        selection = .clip(copy.id)
    }

    /// Cuts the clip under the playhead in two. Returns false if the playhead is too close to a cut.
    @discardableResult
    func split(at time: Double) -> Bool {
        guard let (i, offset) = TimelineMath.locate(edit.segments, time: time),
              let cut = TimelineMath.splitPoint(edit.clips[i].segment, offset: offset) else { return false }
        var right = edit.clips[i].cloned()
        right.start = cut
        edit.clips[i].end = cut
        // The left half now cuts straight to the right half; the right half keeps the old outgoing transition.
        edit.clips[i].transition = ClipTransition()
        edit.clips.insert(right, at: i + 1)
        selection = .clip(right.id)
        return true
    }

    func setTransition(after index: Int, _ t: ClipTransition) {
        guard edit.clips.indices.contains(index), index < edit.clips.count - 1 else { return }
        edit.clips[index].transition = t
    }

    func setTransitionForAll(_ t: ClipTransition) {
        for i in edit.clips.indices.dropLast() { edit.clips[i].transition = t }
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

    // MARK: Text

    @discardableResult
    func addText(at time: Double) -> TextItem {
        var t = TextItem()
        let total = max(edit.totalDuration, 0.5)
        t.start = min(max(time, 0), max(total - 0.5, 0))
        t.length = min(3, total - t.start)
        t.lane = freeLane(edit.texts.map { ($0.start, $0.end, $0.lane) }, from: t.start, to: t.end)
        edit.texts.append(t)
        selection = .text(t.id)
        return t
    }

    /// The text "Text Like Last" copies: the one worked on most recently, else the one closest
    /// before `time` on the timeline, else the last one.
    func styleSource(before time: Double) -> TextItem? {
        if let id = lastTextID, let t = edit.texts.first(where: { $0.id == id }) { return t }
        return edit.texts.filter { $0.start <= time }.max { $0.start < $1.start } ?? edit.texts.last
    }

    /// A new text at `time` with the look, position, size, animations and length of `source`.
    func addText(like source: TextItem, at time: Double) -> TextItem {
        var t = source
        t.id = UUID()
        t.text = "Your text"
        t.caption = false
        t.translation = false
        let total = max(edit.totalDuration, 0.5)
        t.start = min(max(time, 0), max(total - 0.5, 0))
        t.length = min(source.length, total - t.start)
        t.lane = freeLane(edit.texts.map { ($0.start, $0.end, $0.lane) }, from: t.start, to: t.end)
        edit.texts.append(t)
        selection = .text(t.id)
        return t
    }

    func removeText(_ id: UUID) {
        edit.texts.removeAll { $0.id == id }
        if selection == .text(id) { selection = nil }
    }

    func duplicateText(_ item: TextItem) {
        var c = item
        c.id = UUID()
        c.centerY = min(c.centerY + 0.08, 0.95)
        c.lane = freeLane(edit.texts.map { ($0.start, $0.end, $0.lane) }, from: c.start, to: c.end)
        edit.texts.append(c)
        selection = .text(c.id)
    }

    // MARK: Audio

    func addAudio(fileName: String, name: String, kind: AudioKind, at time: Double = 0) async {
        importing += 1
        defer { importing -= 1 }
        do {
            var item = try await AudioItem.load(fileName: fileName, name: name, kind: kind)
            let total = edit.totalDuration
            item.start = min(max(time, 0), max(total - 0.1, 0))
            if kind == .music || kind == .extracted {
                // Music runs to the end of the video, looping if it's short.
                item.loop = item.sourceDuration < total - item.start
                item.length = max(total - item.start, 0.1)
                item.fadeOut = min(1.5, item.length / 4)
            } else {
                item.length = min(item.sourceDuration, max(total - item.start, 0.1))
            }
            item.lane = freeLane(edit.audio.map { ($0.start, $0.end, $0.lane) }, from: item.start, to: item.end)
            edit.audio.append(item)
            selection = .audio(item.id)
        } catch {
            self.error = error.localizedDescription
        }
    }

    func removeAudioItem(_ id: UUID) {
        edit.audio.removeAll { $0.id == id }
        if selection == .audio(id) { selection = nil }
    }

    // MARK: Project

    private var saveTask: Task<Void, Never>?

    private func scheduleSave() {
        saveTask?.cancel()
        saveTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 800_000_000)
            guard !Task.isCancelled else { return }
            self?.saveNow()
        }
    }

    func saveNow() {
        saveTask?.cancel()
        ProjectStore.save(SavedProject(id: id, name: name, created: created, modified: Date(), edit: edit,
                                       playhead: playhead, zoom: zoom, resolution: resolution, codec: codec,
                                       frameRate: frameRate))
    }

    // MARK: Undo
    // Every change to `edit` becomes an undo step once it settles (or when a drag ends), so slider drags
    // and handle drags undo in one go.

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
        scheduleSave()
        switch selection {
        case let .clip(id)? where !s.clips.contains { $0.id == id }: selection = nil
        case let .overlay(id)? where !s.overlays.contains { $0.id == id }: selection = nil
        case let .text(id)? where !s.texts.contains { $0.id == id }: selection = nil
        case let .audio(id)? where !s.audio.contains { $0.id == id }: selection = nil
        default: break
        }
        refreshFlags()
    }

    private func refreshFlags() {
        canUndo = !undoStack.isEmpty
        canRedo = !redoStack.isEmpty
    }
}

extension ClipLayout {
    /// A small picture in the top-right corner, for new layer clips.
    static var pictureInPicture: ClipLayout {
        var l = ClipLayout()
        l.auto = false; l.mode = .fit; l.zoom = 0.42; l.offsetX = 0.22; l.offsetY = -0.24
        return l
    }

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

// MARK: - Decoding older projects

extension KeyedDecodingContainer {
    func value<T: Decodable>(_ key: Key, _ fallback: T) -> T { ((try? decodeIfPresent(T.self, forKey: key)) ?? nil) ?? fallback }
}

extension Clip {
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = c.value(.id, UUID())
        fileName = try c.decode(String.self, forKey: .fileName)
        name = c.value(.name, "Video")
        duration = try c.decode(Double.self, forKey: .duration)
        naturalSize = try c.decode(CGSize.self, forKey: .naturalSize)
        preferredTransform = c.value(.preferredTransform, .identity)
        hasAudio = c.value(.hasAudio, true)
        frameRate = c.value(.frameRate, 30)
        start = c.value(.start, 0)
        end = c.value(.end, duration)
        muted = c.value(.muted, false)
        layout = c.value(.layout, ClipLayout())
        speed = c.value(.speed, 1)
        volume = c.value(.volume, 1)
        filter = c.value(.filter, .none)
        filterAmount = c.value(.filterAmount, 1)
        adjust = c.value(.adjust, Adjustments())
        kenBurns = c.value(.kenBurns, .none)
        transition = c.value(.transition, ClipTransition())
        at = c.value(.at, 0)
        lane = c.value(.lane, 0)
        opacity = c.value(.opacity, 1)
        box = c.value(.box, nil as CanvasBox?)
        voiceFX = c.value(.voiceFX, VoiceFX())
    }
}

extension TextItem {
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let d = TextItem()
        id = c.value(.id, UUID())
        text = c.value(.text, d.text)
        font = c.value(.font, d.font)
        color = c.value(.color, d.color)
        background = c.value(.background, d.background)
        boxColor = c.value(.boxColor, d.boxColor)
        outline = c.value(.outline, d.outline)
        shadow = c.value(.shadow, d.shadow)
        glow = c.value(.glow, d.glow)
        align = c.value(.align, d.align)
        size = c.value(.size, d.size)
        centerX = c.value(.centerX, d.centerX)
        centerY = c.value(.centerY, d.centerY)
        scale = c.value(.scale, d.scale)
        rotation = c.value(.rotation, d.rotation)
        start = c.value(.start, d.start)
        length = c.value(.length, d.length)
        animIn = c.value(.animIn, d.animIn)
        animOut = c.value(.animOut, d.animOut)
        lane = c.value(.lane, 0)
        caption = c.value(.caption, false)
        translation = c.value(.translation, false)
    }
}

extension AudioItem {
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = c.value(.id, UUID())
        fileName = try c.decode(String.self, forKey: .fileName)
        name = c.value(.name, "Audio")
        kind = c.value(.kind, .music)
        sourceDuration = try c.decode(Double.self, forKey: .sourceDuration)
        sourceStart = c.value(.sourceStart, 0)
        start = c.value(.start, 0)
        length = c.value(.length, sourceDuration)
        volume = c.value(.volume, 1)
        fadeIn = c.value(.fadeIn, 0)
        fadeOut = c.value(.fadeOut, 0)
        loop = c.value(.loop, false)
        lane = c.value(.lane, 0)
        voiceFX = c.value(.voiceFX, VoiceFX())
        songFX = c.value(.songFX, SongFX())
    }
}

extension EditSettings {
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        clips = c.value(.clips, [])
        overlays = c.value(.overlays, [])
        texts = c.value(.texts, [])
        audio = c.value(.audio, [])
        aspect = c.value(.aspect, .original)
        removeAudio = c.value(.removeAudio, false)
        silentAudio = c.value(.silentAudio, false)
        background = c.value(.background, .black)
        captionScript = c.value(.captionScript, "")
    }
}
