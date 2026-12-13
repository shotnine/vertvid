import AVFoundation
import CoreImage
import SwiftUI
import UIKit
import VertVidCore

// MARK: - Transitions

struct TransitionSheet: View {
    @ObservedObject var project: Project
    /// The clip the transition leaves from.
    let index: Int
    @Environment(\.dismiss) private var dismiss

    private var current: ClipTransition {
        project.edit.clips.indices.contains(index) ? project.edit.clips[index].transition : ClipTransition()
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 84), spacing: 10)], spacing: 10) {
                    ForEach(TransitionKind.allCases, id: \.self) { kind in
                        let on = current.kind == kind
                        Button {
                            var t = current
                            t.kind = kind
                            project.setTransition(after: index, t)
                        } label: {
                            VStack(spacing: 6) {
                                TransitionIcon(kind: kind)
                                    .frame(width: 54, height: 36)
                                Text(kind.label).font(.caption.weight(.medium)).lineLimit(1)
                            }
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 10)
                            .background(on ? Color.accentColor.opacity(0.18) : Color(.tertiarySystemFill),
                                        in: RoundedRectangle(cornerRadius: 10))
                            .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(on ? Color.accentColor : .clear, lineWidth: 2))
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding()

                if current.kind != .none {
                    VStack(alignment: .leading) {
                        HStack {
                            Text("Duration")
                            Spacer()
                            Text(String(format: "%.2f s", current.duration)).foregroundStyle(.secondary).monospacedDigit()
                        }
                        Slider(value: Binding(get: { current.duration }, set: { v in
                            var t = current
                            t.duration = (v * 20).rounded() / 20
                            project.setTransition(after: index, t)
                        }), in: 0.2...2.5)
                        Text("A transition overlaps the two clips, so the video gets a little shorter.")
                            .font(.footnote).foregroundStyle(.secondary)
                    }
                    .padding(.horizontal)
                }

                Button {
                    project.setTransitionForAll(current)
                    dismiss()
                } label: {
                    Label("Use for all cuts", systemImage: "square.stack.3d.forward.dottedline")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.bordered)
                .padding()
            }
            .navigationTitle("Transition")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } } }
        }
    }
}

/// A small A→B diagram of a transition.
struct TransitionIcon: View {
    let kind: TransitionKind

    var body: some View {
        let f = TransitionFrame.at(kind, progress: 0.5)
        GeometryReader { g in
            let w = g.size.width, h = g.size.height
            ZStack(alignment: .topLeading) {
                Rectangle().fill(Color.blue.opacity(0.75))
                    .scaleEffect(f.aScale)
                    .offset(x: f.aOffset.x * w, y: f.aOffset.y * h)
                    .opacity(f.aOpacity)
                Group {
                    if let wipe = f.wipe {
                        Rectangle().fill(Color.orange)
                            .frame(width: wipe.w * w, height: wipe.h * h)
                            .offset(x: wipe.x * w, y: wipe.y * h)
                    } else if let r = f.circleRadius {
                        let d = r * 2 * (w * w + h * h).squareRoot()
                        Circle().fill(Color.orange).frame(width: d, height: d)
                            .position(x: w / 2, y: h / 2)
                    } else if kind != .none {
                        Rectangle().fill(Color.orange)
                            .scaleEffect(f.bScale)
                            .offset(x: f.bOffset.x * w, y: f.bOffset.y * h)
                            .opacity(f.bOpacity)
                    }
                }
                if f.throughAmount > 0 {
                    Rectangle().fill(f.throughWhite ? Color.white : Color.black).opacity(f.throughAmount)
                }
                if kind == .none {
                    Rectangle().fill(Color.orange).frame(width: w / 2).offset(x: w / 2)
                }
            }
            .frame(width: w, height: h)
            .clipShape(RoundedRectangle(cornerRadius: 5))
        }
    }
}

// MARK: - Text editor (Instagram-style)

struct TextEditorSheet: View {
    @ObservedObject var project: Project
    let id: UUID
    @Environment(\.dismiss) private var dismiss
    @FocusState private var focused: Bool

