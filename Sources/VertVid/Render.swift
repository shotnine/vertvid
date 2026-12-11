import AVFoundation
import CoreImage
import CoreImage.CIFilterBuiltins
import UIKit
import VertVidCore

// MARK: - What the compositor draws

/// One clip as the compositor needs it.
struct ClipRender {
    let trackID: CMPersistentTrackID
    let natural: Size2
    let preferred: Affine
    /// Framing with Auto already resolved for the canvas.
    let layout: ClipLayout
    let kenBurns: KenBurns
    /// Timeline position (for Ken Burns progress).
    let start: Double
    let length: Double
    let filter: FilterKind
    let filterAmount: Double
    let adjust: Adjustments
    var opacity: Double = 1
    var box: CanvasBox?
}

struct TextRender {
    let item: TextItem
    let image: CIImage
}

/// Shared by every instruction of one composition: canvas, bars and text.
final class RenderScene {
    let canvas: Size2
    let background: CIImage
    let texts: [TextRender]

    init(canvas: Size2, background: RGBA, texts: [TextRender]) {
        self.canvas = canvas
        self.background = CIImage(color: CIColor(red: background.r, green: background.g, blue: background.b))
            .cropped(to: CGRect(x: 0, y: 0, width: canvas.w, height: canvas.h))
        self.texts = texts
    }
}

final class VVInstruction: NSObject, AVVideoCompositionInstructionProtocol {
    let timeRange: CMTimeRange
    let enablePostProcessing = false
    let containsTweening = true
    let requiredSourceTrackIDs: [NSValue]?
    let passthroughTrackID: CMPersistentTrackID = kCMPersistentTrackID_Invalid

    let layers: [ClipRender]
    /// Layer clips drawn on top, bottom first.
    let overlays: [ClipRender]
    /// When two layers overlap: the transition from layers[0] to layers[1].
    let transition: (kind: TransitionKind, start: Double, duration: Double)?
    let scene: RenderScene

    init(timeRange: CMTimeRange, layers: [ClipRender], overlays: [ClipRender] = [],
         transition: (kind: TransitionKind, start: Double, duration: Double)?, scene: RenderScene) {
        self.timeRange = timeRange
        self.layers = layers
        self.overlays = overlays
        self.transition = transition
        self.scene = scene
        requiredSourceTrackIDs = (layers + overlays).map { NSNumber(value: $0.trackID) }
    }
}

// MARK: - Compositor

final class VVCompositor: NSObject, AVVideoCompositing {
    private static let pixelAttributes: [String: any Sendable] = [
        kCVPixelBufferPixelFormatTypeKey as String: [kCVPixelFormatType_32BGRA],
        kCVPixelBufferMetalCompatibilityKey as String: true,
    ]
    var sourcePixelBufferAttributes: [String: any Sendable]? { Self.pixelAttributes }
    var requiredPixelBufferAttributesForRenderContext: [String: any Sendable] { Self.pixelAttributes }
    // Ask AVFoundation to tone-map HDR sources to SDR for us.
    var supportsWideColorSourceFrames: Bool { false }
    var supportsHDRSourceFrames: Bool { false }

    static let context = CIContext(options: [.cacheIntermediates: false])
    private static let outputSpace = CGColorSpace(name: CGColorSpace.sRGB)!
    private let queue = DispatchQueue(label: "vertvid.render", qos: .userInitiated)
    private var cancelled = false

    func renderContextChanged(_ newRenderContext: AVVideoCompositionRenderContext) {}

    func startRequest(_ request: AVAsynchronousVideoCompositionRequest) {
        queue.async { [self] in
            autoreleasepool {
                if cancelled { request.finishCancelledRequest(); return }
                guard let ins = request.videoCompositionInstruction as? VVInstruction,
                      let out = request.renderContext.newPixelBuffer() else {
                    request.finish(with: NSError(domain: "VertVid", code: 1))
                    return
                }
                let t = request.compositionTime.seconds
                let image = Renderer.frame(ins, at: t) { request.sourceFrame(byTrackID: $0) }
                let c = ins.scene.canvas
                Self.context.render(image, to: out, bounds: CGRect(x: 0, y: 0, width: c.w, height: c.h),
                                    colorSpace: Self.outputSpace)
                request.finish(withComposedVideoFrame: out)
            }
        }
    }

    func cancelAllPendingVideoCompositionRequests() {
        cancelled = true
        queue.async { [self] in cancelled = false }
    }
}

// MARK: - Drawing one frame

