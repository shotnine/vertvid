import Foundation

// Audio processing for singing covers: vocal polish (EQ, de-esser, compressor, reverb, limiter) and
// "make room" for the voice in the backing song (lower its centre vocal, dip the voice's range).
// Platform-neutral so it runs in the Dev checks; the app runs it inside an MTAudioProcessingTap.

/// Processing for a voice: the take's mic audio or a voiceover.
public struct VoiceFX: Equatable, Hashable, Codable, Sendable {
    public var on = false
    /// Gain before everything else, in dB, so the chain sees a steady level. Set by Balance.
    public var gain = 0.0
    /// Evens out loud and soft lines, 0…1.
    public var smooth = 0.6
    /// Clarity: presence and air boost, 0…1.
    public var bright = 0.5
    /// Reverb amount, 0…1.
    public var reverb = 0.25
    /// Reverb size: 0 = small room, 1 = big hall.
    public var space = 0.45

    public init() {}

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let d = VoiceFX()
        on = (try? c.decode(Bool.self, forKey: .on)) ?? d.on
        gain = (try? c.decode(Double.self, forKey: .gain)) ?? d.gain
        smooth = (try? c.decode(Double.self, forKey: .smooth)) ?? d.smooth
        bright = (try? c.decode(Double.self, forKey: .bright)) ?? d.bright
        reverb = (try? c.decode(Double.self, forKey: .reverb)) ?? d.reverb
        space = (try? c.decode(Double.self, forKey: .space)) ?? d.space
    }

    /// A good starting point for a sung vocal.
    public static var cover: VoiceFX { var f = VoiceFX(); f.on = true; return f }
}

/// Processing for a backing song.
public struct SongFX: Equatable, Hashable, Codable, Sendable {
    /// Lowers the original singer (centre of a stereo mix), 0…1.
    public var vocalCut = 0.0
    /// Dips the song where a voice sits, 0…1, so yours comes through without being louder.
    public var makeRoom = 0.0

    public init() {}

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        vocalCut = (try? c.decode(Double.self, forKey: .vocalCut)) ?? 0
        makeRoom = (try? c.decode(Double.self, forKey: .makeRoom)) ?? 0
    }

    public var isActive: Bool { vocalCut > 0.001 || makeRoom > 0.001 }
}

// MARK: - Building blocks

@inline(__always) func dbToGain(_ db: Double) -> Float { Float(pow(10, db / 20)) }
@inline(__always) func gainToDB(_ g: Float) -> Float { 20 * log10(max(g, 1e-9)) }

/// RBJ cookbook biquad, transposed direct form II.
public struct Biquad {
    public enum Kind { case lowpass, highpass, bandpass, peak, lowShelf, highShelf }
    var b0: Float = 1, b1: Float = 0, b2: Float = 0, a1: Float = 0, a2: Float = 0
    var z1: Float = 0, z2: Float = 0

    public init() {}

    public init(_ kind: Kind, f: Double, q: Double = 0.7071, db: Double = 0, rate: Double) {
        set(kind, f: f, q: q, db: db, rate: rate)
    }

    /// Changes the coefficients but keeps the state, so it can be retuned while playing.
    public mutating func set(_ kind: Kind, f: Double, q: Double = 0.7071, db: Double = 0, rate: Double) {
        let w = 2 * Double.pi * min(f, rate * 0.45) / rate
        let cw = cos(w), sw = sin(w)
        let alpha = sw / (2 * q)
        let A = pow(10, db / 40)
        var b0 = 1.0, b1 = 0.0, b2 = 0.0, a0 = 1.0, a1 = 0.0, a2 = 0.0
        switch kind {
        case .lowpass:
            b0 = (1 - cw) / 2; b1 = 1 - cw; b2 = b0; a0 = 1 + alpha; a1 = -2 * cw; a2 = 1 - alpha
        case .highpass:
            b0 = (1 + cw) / 2; b1 = -(1 + cw); b2 = b0; a0 = 1 + alpha; a1 = -2 * cw; a2 = 1 - alpha
        case .bandpass:
            b0 = alpha; b1 = 0; b2 = -alpha; a0 = 1 + alpha; a1 = -2 * cw; a2 = 1 - alpha
        case .peak:
            b0 = 1 + alpha * A; b1 = -2 * cw; b2 = 1 - alpha * A
            a0 = 1 + alpha / A; a1 = -2 * cw; a2 = 1 - alpha / A
        case .lowShelf:
            let s = 2 * sqrt(A) * alpha
            b0 = A * ((A + 1) - (A - 1) * cw + s); b1 = 2 * A * ((A - 1) - (A + 1) * cw); b2 = A * ((A + 1) - (A - 1) * cw - s)
            a0 = (A + 1) + (A - 1) * cw + s; a1 = -2 * ((A - 1) + (A + 1) * cw); a2 = (A + 1) + (A - 1) * cw - s
        case .highShelf:
            let s = 2 * sqrt(A) * alpha
            b0 = A * ((A + 1) + (A - 1) * cw + s); b1 = -2 * A * ((A - 1) + (A + 1) * cw); b2 = A * ((A + 1) + (A - 1) * cw - s)
            a0 = (A + 1) - (A - 1) * cw + s; a1 = 2 * ((A - 1) - (A + 1) * cw); a2 = (A + 1) - (A - 1) * cw - s
        }
        self.b0 = Float(b0 / a0); self.b1 = Float(b1 / a0); self.b2 = Float(b2 / a0)
        self.a1 = Float(a1 / a0); self.a2 = Float(a2 / a0)
    }

