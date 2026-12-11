// Platform-neutral geometry for ClipStack: where each clip lands on the output canvas.
// Uses its own small affine type so it builds and tests on Linux; the app converts it to CGAffineTransform.
import Foundation

/// Same convention as CGAffineTransform: x' = a·x + c·y + tx, y' = b·x + d·y + ty.
public struct Affine: Equatable, Sendable {
    public var a, b, c, d, tx, ty: Double

    public init(a: Double, b: Double, c: Double, d: Double, tx: Double, ty: Double) {
        self.a = a; self.b = b; self.c = c; self.d = d; self.tx = tx; self.ty = ty
    }

    public static let identity = Affine(a: 1, b: 0, c: 0, d: 1, tx: 0, ty: 0)
    public static func translation(_ x: Double, _ y: Double) -> Affine { Affine(a: 1, b: 0, c: 0, d: 1, tx: x, ty: y) }
    public static func scale(_ sx: Double, _ sy: Double) -> Affine { Affine(a: sx, b: 0, c: 0, d: sy, tx: 0, ty: 0) }
    /// Rotation by a whole number of quarter turns (clockwise on screen, where y points down).
    public static func quarterTurns(_ n: Int) -> Affine {
        switch ((n % 4) + 4) % 4 {
        case 1: return Affine(a: 0, b: 1, c: -1, d: 0, tx: 0, ty: 0)
        case 2: return Affine(a: -1, b: 0, c: 0, d: -1, tx: 0, ty: 0)
        case 3: return Affine(a: 0, b: -1, c: 1, d: 0, tx: 0, ty: 0)
        default: return .identity
        }
    }

    /// `self` first, then `t` (like CGAffineTransform.concatenating).
    public func then(_ t: Affine) -> Affine {
        Affine(a: a * t.a + b * t.c, b: a * t.b + b * t.d,
               c: c * t.a + d * t.c, d: c * t.b + d * t.d,
               tx: tx * t.a + ty * t.c + t.tx, ty: tx * t.b + ty * t.d + t.ty)
    }

    public func apply(_ x: Double, _ y: Double) -> (x: Double, y: Double) {
        (a * x + c * y + tx, b * x + d * y + ty)
    }
}

public struct Size2: Equatable, Sendable, Codable {
    public var w: Double, h: Double
    public init(_ w: Double, _ h: Double) { self.w = w; self.h = h }
    public var isPortrait: Bool { h > w }
}

public enum FitMode: String, Codable, CaseIterable, Sendable {
    case fit, fill
    public var label: String { self == .fit ? "Fit" : "Fill" }
}

/// Per-clip framing on the canvas.
public struct ClipLayout: Equatable, Codable, Sendable {
    public var quarterTurns = 0
    public var flipped = false
    public var mode: FitMode = .fit
    /// 1 = exactly fit/fill; larger zooms in.
    public var zoom: Double = 1
    /// -1…1: which edge to favour. -1 shows the left/top edge (fill) or sits against it (fit); 0 centres.
    public var offsetX: Double = 0
    public var offsetY: Double = 0
    public init() {}
}

public enum Layout {
    /// Bounding box of a w×h rectangle after `t`.
    static func bounds(_ s: Size2, _ t: Affine) -> (minX: Double, minY: Double, maxX: Double, maxY: Double) {
        let pts = [t.apply(0, 0), t.apply(s.w, 0), t.apply(0, s.h), t.apply(s.w, s.h)]
        return (pts.map(\.x).min()!, pts.map(\.y).min()!, pts.map(\.x).max()!, pts.map(\.y).max()!)
    }

    /// Moves the transformed rectangle so its top-left is at the origin. Returns the transform and the result size.
    static func normalized(_ s: Size2, _ t: Affine) -> (Affine, Size2) {
        let b = bounds(s, t)
        return (t.then(.translation(-b.minX, -b.minY)), Size2(b.maxX - b.minX, b.maxY - b.minY))
    }