    private static let palette: [RGBA] = [
        .white, .black, RGBA(hex: 0xFF3B30), RGBA(hex: 0xFF9500), RGBA(hex: 0xFFCC00), RGBA(hex: 0x34C759),
        RGBA(hex: 0x00C7BE), RGBA(hex: 0x007AFF), RGBA(hex: 0x5856D6), RGBA(hex: 0xAF52DE), RGBA(hex: 0xFF2D55),
        RGBA(hex: 0xA2845E), RGBA(hex: 0x8E8E93),
    ]

    private var index: Int? { project.edit.texts.firstIndex { $0.id == id } }

    private func binding<T>(_ kp: WritableKeyPath<TextItem, T>) -> Binding<T> {
        Binding(get: { index.map { project.edit.texts[$0][keyPath: kp] } ?? TextItem()[keyPath: kp] },
                set: { v in if let i = index { project.edit.texts[i][keyPath: kp] = v } })
    }

    var body: some View {
        NavigationStack {
            if let i = index {
                let item = project.edit.texts[i]
                VStack(spacing: 0) {
                    // Live look, drawn exactly as it will appear.
                    ZStack {
                        Color.black.opacity(0.85)
                        if let img = TextRenderer.draw(item, scale: 0.42, maxWidth: 900) {
                            Image(decorative: img, scale: 1)
                                .resizable().scaledToFit()
                                .frame(maxWidth: 340, maxHeight: 160)
                        }
                    }
                    .frame(height: 190)

                    Form {
                        Section {
                            TextField("Type something", text: binding(\.text), axis: .vertical)
                                .lineLimit(1...5)
                                .font(.title3)
                                .focused($focused)
                        }

                        Section("Font") {
                            ScrollView(.horizontal, showsIndicators: false) {
                                HStack(spacing: 8) {
                                    ForEach(TextFont.allCases, id: \.self) { f in
                                        Button { project.edit.texts[i].font = f } label: {
                                            Text(f.label)
                                                .font(Font(f.font(size: 16)))
                                                .padding(.horizontal, 12).padding(.vertical, 8)
                                                .background(item.font == f ? Color.accentColor : Color(.tertiarySystemFill), in: Capsule())
                                                .foregroundStyle(item.font == f ? Color.white : Color.primary)
                                        }
                                        .buttonStyle(.plain)
                                    }
                                }
                                .padding(.vertical, 2)
                            }
                            VStack(alignment: .leading, spacing: 2) {
                                HStack { Text("Size"); Spacer(); Text("\(Int(item.size))").foregroundStyle(.secondary).monospacedDigit() }
                                Slider(value: binding(\.size), in: 24...220)
                            }
                        }

                        Section("Colour") {
                            colorRow(selected: item.color) { project.edit.texts[i].color = $0 }
                            ColorPicker("Custom text colour", selection: Binding(get: { item.color.color },
                                                                                set: { project.edit.texts[i].color = RGBA($0) }),
                                        supportsOpacity: false)
                        }

                        Section("Style") {
                            Picker("Background", selection: binding(\.background)) {
                                ForEach(TextBackground.allCases, id: \.self) { Text($0.label).tag($0) }
                            }
                            .pickerStyle(.segmented)
                            if item.background != .none {
                                colorRow(selected: item.boxColor) { project.edit.texts[i].boxColor = $0 }
                            }
                            Toggle("Outline", isOn: binding(\.outline))
                            Toggle("Shadow", isOn: binding(\.shadow))
                            Toggle("Neon glow", isOn: binding(\.glow))
                            Picker("Alignment", selection: binding(\.align)) {
                                ForEach(TextAlign.allCases, id: \.self) { Image(systemName: $0.icon).tag($0) }
                            }
                            .pickerStyle(.segmented)
                        }

                        Section {
                            Picker("In", selection: binding(\.animIn)) {
                                ForEach(TextAnimation.allCases, id: \.self) { Text($0.label).tag($0) }
                            }
                            Picker("Out", selection: binding(\.animOut)) {
                                ForEach(TextAnimation.allCases, id: \.self) { Text($0.label).tag($0) }
                            }
                        } header: {
                            Text("Animation")
                        }

                        Section {
                            HStack {
                                Text("Shows for")
                                Spacer()
                                Text(formatTime(item.length)).foregroundStyle(.secondary).monospacedDigit()
                            }
                            Button("Show for the whole video") {
                                project.edit.texts[i].start = 0
                                project.edit.texts[i].length = max(project.edit.totalDuration, 0.2)
                            }
                            HStack {
                                Text("Rotation")
                                Slider(value: Binding(get: { item.rotation * 180 / .pi },
                                                      set: { project.edit.texts[i].rotation = $0 * .pi / 180 }), in: -180...180)
                                Text("\(Int((item.rotation * 180 / .pi).rounded()))°").monospacedDigit().frame(width: 44)
                            }
                            Button("Centre on screen") {
                                project.edit.texts[i].centerX = 0.5
                                project.edit.texts[i].centerY = 0.5
                                project.edit.texts[i].rotation = 0
                            }
                        } header: {
                            Text("Timing and place")
                        } footer: {
                            Text("Drag, pinch and rotate the text right on the video. Drag its purple bar on the timeline to change when it shows.")
                        }
                    }
                }
                .navigationTitle("Text")
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .destructiveAction) {
                        Button(role: .destructive) { project.removeText(id); dismiss() } label: { Image(systemName: "trash") }
                    }
                    ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } }
                }
                .onAppear { if item.text == TextItem().text { focused = true } }
            } else {
                Text("This text was removed.").foregroundStyle(.secondary)
            }
        }
    }

    private func colorRow(selected: RGBA, set: @escaping (RGBA) -> Void) -> some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 10) {
                ForEach(Self.palette, id: \.self) { c in
                    Button { set(c) } label: {
                        Circle().fill(c.color)
                            .frame(width: 30, height: 30)
                            .overlay(Circle().strokeBorder(Color.primary.opacity(0.25), lineWidth: 1))
                            .overlay(Circle().strokeBorder(Color.accentColor, lineWidth: selected == c ? 3 : 0).padding(-4))
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(6)
        }
    }
}

