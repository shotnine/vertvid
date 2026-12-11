import Foundation

/// A clip's place on the timeline: the part of its source it uses and how fast it plays.
public struct Segment: Equatable, Sendable {
    public var start: Double
    public var end: Double
    public var speed: Double
    public init(start: Double, end: Double, speed: Double = 1) {
        self.start = start; self.end = end; self.speed = speed
    }
    /// Seconds it takes on the timeline.
    public var length: Double { max(end - start, 0) / max(speed, 0.01) }
}

public enum TimelineMath {
    /// Shortest piece a trim or split may leave, in source seconds.
    public static let minLength = 0.1

    public static func total(_ segs: [Segment]) -> Double { segs.reduce(0) { $0 + $1.length } }

    /// Timeline time where each segment begins.
    public static func starts(_ segs: [Segment]) -> [Double] {
        var t = 0.0
        return segs.map { s in defer { t += s.length }; return t }
    }

    /// The segment playing at `time`, and how far into it (timeline seconds). A time exactly on a cut belongs
    /// to the clip that starts there; the very end belongs to the last clip.
    public static func locate(_ segs: [Segment], time: Double) -> (index: Int, offset: Double)? {
        guard !segs.isEmpty else { return nil }
        var t = 0.0
        for (i, s) in segs.enumerated() {
            if time < t + s.length { return (i, max(time - t, 0)) }
            t += s.length
        }
        return (segs.count - 1, segs[segs.count - 1].length)
    }

    /// Source time to cut a segment at, `offset` timeline seconds into it, or nil if either side would be too short.
    public static func splitPoint(_ seg: Segment, offset: Double) -> Double? {
        let s = seg.start + offset * seg.speed
        guard s - seg.start >= minLength, seg.end - s >= minLength else { return nil }
        return s
    }
}
