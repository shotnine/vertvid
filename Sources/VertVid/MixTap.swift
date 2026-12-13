import AVFoundation
import MediaToolbox
import VertVidCore

/// Runs VertVidCore's mix processing inside AVFoundation: an MTAudioProcessingTap on a track's mix input
/// parameters is used by both AVPlayer (preview) and AVAssetExportSession (export), so they sound the same.
enum MixTap {
    /// Voice polish. A track can hold several clips with their own settings: `segments` are their
    /// composition time ranges, in seconds.
    static func voice(_ segments: [(start: Double, end: Double, fx: VoiceFX)]) -> MTAudioProcessingTap? {
        guard segments.contains(where: { $0.fx.on }) else { return nil }
        return make(TapContext(.voice(segments)))
    }

    static func song(_ fx: SongFX) -> MTAudioProcessingTap? {
        guard fx.isActive else { return nil }
        return make(TapContext(.song(fx)))
    }

    private static func make(_ context: TapContext) -> MTAudioProcessingTap? {
        var callbacks = MTAudioProcessingTapCallbacks(
            version: kMTAudioProcessingTapCallbacksVersion_0,
            clientInfo: Unmanaged.passRetained(context).toOpaque(),
            init: { _, clientInfo, storage in storage.pointee = clientInfo },
            finalize: { tap in Unmanaged<TapContext>.fromOpaque(MTAudioProcessingTapGetStorage(tap)).release() },
            prepare: { tap, maxFrames, format in
                TapContext.from(tap).prepare(format.pointee, maxFrames: Int(maxFrames))
            },
            unprepare: { tap in TapContext.from(tap).unprepare() },
            process: { tap, frames, _, buffers, framesOut, flagsOut in
                var range = CMTimeRange.invalid
                guard MTAudioProcessingTapGetSourceAudio(tap, frames, buffers, flagsOut, &range, framesOut) == noErr else { return }
                TapContext.from(tap).process(buffers, frames: Int(framesOut.pointee), time: range.start)
            })
        var tap: MTAudioProcessingTap?
        let err = MTAudioProcessingTapCreate(kCFAllocatorDefault, &callbacks, kMTAudioProcessingTapCreationFlag_PreEffects, &tap)
        if err != noErr {
            Unmanaged<TapContext>.fromOpaque(callbacks.clientInfo!).release()
            return nil
        }
        return tap
    }
}

/// State behind one tap. The audio thread is the only one that touches it after it's made.
private final class TapContext {
    enum Kind {
        case voice([(start: Double, end: Double, fx: VoiceFX)])
        case song(SongFX)
    }

    let kind: Kind
    private var voice: VoiceChain?
    private var song: SongChain?
    private var current: VoiceFX?
    private var usable = false
    private var interleaved = false
    private var channels = 0
    private var scratch: [UnsafeMutablePointer<Float>] = []
    private var scratchFrames = 0
    private var pointers: [UnsafeMutablePointer<Float>] = []

    init(_ kind: Kind) { self.kind = kind }

    static func from(_ tap: MTAudioProcessingTap) -> TapContext {
        Unmanaged<TapContext>.fromOpaque(MTAudioProcessingTapGetStorage(tap)).takeUnretainedValue()
    }

    func prepare(_ f: AudioStreamBasicDescription, maxFrames: Int) {
        unprepare()
        // AVFoundation hands taps 32-bit float; anything else passes through untouched.
        usable = f.mFormatID == kAudioFormatLinearPCM && f.mFormatFlags & kAudioFormatFlagIsFloat != 0 && f.mBitsPerChannel == 32
        guard usable else { return }
        channels = Int(f.mChannelsPerFrame)
        interleaved = f.mFormatFlags & kAudioFormatFlagIsNonInterleaved == 0
        if interleaved, channels > 1 {
            scratchFrames = max(maxFrames, 1)
            scratch = (0..<channels).map { _ in
                let p = UnsafeMutablePointer<Float>.allocate(capacity: scratchFrames)
                p.initialize(repeating: 0, count: scratchFrames)
                return p
            }
        }
        pointers.reserveCapacity(channels)
        switch kind {
        case let .voice(segments):
            current = segments.first?.fx
            voice = VoiceChain(rate: f.mSampleRate, channels: channels, fx: current ?? VoiceFX())
        case let .song(fx):
            song = SongChain(rate: f.mSampleRate, channels: channels, fx: fx)
        }
    }

