import CoreTransferable
import Foundation
import PhotosUI
import SwiftUI
import UniformTypeIdentifiers

/// A video from the photo library, copied into the app's temporary Imports folder.
struct PickedMovie: Transferable {
    let url: URL

    static var transferRepresentation: some TransferRepresentation {
        FileRepresentation(contentType: .movie) { movie in
            SentTransferredFile(movie.url)
        } importing: { received in
            PickedMovie(url: try copyIntoImports(received.file))
        }
    }
}

/// Copies a file into Imports under a unique name and returns the copy.
func copyIntoImports(_ source: URL) throws -> URL {
    let ext = source.pathExtension.isEmpty ? "mov" : source.pathExtension
    let dest = Project.importDir.appendingPathComponent("\(UUID().uuidString).\(ext)")
    try FileManager.default.copyItem(at: source, to: dest)
    return dest
}

extension Project {
    func importFromPhotos(_ items: [PhotosPickerItem]) async {
        importing += items.count
        var files: [(URL, String)] = []
        for (i, item) in items.enumerated() {
            do {
                if let movie = try await item.loadTransferable(type: PickedMovie.self) {
                    files.append((movie.url, "Video \(edit.clips.count + files.count + 1)"))
                } else {
                    error = "Couldn't read video \(i + 1) from Photos."
                }
            } catch {
                self.error = "Couldn't read video \(i + 1) from Photos: \(error.localizedDescription)"
            }
            importing -= 1
        }
        await add(urls: files)
    }

    func importFromFiles(_ urls: [URL]) async {
        var files: [(URL, String)] = []
        for url in urls {
            let scoped = url.startAccessingSecurityScopedResource()
            defer { if scoped { url.stopAccessingSecurityScopedResource() } }
            do { files.append((try copyIntoImports(url), url.deletingPathExtension().lastPathComponent)) }
            catch { self.error = "Couldn't copy \(url.lastPathComponent): \(error.localizedDescription)" }
        }
        await add(urls: files)
    }
}
