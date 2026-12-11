import Foundation

/// A clip's place on the timeline: the part of its source it uses and how fast it plays.
public struct Segment: Equatable, Sendable {
    public var start: Double
    public var end: Double
    public var speed: Double
    /// Requested transition length into the next clip (0 = straight cut).
    public var transitionOut: Double
    public init(start: Double, end: Double, speed: Double = 1, transitionOut: Double = 0) {
        self.start = start; self.end = end; self.speed = speed; self.transitionOut = transitionOut
    }
    /// Seconds it takes on the timeline.
    public var length: Double { max(end - start, 0) / max(speed, 0.01) }
}

/// Where a clip sits once transitions overlap neighbours.
public struct Placement: Equatable, Sendable {
    /// Timeline time the clip starts playing (inside the transition from the previous clip, if any).
    public var start: Double
    public var length: Double
    /// Overlap with the previous / next clip.
    public var overlapIn: Double
    public var overlapOut: Double
    public var end: Double { start + length }
    /// The part drawn for this clip on the timeline: it owns half of each transition, so strips are contiguous.
    public var visibleStart: Double { start + overlapIn / 2 }
    public var visibleEnd: Double { end - overlapOut / 2 }
}

public enum TimelineMath {
    /// Shortest piece a trim or split may leave, in source seconds.
    public static let minLength = 0.1

    /// Overlaps actually used: a transition can take at most half of either neighbour.
    public static func overlaps(_ segs: [Segment]) -> [Double] {
        segs.indices.map { i in
            guard i + 1 < segs.count, segs[i].transitionOut > 0 else { return 0 }
            return min(segs[i].transitionOut, segs[i].length / 2, segs[i + 1].length / 2)
        }
    }

    public static func placements(_ segs: [Segment]) -> [Placement] {
        let o = overlaps(segs)
        var t = 0.0
        var out: [Placement] = []
        for (i, s) in segs.enumerated() {
            let inO = i > 0 ? o[i - 1] : 0
            out.append(Placement(start: t, length: s.length, overlapIn: inO, overlapOut: o[i]))
            t += s.length - o[i]
        }
        return out
    }

    public static func total(_ segs: [Segment]) -> Double { placements(segs).last?.end ?? 0 }

    /// Timeline time where each segment begins.
    public static func starts(_ segs: [Segment]) -> [Double] { placements(segs).map(\.start) }

    /// The segment shown at `time` (by the visible strips), and how far into it (timeline seconds).
    /// A time exactly on a cut belongs to the clip that starts there; the very end belongs to the last clip.
    public static func locate(_ segs: [Segment], time: Double) -> (index: Int, offset: Double)? {
        let p = placements(segs)
        guard !p.isEmpty else { return nil }
        for (i, pl) in p.enumerated() where time < pl.visibleEnd {
            return (i, max(time - pl.start, 0))
        }
        return (p.count - 1, p[p.count - 1].length)
    }

    /// Source time to cut a segment at, `offset` timeline seconds into it, or nil if either side would be too short.
    public static func splitPoint(_ seg: Segment, offset: Double) -> Double? {
        let s = seg.start + offset * seg.speed
        guard s - seg.start >= minLength, seg.end - s >= minLength else { return nil }
        return s
    }
}

// MARK: - Transitions

public enum TransitionKind: String, Codable, CaseIterable, Sendable {
    case none, dissolve, fadeBlack, fadeWhite
    case slideLeft, slideRight, slideUp, slideDown
    case pushLeft, pushRight, pushUp, pushDown
    case wipeLeft, wipeRight, wipeUp, wipeDown
    case zoom, circle

    public var label: String {
        switch self {
        case .none: return "None"
        case .dissolve: return "Dissolve"
        case .fadeBlack: return "Fade Black"
        case .fadeWhite: return "Fade White"
        case .slideLeft: return "Slide ←"
        case .slideRight: return "Slide →"
        case .slideUp: return "Slide ↑"
        case .slideDown: return "Slide ↓"
        case .pushLeft: return "Push ←"
        case .pushRight: return "Push →"
        case .pushUp: return "Push ↑"
        case .pushDown: return "Push ↓"
        case .wipeLeft: return "Wipe ←"
        case .wipeRight: return "Wipe →"
        case .wipeUp: return "Wipe ↑"
        case .wipeDown: return "Wipe ↓"
        case .zoom: return "Zoom"
        case .circle: return "Circle"
        }
    }
}

