import AVFoundation
import UIKit
import VertVidCore

/// Where a clip ended up in the composition.
struct PlacedClip {
    let id: UUID
    let trackID: CMPersistentTrackID
    let start: Double
    let length: Double
    let overlapIn: Double
    let overlapOut: Double
}

/// The built timeline: clips alternate between two video tracks (A/B roll) so transitions can overlap them,
/// a custom compositor draws each frame, and an audio mix handles volumes, crossfades and music fades.
struct Composed {
    let composition: AVMutableComposition
    let videoComposition: AVMutableVideoComposition
    let audioMix: AVMutableAudioMix?
    let placed: [PlacedClip]
    let placedOverlays: [PlacedClip]
    var duration: CMTime { composition.duration }

    func playerItem() -> AVPlayerItem {
        let item = AVPlayerItem(asset: composition)
        item.videoComposition = videoComposition
        item.audioMix = audioMix
        // Keep voices at their normal pitch when a clip is sped up or slowed down.
        item.audioTimePitchAlgorithm = .spectral
        return item
    }

    /// A new video composition with only the look changed (framing, filters, text, bars), for instant preview
    /// while editing. Nil when the clips themselves changed and a full rebuild is needed.
    func relayout(_ edit: EditSettings, canvas: Size2) -> AVVideoComposition? {
        guard edit.clips.map(\.id) == placed.map(\.id),
              Set(edit.overlays.map(\.id)) == Set(placedOverlays.map(\.id)),
              let vc = videoComposition.mutableCopy() as? AVMutableVideoComposition else { return nil }
        vc.instructions = Composer.instructions(edit, canvas: canvas, placed: placed, overlays: placedOverlays, duration: duration)
        return vc
    }
}

enum Composer {
    static let timescale: CMTimeScale = 600
    static func cm(_ s: Double) -> CMTime { CMTime(seconds: max(s, 0), preferredTimescale: timescale) }

