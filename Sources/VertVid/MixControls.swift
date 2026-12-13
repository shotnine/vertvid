import SwiftUI
import VertVidCore

/// Vocal polish settings, for Form sections or a plain stack.
struct VoiceFXControls: View {
    @Binding var fx: VoiceFX
    /// Measures the voice and sets the level for you; nil hides the button.
    var autoLevel: (() async -> Void)?
    @State private var measuring = false

    var body: some View {
        Toggle(isOn: $fx.on) { Label("Polish voice", systemImage: "wand.and.stars") }
        if fx.on {
            slider("Even out", $fx.smooth, low: "Natural", high: "Steady")
            slider("Clarity", $fx.bright, low: "Warm", high: "Bright")
            slider("Reverb", $fx.reverb, low: "Dry", high: "Wet")
            slider("Space", $fx.space, low: "Room", high: "Hall")
            HStack {
                Text("Level")
                Slider(value: $fx.gain, in: -12...24, step: 0.5)
                Text(String(format: "%+.1f dB", fx.gain)).font(.footnote.monospacedDigit()).foregroundStyle(.secondary)
                    .frame(width: 64, alignment: .trailing)
            }
            if let autoLevel {
                Button {
                    measuring = true
                    Task { await autoLevel(); measuring = false }
                } label: {
                    HStack {
                        Label("Set Level Automatically", systemImage: "dial.medium")
                        if measuring { Spacer(); ProgressView() }
                    }
                }
                .disabled(measuring)
            }
        }
    }

    private func slider(_ title: String, _ value: Binding<Double>, low: String, high: String) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack {
                Text(title)
                Spacer()
                Text(value.wrappedValue < 0.34 ? low : value.wrappedValue > 0.66 ? high : "Medium")
                    .font(.footnote).foregroundStyle(.secondary)
            }
            Slider(value: value, in: 0...1)
        }
    }
}

/// Settings that make room for a voice in a backing song.
struct SongFXControls: View {
    @Binding var fx: SongFX

    var body: some View {
        percent("Lower original vocals", $fx.vocalCut)
        percent("Make room for your voice", $fx.makeRoom)
    }

    private func percent(_ title: String, _ value: Binding<Double>) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack {
                Text(title)
                Spacer()
                Text(value.wrappedValue < 0.005 ? "Off" : "\(Int((value.wrappedValue * 100).rounded()))%")
                    .font(.footnote.monospacedDigit()).foregroundStyle(.secondary)
            }
            Slider(value: value, in: 0...1)
        }
    }

    static let vocalCutNote = "Lowering the original vocals works on stereo songs: it takes out what sits in the middle of the mix between 180 Hz and 6.5 kHz, where the lead singer usually is. Backing vocals, reverb and anything panned stay. For a clean result, use an instrumental version of the song."
}

extension SongFX {
    /// For a cover: a dip where the voice sits; the original vocal stays until you lower it.
    static var cover: SongFX { var f = SongFX(); f.makeRoom = 0.5; return f }
}