// MARK: - Looks: filters, adjustments, Ken Burns

struct LooksSheet: View {
    @ObservedObject var project: Project
    let clipID: UUID
    @Environment(\.dismiss) private var dismiss
    @State private var previews: [FilterKind: UIImage] = [:]

    private var index: ClipRef? { project.ref(for: clipID) }

    var body: some View {
        NavigationStack {
            if let i = index {
                let clip = project[i]
                Form {
                    Section("Filter") {
                        ScrollView(.horizontal, showsIndicators: false) {
                            HStack(spacing: 10) {
                                ForEach(FilterKind.allCases, id: \.self) { f in
                                    Button { project[i].filter = f } label: {
                                        VStack(spacing: 4) {
                                            Group {
                                                if let img = previews[f] { Image(uiImage: img).resizable().scaledToFill() }
                                                else { Color(.tertiarySystemFill) }
                                            }
                                            .frame(width: 62, height: 62)
                                            .clipShape(RoundedRectangle(cornerRadius: 8))
                                            .overlay(RoundedRectangle(cornerRadius: 8)
                                                .strokeBorder(clip.filter == f ? Color.accentColor : .clear, lineWidth: 3))
                                            Text(f.label).font(.caption2.weight(.medium))
                                                .foregroundStyle(clip.filter == f ? Color.accentColor : .primary)
                                        }
                                    }
                                    .buttonStyle(.plain)
                                }
                            }
                            .padding(.vertical, 4)
                        }
                        if clip.filter != .none {
                            slider("Strength", value: Binding(get: { clip.filterAmount }, set: { project[i].filterAmount = $0 }),
                                   range: 0...1, format: { "\(Int($0 * 100))%" })
                        }
                    }

                    Section {
                        slider("Brightness", value: adj(i, \.brightness), range: -0.4...0.4, format: { String(format: "%+.0f", $0 * 250) })
                        slider("Contrast", value: adj(i, \.contrast), range: 0.6...1.6, format: { String(format: "%+.0f", ($0 - 1) * 100) })
                        slider("Saturation", value: adj(i, \.saturation), range: 0...2, format: { String(format: "%+.0f", ($0 - 1) * 100) })
                        slider("Warmth", value: adj(i, \.warmth), range: -1...1, format: { String(format: "%+.0f", $0 * 100) })
                        slider("Vignette", value: adj(i, \.vignette), range: 0...2, format: { String(format: "%.0f", $0 * 50) })
                        if !clip.adjust.isDefault {
                            Button("Reset adjustments") { project[i].adjust = Adjustments() }
                        }
                    } header: {
                        Text("Adjust")
                    }

                    Section {
                        Picker("Ken Burns", selection: Binding(get: { clip.kenBurns }, set: { project[i].kenBurns = $0 })) {
                            ForEach(KenBurns.allCases, id: \.self) { Text($0.label).tag($0) }
                        }
                    } footer: {
                        Text("Slowly zooms or pans across the clip while it plays.")
                    }

                    Section {
                        Button("Use this look for all clips") {
                            for j in project.edit.clips.indices where true {
                                project.edit.clips[j].filter = clip.filter
                                project.edit.clips[j].filterAmount = clip.filterAmount
                                project.edit.clips[j].adjust = clip.adjust
                            }
                        }
                    }
                }
                .navigationTitle("Look")
                .navigationBarTitleDisplayMode(.inline)
                .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } } }
                .task { await makePreviews(clip) }
            }
        }
    }

    private func adj(_ i: ClipRef, _ kp: WritableKeyPath<Adjustments, Double>) -> Binding<Double> {
        Binding(get: { project[i].adjust[keyPath: kp] },
                set: { v in if project.has(i) { project[i].adjust[keyPath: kp] = v } })
    }

    private func slider(_ title: String, value: Binding<Double>, range: ClosedRange<Double>, format: @escaping (Double) -> String) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack { Text(title); Spacer(); Text(format(value.wrappedValue)).foregroundStyle(.secondary).monospacedDigit() }
                .font(.subheadline)
            Slider(value: value, in: range)
        }
    }

    /// Small samples of every filter on a frame of this clip.
    private func makePreviews(_ clip: Clip) async {
        let gen = AVAssetImageGenerator(asset: AVURLAsset(url: clip.url))
        gen.appliesPreferredTrackTransform = true
        gen.maximumSize = CGSize(width: 160, height: 160)
        let t = CMTime(seconds: (clip.start + clip.end) / 2, preferredTimescale: 600)
        guard let frame = try? await gen.image(at: t).image else { return }
        let src = CIImage(cgImage: frame)
        var out: [FilterKind: UIImage] = [:]
        for f in FilterKind.allCases {
            let img = Renderer.apply(f, to: src).cropped(to: src.extent)
            if let cg = VVCompositor.context.createCGImage(img, from: src.extent) { out[f] = UIImage(cgImage: cg) }
        }
        previews = out
    }
}

