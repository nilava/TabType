import Foundation
import TabTypeKit

/// The suggestion engine: llama.cpp + the confidence-scored decoder. Its output is
/// the exact text to insert (the typed partial word is already healed and spacing
/// resolved).
@MainActor
final class LlamaEngine {
    let displayName = "Local model"
    let models: LlamaModelManager

    /// The most recent shown-or-gated result, for the word picker's alternatives.
    private var storedResult: TabTypeKit.CompletionResult?
    private var resultPrivacyRevision: UUID?
    var lastResult: TabTypeKit.CompletionResult? {
        resultPrivacyRevision == AppSettings.shared.privacyRevision ? storedResult : nil
    }

    /// Recent results by exact prompt + options: re-typing, deleting back, or a
    /// repeat request for unchanged input is answered without running the model.
    private var recent: [String: (result: TabTypeKit.CompletionResult, at: Date)] = [:]
    private var recentOrder: [String] = []
    private static let recentCapacity = 200
    private static let recentLifetime: TimeInterval = 30

    init(models: LlamaModelManager = .shared) {
        self.models = models
    }

    var isReady: Bool { models.isLoaded }

    func cancelInFlight() { _ = models.inference.beginRequest() }

    /// Return candidates with their own request. An unrelated lookahead must
    /// never supply runner-up words for the current caret.
    struct Prediction {
        let text: String?
        let words: [String]
        let suitableForPause: Bool
    }

    func complete(_ request: CompletionRequest) async -> String? {
        await predict(request)?.text
    }

    func predict(_ request: CompletionRequest) async -> Prediction? {
        let revision = AppSettings.shared.privacyRevision
        guard let template = models.template, var options = models.decoderOptions else { return nil }
        let text = PromptAssembler(template: template, situationHeader: true).assemble(context(for: request))

        // Warm-ups only prefill the prompt into the cache.
        if request.warmUpOnly {
            try? await models.inference.warmUp(text)
            return nil
        }

        options.maxWords = max(1, request.maxWords)
        // What the author wrote after these words before, if they opted in.
        var hintSupport = 0
        if AppSafetyPolicy.writingEnabled,
           AppSettings.shared.collectTypingHistory && request.learnsFromWriting,
           let hint = PersonalIndex.shared.hint(after: request.beforeCursor) {
            options.hint = Array(hint.text.utf8)
            options.hintBonus = AppSettings.shared.personalization.bonus
            hintSupport = hint.support
        }
        let cacheKey = "\(models.loadedID ?? "")|\(options.maxWords)|\(options.showThreshold)|\(String(decoding: options.hint, as: UTF8.self))|\(text)"
        let start = Date()
        let result: TabTypeKit.CompletionResult
        let cached: Bool
        if let hit = recent[cacheKey], Date().timeIntervalSince(hit.at) < Self.recentLifetime {
            _ = models.inference.beginRequest()   // still supersedes older work
            result = hit.result
            cached = true
        } else {
            let id = models.inference.beginRequest()
            guard let fresh = try? await models.inference.complete(text, options: options, requestID: id) else {
                return nil   // superseded by a newer keystroke, or not loaded
            }
            guard AppSettings.shared.privacyRevision == revision else { return nil }
            result = fresh
            cached = false
            remember(fresh, key: cacheKey)
        }
        if !request.speculative {
            storedResult = result
            resultPrivacyRevision = revision
        }
        let ms = Int(Date().timeIntervalSince(start) * 1000)
        // Measured on the author's own writing (867 cases from their real typing):
        // finishing a half-typed word is right far more often than guessing the
        // next one (53–65% vs 21–32% when shown), so mid-word gets the low bar
        // (×0.4 → 0.08) and a word boundary the higher one (×0.75 → 0.15). Versus
        // 0.10 / 0.15: same characters saved, fewer wrong ghosts on both their
        // writing (42.0 → 37.4%) and seed-v1 (30.7 → 28.6%).
        let midWord = request.beforeCursor.last.map { $0.isLetter || $0.isNumber } ?? false
        var threshold = options.showThreshold * (midWord ? 0.4 : 0.75)
        // A phrase the author has used repeatedly earns a lower bar still (eval:
        // +13% accepted characters on a repeat-writer set).
        if result.followsHint && hintSupport >= 2 { threshold *= AppSettings.shared.personalization.repeatedPhraseBar }
        // Lookahead (speculative) results stay out of the statistics.
        let quiet = request.speculative
        let alternatives = result.alternatives.map(\.text)
        let visible = result.confidence >= threshold
        // A boundary can have multiple plausible words even when no single
        // word clears the inline bar. Keep the same combined evidence bar.
        let plausiblePair = !midWord && result.confidence >= threshold / 2 &&
            result.confidence + (result.alternatives.first?.probability ?? 0) >= threshold
        let prediction = Prediction(text: visible ? result.text : nil,
                                    words: [result.text] + alternatives,
                                    suitableForPause: visible || plausiblePair)
        guard visible else {
            if quiet { return prediction }
            Log.shared.debug("v2: \"\(result.text)\" below threshold (conf \(String(format: "%.2f", result.confidence)) < \(String(format: "%.2f", threshold))) \(ms)ms\(cached ? " [cached]" : "")")
            Statistics.shared.record(.belowConfidence)
            return prediction
        }
        if quiet { return prediction }
        Statistics.shared.recordLatency(ms: ms)
        Log.shared.debug("v2: \"\(result.text)\" conf \(String(format: "%.2f", result.confidence))\(result.followsHint ? " · from your writing" : "") · \(result.promptTokens) prompt tokens · \(ms)ms\(cached ? " [cached]" : "")")
        return prediction
    }