    @inline(__always) public mutating func run(_ x: Float) -> Float {
        let y = b0 * x + z1
        z1 = b1 * x - a1 * y + z2
        z2 = b2 * x - a2 * y
        if abs(z1) < 1e-15 { z1 = 0 } // no denormals on silence
        if abs(z2) < 1e-15 { z2 = 0 }
        return y
    }
}

/// Smoothing coefficient for a time constant.
@inline(__always) func coeff(_ seconds: Double, _ rate: Double) -> Float { Float(exp(-1 / (max(seconds, 1e-4) * rate))) }

/// Freeverb (Jezar's public-domain design), scaled to the sample rate, with a short pre-delay.
/// Delay lines live in one raw buffer: this runs per sample on the audio thread.
final class Reverb {
    private static let combs = [1116, 1188, 1277, 1356, 1422, 1491, 1557, 1617]
    private static let allpasses = [556, 441, 341, 225]
    private static let spread = 23

    // Lines 0..<16: combs (8 left, 8 right). 16..<24: allpasses (4 left, 4 right). 24: pre-delay.
    private let lines: Int
    private let mem: UnsafeMutablePointer<Float>
    private let start: UnsafeMutablePointer<Int>, size: UnsafeMutablePointer<Int>, pos: UnsafeMutablePointer<Int>
    private let store: UnsafeMutablePointer<Float> // comb damping state
    private var send = Biquad(), sendLow = Biquad()
    var feedback: Float = 0.84
    var damp: Float = 0.4

    init(rate: Double) {
        let s = rate / 44100
        var sizes = Self.combs.map { Int(Double($0) * s) } + Self.combs.map { Int(Double($0 + Self.spread) * s) }
        sizes += Self.allpasses.map { Int(Double($0) * s) } + Self.allpasses.map { Int(Double($0 + Self.spread) * s) }
        sizes.append(Int(0.022 * rate)) // pre-delay keeps the words clear of the tail
        sizes = sizes.map { max($0, 1) }
        lines = sizes.count
        let total = sizes.reduce(0, +)
        mem = .allocate(capacity: total); mem.initialize(repeating: 0, count: total)
        start = .allocate(capacity: lines); size = .allocate(capacity: lines); pos = .allocate(capacity: lines)
        store = .allocate(capacity: 16); store.initialize(repeating: 0, count: 16)
        var o = 0
        for (k, n) in sizes.enumerated() { start[k] = o; size[k] = n; pos[k] = 0; o += n }
        // Only the body of the voice goes to the reverb: no rumble, no hiss.
        send = Biquad(.highpass, f: 220, rate: rate)
        sendLow = Biquad(.lowpass, f: 7500, rate: rate)
    }

    deinit {
        mem.deallocate(); start.deallocate(); size.deallocate(); pos.deallocate(); store.deallocate()
    }

    func set(space: Double) {
        let s = min(max(space, 0), 1)
        feedback = Float(0.70 + 0.27 * s) // Freeverb room size 0.7…0.97
        damp = Float(0.5 - 0.2 * s)       // bigger spaces sound a little brighter and longer
    }

