import PhotosUI
import SwiftUI
import UniformTypeIdentifiers
import VertVidCore

struct EditTarget: Identifiable { let id: UUID }
struct CutTarget: Identifiable { let id: Int }

enum FileImport: Identifiable {
    case videos, layers, music
    var id: Int { self == .videos ? 0 : self == .layers ? 1 : 2 }
}

/// The editor: preview on top, transport, timeline, and a tool bar that changes with the selection.
struct ContentView: View {
    @StateObject private var project: Project
    let onClose: () -> Void
    /// Set for a new take from Sing: captions start as soon as the editor opens. Cleared once shown.
    @State private var autoCaptions: CaptionSettings?
    @Environment(\.scenePhase) private var scenePhase
    @State private var renaming = false
    @State private var newName = ""
    @State private var restored = false

    init(projectID: UUID, autoCaptions: CaptionSettings? = nil, onClose: @escaping () -> Void) {
        _project = StateObject(wrappedValue: Project(id: projectID))
        _autoCaptions = State(initialValue: autoCaptions)
        self.onClose = onClose
    }
    @StateObject private var preview = PreviewModel()
    @StateObject private var dragState = TimelineDragState()
    @State private var photosAsLayer = false
    @State private var pps: Double = 40
    @State private var photoItems: [PhotosPickerItem] = []
    @State private var soundtrackItem: PhotosPickerItem?
    @State private var showPhotos = false
    @State private var showSoundtrackPicker = false
    @State private var fileImport: FileImport?
    /// Videos or layers: kept after the picker closes and clears `fileImport`.
    @State private var videoImportKind: FileImport = .videos
    @State private var adjusting: EditTarget?
    @State private var looks: EditTarget?
    @State private var editingText: EditTarget?
    @State private var editingAudio: EditTarget?
    @State private var transitionCut: CutTarget?
    @State private var showVoiceover = false
    @State private var showCaptions = false
    @State private var showExport = false
    @State private var showShape = false
    @State private var showReorder = false
    @State private var toast: String?

    private var clips: [Clip] { project.edit.clips }
    // Two importers with fixed settings: SwiftUI keeps the content types a .fileImporter was first
    // built with, so one importer with changing types showed music files greyed out.
    private var videoImportShown: Binding<Bool> {
        Binding(get: { fileImport == .videos || fileImport == .layers }, set: { if !$0 { fileImport = nil } })
    }
    private var musicImportShown: Binding<Bool> {
        Binding(get: { fileImport == .music }, set: { if !$0 { fileImport = nil } })
    }
    private var errorShown: Binding<Bool> {
        Binding(get: { project.error != nil }, set: { if !$0 { project.error = nil } })
    }

