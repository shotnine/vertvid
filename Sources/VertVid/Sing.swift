import AVFoundation
import MediaPlayer
import PhotosUI
import SwiftUI
import UIKit
import UniformTypeIdentifiers
import VertVidCore

/// What Sing hands to the editor.
struct SungTake {
    let name: String
    let edit: EditSettings
    /// Caption it right away with these settings.
    let captions: CaptionSettings?
}

/// Where the song comes from.
enum SingSource: Equatable {
    case none
    case song(AudioItem)
    /// Spotify, Apple Music, YouTube…: it keeps playing, and only the mic can pick it up.
    case otherApp
}

/// A recorded take before it goes to the editor.
struct Take {
    var clip: Clip
    var song: AudioItem?
    /// Host-clock times for lining the song up (see SingMath).
    var firstFrame: Double
    var songStarted: Double
    var songFrom: Double
    /// The mic heard the song from the speaker.
    var bleed: Bool

    func edit(voice: Double, songLevel: Double, nudge: Double, lyrics: String,
              voiceFX: VoiceFX = VoiceFX(), songFX: SongFX = SongFX()) -> EditSettings {
        var e = EditSettings()
        var c = clip
        c.volume = Float(voice)
        c.voiceFX = voiceFX
        e.clips = [c]
        e.captionScript = lyrics
        if var s = song, let p = SingMath.place(firstFrame: firstFrame, songStarted: songStarted, songFrom: songFrom,
                                                songDuration: s.sourceDuration, takeLength: clip.duration, nudge: nudge) {
            s.start = p.start
            s.sourceStart = p.sourceStart
            s.length = p.length
            s.volume = Float(songLevel)
            s.songFX = songFX
            e.audio = [s]
        }
        return e
    }
}

@MainActor
final class SingModel: ObservableObject {
    enum Phase: Equatable { case setup, countdown(Int), recording, finishing, review }

    let camera = SingCamera()
    private let player = AVPlayer()

    @Published private(set) var phase = Phase.setup
    @Published private(set) var source = SingSource.none
    @Published private(set) var ready = false
    @Published private(set) var blocked: String?
    @Published var error: String?
    @Published private(set) var loading = false
    /// Where in the song to start singing.
    @Published var songFrom = 0.0 { didSet { if songFrom != oldValue { stopListening() } } }
    @Published private(set) var listening = false
    /// How loud the song plays while singing (not its level in the video).
    @Published var monitor = 0.8 { didSet { player.volume = Float(monitor) } }
    @Published private(set) var elapsed = 0.0
    @Published private(set) var headphones = false
    /// The phone removes the speaker's sound from the mic (iPhone 16 and later, iOS 18.2).
    @Published private(set) var echoCancelled = false
    @Published private(set) var take: Take?

    private var ticker: Timer?
    private var countdown: Task<Void, Never>?
    private var observers: [NSObjectProtocol] = []
    private var firstFrame = 0.0
    private var songStarted: Double?
    private var bleed = false

    var song: AudioItem? { if case let .song(s) = source { return s }; return nil }

    // MARK: Screen

    func open() async {
        guard await AVCaptureDevice.requestAccess(for: .video) else {
            blocked = "Camera access is off. Turn it on in Settings → VertVid."; return
        }
        guard await AVAudioApplication.requestRecordPermission() else {
            blocked = "Microphone access is off. Turn it on in Settings → VertVid."; return
        }
        // Local files only, and needed to start the song at an exact time.
        player.automaticallyWaitsToMinimizeStalling = false
        player.volume = Float(monitor)
        observe()
        await startCamera()
    }

    func close() {
        countdown?.cancel()
        ticker?.invalidate()
        player.replaceCurrentItem(with: nil)
        camera.stop()
        observers.forEach(NotificationCenter.default.removeObserver)
        observers = []
        playbackSession()
    }

    private func startCamera() async {
        recordSession()
        ready = await camera.start()
        if !ready { blocked = "The camera couldn't be started." }
    }

