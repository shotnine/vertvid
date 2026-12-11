import PhotosUI
import SwiftUI
import UniformTypeIdentifiers
import VertVidCore

struct EditTarget: Identifiable { let id: UUID }

/// The editor: preview on top, transport, timeline, and a tool bar that changes with the selection.
struct ContentView: View {
    @StateObject private var project = Project()
    @StateObject private var preview = PreviewModel()
    @State private var pps: Double = 40
    @State private var photoItems: [PhotosPickerItem] = []
    @State private var showPhotos = false
    @State private var showFiles = false
    @State private var adjusting: EditTarget?
    @State private var showExport = false
    @State private var showShape = false
    @State private var showReorder = false
    @State private var confirmClear = false
    @State private var toast: String?

    private var clips: [Clip] { project.edit.clips }

    var body: some View {
        NavigationStack {
            Group {
                if clips.isEmpty { emptyState } else { editor }
            }
            .navigationTitle("Vertical Video Editor")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { toolbar }
            .photosPicker(isPresented: $showPhotos, selection: $photoItems, maxSelectionCount: nil,
                          selectionBehavior: .ordered, matching: .videos, preferredItemEncoding: .current)
            .onChange(of: photoItems) { _, items in
                guard !items.isEmpty else { return }
                Task {
                    await project.importFromPhotos(items)
                    photoItems = []
                }
            }
            .fileImporter(isPresented: $showFiles, allowedContentTypes: [.movie], allowsMultipleSelection: true) { result in
                switch result {
                case let .success(urls): Task { await project.importFromFiles(urls) }
                case let .failure(err): project.error = err.localizedDescription
                }
            }
            .onChange(of: clips.count) { old, new in
                // Zoom so a fresh project fills about one and a half screen widths.
                if old == 0, new > 0 {
                    let total = max(project.edit.totalDuration, 1)
                    pps = min(max(UIScreen.main.bounds.width * 1.5 / total, TimelineStrip.minPPS), 120)
                }
            }
            .sheet(item: $adjusting) { target in
                ClipEditor(project: project, clipID: target.id)
            }
            .sheet(isPresented: $showExport) {
                ExportView(project: project)
            }
            .sheet(isPresented: $showShape) {
                ShapeSheet(project: project).presentationDetents([.medium, .large])
            }
            .sheet(isPresented: $showReorder) {
                ReorderSheet(project: project)
            }
            .alert("Something went wrong", isPresented: Binding(get: { project.error != nil },
                                                               set: { if !$0 { project.error = nil } })) {
                Button("OK", role: .cancel) {}
            } message: {
                Text(project.error ?? "")
            }
            .confirmationDialog("Remove all clips?", isPresented: $confirmClear, titleVisibility: .visible) {
                Button("Remove All", role: .destructive) { project.clear() }
            }
        }
    }

    // MARK: Editor

