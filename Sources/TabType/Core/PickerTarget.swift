import AppKit
import Carbon.HIToolbox

/// A transient target for one request. Two identical strings in different
/// fields (or at two positions in the same field) must never be interchangeable.
struct PickerTarget: Equatable {
    let pid: pid_t
    let element: AXUIElement
    let window: AXUIElement
    let page: URL?
    let input: PickerText

    func sameDestination(as other: Self) -> Bool {
        pid == other.pid && CFEqual(element, other.element) && CFEqual(window, other.window) && page == other.page
    }

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.sameDestination(as: rhs) && lhs.input == rhs.input
    }

    /// The number row is used by input methods to select composed characters.
    @MainActor static func acceptsNumbers(_ element: AXUIElement) -> Bool {
        var marked: CFTypeRef?
        if AXUIElementCopyAttributeValue(element, "AXMarkedTextRange" as CFString, &marked) == .success,
           let marked, CFGetTypeID(marked) == AXValueGetTypeID() {
            var range = CFRange()
            if AXValueGetValue(marked as! AXValue, .cfRange, &range), range.length > 0 { return false }
        }
        guard let source = TISCopyCurrentKeyboardInputSource()?.takeRetainedValue(),
              let type = TISGetInputSourceProperty(source, kTISPropertyInputSourceType) else { return false }
        return CFEqual(Unmanaged<CFString>.fromOpaque(type).takeUnretainedValue(), kTISTypeKeyboardLayout)
    }
}

/// Carbon may deliver a hotkey before the listen-only tap observes the same
/// keydown. Releasing the picker immediately must not turn it into a new edit.
struct PickerPress {
    let binding: KeyBinding
    let handledAt: UInt64

    func covers(keyCode: Int64, flags: CGEventFlags, timestamp: UInt64) -> Bool {
        timestamp <= handledAt && binding.matches(keyCode: keyCode, flags: flags)
    }
}
