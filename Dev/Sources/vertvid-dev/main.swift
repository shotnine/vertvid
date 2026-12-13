import VertVidCore
import Foundation

var failures = 0
func check(_ cond: Bool, _ what: String) {
    if cond { print("ok   \(what)") } else { print("FAIL \(what)"); failures += 1 }
}
func near(_ a: Double, _ b: Double) -> Bool { abs(a - b) < 0.01 }

/// Where the four corners of the source land on the canvas.
func box(_ n: Size2, _ t: Affine) -> (Double, Double, Double, Double) {
    let p = [t.apply(0, 0), t.apply(n.w, 0), t.apply(0, n.h), t.apply(n.w, n.h)]
    return (p.map(\.x).min()!, p.map(\.y).min()!, p.map(\.x).max()!, p.map(\.y).max()!)
}

// iPhone portrait camera video: stored 1920×1080 with a 90° rotation (CGAffineTransform(0,1,-1,0,1080,0)).
let camNatural = Size2(1920, 1080)
let camRot = Affine(a: 0, b: 1, c: -1, d: 0, tx: 1080, ty: 0)
// iPhone screen recording: stored upright as 1179×2556.
let screen = Size2(1179, 2556)

check(Layout.displaySize(natural: camNatural, preferred: camRot) == Size2(1080, 1920), "portrait camera video displays 1080×1920")
check(Layout.displaySize(natural: camNatural, preferred: camRot, quarterTurns: 1) == Size2(1920, 1080), "rotating it once makes it landscape")
check(Layout.displaySize(natural: screen, preferred: .identity) == screen, "screen recording keeps its size")

// Original aspect keeps the screen recording's exact shape.
let orig = Canvas.size(aspect: .original, reference: screen, resolution: .source)
check(orig == Size2(1180, 2556), "original canvas for 1179×2556 is \(orig) (even-rounded)")
check(Canvas.size(aspect: .original, reference: screen, resolution: .p1080) == Size2(1080, 2342), "original at 1080p keeps the shape")
check(Canvas.size(aspect: .ratio(9, 16), reference: Size2(1080, 1920), resolution: .source) == Size2(1080, 1920), "9:16 from 1080p source")
check(Canvas.size(aspect: .ratio(16, 9), reference: Size2(1080, 1920), resolution: .source) == Size2(1920, 1080), "16:9 from portrait source uses short side")
check(Canvas.size(aspect: .ratio(16, 9), reference: screen, resolution: .p2160) == Size2(3840, 2160), "16:9 4K")
check(Canvas.size(aspect: .original, reference: Size2(2160, 3840), resolution: .p2160) == Size2(2160, 3840), "4K portrait fits the long-side cap")
check(Canvas.size(aspect: .ratio(21, 9), reference: Size2(2160, 3840), resolution: .source).w <= 4096, "21:9 4K capped at 4096 wide")

// Portrait camera clip filling a portrait canvas exactly.
do {
    let canvas = Size2(1080, 1920)
    let t = Layout.transform(natural: camNatural, preferred: camRot, layout: ClipLayout(), canvas: canvas)
    let b = box(camNatural, t)
    check(near(b.0, 0) && near(b.1, 0) && near(b.2, 1080) && near(b.3, 1920), "portrait clip on 9:16 canvas fills it: \(b)")
    // The source's top-left pixel (0,0) is the bottom-left of the upright picture... for a 90° CW video the
    // stored top-left ends up at the displayed top-right.
    let p = t.apply(0, 0)
    check(near(p.x, 1080) && near(p.y, 0), "stored top-left lands at displayed top-right")
}