    private var editor: some View {
        let canvas = project.edit.canvas(.source)
        let small = Canvas.preview(canvas, longSide: 1280)
        return VStack(spacing: 0) {
            ZStack {
                Color.black
                PlayerSurface(player: preview.player)
                    .aspectRatio(small.w / small.h, contentMode: .fit)
                if let i = project.selectedIndex {
                    PositionOverlay(project: project, preview: preview, index: i, canvas: canvas)
                }
                if let failed = preview.failed {
                    Text(failed).font(.footnote).foregroundStyle(.white.opacity(0.8)).padding()
                }
                if let toast {
                    Text(toast)
                        .font(.subheadline.weight(.medium))
                        .padding(.horizontal, 14).padding(.vertical, 8)
                        .background(.ultraThinMaterial, in: Capsule())
                        .frame(maxHeight: .infinity, alignment: .bottom)
                        .padding(.bottom, 12)
                        .transition(.opacity)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .contentShape(Rectangle())
            .onTapGesture { preview.togglePlay() }
            .onChange(of: project.edit) { _, edit in
                preview.applyLayout(edit, canvas: small)
            }
            .task(id: PreviewKey(edit: project.edit.structural, canvas: canvas, seek: .keep)) {
                try? await Task.sleep(nanoseconds: 200_000_000)
                guard !Task.isCancelled else { return }
                await preview.rebuild(project.edit, canvas: small, seek: .keep)
            }

            transport
            TimelineStrip(project: project, preview: preview, pps: $pps)
            Divider()
            toolStrip
        }
    }

    private var transport: some View {
        HStack {
            Text("\(formatClock(preview.time)) / \(formatClock(project.edit.totalDuration))")
                .font(.footnote.monospacedDigit())
                .foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, alignment: .leading)
            Button { preview.togglePlay() } label: {
                Image(systemName: preview.isPlaying ? "pause.fill" : "play.fill").font(.title2)
                    .frame(width: 44, height: 36)
            }
            Button {
                project.edit.removeAudio.toggle()
                flash(project.edit.removeAudio ? "All audio removed" : "Audio on")
            } label: {
                Image(systemName: project.edit.removeAudio ? "speaker.slash.fill" : "speaker.wave.2.fill")
                    .foregroundStyle(project.edit.removeAudio ? .orange : .accentColor)
                    .frame(maxWidth: .infinity, alignment: .trailing)
            }
            .accessibilityLabel(project.edit.removeAudio ? "Turn audio on" : "Remove all audio")
        }
        .padding(.horizontal)
        .padding(.vertical, 6)
    }

    // MARK: Tools

    @ViewBuilder private var toolStrip: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 4) {
                if let i = project.selectedIndex {
                    clipTools(i)
                } else {
                    projectTools
                }
            }
            .padding(.horizontal, 10)
        }
        .frame(height: 64)
        .background(Color(.secondarySystemBackground))
    }

    @ViewBuilder private var projectTools: some View {
        Tool("Split", "scissors") { split() }
        Menu {
            Button { showPhotos = true } label: { Label("From Photos", systemImage: "photo.on.rectangle") }
            Button { showFiles = true } label: { Label("From Files", systemImage: "folder") }
        } label: { ToolLabel(title: "Add", icon: "plus.rectangle.on.rectangle") }
        Tool("Shape", "aspectratio") { showShape = true }
        Tool(project.edit.removeAudio ? "Audio Off" : "Audio On",
             project.edit.removeAudio ? "speaker.slash.fill" : "speaker.wave.2.fill",
             tint: project.edit.removeAudio ? .orange : nil) {
            project.edit.removeAudio.toggle()
        }
        Tool("Reorder", "arrow.up.arrow.down") { showReorder = true }
        Text("Tap a clip to edit it")
            .font(.caption).foregroundStyle(.secondary)
            .padding(.leading, 6)
    }

    @ViewBuilder private func clipTools(_ i: Int) -> some View {
        let clip = clips[i]
        Tool("Done", "checkmark.circle") { project.selection = nil }
        Tool("Split", "scissors") { split() }
        Tool("Adjust", "slider.horizontal.3") { adjusting = EditTarget(id: clip.id) }
        Menu {
            ForEach([0.25, 0.5, 0.75, 1, 1.25, 1.5, 2, 3, 4], id: \.self) { s in
                Button { project.edit.clips[i].speed = s } label: {
                    if clip.speed == s { Label(speedLabel(s), systemImage: "checkmark") } else { Text(speedLabel(s)) }
                }
            }
        } label: {
            ToolLabel(title: clip.speed == 1 ? "Speed" : speedLabel(clip.speed), icon: "gauge.with.dots.needle.67percent")
        }
        Menu {
            Button { project.edit.clips[i].muted.toggle() } label: {
                Label(clip.muted ? "Unmute" : "Mute", systemImage: clip.muted ? "speaker.wave.2" : "speaker.slash")
            }
            Divider()
            ForEach([1.0, 0.75, 0.5, 0.25], id: \.self) { v in
                Button {
                    project.edit.clips[i].volume = Float(v)
                    project.edit.clips[i].muted = false
                } label: {
                    let on = !clip.muted && abs(Double(clip.volume) - v) < 0.01
                    if on { Label("\(Int(v * 100))%", systemImage: "checkmark") } else { Text("\(Int(v * 100))%") }
                }
            }
        } label: {
            ToolLabel(title: clip.muted ? "Muted" : (clip.volume < 1 ? "\(Int(clip.volume * 100))%" : "Volume"),
                      icon: clip.muted ? "speaker.slash.fill" : "speaker.wave.2.fill",
                      tint: clip.muted ? .orange : nil)
        }
        .disabled(!clip.hasAudio)
        Menu {
            Button { project.edit.clips[i].layout.resetFraming() } label: {
                Label("Auto: best fit, centred", systemImage: "wand.and.stars")
            }
            Button { setMode(i, .fit) } label: { Label("Fit: show everything", systemImage: "rectangle.inset.filled") }
            Button { setMode(i, .fill) } label: { Label("Fill: crop to the frame", systemImage: "crop") }
            Divider()
            Button {
                project.edit.clips[i].layout.offsetX = 0
                project.edit.clips[i].layout.offsetY = 0
            } label: { Label("Centre", systemImage: "align.horizontal.center") }
        } label: {
            let mode = clip.effectiveLayout(project.edit.canvas(.source)).mode
            ToolLabel(title: clip.layout.auto ? "Auto" : (mode == .fit ? "Fit" : "Fill"),
                      icon: clip.layout.auto ? "wand.and.stars" : (mode == .fit ? "rectangle.inset.filled" : "crop"))
        }
        Tool("Rotate", "rotate.right") {
            project.edit.clips[i].layout.quarterTurns = (clip.layout.quarterTurns + 1) % 4
        }
        Tool("Duplicate", "plus.square.on.square") { project.duplicate(clip) }
        Tool("Delete", "trash", tint: .red) {
            project.remove(clip)
            preview.time = min(preview.time, project.edit.totalDuration)
        }
    }

    private func setMode(_ i: Int, _ mode: FitMode) {
        var l = project.edit.clips[i].layout
        l.auto = false; l.mode = mode; l.zoom = 1; l.offsetX = 0; l.offsetY = 0
        project.edit.clips[i].layout = l
    }

    private func split() {
        preview.pause()
        if project.split(at: preview.time) {
            flash("Split")
        } else {
            flash("Move the playhead into a clip to split it")
        }
    }

    private func flash(_ text: String) {
        withAnimation { toast = text }
        Task {
            try? await Task.sleep(nanoseconds: 1_400_000_000)
            withAnimation { if toast == text { toast = nil } }
        }
    }

    // MARK: Empty state

    private var emptyState: some View {
        VStack(spacing: 14) {
            Spacer()
            Image(systemName: "film.stack").font(.system(size: 54)).foregroundStyle(.tint)
            Text("Join and edit videos").font(.title3.bold())
            Text("Add clips in the order you want them. Split, trim, mute and speed them up on the timeline, and keep the original shape (great for vertical screen recordings) or pick 16:9, 1:1, 4:5 and more.")
                .font(.subheadline).foregroundStyle(.secondary).multilineTextAlignment(.center)
            Button { showPhotos = true } label: {
                Label("Choose from Photos", systemImage: "photo.on.rectangle").frame(maxWidth: .infinity)
            }
            .buttonStyle(.borderedProminent).controlSize(.large)
            Button { showFiles = true } label: {
                Label("Choose from Files", systemImage: "folder").frame(maxWidth: .infinity)
            }
            .buttonStyle(.bordered).controlSize(.large)
            if project.importing > 0 { ProgressView("Importing \(project.importing)…") }
            Spacer()
        }
        .padding(28)
    }

    // MARK: Toolbar

    @ToolbarContentBuilder
    private var toolbar: some ToolbarContent {
        ToolbarItemGroup(placement: .topBarLeading) {
            if !clips.isEmpty || project.canUndo || project.canRedo {
                Menu {
                    Button { showReorder = true } label: { Label("Reorder Clips", systemImage: "arrow.up.arrow.down") }
                    Button { showShape = true } label: { Label("Shape & Bars", systemImage: "aspectratio") }
                    Button(role: .destructive) { confirmClear = true } label: { Label("Remove All Clips", systemImage: "trash") }
                } label: {
                    Image(systemName: "ellipsis.circle")
                }
                Button { project.undo() } label: { Image(systemName: "arrow.uturn.backward") }
                    .disabled(!project.canUndo)
                    .accessibilityLabel("Undo")
                Button { project.redo() } label: { Image(systemName: "arrow.uturn.forward") }
                    .disabled(!project.canRedo)
                    .accessibilityLabel("Redo")
            }
        }
        ToolbarItemGroup(placement: .topBarTrailing) {
            if project.importing > 0 { ProgressView() }
            if !clips.isEmpty {
                Button {
                    preview.pause()
                    showExport = true
                } label: {
                    Text("Export").bold()
                }
                .disabled(project.importing > 0)
            }
        }
    }
}

