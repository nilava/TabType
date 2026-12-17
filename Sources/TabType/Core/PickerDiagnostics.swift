import Foundation

/// Session-only counters with a closed set of labels. No arbitrary strings
/// (including field contents, app identities or URLs) enter this report.
@MainActor
final class PickerDiagnostics: ObservableObject {
    static let shared = PickerDiagnostics()

    enum Event: String, CaseIterable {
        case automatic = "Automatic requests", manual = "Shortcut requests"
        case partial = "Partial words", boundary = "Next words", selected = "Selections"
        case opened = "Pickers shown", empty = "No choices", cancelled = "Cancelled requests"
        case stale = "Changed targets", conflict = "Shortcut conflicts", dismissed = "Dismissed"
        case typedThrough = "Typed through", confirmed = "Confirmed edits", failed = "Failed edits"
        case unknown = "Unverified edits"
    }

    @Published private(set) var counts: [Event: Int] = [:]
    @Published private(set) var slots = [0, 0, 0, 0]
    @Published private(set) var waits: [Int] = []

    func record(_ event: Event) { counts[event, default: 0] += 1 }
    func chose(_ slot: Int) {
        if (1...4).contains(slot) { slots[slot - 1] += 1 }
    }
    func opened(after seconds: TimeInterval) {
        record(.opened)
        waits = Array(waits.suffix(199)) + [Int(max(0, seconds) * 1000)]
    }

    var report: String {
        var lines = Event.allCases.map { "\($0.rawValue)  \(counts[$0, default: 0])" }
        lines.append("Choices 1–4  " + slots.map(String.init).joined(separator: " / "))
        if !waits.isEmpty {
            let sorted = waits.sorted()
            lines.append("Picker wait p50 / p95  \(sorted[sorted.count / 2]) / \(sorted[sorted.count * 95 / 100]) ms")
        }
        return lines.joined(separator: "\n")
    }
    func clear() {
        counts = [:]
        slots = [0, 0, 0, 0]
        waits = []
    }
}