    /// The size a track is shown at (its natural size after the recorded orientation and the user's rotation).
    public static func displaySize(natural: Size2, preferred: Affine, quarterTurns: Int = 0) -> Size2 {
        let (t, _) = normalized(natural, preferred)
        return normalized(natural, t.then(.quarterTurns(quarterTurns))).1
    }

    /// The transform from the track's natural pixels to canvas pixels.
    public static func transform(natural: Size2, preferred: Affine, layout: ClipLayout, canvas: Size2) -> Affine {
        var (t, size) = normalized(natural, preferred)
        if layout.flipped { (t, size) = normalized(natural, t.then(.scale(-1, 1))) }
        if layout.quarterTurns % 4 != 0 { (t, size) = normalized(natural, t.then(.quarterTurns(layout.quarterTurns))) }
        guard size.w > 0, size.h > 0 else { return t }
        let sx = canvas.w / size.w, sy = canvas.h / size.h
        let s = (layout.mode == .fit ? min(sx, sy) : max(sx, sy)) * max(layout.zoom, 0.1)
        let sw = size.w * s, sh = size.h * s
        // -1 puts the picture's left/top edge at the canvas edge, +1 its right/bottom edge (fit or fill alike).
        let x = (canvas.w - sw) / 2 * (1 + clamp(layout.offsetX))
        let y = (canvas.h - sh) / 2 * (1 + clamp(layout.offsetY))
        return t.then(.scale(s, s)).then(.translation(x, y))
    }

    static func clamp(_ v: Double) -> Double { min(max(v, -1), 1) }
}

/// Output shape.
public enum AspectChoice: Hashable, Codable, Sendable {
    /// The first clip's own shape (e.g. a 1179×2556 screen recording stays exactly that).
    case original
    case ratio(Int, Int)

    public static let presets: [AspectChoice] = [
        .original, .ratio(9, 16), .ratio(16, 9), .ratio(1, 1), .ratio(4, 5), .ratio(3, 4), .ratio(4, 3), .ratio(21, 9),
    ]

    public var label: String {
        switch self {
        case .original: return "Original"
        case let .ratio(w, h): return "\(w):\(h)"
        }
    }
}

/// Output resolution, as the canvas's short side.
public enum Resolution: String, Codable, CaseIterable, Sendable {
    case source, p720, p1080, p1440, p2160
    public var label: String {
        switch self {
        case .source: return "Same as source"
        case .p720: return "720p"
        case .p1080: return "1080p"
        case .p1440: return "1440p"
        case .p2160: return "4K"
        }
    }
    var shortSide: Double? {
        switch self {
        case .source: return nil
        case .p720: return 720
        case .p1080: return 1080
        case .p1440: return 1440
        case .p2160: return 2160
        }
    }
}

public enum Canvas {
    /// Largest side encoders handle everywhere (H.264 level 5.2 limit is 4096 wide).
    public static let maxLongSide: Double = 4096

    /// Output size in pixels (both even). `reference` is the first clip's display size.
    public static func size(aspect: AspectChoice, reference: Size2, resolution: Resolution,
                            maxLongSide: Double = Canvas.maxLongSide) -> Size2 {
        let refShort = max(min(reference.w, reference.h), 2)
        let short = resolution.shortSide ?? refShort
        var w: Double, h: Double
        switch aspect {
        case .original:
            let s = short / refShort
            (w, h) = (reference.w * s, reference.h * s)
        case let .ratio(rw, rh):
            if rw <= rh { (w, h) = (short, short * Double(rh) / Double(rw)) }
            else { (w, h) = (short * Double(rw) / Double(rh), short) }
        }
        let long = max(w, h)
        if long > maxLongSide { w *= maxLongSide / long; h *= maxLongSide / long }
        return Size2(even(w), even(h))
    }

    /// A smaller canvas with the same shape, for live preview.
    public static func preview(_ s: Size2, longSide: Double = 1280) -> Size2 {
        let long = max(s.w, s.h)
        guard long > longSide else { return s }
        return Size2(even(s.w * longSide / long), even(s.h * longSide / long))
    }

    static func even(_ v: Double) -> Double { max(2, (v / 2).rounded() * 2) }
}