    /// Wet stereo for a block of mono input, added into `l` and `r` scaled by `wet`.
    func run(_ input: UnsafePointer<Float>, frames: Int, wet: Float, l outL: UnsafeMutablePointer<Float>, r outR: UnsafeMutablePointer<Float>) {
        let fb = feedback, dm = damp, und = 1 - damp
        let pre = lines - 1
        for f in 0..<frames {
            // Pre-delay.
            let pi = start[pre] + pos[pre]
            let d = mem[pi]
            mem[pi] = sendLow.run(send.run(input[f]))
            pos[pre] += 1; if pos[pre] == size[pre] { pos[pre] = 0 }
            let x = d * 0.015
            var l: Float = 0, r: Float = 0
            for k in 0..<16 {
                let i = start[k] + pos[k]
                let y = mem[i]
                var st = y * und + store[k] * dm
                if abs(st) < 1e-15 { st = 0 }
                store[k] = st
                mem[i] = x + st * fb
                pos[k] += 1; if pos[k] == size[k] { pos[k] = 0 }
                if k < 8 { l += y } else { r += y }
            }
            for k in 16..<24 {
                let i = start[k] + pos[k]
                let b = mem[i]
                let v = k < 20 ? l : r
                mem[i] = v + b * 0.5
                pos[k] += 1; if pos[k] == size[k] { pos[k] = 0 }
                if k < 20 { l = b - v } else { r = b - v }
            }
            outL[f] += l * wet
            outR[f] += r * wet
        }
    }
}

/// Processes blocks of non-interleaved float audio in place.
public protocol MixProcessor: AnyObject {
    func process(_ channels: [UnsafeMutablePointer<Float>], frames: Int)
}

// MARK: - Voice

public final class VoiceChain: MixProcessor {
    private let rate: Double
    private let count: Int
    private var fx = VoiceFX()
    /// Per channel: 5 EQ filters (rumble ×2, mud, presence, air).
    private let eq: UnsafeMutablePointer<Biquad>
    private let split: UnsafeMutablePointer<Float> // one-pole lowpass per channel, for the de-esser's band split
    private var splitA: Float = 0
    private var sibDetect = Biquad()
    private let reverb: Reverb
    private var mono: UnsafeMutablePointer<Float>, wetL: UnsafeMutablePointer<Float>, wetR: UnsafeMutablePointer<Float>
    private var capacity = 0

    private var env: Float = 0, sibEnv: Float = 0, fullEnv: Float = 0
    private var compGain: Float = 1, essGain: Float = 1, limGain: Float = 1
    private var compTarget: Float = 1, essTarget: Float = 1
    private var phase = 0
    private var inGain: Float = 1, makeup: Float = 1, wet: Float = 0
    private var threshold: Float = -20, ratio: Float = 3
    private let atk: Float, rel: Float, gAtk: Float, gRel: Float, sibAtk: Float, sibRel: Float, limRel: Float
    /// Gains are worked out every this many samples (a third of a millisecond): log/pow per sample is too slow.
    private static let control = 16

    public init(rate: Double, channels: Int, fx: VoiceFX) {
        self.rate = rate
        count = max(channels, 1)
        eq = .allocate(capacity: count * 5); eq.initialize(repeating: Biquad(), count: count * 5)
        split = .allocate(capacity: count); split.initialize(repeating: 0, count: count)
        mono = .allocate(capacity: 1); wetL = .allocate(capacity: 1); wetR = .allocate(capacity: 1)
        reverb = Reverb(rate: rate)
        atk = coeff(0.004, rate); rel = coeff(0.12, rate)
        gAtk = coeff(0.006, rate); gRel = coeff(0.15, rate)
        sibAtk = coeff(0.001, rate); sibRel = coeff(0.04, rate)
        limRel = coeff(0.08, rate)
        set(fx)
    }

    deinit { eq.deallocate(); split.deallocate(); mono.deallocate(); wetL.deallocate(); wetR.deallocate() }

    public func set(_ fx: VoiceFX) {
        self.fx = fx
        let b = min(max(fx.bright, 0), 1)
        for c in 0..<count {
            let e = eq + c * 5
            // 4th-order rumble cut: handling noise, wind, the phone's own hum.
            e[0].set(.highpass, f: 85, q: 0.54, rate: rate)
            e[1].set(.highpass, f: 85, q: 1.31, rate: rate)
            e[2].set(.peak, f: 320, q: 1.0, db: -3, rate: rate)            // boxy phone-mic tone
            e[3].set(.peak, f: 3800, q: 0.8, db: 1 + 4 * b, rate: rate)    // words cut through the band
            e[4].set(.highShelf, f: 10000, q: 0.7, db: 4 * b, rate: rate)  // studio sheen
        }
        splitA = Float(exp(-2 * Double.pi * 5500 / rate))
        sibDetect.set(.bandpass, f: 7000, q: 1.2, rate: rate)
        reverb.set(space: fx.space)
        let s = Float(min(max(fx.smooth, 0), 1))
        threshold = -14 - 12 * s
        ratio = 1.5 + 3 * s
        // Bring the level back up after compression (about half the reduction at a typical loud line).
        makeup = dbToGain(Double((-threshold - 15) * (1 - 1 / ratio) * 0.6))
        inGain = dbToGain(min(max(fx.gain, -24), 30))
        wet = Float(min(max(fx.reverb, 0), 1)) * 3 // Freeverb's wet scale
    }

