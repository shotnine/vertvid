import Foundation

/// Lines up pasted lyrics (or a script) with the words the speech recognizer heard, so captions
/// show the real words at the time they're sung. Misheard words still anchor by similarity
/// (accents, case and punctuation are ignored); words the recognizer missed get times shared
/// out between the neighbours it did hear.
enum LyricsAlign {
    struct Word { let text: String; let line: Int; var start = 0.0; var end = 0.0; var timed = false }

    /// Words from the lyrics, with the line each is on (blank lines don't count).
    static func words(in script: String) -> [Word] {
        var out: [Word] = []
        var line = 0
        for raw in script.components(separatedBy: .newlines) {
            let parts = raw.split(whereSeparator: \.isWhitespace).map(String.init).filter { !key($0).isEmpty }
            guard !parts.isEmpty else { continue }
            out += parts.map { Word(text: $0, line: line) }
            line += 1
        }
        return out
    }

    /// Lower case, no accents, letters and digits only: "T'aime," → "taime".
    static func key(_ s: String) -> String {
        let folded = s.folding(options: [.diacriticInsensitive, .caseInsensitive, .widthInsensitive], locale: nil)
        return String(folded.unicodeScalars.filter { CharacterSet.alphanumerics.contains($0) }.map(Character.init))
    }

    /// 0 (nothing alike) … 1 (same).
    static func similarity(_ a: String, _ b: String) -> Double {
        if a == b { return a.isEmpty ? 0 : 1 }
        let x = Array(a), y = Array(b)
        guard !x.isEmpty, !y.isEmpty else { return 0 }
        var prev = Array(0...y.count), cur = [Int](repeating: 0, count: y.count + 1)
        for i in 1...x.count {
            cur[0] = i
            for j in 1...y.count {
                cur[j] = min(prev[j] + 1, cur[j - 1] + 1, prev[j - 1] + (x[i - 1] == y[j - 1] ? 0 : 1))
            }
            swap(&prev, &cur)
        }
        return 1 - Double(prev[y.count]) / Double(max(x.count, y.count))
    }

    /// Below this, a pair isn't treated as the same word.
    static let minMatch = 0.45
    static let gap = -0.35

    /// Times the lyric words from the heard words. Returns only the words that belong in the video:
    /// lyrics before the first heard word or after the last one are left out (the video may hold
    /// only part of the song), and so is a long stretch nobody sang (a verse that was cut).
    static func align(script: String, heard: [SpokenWord]) -> [Word] {
        var lyr = words(in: script)
        let rec = heard.filter { !key($0.text).isEmpty }
        guard !lyr.isEmpty, !rec.isEmpty else { return [] }
        let lk = lyr.map { key($0.text) }, rk = rec.map { key($0.text) }
        let n = lyr.count, m = rec.count

        // Global alignment (Needleman–Wunsch) where a match scores by similarity. Free skips at
        // both ends of the lyrics, so the video can start and end mid-song.
        var score = [[Double]](repeating: [Double](repeating: 0, count: m + 1), count: n + 1)
        var move = [[UInt8]](repeating: [UInt8](repeating: 0, count: m + 1), count: n + 1)   // 1 diag, 2 up (skip lyric), 3 left (skip heard)
        for j in 1...m { score[0][j] = score[0][j - 1] + gap; move[0][j] = 3 }
        for i in 1...n { score[i][0] = 0; move[i][0] = 2 }                                    // free leading lyrics
        for i in 1...n {
            for j in 1...m {
                let s = similarity(lk[i - 1], rk[j - 1])
                let diag = score[i - 1][j - 1] + (s >= minMatch ? s * 2 - 0.5 : -1)
                let up = score[i - 1][j] + (j == m ? 0 : gap)                                    // free trailing lyrics
                let left = score[i][j - 1] + gap
                if diag >= up, diag >= left { score[i][j] = diag; move[i][j] = 1 }
                else if up >= left { score[i][j] = up; move[i][j] = 2 }
                else { score[i][j] = left; move[i][j] = 3 }
            }
        }
        var i = n, j = m
        while i > 0, j > 0 {
            switch move[i][j] {
            case 1:
                if similarity(lk[i - 1], rk[j - 1]) >= minMatch {
                    lyr[i - 1].start = rec[j - 1].start; lyr[i - 1].end = rec[j - 1].end; lyr[i - 1].timed = true
                }
                i -= 1; j -= 1
            case 2: i -= 1
            default: j -= 1
            }
        }

        let anchors = lyr.indices.filter { lyr[$0].timed }
        guard let first = anchors.first, let last = anchors.last else { return [] }
        // Words on the same line as the first / last heard word are kept and placed next to it.
        var lo = first, hi = last
        while lo > 0, lyr[lo - 1].line == lyr[first].line { lo -= 1 }
        while hi < n - 1, lyr[hi + 1].line == lyr[last].line { hi += 1 }
        let typical = 0.35
        for k in stride(from: first - 1, through: lo, by: -1) {
            let next = lyr[k + 1].start
            lyr[k].end = next; lyr[k].start = max(0, next - typical)
        }
        if hi > last {
            for k in (last + 1)...hi {
                let prev = lyr[k - 1].end
                lyr[k].start = prev; lyr[k].end = prev + typical
            }
        }

        // Missed words between two heard ones share the time between them, by length.
        var keep = [Bool](repeating: true, count: n)
        for (a, b) in zip(anchors, anchors.dropFirst()) where b - a > 1 {
            let run = (a + 1)..<b
            let from = lyr[a].end, to = max(lyr[b].start, from)
            // A long run squeezed into almost no time was never sung here (e.g. a verse cut from the video).
            if run.count >= 8, (to - from) / Double(run.count) < 0.12 { run.forEach { keep[$0] = false }; continue }
            let weights = run.map { Double(max(key(lyr[$0].text).count, 1)) + 1 }
            let total = weights.reduce(0, +)
            var t = from
            for (k, w) in zip(run, weights) {
                let d = (to - from) * w / total
                lyr[k].start = t; lyr[k].end = t + d; t += d
            }
        }
        return (lo...hi).filter { keep[$0] }.map { lyr[$0] }
    }

    /// Captions that follow the lyric lines: a long line is split into even pieces of at most `maxWords`.
    static func captions(_ words: [Word], maxWords: Int) -> [(text: String, start: Double, end: Double)] {
        var out: [(text: String, start: Double, end: Double)] = []
        var k = 0
        while k < words.count {
            var e = k
            while e + 1 < words.count, words[e + 1].line == words[k].line { e += 1 }
            let line = Array(words[k...e])
            let pieces = Int((Double(line.count) / Double(max(maxWords, 1))).rounded(.up))
            let size = Int((Double(line.count) / Double(pieces)).rounded(.up))
            for p in stride(from: 0, to: line.count, by: size) {
                let chunk = line[p..<min(p + size, line.count)]
                out.append((chunk.map(\.text).joined(separator: " "), chunk.first!.start, chunk.last!.end))
            }
            k = e + 1
        }
        // Up a little longer, never over the next one.
        for i in out.indices {
            let next = i + 1 < out.count ? out[i + 1].start : .infinity
            out[i].end = min(max(out[i].end + 0.35, out[i].start + 0.6), next)
        }
        return out
    }
}