    func unprepare() {
        for p in scratch { p.deallocate() }
        scratch = []
        voice = nil
        song = nil
        usable = false
    }

    func process(_ list: UnsafeMutablePointer<AudioBufferList>, frames: Int, time: CMTime) {
        guard usable, frames > 0 else { return }
        let processor: MixProcessor
        if let voice {
            if case let .voice(segments) = kind, segments.count > 1, time.isNumeric {
                let t = time.seconds
                let fx = (segments.first { t >= $0.start - 0.01 && t < $0.end } ?? segments[0]).fx
                if fx != current { current = fx; voice.set(fx) }
            }
            processor = voice
        } else if let song {
            processor = song
        } else { return }

        let buffers = UnsafeMutableAudioBufferListPointer(list)
        if !interleaved || channels == 1 {
            pointers.removeAll(keepingCapacity: true)
            for b in buffers {
                guard let d = b.mData else { return }
                pointers.append(d.assumingMemoryBound(to: Float.self))
            }
            processor.process(pointers, frames: frames)
        } else {
            guard let d = buffers.first?.mData, frames <= scratchFrames else { return }
            let x = d.assumingMemoryBound(to: Float.self)
            for f in 0..<frames { for c in 0..<channels { scratch[c][f] = x[f * channels + c] } }
            processor.process(scratch, frames: frames)
            for f in 0..<frames { for c in 0..<channels { x[f * channels + c] = scratch[c][f] } }
        }
    }

    deinit { for p in scratch { p.deallocate() } }
}

/// Measures how loud a stretch of audio is, for Balance.
enum MixLevels {
    /// Loud-part level in dBFS (see Loudness.level), or nil if it's silent or unreadable.
    static func measure(_ url: URL, from start: Double, length: Double) async -> Double? {
        let asset = AVURLAsset(url: url)
        guard let track = try? await asset.loadTracks(withMediaType: .audio).first,
              let reader = try? AVAssetReader(asset: asset) else { return nil }
        let range = (try? await track.load(.timeRange)) ?? CMTimeRange(start: .zero, duration: .positiveInfinity)
        reader.timeRange = CMTimeRange(start: range.start + CMTime(seconds: max(start, 0), preferredTimescale: 600),
                                       duration: CMTime(seconds: max(length, 0.1), preferredTimescale: 600))
        // Mono 16 kHz is plenty for a level.
        let output = AVAssetReaderTrackOutput(track: track, outputSettings: [
            AVFormatIDKey: kAudioFormatLinearPCM, AVLinearPCMBitDepthKey: 32, AVLinearPCMIsFloatKey: true,
            AVLinearPCMIsNonInterleaved: false, AVLinearPCMIsBigEndianKey: false,
            AVSampleRateKey: 16000, AVNumberOfChannelsKey: 1,
        ])
        guard reader.canAdd(output) else { return nil }
        reader.add(output)
        guard reader.startReading() else { return nil }
        let window = 800 // 50 ms
        var windows: [Float] = []
        var sum: Float = 0, count = 0
        while let sample = output.copyNextSampleBuffer() {
            guard let block = CMSampleBufferGetDataBuffer(sample) else { continue }
            var data = [Float](repeating: 0, count: CMBlockBufferGetDataLength(block) / MemoryLayout<Float>.size)
            guard !data.isEmpty, data.withUnsafeMutableBytes({
                CMBlockBufferCopyDataBytes(block, atOffset: 0, dataLength: $0.count, destination: $0.baseAddress!)
            }) == noErr else { continue }
            for x in data {
                sum += x * x; count += 1
                if count == window { windows.append(sqrt(sum / Float(window))); sum = 0; count = 0 }
            }
        }
        return Loudness.level(windowRMS: windows)
    }
}
