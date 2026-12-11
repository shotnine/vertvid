import AVFoundation
import VertVidCore
import UIKit

/// Builds the joined timeline: one video track (each clip placed on the canvas by its own transform)
/// and one audio track holding only the clips that keep their sound.
struct Composed {
    let composition: AVMutableComposition
    let videoComposition: AVMutableVideoComposition
    let audioMix: AVMutableAudioMix?
    let videoTrack: AVMutableCompositionTrack
    /// Where each clip sits in the composition, in order.
    let placed: [(id: UUID, range: CMTimeRange)]
    var duration: CMTime { composition.duration }

    /// A new video composition with only the framing (and bar colour) changed, for instant preview while
    /// dragging. Nil when the clips themselves changed and a full rebuild is needed.
    func relayout(_ edit: EditSettings, canvas: Size2) -> AVVideoComposition? {
        let clips = edit.clips.filter { $0.trimmedDuration > 0.05 }
        guard clips.map(\.id) == placed.map(\.id),
              let vc = videoComposition.mutableCopy() as? AVMutableVideoComposition else { return nil }
        vc.instructions = zip(clips, placed).map { clip, p in
            Composer.instruction(for: clip, range: p.range, track: videoTrack, edit: edit, canvas: canvas)
        }
        if let last = vc.instructions.last as? AVMutableVideoCompositionInstruction, duration > last.timeRange.end {
            last.timeRange = CMTimeRange(start: last.timeRange.start, end: duration)
        }
        return vc
    }

    func playerItem() -> AVPlayerItem {
        let item = AVPlayerItem(asset: composition)
        item.videoComposition = videoComposition
        item.audioMix = audioMix
        // Keep voices at their normal pitch when a clip is sped up or slowed down.
        item.audioTimePitchAlgorithm = .spectral
        return item
    }
}

enum Composer {
    static let timescale: CMTimeScale = 600

    static func build(_ edit: EditSettings, canvas: Size2, frameRate: Int32) async throws -> Composed {
        let clips = edit.clips.filter { $0.trimmedDuration > 0.05 }
        guard !clips.isEmpty else { throw ClipError.noClips }

        let comp = AVMutableComposition()
        guard let video = comp.addMutableTrack(withMediaType: .video, preferredTrackID: kCMPersistentTrackID_Invalid) else {
            throw ClipError.exportFailed("couldn't make a video track")
        }
        let wantsAudio = !edit.removeAudio && clips.contains { !$0.muted && $0.hasAudio }
        let audio = wantsAudio ? comp.addMutableTrack(withMediaType: .audio, preferredTrackID: kCMPersistentTrackID_Invalid) : nil

        var instructions: [AVMutableVideoCompositionInstruction] = []
        var placed: [(id: UUID, range: CMTimeRange)] = []
        var cursor = CMTime.zero
        let audioParams = audio.map { AVMutableAudioMixInputParameters(track: $0) }

        for clip in clips {
            let asset = AVURLAsset(url: clip.url, options: [AVURLAssetPreferPreciseDurationAndTimingKey: true])
            guard let srcVideo = try await asset.loadTracks(withMediaType: .video).first else {
                throw ClipError.noVideo(clip.name)
            }
            let trackRange = try await srcVideo.load(.timeRange)
            let wanted = CMTimeRange(start: trackRange.start + CMTime(seconds: clip.start, preferredTimescale: timescale),
                                     end: trackRange.start + CMTime(seconds: clip.end, preferredTimescale: timescale))
            let range = wanted.intersection(trackRange)
            guard range.duration > .zero else { continue }

            try video.insertTimeRange(range, of: srcVideo, at: cursor)

            let speed = min(max(clip.speed, 0.1), 10)
            var length = range.duration
            if abs(speed - 1) > 0.001 {
                // Scaling the composition's range changes the speed of every track inside it.
                length = CMTimeMultiplyByFloat64(range.duration, multiplier: 1 / speed)
            }
            audioParams?.setVolume(clip.muted ? 0 : min(max(clip.volume, 0), 1), at: cursor)

            if let audio, !clip.muted, let srcAudio = try await asset.loadTracks(withMediaType: .audio).first {
                // The audio can start later or end sooner than the video: only take the overlap.
                let audioRange = try await srcAudio.load(.timeRange)
                let overlap = range.intersection(audioRange)
                if overlap.duration > .zero {
                    try audio.insertTimeRange(overlap, of: srcAudio, at: cursor + (overlap.start - range.start))
                }
            }
            if length != range.duration {
                comp.scaleTimeRange(CMTimeRange(start: cursor, duration: range.duration), toDuration: length)
            }

            let slot = CMTimeRange(start: cursor, duration: length)
            instructions.append(instruction(for: clip, range: slot, track: video, edit: edit, canvas: canvas))
            placed.append((clip.id, slot))

            cursor = cursor + length
        }
        guard !instructions.isEmpty else { throw ClipError.noClips }

        // App Store Connect rejects previews without an audio track, so add silence when there's none.
        if edit.silentAudio, audio == nil,
           let silent = comp.addMutableTrack(withMediaType: .audio, preferredTrackID: kCMPersistentTrackID_Invalid) {
            try await fillWithSilence(silent, duration: comp.duration)
        }

        // Instructions must cover the whole composition with no gaps; stretch the last one to the real end.
        if let last = instructions.last, comp.duration > last.timeRange.end {
            last.timeRange = CMTimeRange(start: last.timeRange.start, end: comp.duration)
        }

        let vc = AVMutableVideoComposition()
        vc.renderSize = canvas.cg
        vc.frameDuration = CMTime(value: 1, timescale: frameRate)
        vc.instructions = instructions
        // Render in SDR Rec. 709 so HDR (HLG / Dolby Vision) clips and SDR screen recordings match when mixed.
        vc.colorPrimaries = AVVideoColorPrimaries_ITU_R_709_2
        vc.colorTransferFunction = AVVideoTransferFunction_ITU_R_709_2
        vc.colorYCbCrMatrix = AVVideoYCbCrMatrix_ITU_R_709_2
        var mix: AVMutableAudioMix?
        if let audioParams {
            mix = AVMutableAudioMix()
            mix?.inputParameters = [audioParams]
        }
        return Composed(composition: comp, videoComposition: vc, audioMix: mix, videoTrack: video, placed: placed)
    }

    static func instruction(for clip: Clip, range: CMTimeRange, track: AVCompositionTrack, edit: EditSettings,
                            canvas: Size2) -> AVMutableVideoCompositionInstruction {
        let instruction = AVMutableVideoCompositionInstruction()
        instruction.timeRange = range
        instruction.backgroundColor = edit.background
        let layer = AVMutableVideoCompositionLayerInstruction(assetTrack: track)
        let t = Layout.transform(natural: clip.natural2, preferred: clip.preferred2, layout: clip.layout, canvas: canvas)
        layer.setTransform(t.cg, at: range.start)
        instruction.layerInstructions = [layer]
        return instruction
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