// MARK: - Audio item

struct AudioSheet: View {
    @ObservedObject var project: Project
    let id: UUID
    @Environment(\.dismiss) private var dismiss

    private var index: Int? { project.edit.audio.firstIndex { $0.id == id } }

    var body: some View {
        NavigationStack {
            if let i = index {
                let item = project.edit.audio[i]
                Form {
                    Section {
                        TextField("Name", text: Binding(get: { item.name }, set: { project.edit.audio[i].name = $0 }))
                        row("Starts at", formatTime(item.start))
                        row("Plays for", formatTime(item.length))
                        row("Song length", formatTime(item.sourceDuration))
                    }
                    Section("Volume") {
                        Slider(value: Binding(get: { Double(item.volume) }, set: { project.edit.audio[i].volume = Float($0) }), in: 0...1)
                    }
                    if item.kind == .voice {
                        Section {
                            VoiceFXControls(fx: Binding(get: { item.voiceFX }, set: { project.edit.audio[i].voiceFX = $0 })) {
                                if let l = await MixLevels.measure(item.url, from: item.sourceStart, length: item.length) {
                                    project.edit.audio[i].voiceFX.gain = Loudness.voiceGain(level: l)
                                }
                            }
                        } header: { Text("Voice") }
                    } else {
                        Section {
                            SongFXControls(fx: Binding(get: { item.songFX }, set: { project.edit.audio[i].songFX = $0 }))
                            Button("Balance Under the Video's Voice") { Task { await balanceSong(i) } }
                        } header: {
                            Text("Room for a voice")
                        } footer: {
                            Text(SongFXControls.vocalCutNote)
                        }
                    }
                    Section("Fades") {
                        stepperRow("Fade in", value: item.fadeIn) { project.edit.audio[i].fadeIn = $0 }
                        stepperRow("Fade out", value: item.fadeOut) { project.edit.audio[i].fadeOut = $0 }
                    }
                    Section {
                        if item.kind != .voice {
                            Toggle("Loop to fill", isOn: Binding(get: { item.loop }, set: { project.edit.audio[i].loop = $0 }))
                        }
                        VStack(alignment: .leading) {
                            HStack { Text("Start the song at"); Spacer(); Text(formatTime(item.sourceStart)).foregroundStyle(.secondary).monospacedDigit() }
                            Slider(value: Binding(get: { item.sourceStart }, set: { v in
                                project.edit.audio[i].sourceStart = v
                                if !item.loop { project.edit.audio[i].length = min(item.length, max(item.sourceDuration - v, 0.2)) }
                            }), in: 0...max(item.sourceDuration - 0.5, 0.01))
                        }
                        Button("Play to the end of the video") {
                            project.edit.audio[i].length = min(max(project.edit.totalDuration - item.start, 0.2), project.edit.audio[i].maxLength)
                        }
                        Button("Start at the beginning") { project.edit.audio[i].start = 0 }
                    } footer: {
                        Text("Drag the bar on the timeline to move it, or its yellow edges to shorten it.")
                    }
                }
                .navigationTitle(item.kind == .voice ? "Voiceover" : "Music")
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .destructiveAction) {
                        Button(role: .destructive) { project.removeAudioItem(id); dismiss() } label: { Image(systemName: "trash") }
                    }
                    ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } }
                }
            }
        }
    }

    /// Sets the song a few dB under the voice in the video (as it will sound, polish included).
    private func balanceSong(_ i: Int) async {
        let item = project.edit.audio[i]
        guard let clip = project.edit.clips.first(where: { $0.hasAudio && !$0.muted && $0.volume > 0 }),
              let song = await MixLevels.measure(item.url, from: item.sourceStart, length: item.length) else {
            project.error = "There's no voice in the video to balance against."
            return
        }
        var voice = Loudness.voiceTarget
        if !clip.voiceFX.on {
            guard let v = await MixLevels.measure(clip.url, from: clip.start, length: clip.end - clip.start) else { return }
            voice = v
        }
        voice += 20 * log10(Double(max(clip.volume, 0.01)))
        guard i < project.edit.audio.count, project.edit.audio[i].id == item.id else { return }
        project.edit.audio[i].volume = Float(Loudness.songVolume(level: song, voice: voice))
    }

    private func row(_ t: String, _ v: String) -> some View {
        HStack { Text(t); Spacer(); Text(v).foregroundStyle(.secondary).monospacedDigit() }
    }

    private func stepperRow(_ title: String, value: Double, set: @escaping (Double) -> Void) -> some View {
        Stepper(value: Binding(get: { value }, set: set), in: 0...10, step: 0.5) {
            HStack { Text(title); Spacer(); Text(value == 0 ? "Off" : String(format: "%.1f s", value)).foregroundStyle(.secondary) }
        }
    }
}

