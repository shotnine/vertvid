import VertVidCore
import SwiftUI

/// Trim, mute and frame one clip. The preview shows just this clip on the project's canvas.
struct ClipEditor: View {
    @ObservedObject var project: Project
    let clipID: UUID
    @Environment(\.dismiss) private var dismiss
    @State private var seek: PreviewSeek = .keep

    private var index: ClipRef? { project.ref(for: clipID) }

    var body: some View {
        NavigationStack {
            Group {
                if let i = index { form(i) } else { Text("This clip was removed.").foregroundStyle(.secondary) }
            }
            .navigationTitle(index.map { project[$0].name } ?? "Clip")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } }
            }
        }
    }

    private func form(_ i: ClipRef) -> some View {
        let clip = project[i]
        var single = project.edit
        single.clips = [clip]
        single.texts = []
        single.audio = []
        let canvas = project.edit.canvas(.source)
        let minLength = TimelineMath.minLength

        return Form {
            Section {
                CompositionPreview(edit: single, canvas: canvas, seek: seek)
                    .frame(height: 300)
                    .listRowInsets(EdgeInsets())
            }

            Section {
                TrimRow(title: "Start", value: clip.start, range: 0...clip.duration) { v in
                    project[i].start = min(max(v, 0), clip.end - minLength)
                    seek = .start
                }
                TrimRow(title: "End", value: clip.end, range: 0...clip.duration) { v in
                    project[i].end = max(min(v, clip.duration), clip.start + minLength)
                    seek = .end
                }
                HStack {
                    Text("Length")
                    Spacer()
                    Text("\(formatTime(clip.trimmedDuration)) of \(formatTime(clip.duration))")
                        .foregroundStyle(.secondary).monospacedDigit()
                }
                if clip.start > 0 || clip.end < clip.duration {
                    Button("Undo trim") {
                        project[i].start = 0
                        project[i].end = clip.duration
                        seek = .start
                    }
                }
            } header: {
                Text("Trim")
            }

            Section {
                Toggle(isOn: Binding(get: { clip.muted || !clip.hasAudio },
                                     set: { project[i].muted = $0; seek = .keep })) {
                    Label("Mute this clip", systemImage: "speaker.slash")
                }
                .disabled(!clip.hasAudio)
                if clip.hasAudio && !clip.muted {
                    VStack(alignment: .leading, spacing: 2) {
                        HStack {
                            Text("Volume")
                            Spacer()
                            Text("\(Int((clip.volume * 100).rounded()))%").foregroundStyle(.secondary).monospacedDigit()
                        }
                        Slider(value: Binding(get: { Double(clip.volume) },
                                              set: { project[i].volume = Float($0); seek = .keep }), in: 0...1)
                    }
                }
            } header: {
                Text("Sound")
            } footer: {
                if !clip.hasAudio {
                    Text("This clip has no sound.")
                } else if project.edit.removeAudio {
                    Text("“Remove all audio” is on, so the export will be silent anyway.")
                }
            }

            if clip.hasAudio && !clip.muted {
                Section {
                    VoiceFXControls(fx: Binding(get: { clip.voiceFX }, set: { project[i].voiceFX = $0; seek = .keep })) {
                        if let l = await MixLevels.measure(clip.url, from: clip.start, length: clip.end - clip.start) {
                            project[i].voiceFX.gain = Loudness.voiceGain(level: l)
                            seek = .keep
                        }
                    }
                } header: {
                    Text("Voice")
                } footer: {
                    Text("For singing and talking: cleans up rumble and harsh “s” sounds, evens out loud and soft parts, adds clarity and reverb so the voice sits naturally with music.")
                }
            }

            Section {
                Picker("Speed", selection: Binding(get: { clip.speed }, set: { project[i].speed = $0; seek = .start })) {
                    ForEach([0.25, 0.5, 0.75, 1, 1.25, 1.5, 2, 3, 4], id: \.self) { Text(speedLabel($0)).tag($0) }
                }
                HStack {
                    Text("Plays for")
                    Spacer()
                    Text(formatTime(clip.timelineDuration)).foregroundStyle(.secondary).monospacedDigit()
                }
            } header: {
                Text("Speed")
            } footer: {
                Text("Sound keeps its normal pitch when sped up or slowed down.")
            }

            Section {
                Picker("Framing", selection: Binding(get: { clip.layout.auto ? 0 : (clip.layout.mode == .fit ? 1 : 2) },
                                                     set: { choice in
                    var l = project[i].layout
                    if choice == 0 { l.resetFraming() } else {
                        l.auto = false; l.mode = choice == 1 ? .fit : .fill; l.zoom = 1; l.offsetX = 0; l.offsetY = 0
                    }
                    project[i].layout = l
                    seek = .keep
                })) {
                    Text("Auto").tag(0)
                    Text("Fit").tag(1)
                    Text("Fill").tag(2)
                }
                .pickerStyle(.segmented)

                if clip.layout.auto {
                    let mode = clip.effectiveLayout(canvas).mode
                    Text(mode == .fill ? "Auto: fills the frame (crops \(cropPercent(clip, canvas)))." :
                            "Auto: fits inside the frame with bars (filling would crop \(cropPercent(clip, canvas))).")
                        .font(.footnote).foregroundStyle(.secondary)
                }

                layoutSlider("Zoom", value: \.zoom, range: 0.2...5, i: i, canvas: canvas, format: { String(format: "%.2f×", $0) })
                layoutSlider("Horizontal", value: \.offsetX, range: -1...1, i: i, canvas: canvas, format: { String(format: "%+.0f%%", $0 * 100) })
                layoutSlider("Vertical", value: \.offsetY, range: -1...1, i: i, canvas: canvas, format: { String(format: "%+.0f%%", $0 * 100) })

                HStack(alignment: .center, spacing: 14) {
                    alignPad(i, canvas: canvas)
                    VStack(alignment: .leading, spacing: 4) {
                        Text("Snap to position").font(.subheadline)
                        Text("Line the picture up with an edge, a corner or the centre. You can also drag and pinch the picture in the main preview.")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                }
                .padding(.vertical, 4)

                HStack(spacing: 10) {
                    Button { change(i) { $0.quarterTurns = ($0.quarterTurns + 3) % 4 } } label: {
                        Label("Left", systemImage: "rotate.left")
                    }
                    Button { change(i) { $0.quarterTurns = ($0.quarterTurns + 1) % 4 } } label: {
                        Label("Right", systemImage: "rotate.right")
                    }
                    Button { change(i) { $0.flipped.toggle() } } label: {
                        Label("Flip", systemImage: "arrow.left.and.right.righttriangle.left.righttriangle.right")
                    }
                    Spacer()
                    Button("Reset") { change(i) { $0 = ClipLayout() } }
                }
                .buttonStyle(.bordered)
                .labelStyle(.titleAndIcon)
                .font(.subheadline)
            } header: {
                Text("Framing")
            } footer: {
                Text("Auto picks the best fit for the frame and centres it. Fit shows the whole picture with bars. Fill covers the frame and crops the rest. Reset goes back to Auto.")
            }
        }
    }

    private func change(_ i: ClipRef, _ body: (inout ClipLayout) -> Void) {
        body(&project[i].layout)
        seek = .keep
    }

    private func cropPercent(_ clip: Clip, _ canvas: Size2) -> String {
        let crop = Layout.fillCrop(clip.displaySize, canvas: canvas)
        return crop < 0.005 ? "almost nothing" : "\(Int((crop * 100).rounded()))%"
    }

    /// 3×3 pad: tap to line the picture up with that edge, corner or the centre.
    private func alignPad(_ i: ClipRef, canvas: Size2) -> some View {
        let edges: [[(AlignEdge, AlignEdge)]] = [
            [(.left, .top), (.centerX, .top), (.right, .top)],
            [(.left, .centerY), (.centerX, .centerY), (.right, .centerY)],
            [(.left, .bottom), (.centerX, .bottom), (.right, .bottom)],
        ]
        let clip = project[i]
        let l = clip.effectiveLayout(canvas)
        let scaled = clip.scaledSize(canvas)
        return Grid(horizontalSpacing: 4, verticalSpacing: 4) {
            ForEach(0..<3, id: \.self) { r in
                GridRow {
                    ForEach(0..<3, id: \.self) { c in
                        let (ex, ey) = edges[r][c]
                        let ox = Layout.offset(aligning: ex, scaled: scaled, canvas: canvas)
                        let oy = Layout.offset(aligning: ey, scaled: scaled, canvas: canvas)
                        let on = abs(l.offsetX - ox) < 0.002 && abs(l.offsetY - oy) < 0.002
                        Button {
                            var n = l
                            n.offsetX = ox; n.offsetY = oy
                            project[i].layout = n
                            seek = .keep
                        } label: {
                            RoundedRectangle(cornerRadius: 4)
                                .fill(on ? Color.accentColor : Color(.tertiarySystemFill))
                                .frame(width: 26, height: 26)
                                .overlay(Circle().fill(on ? Color.white : Color.secondary).frame(width: 6, height: 6))
                        }
                        .buttonStyle(.plain)
                    }
                }
            }
        }
    }

    private func layoutSlider(_ title: String, value: WritableKeyPath<ClipLayout, Double>, range: ClosedRange<Double>,
                              i: ClipRef, canvas: Size2, format: @escaping (Double) -> String) -> some View {
        let current = project[i].effectiveLayout(canvas)[keyPath: value]
        return VStack(alignment: .leading, spacing: 2) {
            HStack {
                Text(title)
                Spacer()
                Text(format(current)).foregroundStyle(.secondary).monospacedDigit()
            }
            .font(.subheadline)
            Slider(value: Binding(get: { current }, set: { v in
                guard project.has(i) else { return }
                // Start from what's shown so leaving Auto doesn't jump.
                var l = project[i].effectiveLayout(canvas)
                l[keyPath: value] = v
                project[i].layout = l
                seek = .keep
            }), in: range)
        }
    }
}

/// A trim point: slider plus fine ± steps.
private struct TrimRow: View {
    let title: String
    let value: Double
    let range: ClosedRange<Double>
    let set: (Double) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text(title)
                Spacer()
                Text(formatTime(value)).foregroundStyle(.secondary).monospacedDigit()
            }
            HStack(spacing: 10) {
                Button { set(value - 0.1) } label: { Image(systemName: "minus") }
                    .buttonStyle(.bordered)
                Slider(value: Binding(get: { value }, set: set), in: range)
                Button { set(value + 0.1) } label: { Image(systemName: "plus") }
                    .buttonStyle(.bordered)
            }
        }
    }
}
