import AVFoundation
import AVKit
import SwiftUI
import UIKit
import VertVidCore

enum PreviewSeek: Equatable {
    case keep, start, end
}

/// Plays the current edit and keeps track of the playhead.
@MainActor
final class PreviewModel: ObservableObject {
    let player = AVPlayer()
    @Published var failed: String?
    /// Playhead, in timeline seconds. Set it directly while scrubbing; call `seek` to show that frame.
    @Published var time: Double = 0
    @Published private(set) var isPlaying = false
    @Published private(set) var duration: Double = 0

    private var generation = 0
    private var current: Composed?
    private var observer: Any?
    private var rateObserver: NSKeyValueObservation?
    /// Ignore the player's time while we're swapping items or seeking.
    private var holdTime = false
    private var seekInFlight = false
    private var pendingSeek: Double?

    init() {
        player.actionAtItemEnd = .pause
        observer = player.addPeriodicTimeObserver(forInterval: CMTime(value: 1, timescale: 30), queue: .main) { [weak self] t in
            MainActor.assumeIsolated {
                guard let self, !self.holdTime, self.isPlaying else { return }
                self.time = t.seconds.isFinite ? t.seconds : 0
            }
        }
        rateObserver = player.observe(\.timeControlStatus, options: [.new]) { [weak self] p, _ in
            let playing = p.timeControlStatus != .paused
            DispatchQueue.main.async { self?.isPlaying = playing }
        }
    }

    func togglePlay() {
        if isPlaying {
            player.pause()
        } else {
            if time >= duration - 0.05 { time = 0; seek() }
            player.play()
        }
    }

    func pause() { player.pause() }

    /// Shows the frame at `time`. Fast scrubbing only ever has one seek in flight; the latest wins.
    func seek(to t: Double? = nil, exact: Bool = true) {
        if let t { time = min(max(t, 0), duration) }
        guard player.currentItem != nil else { return }
        if seekInFlight { pendingSeek = time; return }
        seekInFlight = true
        let target = CMTime(seconds: time, preferredTimescale: 600)
        let tol: CMTime = exact ? .zero : CMTime(value: 1, timescale: 10)
        player.seek(to: target, toleranceBefore: tol, toleranceAfter: tol) { [weak self] _ in
            DispatchQueue.main.async {
                guard let self else { return }
                self.seekInFlight = false
                if let next = self.pendingSeek {
                    self.pendingSeek = nil
                    self.seek(to: next, exact: exact)
                }
            }
        }
    }

    /// Re-frames the clips on the current item without rebuilding it, so dragging the picture feels live.
    /// Returns false if a full rebuild is needed.
    @discardableResult
    func applyLayout(_ edit: EditSettings, canvas: Size2) -> Bool {
        guard let current, let item = player.currentItem,
              let vc = current.relayout(edit, canvas: canvas) else { return false }
        item.videoComposition = vc
        if !isPlaying { seek() }
        return true
    }

    func rebuild(_ edit: EditSettings, canvas: Size2, seek where: PreviewSeek) async {
        generation += 1
        let mine = generation
        let wasPlaying = isPlaying && `where` == .keep
        do {
            let composed = try await Composer.build(edit, canvas: canvas, frameRate: 30)
            guard mine == generation else { return } // a newer edit already started
            failed = nil
            holdTime = true
            let target = time
            current = composed
            player.replaceCurrentItem(with: composed.playerItem())
            duration = composed.duration.seconds
            switch `where` {
            case .keep: time = min(target, duration)
            case .start: time = 0
            case .end: time = max(0, duration - 0.1)
            }
            await player.seek(to: CMTime(seconds: time, preferredTimescale: 600), toleranceBefore: .zero, toleranceAfter: .zero)
            holdTime = false
            if wasPlaying { player.play() }
        } catch {
            guard mine == generation else { return }
            player.replaceCurrentItem(with: nil)
            current = nil
            duration = 0
            time = 0
            failed = error.localizedDescription
        }
    }
}

/// A bare video surface (no system controls) for a player.
struct PlayerSurface: UIViewRepresentable {
    let player: AVPlayer

    func makeUIView(context: Context) -> PlayerUIView {
        let v = PlayerUIView()
        v.playerLayer.player = player
        v.playerLayer.videoGravity = .resizeAspect
        v.backgroundColor = .black
        return v
    }

    func updateUIView(_ v: PlayerUIView, context: Context) {
        if v.playerLayer.player !== player { v.playerLayer.player = player }
    }

    final class PlayerUIView: UIView {
        override class var layerClass: AnyClass { AVPlayerLayer.self }
        var playerLayer: AVPlayerLayer { layer as! AVPlayerLayer }
    }
}

/// Plays an edit exactly as it will be exported, with standard controls. Used for single-clip previews.
struct CompositionPreview: View {
    let edit: EditSettings
    /// Full-size canvas; the preview renders a smaller copy of the same shape.
    let canvas: Size2
    var seek: PreviewSeek = .keep
    @StateObject private var model = PreviewModel()

    var body: some View {
        let small = Canvas.preview(canvas, longSide: 1280)
        ZStack {
            Color(.secondarySystemBackground)
            VideoPlayer(player: model.player)
                .aspectRatio(small.w / small.h, contentMode: .fit)
            if let failed = model.failed {
                Text(failed).font(.footnote).foregroundStyle(.secondary).padding().multilineTextAlignment(.center)
            }
        }
        .task(id: PreviewKey(edit: edit, canvas: canvas, seek: seek)) {
            try? await Task.sleep(nanoseconds: 250_000_000)
            guard !Task.isCancelled else { return }
            model.time = model.player.currentTime().seconds.isFinite ? model.player.currentTime().seconds : 0
            await model.rebuild(edit, canvas: small, seek: seek)
        }
        .onDisappear { model.player.pause() }
    }
}

struct PreviewKey: Equatable {
    let edit: EditSettings
    let canvas: Size2
    let seek: PreviewSeek
}
