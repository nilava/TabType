import Foundation

/// Retry a Vision execution error once on the same in-memory image, never
/// capture a second window. Empty prose is an ordinary outcome.
struct OCRRecovery {
    enum Result: Equatable, Sendable {
        case text(String, fast: Bool)
        case empty
        case failed
    }

    static func recognize(_ read: (_ fast: Bool) throws -> String?) -> Result {
        for fast in [false, true] {
            guard !Task.isCancelled else { return .empty }
            do {
                guard let text = try read(fast), !text.isEmpty else { return .empty }
                return .text(text, fast: fast)
            } catch {
                if fast { return .failed }
            }
        }
        return .failed
    }

    private var failures = 0
    private var retryAt = Date.distantPast

    func canAttempt(at now: Date) -> Bool { now >= retryAt }

    mutating func record(_ result: Result, now: Date) {
        guard result == .failed else {
            self = OCRRecovery()
            return
        }
        failures += 1
        if failures >= 2 { retryAt = now.addingTimeInterval(60) }
    }
}