// Portrait clip fitted into 16:9: pillarboxed and centred.
do {
    let canvas = Size2(1920, 1080)
    let t = Layout.transform(natural: camNatural, preferred: camRot, layout: ClipLayout(), canvas: canvas)
    let b = box(camNatural, t)
    let w = 1080.0 * 1080 / 1920
    check(near(b.1, 0) && near(b.3, 1080) && near(b.0, (1920 - w) / 2) && near(b.2, (1920 + w) / 2), "portrait in 16:9 fit is pillarboxed: \(b)")

    var fill = ClipLayout(); fill.auto = false; fill.mode = .fill
    let bf = box(camNatural, Layout.transform(natural: camNatural, preferred: camRot, layout: fill, canvas: canvas))
    check(near(bf.0, 0) && near(bf.2, 1920) && near((bf.1 + bf.3) / 2, 540), "fill covers the width, centred vertically: \(bf)")

    let scaled = Layout.scaledSize(natural: camNatural, preferred: camRot, layout: fill, canvas: canvas)
    fill.offsetY = Layout.offset(aligning: .top, scaled: scaled, canvas: canvas)
    let top = box(camNatural, Layout.transform(natural: camNatural, preferred: camRot, layout: fill, canvas: canvas))
    check(near(top.1, 0), "fill aligned to top shows the top: \(top)")
    fill.offsetY = Layout.offset(aligning: .bottom, scaled: scaled, canvas: canvas)
    let bottom = box(camNatural, Layout.transform(natural: camNatural, preferred: camRot, layout: fill, canvas: canvas))
    check(near(bottom.3, 1080), "fill aligned to bottom shows the bottom: \(bottom)")

    var fit = ClipLayout(); fit.auto = false
    let fitScaled = Layout.scaledSize(natural: camNatural, preferred: camRot, layout: fit, canvas: canvas)
    fit.offsetX = Layout.offset(aligning: .left, scaled: fitScaled, canvas: canvas)
    let fl = box(camNatural, Layout.transform(natural: camNatural, preferred: camRot, layout: fit, canvas: canvas))
    check(near(fl.0, 0), "fit aligned left sits at the left: \(fl)")
    fit.offsetX = Layout.offset(aligning: .right, scaled: fitScaled, canvas: canvas)
    let fr = box(camNatural, Layout.transform(natural: camNatural, preferred: camRot, layout: fit, canvas: canvas))
    check(near(fr.2, 1920), "fit aligned right sits at the right: \(fr)")

    var free = ClipLayout(); free.auto = false; free.offsetX = 0.25
    let fx = box(camNatural, Layout.transform(natural: camNatural, preferred: camRot, layout: free, canvas: canvas))
    check(near((fx.0 + fx.2) / 2, 960 + 480), "offset 0.25 moves a quarter of the canvas: \(fx)")
}

// Auto picks fill for near-matching shapes, fit otherwise.
do {
    let appStore = Canvas.size(aspect: .exact(886, 1920), reference: screen, resolution: .p2160)
    check(appStore == Size2(886, 1920), "exact size ignores resolution: \(appStore)")
    check(Layout.bestMode(screen, canvas: appStore) == .fill, "screen recording fills the App Store 886×1920 frame")
    check(Layout.fillCrop(screen, canvas: appStore) < 0.001, "…cropping almost nothing (\(Layout.fillCrop(screen, canvas: appStore)))")
    let b = box(screen, Layout.transform(natural: screen, preferred: .identity, layout: ClipLayout(), canvas: appStore))
    check(b.0 <= 0.01 && b.1 <= 0.01 && b.2 >= 885.99 && b.3 >= 1919.99, "auto covers the whole App Store frame: \(b)")
    check(Layout.bestMode(screen, canvas: Size2(1080, 1920)) == .fit, "screen recording fits (bars) in 9:16, which would crop 18%")
    check(Layout.bestMode(Size2(1080, 1920), canvas: Size2(1920, 1080)) == .fit, "portrait into landscape fits")
    check(AspectChoice.exact(1920, 886).isAppStorePreview && !AspectChoice.exact(1080, 1080).isAppStorePreview, "App Store sizes recognised")
}

// Screen recording into its own original canvas, fitted: fills it (tiny scale from 1179 → 1180).
do {
    var l = ClipLayout(); l.auto = false
    let t = Layout.transform(natural: screen, preferred: .identity, layout: l, canvas: orig)
    let b = box(screen, t)
    check(near(b.1, 0) && near(b.3, 2556) && b.0 >= -0.01 && b.2 <= 1180.01, "screen recording on its original canvas: \(b)")
}

// Rotation and flip stay inside the canvas.
do {
    var l = ClipLayout(); l.auto = false; l.quarterTurns = 1; l.flipped = true
    let canvas = Size2(1920, 1080)
    let b = box(camNatural, Layout.transform(natural: camNatural, preferred: camRot, layout: l, canvas: canvas))
    check(near(b.0, 0) && near(b.1, 0) && near(b.2, 1920) && near(b.3, 1080), "rotated portrait clip fills 16:9: \(b)")
    // Flip mirrors: the stored top-left moves from the displayed top-right to the displayed top-left.
    var f = ClipLayout(); f.flipped = true
    let p = Layout.transform(natural: camNatural, preferred: camRot, layout: f, canvas: Size2(1080, 1920)).apply(0, 0)
    check(near(p.x, 0) && near(p.y, 0), "flip mirrors horizontally")
}

