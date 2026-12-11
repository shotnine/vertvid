// Platform-neutral geometry for VertVid: where each clip lands on the output canvas.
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
    /// Auto: pick Fit or Fill for the canvas (Fill when it crops little), centred. Ignores mode, zoom and offsets.
    public var auto = true
    public var mode: FitMode = .fit
    /// 1 = exactly fit/fill; larger zooms in, smaller shrinks.
    public var zoom: Double = 1
    /// Move from centre, as a fraction of the canvas width/height (0.25 = a quarter of the canvas to the right/down).
    public var offsetX: Double = 0
    public var offsetY: Double = 0
    public init() {}
}

public enum AlignEdge: Sendable { case left, centerX, right, top, centerY, bottom }

public enum Layout {
    /// Auto picks Fill when it would crop at most this share of the picture.
    public static let autoFillMaxCrop = 0.10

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

    /// Share of the picture Fill would cut off on this canvas (0 = same shape).
    public static func fillCrop(_ size: Size2, canvas: Size2) -> Double {
        guard size.w > 0, size.h > 0, canvas.w > 0, canvas.h > 0 else { return 0 }
        let a = size.w / size.h, b = canvas.w / canvas.h
        return 1 - min(a, b) / max(a, b)
    }

    /// Fit or Fill, whichever suits: Fill if it crops little, else Fit.
    public static func bestMode(_ size: Size2, canvas: Size2) -> FitMode {
        fillCrop(size, canvas: canvas) <= autoFillMaxCrop ? .fill : .fit
    }

    /// The layout actually used: Auto resolved to a concrete mode, centred at zoom 1.
    public static func effective(_ l: ClipLayout, natural: Size2, preferred: Affine, canvas: Size2) -> ClipLayout {
        guard l.auto else { return l }
        var e = l
        e.auto = false
        e.mode = bestMode(displaySize(natural: natural, preferred: preferred, quarterTurns: l.quarterTurns), canvas: canvas)
        e.zoom = 1; e.offsetX = 0; e.offsetY = 0
        return e
    }

    /// Picture size on the canvas, in canvas pixels.
    public static func scaledSize(natural: Size2, preferred: Affine, layout: ClipLayout, canvas: Size2) -> Size2 {
        let l = effective(layout, natural: natural, preferred: preferred, canvas: canvas)
        let size = displaySize(natural: natural, preferred: preferred, quarterTurns: l.quarterTurns)
        guard size.w > 0, size.h > 0 else { return size }
        let sx = canvas.w / size.w, sy = canvas.h / size.h
        let s = (l.mode == .fit ? min(sx, sy) : max(sx, sy)) * max(l.zoom, 0.1)
        return Size2(size.w * s, size.h * s)
    }

    /// The transform from the track's natural pixels to canvas pixels.
    public static func transform(natural: Size2, preferred: Affine, layout: ClipLayout, canvas: Size2) -> Affine {
        let l = effective(layout, natural: natural, preferred: preferred, canvas: canvas)
        var (t, size) = normalized(natural, preferred)
        if l.flipped { (t, size) = normalized(natural, t.then(.scale(-1, 1))) }
        if l.quarterTurns % 4 != 0 { (t, size) = normalized(natural, t.then(.quarterTurns(l.quarterTurns))) }
        guard size.w > 0, size.h > 0 else { return t }
        let sx = canvas.w / size.w, sy = canvas.h / size.h
        let s = (l.mode == .fit ? min(sx, sy) : max(sx, sy)) * max(l.zoom, 0.1)
        let sw = size.w * s, sh = size.h * s
        let x = (canvas.w - sw) / 2 + clampOffset(l.offsetX) * canvas.w
        let y = (canvas.h - sh) / 2 + clampOffset(l.offsetY) * canvas.h
        return t.then(.scale(s, s)).then(.translation(x, y))
    }

    /// The picture's rectangle on the canvas (x, y, width, height).
    public static func frame(natural: Size2, preferred: Affine, layout: ClipLayout, canvas: Size2)
        -> (x: Double, y: Double, w: Double, h: Double) {
        let b = bounds(natural, transform(natural: natural, preferred: preferred, layout: layout, canvas: canvas))
        return (b.minX, b.minY, b.maxX - b.minX, b.maxY - b.minY)
    }

    /// The offset that lines the picture's edge (or centre) up with the canvas's.
    public static func offset(aligning edge: AlignEdge, scaled: Size2, canvas: Size2) -> Double {
        switch edge {
        case .centerX, .centerY: return 0
        case .left: return (scaled.w - canvas.w) / 2 / canvas.w
        case .right: return (canvas.w - scaled.w) / 2 / canvas.w
        case .top: return (scaled.h - canvas.h) / 2 / canvas.h
        case .bottom: return (canvas.h - scaled.h) / 2 / canvas.h
        }
    }

    public static let maxOffset = 1.5
    static func clampOffset(_ v: Double) -> Double { min(max(v, -maxOffset), maxOffset) }
}

/// Output shape.
public enum AspectChoice: Hashable, Codable, Sendable {
    /// The first clip's own shape (e.g. a 1179×2556 screen recording stays exactly that).
    case original
    case ratio(Int, Int)
    /// An exact output size in pixels (resolution choice doesn't apply).
    case exact(Int, Int)

    /// App Store app preview sizes and other common exact sizes.
    public static let exactPresets: [(label: String, choice: AspectChoice)] = [
        ("App Store iPhone (6.1–6.9\")", .exact(886, 1920)),
        ("App Store iPhone landscape", .exact(1920, 886)),
        ("App Store iPhone 5.5\"", .exact(1080, 1920)),
        ("App Store iPhone 5.5\" landscape", .exact(1920, 1080)),
        ("App Store iPad", .exact(1200, 1600)),
        ("App Store iPad landscape", .exact(1600, 1200)),
        ("Square", .exact(1080, 1080)),
        ("Portrait 4:5 (social)", .exact(1080, 1350)),
        ("HD portrait", .exact(720, 1280)),
        ("4K portrait", .exact(2160, 3840)),
    ]

    public var isAppStorePreview: Bool {
        if case let .exact(w, h) = self {
            let s = [min(w, h), max(w, h)]
            return s == [886, 1920] || s == [1080, 1920] || s == [1200, 1600]
        }
        return false
    }

    public static let presets: [AspectChoice] = [
        .original, .ratio(9, 16), .ratio(16, 9), .ratio(1, 1), .ratio(4, 5), .ratio(3, 4), .ratio(4, 3), .ratio(21, 9),
    ]

    public var label: String {
        switch self {
        case .original: return "Original"
        case let .ratio(w, h): return "\(w):\(h)"
        case let .exact(w, h): return "\(w)×\(h)"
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
        case let .exact(ew, eh):
            (w, h) = (Double(ew), Double(eh))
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
