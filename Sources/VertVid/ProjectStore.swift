import Foundation
import SwiftUI
import VertVidCore

/// One project as stored on disk.
struct SavedProject: Codable {
    var id: UUID
    var name: String
    var created: Date
    var modified: Date
    var edit: EditSettings
    var playhead: Double = 0
    var zoom: Double?
    var resolution: Resolution?
    var codec: Codec?
    var frameRate: FrameRateChoice?
}

/// What the home screen shows for a project.
struct ProjectSummary: Identifiable, Equatable {
    let id: UUID
    var name: String
    var modified: Date
    var clipCount: Int
    var duration: Double
    var shape: Size2
    var thumbURL: URL?
    var thumbTime: Double
    var media: Set<String>
}

/// The list of projects: Documents/Projects/<id>.json, with media shared in Documents/Media.
@MainActor
final class ProjectStore: ObservableObject {
    @Published private(set) var projects: [ProjectSummary] = []
    @Published var openID: UUID?

    nonisolated static let dir: URL = {
        let d = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Projects", isDirectory: true)
        try? FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
        return d
    }()

    nonisolated static func url(_ id: UUID) -> URL { dir.appendingPathComponent("\(id.uuidString).json") }

    nonisolated static func load(_ id: UUID) -> SavedProject? {
        guard let data = try? Data(contentsOf: url(id)) else { return nil }
        let d = JSONDecoder()
        d.dateDecodingStrategy = .iso8601
        return try? d.decode(SavedProject.self, from: data)
    }

    nonisolated static func save(_ p: SavedProject) {
        let e = JSONEncoder()
        e.dateEncodingStrategy = .iso8601
        if let data = try? e.encode(p) { try? data.write(to: url(p.id), options: .atomic) }
    }

    init() {
        migrateOldProject()
        reload()
    }

    /// Versions before 1.5 kept a single project in Documents/project.json.
    private func migrateOldProject() {
        let old = Media.projectFile
        guard let data = try? Data(contentsOf: old) else { return }
        if let edit = try? JSONDecoder().decode(EditSettings.self, from: data), !edit.clips.isEmpty {
            Self.save(SavedProject(id: UUID(), name: "My Project", created: Date(), modified: Date(), edit: edit))
        }
        try? FileManager.default.removeItem(at: old)
    }

    func reload() {
        let files = (try? FileManager.default.contentsOfDirectory(at: Self.dir, includingPropertiesForKeys: nil)) ?? []
        projects = files.compactMap { f -> ProjectSummary? in
            guard f.pathExtension == "json", let id = UUID(uuidString: f.deletingPathExtension().lastPathComponent),
                  let p = Self.load(id) else { return nil }
            let first = p.edit.clips.first
            return ProjectSummary(id: id, name: p.name, modified: p.modified, clipCount: p.edit.clips.count,
                                  duration: p.edit.totalDuration, shape: p.edit.canvas(.source),
                                  thumbURL: first?.url, thumbTime: first.map { min($0.start + 0.5, $0.end) } ?? 0,
                                  media: p.edit.mediaNames)
        }
        .sorted { $0.modified > $1.modified }
    }

    /// Deletes media files no project uses any more.
    func cleanMedia() {
        Media.removeUnused(keeping: projects.reduce(into: Set<String>()) { $0.formUnion($1.media) })
    }

    func create() -> UUID {
        let id = UUID()
        let n = projects.count + 1
        let f = DateFormatter()
        f.dateFormat = "MMM d"
        Self.save(SavedProject(id: id, name: "Project \(n) · \(f.string(from: Date()))", created: Date(), modified: Date(),
                               edit: EditSettings()))
        reload()
        return id
    }

    /// A new project from a Sing take.
    func create(name: String, edit: EditSettings) -> UUID {
        let id = UUID()
        Self.save(SavedProject(id: id, name: name, created: Date(), modified: Date(), edit: edit))
        reload()
        return id
    }

    func open(_ id: UUID) { openID = id }

    /// Back to the list. Empty projects aren't kept.
    func close() {
        if let id = openID, let p = Self.load(id), p.edit.clips.isEmpty, p.edit.overlays.isEmpty {
            try? FileManager.default.removeItem(at: Self.url(id))
        }
        openID = nil
        reload()
        cleanMedia()
    }

    func rename(_ id: UUID, to name: String) {
        guard var p = Self.load(id) else { return }
        p.name = name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? p.name : name
        p.modified = Date()
        Self.save(p)
        reload()
    }

    func duplicate(_ id: UUID) {
        guard var p = Self.load(id) else { return }
        p.id = UUID()
        p.name += " copy"
        p.created = Date()
        p.modified = Date()
        Self.save(p)
        reload()
    }

    func delete(_ id: UUID) {
        try? FileManager.default.removeItem(at: Self.url(id))
        reload()
        cleanMedia()
    }
}

// MARK: - Home screen

struct HomeView: View {
    @ObservedObject var store: ProjectStore
    let onSing: () -> Void
    @State private var renaming: ProjectSummary?
    @State private var newName = ""
    @State private var deleting: ProjectSummary?
    @State private var showSettings = false

    private let columns = [GridItem(.adaptive(minimum: 150), spacing: 14)]

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    VStack(spacing: 12) {
                        startCard("New Project", "Join, trim and edit videos", icon: "plus",
                                  colors: [Color(red: 1, green: 0.48, blue: 0.27), Color(red: 0.88, green: 0.2, blue: 0.42)]) {
                            store.open(store.create())
                        }
                        startCard("Sing", "Play a song while you film yourself", icon: "music.mic",
                                  colors: [Color(red: 0.48, green: 0.36, blue: 0.95), Color(red: 0.2, green: 0.5, blue: 0.95)],
                                  action: onSing)
                    }