// Zoom 2 on a fit clip doubles its size around the centre.
do {
    var l = ClipLayout(); l.auto = false; l.zoom = 2
    let b = box(screen, Layout.transform(natural: screen, preferred: .identity, layout: l, canvas: Size2(1920, 1080)))
    check(near(b.3 - b.1, 2160) && near((b.0 + b.2) / 2, 960) && near((b.1 + b.3) / 2, 540), "zoom 2 doubles around the centre: \(b)")
}

check(Canvas.preview(Size2(1180, 2556)) == Size2(590, 1280), "preview canvas keeps the shape")

// Timeline: positions, lookup and splitting.
do {
    let segs = [Segment(start: 0, end: 10), Segment(start: 2, end: 6, speed: 2), Segment(start: 0, end: 3, speed: 0.5)]
    check(TimelineMath.starts(segs) == [0, 10, 12], "segment starts account for speed")
    check(near(TimelineMath.total(segs), 18), "total length 10 + 2 + 6")
    check(TimelineMath.locate(segs, time: 5)! == (0, 5), "5 s is in the first clip")
    let cut = TimelineMath.locate(segs, time: 10)!
    check(cut.index == 1 && near(cut.offset, 0), "a time on a cut belongs to the next clip")
    let end = TimelineMath.locate(segs, time: 18)!
    check(end.index == 2 && near(end.offset, 6), "the very end belongs to the last clip")
    check(TimelineMath.locate([], time: 0) == nil, "empty timeline has no clip")
    check(TimelineMath.splitPoint(segs[1], offset: 1) == 4, "split 1 s into a 2× clip cuts at source 4 s")
    check(TimelineMath.splitPoint(segs[2], offset: 2) == 1, "split 2 s into a 0.5× clip cuts at source 1 s")
    check(TimelineMath.splitPoint(segs[0], offset: 0.05) == nil, "no split right at the start")
    check(TimelineMath.splitPoint(segs[0], offset: 9.95) == nil, "no split right at the end")
}

// Transitions overlap neighbouring clips.
do {
    let segs = [Segment(start: 0, end: 4, transitionOut: 1), Segment(start: 0, end: 4, transitionOut: 3), Segment(start: 0, end: 2)]
    let o = TimelineMath.overlaps(segs)
    check(o == [1, 1, 0], "overlaps capped at half a neighbour: \(o)")
    let p = TimelineMath.placements(segs)
    check(p.map(\.start) == [0, 3, 6], "starts move back by the overlap: \(p.map(\.start))")
    check(near(TimelineMath.total(segs), 8), "total = 4 + 4 + 2 - 1 - 1")
    check(near(p[0].visibleEnd, 3.5) && near(p[1].visibleStart, 3.5) && near(p[1].visibleEnd, 6.5) && near(p[2].visibleStart, 6.5),
          "visible strips are contiguous")
    let l = TimelineMath.locate(segs, time: 3.2)!
    check(l.index == 0 && near(l.offset, 3.2), "inside the first half of a transition is the outgoing clip")
    let l2 = TimelineMath.locate(segs, time: 3.6)!
    check(l2.index == 1 && near(l2.offset, 0.6), "second half is the incoming clip, offset from its real start")
    check(TimelineMath.locate(segs, time: 8)!.index == 2, "end is the last clip")
}

do {
    let mid = TransitionFrame.at(.dissolve, progress: 0.5)
    check(near(mid.bOpacity, 0.5) && near(mid.aOpacity, 1), "dissolve halfway")
    let fb = TransitionFrame.at(.fadeBlack, progress: 0.25)
    check(fb.bOpacity == 0 && fb.throughAmount > 0 && fb.throughAmount < 1, "fade black first half hides B")
    let fb2 = TransitionFrame.at(.fadeBlack, progress: 0.5)
    check(near(fb2.throughAmount, 1), "fade black fully black in the middle")
    let push = TransitionFrame.at(.pushLeft, progress: 1)
    check(near(push.aOffset.x, -1) && near(push.bOffset.x, 0), "push left ends with B in place")
    let wipe = TransitionFrame.at(.wipeRight, progress: 0)
    check(wipe.wipe!.w == 0, "wipe starts with nothing revealed")
}