enum Renderer {
    static func frame(_ ins: VVInstruction, at t: Double, source: (CMPersistentTrackID) -> CVPixelBuffer?) -> CIImage {
        let scene = ins.scene
        let W = scene.canvas.w, H = scene.canvas.h
        let rect = CGRect(x: 0, y: 0, width: W, height: H)

        func layer(_ c: ClipRender) -> CIImage {
            guard let buffer = source(c.trackID) else { return scene.background }
            return place(CIImage(cvPixelBuffer: buffer), c, at: t, scene: scene).composited(over: scene.background)
        }

        var image: CIImage
        if ins.layers.count == 2, let tr = ins.transition {
            let p = tr.duration > 0 ? (t - tr.start) / tr.duration : 1
            image = transition(from: layer(ins.layers[0]), to: layer(ins.layers[1]), kind: tr.kind, progress: p, canvas: scene.canvas)
        } else if let c = ins.layers.first {
            image = layer(c)
        } else {
            image = scene.background
        }

        for o in ins.overlays {
            guard let buffer = source(o.trackID) else { continue }
            var placed = place(CIImage(cvPixelBuffer: buffer), o, at: t, scene: scene)
            if let b = o.box {
                let c = scene.canvas
                placed = placed.cropped(to: CGRect(x: b.x * c.w, y: (1 - b.y - b.h) * c.h, width: b.w * c.w, height: b.h * c.h))
            }
            image = opacity(placed, o.opacity).composited(over: image)
        }

        for text in scene.texts {
            let s = TextMotion.state(at: t, start: text.item.start, length: text.item.length,
                                     animIn: text.item.animIn, animOut: text.item.animOut)
            guard s.visible else { continue }
            image = placeText(text, state: s, canvas: scene.canvas).composited(over: image)
        }
        return image.cropped(to: rect)
    }

    /// Filters a source frame and moves it to its place on the canvas (CI coordinates: origin bottom-left).
    static func place(_ src: CIImage, _ c: ClipRender, at t: Double, scene: RenderScene) -> CIImage {
        var img = look(src, c)
        var l = c.layout
        if c.kenBurns != .none, c.length > 0 {
            let m = c.kenBurns.motion((t - c.start) / c.length)
            l.zoom *= m.zoom; l.offsetX += m.dx; l.offsetY += m.dy
        }
        let T = Layout.transform(natural: c.natural, preferred: c.preferred, layout: l, canvas: scene.canvas)
        // Our layout maths uses a top-left origin; Core Image uses bottom-left. Flip in, transform, flip out.
        let flipIn = Affine(a: 1, b: 0, c: 0, d: -1, tx: 0, ty: c.natural.h)
        let flipOut = Affine(a: 1, b: 0, c: 0, d: -1, tx: 0, ty: scene.canvas.h)
        img = img.transformed(by: flipIn.then(T).then(flipOut).cg, highQualityDownsample: true)
        return img
    }

    static func look(_ src: CIImage, _ c: ClipRender) -> CIImage {
        let extent = src.extent
        var img = src
        if c.filter != .none, c.filterAmount > 0 {
            let filtered = apply(c.filter, to: img).cropped(to: extent)
            img = c.filterAmount >= 0.999 ? filtered
                : img.applyingFilter("CIDissolveTransition", parameters: [kCIInputTargetImageKey: filtered, kCIInputTimeKey: c.filterAmount])
        }
        let a = c.adjust
        if !a.isDefault {
            if a.brightness != 0 || a.contrast != 1 || a.saturation != 1 {
                img = img.applyingFilter("CIColorControls", parameters: [
                    kCIInputBrightnessKey: a.brightness, kCIInputContrastKey: a.contrast, kCIInputSaturationKey: a.saturation,
                ])
            }
            if a.warmth != 0 { img = warm(img, a.warmth) }
            if a.vignette > 0 {
                img = img.applyingFilter("CIVignette", parameters: [kCIInputIntensityKey: a.vignette, kCIInputRadiusKey: 1.5])
            }
        }
        return img.cropped(to: extent)
    }

    static func warm(_ img: CIImage, _ w: Double) -> CIImage {
        img.applyingFilter("CIColorMatrix", parameters: [
            "inputRVector": CIVector(x: 1 + 0.12 * w, y: 0, z: 0, w: 0),
            "inputGVector": CIVector(x: 0, y: 1 + 0.02 * w, z: 0, w: 0),
            "inputBVector": CIVector(x: 0, y: 0, z: 1 - 0.12 * w, w: 0),
        ])
    }

