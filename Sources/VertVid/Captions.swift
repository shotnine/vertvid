import AVFoundation
import Speech
import SwiftUI
import VertVidCore

// MARK: - Presets

enum CaptionPosition: String, CaseIterable, Identifiable, Codable {
    case top, middle, lowerThird, bottom
    var id: String { rawValue }
    var label: String {
        switch self {
        case .top: return "Top"
        case .middle: return "Middle"
        case .lowerThird: return "Lower third"
        case .bottom: return "Bottom"
        }
    }
    var icon: String {
        switch self {
        case .top: return "rectangle.tophalf.inset.filled"
        case .middle: return "rectangle.center.inset.filled"
        case .lowerThird: return "rectangle.bottomthird.inset.filled"
        case .bottom: return "rectangle.bottomhalf.inset.filled"
        }
    }
    var centerY: Double {
        switch self {
        case .top: return 0.14
        case .middle: return 0.5
        case .lowerThird: return 0.7
        case .bottom: return 0.86
        }
    }
}

enum CaptionStyle: String, CaseIterable, Identifiable, Codable {
    case classic, boxed, bold, karaoke, minimal, typewriter
    var id: String { rawValue }
    var label: String {
        switch self {
        case .classic: return "Classic"
        case .boxed: return "Boxed"
        case .bold: return "Bold yellow"
        case .karaoke: return "Pop"
        case .minimal: return "Minimal"
        case .typewriter: return "Typewriter"
        }
    }

    /// Applies the look (not the text, time or position).
    func apply(to t: inout TextItem, size: Double) {
        t.size = size
        t.scale = 1
        t.rotation = 0
        t.align = .center
        t.glow = false
        t.boxColor = .black
        t.animIn = .none
        t.animOut = .none
        switch self {
        case .classic:
            t.font = .bold; t.color = .white; t.background = .none; t.outline = true; t.shadow = true
        case .boxed:
            t.font = .rounded; t.color = .white; t.background = .soft; t.outline = false; t.shadow = false
        case .bold:
            t.font = .heavy; t.color = RGBA(r: 1, g: 0.86, b: 0.1); t.background = .none; t.outline = true; t.shadow = true
        case .karaoke:
            t.font = .heavy; t.color = .white; t.background = .solid
            t.boxColor = RGBA(r: 0.93, g: 0.22, b: 0.45); t.outline = false; t.shadow = false; t.animIn = .pop
        case .minimal:
            t.font = .classic; t.color = .white; t.background = .none; t.outline = false; t.shadow = true
        case .typewriter:
            t.font = .typewriter; t.color = .black; t.background = .solid; t.boxColor = .white; t.outline = false; t.shadow = false
        }
    }
}

struct CaptionSettings: Codable, Equatable {
    var position: CaptionPosition = .lowerThird
    var style: CaptionStyle = .classic
    var size = 58.0
    var maxWords = 5
    var language = Locale.current.identifier
}

// MARK: - Speech to captions

struct SpokenWord { let text: String; let start: Double; let end: Double }

enum CaptionError: LocalizedError {
    case notAllowed, unavailable, noSound, noSpeech
    var errorDescription: String? {
        switch self {
        case .notAllowed: return "VertVid isn't allowed to use speech recognition. Turn it on in Settings → VertVid."
        case .unavailable: return "Speech recognition isn't available for this language right now. Check your internet connection or pick another language."
        case .noSound: return "This project has no sound to caption. Check that the original sound is on and the clips aren't muted."
        case .noSpeech: return "No speech was found in the video."
        }
    }
}

enum Captioner {
    /// Pieces short enough for the speech recognizer.
    static let chunk = 50.0

    static func transcribe(_ edit: EditSettings, locale: Locale, progress: @escaping @MainActor (Double) -> Void) async throws -> [SpokenWord] {
        let status = await withCheckedContinuation { c in SFSpeechRecognizer.requestAuthorization { c.resume(returning: $0) } }
        guard status == .authorized else { throw CaptionError.notAllowed }
        guard let recognizer = SFSpeechRecognizer(locale: locale), recognizer.isAvailable else { throw CaptionError.unavailable }

        // Speech only: leave out music.
        var e = edit
        e.audio.removeAll { $0.kind == .music }
        e.silentAudio = false
        let composed = try await Composer.build(e, canvas: e.canvas(.source), frameRate: 30)
        guard !(try await composed.composition.loadTracks(withMediaType: .audio)).isEmpty else { throw CaptionError.noSound }

        let total = composed.duration.seconds
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("Captions", isDirectory: true)
        try? FileManager.default.removeItem(at: dir)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        var words: [SpokenWord] = []
        var from = 0.0
        var n = 0
        while from < total - 0.05 {
            try Task.checkCancellation()
            let to = min(from + chunk, total)
            let url = dir.appendingPathComponent("part\(n).m4a")
            try await exportAudio(composed, from: from, to: to, url: url)
            words += try await recognize(url, recognizer: recognizer).map {
                SpokenWord(text: $0.text, start: $0.start + from, end: $0.end + from)
            }
            n += 1
            from = to
            await progress(from / total)
        }
        guard !words.isEmpty else { throw CaptionError.noSpeech }
        return words
    }