public struct ClipTransition: Equatable, Codable, Sendable {
    public var kind: TransitionKind = .none
    public var duration: Double = 0.5
    public init(kind: TransitionKind = .none, duration: Double = 0.5) { self.kind = kind; self.duration = duration }
    public var length: Double { kind == .none ? 0 : duration }
}

/// How the outgoing (A) and incoming (B) pictures are drawn at progress p (0…1) of a transition.
/// Offsets are fractions of the canvas (x right, y down); `reveal` is the visible part of B for wipes and circles.
public struct TransitionFrame: Equatable, Sendable {
    public var aOpacity = 1.0, bOpacity = 1.0
    public var aOffset = (x: 0.0, y: 0.0), bOffset = (x: 0.0, y: 0.0)
    public var aScale = 1.0, bScale = 1.0
    /// Colour to show between halves of a fade-through (nil for others), and how much of it (0…1).
    public var throughWhite = false
    public var throughAmount = 0.0
    /// For wipes: B is visible within this rect (fractions of the canvas, top-left origin). For circle: radius as a
    /// fraction of the canvas diagonal, centred.
    public var wipe: (x: Double, y: Double, w: Double, h: Double)?
    public var circleRadius: Double?

    public static func == (l: TransitionFrame, r: TransitionFrame) -> Bool {
        l.aOpacity == r.aOpacity && l.bOpacity == r.bOpacity && l.aOffset == r.aOffset && l.bOffset == r.bOffset
            && l.aScale == r.aScale && l.bScale == r.bScale && l.throughAmount == r.throughAmount
            && l.circleRadius == r.circleRadius
    }

    public static func at(_ kind: TransitionKind, progress raw: Double) -> TransitionFrame {
        let p = ease(min(max(raw, 0), 1))
        var f = TransitionFrame()
        switch kind {
        case .none:
            f.bOpacity = raw < 1 ? 0 : 1
        case .dissolve:
            f.bOpacity = p
        case .fadeBlack, .fadeWhite:
            f.throughWhite = kind == .fadeWhite
            if p < 0.5 { f.bOpacity = 0; f.throughAmount = p * 2 } else { f.aOpacity = 0; f.throughAmount = (1 - p) * 2 }
        case .slideLeft: f.bOffset = (1 - p, 0)
        case .slideRight: f.bOffset = (-(1 - p), 0)
        case .slideUp: f.bOffset = (0, 1 - p)
        case .slideDown: f.bOffset = (0, -(1 - p))
        case .pushLeft: f.aOffset = (-p, 0); f.bOffset = (1 - p, 0)
        case .pushRight: f.aOffset = (p, 0); f.bOffset = (-(1 - p), 0)
        case .pushUp: f.aOffset = (0, -p); f.bOffset = (0, 1 - p)
        case .pushDown: f.aOffset = (0, p); f.bOffset = (0, -(1 - p))
        case .wipeLeft: f.wipe = (1 - p, 0, p, 1)
        case .wipeRight: f.wipe = (0, 0, p, 1)
        case .wipeUp: f.wipe = (0, 1 - p, 1, p)
        case .wipeDown: f.wipe = (0, 0, 1, p)
        case .zoom:
            f.aScale = 1 + p * 0.6; f.aOpacity = 1 - p
            f.bScale = 0.7 + 0.3 * p; f.bOpacity = p
        case .circle:
            f.circleRadius = p * 0.5
        }
        return f
    }

    static func ease(_ p: Double) -> Double { p * p * (3 - 2 * p) }
}

// MARK: - Ken Burns

public enum KenBurns: String, Codable, CaseIterable, Sendable {
    case none, zoomIn, zoomOut, panLeft, panRight, panUp, panDown

    public var label: String {
        switch self {
        case .none: return "Off"
        case .zoomIn: return "Zoom In"
        case .zoomOut: return "Zoom Out"
        case .panLeft: return "Pan Left"
        case .panRight: return "Pan Right"
        case .panUp: return "Pan Up"
        case .panDown: return "Pan Down"
        }
    }

