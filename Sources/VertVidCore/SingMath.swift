import Foundation

/// Where a song goes on the timeline of a recorded take, so it lines up with what the singer heard.
public struct SongPlacement: Equatable, Sendable {
    /// Timeline position of the song bar.
    public var start: Double
    /// Where in the song file it begins.
    public var sourceStart: Double
    public var length: Double
}

public enum SingMath {
    /// Times are host-clock seconds. `firstFrame` is the take's first video frame; the song was at `songFrom`
    /// seconds when the clock read `songStarted`. `nudge` > 0 plays the song later against the voice.
    /// Nil when no part of the song falls inside the take.
    public static func place(firstFrame: Double, songStarted: Double, songFrom: Double, songDuration: Double,
                             takeLength: Double, nudge: Double = 0) -> SongPlacement? {
        var start = songStarted - firstFrame + nudge
        var source = songFrom
        if start < 0 { source -= start; start = 0 }
        let length = min(takeLength - start, songDuration - source)
        guard length > 0.05 else { return nil }
        return SongPlacement(start: start, sourceStart: source, length: length)
    }
}

/// A timed piece of caption text.
public struct TimedLine: Equatable, Sendable {
    public var text: String
    public var start: Double
    public var end: Double
    public init(text: String, start: Double, end: Double) { self.text = text; self.start = start; self.end = end }
}

public enum CaptionPhrases {
    /// Joins short captions into whole phrases, which translate far better than a few words at a time.
    /// A phrase ends at a lyric line's end, a pause, the end of a sentence, or when it gets too long.
    public static func group(_ lines: [TimedLine], script: [String] = [], maxWords: Int = 12, maxGap: Double = 0.5,
                             maxLength: Double = 7) -> [TimedLine] {
        let whole = Set(script.map(key)).subtracting([""])
        var out: [TimedLine] = []
        var cur: TimedLine?
        for l in lines.sorted(by: { $0.start < $1.start }) {
            guard let c = cur else { cur = l; continue }
            let sentenceEnd = c.text.last.map { ".?!…".contains($0) } ?? false
            if sentenceEnd || whole.contains(key(c.text)) || l.start - c.end > maxGap
                || words(c.text) + words(l.text) > maxWords || l.end - c.start > maxLength {
                out.append(c)
                cur = l
            } else {
                cur = TimedLine(text: c.text + " " + l.text, start: c.start, end: max(c.end, l.end))
            }
        }
        if let cur { out.append(cur) }
        return out
    }

    private static func words(_ s: String) -> Int { s.split(whereSeparator: \.isWhitespace).count }
    /// Letters and digits only, so spacing and punctuation don't matter when matching a lyric line.
    private static func key(_ s: String) -> String { String(s.lowercased().filter { $0.isLetter || $0.isNumber }) }

    /// Which language to translate a phrase into. A phrase already in the chosen language goes into the
    /// other sung language instead, so a song that mixes two shows both on every line.
    public static func target(phrase: String, chosen: String, sung: [String]) -> String? {
        if !same(phrase, chosen) { return chosen }
        return sung.first { !same($0, chosen) }
    }

    /// Same language, whatever the region ("fr-CA" and "fr").
    public static func same(_ a: String, _ b: String) -> Bool { code(a) == code(b) }
    public static func code(_ id: String) -> String { String(id.prefix { $0 != "-" && $0 != "_" }).lowercased() }
}
