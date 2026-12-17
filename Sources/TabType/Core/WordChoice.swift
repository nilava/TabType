import Foundation

struct WordChoice: Equatable {
    let title: String
    let insert: String
}

/// AX ranges use UTF-16 offsets. A range in the middle of a grapheme is never
/// safe to replace, even if it falls inside the string's UTF-16 bounds.
struct PickerText: Equatable {
    let value: String
    let range: NSRange
    let before: String
    let selected: String
    let after: String

    init?(_ value: String, range: NSRange) {
        guard range.location >= 0, range.length >= 0, range.location <= value.utf16.count,
              range.length <= value.utf16.count - range.location,
              let indices = Range(range, in: value),
              NSRange(indices, in: value) == range,
              indices.lowerBound.samePosition(in: value) != nil,
              indices.upperBound.samePosition(in: value) != nil else { return nil }
        self.value = value
        self.range = range
        before = String(value[..<indices.lowerBound])
        selected = String(value[indices])
        after = String(value[indices.upperBound...])
    }

    /// Rich text editors may expose a typed space as NBSP until a word
    /// follows it. Normalize only the prediction comparison, never the edit.
    func matches(before expected: String, after suffix: String, cap: Int) -> Bool {
        guard selected.isEmpty, !expected.isEmpty, after.prefix(300) == suffix else { return false }
        let prefix = before.suffix(cap)
        return prefix == expected || prefix.replacingOccurrences(of: "\u{a0}", with: " ")
            == expected.replacingOccurrences(of: "\u{a0}", with: " ")
    }

    func applying(_ insertion: String) -> PickerText? {
        PickerText(before + insertion + after,
                   range: NSRange(location: range.location + insertion.utf16.count, length: 0))
    }

    var partial: String { String(before.reversed().prefix { $0.isLetter || $0.isNumber }.reversed()) }

    func continuation(_ raw: String, space: Bool, punctuation: Bool) -> WordChoice? {
        guard selected.isEmpty, !raw.isEmpty, raw.first?.isNewline == false,
              after.first.map({ !$0.isLetter && !$0.isNumber }) ?? true else { return nil }
        let leading = raw.prefix { $0.isWhitespace && !$0.isNewline }
        var word = String(raw.dropFirst(leading.count).prefix { !$0.isWhitespace })
        let original = word
        if !punctuation {
            while word.last?.isPunctuation == true { word.removeLast() }
        }
        while let last = word.last, last.isPunctuation, last == after.first { word.removeLast() }
        guard word.contains(where: { $0.isLetter || $0.isNumber }) else { return nil }

        let atSpace = before.last?.isWhitespace == true
        let needsSeparator = !atSpace && !before.isEmpty &&
            (!leading.isEmpty || before.last.map { ".?!,;:".contains($0) } == true)
        let separator = needsSeparator ? (leading.isEmpty ? " " : String(leading)) : ""
        let prefix = separator.isEmpty ? partial : ""
        let trailing = space && after.isEmpty && word == original ? " " : ""
        return WordChoice(title: prefix + word, insert: separator + word + trailing)
    }

    private var core: Substring {
        let start = selected.firstIndex(where: { $0.isLetter || $0.isNumber }) ?? selected.endIndex
        let end = selected.lastIndex(where: { $0.isLetter || $0.isNumber }).map { selected.index(after: $0) } ?? start
        return selected[start..<end]
    }

    func canReplace(automatic: Bool) -> Bool {
        guard !selected.contains(where: \.isNewline), !core.isEmpty else { return false }
        let count = core.split(whereSeparator: \.isWhitespace).count
        return automatic ? count == 1 && (2...40).contains(core.count) : count <= 3 && core.count <= 120
    }

    var replacementContext: (word: String, left: String, right: String) {
        let word = core
        return (String(word), before + selected[..<word.startIndex], selected[word.endIndex...] + after)
    }

    func replacement(_ raw: String) -> WordChoice? {
        let original = core
        var word = raw.trimmingCharacters(in: .whitespacesAndNewlines.union(.punctuationCharacters))
        guard !original.isEmpty, !word.isEmpty, !word.contains(where: \.isNewline),
              word.lowercased() != original.lowercased() else { return nil }
        if original.allSatisfy({ !$0.isLetter || $0.isUppercase }) { word = word.uppercased() }
        else if original.first?.isUppercase == true { word = word.prefix(1).uppercased() + word.dropFirst() }
        let insert = selected[..<original.startIndex] + word + selected[original.endIndex...]
        return WordChoice(title: word, insert: String(insert))
    }
}

enum PickerPause {
    static func remaining(delay: TimeInterval, elapsed: TimeInterval) -> TimeInterval {
        max(0, delay - max(0, elapsed))
    }

    static func eligible(before: String, suggestion: String?) -> Bool {
        guard Engine.shouldPredict(before) else { return false }
        return suggestion != nil || before.last.map { $0.isWhitespace || ".?!".contains($0) } == true
    }
}