    static func build(_ edit: EditSettings, canvas: Size2, frameRate: Int32) async throws -> Composed {
        let clips = edit.clips
        guard !clips.isEmpty else { throw ClipError.noClips }
        let placements = edit.placements

        let comp = AVMutableComposition()
        var videoTracks: [AVMutableCompositionTrack] = []
        for _ in 0..<min(2, clips.count) {
            guard let t = comp.addMutableTrack(withMediaType: .video, preferredTrackID: kCMPersistentTrackID_Invalid) else {
                throw ClipError.exportFailed("couldn't make a video track")
            }
            videoTracks.append(t)
        }
        var clipAudio: [AVMutableCompositionTrack?] = [nil, nil]
        var mixParams: [AVMutableAudioMixInputParameters] = []
        var clipParams: [AVMutableAudioMixInputParameters?] = [nil, nil]
        var voiceSegments: [[(start: Double, end: Double, fx: VoiceFX)]] = [[], []]
        var placed: [PlacedClip] = []

        for (i, clip) in clips.enumerated() {
            let pl = placements[i]
            let at = cm(pl.start)
            let asset = AVURLAsset(url: clip.url, options: [AVURLAssetPreferPreciseDurationAndTimingKey: true])
            guard let srcVideo = try await asset.loadTracks(withMediaType: .video).first else {
                throw ClipError.noVideo(clip.name)
            }
            let trackRange = try await srcVideo.load(.timeRange)
            let wanted = CMTimeRange(start: trackRange.start + cm(clip.start), end: trackRange.start + cm(clip.end))
            let range = wanted.intersection(trackRange)
            guard range.duration > .zero else { throw ClipError.noVideo(clip.name) }
            let speed = min(max(clip.speed, 0.1), 10)
            let length = abs(speed - 1) > 0.001 ? CMTimeMultiplyByFloat64(range.duration, multiplier: 1 / speed) : range.duration

            let video = videoTracks[i % 2]
            pad(video, to: at)
            try video.insertTimeRange(range, of: srcVideo, at: at)
            if length != range.duration {
                video.scaleTimeRange(CMTimeRange(start: at, duration: range.duration), toDuration: length)
            }

            if !edit.removeAudio, !clip.muted, clip.volume > 0,
               let srcAudio = try await asset.loadTracks(withMediaType: .audio).first {
                let slot = i % 2
                if clipAudio[slot] == nil {
                    clipAudio[slot] = comp.addMutableTrack(withMediaType: .audio, preferredTrackID: kCMPersistentTrackID_Invalid)
                    if let t = clipAudio[slot] {
                        let p = AVMutableAudioMixInputParameters(track: t)
                        clipParams[slot] = p
                        mixParams.append(p)
                    }
                }
                if let audio = clipAudio[slot], let params = clipParams[slot] {
                    let audioRange = try await srcAudio.load(.timeRange)
                    let overlap = range.intersection(audioRange)
                    if overlap.duration > .zero {
                        pad(audio, to: at)
                        try audio.insertTimeRange(overlap, of: srcAudio, at: at + (overlap.start - range.start))
                        pad(audio, to: at + range.duration)
                        if length != range.duration {
                            audio.scaleTimeRange(CMTimeRange(start: at, duration: range.duration), toDuration: length)
                        }
                        voiceSegments[slot].append((at.seconds, (at + length).seconds, clip.voiceFX))
                        // Crossfade with neighbours during transitions.
                        let v = min(max(clip.volume, 0), 1)
                        if pl.overlapIn > 0 {
                            params.setVolumeRamp(fromStartVolume: 0, toEndVolume: v, timeRange: CMTimeRange(start: at, duration: cm(pl.overlapIn)))
                        } else {
                            params.setVolume(v, at: at)
                        }
                        if pl.overlapOut > 0 {
                            let end = at + length
                            params.setVolumeRamp(fromStartVolume: v, toEndVolume: 0,
                                                 timeRange: CMTimeRange(start: end - cm(pl.overlapOut), end: end))
                        }
                    }
                }
            }
            placed.append(PlacedClip(id: clip.id, trackID: video.trackID, start: pl.start, length: length.seconds,
                                     overlapIn: pl.overlapIn, overlapOut: pl.overlapOut))
        }

        for slot in 0..<2 { clipParams[slot]?.audioTapProcessor = MixTap.voice(voiceSegments[slot]) }

        let videoEnd = comp.duration
        let total = videoEnd.seconds

        // Layer clips: each on its own track, cut off at the end of the main video.
        var placedOverlays: [PlacedClip] = []
        for ov in edit.overlays where ov.at < total - 0.05 {
            let asset = AVURLAsset(url: ov.url, options: [AVURLAssetPreferPreciseDurationAndTimingKey: true])
            guard let srcVideo = try await asset.loadTracks(withMediaType: .video).first,
                  let track = comp.addMutableTrack(withMediaType: .video, preferredTrackID: kCMPersistentTrackID_Invalid)
            else { continue }
            let trackRange = try await srcVideo.load(.timeRange)
            let speed = min(max(ov.speed, 0.1), 10)
            let room = (total - ov.at) * speed // source seconds that fit before the end
            let wanted = CMTimeRange(start: trackRange.start + cm(ov.start),
                                     end: trackRange.start + cm(min(ov.end, ov.start + room)))
            let range = wanted.intersection(trackRange)
            guard range.duration > .zero else { continue }
            let at = cm(ov.at)
            let length = abs(speed - 1) > 0.001 ? CMTimeMultiplyByFloat64(range.duration, multiplier: 1 / speed) : range.duration
            pad(track, to: at)
            try track.insertTimeRange(range, of: srcVideo, at: at)
            if length != range.duration {
                track.scaleTimeRange(CMTimeRange(start: at, duration: range.duration), toDuration: length)
            }
            if !edit.removeAudio, !ov.muted, ov.volume > 0, let srcAudio = try await asset.loadTracks(withMediaType: .audio).first,
               let audio = comp.addMutableTrack(withMediaType: .audio, preferredTrackID: kCMPersistentTrackID_Invalid) {
                let overlap = range.intersection(try await srcAudio.load(.timeRange))
                if overlap.duration > .zero {
                    pad(audio, to: at)
                    try audio.insertTimeRange(overlap, of: srcAudio, at: at + (overlap.start - range.start))
                    pad(audio, to: at + range.duration)
                    if length != range.duration {
                        audio.scaleTimeRange(CMTimeRange(start: at, duration: range.duration), toDuration: length)
                    }
                    let p = AVMutableAudioMixInputParameters(track: audio)
                    p.setVolume(min(max(ov.volume, 0), 1), at: .zero)
                    p.audioTapProcessor = MixTap.voice([(0, .infinity, ov.voiceFX)])
                    mixParams.append(p)
                }
            }
            placedOverlays.append(PlacedClip(id: ov.id, trackID: track.trackID, start: ov.at, length: length.seconds,
                                             overlapIn: 0, overlapOut: 0))
        }

        // Music and voiceovers, each on its own track, cut off at the end of the video.
        for item in edit.audio where item.start < total {
            let asset = AVURLAsset(url: item.url)
            guard let src = try await asset.loadTracks(withMediaType: .audio).first,
                  let track = comp.addMutableTrack(withMediaType: .audio, preferredTrackID: kCMPersistentTrackID_Invalid)
            else { continue }
            let srcRange = try await src.load(.timeRange)
            let srcLen = srcRange.duration.seconds
            let L = min(item.length, total - item.start)
            guard L > 0.05, srcLen > item.sourceStart + 0.05 else { continue }
            pad(track, to: cm(item.start))
            var t = 0.0
            var pos = item.sourceStart
            while t < L - 0.01 {
                let chunk = min(srcLen - pos, L - t)
                try track.insertTimeRange(CMTimeRange(start: srcRange.start + cm(pos), duration: cm(chunk)),
                                          of: src, at: cm(item.start + t))
                t += chunk
                guard item.loop else { break }
                pos = 0
            }
            let p = AVMutableAudioMixInputParameters(track: track)
            p.audioTapProcessor = item.kind == .voice ? MixTap.voice([(0, .infinity, item.voiceFX)]) : MixTap.song(item.songFX)
            let v = min(max(item.volume, 0), 1)
            let fi = min(item.fadeIn, L / 2), fo = min(item.fadeOut, L / 2)
            if fi > 0 {
                p.setVolumeRamp(fromStartVolume: 0, toEndVolume: v, timeRange: CMTimeRange(start: cm(item.start), duration: cm(fi)))
            } else {
                p.setVolume(v, at: cm(item.start))
            }
            if fo > 0 {
                p.setVolumeRamp(fromStartVolume: v, toEndVolume: 0,
                                timeRange: CMTimeRange(start: cm(item.start + L - fo), duration: cm(fo)))
            }
            mixParams.append(p)
        }

        // App Store Connect rejects previews without an audio track, so add silence when there's none.
        if edit.silentAudio, comp.tracks(withMediaType: .audio).allSatisfy({ $0.segments.isEmpty }),
           let silent = comp.addMutableTrack(withMediaType: .audio, preferredTrackID: kCMPersistentTrackID_Invalid) {
            try await fillWithSilence(silent, duration: videoEnd)
        }
        // Remove empty audio tracks (they can upset some players).
        for t in comp.tracks(withMediaType: .audio) where t.segments.isEmpty { comp.removeTrack(t) }
        mixParams.removeAll { p in !comp.tracks(withMediaType: .audio).contains { $0.trackID == p.trackID } }

        let vc = AVMutableVideoComposition()
        vc.customVideoCompositorClass = VVCompositor.self
        vc.renderSize = canvas.cg
        vc.frameDuration = CMTime(value: 1, timescale: frameRate)
        vc.instructions = instructions(edit, canvas: canvas, placed: placed, overlays: placedOverlays, duration: comp.duration)
        vc.colorPrimaries = AVVideoColorPrimaries_ITU_R_709_2
        vc.colorTransferFunction = AVVideoTransferFunction_ITU_R_709_2
        vc.colorYCbCrMatrix = AVVideoYCbCrMatrix_ITU_R_709_2

        var mix: AVMutableAudioMix?
        if !mixParams.isEmpty {
            mix = AVMutableAudioMix()
            mix?.inputParameters = mixParams
        }
        return Composed(composition: comp, videoComposition: vc, audioMix: mix, placed: placed, placedOverlays: placedOverlays)
    }