    private func recordSession() {
        let s = AVAudioSession.sharedInstance()
        // A2DP keeps Bluetooth headphones in full quality, with the phone's own mic recording.
        var options: AVAudioSession.CategoryOptions = [.defaultToSpeaker, .allowBluetoothA2DP]
        // Until a song is picked, whatever is playing in another app carries on.
        if song == nil { options.insert(.mixWithOthers) }
        do {
            try s.setCategory(.playAndRecord, mode: .default, options: options)
            if #available(iOS 18.2, *) {
                // With another app's song, the mic is the only way it gets into the video: leave it in.
                try? s.setPrefersEchoCancelledInput(song != nil && s.isEchoCancelledInputAvailable)
            }
            try s.setActive(true)
        } catch {
            self.error = "Couldn't set up the sound: \(error.localizedDescription)"
        }
        readRoute()
    }

    private func playbackSession() {
        let s = AVAudioSession.sharedInstance()
        if #available(iOS 18.2, *) { try? s.setPrefersEchoCancelledInput(false) }
        try? s.setCategory(.playback, mode: .moviePlayback)
    }

    private func readRoute() {
        let s = AVAudioSession.sharedInstance()
        let onHead: Set<AVAudioSession.Port> = [.headphones, .bluetoothA2DP, .bluetoothLE, .bluetoothHFP, .usbAudio]
        headphones = s.currentRoute.outputs.contains { onHead.contains($0.portType) }
        if #available(iOS 18.2, *) { echoCancelled = !headphones && s.isEchoCancelledInputEnabled }
    }

    private func observe() {
        func on(_ name: Notification.Name, _ object: Any? = nil, _ run: @escaping @MainActor (SingModel, Notification) -> Void) {
            observers.append(NotificationCenter.default.addObserver(forName: name, object: object, queue: .main) { [weak self] n in
                MainActor.assumeIsolated { if let self { run(self, n) } }
            })
        }
        on(AVAudioSession.routeChangeNotification) { m, n in
            guard m.phase != .review else { return }
            m.readRoute()
            let why = (n.userInfo?[AVAudioSessionRouteChangeReasonKey] as? UInt).flatMap(AVAudioSession.RouteChangeReason.init)
            // Headphones pulled out: the song stops, so keep the take up to here.
            if why == .oldDeviceUnavailable, m.song != nil { m.interrupt() }
        }
        // Calls, other apps taking the camera, leaving the app.
        on(AVCaptureSession.wasInterruptedNotification, camera.session) { m, _ in m.interrupt() }
        on(AVCaptureSession.runtimeErrorNotification, camera.session) { m, _ in
            m.interrupt()
            Task { if m.phase != .review { _ = await m.camera.start() } }
        }
        on(AVAudioSession.interruptionNotification) { m, n in
            let type = (n.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt).flatMap(AVAudioSession.InterruptionType.init)
            if type == .began { m.interrupt() } else if m.phase == .setup { m.recordSession() }
        }
        on(UIApplication.didEnterBackgroundNotification) { m, _ in m.interrupt() }
        // Back from starting a song in another app: both may have been stopped in the background.
        on(UIApplication.willEnterForegroundNotification) { m, _ in
            guard m.phase == .setup else { return }
            Task { await m.startCamera() }
        }
        on(AVPlayerItem.didPlayToEndTimeNotification) { m, n in
            guard let item = n.object as? AVPlayerItem, item === m.player.currentItem else { return }
            if m.phase == .recording {
                // The song is over: keep a second for the last note.
                Task { try? await Task.sleep(nanoseconds: 1_000_000_000); if m.player.currentItem === item { m.stop() } }
            } else {
                m.stopListening()
            }
        }
    }

    private func interrupt() {
        stopListening()
        switch phase {
        case .countdown: cancelCountdown()
        case .recording: stop()
        default: break
        }
    }

    // MARK: Song

    func useSong(_ load: () async throws -> AudioItem?) async {
        loading = true
        defer { loading = false }
        do {
            guard let item = try await load() else { return }
            source = .song(item)
            songFrom = 0
            player.replaceCurrentItem(with: AVPlayerItem(asset: AVURLAsset(url: item.url, options: [AVURLAssetPreferPreciseDurationAndTimingKey: true])))
            recordSession()
        } catch {
            self.error = "Couldn't open that song: \(error.localizedDescription)"
        }
    }

    func useSong(file url: URL) async {
        await useSong {
            let scoped = url.startAccessingSecurityScopedResource()
            defer { if scoped { url.stopAccessingSecurityScopedResource() } }
            let file = try Media.copyIn(url, defaultExtension: "m4a")
            return try await AudioItem.load(fileName: file, name: url.deletingPathExtension().lastPathComponent, kind: .music)
        }
    }

    func useSong(video: PhotosPickerItem) async {
        await useSong {
            guard let movie = try await video.loadTransferable(type: PickedMovie.self) else { return nil }
            // Music, not "extracted": captions must listen to the voice only.
            return try await AudioItem.load(fileName: movie.fileName, name: "Song", kind: .music)
        }
    }

    /// A song from the Music library. Only bought or synced songs can be copied; Apple Music ones are protected.
    func useSong(library item: MPMediaItem) async {
        let title = item.title ?? "Song"
        guard !item.hasProtectedAsset, let url = item.assetURL else {
            error = item.isCloudItem && !item.hasProtectedAsset
                ? "“\(title)” isn't on this phone. If you bought it, download it in the Music app and try again. Apple Music subscription songs can't be copied."
                : "“\(title)” is copy-protected, so it can't be added to a video. You can play it in the Music app and choose Playing in Another App, and the mic will pick it up from the speaker."
            return
        }
        await useSong {
            let name = "song-\(UUID().uuidString).m4a"
            guard let s = AVAssetExportSession(asset: AVURLAsset(url: url), presetName: AVAssetExportPresetAppleM4A) else {
                throw ClipError.noAudio(title)
            }
            s.outputURL = Media.url(name)
            s.outputFileType = .m4a
            await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in s.exportAsynchronously { c.resume() } }
            guard s.status == .completed else { throw s.error ?? ClipError.noAudio(title) }
            return try await AudioItem.load(fileName: name, name: title, kind: .music)
        }
    }

    func use(_ s: SingSource) {
        stopListening()
        player.replaceCurrentItem(with: nil)
        source = s
        recordSession()
    }

    /// Plays the song from the chosen start, to find the right spot.
    func toggleListening() {
        if listening { stopListening(); return }
        guard song != nil else { return }
        listening = true
        player.seek(to: CMTime(seconds: songFrom, preferredTimescale: 600), toleranceBefore: .zero, toleranceAfter: .zero) { [weak self] _ in
            DispatchQueue.main.async { if let self, self.listening { self.player.play() } }
        }
    }

    private func stopListening() {
        guard listening else { return }
        listening = false
        player.pause()
    }

    // MARK: Recording

    func start(after seconds: Int) {
        guard phase == .setup, ready else { return }
        stopListening()
        player.pause()
        if song != nil {
            player.seek(to: CMTime(seconds: songFrom, preferredTimescale: 600), toleranceBefore: .zero, toleranceAfter: .zero)
        }
        countdown = Task {
            for n in stride(from: seconds, to: 0, by: -1) {
                phase = .countdown(n)
                try? await Task.sleep(nanoseconds: 1_000_000_000)
                guard !Task.isCancelled else { return }
            }
            record()
        }
    }

    func cancelCountdown() {
        countdown?.cancel()
        if case .countdown = phase { phase = .setup }
    }

    private func record() {
        phase = .recording
        elapsed = 0
        songStarted = nil
        readRoute()
        bleed = !headphones && !echoCancelled
        camera.record(to: Media.url("sing-\(UUID().uuidString).mov")) { [weak self] first in
            MainActor.assumeIsolated { self?.began(first) }
        }
        let t = Timer(timeInterval: 0.1, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.tick() }
        }
        // Common modes: keeps running while the lyrics are being scrolled.
        RunLoop.main.add(t, forMode: .common)
        ticker = t
    }

    private var hostNow: Double { CMClockGetTime(CMClockGetHostTimeClock()).seconds }

    /// The first frame is in: start the song a moment later, at a known clock time.
    private func began(_ first: Double) {
        guard phase == .recording else { return }
        firstFrame = first
        guard song != nil else { return }
        let at = hostNow + 0.35
        songStarted = at
        player.setRate(1, time: CMTime(seconds: songFrom, preferredTimescale: 600),
                       atHostTime: CMTime(seconds: at, preferredTimescale: 1_000_000))
    }

    private func tick() {
        guard phase == .recording else { return }
        if firstFrame > 0 { elapsed = max(hostNow - firstFrame, 0) }
        // Measure when the song really started, in case the player didn't hit the exact time.
        guard let base = player.currentItem?.timebase, base.rate > 0 else { return }
        let host = CMClockGetHostTimeClock()
        let now = CMClockGetTime(host)
        let at = CMSyncConvertTime(now, from: host, to: base).seconds
        if at > songFrom + 0.3 { songStarted = now.seconds - (at - songFrom) }
    }

    func stop() {
        guard phase == .recording else { return }
        tick()
        phase = .finishing
        ticker?.invalidate()
        player.pause()
        // Time to finish the file if this is because the app was left.
        let hold = UIApplication.shared.beginBackgroundTask()
        Task {
            defer { UIApplication.shared.endBackgroundTask(hold) }
            let done = await camera.finish()
            firstFrame = 0
            do {
                guard let done else { throw ClipError.noVideo("The recording") }
                let clip = try await Clip.load(fileName: done.url.lastPathComponent, name: song?.name ?? "Take")
                take = Take(clip: clip, song: songStarted == nil ? nil : song, firstFrame: done.firstFrame,
                            songStarted: songStarted ?? 0, songFrom: songFrom, bleed: bleed)
                camera.stop()
                playbackSession()
                phase = .review
            } catch {
                self.error = "That take didn't record. Try again."
                phase = .setup
            }
        }
    }

    /// Throws the take away and goes back to the camera with the same song.
    func retake() async {
        if let t = take { try? FileManager.default.removeItem(at: t.clip.url) }
        take = nil
        phase = .setup
        await startCamera()
    }
}