do {
    let s0 = TextMotion.state(at: 1, start: 1, length: 3, animIn: .fade, animOut: .fade)
    check(near(s0.opacity, 0), "fade in starts transparent")
    let s1 = TextMotion.state(at: 2, start: 1, length: 3, animIn: .fade, animOut: .fade)
    check(near(s1.opacity, 1) && near(s1.scale, 1), "fully shown in the middle")
    check(!TextMotion.state(at: 0.5, start: 1, length: 3, animIn: .none, animOut: .none).visible, "hidden before start")
    check(!TextMotion.state(at: 4.1, start: 1, length: 3, animIn: .none, animOut: .none).visible, "hidden after end")
    let pop = TextMotion.state(at: 1.32, start: 1, length: 3, animIn: .pop, animOut: .none)
    check(pop.scale > 1, "pop overshoots: \(pop.scale)")
    let rise = TextMotion.state(at: 1.0, start: 1, length: 3, animIn: .slideUp, animOut: .none)
    check(rise.dy > 0, "rise starts below")
    check(near(KenBurns.zoomIn.motion(1).zoom, 1.2) && near(KenBurns.panLeft.motion(0.5).dx, 0), "Ken Burns ends")
    check(near(AudioEnvelope.gain(at: 0.5, length: 10, fadeIn: 1, fadeOut: 2), 0.5), "fade in halfway")
    check(near(AudioEnvelope.gain(at: 9, length: 10, fadeIn: 1, fadeOut: 2), 0.5), "fade out halfway")
}

// Sing mode: lining the song up with the take.
do {
    let p = SingMath.place(firstFrame: 100, songStarted: 100.4, songFrom: 30, songDuration: 200, takeLength: 60)!
    check(near(p.start, 0.4) && near(p.sourceStart, 30) && near(p.length, 59.6), "song starts just after the first frame")
    let early = SingMath.place(firstFrame: 100, songStarted: 100.1, songFrom: 30, songDuration: 200, takeLength: 60, nudge: -0.3)!
    check(near(early.start, 0) && near(early.sourceStart, 30.2) && near(early.length, 60), "nudged before the take: skips into the song")
    let ends = SingMath.place(firstFrame: 0, songStarted: 1, songFrom: 190, songDuration: 200, takeLength: 60)!
    check(near(ends.length, 10), "song runs out before the take ends")
    check(SingMath.place(firstFrame: 0, songStarted: 5, songFrom: 0, songDuration: 200, takeLength: 4) == nil, "take stopped before the song")
}

// Captions joined into phrases for translation.
do {
    func line(_ t: String, _ s: Double, _ e: Double) -> TimedLine { TimedLine(text: t, start: s, end: e) }
    let g = CaptionPhrases.group([line("je ne regrette", 0, 1), line("rien.", 1, 1.5), line("no regrets", 1.6, 2.5), line("at all", 4, 5)])
    check(g.map(\.text) == ["je ne regrette rien.", "no regrets", "at all"], "phrases end at sentences and pauses: \(g.map(\.text))")
    let l = CaptionPhrases.group([line("Non, rien", 0, 1), line("de rien", 1, 2), line("Non, je ne", 2, 3), line("regrette rien", 3, 4)],
                                 script: ["Non, rien de rien", "Non, je ne regrette rien"])
    check(l.map(\.text) == ["Non, rien de rien", "Non, je ne regrette rien"] && near(l[1].start, 2), "phrases follow lyric lines")
    check(CaptionPhrases.target(phrase: "fr", chosen: "en", sung: ["en-US", "fr-CA"]) == "en", "French line to English")
    check(CaptionPhrases.target(phrase: "en", chosen: "en", sung: ["en-US", "fr-CA"]) == "fr-CA", "English line to the other sung language")
    check(CaptionPhrases.target(phrase: "en", chosen: "en-GB", sung: ["en-US"]) == nil, "nothing to translate")
}