// MARK: - Tool buttons

struct ToolLabel: View {
    let title: String
    let icon: String
    var tint: Color?

    var body: some View {
        VStack(spacing: 4) {
            Image(systemName: icon).font(.system(size: 19)).frame(height: 22)
            Text(title).font(.system(size: 11, weight: .medium)).lineLimit(1)
        }
        .frame(minWidth: 58)
        .padding(.vertical, 6)
        .foregroundStyle(tint ?? .primary)
        .contentShape(Rectangle())
    }
}

struct Tool: View {
    let title: String
    let icon: String
    var tint: Color?
    let action: () -> Void

    init(_ title: String, _ icon: String, tint: Color? = nil, action: @escaping () -> Void) {
        self.title = title; self.icon = icon; self.tint = tint; self.action = action
    }

    var body: some View {
        Button(action: action) { ToolLabel(title: title, icon: icon, tint: tint) }
            .buttonStyle(.plain)
    }
}

func formatClock(_ s: Double) -> String {
    let t = max(s.isFinite ? s : 0, 0)
    let m = Int(t) / 60
    let sec = t - Double(m * 60)
    return String(format: "%d:%04.1f", m, sec)
}

// MARK: - Sheets

struct ShapeSheet: View {
    @ObservedObject var project: Project
    @Environment(\.dismiss) private var dismiss
    @State private var customW = ""
    @State private var customH = ""
    @FocusState private var typing: Bool

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 8) {
                            ForEach(AspectChoice.presets, id: \.self) { choice in
                                AspectChip(choice: choice, reference: project.edit.reference,
                                           selected: project.edit.aspect == choice) {
                                    project.setAspect(choice)
                                }
                            }
                        }
                        .padding(.vertical, 4)
                    }
                } header: {
                    Text("Shape")
                } footer: {
                    let c = project.edit.canvas(.source)
                    switch project.edit.aspect {
                    case .original: Text("Keeps the first clip's exact shape and size (\(Int(c.w))×\(Int(c.h))). Pick the export resolution when exporting.")
                    case .ratio: Text("\(Int(c.w))×\(Int(c.h)) at source resolution. Pick the export resolution when exporting.")
                    case .exact: Text("Exact size: \(Int(c.w))×\(Int(c.h)).")
                    }
                }

                Section {
                    ForEach(Array(AspectChoice.exactPresets.enumerated()), id: \.offset) { _, preset in
                        Button { project.setAspect(preset.choice) } label: {
                            HStack {
                                Text(preset.label).foregroundStyle(.primary)
                                Spacer()
                                Text(preset.choice.label).foregroundStyle(.secondary).monospacedDigit()
                                Image(systemName: "checkmark").foregroundStyle(.tint)
                                    .opacity(project.edit.aspect == preset.choice ? 1 : 0)
                            }
                        }
                    }
                } header: {
                    Text("Exact size")
                } footer: {
                    Text("App Store sizes also set H.264, 30 fps and a sound track, which App Store Connect requires. App previews must be 15–30 seconds long.")
                }

                Section("Custom size") {
                    HStack {
                        TextField("Width", text: $customW).keyboardType(.numberPad).focused($typing)
                            .multilineTextAlignment(.center)
                        Button {
                            swap(&customW, &customH)
                        } label: { Image(systemName: "arrow.left.arrow.right") }
                            .buttonStyle(.borderless)
                        TextField("Height", text: $customH).keyboardType(.numberPad).focused($typing)
                            .multilineTextAlignment(.center)
                        Button("Use") {
                            typing = false
                            if let w = Int(customW), let h = Int(customH) {
                                let ew = min(max(w, 16), 4096) / 2 * 2, eh = min(max(h, 16), 4096) / 2 * 2
                                customW = "\(ew)"; customH = "\(eh)"
                                project.setAspect(.exact(ew, eh))
                            }
                        }
                        .buttonStyle(.borderedProminent)
                        .disabled(Int(customW) == nil || Int(customH) == nil)
                    }
                    .font(.body.monospacedDigit())
                }

                Section {
                    Button { project.autoFitAll() } label: { Label("Auto-fit all clips (best fit, centred)", systemImage: "wand.and.stars") }
                    Button { project.setModeForAll(.fit) } label: { Label("Fit all clips (show everything)", systemImage: "rectangle.inset.filled") }
                    Button { project.setModeForAll(.fill) } label: { Label("Fill all clips (crop to the frame)", systemImage: "crop") }
                    ColorPicker("Bar colour", selection: Binding(get: { project.backgroundColor },
                                                                 set: { project.backgroundColor = $0 }), supportsOpacity: false)
                } header: {
                    Text("Clips")
                } footer: {
                    Text("To place one clip by hand, select it on the timeline, then drag and pinch it in the preview.")
                }
            }
            .navigationTitle("Shape & Size")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } } }
            .onAppear {
                let c = project.edit.canvas(.source)
                customW = "\(Int(c.w))"; customH = "\(Int(c.h))"
            }
        }
    }
}

