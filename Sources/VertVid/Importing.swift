import CoreTransferable
import Foundation
import PhotosUI
import SwiftUI
import UniformTypeIdentifiers

/// A video from the photo library, copied into the media folder.
struct PickedMovie: Transferable {
    let fileName: String

    static var transferRepresentation: some TransferRepresentation {
        FileRepresentation(contentType: .movie) { movie in
            SentTransferredFile(Media.url(movie.fileName))
        } importing: { received in
            PickedMovie(fileName: try Media.copyIn(received.file))
        }
    }
}

extension Project {
    func importFromPhotos(_ items: [PhotosPickerItem], asOverlay: Bool = false, at time: Double = 0) async {
        importing += items.count
        var files: [(String, String)] = []
        for (i, item) in items.enumerated() {
            do {
                if let movie = try await item.loadTransferable(type: PickedMovie.self) {
                    files.append((movie.fileName, "Video \(edit.clips.count + files.count + 1)"))
                } else {
                    error = "Couldn't read video \(i + 1) from Photos."
                }
            } catch {
                self.error = "Couldn't read video \(i + 1) from Photos: \(error.localizedDescription)"
            }
            importing -= 1
        }
        await add(files: files, asOverlay: asOverlay, at: time)
    }

    func importFromFiles(_ urls: [URL], asOverlay: Bool = false, at time: Double = 0) async {
        var files: [(String, String)] = []
        for url in urls {
            let scoped = url.startAccessingSecurityScopedResource()
            defer { if scoped { url.stopAccessingSecurityScopedResource() } }
            do { files.append((try Media.copyIn(url), url.deletingPathExtension().lastPathComponent)) }
            catch { self.error = "Couldn't copy \(url.lastPathComponent): \(error.localizedDescription)" }
        }
        await add(files: files, asOverlay: asOverlay, at: time)
    }

    /// Music or other audio from the Files app.
    func importMusic(_ url: URL, at time: Double) async {
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        do {
            let file = try Media.copyIn(url, defaultExtension: "m4a")
            await addAudio(fileName: file, name: url.deletingPathExtension().lastPathComponent, kind: .music, at: time)
        } catch {
            self.error = "Couldn't copy \(url.lastPathComponent): \(error.localizedDescription)"
        }
    }

    /// Uses a video's soundtrack as background audio.
    func importSoundtrack(_ item: PhotosPickerItem, at time: Double) async {
        importing += 1
        defer { importing -= 1 }
        do {
            guard let movie = try await item.loadTransferable(type: PickedMovie.self) else {
                error = "Couldn't read that video from Photos."
                return
            }
            await addAudio(fileName: movie.fileName, name: "Soundtrack", kind: .extracted, at: time)
        } catch {
            self.error = "Couldn't read that video from Photos: \(error.localizedDescription)"
        }
    }
}

extension UTType {
    /// Anything a song can come from: every audio type, plus videos (their soundtrack is used),
    /// plus formats some file providers don't tag as audio.
    static let songFiles: [UTType] = {
        var types: [UTType] = [.audio, .mp3, .mpeg4Audio, .wav, .aiff, .audiovisualContent]
        for ext in ["m4a", "aac", "caf", "flac", "alac", "ogg", "opus", "amr"] {
            if let t = UTType(filenameExtension: ext), !types.contains(t) { types.append(t) }
        }
        return types
    }()
}
