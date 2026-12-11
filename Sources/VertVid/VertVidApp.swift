import AVFoundation
import SwiftUI

@main
struct VertVidApp: App {
    init() {
        // Play preview sound even with the ring/silent switch on, like other video apps.
        try? AVAudioSession.sharedInstance().setCategory(.playback, mode: .moviePlayback)
        // Exports and leftovers from older versions live in tmp; media and the project are in Documents.
        let tmp = FileManager.default.temporaryDirectory
        for name in ["Imports", "Exports"] {
            try? FileManager.default.removeItem(at: tmp.appendingPathComponent(name))
        }
    }

    var body: some Scene {
        WindowGroup {
            ContentView()
        }
    }
}