    private static func exportAudio(_ composed: Composed, from: Double, to: Double, url: URL) async throws {
        guard let s = AVAssetExportSession(asset: composed.composition, presetName: AVAssetExportPresetAppleM4A) else {
            throw CaptionError.noSound
        }
        s.outputURL = url
        s.outputFileType = .m4a
        s.audioMix = composed.audioMix
        s.timeRange = CMTimeRange(start: CMTime(seconds: from, preferredTimescale: 600),
                                  end: CMTime(seconds: to, preferredTimescale: 600))
        await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in s.exportAsynchronously { c.resume() } }
        if s.status != .completed { throw s.error ?? CaptionError.noSound }
    }

    private static func recognize(_ url: URL, recognizer: SFSpeechRecognizer) async throws -> [SpokenWord] {
        let request = SFSpeechURLRecognitionRequest(url: url)
        request.shouldReportPartialResults = false
        request.addsPunctuation = true
        request.taskHint = .dictation
        if recognizer.supportsOnDeviceRecognition { request.requiresOnDeviceRecognition = true }
        return try await withCheckedThrowingContinuation { c in
            var done = false
            recognizer.recognitionTask(with: request) { result, error in
                guard !done else { return }
                if let result, result.isFinal {
                    done = true
                    c.resume(returning: result.bestTranscription.segments.map {
                        SpokenWord(text: $0.substring, start: $0.timestamp, end: $0.timestamp + $0.duration)
                    })
                } else if let error {
                    done = true
                    // "No speech detected" just means a quiet stretch.
                    let ns = error as NSError
                    if ns.domain == "kAFAssistantErrorDomain", [1110, 203].contains(ns.code) { c.resume(returning: []) }
                    else { c.resume(throwing: error) }
                }
            }
        }
    }

    /// Groups words into short captions: a new one after `maxWords`, a pause, the end of a sentence, or 3 seconds.
    static func group(_ words: [SpokenWord], maxWords: Int) -> [(text: String, start: Double, end: Double)] {
        var out: [(text: String, start: Double, end: Double)] = []
        var cur: [SpokenWord] = []
        func flush() {
            guard let f = cur.first, let l = cur.last else { return }
            out.append((cur.map(\.text).joined(separator: " "), f.start, l.end))
            cur = []
        }
        for w in words {
            if let f = cur.first, let l = cur.last {
                let sentenceEnd = l.text.last.map { ".?!".contains($0) } ?? false
                if cur.count >= maxWords || w.start - l.end > 0.7 || sentenceEnd || w.end - f.start > 3 { flush() }
            }
            cur.append(w)
        }
        flush()
        // Keep each caption up a little longer, but never over the next one.
        for i in out.indices {
            let next = i + 1 < out.count ? out[i + 1].start : .infinity
            out[i].end = min(max(out[i].end + 0.35, out[i].start + 0.6), next)
        }
        return out
    }
}

extension Project {
    var hasCaptions: Bool { edit.texts.contains { $0.caption } }

    /// Replaces any auto captions with new ones.
    func setCaptions(_ lines: [(text: String, start: Double, end: Double)], settings: CaptionSettings) {
        edit.texts.removeAll { $0.caption }
        let lane = (edit.texts.map(\.lane).max() ?? -1) + 1
        let total = edit.totalDuration
        for l in lines where l.start < total {
            var t = TextItem()
            t.text = l.text
            t.caption = true
            t.start = l.start
            t.length = max(min(l.end, total) - l.start, 0.2)
            t.lane = min(lane, TimelineStrip.maxLanes - 1)
            t.centerX = 0.5
            t.centerY = settings.position.centerY
            settings.style.apply(to: &t, size: settings.size)
            edit.texts.append(t)
        }
    }

    /// Changes the look and position of existing auto captions.
    func restyleCaptions(_ settings: CaptionSettings) {
        for i in edit.texts.indices where edit.texts[i].caption {
            edit.texts[i].centerX = 0.5
            edit.texts[i].centerY = settings.position.centerY
            settings.style.apply(to: &edit.texts[i], size: settings.size)
        }
    }

    func removeCaptions() {
        if case let .text(id)? = selection, edit.texts.contains(where: { $0.id == id && $0.caption }) { selection = nil }
        edit.texts.removeAll { $0.caption }
    }
}

// MARK: - Sheet

struct CaptionsSheet: View {
    @ObservedObject var project: Project
    @Environment(\.dismiss) private var dismiss
    @AppStorage("captionSettings") private var stored = Data()
    @State private var settings = CaptionSettings()
    @State private var progress: Double?
    @State private var error: String?
    @State private var task: Task<Void, Never>?