    private func reserve(_ frames: Int) {
        guard frames > capacity else { return }
        mono.deallocate(); wetL.deallocate(); wetR.deallocate()
        capacity = frames
        mono = .allocate(capacity: frames); wetL = .allocate(capacity: frames); wetR = .allocate(capacity: frames)
    }

    public func process(_ ch: [UnsafeMutablePointer<Float>], frames: Int) {
        guard fx.on, !ch.isEmpty, frames > 0 else { return }
        reserve(frames)
        let n = min(ch.count, count)
        let inv = 1 / Float(n)
        let ceiling: Float = 0.89 // -1 dBFS
        let ratioInv = 1 - 1 / ratio
        let knee: Float = 6
        // Locals for the loop: class properties would be checked for exclusive access on every sample.
        var env = env, sibEnv = sibEnv, fullEnv = fullEnv
        var compGain = compGain, essGain = essGain, limGain = limGain
        var compTarget = compTarget, essTarget = essTarget, phase = phase
        var sib = sibDetect
        let inGain = inGain, makeup = makeup, threshold = threshold, splitA = splitA
        let atk = atk, rel = rel, gAtk = gAtk, gRel = gRel, sibAtk = sibAtk, sibRel = sibRel, limRel = limRel
        let mono = mono

        // EQ per channel.
        for c in 0..<n {
            let x = ch[c], e = eq + c * 5
            var f0 = e[0], f1 = e[1], f2 = e[2], f3 = e[3], f4 = e[4]
            for f in 0..<frames { x[f] = f4.run(f3.run(f2.run(f1.run(f0.run(x[f] * inGain))))) }
            e[0] = f0; e[1] = f1; e[2] = f2; e[3] = f3; e[4] = f4
        }
        for f in 0..<frames {
            var m: Float = 0
            for c in 0..<n { m += ch[c][f] }
            mono[f] = m * inv
        }

        // Dynamics: compressor and de-esser gains from the mono sum, applied to every channel.
        for f in 0..<frames {
            let x = mono[f]
            let sq = x * x
            env = sq > env ? atk * env + (1 - atk) * sq : rel * env + (1 - rel) * sq
            let sb = sib.run(x)
            let s2 = sb * sb
            sibEnv = s2 > sibEnv ? sibAtk * sibEnv + (1 - sibAtk) * s2 : sibRel * sibEnv + (1 - sibRel) * s2
            fullEnv = sq > fullEnv ? sibAtk * fullEnv + (1 - sibAtk) * sq : sibRel * fullEnv + (1 - sibRel) * sq
            if phase == 0 {
                // Compressor: soft knee.
                let over = 10 * log10(max(env, 1e-12)) - threshold
                var reduce: Float = 0
                if over > knee / 2 { reduce = over * ratioInv }
                else if over > -knee / 2 { let k = over + knee / 2; reduce = ratioInv * k * k / (2 * knee) }
                compTarget = powf(10, -reduce / 20)
                // De-esser: when "s" and "t" energy jumps above the voice's body, turn the highs down.
                let sibOver = 10 * log10(max(sibEnv, 1e-12) / max(fullEnv, 1e-12)) + 8
                essTarget = sibOver > 0 ? powf(10, -min(sibOver * 1.2, 9) / 20) : 1
            }
            phase += 1; if phase == Self.control { phase = 0 }
            compGain = compTarget < compGain ? gAtk * compGain + (1 - gAtk) * compTarget : gRel * compGain + (1 - gRel) * compTarget
            essGain = essTarget < essGain ? sibAtk * essGain + (1 - sibAtk) * essTarget : sibRel * essGain + (1 - sibRel) * essTarget
            let g = compGain * makeup
            var send: Float = 0
            for c in 0..<n {
                let v = ch[c][f]
                let low = splitA * split[c] + (1 - splitA) * v
                split[c] = low
                let y = (low + (v - low) * essGain) * g
                ch[c][f] = y
                send += y
            }
            mono[f] = send * inv
        }

        // Reverb on the polished voice.
        if wet > 0 {
            wetL.initialize(repeating: 0, count: frames); wetR.initialize(repeating: 0, count: frames)
            reverb.run(mono, frames: frames, wet: wet, l: wetL, r: wetR)
            if n == 1 {
                for f in 0..<frames { ch[0][f] += (wetL[f] + wetR[f]) * 0.5 }
            } else {
                for f in 0..<frames { ch[0][f] += wetL[f]; ch[1][f] += wetR[f] }
                for c in 2..<max(n, 2) { for f in 0..<frames { ch[c][f] += (wetL[f] + wetR[f]) * 0.5 } }
            }
        }

        // Peak limiter: instant attack, smooth release, so loud notes never clip.
        for f in 0..<frames {
            var peak: Float = 0
            for c in 0..<n { peak = max(peak, abs(ch[c][f])) }
            let want: Float = peak * limGain > ceiling ? ceiling / peak : 1
            limGain = want < limGain ? want : limRel * limGain + (1 - limRel) * want
            for c in 0..<n { ch[c][f] = min(max(ch[c][f] * limGain, -1), 1) }
        }

        self.env = env; self.sibEnv = sibEnv; self.fullEnv = fullEnv
        self.compGain = compGain; self.essGain = essGain; self.limGain = limGain
        self.compTarget = compTarget; self.essTarget = essTarget; self.phase = phase
        sibDetect = sib
    }
}