// MARK: - Caption choices

/// Sing's own caption settings: English and French to begin with, whatever the editor's defaults are.
enum SingCaptions {
    private static let key = "singCaptions"
    static var saved: CaptionSettings {
        get {
            if let d = UserDefaults.standard.data(forKey: key), let s = try? JSONDecoder().decode(CaptionSettings.self, from: d) { return s }
            var s = CaptionSettings.defaults
            if s.secondLanguage == nil {
                s.secondLanguage = CaptionSettings.supported(CaptionPhrases.same(s.language, "fr") ? "en-US" : "fr-FR")
            }
            return s
        }
        set { UserDefaults.standard.set(try? JSONEncoder().encode(newValue), forKey: key) }
    }
}

// MARK: - Screen

/// Film yourself singing to a song, then check the mix and send it to the editor.
struct SingView: View {
    let onDone: (SungTake) -> Void
    @StateObject private var model = SingModel()
    @Environment(\.dismiss) private var dismiss
    @AppStorage("singCountdown") private var countdown = 3
    @AppStorage("singAutoCaptions") private var autoCaptions = true
    @State private var captions = SingCaptions.saved
    @State private var lyrics = ""
    @State private var showLyrics = false
    @State private var showCaptions = false
    @State private var showPhotos = false
    @State private var showLibrary = false
    @State private var videoItem: PhotosPickerItem?

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()
            if let blocked = model.blocked {
                blockedView(blocked)
            } else if model.phase == .review, let take = model.take {
                TakeReview(take: take, lyrics: lyrics, captioned: autoCaptions) {
                    Task { await model.retake() }
                } onUse: { edit in
                    onDone(SungTake(name: take.song.map { "Sing · \($0.name)" } ?? "Sing", edit: edit,
                                    captions: autoCaptions ? captions : nil))
                    dismiss()
                }
            } else {
                cameraView
            }
        }
        .preferredColorScheme(.dark)
        .task { await model.open() }
        .onAppear { UIApplication.shared.isIdleTimerDisabled = true }
        .onDisappear {
            UIApplication.shared.isIdleTimerDisabled = false
            model.close()
        }
        .photosPicker(isPresented: $showPhotos, selection: $videoItem, matching: .videos, preferredItemEncoding: .current)
        .onChange(of: videoItem) { _, item in
            guard let item else { return }
            Task { await model.useSong(video: item); videoItem = nil }
        }
        .sheet(isPresented: $showLibrary) {
            LibraryPicker { item in
                showLibrary = false
                guard let item else { return }
                Task {
                    // Let the sheet close first, or an error alert wouldn't show.
                    try? await Task.sleep(nanoseconds: 600_000_000)
                    await model.useSong(library: item)
                }
            }
            .ignoresSafeArea()
        }
        .sheet(isPresented: $showLyrics) { LyricsSheet(lyrics: $lyrics) }
        .sheet(isPresented: $showCaptions) { SingCaptionsSheet(on: $autoCaptions, settings: $captions) }
        .onChange(of: captions) { _, new in SingCaptions.saved = new }
        .alert("Something went wrong", isPresented: Binding(get: { model.error != nil }, set: { if !$0 { model.error = nil } })) {
            Button("OK", role: .cancel) {}
        } message: { Text(model.error ?? "") }
    }

    private func openLibrary() {
        Task {
            let status = await withCheckedContinuation { (c: CheckedContinuation<MPMediaLibraryAuthorizationStatus, Never>) in
                MPMediaLibrary.requestAuthorization { c.resume(returning: $0) }
            }
            if status == .authorized { showLibrary = true }
            else { model.error = "VertVid isn't allowed to see your music. Turn on Media & Apple Music in Settings → VertVid." }
        }
    }

    private func blockedView(_ text: String) -> some View {
        VStack(spacing: 16) {
            Image(systemName: "video.slash").font(.largeTitle)
            Text(text).multilineTextAlignment(.center)
            Button("Open Settings") {
                if let u = URL(string: UIApplication.openSettingsURLString) { UIApplication.shared.open(u) }
            }
            .buttonStyle(.borderedProminent)
            Button("Close") { dismiss() }
        }
        .padding(32)
    }

    // MARK: Camera

    private var cameraView: some View {
        ZStack {
            CameraPreview(camera: model.camera).ignoresSafeArea()
            VStack(spacing: 12) {
                topBar
                if !lyrics.isEmpty { lyricsPanel }
                Spacer(minLength: 0)
                if model.phase == .setup { songPanel }
                bottomBar
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 8)
            if case let .countdown(n) = model.phase {
                Text("\(n)").font(.system(size: 130, weight: .bold, design: .rounded)).shadow(radius: 12)
                    .contentTransition(.numericText()).animation(.snappy, value: n)
                    .allowsHitTesting(false)
            }
            if model.loading || model.phase == .finishing {
                ProgressView().controlSize(.large).padding(24).background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 16))
            }
        }
    }

    private var topBar: some View {
        HStack {
            if model.phase == .setup {
                circle("xmark", "Close") { dismiss() }
                Spacer()
                circle("arrow.triangle.2.circlepath.camera", "Switch camera") { model.camera.flip() }
            } else {
                Spacer()
                Text(formatClock(model.elapsed)).font(.headline.monospacedDigit())
                    .padding(.horizontal, 14).padding(.vertical, 7)
                    .background(model.phase == .recording ? Color.red : Color.black.opacity(0.5), in: Capsule())
                Spacer()
            }
        }
        .frame(height: 44)
    }

    private func circle(_ icon: String, _ label: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: icon).font(.headline).frame(width: 44, height: 44).background(.ultraThinMaterial, in: Circle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(label)
    }

    /// Near the lens, so reading it still looks like looking at the camera. Scroll it by hand.
    private var lyricsPanel: some View {
        ScrollView {
            Text(lyrics).font(.title3.weight(.semibold)).multilineTextAlignment(.center)
                .frame(maxWidth: .infinity).padding(12)
        }
        .frame(maxHeight: 190)
        .background(.black.opacity(0.4), in: RoundedRectangle(cornerRadius: 14))
    }

    private var songPanel: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Menu {
                    Button { FilePicker.present(types: UTType.songFiles) { urls in Task { await model.useSong(file: urls[0]) } } } label: { Label("Song from Files", systemImage: "folder") }
                    Button { openLibrary() } label: { Label("From Music Library", systemImage: "music.note.list") }
                    Button { showPhotos = true } label: { Label("Sound from a Video", systemImage: "film") }
                    Button { model.use(.otherApp) } label: { Label("Playing in Another App", systemImage: "apps.iphone") }
                    Button { model.use(.none) } label: { Label("No Song", systemImage: "mic") }
                } label: {
                    Label(sourceName, systemImage: "music.note").font(.headline).lineLimit(1)
                    Image(systemName: "chevron.up.chevron.down").font(.caption)
                }
                .tint(.white)
                Spacer()
                if model.song != nil {
                    Button { model.toggleListening() } label: {
                        Image(systemName: model.listening ? "stop.fill" : "play.fill").frame(width: 36, height: 30)
                    }
                    .buttonStyle(.bordered)
                    .accessibilityLabel(model.listening ? "Stop" : "Listen from the start point")
                }
            }
            if let song = model.song {
                slider("Start at \(formatClock(model.songFrom))", $model.songFrom, 0...max(song.sourceDuration - 1, 0.1))
                slider("Volume", $model.monitor, 0...1)
            }
            Label(hint.text, systemImage: hint.icon).font(.footnote).foregroundStyle(.white.opacity(0.85))
        }
        .padding(14)
        .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 16))
    }

    private func slider(_ title: String, _ value: Binding<Double>, _ range: ClosedRange<Double>) -> some View {
        HStack {
            Text(title).font(.subheadline.monospacedDigit()).frame(width: 120, alignment: .leading)
            Slider(value: value, in: range)
        }
    }

    private var sourceName: String {
        switch model.source {
        case .none: return "Choose a Song"
        case let .song(s): return s.name
        case .otherApp: return "Playing in Another App"
        }
    }

    private var hint: (text: String, icon: String) {
        switch model.source {
        case .none:
            return ("Pick a song to sing along to, or record without one.", "info.circle")
        case .otherApp:
            return model.headphones
                ? ("With headphones on, only your voice is recorded. To get the song in the video too, play it from the speaker.", "exclamationmark.triangle")
                : ("Start the song in the other app, come back here and record. The mic picks it up from the speaker.", "speaker.wave.2")
        case .song:
            if model.headphones { return ("Headphones on: your voice is recorded clean, and the song is mixed in afterwards.", "headphones") }
            if model.echoCancelled { return ("The phone filters the speaker out of your recording. Headphones are still cleaner.", "speaker.wave.2") }
            return ("Put headphones on if you can. Otherwise the mic also records the song from the speaker.", "exclamationmark.triangle")
        }
    }

    private var bottomBar: some View {
        HStack {
            if model.phase == .setup {
                option("Lyrics", "text.quote", on: !lyrics.isEmpty) { showLyrics = true }
                Menu {
                    Picker("Countdown", selection: $countdown) {
                        Text("No countdown").tag(0)
                        ForEach([3, 5, 10], id: \.self) { Text("\($0) seconds").tag($0) }
                    }
                } label: { optionLabel(countdown == 0 ? "Timer off" : "\(countdown) s", "timer", on: countdown > 0) }
                .buttonStyle(.plain)
            }
            recordButton.frame(maxWidth: .infinity)
            if model.phase == .setup {
                option("Captions", "captions.bubble", on: autoCaptions) { showCaptions = true }
                // Keeps the record button in the middle.
                Color.clear.frame(width: 62, height: 1)
            }
        }
        .frame(height: 84)
    }

    private func option(_ title: String, _ icon: String, on: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) { optionLabel(title, icon, on: on) }.buttonStyle(.plain)
    }

    private func optionLabel(_ title: String, _ icon: String, on: Bool) -> some View {
        VStack(spacing: 4) {
            Image(systemName: icon).font(.title3)
            Text(title).font(.caption2).lineLimit(1)
        }
        .frame(width: 62, height: 50)
        .foregroundStyle(on ? Color.yellow : Color.white)
        .shadow(radius: 4)
        .contentShape(Rectangle())
    }

    private var recordButton: some View {
        Button {
            switch model.phase {
            case .setup: model.start(after: countdown)
            case .countdown: model.cancelCountdown()
            case .recording: model.stop()
            default: break
            }
        } label: {
            ZStack {
                Circle().strokeBorder(.white, lineWidth: 5).frame(width: 78, height: 78)
                RoundedRectangle(cornerRadius: model.phase == .setup ? 32 : 8).fill(.red)
                    .frame(width: model.phase == .setup ? 62 : 32, height: model.phase == .setup ? 62 : 32)
            }
            .animation(.snappy, value: model.phase == .setup)
        }
        .buttonStyle(.plain)
        .disabled(!model.ready || model.loading || model.phase == .finishing)
        .accessibilityLabel(model.phase == .setup ? "Record" : "Stop")
    }
}

