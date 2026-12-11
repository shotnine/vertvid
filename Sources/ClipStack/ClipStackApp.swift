import SwiftUI

@main
struct ClipStackApp: App {
    init() {
        // Clear leftovers from a previous session (imports and exports live in tmp).
        let tmp = FileManager.default.temporaryDirectory
        for name in ["Imports", "Exports"] {
            try? FileManager.default.removeItem(at: tmp.appendingPathComponent(name))
        }
        try? FileManager.default.createDirectory(at: Project.importDir, withIntermediateDirectories: true)
    }

    var body: some Scene {
        WindowGroup {
            ContentView()
        }
    }
}