    private static let languages: [String] = {
        SFSpeechRecognizer.supportedLocales().map(\.identifier).sorted {
            (Locale.current.localizedString(forIdentifier: $0) ?? $0) < (Locale.current.localizedString(forIdentifier: $1) ?? $1)
        }
    }()

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    stylePreview
                        .listRowInsets(EdgeInsets())
                }
                Section("Position") {
                    HStack(spacing: 8) {
                        ForEach(CaptionPosition.allCases) { p in
                            Button { settings.position = p } label: {
                                VStack(spacing: 4) {
                                    Image(systemName: p.icon).font(.title3)
                                    Text(p.label).font(.caption2)
                                }
                                .frame(maxWidth: .infinity, minHeight: 50)
                                .background(settings.position == p ? Color.accentColor.opacity(0.2) : Color(.tertiarySystemFill),
                                            in: RoundedRectangle(cornerRadius: 10))
                                .foregroundStyle(settings.position == p ? Color.accentColor : Color.primary)
                            }
                            .buttonStyle(.plain)
                        }
                    }
                }
                Section("Style") {
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 8) {
                            ForEach(CaptionStyle.allCases) { s in
                                Button { settings.style = s } label: {
                                    Text(s.label).font(.subheadline.weight(.semibold))
                                        .padding(.horizontal, 12).padding(.vertical, 8)
                                        .background(settings.style == s ? Color.accentColor : Color(.tertiarySystemFill), in: Capsule())
                                        .foregroundStyle(settings.style == s ? Color.white : Color.primary)
                                }
                                .buttonStyle(.plain)
                            }
                        }
                    }
                    HStack {
                        Text("Size")
                        Slider(value: $settings.size, in: 30...110)
                    }
                    Stepper("Up to \(settings.maxWords) words at a time", value: $settings.maxWords, in: 1...12)
                    Picker("Language", selection: $settings.language) {
                        ForEach(Self.languages, id: \.self) { id in
                            Text(Locale.current.localizedString(forIdentifier: id) ?? id).tag(id)
                        }
                    }
                }
                .disabled(progress != nil)

                Section {
                    if let progress {
                        ProgressView(value: progress) { Text("Listening… \(Int(progress * 100))%") }
                        Button("Cancel", role: .destructive) { task?.cancel() }
                    } else {
                        Button { generate() } label: {
                            Label(project.hasCaptions ? "Redo Captions" : "Make Captions", systemImage: "captions.bubble")
                                .frame(maxWidth: .infinity)
                        }
                        if project.hasCaptions {
                            Button { project.restyleCaptions(settings); save(); dismiss() } label: {
                                Label("Apply Style to Captions", systemImage: "paintbrush")
                            }
                            Button(role: .destructive) { project.removeCaptions(); dismiss() } label: {
                                Label("Remove Captions", systemImage: "trash")
                            }
                        }
                    }
                    if let error { Text(error).foregroundStyle(.red).font(.footnote) }
                } footer: {
                    Text("Captions are made from the speech in your clips and voiceovers (music is left out). Each caption is a normal text item: tap it on the timeline to fix a word or move it.")
                }
            }
            .navigationTitle("Auto Captions")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Close") { task?.cancel(); dismiss() } }
            }
            .interactiveDismissDisabled(progress != nil)
            .onAppear {
                if let s = try? JSONDecoder().decode(CaptionSettings.self, from: stored) { settings = s }
                if !Self.languages.contains(settings.language) {
                    settings.language = Self.languages.first { $0.hasPrefix(Locale.current.language.languageCode?.identifier ?? "en") }
                        ?? Self.languages.first ?? "en-US"
                }
            }
        }
    }

    private var stylePreview: some View {
        var t = TextItem()
        t.text = "This is how your captions look"
        settings.style.apply(to: &t, size: settings.size)
        let canvas = project.edit.canvas(.source)
        let img = TextRenderer.image(t, canvas: canvas)
        return ZStack {
            LinearGradient(colors: [.gray.opacity(0.7), .black.opacity(0.85)], startPoint: .top, endPoint: .bottom)
            GeometryReader { g in
                if let img {
                    // Shown at the size it has on a video as wide as this preview.
                    let w = Double(img.width) / canvas.w * g.size.width
                    Image(decorative: img, scale: 1)
                        .resizable().scaledToFit()
                        .frame(width: min(w, g.size.width * 0.95))
                        .position(x: g.size.width / 2, y: g.size.height * settings.position.centerY)
                }
            }
        }
        .frame(height: 170)
    }

    private func save() { stored = (try? JSONEncoder().encode(settings)) ?? Data() }

    private func generate() {
        error = nil
        progress = 0
        save()
        let edit = project.edit, settings = settings
        task = Task { @MainActor in
            defer { progress = nil }
            do {
                let words = try await Captioner.transcribe(edit, locale: Locale(identifier: settings.language)) { p in
                    progress = p
                }
                project.setCaptions(Captioner.group(words, maxWords: settings.maxWords), settings: settings)
                dismiss()
            } catch is CancellationError {
            } catch {
                if !Task.isCancelled { self.error = error.localizedDescription }
            }
        }
    }
}