    /// Instructions covering the whole duration with no gaps: each clip on its own, then both clips during
    /// a transition.
    static func instructions(_ edit: EditSettings, canvas: Size2, placed: [PlacedClip], overlays: [PlacedClip],
                             duration: CMTime) -> [VVInstruction] {
        let texts: [TextRender] = edit.texts.sorted { $0.lane < $1.lane }.compactMap { item in
            TextRenderer.image(item, canvas: canvas).map { TextRender(item: item, image: CIImage(cgImage: $0)) }
        }
        let scene = RenderScene(canvas: canvas, background: edit.background, texts: texts)
        let byID = Dictionary((edit.clips + edit.overlays).map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })

        func render(_ p: PlacedClip) -> ClipRender? {
            guard let c = byID[p.id] else { return nil }
            return ClipRender(trackID: p.trackID, natural: c.natural2, preferred: c.preferred2,
                              layout: c.effectiveLayout(canvas), kenBurns: c.kenBurns, start: p.start, length: p.length,
                              filter: c.filter, filterAmount: c.filterAmount, adjust: c.adjust, opacity: c.opacity, box: c.box)
        }

        // Layer clips, bottom layer first, with their time ranges.
        let layered: [(range: CMTimeRange, render: ClipRender)] = overlays.compactMap { p in
            guard let r = render(p) else { return nil }
            return (CMTimeRange(start: cm(p.start), end: cm(p.start + p.length)), r)
        }
        let laneOf = Dictionary(overlays.map { ($0.trackID, byID[$0.id]?.lane ?? 0) }, uniquingKeysWith: { a, _ in a })
        let stacked = layered.sorted { (laneOf[$0.render.trackID] ?? 0) < (laneOf[$1.render.trackID] ?? 0) }
        // Every point where a layer clip starts or stops splits an instruction.
        let cuts = Set(layered.flatMap { [$0.range.start, $0.range.end] }).filter { $0 > .zero && $0 < duration }.sorted()