// MARK: - Voiceover

@MainActor
final class VoiceRecorder: NSObject, ObservableObject {
    @Published var recording = false
    @Published var level: Float = 0
    @Published var elapsed: Double = 0
    private var recorder: AVAudioRecorder?
    private var meter: Timer?
    private(set) var fileName: String?
    private(set) var startTime = 0.0

    func start(at time: Double) async -> Bool {
        let ok = await AVAudioApplication.requestRecordPermission()
        guard ok else { return false }
        do {
            let session = AVAudioSession.sharedInstance()
            try session.setCategory(.playAndRecord, mode: .default, options: [.defaultToSpeaker, .allowBluetoothA2DP])
            try session.setActive(true)
            let name = "voice-\(UUID().uuidString).m4a"
            let settings: [String: Any] = [AVFormatIDKey: kAudioFormatMPEG4AAC, AVSampleRateKey: 44_100,
                                           AVNumberOfChannelsKey: 1, AVEncoderAudioQualityKey: AVAudioQuality.high.rawValue]
            let r = try AVAudioRecorder(url: Media.url(name), settings: settings)
            r.isMeteringEnabled = true
            guard r.record() else { return false }
            recorder = r
            fileName = name
            startTime = time
            recording = true
            elapsed = 0
            meter = Timer.scheduledTimer(withTimeInterval: 0.05, repeats: true) { [weak self] _ in
                MainActor.assumeIsolated {
                    guard let self, let r = self.recorder else { return }
                    r.updateMeters()
                    self.level = max(0, (r.averagePower(forChannel: 0) + 50) / 50)
                    self.elapsed = r.currentTime
                }
            }
            return true
        } catch {
            return false
        }
    }

