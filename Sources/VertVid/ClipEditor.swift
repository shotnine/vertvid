import VertVidCore
import SwiftUI

/// Trim, mute and frame one clip. The preview shows just this clip on the project's canvas.
struct ClipEditor: View {
    @ObservedObject var project: Project
    let clipID: UUID
    @Environment(\.dismiss) private var dismiss
    @State private var seek: PreviewSeek = .keep

    private var index: Int? { project.edit.clips.firstIndex { $0.id == clipID } }

    var body: some View {
        NavigationStack {
            Group {
                if let i = index { form(i) } else { Text("This clip was removed.").foregroundStyle(.secondary) }
            }
            .navigationTitle(index.map { project.edit.clips[$0].name } ?? "Clip")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } }
            }
        }
    }

    private func form(_ i: Int) -> some View {
        let clip = project.edit.clips[i]
        var single = project.edit
        single.clips = [clip]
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
                    project.edit.clips[i].start = min(max(v, 0), clip.end - minLength)
                    seek = .start
                }
                TrimRow(title: "End", value: clip.end, range: 0...clip.duration) { v in
                    project.edit.clips[i].end = max(min(v, clip.duration), clip.start + minLength)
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
                        project.edit.clips[i].start = 0
                        project.edit.clips[i].end = clip.duration
                        seek = .start
                    }
                }
            } header: {
                Text("Trim")
            }

            Section {
                Toggle(isOn: Binding(get: { clip.muted || !clip.hasAudio },
                                     set: { project.edit.clips[i].muted = $0; seek = .keep })) {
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
                                              set: { project.edit.clips[i].volume = Float($0); seek = .keep }), in: 0...1)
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

            Section {
                Picker("Speed", selection: Binding(get: { clip.speed }, set: { project.edit.clips[i].speed = $0; seek = .start })) {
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
                Picker("Framing", selection: Binding(get: { clip.layout.mode }, set: { mode in
                    project.edit.clips[i].layout.mode = mode
                    project.edit.clips[i].layout.offsetX = 0
                    project.edit.clips[i].layout.offsetY = 0
                    seek = .keep
                })) {
                    ForEach(FitMode.allCases, id: \.self) { Text($0 == .fit ? "Fit (show all)" : "Fill (crop)").tag($0) }
                }
                .pickerStyle(.segmented)

                layoutSlider("Zoom", value: \.zoom, range: 1...4, i: i, format: { String(format: "%.2f×", $0) })
                layoutSlider("Left ↔ Right", value: \.offsetX, range: -1...1, i: i, format: { String(format: "%+.0f%%", $0 * 100) })
                layoutSlider("Up ↕ Down", value: \.offsetY, range: -1...1, i: i, format: { String(format: "%+.0f%%", $0 * 100) })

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
                Text("Fit shows the whole picture with bars around it. Fill covers the whole frame and crops the rest. Use Left/Right and Up/Down to choose which part shows.")
            }
        }
    }

    private func change(_ i: Int, _ body: (inout ClipLayout) -> Void) {
        body(&project.edit.clips[i].layout)
        seek = .keep
    }

    private func layoutSlider(_ title: String, value: WritableKeyPath<ClipLayout, Double>, range: ClosedRange<Double>,
                              i: Int, format: @escaping (Double) -> String) -> some View {
        let current = project.edit.clips[i].layout[keyPath: value]
        return VStack(alignment: .leading, spacing: 2) {
            HStack {
                Text(title)
                Spacer()
                Text(format(current)).foregroundStyle(.secondary).monospacedDigit()
            }
            .font(.subheadline)
            Slider(value: Binding(get: { current }, set: { v in
                guard project.edit.clips.indices.contains(i) else { return }
                project.edit.clips[i].layout[keyPath: value] = v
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