// MARK: - Review

/// Hear the take with the song, set the levels and the timing, then keep it or sing it again.
private struct TakeReview: View {
    let take: Take
    let lyrics: String
    let captioned: Bool
    let onRetake: () -> Void
    let onUse: (EditSettings) -> Void
    @StateObject private var preview = PreviewModel()
    @State private var voice = 1.0
    @State private var song: Double
    @AppStorage("singNudge") private var nudge = 0.0
    @State private var confirmRetake = false
    @State private var voiceFX = VoiceFX.cover
    @State private var songFX = SongFX.cover
    @State private var panel = MixPanel.levels
    @State private var balancing = false
    @State private var balanced = false

    private enum MixPanel: String, CaseIterable { case levels = "Levels", voice = "Voice", song = "Song" }

    init(take: Take, lyrics: String, captioned: Bool, onRetake: @escaping () -> Void, onUse: @escaping (EditSettings) -> Void) {
        self.take = take; self.lyrics = lyrics; self.captioned = captioned; self.onRetake = onRetake; self.onUse = onUse
        // If the mic already has the song from the speaker, adding it again would sound doubled.
        _song = State(initialValue: take.bleed ? 0 : 0.6)
    }

    private var edit: EditSettings {
        take.edit(voice: voice, songLevel: song, nudge: nudge, lyrics: lyrics, voiceFX: voiceFX, songFX: songFX)
    }