// MARK: - Song

public final class SongChain: MixProcessor {
    private let rate: Double
    private let count: Int
    private var fx = SongFX()
    // Mid band where the lead vocal lives, taken out of the mid channel only (bass and drums stay).
    private var bandHP1 = Biquad(), bandHP2 = Biquad(), bandLP1 = Biquad(), bandLP2 = Biquad()
    private var room: [Biquad], roomLow: [Biquad]

    public init(rate: Double, channels: Int, fx: SongFX) {
        self.rate = rate
        count = max(channels, 1)
        room = Array(repeating: Biquad(), count: count); roomLow = room
        set(fx)
    }

    public func set(_ fx: SongFX) {
        self.fx = fx
        bandHP1.set(.highpass, f: 180, q: 0.54, rate: rate); bandHP2.set(.highpass, f: 180, q: 1.31, rate: rate)
        bandLP1.set(.lowpass, f: 6500, q: 0.54, rate: rate); bandLP2.set(.lowpass, f: 6500, q: 1.31, rate: rate)
        let m = min(max(fx.makeRoom, 0), 1)
        for c in 0..<count {
            room[c].set(.peak, f: 2800, q: 0.9, db: -4.5 * m, rate: rate)
            roomLow[c].set(.peak, f: 450, q: 1.0, db: -2 * m, rate: rate)
        }
    }

    public func process(_ ch: [UnsafeMutablePointer<Float>], frames: Int) {
        guard fx.isActive, !ch.isEmpty else { return }
        let cut = Float(min(max(fx.vocalCut, 0), 1)) * 0.92
        let roomOn = fx.makeRoom > 0.001
        let stereo = ch.count >= 2 && count >= 2
        for f in 0..<frames {
            if stereo, cut > 0 {
                let l = ch[0][f], r = ch[1][f]
                let mid = (l + r) * 0.5, side = (l - r) * 0.5
                let band = bandLP2.run(bandLP1.run(bandHP2.run(bandHP1.run(mid))))
                let m = mid - band * cut
                ch[0][f] = m + side
                ch[1][f] = m - side
            }
            if roomOn {
                for c in 0..<min(ch.count, count) { ch[c][f] = roomLow[c].run(room[c].run(ch[c][f])) }
            }
        }
    }
}

// MARK: - Levels

public enum Loudness {
    /// The level of the loud parts, in dBFS: the 85th percentile of 50 ms windows that aren't silence.
    /// Robust against pauses between lines and a single shout.
    public static func level(windowRMS: [Float]) -> Double? {
        let db = windowRMS.map { Double(gainToDB($0)) }.filter { $0 > -55 }
        guard db.count >= 4 else { return nil }
        let sorted = db.sorted()
        return sorted[min(Int(Double(sorted.count) * 0.85), sorted.count - 1)]
    }

    /// Voice level for a cover, in dBFS (loud parts, before the limiter).
    public static let voiceTarget = -15.0
    /// How far below the voice the song sits.
    public static let songBelowVoice = 4.5

    /// Gain in dB that brings the voice to the target.
    public static func voiceGain(level: Double) -> Double { min(max(voiceTarget - level, -18), 24) }

    /// Song volume (0…1) that puts it a few dB under the voice. AVFoundation mixes can't boost.
    public static func songVolume(level: Double, voice: Double = voiceTarget) -> Double {
        let db = (voice - songBelowVoice) - level
        return min(max(pow(10, db / 20), 0.05), 1)
    }
}