    /// Stops and returns the file name, or nil if nothing usable was recorded.
    func stop() -> String? {
        meter?.invalidate()
        meter = nil
        let long = (recorder?.currentTime ?? 0) > 0.3
        recorder?.stop()
        recorder = nil
        recording = false
        try? AVAudioSession.sharedInstance().setCategory(.playback)
        return long ? fileName : nil
    }
}

struct VoiceoverPanel: View {
    @ObservedObject var project: Project
    @ObservedObject var preview: PreviewModel
    @StateObject private var recorder = VoiceRecorder()
    @Environment(\.dismiss) private var dismiss
    @State private var denied = false

    var body: some View {
        VStack(spacing: 16) {
            Text(recorder.recording ? "Recording… \(formatTime(recorder.elapsed))" : "Voiceover")
                .font(.headline)
            Text(recorder.recording
                 ? "The video plays silently while you talk. Tap stop when you're done."
                 : "Recording starts at the playhead (\(formatClock(preview.time))). Headphones give the cleanest sound.")
                .font(.subheadline).foregroundStyle(.secondary).multilineTextAlignment(.center)
            Capsule().fill(Color.red.opacity(0.85))
                .frame(width: max(8, CGFloat(recorder.level) * 240), height: 6)
                .animation(.linear(duration: 0.05), value: recorder.level)
                .opacity(recorder.recording ? 1 : 0.15)
            Button {
                Task { await toggle() }
            } label: {
                ZStack {
                    Circle().strokeBorder(Color.primary.opacity(0.3), lineWidth: 4).frame(width: 74, height: 74)
                    RoundedRectangle(cornerRadius: recorder.recording ? 6 : 30)
                        .fill(Color.red)
                        .frame(width: recorder.recording ? 30 : 58, height: recorder.recording ? 30 : 58)
                }
            }
            .buttonStyle(.plain)
            if denied {
                Text("Microphone access is off. Turn it on in Settings → VertVid.").font(.footnote).foregroundStyle(.red)
            }
        }
        .padding(24)
        .onDisappear { if recorder.recording { finish() } }
    }

    private func toggle() async {
        if recorder.recording {
            finish()
        } else {
            preview.pause()
            if await recorder.start(at: preview.time) {
                preview.player.isMuted = true
                preview.player.play()
            } else {
                denied = true
            }
        }
    }

    private func finish() {
        preview.pause()
        preview.player.isMuted = false
        let start = recorder.startTime
        let n = project.edit.audio.filter { $0.kind == .voice }.count + 1
        guard let file = recorder.stop() else { return }
        Task {
            await project.addAudio(fileName: file, name: "Voiceover \(n)", kind: .voice, at: start)
            dismiss()
        }
    }
}