        var out: [VVInstruction] = []
        var cursor = CMTime.zero
        func add(until wanted: CMTime, layers: [ClipRender], transition: (TransitionKind, Double, Double)?) {
            let end = min(wanted, duration)
            guard end > cursor else { return }
            var points = cuts.filter { $0 > cursor && $0 < end }
            points.append(end)
            for p in points {
                let range = CMTimeRange(start: cursor, end: p)
                let mid = range.start + CMTimeMultiplyByFloat64(range.duration, multiplier: 0.5)
                let active = stacked.filter { $0.range.containsTime(mid) }.map(\.render)
                out.append(VVInstruction(timeRange: range, layers: layers, overlays: active,
                                         transition: transition.map { (kind: $0.0, start: $0.1, duration: $0.2) }, scene: scene))
                cursor = p
            }
        }
        for (i, p) in placed.enumerated() {
            guard let me = render(p) else { continue }
            let soloEnd = p.start + p.length - p.overlapOut
            add(until: cm(soloEnd), layers: [me], transition: nil)
            if p.overlapOut > 0, i + 1 < placed.count, let next = render(placed[i + 1]) {
                let kind = byID[p.id]?.transition.kind ?? .dissolve
                add(until: cm(p.start + p.length), layers: [me, next], transition: (kind == .none ? .dissolve : kind, soloEnd, p.overlapOut))
            }
        }
        // Stretch to the real end (rounding), or cover it with the last clip.
        if let last = out.last, duration > last.timeRange.end {
            out[out.count - 1] = VVInstruction(timeRange: CMTimeRange(start: last.timeRange.start, end: duration),
                                               layers: last.layers, overlays: last.overlays, transition: last.transition, scene: scene)
        }
        return out
    }

    /// Fills a track with empty time up to `time`, so later inserts land in the right place.
    static func pad(_ track: AVMutableCompositionTrack, to time: CMTime) {
        let end = track.timeRange.end
        if time > end { track.insertEmptyTimeRange(CMTimeRange(start: end, end: time)) }
    }

    /// Ten seconds of silent stereo audio, written once.
    private static let silenceURL: URL? = {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("silence.caf")
        if FileManager.default.fileExists(atPath: url.path) { return url }
        let settings: [String: Any] = [AVFormatIDKey: kAudioFormatLinearPCM, AVSampleRateKey: 44_100,
                                       AVNumberOfChannelsKey: 2, AVLinearPCMBitDepthKey: 16,
                                       AVLinearPCMIsFloatKey: false, AVLinearPCMIsBigEndianKey: false]
        guard let file = try? AVAudioFile(forWriting: url, settings: settings),
              let buffer = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: 441_000) else { return nil }
        buffer.frameLength = 441_000
        if let data = buffer.floatChannelData {
            for ch in 0..<Int(buffer.format.channelCount) { data[ch].update(repeating: 0, count: 441_000) }
        }
        do { try file.write(from: buffer) } catch { return nil }
        return url
    }()

    private static func fillWithSilence(_ track: AVMutableCompositionTrack, duration: CMTime) async throws {
        guard let url = silenceURL,
              let src = try await AVURLAsset(url: url).loadTracks(withMediaType: .audio).first else { return }
        let chunk = try await src.load(.timeRange).duration
        var t = CMTime.zero
        while t < duration {
            let len = min(chunk, duration - t)
            try track.insertTimeRange(CMTimeRange(start: .zero, duration: len), of: src, at: t)
            t = t + len
        }
    }
}