    var body: some View {
        let edit = edit
        let canvas = edit.canvas(.source)
        let small = Canvas.preview(canvas, longSide: 1280)
        VStack(spacing: 12) {
            PlayerSurface(player: preview.player)
                .aspectRatio(small.w / small.h, contentMode: .fit)
                .clipShape(RoundedRectangle(cornerRadius: 12))
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .overlay { if let f = preview.failed { Text(f).font(.footnote).padding() } }
            HStack {
                Button { preview.togglePlay() } label: {
                    Image(systemName: preview.isPlaying ? "pause.fill" : "play.fill").font(.title2).frame(width: 44, height: 36)
                }
                .accessibilityLabel(preview.isPlaying ? "Pause" : "Play")
                Slider(value: Binding(get: { min(preview.time, preview.duration) }, set: { preview.pause(); preview.seek(to: $0, exact: false) }),
                       in: 0...max(preview.duration, 0.1))
                Text(formatClock(preview.time)).font(.footnote.monospacedDigit()).foregroundStyle(.secondary)
            }
            Picker("Mix", selection: $panel) {
                ForEach(take.song == nil ? [MixPanel.levels, .voice] : MixPanel.allCases, id: \.self) { Text($0.rawValue).tag($0) }
            }
            .pickerStyle(.segmented)
            Group {
                switch panel {
                case .levels: levels
                case .voice: VoiceFXControls(fx: $voiceFX) { await balance() }
                case .song:
                    SongFXControls(fx: $songFX)
                    Text(SongFXControls.vocalCutNote).font(.footnote).foregroundStyle(.secondary)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            HStack(spacing: 12) {
                Button { confirmRetake = true } label: { Text("Retake").frame(maxWidth: .infinity) }
                    .buttonStyle(.bordered)
                Button { preview.pause(); onUse(edit) } label: {
                    Text(captioned ? "Use and Caption" : "Use Take").frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent)
            }
            .controlSize(.large)
        }
        .padding()
        .task(id: PreviewKey(edit: edit, canvas: canvas, seek: .keep)) {
            try? await Task.sleep(nanoseconds: 200_000_000)
            guard !Task.isCancelled else { return }
            await preview.rebuild(edit, canvas: small, seek: .keep)
        }
        .task { await balance() }
        .onDisappear { preview.pause() }
        .confirmationDialog("Delete this take and sing again?", isPresented: $confirmRetake, titleVisibility: .visible) {
            Button("Delete and Retake", role: .destructive) { preview.pause(); onRetake() }
        }
    }

    @ViewBuilder private var levels: some View {
        level("Voice", $voice, 0...1, "\(Int((voice * 100).rounded()))%")
        if take.song != nil {
            level("Song", $song, 0...1, "\(Int((song * 100).rounded()))%")
            level("Song timing", $nudge, -0.4...0.4, nudge == 0 ? "0 ms" : String(format: "%+d ms", Int((nudge * 1000).rounded())), step: 0.01)
        }
        HStack {
            Button { Task { await balance() } } label: { Label("Balance", systemImage: "dial.medium") }
                .buttonStyle(.bordered).disabled(balancing)
            if balancing { ProgressView() }
        }
        Text(balanced && take.song != nil && !take.bleed
             ? "Balance sets your voice to a steady level and the song a little under it. If the song sounds late, move Song timing left. If it's early, move it right."
             : take.bleed
             ? "The mic already picked the song up from the speaker, so it starts at 0% here. Raise it if you want more of it."
             : "If the song sounds late, move Song timing left. If it's early, move it right. It's remembered for your next take.")
            .font(.footnote).foregroundStyle(.secondary)
    }

    /// Measures the voice and the song and sets their levels so the voice sits just on top.
    private func balance() async {
        guard !balancing else { return }
        balancing = true
        defer { balancing = false }
        let c = take.clip
        if let v = await MixLevels.measure(c.url, from: c.start, length: c.end - c.start) {
            voiceFX.gain = Loudness.voiceGain(level: v)
            voice = 1
        }
        if !take.bleed, let s = edit.audio.first, let l = await MixLevels.measure(s.url, from: s.sourceStart, length: s.length) {
            song = Loudness.songVolume(level: l)
        }
        balanced = true
    }

    private func level(_ title: String, _ value: Binding<Double>, _ range: ClosedRange<Double>, _ text: String, step: Double = 0.01) -> some View {
        HStack {
            Text(title).font(.subheadline).frame(width: 92, alignment: .leading)
            Slider(value: value, in: range, step: step)
            Text(text).font(.footnote.monospacedDigit()).foregroundStyle(.secondary).frame(width: 64, alignment: .trailing)
        }
    }
}

// MARK: - Sheets

/// The system's song picker. Calls back with nil when cancelled.
private struct LibraryPicker: UIViewControllerRepresentable {
    let onPick: (MPMediaItem?) -> Void

    func makeCoordinator() -> Coordinator { Coordinator(onPick: onPick) }

    func makeUIViewController(context: Context) -> MPMediaPickerController {
        let p = MPMediaPickerController(mediaTypes: .music)
        p.allowsPickingMultipleItems = false
        p.delegate = context.coordinator
        return p
    }

    func updateUIViewController(_ p: MPMediaPickerController, context: Context) {}

    final class Coordinator: NSObject, MPMediaPickerControllerDelegate {
        let onPick: (MPMediaItem?) -> Void
        init(onPick: @escaping (MPMediaItem?) -> Void) { self.onPick = onPick }
        func mediaPicker(_ picker: MPMediaPickerController, didPickMediaItems items: MPMediaItemCollection) { onPick(items.items.first) }
        func mediaPickerDidCancel(_ picker: MPMediaPickerController) { onPick(nil) }
    }
}

private struct LyricsSheet: View {
    @Binding var lyrics: String
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            TextEditor(text: $lyrics)
                .padding(.horizontal)
                .overlay(alignment: .topLeading) {
                    if lyrics.isEmpty {
                        Text("Paste or type the lyrics. They show near the camera while you sing, and the captions use these exact words.")
                            .foregroundStyle(.tertiary).padding(.horizontal, 21).padding(.top, 8).allowsHitTesting(false)
                    }
                }
                .navigationTitle("Lyrics")
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) { Button("Clear") { lyrics = "" }.disabled(lyrics.isEmpty) }
                    ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } }
                }
        }
    }
}

private struct SingCaptionsSheet: View {
    @Binding var on: Bool
    @Binding var settings: CaptionSettings
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    Toggle("Caption each take", isOn: $on)
                } footer: {
                    Text("Captions follow whichever of your two languages you're singing. Add a translated line to show another language underneath; lines already in it are translated into your other language instead.")
                }
                if on { CaptionOptionSections(settings: $settings) }
            }
            .navigationTitle("Captions")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } } }
        }
    }
}