    var body: some View {
        NavigationStack {
            content
                .fileImporter(isPresented: musicImportShown, allowedContentTypes: UTType.songFiles) { result in
                    handleImport(result.map { [$0] }, kind: .music)
                }
                .navigationTitle(project.name)
                .navigationBarTitleDisplayMode(.inline)
                .toolbarTitleMenu {
                    Button { newName = project.name; renaming = true } label: { Label("Rename", systemImage: "pencil") }
                    Button { close() } label: { Label("Back to Projects", systemImage: "square.grid.2x2") }
                }
                .toolbar { toolbar }
                .modifier(SheetsModifier(project: project, preview: preview, adjusting: $adjusting, looks: $looks,
                                         editingText: $editingText, editingAudio: $editingAudio,
                                         transitionCut: $transitionCut, showVoiceover: $showVoiceover, showCaptions: $showCaptions, autoCaptions: $autoCaptions,
                                         showExport: $showExport, showShape: $showShape, showReorder: $showReorder))
        }
        .photosPicker(isPresented: $showPhotos, selection: $photoItems, maxSelectionCount: nil,
                      selectionBehavior: .ordered, matching: .videos, preferredItemEncoding: .current)
        .onChange(of: photoItems) { _, items in
            guard !items.isEmpty else { return }
            let asLayer = photosAsLayer, at = preview.time
            Task {
                await project.importFromPhotos(items, asOverlay: asLayer, at: at)
                photoItems = []
            }
        }
        .fileImporter(isPresented: videoImportShown, allowedContentTypes: [.movie], allowsMultipleSelection: true) { result in
            handleImport(result, kind: videoImportKind)
        }
        .onChange(of: clips.count) { old, new in
            // Zoom so a fresh project fills about one and a half screen widths.
            if old == 0, new > 0 { fitZoom() }
        }
        .onAppear { restore() }
        .task {
            guard autoCaptions != nil else { return }
            // Let the editor slide in first: a sheet shown mid-transition can get lost.
            try? await Task.sleep(nanoseconds: 500_000_000)
            showCaptions = true
        }
        .onChange(of: scenePhase) { _, phase in if phase != .active { remember() } }
        .alert("Rename project", isPresented: $renaming) {
            TextField("Name", text: $newName)
            Button("Cancel", role: .cancel) {}
            Button("Rename") {
                let n = newName.trimmingCharacters(in: .whitespacesAndNewlines)
                if !n.isEmpty { project.name = n }
            }
        }
        .alert("Something went wrong", isPresented: errorShown) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(project.error ?? "")
        }
    }

    /// Back where you left off: playhead and zoom.
    private func restore() {
        guard !restored else { return }
        restored = true
        preview.time = min(project.playhead, project.edit.totalDuration)
        if let z = project.zoom { pps = z } else if !clips.isEmpty { fitZoom() }
    }

    private func remember() {
        project.playhead = preview.time
        project.zoom = pps
        project.saveNow()
    }

    private func close() {
        preview.pause()
        project.commitNow()
        remember()
        onClose()
    }

    @ViewBuilder private var content: some View {
        if clips.isEmpty { emptyState } else { editor }
    }

    /// `fileImport` is already nil when the picker reports back, so each importer passes its own kind.
    private func handleImport(_ result: Result<[URL], Error>, kind: FileImport) {
        switch result {
        case let .success(urls):
            let at = preview.time
            Task {
                if kind == .music, let url = urls.first { await project.importMusic(url, at: at) }
                else { await project.importFromFiles(urls, asOverlay: kind == .layers, at: at) }
            }
        case let .failure(err):
            project.error = err.localizedDescription
        }
    }

    private func fitZoom() {
        let total = max(project.edit.totalDuration, 1)
        pps = min(max(UIScreen.main.bounds.width * 1.5 / total, TimelineStrip.minPPS), 120)
    }

    // MARK: Editor

    private var editor: some View {
        let canvas = project.edit.canvas(.source)
        let small = Canvas.preview(canvas, longSide: 1280)
        return VStack(spacing: 0) {
            previewArea(canvas: canvas, small: small)
            transport
            TimelineStrip(project: project, preview: preview, dragState: dragState, pps: $pps,
                          onTransition: { transitionCut = CutTarget(id: $0) }, onMessage: { flash($0) })
            Divider()
            if dragState.item != nil {
                TrashZone(dragState: dragState).frame(height: 64)
            } else {
                toolStrip
            }
        }
        .coordinateSpace(name: "editor")
        .overlay { DragGhost(project: project, dragState: dragState) }
    }

    private func previewArea(canvas: Size2, small: Size2) -> some View {
        ZStack {
            Color.black
            PlayerSurface(player: preview.player)
                .aspectRatio(small.w / small.h, contentMode: .fit)
            if let failed = preview.failed {
                Text(failed).font(.footnote).foregroundStyle(.white.opacity(0.8)).padding()
            }
            previewOverlay(canvas: canvas)
                .aspectRatio(small.w / small.h, contentMode: .fit)
            if let toast {
                Text(toast)
                    .font(.subheadline.weight(.medium))
                    .padding(.horizontal, 14).padding(.vertical, 8)
                    .background(.ultraThinMaterial, in: Capsule())
                    .frame(maxHeight: .infinity, alignment: .bottom)
                    .padding(.bottom, 12)
                    .transition(.opacity)
                    .allowsHitTesting(false)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .onChange(of: project.edit) { _, edit in
            preview.applyLayout(edit, canvas: small)
        }
        .task(id: PreviewKey(edit: project.edit.structural, canvas: canvas, seek: .keep)) {
            try? await Task.sleep(nanoseconds: 200_000_000)
            guard !Task.isCancelled else { return }
            await preview.rebuild(project.edit, canvas: small, seek: .keep)
        }
    }

    @ViewBuilder private func previewOverlay(canvas: Size2) -> some View {
        if let ref = project.selectedClipRef {
            PositionOverlay(project: project, preview: preview, clipID: project[ref].id, canvas: canvas)
        } else if let i = project.selectedTextIndex {
            let id = project.edit.texts[i].id
            TextOverlay(project: project, preview: preview, textID: id, canvas: canvas) {
                editingText = EditTarget(id: id)
            }
        } else {
            PreviewTapLayer(project: project, preview: preview, canvas: canvas)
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
                flash(project.edit.removeAudio ? "Original sound off" : "Original sound on")
            } label: {
                Image(systemName: project.edit.removeAudio ? "speaker.slash.fill" : "speaker.wave.2.fill")
                    .foregroundStyle(project.edit.removeAudio ? Color.orange : Color.accentColor)
                    .frame(maxWidth: .infinity, alignment: .trailing)
            }
            .accessibilityLabel(project.edit.removeAudio ? "Turn original sound on" : "Turn original sound off")
        }
        .padding(.horizontal)
        .padding(.vertical, 6)
        .photosPicker(isPresented: $showSoundtrackPicker, selection: $soundtrackItem, matching: .videos,
                      preferredItemEncoding: .current)
        .onChange(of: soundtrackItem) { _, item in
            guard let item else { return }
            Task {
                await project.importSoundtrack(item, at: 0)
                soundtrackItem = nil
            }
        }
    }

    // MARK: Tools

    private var toolStrip: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 4) {
                if let i = project.selectedClipIndex {
                    clipTools(i)
                } else if let i = project.selectedOverlayIndex {
                    layerTools(i)
                } else if let i = project.selectedTextIndex {
                    textTools(i)
                } else if let i = project.selectedAudioIndex {
                    audioTools(i)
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
            Section("Main video") {
                Button { photosAsLayer = false; showPhotos = true } label: { Label("From Photos", systemImage: "photo.on.rectangle") }
                Button { videoImportKind = .videos; fileImport = .videos } label: { Label("From Files", systemImage: "folder") }
            }
            Section("Layer at the playhead (picture in picture)") {
                Button { photosAsLayer = true; showPhotos = true } label: { Label("Layer from Photos", systemImage: "square.2.layers.3d.top.filled") }
                Button { videoImportKind = .layers; fileImport = .layers } label: { Label("Layer from Files", systemImage: "square.2.layers.3d") }
            }
        } label: { ToolLabel(title: "Add Clip", icon: "plus.rectangle.on.rectangle") }
        Tool("Text", "textformat") {
            preview.pause()
            let t = project.addText(at: preview.time)
            editingText = EditTarget(id: t.id)
        }
        if let source = project.styleSource(before: preview.time) {
            Tool("Text Like Last", "textformat.alt") {
                preview.pause()
                let t = project.addText(like: source, at: preview.time)
                editingText = EditTarget(id: t.id)
            }
        }
        Tool("Captions", "captions.bubble", tint: project.hasCaptions ? .accentColor : nil) {
            preview.pause()
            showCaptions = true
        }
        Menu {
            Button { fileImport = .music } label: { Label("Music from Files", systemImage: "music.note") }
            Button { showSoundtrackPicker = true } label: { Label("Sound from a Video", systemImage: "film") }
            Button { showVoiceover = true } label: { Label("Record Voiceover", systemImage: "mic") }
        } label: { ToolLabel(title: "Audio", icon: "music.note.list") }
        Tool("Transitions", "square.split.2x1") { openTransitionNearPlayhead() }
        Tool("Shape", "aspectratio") { showShape = true }
        Tool(project.edit.removeAudio ? "Sound Off" : "Sound On",
             project.edit.removeAudio ? "speaker.slash.fill" : "speaker.wave.2.fill",
             tint: project.edit.removeAudio ? .orange : nil) {
            project.edit.removeAudio.toggle()
        }
        Tool("Reorder", "arrow.up.arrow.down") { showReorder = true }
    }

    private func openTransitionNearPlayhead() {
        guard clips.count > 1 else { flash("Add another clip to use transitions"); return }
        let i = TimelineMath.locate(project.edit.segments, time: preview.time)?.index ?? 0
        transitionCut = CutTarget(id: min(i, clips.count - 2))
    }

    @ViewBuilder private func clipTools(_ i: Int) -> some View {
        let clip = clips[i]
        Tool("Done", "checkmark.circle") { project.selection = nil }
        Tool("Split", "scissors") { split() }
        Tool("Adjust", "slider.horizontal.3") { adjusting = EditTarget(id: clip.id) }
        Tool("Look", "camera.filters", tint: hasLook(clip) ? .accentColor : nil) { looks = EditTarget(id: clip.id) }
        speedMenu(i, clip)
        volumeMenu(i, clip)
        framingMenu(i, clip)
        Tool("Rotate", "rotate.right") {
            project.edit.clips[i].layout.quarterTurns = (clip.layout.quarterTurns + 1) % 4
        }
        Tool("To Layer", "square.2.layers.3d.top.filled") { project.moveToOverlay(clip.id) }
        Tool("Duplicate", "plus.square.on.square") { project.duplicate(clip) }
        Tool("Delete", "trash", tint: .red) {
            project.remove(clip)
            preview.time = min(preview.time, project.edit.totalDuration)
        }
    }

    @ViewBuilder private func layerTools(_ i: Int) -> some View {
        let clip = project.edit.overlays[i]
        Tool("Done", "checkmark.circle") { project.selection = nil }
        Tool("Split", "scissors") {
            preview.pause()
            flash(project.splitOverlay(i, at: preview.time) ? "Split" : "Move the playhead into the layer clip to split it")
        }
        Tool("Adjust", "slider.horizontal.3") { adjusting = EditTarget(id: clip.id) }
        Tool("Look", "camera.filters", tint: hasLook(clip) ? .accentColor : nil) { looks = EditTarget(id: clip.id) }
        Menu {
            Button { pip(i, x: 0.22, y: -0.24) } label: { Label("Picture in picture", systemImage: "pip") }
            Button { pip(i, x: -0.22, y: -0.24) } label: { Label("Top left", systemImage: "arrow.up.left") }
            Button { pip(i, x: 0.22, y: -0.24) } label: { Label("Top right", systemImage: "arrow.up.right") }
            Button { pip(i, x: -0.22, y: 0.24) } label: { Label("Bottom left", systemImage: "arrow.down.left") }
            Button { pip(i, x: 0.22, y: 0.24) } label: { Label("Bottom right", systemImage: "arrow.down.right") }
            Divider()
            Button { splitScreen(i, .topHalf) } label: { Label("Split screen: top", systemImage: "rectangle.tophalf.filled") }
            Button { splitScreen(i, .bottomHalf) } label: { Label("Split screen: bottom", systemImage: "rectangle.bottomhalf.filled") }
            Button { splitScreen(i, .leftHalf) } label: { Label("Split screen: left", systemImage: "rectangle.lefthalf.filled") }
            Button { splitScreen(i, .rightHalf) } label: { Label("Split screen: right", systemImage: "rectangle.righthalf.filled") }
            Button {
                project.edit.overlays[i].layout.resetFraming()
                project.edit.overlays[i].box = nil
            } label: { Label("Full frame", systemImage: "rectangle.fill") }
        } label: { ToolLabel(title: "Place", icon: "pip") }
        Menu {
            ForEach([1.0, 0.75, 0.5, 0.25], id: \.self) { v in
                Button { project.edit.overlays[i].opacity = v } label: { check("\(Int(v * 100))%", abs(clip.opacity - v) < 0.01) }
            }
        } label: { ToolLabel(title: clip.opacity < 1 ? "\(Int(clip.opacity * 100))%" : "Opacity", icon: "circle.lefthalf.filled") }
        Menu {
            Button { project.edit.overlays[i].muted.toggle() } label: {
                Label(clip.muted ? "Unmute" : "Mute", systemImage: clip.muted ? "speaker.wave.2" : "speaker.slash")
            }
            ForEach([1.0, 0.5, 0.25], id: \.self) { v in
                Button { project.edit.overlays[i].volume = Float(v); project.edit.overlays[i].muted = false } label: {
                    check("\(Int(v * 100))%", !clip.muted && abs(Double(clip.volume) - v) < 0.01)
                }
            }
        } label: {
            ToolLabel(title: clip.muted ? "Muted" : "Volume", icon: clip.muted ? "speaker.slash.fill" : "speaker.wave.2.fill",
                      tint: clip.muted ? .orange : nil)
        }
        .disabled(!clip.hasAudio)
        Tool("To Main", "rectangle.stack") { project.moveToMain(clip.id, at: preview.time) }
        Tool("Duplicate", "plus.square.on.square") { project.duplicateOverlay(clip) }
        Tool("Delete", "trash", tint: .red) { project.removeOverlay(clip.id) }
    }

    private func pip(_ i: Int, x: Double, y: Double) {
        var l = ClipLayout.pictureInPicture
        l.quarterTurns = project.edit.overlays[i].layout.quarterTurns
        l.offsetX = x; l.offsetY = y
        project.edit.overlays[i].layout = l
        project.edit.overlays[i].box = nil
    }

    /// Shows the layer clip only in one half of the frame, filling that half.
    private func splitScreen(_ i: Int, _ box: CanvasBox) {
        let canvas = project.edit.canvas(.source)
        let clip = project.edit.overlays[i]
        var l = clip.layout
        l.auto = false; l.mode = .fill; l.zoom = 1
        // Zoom so the picture covers the box, and centre it on the box.
        let half = Size2(canvas.w * box.w, canvas.h * box.h)
        let fillBox = Layout.scaledSize(natural: clip.natural2, preferred: clip.preferred2, layout: l, canvas: half)
        let full = Layout.scaledSize(natural: clip.natural2, preferred: clip.preferred2, layout: l, canvas: canvas)
        l.zoom = max(fillBox.w / full.w, fillBox.h / full.h)
        l.offsetX = box.x + box.w / 2 - 0.5
        l.offsetY = box.y + box.h / 2 - 0.5
        project.edit.overlays[i].layout = l
        project.edit.overlays[i].box = box
    }

    private func hasLook(_ c: Clip) -> Bool { c.filter != .none || !c.adjust.isDefault || c.kenBurns != .none }

    private func speedMenu(_ i: Int, _ clip: Clip) -> some View {
        Menu {
            ForEach([0.25, 0.5, 0.75, 1.0, 1.25, 1.5, 2.0, 3.0, 4.0], id: \.self) { s in
                Button { project.edit.clips[i].speed = s } label: { check(speedLabel(s), clip.speed == s) }
            }
        } label: {
            ToolLabel(title: clip.speed == 1 ? "Speed" : speedLabel(clip.speed), icon: "gauge.with.dots.needle.67percent")
        }
    }

    private func volumeMenu(_ i: Int, _ clip: Clip) -> some View {
        Menu {
            Button { project.edit.clips[i].muted.toggle() } label: {
                Label(clip.muted ? "Unmute" : "Mute", systemImage: clip.muted ? "speaker.wave.2" : "speaker.slash")
            }
            Divider()
            ForEach([1.0, 0.75, 0.5, 0.25], id: \.self) { v in
                Button {
                    project.edit.clips[i].volume = Float(v)
                    project.edit.clips[i].muted = false
                } label: { check("\(Int(v * 100))%", !clip.muted && abs(Double(clip.volume) - v) < 0.01) }
            }
        } label: {
            ToolLabel(title: clip.muted ? "Muted" : (clip.volume < 1 ? "\(Int(clip.volume * 100))%" : "Volume"),
                      icon: clip.muted ? "speaker.slash.fill" : "speaker.wave.2.fill",
                      tint: clip.muted ? .orange : nil)
        }
        .disabled(!clip.hasAudio)
    }

    private func framingMenu(_ i: Int, _ clip: Clip) -> some View {
        let mode = clip.effectiveLayout(project.edit.canvas(.source)).mode
        let title = clip.layout.auto ? "Auto" : (mode == .fit ? "Fit" : "Fill")
        let icon = clip.layout.auto ? "wand.and.stars" : (mode == .fit ? "rectangle.inset.filled" : "crop")
        return Menu {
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
            ToolLabel(title: title, icon: icon)
        }
    }

    @ViewBuilder private func textTools(_ i: Int) -> some View {
        let item = project.edit.texts[i]
        Tool("Done", "checkmark.circle") { project.selection = nil }
        Tool("Edit", "character.cursor.ibeam") { editingText = EditTarget(id: item.id) }
        Menu {
            Picker("In", selection: Binding(get: { item.animIn }, set: { project.edit.texts[i].animIn = $0 })) {
                ForEach(TextAnimation.allCases, id: \.self) { Text($0.label).tag($0) }
            }
            Picker("Out", selection: Binding(get: { item.animOut }, set: { project.edit.texts[i].animOut = $0 })) {
                ForEach(TextAnimation.allCases, id: \.self) { Text($0.label).tag($0) }
            }
        } label: { ToolLabel(title: "Animate", icon: "sparkles") }
        Tool("Full Length", "arrow.left.and.right") {
            project.edit.texts[i].start = 0
            project.edit.texts[i].length = max(project.edit.totalDuration, 0.2)
        }
        Tool("Centre", "align.horizontal.center") {
            project.edit.texts[i].centerX = 0.5
            project.edit.texts[i].centerY = 0.5
        }
        Tool("Duplicate", "plus.square.on.square") { project.duplicateText(item) }
        Tool("Add Like This", "text.badge.plus") {
            preview.pause()
            let t = project.addText(like: item, at: preview.time)
            editingText = EditTarget(id: t.id)
        }
        Tool("Delete", "trash", tint: .red) { project.removeText(item.id) }
    }

    @ViewBuilder private func audioTools(_ i: Int) -> some View {
        let item = project.edit.audio[i]
        Tool("Done", "checkmark.circle") { project.selection = nil }
        Tool("Edit", "slider.horizontal.3") { editingAudio = EditTarget(id: item.id) }
        Menu {
            ForEach([1.0, 0.75, 0.5, 0.25, 0.1], id: \.self) { v in
                Button { project.edit.audio[i].volume = Float(v) } label: {
                    check("\(Int(v * 100))%", abs(Double(item.volume) - v) < 0.01)
                }
            }
        } label: { ToolLabel(title: "\(Int((item.volume * 100).rounded()))%", icon: "speaker.wave.2.fill") }
        fadeMenu(i, item)
        if item.kind != .voice {
            Tool(item.loop ? "Loop On" : "Loop Off", "repeat", tint: item.loop ? .accentColor : nil) {
                project.edit.audio[i].loop.toggle()
                if !project.edit.audio[i].loop {
                    project.edit.audio[i].length = min(item.length, project.edit.audio[i].maxLength)
                }
            }
        }
        Tool("Fit Video", "arrow.left.and.right") {
            project.edit.audio[i].start = 0
            project.edit.audio[i].length = min(max(project.edit.totalDuration, 0.2), project.edit.audio[i].maxLength)
        }
        Tool("Delete", "trash", tint: .red) { project.removeAudioItem(item.id) }
    }

    private func fadeMenu(_ i: Int, _ item: AudioItem) -> some View {
        let steps = [0.0, 0.5, 1.0, 2.0, 3.0]
        return Menu {
            Section("Fade in") {
                ForEach(steps, id: \.self) { v in
                    Button { project.edit.audio[i].fadeIn = v } label: { check(fadeText(v), item.fadeIn == v) }
                }
            }
            Section("Fade out") {
                ForEach(steps, id: \.self) { v in
                    Button { project.edit.audio[i].fadeOut = v } label: { check(fadeText(v), item.fadeOut == v) }
                }
            }
        } label: { ToolLabel(title: "Fade", icon: "waveform.path.ecg") }
    }

    private func fadeText(_ v: Double) -> String { v == 0 ? "Off" : String(format: "%g s", v) }

    @ViewBuilder private func check(_ title: String, _ on: Bool) -> some View {
        if on { Label(title, systemImage: "checkmark") } else { Text(title) }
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
            Text("Add clips in the order you want them. Split, trim and speed them up on the timeline. Add transitions, text and music, and keep the original shape (great for vertical screen recordings) or pick any size.")
                .font(.subheadline).foregroundStyle(.secondary).multilineTextAlignment(.center)
            Button { showPhotos = true } label: {
                Label("Choose from Photos", systemImage: "photo.on.rectangle").frame(maxWidth: .infinity)
            }
            .buttonStyle(.borderedProminent).controlSize(.large)
            Button { videoImportKind = .videos; fileImport = .videos } label: {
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
            Button { close() } label: {
                Image(systemName: "square.grid.2x2")
            }
            .accessibilityLabel("Projects")
            if !clips.isEmpty || project.canUndo || project.canRedo {
                Menu {
                    Button { close() } label: { Label("Back to Projects", systemImage: "square.grid.2x2") }
                    Button { newName = project.name; renaming = true } label: { Label("Rename Project", systemImage: "pencil") }
                    Divider()
                    Button { showReorder = true } label: { Label("Reorder Clips", systemImage: "arrow.up.arrow.down") }
                    Button { showShape = true } label: { Label("Shape & Size", systemImage: "aspectratio") }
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
                    project.saveNow()
                    showExport = true
                } label: {
                    Text("Export").bold()
                }
                .disabled(project.importing > 0)
            }
        }
    }
}