// Cover mix processing.
do {
    let rate = 48000.0
    func run(_ p: MixProcessor, _ l: inout [Float], _ r: inout [Float]) {
        l.withUnsafeMutableBufferPointer { lp in r.withUnsafeMutableBufferPointer { rp in
            var i = 0
            while i < lp.count { // tap-sized blocks
                let n = min(1024, lp.count - i)
                p.process([lp.baseAddress! + i, rp.baseAddress! + i], frames: n)
                i += n
            }
        } }
    }
    func rms(_ x: ArraySlice<Float>) -> Double { sqrt(x.reduce(0.0) { $0 + Double($1 * $1) } / Double(max(x.count, 1))) }
    func db(_ x: Double) -> Double { 20 * log10(max(x, 1e-12)) }
    func tone(_ hz: Double, _ amp: Float, _ secs: Double) -> [Float] {
        (0..<Int(secs * rate)).map { amp * Float(sin(2 * Double.pi * hz * Double($0) / rate)) }
    }

    // A quiet phone vocal (−32 dBFS-ish, 440 Hz) with a loud line in the middle, then silence.
    var v = tone(440, 0.035, 1) + tone(440, 0.35, 0.25) + tone(440, 0.035, 1.25) + [Float](repeating: 0, count: Int(rate))
    var w = v
    let level = Loudness.level(windowRMS: stride(from: 0, to: v.count - 2400, by: 2400).map { Float(rms(v[$0..<$0 + 2400])) })!
    var fx = VoiceFX.cover
    fx.gain = Loudness.voiceGain(level: level)
    run(VoiceChain(rate: rate, channels: 2, fx: fx), &v, &w)
    check(!v.contains { !$0.isFinite }, "voice chain output is finite")
    check(v.map(abs).max()! <= 0.9, "limiter keeps peaks under −1 dBFS (\(v.map(abs).max()!))")
    let soft = db(rms(v[Int(0.5 * rate)..<Int(0.9 * rate)])), loud = db(rms(v[Int(1.1 * rate)..<Int(1.22 * rate)]))
    check(loud - soft < 14, "compressor narrows the 20 dB jump to \(Int(loud - soft)) dB")
    check(soft > -32, "quiet singing is brought up (\(Int(soft)) dBFS)")
    let tail = rms(v[Int(2.6 * rate)..<Int(2.9 * rate)])
    let late = db(rms(v[Int(2.0 * rate)..<Int(2.4 * rate)]))
    check(db(tail) - late > -24 && db(tail) - late < -6, "reverb tail \(Int(db(tail) - late)) dB under the voice after it stops")
    check(v[Int(2.6 * rate)..<Int(3.0 * rate)] != w[Int(2.6 * rate)..<Int(3.0 * rate)], "reverb is stereo")
    var off = tone(440, 0.1, 0.2), off2 = off
    let before = off
    run(VoiceChain(rate: rate, channels: 2, fx: VoiceFX()), &off, &off2)
    check(off == before, "polish off leaves the voice untouched")

    // Song: a centred "singer" at 1 kHz is cut; a centred bass at 60 Hz and a wide guitar stay.
    let n = Int(rate)
    let voiceC = tone(1000, 0.3, 1), bass = tone(60, 0.3, 1), wide = tone(1500, 0.3, 1)
    func measure(_ src: [Float], _ ofL: [Float], _ ofR: [Float]) -> Double { db(rms(ofL[n / 2..<n])) - db(rms(src[n / 2..<n])) }
    var sf = SongFX(); sf.vocalCut = 1
    var l = voiceC, r = voiceC
    run(SongChain(rate: rate, channels: 2, fx: sf), &l, &r)
    check(measure(voiceC, l, r) < -12, "centre vocal lowered by \(Int(-measure(voiceC, l, r))) dB")
    l = bass; r = bass
    run(SongChain(rate: rate, channels: 2, fx: sf), &l, &r)
    check(measure(bass, l, r) > -2.5, "centre bass kept (\(String(format: "%.1f", measure(bass, l, r))) dB)")
    l = wide; r = wide.map { -$0 }
    run(SongChain(rate: rate, channels: 2, fx: sf), &l, &r)
    check(abs(measure(wide, l, r)) < 0.5, "wide (side) parts kept")
    // Speed: a minute of stereo 48 kHz through the full chain.
    var bl = tone(220, 0.1, 60), br = bl
    let chain = VoiceChain(rate: rate, channels: 2, fx: fx)
    let t0 = Date()
    run(chain, &bl, &br)
    let took = Date().timeIntervalSince(t0)
    var sl = tone(220, 0.1, 60), sr = sl
    var songAll = SongFX(); songAll.vocalCut = 1; songAll.makeRoom = 1
    let t2 = Date(); run(SongChain(rate: rate, channels: 2, fx: songAll), &sl, &sr)
    let songTook = Date().timeIntervalSince(t2)
    check(songTook < 2, "a minute of song processed in \(String(format: "%.2f", songTook)) s")
    check(took < 2, "a minute of voice processed in \(String(format: "%.2f", took)) s (\(Int(60 / took))× real time)")
    check(abs(Loudness.songVolume(level: -9) - 0.3) < 0.03, "a loud master sits about 4.5 dB under the voice")
}

print(failures == 0 ? "\nAll checks passed" : "\n\(failures) failed")
exit(failures == 0 ? 0 : 1)
