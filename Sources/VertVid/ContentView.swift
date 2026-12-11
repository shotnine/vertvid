import VertVidCore
import PhotosUI
import SwiftUI
import UniformTypeIdentifiers

struct EditTarget: Identifiable { let id: UUID }

struct ContentView: View {
    @StateObject private var project = Project()
    @State private var photoItems: [PhotosPickerItem] = []
    @State private var showPhotos = false
    @State private var showFiles = false
    @State private var editing: EditTarget?
    @State private var showExport = false
    @State private var confirmClear = false

    private var clips: [Clip] { project.edit.clips }

    var body: some View {
        NavigationStack {
            List {
                if clips.isEmpty {
                    emptyState
                } else {
                    previewSection
                    shapeSection
                    audioSection
                    clipsSection
                }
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
            .sheet(item: $editing) { target in
                ClipEditor(project: project, clipID: target.id)
            }
            .sheet(isPresented: $showExport) {
                ExportView(project: project)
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

    // MARK: Sections

    private var emptyState: some View {
        Section {
            VStack(spacing: 14) {
                Image(systemName: "film.stack").font(.system(size: 54)).foregroundStyle(.tint)
                Text("Join videos into one").font(.title3.bold())
                Text("Pick clips in the order you want them. Trim them, mute them, and choose the output shape: keep the original (great for vertical screen recordings) or pick 16:9, 1:1, 4:5 and more.")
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
            }
            .padding(.vertical, 24)
        }
    }

    private var previewSection: some View {
        let canvas = project.edit.canvas(.source)
        return Section {
            CompositionPreview(edit: project.edit, canvas: canvas)
                .frame(height: 380)
                .listRowInsets(EdgeInsets())
        } footer: {
            HStack {
                Text("\(clips.count) clip\(clips.count == 1 ? "" : "s") · \(formatTime(project.edit.totalDuration))")
                Spacer()
                Text("\(Int(canvas.w))×\(Int(canvas.h))").monospacedDigit()
            }
        }
    }

    private var shapeSection: some View {
        Section {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 8) {
                    ForEach(AspectChoice.presets, id: \.self) { choice in
                        AspectChip(choice: choice, reference: project.edit.reference,
                                   selected: project.edit.aspect == choice) {
                            project.edit.aspect = choice
                        }
                    }
                }
                .padding(.vertical, 4)
            }
            Menu {
                Button { project.setModeForAll(.fit) } label: { Label("Fit all (show everything, add bars)", systemImage: "arrow.down.right.and.arrow.up.left") }
                Button { project.setModeForAll(.fill) } label: { Label("Fill all (crop to the shape)", systemImage: "arrow.up.left.and.arrow.down.right") }
            } label: {
                Label("Fit or fill every clip", systemImage: "rectangle.dashed")
            }
            ColorPicker("Bar colour", selection: Binding(get: { project.backgroundColor },
                                                         set: { project.backgroundColor = $0 }), supportsOpacity: false)
        } header: {
            Text("Shape")
        } footer: {
            Text(project.edit.aspect == .original
                 ? "Original keeps the first clip's exact shape and size. Clips with a different shape are fitted inside it."
                 : "Clips that don't match the shape get bars, or tap a clip to fill and crop it instead.")
        }
    }

    private var audioSection: some View {
        Section {
            Toggle(isOn: $project.edit.removeAudio) {
                Label("Remove all audio", systemImage: project.edit.removeAudio ? "speaker.slash.fill" : "speaker.wave.2")
            }
        } footer: {
            Text(project.edit.removeAudio ? "The video will have no sound track." : "Tap a clip to mute just that clip.")
        }
    }

    private var clipsSection: some View {
        Section {
            ForEach(clips) { clip in
                Button { editing = EditTarget(id: clip.id) } label: {
                    ClipRow(clip: clip, allMuted: project.edit.removeAudio)
                }
                .tint(.primary)
                .swipeActions(edge: .trailing) {
                    Button(role: .destructive) { project.remove(clip) } label: { Label("Remove", systemImage: "trash") }
                    Button { project.duplicate(clip) } label: { Label("Duplicate", systemImage: "plus.square.on.square") }
                        .tint(.indigo)
                }
            }
            .onMove { project.edit.clips.move(fromOffsets: $0, toOffset: $1) }
            if project.importing > 0 {
                HStack { ProgressView(); Text("Importing \(project.importing)…").foregroundStyle(.secondary) }
            }
        } header: {
            HStack {
                Text("Clips")
                Spacer()
                EditButton().font(.subheadline).textCase(nil)
            }
        } footer: {
            Text("Touch and hold a clip and drag to reorder (or tap Edit). Swipe left to remove or duplicate.")
        }
    }

    @ToolbarContentBuilder
    private var toolbar: some ToolbarContent {
        ToolbarItem(placement: .topBarLeading) {
            if !clips.isEmpty {
                Button("Clear", role: .destructive) { confirmClear = true }
            }
        }
        ToolbarItem(placement: .topBarTrailing) {
            Menu {
                Button { showPhotos = true } label: { Label("From Photos", systemImage: "photo.on.rectangle") }
                Button { showFiles = true } label: { Label("From Files", systemImage: "folder") }
            } label: {
                Image(systemName: "plus")
            }
        }
        ToolbarItem(placement: .bottomBar) {
            if !clips.isEmpty {
                Button { showExport = true } label: {
                    Label("Export", systemImage: "square.and.arrow.up").font(.headline).frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent)
                .disabled(project.importing > 0)
            }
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
                    Text(formatTime(clip.trimmedDuration))
                    if clip.start > 0.05 || clip.end < clip.duration - 0.05 {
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
            Image(systemName: "chevron.right").font(.caption).foregroundStyle(.tertiary)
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
            case let .ratio(w, h): return Size2(Double(w), Double(h))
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