    /// Extra zoom and offset (fractions of the canvas) at progress p through the clip.
    public func motion(_ raw: Double) -> (zoom: Double, dx: Double, dy: Double) {
        let p = min(max(raw, 0), 1)
        let pan = 0.06
        switch self {
        case .none: return (1, 0, 0)
        case .zoomIn: return (1 + 0.2 * p, 0, 0)
        case .zoomOut: return (1.2 - 0.2 * p, 0, 0)
        // The picture moves the opposite way to the "camera".
        case .panLeft: return (1.15, pan - 2 * pan * p, 0)
        case .panRight: return (1.15, -pan + 2 * pan * p, 0)
        case .panUp: return (1.15, 0, pan - 2 * pan * p)
        case .panDown: return (1.15, 0, -pan + 2 * pan * p)
        }
    }
}

// MARK: - Text animation

public enum TextAnimation: String, Codable, CaseIterable, Sendable {
    case none, fade, pop, slideUp, slideDown, slideLeft, slideRight, zoom

    public var label: String {
        switch self {
        case .none: return "None"
        case .fade: return "Fade"
        case .pop: return "Pop"
        case .slideUp: return "Rise"
        case .slideDown: return "Drop"
        case .slideLeft: return "Slide ←"
        case .slideRight: return "Slide →"
        case .zoom: return "Zoom"
        }
    }
}

public struct TextState: Equatable, Sendable {
    public var opacity = 1.0
    public var scale = 1.0
    /// Offset as a fraction of the canvas (x right, y down).
    public var dx = 0.0, dy = 0.0
    public var visible: Bool { opacity > 0.001 }
}

public enum TextMotion {
    /// The state of a text shown from `start` for `length` seconds, at timeline time `t`.
    public static func state(at t: Double, start: Double, length: Double, animIn: TextAnimation,
                             animOut: TextAnimation, animLength: Double = 0.4) -> TextState {
        guard t >= start, t <= start + length, length > 0 else { return TextState(opacity: 0) }
        let a = min(animLength, length / 2)
        var s = TextState()
        if a > 0, t - start < a { apply(animIn, progress: (t - start) / a, entering: true, to: &s) }
        if a > 0, start + length - t < a { apply(animOut, progress: (start + length - t) / a, entering: false, to: &s) }
        return s
    }

    /// `progress` 0 = fully out, 1 = fully in.
    static func apply(_ anim: TextAnimation, progress raw: Double, entering: Bool, to s: inout TextState) {
        let p = min(max(raw, 0), 1)
        let e = 1 - (1 - p) * (1 - p) // ease out
        switch anim {
        case .none: break
        case .fade: s.opacity *= e
        case .pop:
            s.opacity *= min(1, p * 2)
            // Overshoot a little, then settle.
            s.scale *= p < 0.7 ? 0.5 + 0.7 * (p / 0.7) : 1.2 - 0.2 * ((p - 0.7) / 0.3)
        case .slideUp: s.opacity *= e; s.dy += (entering ? 0.08 : -0.08) * (1 - e)
        case .slideDown: s.opacity *= e; s.dy += (entering ? -0.08 : 0.08) * (1 - e)
        case .slideLeft: s.opacity *= e; s.dx += (entering ? 0.15 : -0.15) * (1 - e)
        case .slideRight: s.opacity *= e; s.dx += (entering ? -0.15 : 0.15) * (1 - e)
        case .zoom: s.opacity *= e; s.scale *= 0.3 + 0.7 * e
        }
    }
}

// MARK: - Audio

public enum AudioEnvelope {
    /// Volume multiplier for an audio item at local time `t` (seconds since it starts) with fades.
    public static func gain(at t: Double, length: Double, fadeIn: Double, fadeOut: Double) -> Double {
        guard t >= 0, t <= length else { return 0 }
        var g = 1.0
        if fadeIn > 0, t < fadeIn { g *= t / fadeIn }
        if fadeOut > 0, length - t < fadeOut { g *= (length - t) / fadeOut }
        return max(0, min(1, g))
    }
}