/// All the editor's sheets, kept apart so the main view type-checks quickly.
struct SheetsModifier: ViewModifier {
    @ObservedObject var project: Project
    @ObservedObject var preview: PreviewModel
    @Binding var adjusting: EditTarget?
    @Binding var looks: EditTarget?
    @Binding var editingText: EditTarget?
    @Binding var editingAudio: EditTarget?
    @Binding var transitionCut: CutTarget?
    @Binding var showVoiceover: Bool
    @Binding var showCaptions: Bool
    @Binding var autoCaptions: CaptionSettings?
    @Binding var showExport: Bool
    @Binding var showShape: Bool
    @Binding var showReorder: Bool

    func body(content: Content) -> some View {
        content
            .sheet(item: $adjusting) { ClipEditor(project: project, clipID: $0.id) }
            .sheet(item: $looks) { LooksSheet(project: project, clipID: $0.id).presentationDetents([.medium, .large]) }
            .sheet(item: $editingText) { TextEditorSheet(project: project, id: $0.id).presentationDetents([.medium, .large]) }
            .sheet(item: $editingAudio) { AudioSheet(project: project, id: $0.id).presentationDetents([.medium, .large]) }
            .sheet(item: $transitionCut) { TransitionSheet(project: project, index: $0.id).presentationDetents([.medium, .large]) }
            .sheet(isPresented: $showVoiceover) {
                VoiceoverPanel(project: project, preview: preview).presentationDetents([.height(320)])
            }
            .sheet(isPresented: $showCaptions, onDismiss: { autoCaptions = nil }) {
                CaptionsSheet(project: project, autoStart: autoCaptions).presentationDetents([.large])
            }
            .sheet(isPresented: $showExport) { ExportView(project: project) }
            .sheet(isPresented: $showShape) { ShapeSheet(project: project).presentationDetents([.medium, .large]) }
            .sheet(isPresented: $showReorder) { ReorderSheet(project: project) }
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
            ThumbTile(url: clip.url, time: min(clip.start + 0.5, clip.end))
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
