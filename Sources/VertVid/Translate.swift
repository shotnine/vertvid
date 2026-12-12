import NaturalLanguage
import SwiftUI
import Translation
import VertVidCore

enum TranslateError: LocalizedError {
    case needsNewerPhone, unsupported(String, String)
    var errorDescription: String? {
        switch self {
        case .needsNewerPhone: return "Translating captions needs iOS 18 or later."
        case let .unsupported(a, b): return "This phone can't translate \(languageName(a)) into \(languageName(b)). Your captions were kept."
        }
    }
}

func languageName(_ id: String) -> String { Locale.current.localizedString(forIdentifier: id) ?? id }

// MARK: - Apple's translator

/// Apple only hands out a translation session through a view, so this passes texts to `TranslationHost`
/// (which must be on screen) and waits for the answers.
@MainActor
final class Translator: ObservableObject {
    struct Job { let id = UUID(); let texts: [String]; let from: String; let to: String }
    @Published private(set) var job: Job?
    private var waiting: CheckedContinuation<[String], Error>?

    func translate(_ texts: [String], from: String, to: String) async throws -> [String] {
        let new = Job(texts: texts, from: from, to: to)
        return try await withTaskCancellationHandler {
            try Task.checkCancellation()
            return try await withCheckedThrowingContinuation { c in
                waiting = c
                job = new
            }
        } onCancel: {
            Task { @MainActor in self.finish(new.id, .failure(CancellationError())) }
        }
    }

    /// Answers the job, unless it was already answered or cancelled.
    func finish(_ id: UUID, _ result: Result<[String], Error>) {
        guard job?.id == id, let w = waiting else { return }
        job = nil
        waiting = nil
        w.resume(with: result)
    }
}

/// Put on the view that translates.
struct TranslationHost: ViewModifier {
    @ObservedObject var translator: Translator

    func body(content: Content) -> some View {
        if #available(iOS 18, *) {
            content.modifier(SessionHost(translator: translator))
        } else {
            content
        }
    }
}

@available(iOS 18, *)
private struct SessionHost: ViewModifier {
    @ObservedObject var translator: Translator
    @State private var config: TranslationSession.Configuration?

    func body(content: Content) -> some View {
        content
            .onChange(of: translator.job?.id) {
                config = translator.job.map {
                    .init(source: Locale.Language(identifier: $0.from), target: Locale.Language(identifier: $0.to))
                }
            }
            .translationTask(config) { session in
                guard let job = await translator.job else { return }
                do {
                    // Offers to download the languages the first time.
                    let requests = job.texts.enumerated().map {
                        TranslationSession.Request(sourceText: $1, clientIdentifier: String($0))
                    }
                    var out = [String](repeating: "", count: job.texts.count)
                    for r in try await session.translations(from: requests) {
                        if let i = r.clientIdentifier.flatMap(Int.init), out.indices.contains(i) { out[i] = r.targetText }
                    }
                    await translator.finish(job.id, .success(out))
                } catch {
                    await translator.finish(job.id, .failure(error))
                }
            }
    }
}

// MARK: - Captions

enum CaptionTranslator {
    /// Translates phrases into the chosen language (see `CaptionPhrases.target`). Phrases that need no
    /// translation are left out.
    @MainActor
    static func translate(_ phrases: [TimedLine], settings: CaptionSettings, with translator: Translator,
                          progress: (Double) -> Void) async throws -> [TimedLine] {
        guard let chosen = settings.translateTo else { return [] }
        guard #available(iOS 18, *) else { throw TranslateError.needsNewerPhone }
        let sung = settings.sung

        // One batch for each pair of languages.
        var batches: [(from: String, to: String, items: [Int])] = []
        for (i, p) in phrases.enumerated() {
            let from = language(of: p.text, among: sung)
            guard let target = CaptionPhrases.target(phrase: from, chosen: chosen, sung: sung) else { continue }
            let a = CaptionPhrases.same(from, "zh") ? from : CaptionPhrases.code(from)
            // A sung language used as the target has a speech region ("fr_CA") the translator may not know.
            let b = target == chosen || CaptionPhrases.same(target, "zh") ? target : CaptionPhrases.code(target)
            if let k = batches.firstIndex(where: { $0.from == a && $0.to == b }) { batches[k].items.append(i) }
            else { batches.append((a, b, [i])) }
        }

        var out: [TimedLine] = []
        for (n, b) in batches.enumerated() {
            let status = await LanguageAvailability().status(from: Locale.Language(identifier: b.from), to: Locale.Language(identifier: b.to))
            if status == .unsupported { throw TranslateError.unsupported(b.from, b.to) }
            let texts = try await translator.translate(b.items.map { phrases[$0].text }, from: b.from, to: b.to)
            for (i, t) in zip(b.items, texts) where !t.isEmpty {
                out.append(TimedLine(text: t, start: phrases[i].start, end: phrases[i].end))
            }
            progress(Double(n + 1) / Double(batches.count))
        }
        return out.sorted { $0.start < $1.start }
    }