    private func remember(_ result: TabTypeKit.CompletionResult, key: String) {
        if recent[key] == nil { recentOrder.append(key) }
        recent[key] = (result, Date())
        while recentOrder.count > Self.recentCapacity { recent[recentOrder.removeFirst()] = nil }
    }

    /// Forget cached results (model or settings changed).
    func clearRecent() {
        recent.removeAll()
        recentOrder.removeAll()
        storedResult = nil
        resultPrivacyRevision = nil
    }

    /// Words that fit in place of `word`, given the text before it — the word
    /// picker's synonyms for a selection. `base` supplies the screen/app context.
    func synonyms(for word: String, before: String, after: String, base: CompletionRequest?) async -> [String] {
        let revision = AppSettings.shared.privacyRevision
        guard let template = models.template else { return [] }
        var request = base ?? CompletionRequest(beforeCursor: before, afterCursor: "", screenContext: "", maxWords: 1)
        request.beforeCursor = before
        let text = PromptAssembler(template: template, situationHeader: true).assemble(context(for: request))
        let id = models.inference.beginRequest()
        let words = (try? await models.inference.replacements(before: text, selected: word, after: after,
                                                                count: 4, requestID: id)) ?? []
        guard AppSettings.shared.privacyRevision == revision else { return [] }
        return words.map(\.text)
    }

    private func context(for request: CompletionRequest) -> PromptContext {
        var screen = request.screenContext.trimmingCharacters(in: .whitespacesAndNewlines)
        if screen.isEmpty { screen = request.documentStart.trimmingCharacters(in: .whitespacesAndNewlines) }
        screen = SecretSanitizer.sanitize(screen)
        let clipboard = SecretSanitizer.sanitize(request.clipboard)
        let instructions = request.customInstructions.trimmingCharacters(in: .whitespacesAndNewlines)
        return PromptContext(
            typedText: Self.sanitizeEarlierLines(request.beforeCursor),
            appName: request.appName.isEmpty ? nil : request.appName,
            windowTitle: request.windowTitle.isEmpty ? nil : request.windowTitle,
            fieldPlaceholder: request.fieldPlaceholder.isEmpty ? nil : request.fieldPlaceholder,
            authorName: request.authorName.isEmpty ? nil : request.authorName,
            customInstructions: instructions.isEmpty ? nil : instructions,
            screenText: screen.isEmpty ? nil : screen,
            isConversation: request.screenIsConversation,
            clipboard: clipboard.isEmpty ? nil : clipboard)
    }

    /// Scrubs secrets from earlier lines of the field but leaves the line being typed
    /// exactly as is — it's what gets continued, and token healing needs its bytes.
    static func sanitizeEarlierLines(_ text: String) -> String {
        guard let newline = text.lastIndex(of: "\n") else { return text }
        return SecretSanitizer.sanitize(String(text[...newline])) + text[text.index(after: newline)...]
    }
}