    static func apply(_ f: FilterKind, to img: CIImage) -> CIImage {
        switch f {
        case .none: return img
        case .vivid:
            return img.applyingFilter("CIVibrance", parameters: ["inputAmount": 0.6])
                .applyingFilter("CIColorControls", parameters: [kCIInputSaturationKey: 1.2, kCIInputContrastKey: 1.08])
        case .warm: return warm(img, 1)
        case .cool: return warm(img, -1)
        case .mono: return img.applyingFilter("CIPhotoEffectMono")
        case .noir: return img.applyingFilter("CIPhotoEffectNoir")
        case .fade: return img.applyingFilter("CIPhotoEffectFade")
        case .chrome: return img.applyingFilter("CIPhotoEffectChrome")
        case .instant: return img.applyingFilter("CIPhotoEffectInstant")
        case .process: return img.applyingFilter("CIPhotoEffectProcess")
        case .tonal: return img.applyingFilter("CIPhotoEffectTonal")
        case .transfer: return img.applyingFilter("CIPhotoEffectTransfer")
        case .sepia: return img.applyingFilter("CISepiaTone", parameters: [kCIInputIntensityKey: 0.85])
        case .dramatic:
            return img.applyingFilter("CIColorControls", parameters: [kCIInputContrastKey: 1.3, kCIInputSaturationKey: 0.8])
                .applyingFilter("CIVignette", parameters: [kCIInputIntensityKey: 1.2, kCIInputRadiusKey: 1.6])
        }
    }

    static func opacity(_ img: CIImage, _ a: Double) -> CIImage {
        if a >= 0.999 { return img }
        return img.applyingFilter("CIColorMatrix", parameters: ["inputAVector": CIVector(x: 0, y: 0, z: 0, w: max(a, 0))])
    }

    /// Scale about the canvas centre, then move by a fraction of the canvas (y down).
    static func move(_ img: CIImage, scale: Double, dx: Double, dy: Double, canvas: Size2) -> CIImage {
        var t = CGAffineTransform.identity
        if scale != 1 {
            t = t.concatenating(CGAffineTransform(translationX: -canvas.w / 2, y: -canvas.h / 2))
                .concatenating(CGAffineTransform(scaleX: scale, y: scale))
                .concatenating(CGAffineTransform(translationX: canvas.w / 2, y: canvas.h / 2))
        }
        t = t.concatenating(CGAffineTransform(translationX: dx * canvas.w, y: -dy * canvas.h))
        return t.isIdentity ? img : img.transformed(by: t)
    }

    static func transition(from a: CIImage, to b: CIImage, kind: TransitionKind, progress: Double, canvas: Size2) -> CIImage {
        let f = TransitionFrame.at(kind, progress: progress)
        let rect = CGRect(x: 0, y: 0, width: canvas.w, height: canvas.h)
        var A = opacity(move(a, scale: f.aScale, dx: f.aOffset.x, dy: f.aOffset.y, canvas: canvas), f.aOpacity)
        var B = opacity(move(b, scale: f.bScale, dx: f.bOffset.x, dy: f.bOffset.y, canvas: canvas), f.bOpacity)
        A = A.cropped(to: rect)
        B = B.cropped(to: rect)

        var out: CIImage
        if let w = f.wipe {
            let r = CGRect(x: w.x * canvas.w, y: (1 - w.y - w.h) * canvas.h, width: w.w * canvas.w, height: w.h * canvas.h)
            out = B.cropped(to: r).composited(over: A)
        } else if let radius = f.circleRadius {
            let diag = (canvas.w * canvas.w + canvas.h * canvas.h).squareRoot()
            let r = radius * diag
            let mask = CIFilter.radialGradient()
            mask.center = CGPoint(x: canvas.w / 2, y: canvas.h / 2)
            mask.radius0 = Float(max(r - 2, 0))
            mask.radius1 = Float(r)
            mask.color0 = CIColor.white
            mask.color1 = CIColor.black
            out = B.applyingFilter("CIBlendWithMask", parameters: [
                kCIInputBackgroundImageKey: A, kCIInputMaskImageKey: mask.outputImage!.cropped(to: rect),
            ])
        } else {
            out = B.composited(over: A)
        }
        if f.throughAmount > 0 {
            let c: CIColor = f.throughWhite ? .white : .black
            out = opacity(CIImage(color: c).cropped(to: rect), f.throughAmount).composited(over: out)
        }
        return out
    }