/// Renders the edit to a movie file.
final class Exporter {
    private var session: AVAssetExportSession?

    func cancel() { session?.cancelExport() }

    func export(_ composed: Composed, codec: Codec, progress: @escaping @MainActor (Double) -> Void) async throws -> URL {
        let preset = codec == .hevc ? AVAssetExportPresetHEVCHighestQuality : AVAssetExportPresetHighestQuality
        guard let session = AVAssetExportSession(asset: composed.composition, presetName: preset) else {
            throw ClipError.exportFailed("this device can't export with \(codec.label)")
        }
        self.session = session
        let stamp = ISO8601DateFormatter().string(from: Date()).replacingOccurrences(of: ":", with: "-")
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("Exports", isDirectory: true)
        try? FileManager.default.removeItem(at: dir) // keep only the newest export around
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let url = dir.appendingPathComponent("Vertical Video \(stamp).mp4")

        session.outputURL = url
        session.outputFileType = .mp4
        session.videoComposition = composed.videoComposition
        session.audioMix = composed.audioMix
        session.audioTimePitchAlgorithm = .spectral
        session.shouldOptimizeForNetworkUse = true

        let poll = Task { @MainActor in
            while !Task.isCancelled {
                progress(Double(session.progress))
                try? await Task.sleep(nanoseconds: 150_000_000)
            }
        }
        defer { poll.cancel() }

        await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in
            session.exportAsynchronously { done.resume() }
        }
        switch session.status {
        case .completed:
            await progress(1)
            return url
        case .cancelled:
            throw CancellationError()
        default:
            throw ClipError.exportFailed(session.error?.localizedDescription ?? "unknown error")
        }
    }
}