struct ReorderSheet: View {
    @ObservedObject var project: Project
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            List {
                ForEach(project.edit.clips) { clip in
                    ClipRow(clip: clip, allMuted: project.edit.removeAudio)
                }
                .onMove { project.edit.clips.move(fromOffsets: $0, toOffset: $1) }
                .onDelete { idx in idx.map { project.edit.clips[$0] }.forEach(project.remove) }
            }
            .environment(\.editMode, .constant(.active))
            .navigationTitle("Reorder Clips")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } } }
        }
    }
}

struct ClipRow: View {
    let clip: Clip
    let allMuted: Bool

    var body: some View {
        HStack(spacing: 12) {
            Group {
                if let thumb = clip.thumbnail {
                    Image(uiImage: thumb).resizable().scaledToFill()
                } else {
                    Color.gray.opacity(0.3)
                }
            }
            .frame(width: 54, height: 54)
            .clipShape(RoundedRectangle(cornerRadius: 8))

            VStack(alignment: .leading, spacing: 3) {
                Text(clip.name).font(.body).lineLimit(1)
                HStack(spacing: 6) {
                    Text(formatTime(clip.timelineDuration))
                    if clip.isTrimmed {
                        Image(systemName: "scissors")
                    }
                    let d = clip.displaySize
                    Text("\(Int(d.w))×\(Int(d.h))")
                    if clip.layout.mode == .fill { Text("Fill") }
                }
                .font(.caption).foregroundStyle(.secondary).monospacedDigit()
            }
            Spacer()
            if !clip.hasAudio {
                Image(systemName: "speaker.slash").foregroundStyle(.tertiary)
            } else if clip.muted || allMuted {
                Image(systemName: "speaker.slash.fill").foregroundStyle(.orange)
            }
        }
    }
}

struct AspectChip: View {
    let choice: AspectChoice
    let reference: Size2
    let selected: Bool
    let action: () -> Void

    var body: some View {
        let shape: Size2 = {
            switch choice {
            case .original: return reference
            case let .ratio(w, h), let .exact(w, h): return Size2(Double(w), Double(h))
            }
        }()
        let box = 26.0
        let scale = box / max(shape.w, shape.h)
        Button(action: action) {
            VStack(spacing: 5) {
                RoundedRectangle(cornerRadius: 3)
                    .strokeBorder(lineWidth: 2)
                    .frame(width: max(shape.w * scale, 8), height: max(shape.h * scale, 8))
                    .frame(width: box, height: box)
                Text(choice.label).font(.caption2.weight(.semibold))
            }
            .frame(width: 62, height: 58)
            .background(selected ? Color.accentColor.opacity(0.18) : Color(.tertiarySystemFill),
                        in: RoundedRectangle(cornerRadius: 10))
            .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(selected ? Color.accentColor : .clear, lineWidth: 2))
            .foregroundStyle(selected ? Color.accentColor : .primary)
        }
        .buttonStyle(.plain)
    }
}
