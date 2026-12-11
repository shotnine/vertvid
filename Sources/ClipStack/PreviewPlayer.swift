import AVFoundation
import AVKit
import ClipStackCore
import SwiftUI

enum PreviewSeek: Equatable {
    case keep, start, end
}

@MainActor
final class PreviewModel: ObservableObject {
    let player = AVPlayer()
    @Published var failed: String?
    private var generation = 0

    func rebuild(_ edit: EditSettings, canvas: Size2, seek: PreviewSeek) async {
        generation += 1
        let mine = generation
        let wasPlaying = player.rate != 0
        let oldTime = player.currentTime()
        do {
            let composed = try await Composer.build(edit, canvas: canvas, frameRate: 30)
            guard mine == generation else { return } // a newer edit already started
            failed = nil
            player.replaceCurrentItem(with: composed.playerItem())
            let target: CMTime
            switch seek {
            case .keep: target = min(oldTime, composed.duration)
            case .start: target = .zero
            case .end: target = max(.zero, composed.duration - CMTime(value: 1, timescale: 10))
            }
            await player.seek(to: target, toleranceBefore: .zero, toleranceAfter: .zero)
            if wasPlaying && seek == .keep { player.play() }
        } catch {
            guard mine == generation else { return }
            player.replaceCurrentItem(with: nil)
            failed = error.localizedDescription
        }
    }
}

/// Plays the edit exactly as it will be exported (canvas, bars, framing, muted clips), at preview resolution.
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
        .task(id: Key(edit: edit, canvas: canvas, seek: seek)) {
            // Wait for slider drags to settle before rebuilding.
            try? await Task.sleep(nanoseconds: 250_000_000)
            guard !Task.isCancelled else { return }
            await model.rebuild(edit, canvas: small, seek: seek)
        }
        .onDisappear { model.player.pause() }
    }

    private struct Key: Equatable {
        let edit: EditSettings
        let canvas: Size2
        let seek: PreviewSeek
    }
}