    static func placeText(_ text: TextRender, state s: TextState, canvas: Size2) -> CIImage {
        let img = text.image
        let w = img.extent.width, h = img.extent.height
        let item = text.item
        let cx = (item.centerX + s.dx) * canvas.w
        let cy = canvas.h - (item.centerY + s.dy) * canvas.h
        let t = CGAffineTransform(translationX: -w / 2, y: -h / 2)
            .concatenating(CGAffineTransform(scaleX: item.scale * s.scale, y: item.scale * s.scale))
            .concatenating(CGAffineTransform(rotationAngle: -item.rotation))
            .concatenating(CGAffineTransform(translationX: cx, y: cy))
        return opacity(img.transformed(by: t, highQualityDownsample: true), s.opacity)
    }
}

// MARK: - Text images

enum TextRenderer {
    private static let lock = NSLock()
    private static var cache: [String: CGImage] = [:]
    private static var order: [String] = []

    /// Pixels per point for a canvas (text sizes are points on a canvas whose short side is 1080).
    static func pixelScale(_ canvas: Size2) -> Double { min(canvas.w, canvas.h) / 1080 }

    /// The text drawn at its size for this canvas (before the item's own scale and rotation).
    static func image(_ item: TextItem, canvas: Size2) -> CGImage? {
        let key = "\(item.styleKey)|\(Int(canvas.w))x\(Int(canvas.h))"
        lock.lock()
        if let hit = cache[key] { lock.unlock(); return hit }
        lock.unlock()

        guard let img = draw(item, scale: pixelScale(canvas), maxWidth: canvas.w * 0.9) else { return nil }
        lock.lock()
        cache[key] = img
        order.append(key)
        if order.count > 80 { cache[order.removeFirst()] = nil }
        lock.unlock()
        return img
    }

    /// Size in canvas pixels of the drawn text (for hit-testing and handles in the preview).
    static func size(_ item: TextItem, canvas: Size2) -> CGSize {
        guard let img = image(item, canvas: canvas) else { return .zero }
        return CGSize(width: img.width, height: img.height)
    }

    static func draw(_ item: TextItem, scale: Double, maxWidth: Double) -> CGImage? {
        let px = max(item.size * scale, 4)
        let font = item.font.font(size: px)
        let para = NSMutableParagraphStyle()
        para.alignment = item.align.ns
        para.lineSpacing = px * 0.05
        var attrs: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: item.color.ui, .paragraphStyle: para]
        if item.outline {
            attrs[.strokeColor] = item.color.contrasting.ui
            attrs[.strokeWidth] = -5.0
        }
        let text = item.text.isEmpty ? " " : item.text
        let str = NSAttributedString(string: text, attributes: attrs)
        let bound = str.boundingRect(with: CGSize(width: maxWidth, height: .greatestFiniteMagnitude),
                                     options: [.usesLineFragmentOrigin, .usesFontLeading], context: nil).integral
        let box = item.background != .none
        let padX = box ? px * 0.45 : px * 0.3
        let padY = box ? px * 0.25 : px * 0.3
        let glowPad = item.glow ? px * 0.4 : 0
        let size = CGSize(width: bound.width + 2 * (padX + glowPad), height: bound.height + 2 * (padY + glowPad))

        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        format.opaque = false
        let image = UIGraphicsImageRenderer(size: size, format: format).image { ctx in
            let cg = ctx.cgContext
            let inner = CGRect(x: glowPad, y: glowPad, width: size.width - 2 * glowPad, height: size.height - 2 * glowPad)
            if box {
                var fill = item.boxColor
                if item.background == .soft { fill.a = 0.55 }
                cg.setFillColor(fill.cg)
                cg.addPath(UIBezierPath(roundedRect: inner, cornerRadius: px * 0.28).cgPath)
                cg.fillPath()
            }
            let textRect = CGRect(x: inner.minX + padX, y: inner.minY + padY, width: bound.width, height: bound.height)
            if item.glow {
                cg.saveGState()
                cg.setShadow(offset: .zero, blur: px * 0.5, color: item.color.cg)
                str.draw(with: textRect, options: [.usesLineFragmentOrigin, .usesFontLeading], context: nil)
                str.draw(with: textRect, options: [.usesLineFragmentOrigin, .usesFontLeading], context: nil)
                cg.restoreGState()
            }
            if item.shadow && !box {
                cg.setShadow(offset: CGSize(width: 0, height: px * 0.04), blur: px * 0.15,
                             color: UIColor.black.withAlphaComponent(0.55).cgColor)
            }
            str.draw(with: textRect, options: [.usesLineFragmentOrigin, .usesFontLeading], context: nil)
        }
        return image.cgImage
    }
}
