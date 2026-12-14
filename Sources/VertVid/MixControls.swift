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

// MARK: - Mix sheet (editor)

/// The take review's mix, for the whole project, any time later: levels, voice polish, room in the song, timing.
struct MixSheet: View {
    @ObservedObject var project: Project
    @ObservedObject var preview: PreviewModel
    @Environment(\.dismiss) private var dismiss
    @State private var balancing = false
    @State private var shifted = 0.0

    private var voiceClips: [Int] { project.edit.clips.indices.filter { project.edit.clips[$0].hasAudio } }
    private var songs: [Int] { project.edit.audio.indices.filter { project.edit.audio[$0].kind != .voice } }

    var body: some View {
        NavigationStack {
            Form {
                levels
                if let first = voiceClips.first {
                    Section {
                        VoiceFXControls(fx: Binding(get: { project.edit.clips[first].voiceFX }, set: { fx in
                            for i in voiceClips { project.edit.clips[i].voiceFX = fx.withGain(of: project.edit.clips[i].voiceFX, changed: project.edit.clips[first].voiceFX) }
                        }))
                    } header: { Text("Voice") } footer: {
                        Text(voiceClips.count > 1 ? "Applies to every clip with sound. To set one clip on its own, select it and tap Adjust." : "")
                    }
                }
                if let first = songs.first {
                    Section {
                        SongFXControls(fx: Binding(get: { project.edit.audio[first].songFX }, set: { fx in
                            for i in songs { project.edit.audio[i].songFX = fx }
                        }))
                    } header: { Text("Song") } footer: { Text(SongFXControls.vocalCutNote) }
                }
            }
            .navigationTitle("Mix")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button { preview.togglePlay() } label: { Image(systemName: preview.isPlaying ? "pause.fill" : "play.fill") }
                        .accessibilityLabel(preview.isPlaying ? "Pause" : "Play")
                }
                ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } }
            }
        }
    }

    @ViewBuilder private var levels: some View {
        Section {
            if let first = voiceClips.first {
                level("Voice", Binding(get: { Double(project.edit.clips[first].volume) }, set: { v in
                    for i in voiceClips { project.edit.clips[i].volume = Float(v) }
                }))
            }
            ForEach(songs, id: \.self) { i in
                level(songs.count > 1 ? project.edit.audio[i].name : "Song", Binding(get: { Double(project.edit.audio[i].volume) },
                                                                                       set: { project.edit.audio[i].volume = Float($0) }))
            }
            if !songs.isEmpty {
                HStack {
                    Text("Song timing")
                    Spacer()
                    Button { shift(-0.01) } label: { Image(systemName: "minus") }.buttonStyle(.bordered)
                        .accessibilityLabel("Song 10 milliseconds earlier")
                    Text(shifted == 0 ? "0 ms" : String(format: "%+d ms", Int((shifted * 1000).rounded())))
                        .font(.footnote.monospacedDigit()).frame(width: 64)
                    Button { shift(0.01) } label: { Image(systemName: "plus") }.buttonStyle(.bordered)
                        .accessibilityLabel("Song 10 milliseconds later")
                }
            }
            HStack {
                Button { Task { balancing = true; await project.balanceMix(); balancing = false } } label: {
                    Label("Balance", systemImage: "dial.medium")
                }
                .disabled(balancing || voiceClips.isEmpty)
                if balancing { Spacer(); ProgressView() }
            }
        } header: { Text("Levels") } footer: {
            Text(songs.isEmpty ? "Balance sets each clip's voice to a steady level."
                 : "Balance sets your voice to a steady level and the song a little under it. If the song sounds late, tap minus. If it's early, tap plus.")
        }
    }

    /// Moves every song later (positive) or earlier against the video.
    private func shift(_ d: Double) {
        for i in songs {
            var s = project.edit.audio[i]
            if d > 0 { // later: start from an earlier point in the song, or later on the timeline
                if s.sourceStart >= d { s.sourceStart -= d } else { s.start += d }
            } else {    // earlier
                if s.start >= -d { s.start += d } else { s.sourceStart -= d }
            }
            s.length = min(s.length, s.maxLength)
            project.edit.audio[i] = s
        }
        shifted += d
    }

    private func level(_ title: String, _ value: Binding<Double>) -> some View {
        HStack {
            Text(title).lineLimit(1).frame(width: 92, alignment: .leading)
            Slider(value: value, in: 0...1)
            Text("\(Int((value.wrappedValue * 100).rounded()))%").font(.footnote.monospacedDigit()).foregroundStyle(.secondary)
                .frame(width: 44, alignment: .trailing)
        }
    }
}

private extension VoiceFX {
    /// Shared settings across clips, but each clip keeps its own measured level unless the level itself was changed.
    func withGain(of own: VoiceFX, changed shown: VoiceFX) -> VoiceFX {
        var f = self
        if gain == shown.gain { f.gain = own.gain }
        return f
    }
}

extension Project {
    /// Every clip's voice to a steady level, every song a little under it.
    func balanceMix() async {
        var voice: Double?
        for i in edit.clips.indices where edit.clips[i].hasAudio {
            let c = edit.clips[i]
            guard let l = await MixLevels.measure(c.url, from: c.start, length: c.end - c.start),
                  i < edit.clips.count, edit.clips[i].id == c.id else { continue }
            if c.voiceFX.on { edit.clips[i].voiceFX.gain = Loudness.voiceGain(level: l) }
            let out = c.voiceFX.on ? Loudness.voiceTarget : l
            let v = out + 20 * log10(Double(max(c.volume, 0.01)))
            if !c.muted { voice = max(voice ?? -100, v) }
        }
        guard let voice else { return }
        for i in edit.audio.indices where edit.audio[i].kind != .voice {
            let s = edit.audio[i]
            guard let l = await MixLevels.measure(s.url, from: s.sourceStart, length: s.length),
                  i < edit.audio.count, edit.audio[i].id == s.id else { continue }
            edit.audio[i].volume = Float(Loudness.songVolume(level: l, voice: voice))
        }
    }
}
