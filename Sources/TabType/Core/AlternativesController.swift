import AppKit

/// A number becomes visible only once the system owns its shortcut. The
/// observation tap cannot consume events and must never accept a choice.
@MainActor
final class AlternativesController {
    static let digits = [18, 19, 20, 21].map { KeyBinding(keyCode: $0, modifiers: 0) }
    private let panel = CommandPreviewPanel()
    private var words: [WordChoice] = []
    private var registered = Set<KeyBinding>()
    var updateKeys: (Set<KeyBinding>) -> Set<KeyBinding> = { _ in [] }

    var isActive: Bool { !words.isEmpty }
    var line: String {
        words.enumerated().compactMap { index, word in
            registered.contains(Self.digits[index]) ? "\(index + 1) \(word.title)" : nil
        }.joined(separator: "    ")
    }

    /// Async sources append only. Never move a user's existing choice.
    func show(_ additions: [WordChoice], caretRect: CGRect?) {
        for word in additions where words.count < Self.digits.count {
            guard !word.insert.isEmpty, !word.title.isEmpty, word.title != "…",
                  !words.contains(where: { $0.title.lowercased() == word.title.lowercased() }) else { continue }
            words.append(word)
        }
        guard isActive else { return }
        registered = updateKeys(Set(Self.digits.prefix(words.count)).union([.escape]))
        guard !line.isEmpty else { hide(); return }
        panel.show(text: line, caretRect: caretRect)
    }

    func choice(code: Int64, flags: CGEventFlags, hotKey: Bool) -> (slot: Int, word: WordChoice)? {
        guard hotKey, let index = Self.digits.firstIndex(where: { $0.matches(keyCode: code, flags: flags) }),
              words.indices.contains(index), registered.contains(Self.digits[index]) else { return nil }
        return (index + 1, words[index])
    }

    func hide() {
        guard isActive else { return }
        words.removeAll()
        registered.removeAll()
        _ = updateKeys([])
        panel.hide()
    }
}
