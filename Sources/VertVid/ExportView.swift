import VertVidCore
import Photos
import SwiftUI
import UIKit

struct ExportView: View {
    @ObservedObject var project: Project
    @Environment(\.dismiss) private var dismiss

    enum Phase: Equatable {
        case idle
        case exporting(Double)
        case done(URL)
        case failed(String)
    }

    @State private var phase: Phase = .idle
    @State private var saved = false
    @State private var saving = false
    @AppStorage("autoSaveToPhotos") private var autoSave = true
    @State private var exporter = Exporter()
    @State private var task: Task<Void, Never>?

    private var canvas: Size2 { project.edit.canvas(project.resolution) }
    private var fps: Int32 {
        project.frameRate == .auto ? project.edit.autoFrameRate : Int32(project.frameRate.rawValue)
    }
    private var busy: Bool { if case .exporting = phase { return true } else { return false } }

    var body: some View {
        NavigationStack {
            Form {
                Section("Output") {
                    row("Size", "\(Int(canvas.w))×\(Int(canvas.h)) (\(project.edit.aspect.label))")
                    row("Length", formatTime(project.edit.totalDuration))
                    row("Sound", soundSummary)
                    if case .exact = project.edit.aspect {
                        row("Resolution", "Exact size")
                    } else {
                        Picker("Resolution", selection: $project.resolution) {
                            ForEach(Resolution.allCases, id: \.self) { Text($0.label).tag($0) }
                        }
                    }
                    Picker("Format", selection: $project.codec) {
                        ForEach(Codec.allCases) { Text($0.label).tag($0) }
                    }
                    Picker("Frame rate", selection: $project.frameRate) {
                        ForEach(FrameRateChoice.allCases) { choice in
                            Text(choice == .auto ? "Auto (\(project.edit.autoFrameRate) fps)" : choice.label).tag(choice)
                        }
                    }
                    Toggle("Silent sound track if no audio", isOn: $project.edit.silentAudio)
                }
                .disabled(busy)

                if project.edit.aspect.isAppStorePreview {
                    Section {
                        check("Size \(Int(canvas.w))×\(Int(canvas.h))", ok: true)
                        check("H.264", ok: project.codec == .h264)
                        check("30 fps or less", ok: fps <= 30)
                        check("15–30 seconds (now \(formatTime(project.edit.totalDuration)))",
                              ok: (15...30).contains(project.edit.totalDuration))
                        check("Has a sound track", ok: hasSoundTrack)
                        if !appStoreReady {
                            Button("Fix format settings") {
                                project.codec = .h264
                                project.frameRate = .fps30
                                project.edit.silentAudio = true
                            }
                        }
                    } header: {
                        Text("App Store preview")
                    } footer: {
                        Text("Trim or speed up clips on the timeline to get the length between 15 and 30 seconds.")
                    }
                }

                Section {
                    Toggle(isOn: $autoSave) {
                        Label("Save to Photos when done", systemImage: "photo.badge.checkmark")
                    }
                    .disabled(saved || saving)
                    switch phase {
                    case .idle:
                        Button { start() } label: {
                            Label("Export Video", systemImage: "film").frame(maxWidth: .infinity)
                        }
                    case let .exporting(p):
                        VStack(alignment: .leading, spacing: 8) {
                            ProgressView(value: p) { Text("Exporting… \(Int(p * 100))%") }
                            Text("Keep VertVid open until it finishes.").font(.footnote).foregroundStyle(.secondary)
                        }
                        Button("Cancel", role: .destructive) { exporter.cancel() }
                    case let .done(url):
                        Label("Exported \(fileSize(url))", systemImage: "checkmark.circle.fill").foregroundStyle(.green)
                        Button { save(url) } label: {
                            Label(saved ? "Saved to Photos" : saving ? "Saving to Photos…" : "Save to Photos",
                                  systemImage: saved ? "checkmark" : "photo.badge.plus")
                        }
                        .disabled(saved || saving)
                        ShareLink(item: url) { Label("Share or Save to Files", systemImage: "square.and.arrow.up") }
                        Button("Export Again") { phase = .idle; saved = false }
                    case let .failed(msg):
                        Text(msg).foregroundStyle(.red)
                        Button("Try Again") { start() }
                    }
                }
            }
            .navigationTitle("Export")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Close") { dismiss() }.disabled(busy)
                }
            }
            .interactiveDismissDisabled(busy)
        }
    }

    private var hasSoundTrack: Bool {
        project.edit.silentAudio || !project.edit.audio.isEmpty
            || (!project.edit.removeAudio && project.edit.clips.contains { $0.hasAudio && !$0.muted })
    }

    private var appStoreReady: Bool { project.codec == .h264 && fps <= 30 && hasSoundTrack }

    private func check(_ text: String, ok: Bool) -> some View {
        Label {
            Text(text)
        } icon: {
            Image(systemName: ok ? "checkmark.circle.fill" : "exclamationmark.triangle.fill")
                .foregroundStyle(ok ? .green : .orange)
        }
    }

    private var soundSummary: String {
        let extra = project.edit.audio.isEmpty ? "" : " + \(project.edit.audio.count) music/voice"
        if project.edit.removeAudio {
            if !project.edit.audio.isEmpty { return "Original off" + extra }
            return project.edit.silentAudio ? "Silent track" : "Removed"
        }
        let withSound = project.edit.clips.filter { $0.hasAudio && !$0.muted }.count
        if withSound == 0 { return project.edit.audio.isEmpty ? "None" : "Music/voice only" }
        if withSound == project.edit.clips.count { return "On" + extra }
        return "\(withSound) of \(project.edit.clips.count) clips" + extra
    }

    private func row(_ title: String, _ value: String) -> some View {
        HStack { Text(title); Spacer(); Text(value).foregroundStyle(.secondary).monospacedDigit() }
    }

    private func start() {
        saved = false
        saving = false
        phase = .exporting(0)
        let edit = project.edit, canvas = canvas, fps = fps, codec = project.codec, exporter = exporter
        task = Task { @MainActor in
            UIApplication.shared.isIdleTimerDisabled = true
            let bg = UIApplication.shared.beginBackgroundTask(withName: "Export") { exporter.cancel() }
            defer {
                UIApplication.shared.isIdleTimerDisabled = false
                UIApplication.shared.endBackgroundTask(bg)
            }
            do {
                let composed = try await Composer.build(edit, canvas: canvas, frameRate: fps)
                let url = try await exporter.export(composed, codec: codec) { p in
                    if case .exporting = phase { phase = .exporting(p) }
                }
                phase = .done(url)
                // Read the switch now, so it can be changed while the export runs.
                if autoSave { save(url) }
            } catch is CancellationError {
                phase = .idle
            } catch {
                phase = .failed(error.localizedDescription)
            }
        }
    }

    private func save(_ url: URL) {
        guard !saved, !saving else { return }
        saving = true
        Task { @MainActor in
            defer { saving = false }
            let status = await PHPhotoLibrary.requestAuthorization(for: .addOnly)
            guard status == .authorized || status == .limited else {
                project.error = "VertVid isn’t allowed to add to Photos. You can change this in Settings → VertVid → Photos, or use Share → Save Video."
                return
            }
            do {
                try await PHPhotoLibrary.shared().performChanges {
                    PHAssetCreationRequest.forAsset().addResource(with: .video, fileURL: url, options: nil)
                }
                saved = true
            } catch {
                project.error = "Couldn't save to Photos: \(error.localizedDescription)"
            }
        }
    }

    private func fileSize(_ url: URL) -> String {
        let bytes = (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
        return ByteCountFormatter.string(fromByteCount: Int64(bytes), countStyle: .file)
    }
}