    /// Which of the sung languages a phrase is in.
    static func language(of text: String, among sung: [String]) -> String {
        guard sung.count > 1 else { return sung.first ?? "en" }
        let r = NLLanguageRecognizer()
        r.processString(text)
        let odds = r.languageHypotheses(withMaximum: 20)
        func score(_ id: String) -> Double {
            odds.filter { CaptionPhrases.same($0.key.rawValue, id) }.map(\.value).max() ?? 0
        }
        return sung.max { score($0) < score($1) } ?? sung[0]
    }
}

extension Project {
    var hasTranslation: Bool { edit.texts.contains { $0.translation } }

    /// The captions as whole phrases, following the lyric lines if there are any.
    func captionPhrases() -> [TimedLine] {
        CaptionPhrases.group(edit.texts.filter { $0.caption && !$0.translation }
                                .map { TimedLine(text: $0.text, start: $0.start, end: $0.end) },
                             script: edit.captionScript.components(separatedBy: .newlines))
    }

    func removeTranslations() {
        if case let .text(id)? = selection, edit.texts.contains(where: { $0.id == id && $0.translation }) { selection = nil }
        edit.texts.removeAll { $0.translation }
    }

    /// Replaces the translated lines. Each takes its look from the caption above it, a bit smaller.
    func setTranslations(_ lines: [TimedLine]) {
        removeTranslations()
        let originals = edit.texts.filter(\.caption)
        let lane = min((originals.map(\.lane).max() ?? -1) + 1, TimelineStrip.maxLanes - 1)
        var new: [TextItem] = []
        for l in lines {
            guard let over = originals.first(where: { $0.start < l.end && $0.end > l.start }) else { continue }
            var t = over
            t.id = UUID()
            t.text = l.text
            t.translation = true
            t.start = l.start
            t.length = max(l.end - l.start, 0.2)
            t.lane = lane
            new.append(t)
        }
        edit.texts += new
        placeTranslations()
    }

    /// Puts each translated line right under the captions it goes with, moving everything up if it
    /// would run off the bottom.
    func placeTranslations() {
        guard hasTranslation else { return }
        var texts = edit.texts
        let canvas = edit.canvas(.source)
        let originals = texts.filter { $0.caption && !$0.translation }
        var heights: [String: Double] = [:]
        func height(_ t: TextItem) -> Double {
            let key = t.styleKey
            if let h = heights[key] { return h * t.scale }
            let h = TextRenderer.size(t, canvas: canvas).height / canvas.h
            heights[key] = h
            return h * t.scale
        }
        var overflow = 0.0
        for i in texts.indices where texts[i].translation {
            let above = originals.filter { $0.start < texts[i].end - 0.01 && $0.end > texts[i].start + 0.01 }
            guard let look = above.first else { continue }
            var t = look
            t.id = texts[i].id
            t.text = texts[i].text
            t.start = texts[i].start
            t.length = texts[i].length
            t.lane = texts[i].lane
            t.translation = true
            t.size = look.size * 0.72
            t.animIn = .none
            t.animOut = .none
            let bottom = above.map { $0.centerY + height($0) / 2 }.max() ?? 0.5
            t.centerY = bottom + height(t) / 2
            overflow = max(overflow, t.centerY + height(t) / 2 - 0.97)
            texts[i] = t
        }
        if overflow > 0 {
            for i in texts.indices where texts[i].caption { texts[i].centerY -= overflow }
        }
        edit.texts = texts
    }
}

// MARK: - Picker

/// "Translate to": none, or any language the phone can translate into.
struct TranslationPicker: View {
    @Binding var selection: String?
    @State private var languages: [String] = []

    var body: some View {
        if #available(iOS 18, *) {
            Picker("Translated line", selection: $selection) {
                Text("None").tag(String?.none)
                ForEach(options, id: \.self) { Text(languageName($0)).tag(Optional($0)) }
            }
            .task {
                let all = await LanguageAvailability().supportedLanguages.map(\.minimalIdentifier)
                languages = Array(Set(all)).sorted { languageName($0) < languageName($1) }
            }
        } else {
            LabeledContent("Translated line", value: "Needs iOS 18")
        }
    }

    /// Always includes the current choice, so the picker can show it while the list loads.
    private var options: [String] {
        guard let s = selection, !languages.contains(s) else { return languages }
        return [s] + languages
    }
}