                    if store.projects.isEmpty {
                        VStack(spacing: 8) {
                            Image(systemName: "film.stack").font(.system(size: 44)).foregroundStyle(.secondary)
                            Text("No projects yet").font(.headline)
                            Text("Your projects are saved here as you work, so you can come back to any of them.")
                                .font(.subheadline).foregroundStyle(.secondary).multilineTextAlignment(.center)
                        }
                        .frame(maxWidth: .infinity)
                        .padding(.top, 40)
                    } else {
                        Text("Projects").font(.title3.bold())
                        LazyVGrid(columns: columns, spacing: 16) {
                            ForEach(store.projects) { p in
                                Button { store.open(p.id) } label: { ProjectCard(project: p) }
                                    .buttonStyle(.plain)
                                    .contextMenu {
                                        Button { store.open(p.id) } label: { Label("Open", systemImage: "play.rectangle") }
                                        Button { newName = p.name; renaming = p } label: { Label("Rename", systemImage: "pencil") }
                                        Button { store.duplicate(p.id) } label: { Label("Duplicate", systemImage: "plus.square.on.square") }
                                        Button(role: .destructive) { deleting = p } label: { Label("Delete", systemImage: "trash") }
                                    }
                            }
                        }
                    }
                }
                .padding()
            }
            .navigationTitle("Vertical Video Editor")
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button { showSettings = true } label: { Image(systemName: "gearshape") }
                        .accessibilityLabel("Settings")
                }
            }
            .sheet(isPresented: $showSettings) { SettingsSheet() }
            .onAppear { store.reload() }
            .alert("Rename project", isPresented: Binding(get: { renaming != nil }, set: { if !$0 { renaming = nil } })) {
                TextField("Name", text: $newName)
                Button("Cancel", role: .cancel) {}
                Button("Rename") { if let p = renaming { store.rename(p.id, to: newName) } }
            }
            .confirmationDialog("Delete “\(deleting?.name ?? "")”?",
                                isPresented: Binding(get: { deleting != nil }, set: { if !$0 { deleting = nil } }),
                                titleVisibility: .visible) {
                Button("Delete Project", role: .destructive) { if let p = deleting { store.delete(p.id) } }
            } message: {
                Text("Exported videos in Photos aren't affected.")
            }
        }
    }
}

extension HomeView {
    fileprivate func startCard(_ title: String, _ subtitle: String, icon: String, colors: [Color],
                               action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 14) {
                Image(systemName: icon).font(.title2.weight(.bold))
                    .frame(width: 52, height: 52)
                    .background(Color.white.opacity(0.22), in: RoundedRectangle(cornerRadius: 12))
                VStack(alignment: .leading, spacing: 2) {
                    Text(title).font(.headline)
                    Text(subtitle).font(.subheadline).opacity(0.85)
                }
                Spacer()
            }
            .foregroundStyle(.white)
            .padding(14)
            .background(LinearGradient(colors: colors, startPoint: .topLeading, endPoint: .bottomTrailing),
                        in: RoundedRectangle(cornerRadius: 16))
        }
        .buttonStyle(.plain)
    }
}

struct ProjectCard: View {
    let project: ProjectSummary

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            ZStack(alignment: .bottomTrailing) {
                Color(.secondarySystemFill)
                if let url = project.thumbURL {
                    ThumbTile(url: url, time: project.thumbTime)
                }
                Text(formatClock(project.duration))
                    .font(.caption2.monospacedDigit().weight(.semibold))
                    .foregroundStyle(.white)
                    .padding(.horizontal, 6).padding(.vertical, 3)
                    .background(.black.opacity(0.6), in: Capsule())
                    .padding(6)
            }
            .frame(height: 190)
            .frame(maxWidth: .infinity)
            .clipShape(RoundedRectangle(cornerRadius: 12))
            Text(project.name).font(.subheadline.weight(.semibold)).lineLimit(1)
            Text("\(project.clipCount) clip\(project.clipCount == 1 ? "" : "s") · \(Int(project.shape.w))×\(Int(project.shape.h)) · \(project.modified.formatted(.relative(presentation: .named)))")
                .font(.caption).foregroundStyle(.secondary).lineLimit(1)
        }
    }
}

/// Shows the project list, or the editor for the open project.
struct RootView: View {
    @StateObject private var store = ProjectStore()
    @State private var singing = false
    /// A finished take, opened once the camera screen is gone.
    @State private var take: SungTake?
    @State private var autoCaptions: CaptionSettings?

    var body: some View {
        Group {
            if let id = store.openID {
                ContentView(projectID: id, autoCaptions: autoCaptions) { autoCaptions = nil; store.close() }
                    .id(id)
                    .transition(.move(edge: .trailing))
            } else {
                HomeView(store: store) { singing = true }
                    .transition(.move(edge: .leading))
            }
        }
        .animation(.easeInOut(duration: 0.25), value: store.openID)
        .fullScreenCover(isPresented: $singing, onDismiss: {
            guard let t = take else { store.cleanMedia(); return } // a song picked but not used
            take = nil
            autoCaptions = t.captions
            store.open(store.create(name: t.name, edit: t.edit))
        }) {
            SingView { take = $0 }
        }
    }
}
