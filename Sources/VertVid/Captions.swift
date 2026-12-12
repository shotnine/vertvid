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
    case notAllowed, unavailable, noSound, noSpeech, modelDownload
    var errorDescription: String? {
        switch self {
        case .notAllowed: return "VertVid isn't allowed to use speech recognition. Turn it on in Settings → VertVid."
        case .unavailable: return "Speech recognition isn't available for this language right now. Check your internet connection or pick another language."
        case .noSound: return "This project has no sound to caption. Check that the original sound is on and the clips aren't muted."
        case .noSpeech: return "No speech was found in the video."
        case .modelDownload: return "The speech model for this language couldn't be downloaded. Connect to the internet and try again (it's only needed once)."
        }
    }
}

enum Captioner {
    /// Pieces short enough for the older speech recognizer (it stops after about a minute).
    static let chunk = 50.0
    /// The older recognizer's pieces overlap by this much, so a word on a cut is heard whole once.
    static let overlap = 2.0

    /// Status text while working ("Listening…", "Downloading the speech model…").
    typealias Progress = @MainActor (Double, String) -> Void

    static func transcribe(_ edit: EditSettings, locale: Locale, progress: @escaping Progress) async throws -> [SpokenWord] {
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
        if #available(iOS 26, *), let modern = await ModernCaptioner.locale(for: locale) {
            // Apple's newer on-device speech model: far better with accents, noise and fast speech,
            // and it hears the whole video at once (no cuts mid-sentence).
            await progress(0, "Preparing the sound…")
            let url = dir.appendingPathComponent("all.m4a")
            try await exportAudio(composed, from: 0, to: total, url: url)
            words = try await ModernCaptioner.transcribe(url, locale: modern, total: total, progress: progress)
        } else {
            words = try await legacyTranscribe(composed, total: total, locale: locale, dir: dir, progress: progress)
        }
        guard !words.isEmpty else { throw CaptionError.noSpeech }
        return words
    }

    /// iOS 17–25 (or a language the newer model lacks): SFSpeechRecognizer on overlapping pieces.
    private static func legacyTranscribe(_ composed: Composed, total: Double, locale: Locale, dir: URL,
                                         progress: @escaping Progress) async throws -> [SpokenWord] {
        let status = await withCheckedContinuation { c in SFSpeechRecognizer.requestAuthorization { c.resume(returning: $0) } }
        guard status == .authorized else { throw CaptionError.notAllowed }
        guard let recognizer = SFSpeechRecognizer(locale: locale), recognizer.isAvailable else { throw CaptionError.unavailable }

        var words: [SpokenWord] = []
        var from = 0.0
        var n = 0
        while from < total - 0.05 {
            try Task.checkCancellation()
            // Each piece starts `overlap` early. Words are kept by where they start: the earlier piece
            // keeps those before the midpoint of the overlap, this one the rest.
            let start = max(0, from - overlap)
            let to = min(from + chunk, total)
            let keepFrom = n == 0 ? 0 : from - overlap / 2
            let keepTo = to >= total ? Double.infinity : to - overlap / 2
            let url = dir.appendingPathComponent("part\(n).m4a")
            try await exportAudio(composed, from: start, to: to, url: url)
            words += try await recognize(url, recognizer: recognizer)
                .map { SpokenWord(text: $0.text, start: $0.start + start, end: $0.end + start) }
                .filter { $0.start >= keepFrom && $0.start < keepTo }
            n += 1
            from = to
            await progress(from / total, "Listening…")
        }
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

// MARK: - iOS 26 speech model

@available(iOS 26, *)
enum ModernCaptioner {
    /// The newer model's version of this language, or nil if it doesn't have it (or the phone can't run it).
    static func locale(for locale: Locale) async -> Locale? {
        guard SpeechTranscriber.isAvailable else { return nil }
        return await SpeechTranscriber.supportedLocale(equivalentTo: locale)
    }

    static func transcribe(_ url: URL, locale: Locale, total: Double, progress: @escaping Captioner.Progress) async throws -> [SpokenWord] {
        let transcriber = SpeechTranscriber(locale: locale, transcriptionOptions: [], reportingOptions: [],
                                            attributeOptions: [.audioTimeRange])
        // The model for a language is downloaded once, then works offline.
        if let request = try await AssetInventory.assetInstallationRequest(supporting: [transcriber]) {
            await progress(0, "Downloading the speech model…")
            do { try await request.downloadAndInstall() } catch { throw CaptionError.modelDownload }
        }
        try Task.checkCancellation()
        await progress(0, "Listening…")

        let analyzer = SpeechAnalyzer(modules: [transcriber])
        let file = try AVAudioFile(forReading: url)
        let collect = Task { () throws -> [SpokenWord] in
            var words: [SpokenWord] = []
            for try await result in transcriber.results {
                words += Self.words(in: result.text)
                let done = result.range.end.seconds
                if done.isFinite, total > 0 { await progress(min(done / total, 1), "Listening…") }
            }
            return words
        }
        do {
            if let last = try await analyzer.analyzeSequence(from: file) {
                try await analyzer.finalizeAndFinish(through: last)
            } else {
                await analyzer.cancelAndFinishNow()
            }
        } catch {
            collect.cancel()
            await analyzer.cancelAndFinishNow()
            throw error
        }
        return try await withTaskCancellationHandler {
            try await collect.value
        } onCancel: {
            collect.cancel()
        }
    }

    /// Words with their times from a result's text. A piece without its own time (punctuation)
    /// joins the word before it; a timed piece holding several words shares its time between them.
    static func words(in text: AttributedString) -> [SpokenWord] {
        var out: [SpokenWord] = []
        for run in text.runs {
            let piece = String(text[run.range].characters)
            let parts = piece.split(whereSeparator: \.isWhitespace).map(String.init)
            guard !parts.isEmpty else { continue }
            guard let r = run.audioTimeRange, r.start.seconds.isFinite, r.end.seconds.isFinite else {
                if !out.isEmpty {
                    let last = out.removeLast()
                    let glue = piece.first?.isWhitespace == true ? " " : ""
                    out.append(SpokenWord(text: last.text + glue + parts.joined(separator: " "), start: last.start, end: last.end))
                }
                continue
            }
            let start = r.start.seconds, end = max(r.end.seconds, start)
            let step = (end - start) / Double(parts.count)
            for (i, p) in parts.enumerated() {
                out.append(SpokenWord(text: p, start: start + step * Double(i), end: start + step * Double(i + 1)))
            }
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
    @State private var progressText = "Listening…"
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
                        ProgressView(value: progress) { Text("\(progressText) \(Int(progress * 100))%") }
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
                let words = try await Captioner.transcribe(edit, locale: Locale(identifier: settings.language)) { p, text in
                    progress = p
                    progressText = text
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
