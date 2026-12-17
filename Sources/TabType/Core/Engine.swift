import AppKit
import TabTypeKit
import ApplicationServices
import Combine

/// Central orchestrator: wires keystrokes → context → prediction → ghost-text
/// overlay → Tab-to-accept. Runs entirely on the main actor (the event tap is
/// serviced on the main run loop).
@MainActor
final class Engine {
    private let settings: AppSettings
    private let accessibilityTrusted: @MainActor () -> Bool
    private let router: EngineRouter
    private let monitor = KeystrokeMonitor()
    private let overlay = SuggestionOverlay()
    /// Per field (see `fitKey` in `present`): measured correction from the AX-styled
    /// baseline estimate to the real text's baseline, in points.
    private var baselineAdjust: [String: CGFloat] = [:]
    /// Per field: font family measured from the screen when AX reports only the
    /// size (Chromium), and the fields already tried.
    private var fieldFamily: [String: String] = [:]
    private var familyTried: Set<String> = []
    private let inlineCommand: InlineCommandController
    private let accessory = AccessoryButton()
    private let alternatives = AlternativesController()

    /// Fallback context buffer, used when the Accessibility API can't provide the
    /// focused field's text. Rebuilt on focus change.
    private var buffer = ""
    /// The ghost suggestion's lifecycle (type-through, Tab remainders, stale and
    /// repeated results) — see `SuggestionSession`.
    private var session = SuggestionSession() { didSet { refreshHotKeys() } }
    private var currentSuggestion: String? { session.text }
    /// What comes AFTER the suggestion on screen, computed in the background while
    /// it's shown: Tab through the last word and the next words appear at once,
    /// with no wait for the app to publish the insert (Cotypist's "prewarm").
    private var lookahead: Lookahead?
    private struct Lookahead {
        /// The suggestion it continues, and the field text once that's accepted.
        var after: String
        var input: String
        var request: CompletionRequest
        /// nil while computing; "" when the model had nothing confident.
        var text: String?
    }
    private var debounceWork: DispatchWorkItem?
    private var lastFocusedPID: pid_t = 0
    private var lastPredictedPrompt: String = ""
    private(set) var pausedUntil: Date?
    private var scheduleToken = 0
    /// AX text length captured at keydown (before the app processes the key), so we
    /// can poll until the keystroke actually lands in the field ("host publish").
    private var hostBaselineLen: Int?
    /// Text length read in the tap for the edit being handled.
    private var pendingBaselineLen: Int?
    /// When set (after accepting a suggestion), `hostPublished()` waits for the field
    /// to reach at least this length — synthesized multi-char inserts land
    /// incrementally, and predicting on a half-landed insert regenerates stale text.
    private var hostExpectedLen: Int?
    /// When the user last typed — presentation waits for a pause (see
    /// `presentWhenSettled`), because Electron caret bounds lag during bursts.
    private var lastKeystrokeAt = Date.distantPast
    /// Caret rect read just before the latest keystroke reached the app.
    private var caretAnchor: CGRect?
    /// TabType's own view of the text before the caret (Cotypist's pending
    /// edits): the last AX read of the field plus the keystrokes the app hasn't
    /// shown yet, so prediction starts at once instead of waiting for the app.
    /// Keystrokes carry their event time: one typed before a read may already be
    /// in it (an observing tap can hear about a key after the app showed it), so
    /// a read confirms queued keys by CONTENT, and a key older than the latest
    /// read is never added on top of it — nothing is counted twice.
    private struct FieldRead { var text: String; var caret: Int?; var at: UInt64 }
    private struct PendingKey { var chars: String; var deletion: Bool; var at: UInt64 }
    private var fieldRead: FieldRead?
    private var pendingKeys: [PendingKey] = []
    private var seedRead: DispatchWorkItem?
    private var expectedLimit = AppSettings.inputContextChars

    /// The text before the caret with every pending keystroke applied.
    private var expectedInput: String? {
        fieldRead.map { Self.applying(pendingKeys, to: $0.text, limit: expectedLimit) }
    }
    /// Where the caret should be (UTF-16 offset) once the app has shown every
    /// pending keystroke: placement is ready when the app's caret gets there.
    private var expectedCaret: Int? {
        guard let caret = fieldRead?.caret else { return nil }
        return pendingKeys.reduce(caret) { $0 + ($1.deletion ? -1 : $1.chars.utf16.count) }
    }

    /// Notifications from the focused field; a pending placement re-checks the
    /// caret the moment one arrives (polling stays as the backstop).
    private var fieldObserver: AXFieldObserver?
    /// The screen context a message is being typed against: kept for the whole
    /// typing burst, so small capture-to-capture differences don't rewrite the
    /// prompt head (and the model's cache) between keystrokes. Refreshed after
    /// a 2s pause, or when the app or site changes.
    private var lockedContext: (app: String, host: String?, text: String)?
    /// Seconds between the latest keystroke and the one before it.
    private var gapBeforeLastKey: TimeInterval = .infinity
    /// First suggestion in a chat: waiting (once per app/site) for its first
    /// conversation capture.
    private var awaitingFirstContext = false
    private var waitedForContext: (key: String, since: Date)?
    /// Caret rect the inline ghost was last painted at.
    private var lastPaintedCaret: CGRect?
    /// The element focus last moved to (see `installFocusObserver`).
    private var observedFocus: AXUIElement?
    private var pendingPlacement: (() -> Void)?
    /// Screen/transcript capture scheduled for the next typing pause.
    private var pauseCapture: DispatchWorkItem?
    /// The generation running now (not lookaheads), and whether newer typing is
    /// waiting on it: a keystroke that only EXTENDS its input lets it finish and
    /// splices its result instead of cancelling ~90ms of work (Cotypist's
    /// in-flight decode deferral).
    private var inFlight: (input: String, id: Int)?
    private var inFlightCounter = 0
    private var deferredWhileInFlight = false
    /// One-shot flag so the disabled state is logged once, not per keystroke.
    private var loggedDisabled = false
    /// One-shot bypass of prediction gates (force-activate shortcut).
    private var forceNextPrediction = false
    /// Per-app temporary pauses (bundle id → resume time).
    private var pausedApps: [String: Date] = [:]
    /// Lightweight conversational context: the user's last few COMMITTED inputs
    /// per app (chat fields empty on every send, so without this the model never
    /// sees what the user has been saying). In-memory only.
    private var recentInputs: [String: [String]] = [:]
    /// The last AX-read field text per app — the reliable source for committed
    /// messages. The keystroke fallback `buffer` is lossy (missed keystrokes,
    /// send-by-click boundaries) and used to glue messages together mid-word.
    private var lastAXInput: (bundleId: String, text: String, windowTitle: String, host: String?)?

    /// A per-app choice can narrow global consent, never grant it.
    func learnsFromWriting(_ bundleId: String, host: String? = nil) -> Bool {
        guard AppSafetyPolicy.writingEnabled, settings.collectTypingHistory,
              AppPolicyStore.policy(forBundleId: bundleId, host: host).isEnabled else { return false }
        if let host, settings.disabledDomains.contains(where: { host == $0 || host.hasSuffix("." + $0) }) {
            return false
        }
        return AppPolicyStore.domainOverride(for: host)?.learnFromWriting
            ?? AppPolicyStore.userOverrides[bundleId]?.learnFromWriting ?? true
    }

    /// Chat recipes cannot override the global context opt-out.
    func usesScreenContext(for policy: AppPolicy) -> Bool {
        AppSafetyPolicy.screenContextEnabled && settings.useScreenContext &&
            policy.isEnabled && policy.includesScreenContext
    }

    /// Keep the text written in the field being left (a draft, email, note…).
    private func recordFieldWriting() {
        defer { acceptedInCurrentText = false }
        guard let ax = lastAXInput, learnsFromWriting(ax.bundleId, host: ax.host) else { return }
        guard settings.recordWithoutAccepts || acceptedInCurrentText else { return }
        WritingStore.shared.record(ax.text, bundleId: ax.bundleId, fieldKey: ax.windowTitle, kind: .field)
    }

    /// A suggestion was accepted in the text being written (see
    /// `AppSettings.recordWithoutAccepts`).
    private var acceptedInCurrentText = false

    /// Snapshot the just-sent message (Return pressed / field cleared). Prefers
    /// the last AX snapshot of the field over the keystroke buffer.
    private func commitRecentInput(bundleId: String?) {
        guard let bundleId else { return }
        var text = buffer.trimmingCharacters(in: .whitespacesAndNewlines)
        let eligibleWriting = lastAXInput.flatMap { $0.bundleId == bundleId ? $0 : nil }
        if let ax = lastAXInput, ax.bundleId == bundleId {
            let axText = ax.text.trimmingCharacters(in: .whitespacesAndNewlines)
            // The AX snapshot wins unless the buffer strictly extends it (a few
            // final keystrokes typed after the last prediction cycle).
            if !axText.isEmpty, !text.hasPrefix(axText) { text = axText }
        }
        lastAXInput = nil
        guard text.count >= 4 else { return }
        // Only snapshots read after the secure-field/app/domain checks are
        // eligible for learning. An unvalidated keystroke buffer never is.
        if let eligibleWriting, learnsFromWriting(bundleId, host: eligibleWriting.host),
           settings.recordWithoutAccepts || acceptedInCurrentText {
            WritingStore.shared.record(eligibleWriting.text, bundleId: bundleId, fieldKey: nil, kind: .message)
        }
        acceptedInCurrentText = false
        if let eligibleWriting, learnsFromWriting(bundleId, host: eligibleWriting.host) {
            var list = recentInputs[bundleId] ?? []
            if list.last != eligibleWriting.text {
                list.append(SecretSanitizer.sanitize(String(eligibleWriting.text.suffix(300))))
                if list.count > 3 { list.removeFirst(list.count - 3) }
                recentInputs[bundleId] = list
            }
        }
        buffer = ""   // the message left the field
        // The sent message (and often a reply) is about to appear in the transcript —
        // capture it sooner than the next natural refresh would.
        let policy = AppPolicyStore.policy(forBundleId: bundleId)
        if usesScreenContext(for: policy) {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) {
                ScreenContextProvider.shared.refreshIfStale()
            }
        }
    }
    /// One-shot log flag for the chat-panels-only skip.
    private var loggedChatPanelSkip: Set<String> = []

    /// Code editors (`chatPanelsOnly`): allow only short text inputs — sidebar
    /// chat composers — never the tall main-editor surface.
    private func allowedByChatPanelPolicy(_ policy: AppPolicy, element: AXUIElement?,
                                          bundleId: String?) -> Bool {
        guard policy.chatPanelsOnly, !forceNextPrediction else { return true }
        if let element, AccessibilityBridge.isTextInput(element),
           let frame = AccessibilityBridge.elementFrame(of: element),
           frame.height <= 280 {
            return true
        }
        if let bundleId, loggedChatPanelSkip.insert(bundleId).inserted {
            Log.shared.info("chat-panels-only: suppressing in \(bundleId)'s editor surface (sidebar chat inputs stay active)")
        }
        return false
    }

    /// Handles for the ghost-dismissal observers (app switch, mouse click).
    private var workspaceObserver: NSObjectProtocol?
    private var mouseMonitor: Any?
    /// Scrolling moves the text under a ghost: hide it, re-place once scrolling stops.
    private var scrollMonitor: Any?
    private var scrollSettle: DispatchWorkItem?
    /// `allowWrap` of the suggestion on screen, for re-placing it.
    private var shownAllowWrap = false
    private var accessoryToggleObserver: AnyCancellable?
    /// AX focused-element observer for the frontmost app (recreated on app switch).
    private var focusObserver: AXFocusObserver?

    /// Pasteboard freshness tracking for clipboard context (see `freshClipboardText`).
    private var clipboardChangeCount = -1
    private var clipboardFirstSeen = Date.distantPast

    private(set) var isRunning = false
    private struct PrivacyRevision: Equatable {
        let settings: UUID
        let local: UUID
    }
    private var localPrivacyRevision = UUID()
    private var privacyRevision: PrivacyRevision {
        PrivacyRevision(settings: settings.privacyRevision, local: localPrivacyRevision)
    }

    init(settings: AppSettings = .shared,
         accessibilityTrusted: @escaping @MainActor () -> Bool = { AccessibilityBridge.isTrusted() }) {
        self.settings = settings
        self.accessibilityTrusted = accessibilityTrusted
        self.router = EngineRouter()
        self.inlineCommand = InlineCommandController(settings: settings)
    }

    /// Drop work built with a previous consent state, including already visible
    /// suggestions and cached context. Changing a setting never requests access.
    func optionalFeaturesDidChange() {
        localPrivacyRevision = UUID()
        prewarmTask?.cancel()
        pauseCapture?.cancel()
        pauseCapture = nil
        lockedContext = nil
        recentInputs.removeAll()
        lastAXInput = nil
        observedSelection = nil
        lastPredictedPrompt = ""
        lastPrewarmKey = nil
        inFlight = nil
        deferredWhileInFlight = false
        lookahead = nil
        baselineAdjust.removeAll()
        fieldFamily.removeAll()
        familyTried.removeAll()
        clipboardChangeCount = -1
        clipboardFirstSeen = .distantPast
        ScreenContextProvider.shared.invalidate()
        FieldFitCache.shared.invalidate()
        GhostAppearanceProbe.shared.invalidate()
        router.llama.clearRecent()
        clearSuggestion()
    }

    /// Start monitoring. Returns false if the event tap couldn't be created
    /// (usually missing Accessibility permission).
    @discardableResult
    func start() -> Bool {
        guard AppSafetyPolicy.inputMonitoringEnabled, accessibilityTrusted() else { return false }
        guard !isRunning else { return true }
        // A hung app must not stall typing: cap every AX call (Cotypist does too).
        AXUIElementSetMessagingTimeout(AXUIElementCreateSystemWide(), 0.25)
        wireCallbacks()
        guard monitor.start() else { return false }
        installDismissObservers()
        installFreshContextRekick()
        // Whatever is on the pasteboard at launch predates this session — treat it
        // as stale so it never enters a prompt (only copies made from now on do).
        if AppSafetyPolicy.clipboardContextEnabled && settings.useClipboardContext {
            clipboardChangeCount = NSPasteboard.general.changeCount
        }
        clipboardFirstSeen = .distantPast
        isRunning = true
        refreshHotKeys()
        return true
    }

    /// When a screen capture lands with genuinely new content while a suggestion is
    /// visible (or a prediction is imminent), regenerate against the fresh context —
    /// otherwise a capture only ever benefits the NEXT prediction and suggestions
    /// permanently run one conversation-turn behind.
    private var lastFreshRekick = Date.distantPast
    private func installFreshContextRekick() {
        ScreenContextProvider.shared.onFreshContext = { [weak self] bundleId in
            guard let self else { return }
            guard Date().timeIntervalSince(self.lastFreshRekick) > 1.0 else { return }
            guard bundleId == AccessibilityBridge.frontmostBundleId() ?? "" else { return }
            // Only worth a regeneration when something is (about to be) on screen.
            guard self.currentSuggestion != nil || !self.buffer.isEmpty else { return }
            // Never regenerate over a remainder being Tabbed through.
            guard !self.session.isProtectingRemainder else { return }
            self.lastFreshRekick = Date()
            self.lastPredictedPrompt = ""   // context changed — bypass the dedup skip
            // (Not `forceNextPrediction`: that bypasses the safety gates — URL /
            // email / code-editor / mid-line — and nothing reset it here.)
            Log.shared.debug("fresh screen context for \(bundleId) — re-kicking prediction")
            self.schedulePrediction()
        }
    }

    /// The keystroke tap only sees keydowns, so without these the ghost text
    /// lingers forever when the user Cmd-Tabs away or clicks elsewhere.
    private func installDismissObservers() {
        workspaceObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didActivateApplicationNotification,
            object: nil, queue: .main
        ) { note in
            let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication
            // System screenshot UI "activating" is not an app switch — hitting
            // ⌘⇧4 must never dismiss the ghost the user is trying to capture.
            let systemCapture: Set<String> = [
                "com.apple.screencaptureui", "com.apple.screenshot.launcher",
            ]
            if let bid = app?.bundleIdentifier, systemCapture.contains(bid) {
                Log.shared.debug("app-switch observer: ignoring \(bid)")
                return
            }
            let newPid = app?.processIdentifier
            MainActor.assumeIsolated {
                // The accessory button is anchored to the previous app's window —
                // hide it now; the next edit in the new app re-shows it.
                self.accessory.hide()
                self.recordFieldWriting()
                self.lastAXInput = nil
                // Track the new app's focused element via AX notifications so we
                // notice field changes INSTANTLY, not on the next keystroke.
                if let newPid { self.installFocusObserver(pid: newPid); self.observeFocusedField() }
                self.cancelPicker()
                self.observedSelection = nil
                self.choiceSeed = nil
                guard self.currentSuggestion != nil || self.inlineCommand.isActive else { return }
                self.clearSuggestion()
                self.lastPredictedPrompt = ""
            }
        }
        if let pid = NSWorkspace.shared.frontmostApplication?.processIdentifier {
            installFocusObserver(pid: pid)
            observeFocusedField()
        }
        // Hide/show immediately when the Settings toggle changes — otherwise an
        // already-visible button lingers until the next app switch.
        accessoryToggleObserver = settings.$showAccessoryButton
            .removeDuplicates()
            .sink { [weak self] on in
                guard let self else { return }
                if on { self.updateAccessoryButton() } else { self.accessory.hide() }
            }
        scrollMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.scrollWheel]) { _ in
            MainActor.assumeIsolated {
                guard let suggestion = self.currentSuggestion else { return }
                self.overlay.hide()
                self.scrollSettle?.cancel()
                let work = DispatchWorkItem { [weak self] in
                    guard let self, self.currentSuggestion == suggestion else { return }
                    self.presentWhenSettled(suggestion: suggestion, isNewSuggestion: false,
                                            allowWrap: self.shownAllowWrap, minSettle: 0)
                }
                self.scrollSettle = work
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.2, execute: work)
            }
        }
        // A click that moves the caret or focus makes the ghost stale — but clicks
        // that touch neither (e.g. the ⌘⇧4 screenshot crosshair) must NOT dismiss.
        // So verify the click's consequence instead of assuming it.
        mouseMonitor = NSEvent.addGlobalMonitorForEvents(
            matching: [.leftMouseDown, .rightMouseDown]
        ) { _ in
            MainActor.assumeIsolated {
                self.cancelPicker()
                self.observedSelection = nil
                self.choiceSeed = nil
                self.observeFocusedField()
                let hadSuggestion = self.currentSuggestion != nil
                self.dropPendingEdits()   // a click can move the caret
                // Even without a ghost, a click can move text focus (e.g. web
                // navigation) — the accessory button must follow.
                guard hadSuggestion || self.settings.showAccessoryButton else { return }
                let beforeElement = AccessibilityBridge.focusedElement()
                let beforeCaret = beforeElement.flatMap { AccessibilityBridge.caretOffset(of: $0) }
                let beforeLen = beforeElement.flatMap { AccessibilityBridge.stringValue(of: $0)?.count }
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) {
                    // A click is exactly when text focus appears/disappears with no
                    // keystroke — re-evaluate the accessory button either way.
                    self.updateAccessoryButton()
                    // Send-button click: the field emptied without a keystroke —
                    // remember what was said (same as Return-to-send).
                    if let beforeLen, beforeLen >= 4, self.buffer.count >= 4,
                       let e = AccessibilityBridge.focusedElement(),
                       let afterLen = AccessibilityBridge.stringValue(of: e)?.count, afterLen <= 1 {
                        let bid = AccessibilityBridge.frontmostBundleId()
                        if AppPolicyStore.policy(forBundleId: bid).laggyCaret {
                            self.commitRecentInput(bundleId: bid)
                        }
                        // The field emptied — any displayed ghost (including a
                        // Tab-protected remainder) belongs to the SENT message.
                        // The focus/caret checks below can't catch this in
                        // Electron apps (caret offset reads nil on both sides).
                        if self.currentSuggestion != nil {
                            self.clearSuggestion()
                            self.lastPredictedPrompt = ""
                        }
                    }
                    guard self.currentSuggestion != nil else { return }
                    let afterElement = AccessibilityBridge.focusedElement()
                    let afterCaret = afterElement.flatMap { AccessibilityBridge.caretOffset(of: $0) }
                    let focusChanged: Bool
                    switch (beforeElement, afterElement) {
                    case (nil, nil): focusChanged = false
                    case let (b?, a?): focusChanged = !CFEqual(b, a)
                    default: focusChanged = true
                    }
                    if focusChanged || beforeCaret != afterCaret {
                        self.clearSuggestion()
                        self.lastPredictedPrompt = ""
                    }
                }
            }
        }
    }

    /// Watch the app's focused element: on any focus change, drop stale UI and
    /// warm the context for the NEW field before the first keystroke lands there.
    private func installFocusObserver(pid: pid_t) {
        guard pid != 0 else { focusObserver = nil; return }
        observedFocus = AccessibilityBridge.focusedElement()
        focusObserver = AXFocusObserver(pid: pid) { [weak self] in
            MainActor.assumeIsolated {
                guard let self else { return }
                // Chromium re-announces focus on the SAME field (e.g. after a
                // paste insert) — that isn't a focus change, and treating it as
                // one dropped a Tab-protected remainder mid-accept.
                let now = AccessibilityBridge.focusedElement()
                if let now, let before = self.observedFocus, CFEqual(now, before) { return }
                self.cancelPicker()
                self.observedSelection = nil
                self.choiceSeed = nil
                self.observedFocus = now
                self.lockedContext = nil
                self.observeFocusedField()
                if self.currentSuggestion != nil { self.clearSuggestion() }
                if self.inlineCommand.isActive { self.inlineCommand.cancel() }
                self.dropPendingEdits()
                self.recordFieldWriting()
                self.lastAXInput = nil
                self.buffer = ""
                self.lastPredictedPrompt = ""
                self.updateAccessoryButton()
                // Host-aware: a browser tab on a chat site gets the chat treatment.
                let policy = AppPolicyStore.policy(
                    forBundleId: AccessibilityBridge.frontmostBundleId(),
                    host: AccessibilityBridge.frontmostURLHost())
                if self.usesScreenContext(for: policy) {
                    ScreenContextProvider.shared.refreshIfStale()
                }
                self.schedulePrewarm(policy: policy)
            }
        }
    }

    // MARK: - Context prewarm

    private var prewarmTask: Task<Void, Never>?
    private var lastPrewarmKey: String?

    /// Speculatively prefill the KV cache with the CURRENT app's context sections
    /// (persona + previous writing + recent messages + clipboard + screen) shortly
    /// after a focus change, so the user's first real pause pays only the
    /// Input-tail prefill instead of the whole prompt. The 1-token result is
    /// discarded; runs only when idle and skipped in Low Power Mode.
    private func schedulePrewarm(policy: AppPolicy) {
        prewarmTask?.cancel()
        guard settings.isEnabled, policy.isEnabled, !PowerMonitor.shared.isLowPower else { return }
        let revision = privacyRevision
        prewarmTask = Task { [weak self] in
            // Let the focus-change screen capture land first (throttle is 1.5s, a
            // capture kicked just above typically completes well inside 0.8s).
            try? await Task.sleep(nanoseconds: 800_000_000)
            guard let self, !Task.isCancelled, self.privacyRevision == revision,
                  self.isRunning, self.settings.isEnabled, self.accessibilityTrusted() else { return }
            // Only when idle — never compete with a real prediction.
            guard self.currentSuggestion == nil, self.buffer.isEmpty, self.pickerTarget == nil else { return }
            let bid = AccessibilityBridge.frontmostBundleId()
            let host = AccessibilityBridge.frontmostURLHost()
            let policy = AppPolicyStore.policy(forBundleId: bid, host: host)
            guard policy.isEnabled,
                  host.map({ host in !self.settings.disabledDomains.contains { host == $0 || host.hasSuffix("." + $0) } }) ?? true,
                  let focused = AccessibilityBridge.focusedElement(),
                  !AccessibilityBridge.isSecureField(focused),
                  !AccessibilityBridge.isCredentialField(focused),
                  self.allowedByChatPanelPolicy(policy, element: focused, bundleId: bid) else { return }
            let screenCap = policy.screenContextCap ?? AppPolicyStore.defaultContextCap
            let screenEnabled = self.usesScreenContext(for: policy)
            let screen = screenEnabled
                ? ScreenContextProvider.shared.contextText(for: bid, cap: screenCap) : ""
            let key = (bid ?? "") + "|" + (host ?? "") + "|" + String(screen.hashValue)
            guard key != self.lastPrewarmKey else { return }   // context unchanged
            self.lastPrewarmKey = key
            var req = CompletionRequest(
                beforeCursor: "Hello", afterCursor: "",
                screenContext: screen,
                clipboard: self.settings.useClipboardContext ? self.freshClipboardText() : "",
                speculative: true, maxWords: 1, warmUpOnly: true)
            req.screenIsConversation = policy.transcriptViaAX
            self.applyWriterContext(&req, appName: NSWorkspace.shared.frontmostApplication?.localizedName,
                                    policy: policy)
            let start = Date()
            _ = await self.router.current.complete(req)
            Log.shared.debug("context prewarm (\(bid ?? "?")) finished in \(Int(Date().timeIntervalSince(start) * 1000))ms")
        }
    }

    // MARK: Word alternatives and selected-text replacements

    private struct ChoiceSeed {
        let element: AXUIElement
        let window: AXUIElement?
        let page: URL?
        var before: String
        let after: String
        var words: [String]
        var automatic: Bool
    }
    private var choiceSeed: ChoiceSeed?
    private var pickerKeys = Set<KeyBinding>()
    private var lastPickerPress: PickerPress?
    private var pickerTarget: PickerTarget?
    private var pickerAutomatic = false
    private var pickerTask: Task<Void, Never>?
    private var pickerTimer: DispatchWorkItem?
    private var pickerGeneration = 0
    private var pickerSettings: AnyCancellable?
    private var observedSelection: PickerTarget?
    private let pickerStats = PickerDiagnostics.shared
    private let pickerNotice = CommandPreviewPanel()

    private func cancelPicker() {
        pickerGeneration &+= 1
        pickerTimer?.cancel()
        pickerTimer = nil
        pickerTask?.cancel()
        pickerTask = nil
        pickerTarget = nil
        alternatives.hide()
        pickerNotice.hide()
    }

    private func pickerField(automatic: Bool) -> (PickerTarget, AppPolicy)? {
        guard isRunning, settings.isEnabled, !isPaused, !inlineCommand.isActive, accessibilityTrusted(),
              !automatic || !(PowerMonitor.shared.onBattery && settings.batteryOnDemandOnly),
              let front = NSWorkspace.shared.frontmostApplication, let bid = front.bundleIdentifier,
              settings.isEnabled(forBundleId: bid), (pausedApps[bid] ?? .distantPast) <= Date(),
              let element = AccessibilityBridge.focusedElement() else { return nil }
        var pid: pid_t = 0
        guard AXUIElementGetPid(element, &pid) == .success, pid == front.processIdentifier,
              !AccessibilityBridge.isSecureField(element), !AccessibilityBridge.isCredentialField(element),
              AccessibilityBridge.isTextInput(element), PickerTarget.acceptsNumbers(element),
              let window = ContextReader.windowOf(element) else { return nil }
        let page = AccessibilityBridge.pageURL(of: element)
        let host = page?.host?.lowercased()
        if let host, settings.disabledDomains.contains(where: { host == $0 || host.hasSuffix("." + $0) }) {
            return nil
        }
        let policy = AppPolicyStore.policy(forBundleId: bid, host: host)
        guard policy.isEnabled, allowedByChatPanelPolicy(policy, element: element, bundleId: bid) else { return nil }
        if !policy.ignoreSizeThresholds, let frame = AccessibilityBridge.elementFrame(of: element),
           !Self.fieldIsLargeEnough(frame) { return nil }
        guard let range = AccessibilityBridge.selectedRange(of: element),
              let value = AccessibilityBridge.stringValue(of: element),
              let input = PickerText(value, range: range),
              policy.allowsMidLine || input.after.isEmpty || !input.selected.isEmpty,
              !policy.terminalAgentOnly || TerminalPrompt.input(before: input.before) != nil else { return nil }
        return (PickerTarget(pid: pid, element: element, window: window, page: page, input: input), policy)
    }

    private func matchingSeed(for target: PickerTarget) -> ChoiceSeed? {
        guard let seed = choiceSeed, CFEqual(seed.element, target.element),
              let window = seed.window, CFEqual(window, target.window),
              seed.page == (target.page?.host == nil ? nil : target.page),
              target.input.matches(before: seed.before, after: seed.after, cap: expectedLimit) else { return nil }
        return seed
    }

    /// When the writer types through an inline suggestion (or Tabs a word),
    /// only the remaining continuation still belongs to the new prefix.
    private func advanceChoices(by text: String, remainder: String) {
        guard var seed = choiceSeed, !remainder.isEmpty else { choiceSeed = nil; return }
        seed.before = String((seed.before + text).suffix(expectedLimit))
        seed.words = [remainder]
        seed.automatic = true
        choiceSeed = seed
        armAlternatives()
    }

    private func armAlternatives() {
        guard settings.alternativesAfterDelay, let seed = choiceSeed, seed.automatic,
              pickerTarget == nil, PickerPause.eligible(before: seed.before, suggestion: currentSuggestion) else { return }
        pickerTimer?.cancel()
        let edit = lastKeystrokeAt
        let generation = pickerGeneration
        let timer = DispatchWorkItem { [weak self] in
            guard let self, self.pickerGeneration == generation, self.lastKeystrokeAt == edit,
                  self.settings.alternativesAfterDelay else { return }
            self.pickerTimer = nil
            self.showWordAlternatives(automatic: true)
        }
        pickerTimer = timer
        DispatchQueue.main.asyncAfter(deadline: .now() + PickerPause.remaining(
            delay: settings.labsDelay, elapsed: Date().timeIntervalSince(edit)), execute: timer)
    }

    private func selectionChanged() {
        guard pickerTarget != nil || settings.synonymsAfterDelay || observedSelection != nil else { return }
        // Most AX notifications are ordinary typing. Avoid reading the full
        // document or walking the AX tree for each empty selection.
        if pickerTarget == nil, observedSelection == nil,
           let el = AccessibilityBridge.focusedElement(),
           AccessibilityBridge.selectedRange(of: el)?.length == 0 { return }
        let target = pickerField(automatic: pickerTarget == nil || pickerAutomatic)?.0
        if let active = pickerTarget, target != active {
            pickerStats.record(.stale)
            cancelPicker()
        }
        let selected = target.flatMap { $0.input.selected.isEmpty ? nil : $0 }
        guard observedSelection != selected else { return }
        observedSelection = selected
        guard let selected else {
            if pickerTarget == nil { pickerTimer?.cancel(); pickerTimer = nil }
            return
        }
        guard pickerTarget == nil else { return }
        cancelPicker()
        guard settings.synonymsAfterDelay, selected.input.canReplace(automatic: true) else { return }
        let generation = pickerGeneration
        let timer = DispatchWorkItem { [weak self] in
            guard let self, self.pickerGeneration == generation, self.settings.synonymsAfterDelay else { return }
            self.pickerTimer = nil
            self.showWordAlternatives(automatic: true, selection: selected)
        }
        pickerTimer = timer
        DispatchQueue.main.asyncAfter(deadline: .now() + settings.labsDelay, execute: timer)
    }

    private func showWordAlternatives(automatic: Bool = false, selection: PickerTarget? = nil) {
        guard let (target, policy) = pickerField(automatic: automatic) else { return }
        let input = target.input
        let replacing = !input.selected.isEmpty
        let seed = matchingSeed(for: target)
        if automatic {
            if let selection {
                guard target == selection, settings.synonymsAfterDelay else { return }
            } else {
                guard !replacing, settings.alternativesAfterDelay, seed?.automatic == true else { return }
            }
        }
        cancelPicker()
        pickerAutomatic = automatic
        pickerTarget = target
        pickerStats.record(automatic ? .automatic : .manual)
        pickerStats.record(replacing ? .selected : (input.partial.isEmpty ? .boundary : .partial))
        let requestedAt = automatic && !replacing ? lastKeystrokeAt : Date()
        let revision = privacyRevision
        let generation = pickerGeneration
        let before = policy.terminalAgentOnly ? TerminalPrompt.input(before: input.before) ?? "" : input.before
        guard replacing ? input.canReplace(automatic: automatic) : Self.shouldPredict(before) else {
            finishEmptyPicker(automatic: automatic, message: replacing ? "Select up to three words" : "Type a little more first")
            return
        }
        observeFocusedField()
        prewarmTask?.cancel()
        debounceWork?.cancel()
        scheduleToken += 1
        router.cancelInFlight()
        inFlight = nil
        deferredWhileInFlight = false
        let model = router.current
        let space = settings.includeTrailingSpace, punctuation = settings.includeTrailingPunctuation
        func continuations(_ words: [String]) -> [WordChoice] {
            words.compactMap { input.continuation($0, space: space, punctuation: punctuation) }
        }
        if let seed {
            presentChoices(continuations(seed.words), for: target, since: requestedAt)
        }
        pickerTask = Task { [weak self] in
            guard let self, !Task.isCancelled, self.pickerGeneration == generation else { return }
            guard self.privacyRevision == revision, self.pickerField(automatic: automatic)?.0 == target else {
                self.pickerStats.record(.stale)
                self.cancelPicker()
                return
            }
            let context = input.replacementContext
            let cap = policy.inputContextChars ?? AppSettings.inputContextChars
            let bid = AccessibilityBridge.frontmostBundleId()
            let screen = self.usesScreenContext(for: policy) ? ScreenContextProvider.shared.contextText(
                for: bid, cap: policy.screenContextCap ?? AppPolicyStore.defaultContextCap,
                host: target.page?.host) : ""
            var request = CompletionRequest(beforeCursor: String(before.suffix(cap)),
                afterCursor: String(input.after.prefix(300)), screenContext: screen,
                screenIsConversation: policy.transcriptViaAX, speculative: true, maxWords: 1)
            self.applyWriterContext(&request, appName: NSWorkspace.shared.frontmostApplication?.localizedName, policy: policy)
            var words = [WordChoice]()
            if replacing {
                let synonyms = await model.synonyms(for: context.word, before: String(context.left.suffix(cap)),
                                                     after: String(context.right.prefix(300)), base: request)
                words = synonyms.compactMap(input.replacement)
            } else {
                if seed == nil || seed?.words.count == 1 {
                    if let result = await model.predict(request), !automatic || result.suitableForPause {
                        words = continuations(result.words)
                    }
                }
                let partial = input.partial
                if !Task.isCancelled, partial.count >= 3, words.count < 4,
                   let word = await SpellChecker.shared.completion(for: partial, language: self.settings.autocorrectLanguage),
                   word.lowercased().hasPrefix(partial.lowercased()) {
                    words += continuations([String(word.dropFirst(partial.count))])
                }
            }
            guard !Task.isCancelled, self.pickerGeneration == generation else { return }
            self.pickerTask = nil
            guard self.privacyRevision == revision, self.pickerField(automatic: automatic)?.0 == target else {
                self.pickerStats.record(.stale)
                self.cancelPicker()
                return
            }
            self.presentChoices(words, for: target, since: requestedAt)
            if !self.alternatives.isActive {
                self.finishEmptyPicker(automatic: automatic,
                    message: model.isReady ? "No matching words" : "Choose a local model in Settings")
            }
        }
    }

    private func presentChoices(_ words: [WordChoice], for target: PickerTarget, since start: Date) {
        guard !words.isEmpty else { return }
        let first = !alternatives.isActive
        alternatives.show(words, caretRect: AccessibilityBridge.caretRect(of: target.element))
        if first && alternatives.isActive { pickerStats.opened(after: Date().timeIntervalSince(start)) }
    }

    private func finishEmptyPicker(automatic: Bool, message: String) {
        pickerStats.record(.empty)
        guard !automatic, let target = pickerTarget else { cancelPicker(); return }
        pickerNotice.show(text: message, caretRect: AccessibilityBridge.caretRect(of: target.element))
        let generation = pickerGeneration
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.4) { [weak self] in
            guard let self, self.pickerGeneration == generation else { return }
            self.cancelPicker()
        }
    }

    private func acceptChoice(_ word: WordChoice, slot: Int, target: PickerTarget) {
        let automatic = pickerAutomatic
        let revision = privacyRevision
        pickerStats.chose(slot)
        clearSuggestion()
        let generation = pickerGeneration
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            guard self.pickerGeneration == generation, self.privacyRevision == revision,
                  let (now, policy) = self.pickerField(automatic: automatic), now == target else {
                self.pickerStats.record(.stale)
                return
            }
            // A pick is one transaction. Never queue a delayed second paste
            // that could arrive after focus has moved to another field.
            var insertPolicy = policy
            if insertPolicy.insertion.chunkSize == -1 { insertPolicy.insertion.chunkSize = 0 }
            let text = TextInserter.transformed(word.insert, options: insertPolicy.insertion)
            guard let expected = target.input.applying(text) else { return }
            self.markEdit()
            self.dropPendingEdits()
            self.buffer = ""
            self.lastPredictedPrompt = ""
            TextInserter.insert(word.insert, policy: insertPolicy)
            self.verifyChoice(target: target, expected: expected, revision: revision, generation: generation)
        }
    }

    private func verifyChoice(target: PickerTarget, expected: PickerText, revision: PrivacyRevision,
                              generation: Int, attempt: Int = 0) {
        DispatchQueue.main.asyncAfter(deadline: .now() + (attempt == 0 ? 0.035 : 0.1)) { [weak self] in
            guard let self else { return }
            guard self.pickerGeneration == generation, self.privacyRevision == revision,
                  let (current, _) = self.pickerField(automatic: false), current.sameDestination(as: target) else {
                self.pickerStats.record(.unknown)
                return
            }
            if current.input == expected {
                self.pickerStats.record(.confirmed)
                self.buffer = String(expected.before.suffix(self.expectedLimit))
                if target.input.selected.isEmpty {
                    self.acceptedInCurrentText = true
                    Statistics.shared.recordAccepted(wordCount: 1)
                    self.schedulePrediction()
                }
            } else if attempt < 4 {
                self.verifyChoice(target: target, expected: expected, revision: revision,
                                  generation: generation, attempt: attempt + 1)
            } else {
                self.pickerStats.record(current.input == target.input ? .failed : .unknown)
            }
        }
    }

    /// Warm the model's KV prefix cache with the static prompt head (system prompt
    /// + chat template + persona) so the first real suggestion skips that prefill.
    func warmUpModel() {
        var req = CompletionRequest(beforeCursor: "Hello", afterCursor: "", screenContext: "",
                                    speculative: true, maxWords: 1, warmUpOnly: true)
        applyWriterContext(&req, appName: nil, policy: AppPolicyStore.policy(forBundleId: nil))
        Task { [weak self] in
            guard let self else { return }
            let start = Date()
            _ = await self.router.current.complete(req)
            Log.shared.info("model warm-up finished in \(Int(Date().timeIntervalSince(start) * 1000))ms — static prompt prefix cached")
        }
    }

    /// Writer identity and instructions for the v2 prompt assembler, which frames
    /// them itself instead of using v1's pre-rendered `persona`.
    private func applyWriterContext(_ req: inout CompletionRequest, appName: String?, policy: AppPolicy) {
        req.appName = appName ?? ""
        req.authorName = settings.authorName.trimmingCharacters(in: .whitespaces)
        let style = settings.writingStyle.trimmingCharacters(in: .whitespaces)
        req.customInstructions = [style.isEmpty ? "" : "Writing style: \(style).",
                                  settings.customInstructions, policy.customInstructions]
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
            .joined(separator: " ")
    }

    /// Pause suggestions for `minutes`, or indefinitely if nil, until `resume()`.
    func pause(minutes: Int?) {
        pausedUntil = minutes.map { Date().addingTimeInterval(TimeInterval($0 * 60)) } ?? .distantFuture
        clearSuggestion()
    }

    func resume() {
        pausedUntil = nil
    }

    /// Active per-app pause for the frontmost app, if any (for the menu).
    func frontmostAppPause() -> (bundleId: String, until: Date)? {
        guard let bid = AccessibilityBridge.frontmostBundleId(),
              let until = pausedApps[bid], Date() < until else { return nil }
        return (bid, until)
    }

    /// Pause suggestions in the frontmost app for `minutes`.
    func pauseFrontmostApp(minutes: Int) {
        guard let bid = AccessibilityBridge.frontmostBundleId() else { return }
        pausedApps[bid] = Date().addingTimeInterval(TimeInterval(minutes * 60))
        clearSuggestion()
        Log.shared.info("suggestions paused \(minutes) min in \(bid)")
    }

    func resumeFrontmostAppPause() {
        if let bid = AccessibilityBridge.frontmostBundleId() { pausedApps[bid] = nil }
    }

    var isPaused: Bool {
        guard let until = pausedUntil else { return false }
        return Date() < until
    }

    func stop() {
        recordFieldWriting()
        monitor.stop()
        optionalFeaturesDidChange()
        if let workspaceObserver {
            NSWorkspace.shared.notificationCenter.removeObserver(workspaceObserver)
            self.workspaceObserver = nil
        }
        if let scrollMonitor {
            NSEvent.removeMonitor(scrollMonitor)
            self.scrollMonitor = nil
        }
        if let mouseMonitor {
            NSEvent.removeMonitor(mouseMonitor)
            self.mouseMonitor = nil
        }
        accessoryToggleObserver?.cancel()
        accessoryToggleObserver = nil
        accessory.hide()
        pickerSettings = nil
        fieldObserver = nil
        HotKeyCenter.shared.setActive([])
        isRunning = false
    }

    // MARK: - Callback wiring

    private func wireCallbacks() {
        alternatives.updateKeys = { [weak self] requested in
            guard let self else { return [] }
            let settings = self.settings
            let reserved = [settings.toggleKey, settings.forceActivateKey, settings.appPauseKey,
                            settings.wordAlternativesKey, settings.acceptWordKey, settings.acceptAllKey,
                            settings.dismissKey].filter { $0 != .escape }
            self.pickerKeys = requested.subtracting(reserved)
            if self.pickerKeys != requested { self.pickerStats.record(.conflict) }
            self.refreshHotKeys()
            return self.pickerKeys.filter { HotKeyCenter.shared.isRegistered(keyCode: Int64($0.keyCode), flags: []) }
        }
        pickerSettings = settings.$alternativesAfterDelay.combineLatest(settings.$synonymsAfterDelay, settings.$labsDelay)
            .dropFirst().receive(on: RunLoop.main).sink { [weak self] _ in
                self?.cancelPicker()
                self?.observedSelection = nil
            }
        accessory.onClick = {
            NotificationCenter.default.post(name: .tabTypeOpenSettings, object: nil)
        }
        // The tap holds the key until it returns: read only what must be read
        // BEFORE the app sees the key, then let it through and do the rest.
        monitor.onEdit = { chars, isDeletion, _, timestamp in
            MainActor.assumeIsolated {
                self.beforeEditDelivered()
                self.recordKeystroke(chars: chars, isDeletion: isDeletion, at: timestamp)
                DispatchQueue.main.async { self.handleEdit(chars: chars, isDeletion: isDeletion) }
            }
        }
        monitor.handleControlKey = { keyCode, flags in
            MainActor.assumeIsolated {
                defer { self.refreshHotKeys() }
                return self.handleControlKey(keyCode: keyCode, flags: flags)
            }
        }
        monitor.isHotKey = { keyCode, flags, timestamp in
            MainActor.assumeIsolated {
                if let press = self.lastPickerPress {
                    self.lastPickerPress = nil
                    if press.covers(keyCode: keyCode, flags: flags, timestamp: timestamp) { return true }
                }
                return self.isHotKeyManaged(keyCode: keyCode, flags: flags)
            }
        }
        HotKeyCenter.shared.onPress = { binding in self.handleHotKey(binding) }
        HotKeyCenter.shared.onConflict = { binding in
            if self.pickerKeys.contains(binding) { self.pickerStats.record(.conflict); return }
            // Say so once instead of failing silently: without its hotkey TabType
            // can't act on that key.
            let window = AccessibilityBridge.focusedElement().flatMap { ContextReader.windowRect(of: $0) }
            self.overlay.showHUD(text: "\(binding.displayString) is used by another app's shortcut — choose another key in KeyTypist Settings ▸ Shortcuts",
                                 windowRect: window)
            DispatchQueue.main.asyncAfter(deadline: .now() + 6) { [weak self] in
                guard let self, self.currentSuggestion == nil else { return }
                self.overlay.hide()
            }
        }
    }

    // MARK: - Hotkeys

    /// Keys acted on through system hotkeys: shortcuts always; accept and dismiss
    /// while there is something to accept or dismiss; picker keys while a picker
    /// is open. Taken from the app ONLY then (Cotypist's listen-only design).
    private func desiredHotKeys() -> Set<KeyBinding> {
        var keys = Set([settings.toggleKey, settings.forceActivateKey, settings.appPauseKey,
                        settings.wordAlternativesKey].filter(\.isSet))
        if currentSuggestion != nil || inlineCommand.isActive {
            let tabDisabled = AppPolicyStore.policy(forBundleId: AccessibilityBridge.frontmostBundleId()).disableTabKey
            for key in [settings.acceptWordKey, settings.acceptAllKey] where key.isSet {
                if tabDisabled && key.keyCode == 48 { continue }
                keys.insert(key)
                // ⌥ + the key sends the plain key on (a real Tab with a ghost up).
                let option = CGEventFlags.maskAlternate.rawValue
                if currentSuggestion != nil, key.modifiers & option == 0 {
                    keys.insert(KeyBinding(keyCode: key.keyCode, modifiers: key.modifiers | option))
                }
            }
            if settings.dismissKey.isSet { keys.insert(settings.dismissKey) }
        }
        if inlineCommand.isActive {
            keys.insert(KeyBinding(keyCode: 126, modifiers: 0))   // ↑ / ↓ in the emoji picker
            keys.insert(KeyBinding(keyCode: 125, modifiers: 0))
        }
        keys.formUnion(pickerKeys)
        return keys
    }

    private func refreshHotKeys() {
        guard isRunning else { return }
        HotKeyCenter.shared.setActive(desiredHotKeys())
    }

    /// The tap ignores these: they're acted on only through hotkeys, so a key the
    /// app also received is never acted on twice.
    private func isHotKeyManaged(keyCode: Int64, flags: CGEventFlags) -> Bool {
        let shortcuts = [settings.acceptWordKey, settings.acceptAllKey, settings.dismissKey, settings.toggleKey,
                         settings.forceActivateKey, settings.appPauseKey, settings.wordAlternativesKey]
        if shortcuts.contains(where: { $0.matches(keyCode: keyCode, flags: flags) }) { return true }
        return HotKeyCenter.shared.isRegistered(keyCode: keyCode, flags: flags)
    }

    /// A hotkey fired: act on it, or hand the key back to the app untouched.
    private func handleHotKey(_ binding: KeyBinding) {
        let flags = CGEventFlags(rawValue: binding.modifiers)
        let decision = handleControlKey(keyCode: Int64(binding.keyCode), flags: flags, hotKey: true)
        switch decision {
        case .swallow:
            break
        case .passthrough, .notControl:
            HotKeyCenter.shared.suspend(binding)
            HotKeyCenter.repost(keyCode: binding.keyCode, flags: flags)
        case .passthroughStrippingOption:
            HotKeyCenter.shared.suspend(binding)
            HotKeyCenter.repost(keyCode: binding.keyCode, flags: flags.subtracting(.maskAlternate))
        }
        DispatchQueue.main.async { self.refreshHotKeys() }
    }

    /// Map a keydown against configured shortcut bindings and navigation keys.
    private func handleControlKey(keyCode: Int64, flags: CGEventFlags, hotKey: Bool = false) -> ControlDecision {
        if let target = pickerTarget,
           let choice = alternatives.choice(code: keyCode, flags: flags, hotKey: hotKey) {
            guard pickerField(automatic: pickerAutomatic)?.0 == target else {
                pickerStats.record(.stale)
                cancelPicker()
                return .passthrough
            }
            lastPickerPress = PickerPress(binding: AlternativesController.digits[choice.slot - 1],
                                          handledAt: DispatchTime.now().uptimeNanoseconds)
            acceptChoice(choice.word, slot: choice.slot, target: target)
            return .swallow
        }
        let wasPicking = pickerTarget != nil
        if wasPicking { pickerStats.record(alternatives.isActive ? .dismissed : .cancelled) }
        cancelPicker()
        if wasPicking && KeyBinding.escape.matches(keyCode: keyCode, flags: flags) { return .swallow }
        if settings.wordAlternativesKey.matches(keyCode: keyCode, flags: flags) {
            showWordAlternatives()
            return .swallow
        }

        // Global enable/disable toggle.
        if settings.toggleKey.matches(keyCode: keyCode, flags: flags) {
            settings.isEnabled.toggle()
            return .swallow
        }
        // Force-activate: one-shot bypass of the prediction gates (short input,
        // mid-line policy, chat-panels-only) — Cotypist's Ctrl+`.
        if settings.forceActivateKey.matches(keyCode: keyCode, flags: flags) {
            forceNextPrediction = true
            runPrediction()
            forceNextPrediction = false
            return .swallow
        }
        // Per-app temporary pause toggle (a few minutes in the frontmost app).
        if settings.appPauseKey.matches(keyCode: keyCode, flags: flags) {
            if let bid = AccessibilityBridge.frontmostBundleId() {
                if pausedApps[bid] != nil {
                    pausedApps[bid] = nil
                    Log.shared.info("per-app pause lifted for \(bid)")
                } else {
                    pausedApps[bid] = Date().addingTimeInterval(5 * 60)
                    clearSuggestion()
                    Log.shared.info("suggestions paused 5 min in \(bid)")
                }
            }
            return .swallow
        }
        // Per-app override: some apps need Tab to keep its native meaning (e.g. IDEs).
        let tabDisabled = keyCode == 48
            && AppPolicyStore.policy(forBundleId: AccessibilityBridge.frontmostBundleId()).disableTabKey
        // ⌥+accept-key sends the REAL key through (form navigation with a ghost up).
        let optionPassthrough = flags.contains(.maskAlternate)
            && !CGEventFlags(rawValue: settings.acceptWordKey.modifiers).contains(.maskAlternate)
            && !CGEventFlags(rawValue: settings.acceptAllKey.modifiers).contains(.maskAlternate)

        // Accept whole suggestion.
        if settings.acceptAllKey.matches(keyCode: keyCode, flags: flags.subtracting(optionPassthrough ? .maskAlternate : [])) {
            if optionPassthrough { clearSuggestion(); return .passthroughStrippingOption }
            if tabDisabled { return .passthrough }
            return acceptCurrent(whole: true) ? .swallow : .passthrough
        }
        // Accept a word (or an inline command). Honors the "accept whole" preference.
        if settings.acceptWordKey.matches(keyCode: keyCode, flags: flags.subtracting(optionPassthrough ? .maskAlternate : [])) {
            if optionPassthrough { clearSuggestion(); return .passthroughStrippingOption }
            if tabDisabled { return .passthrough }
            return acceptCurrent(whole: false) ? .swallow : .passthrough
        }
        // Dismiss.
        if settings.dismissKey.matches(keyCode: keyCode, flags: flags) {
            if inlineCommand.isActive || currentSuggestion != nil {
                if inlineCommand.isActive { inlineCommand.cancel() }
                clearSuggestion()
                if settings.escapeBehavior == "pause" {
                    pausedUntil = Date().addingTimeInterval(5)   // brief pause after Esc
                }
                return .swallow
            }
            return .passthrough
        }
        // While an emoji picker is active, Up/Down cycle the highlighted candidate
        // instead of cancelling the session and moving the real caret.
        if inlineCommand.isActive, keyCode == 126 || keyCode == 125 {
            let delta = keyCode == 126 ? -1 : 1
            if inlineCommand.moveSelection(by: delta, caretRect: {
                AccessibilityBridge.focusedElement().flatMap { AccessibilityBridge.caretRect(of: $0) }
            }) {
                return .swallow
            }
        }
        // Navigation / editing keys that invalidate a shown suggestion but pass through.
        let navKeys: Set<Int64> = [36, 123, 124, 125, 126, 116, 121, 115, 119] // return, arrows, page/home/end
        if navKeys.contains(keyCode) {
            if inlineCommand.isActive { inlineCommand.cancel() }
            dropPendingEdits()   // the caret moves, or the message is sent
            lockedContext = nil   // a sent message changes the conversation
            // Return in a chat app usually SENDS — remember what was said, so the
            // next suggestion can continue the user's side of the conversation.
            if keyCode == 36, !flags.contains(.maskShift) {
                let bid = AccessibilityBridge.frontmostBundleId()
                if AppPolicyStore.policy(forBundleId: bid).laggyCaret {
                    commitRecentInput(bundleId: bid)
                }
            }
            clearSuggestion()
            return .passthrough
        }
        return .notControl
    }

    // MARK: - Editing

    /// An edit is about to reach the field (a keystroke the tap sees first, or text
    /// we insert): stamp the clock and remember the caret BEFORE it lands —
    /// presentation knows the field has caught up once the caret leaves it.
    private func markEdit() {
        lastKeystrokeAt = Date()
        caretAnchor = AccessibilityBridge.focusedElement().flatMap { AccessibilityBridge.caretRect(of: $0) }
    }

    /// In the tap, before the key reaches the app: the clock, the caret and the
    /// text length as they are BEFORE the edit.
    private func beforeEditDelivered() {
        let element = AccessibilityBridge.focusedElement()
        gapBeforeLastKey = Date().timeIntervalSince(lastKeystrokeAt)
        lastKeystrokeAt = Date()
        caretAnchor = element.flatMap { AccessibilityBridge.caretRect(of: $0) }
        pendingBaselineLen = element.flatMap { AccessibilityBridge.textLength(of: $0) }
    }

    private func handleEdit(chars: String, isDeletion: Bool) {
        defer { refreshHotKeys() }   // an inline command may have opened or closed
        // Freeze screen captures while typing (see ScreenContextProvider), and
        // capture once the typing pauses — otherwise a long message keeps the
        // context from before it started.
        ScreenContextProvider.shared.lastEditAt = lastKeystrokeAt
        pauseCapture?.cancel()
        let capture = DispatchWorkItem { [weak self] in
            guard let self else { return }
            let policy = AppPolicyStore.policy(forBundleId: AccessibilityBridge.frontmostBundleId(),
                                               host: AccessibilityBridge.frontmostURLHost())
            if self.usesScreenContext(for: policy) && !PowerMonitor.shared.shouldPauseCapture {
                ScreenContextProvider.shared.refreshIfStale()
            }
        }
        pauseCapture = capture
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.1, execute: capture)
        // Track focus changes to reset the fallback buffer and enable enhanced
        // accessibility for Electron/Chromium apps (Slack, VS Code, browsers…).
        let pid = NSWorkspace.shared.frontmostApplication?.processIdentifier ?? 0
        if pid != lastFocusedPID {
            lastFocusedPID = pid
            buffer = ""
            dropPendingEdits()
            if pid != 0 { AccessibilityBridge.enableEnhancedAccessibility(pid: pid) }
            updateAccessoryButton()

            // Kick off screen-memory capture right away on focus change rather than
            // waiting for the next runPrediction() cycle — otherwise the very first
            // suggestion in a freshly-focused window has no completed capture yet.
            let policy = AppPolicyStore.policy(forBundleId: AccessibilityBridge.frontmostBundleId())
            if usesScreenContext(for: policy) {
                ScreenContextProvider.shared.refreshIfStale()
            }
        }

        // Maintain fallback buffer.
        if isDeletion {
            if !buffer.isEmpty { buffer.removeLast() }
        } else {
            buffer += chars
        }

        // Inline commands (:emoji / macro) take priority over LLM suggestions.
        let commandActive = inlineCommand.handleEdit(
            chars: chars, isDeletion: isDeletion,
            caretRect: {
                AccessibilityBridge.focusedElement().flatMap { AccessibilityBridge.caretRect(of: $0) }
            })
        if commandActive {
            router.cancelInFlight()
            overlay.hide()
            session.clear()
            debounceWork?.cancel()
            return
        }

        // Type-through: when the user types exactly what the ghost predicts, keep
        // the suggestion and shrink it in place instead of killing and regenerating
        // it — stable, instant, and zero model calls for matching keystrokes.
        if !isDeletion, currentSuggestion != nil, let remainder = session.typeThrough(chars) {
            // Move the ghost past the typed characters right away (their width in
            // the field's font); the settled caret then confirms the position.
            pickerStats.record(.typedThrough)
            advanceChoices(by: chars, remainder: remainder)
            if !overlay.advance(typed: chars, remainder: remainder) { overlay.hide() }
            presentWhenSettled(suggestion: remainder, isNewSuggestion: false, allowWrap: shownAllowWrap)
            return
        }

        // Any other edit invalidates the shown suggestion. Typing (not deleting)
        // keeps a running generation alive for splicing.
        clearSuggestion(keepGeneration: !isDeletion)

        let bundleId = AccessibilityBridge.frontmostBundleId()
        let policy = AppPolicyStore.policy(forBundleId: bundleId)
        guard policy.isEnabled,
              settings.isEnabled(forBundleId: bundleId) else {
            // Once per disable, not per keystroke — a silently-dead engine has
            // repeatedly masqueraded as "autocomplete is broken".
            if !loggedDisabled {
                loggedDisabled = true
                Log.shared.info("suggestions inactive for \(bundleId ?? "?") (global enable=\(settings.isEnabled), app policy enabled=\(policy.isEnabled)) — keystrokes ignored")
            }
            return
        }
        loggedDisabled = false

        // On a word boundary: replace an emoticon, else autocorrect the finished word.
        // Never autocorrect a code editor's main surface (identifiers aren't typos).
        let autocorrectAllowed = (policy.autocorrectOverride ?? settings.autocorrectEnabled)
            && (!policy.chatPanelsOnly
                || allowedByChatPanelPolicy(policy, element: AccessibilityBridge.focusedElement(),
                                            bundleId: bundleId))
        if !isDeletion, let ch = chars.last, ch == " " || ch == "\n" {
            if !(settings.emoticonsEnabled && replaceEmoticon(boundary: ch)), autocorrectAllowed {
                maybeAutocorrect()
            }
        }

        if settings.synonymsAfterDelay { observeFocusedField() }
        guard router.current.isReady else { return }

        // The pre-keystroke text length, read in the tap (see `beforeEditDelivered`).
        // We poll until it changes.
        hostBaselineLen = pendingBaselineLen

        schedulePrediction()
    }

    /// The Cotypist presentation rule (observed live): NEVER paint a ghost while
    /// keys are streaming — Electron caret bounds lag ~0.3-0.5s during a burst, so
    /// mid-burst placement lands on stale coordinates and overlaps typed text.
    /// Waits until the typing has paused for the app's settle delay, re-reads the
    /// caret THEN, and presents. A newer keystroke re-arms the wait; a changed
    /// suggestion aborts it.
    private func presentWhenSettled(suggestion: String, isNewSuggestion: Bool,
                                    allowWrap: Bool = false, minSettle: TimeInterval? = nil,
                                    earlyOnCaretMove: Bool = true) {
        // A remainder being Tabbed through is protected — a NEW suggestion must
        // never steal its display slot (re-presents of the remainder itself come
        // through with isNewSuggestion: false).
        // Register immediately: any keystroke during the wait clears/replaces it
        // (clearSuggestion / type-through), aborting the scheduled presentation.
        guard session.register(suggestion, isNew: isNewSuggestion) else {
            Statistics.shared.record(.heldForRemainder)
            return
        }
        let policy = AppPolicyStore.policy(forBundleId: AccessibilityBridge.frontmostBundleId())
        // Electron bounds lag ~0.3s after the last keystroke; 0.4s matches the
        // observed Cotypist timing, with the occupancy/ink-band guards as backstop.
        // The settle time is a DEADLINE, not a wait: the caret is ready as soon as
        // it has left where it was before the last keystroke (native apps: one
        // read; Electron, whose bounds trail the text: two matching reads).
        let deadline: TimeInterval = minSettle ?? (policy.laggyCaret ? 0.4 : 0.12)
        let keystrokeAt = lastKeystrokeAt
        var previous: CGRect?
        var placed = false
        var retries = 0
        observeFocusedField()

        func attempt() {
            guard !placed, currentSuggestion == suggestion, keystrokeAt == lastKeystrokeAt else { return }
            let element = AccessibilityBridge.focusedElement()
            let caretRect = element.flatMap { AccessibilityBridge.caretRect(of: $0) }
            let elapsed = Date().timeIntervalSince(keystrokeAt)
            var ready = elapsed >= deadline
            // The app's caret reached where our pending keystrokes put it.
            // Re-placing a ghost already on screen: the caret's bounds must have
            // left where it was painted too (WebKit updates the caret index
            // before its bounds, and the stale rect would paint over the insert).
            let boundsMoved = isNewSuggestion || caretRect.map { rect in
                lastPaintedCaret.map { Self.caretMoved(rect, from: $0) } ?? true } == true
            if !ready, earlyOnCaretMove, let caretRect, let expected = expectedCaret, boundsMoved,
               let element, AccessibilityBridge.caretOffset(of: element) == expected {
                ready = !policy.laggyCaret || previous.map { Self.sameCaret($0, caretRect) } == true
                previous = caretRect
            } else if !ready, earlyOnCaretMove, expectedCaret == nil, let caretRect, let anchor = caretAnchor,
               Self.caretMoved(caretRect, from: anchor) {
                ready = !policy.laggyCaret || previous.map { Self.sameCaret($0, caretRect) } == true
                previous = caretRect
            }
            guard ready else {
                pendingPlacement = attempt
                DispatchQueue.main.asyncAfter(deadline: .now() + min(0.016, max(0.001, deadline - elapsed))) {
                    attempt()
                }
                return
            }
            // Retry plan: no caret from the app yet — ask again (40 / 80 / 160ms)
            // before settling for the pill.
            if caretRect == nil, retries < 3, element != nil {
                let delay = 0.04 * Double(1 << retries)
                retries += 1
                pendingPlacement = attempt
                DispatchQueue.main.asyncAfter(deadline: .now() + delay) {
                    // Only the deadline elapsed; the attempt must not be dropped
                    // as stale by a keystroke check it already passed.
                    attempt()
                }
                return
            }
            placed = true
            pendingPlacement = nil
            let windowRect = element.flatMap { ContextReader.windowRect(of: $0) }
            present(suggestion: suggestion, inlineCaret: caretRect, windowRect: windowRect,
                    policy: policy, isNewSuggestion: isNewSuggestion, allowWrap: allowWrap)
        }
        attempt()
    }

    /// A keystroke (or our own insert) reaching the field at `at` (uptime ns).
    private func recordKeystroke(chars: String, isDeletion: Bool, at: UInt64) {
        guard let read = fieldRead else { return }
        guard at > read.at else { return }   // the latest read may already contain it
        if !isDeletion {
            // Only plain text keeps the copy exact; anything else re-reads AX.
            guard !chars.isEmpty,
                  !chars.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) && $0 != "\n" && $0 != "\r" })
            else { dropPendingEdits(); return }
        }
        pendingKeys.append(PendingKey(chars: chars.replacingOccurrences(of: "\r", with: "\n"),
                                      deletion: isDeletion, at: at))
    }

    nonisolated static func uptimeNow() -> UInt64 { clock_gettime_nsec_np(CLOCK_UPTIME_RAW) }

    private static func applying(_ keys: [PendingKey], to text: String, limit: Int) -> String {
        var t = text
        for k in keys {
            if k.deletion { if !t.isEmpty { t.removeLast() } } else { t += k.chars }
        }
        return t.count > limit ? String(t.suffix(limit)) : t
    }

    /// A fresh AX read of the text before the caret, taken at `readAt`: confirm
    /// the queued keystrokes it already shows and return the text with the rest.
    private func reconcile(axInput: String, readAt: UInt64) -> String {
        let caret = AccessibilityBridge.focusedElement().flatMap(AccessibilityBridge.caretOffset)
        if let read = fieldRead {
            // Keys typed before the read may or may not be in it: find how many
            // of them (in order) turn the previous read into this one.
            let candidates = pendingKeys.prefix { $0.at < readAt }
            var matched: Int? = read.text == axInput ? 0 : nil
            var text = read.text
            for (i, key) in candidates.enumerated() {
                text = Self.applying([key], to: text, limit: expectedLimit)
                if text == axInput { matched = i + 1 }
            }
            if let matched {
                pendingKeys.removeFirst(matched)
            } else {
                if !pendingKeys.isEmpty {
                    Log.shared.debug("pending edits: field differs from the local copy — re-reading it")
                }
                pendingKeys.removeAll { $0.at < readAt }
            }
        } else {
            pendingKeys.removeAll()
        }
        fieldRead = FieldRead(text: axInput, caret: caret, at: readAt)
        return expectedInput ?? axInput
    }

    /// Forget the local copy (focus/caret moved, text changed elsewhere).
    private func dropPendingEdits() {
        fieldRead = nil
        pendingKeys.removeAll()
        scheduleSeedRead()
    }

    /// Once the field has settled after a drop (focus, click, Return), read it
    /// again: the next keystroke then has a local copy to predict from at once,
    /// instead of waiting up to 0.4s for the app to show it.
    private func scheduleSeedRead() {
        seedRead?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self, self.fieldRead == nil,
                  Date().timeIntervalSince(self.lastKeystrokeAt) > 0.15,   // typing: the prediction reads it
                  let element = AccessibilityBridge.focusedElement(),
                  !AccessibilityBridge.isSecureField(element),
                  let full = AccessibilityBridge.stringValue(of: element) else { return }
            let readAt = Self.uptimeNow()
            let caret = AccessibilityBridge.caretOffset(of: element)
            let before = AccessibilityBridge.split(full, caretUTF16: caret).before
            self.fieldRead = FieldRead(text: String(before.suffix(self.expectedLimit)), caret: caret, at: readAt)
            Log.shared.debug("pending edits: read the field ahead of typing (\(before.count) chars before the caret)")
        }
        seedRead = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.2, execute: work)
    }

    /// Line-height cache: the caret height each field usually reports. A caret
    /// far taller or shorter than that (an inflated CSS line box for one
    /// keystroke, a half-laid-out line) keeps its centre but gets the usual
    /// height; a new height that persists three times becomes the usual one.
    private var lineHeights: [String: (height: CGFloat, strikes: Int)] = [:]

    private func normalizedLineHeight(_ caret: CGRect) -> CGRect {
        guard caret.height > 2, let element = AccessibilityBridge.focusedElement() else { return caret }
        let frame = AccessibilityBridge.elementFrame(of: element)
        let key = "\(AccessibilityBridge.frontmostBundleId() ?? "?")|\(Int(frame?.minX ?? 0)),\(Int(frame?.width ?? 0))"
        guard let usual = lineHeights[key] else {
            lineHeights[key] = (caret.height, 0)
            return caret
        }
        if caret.height <= usual.height * 1.6, caret.height >= usual.height * 0.6 {
            lineHeights[key] = (usual.height * 0.8 + caret.height * 0.2, 0)
            return caret
        }
        if usual.strikes + 1 >= 3 {
            lineHeights[key] = (caret.height, 0)   // the field really changed
            return caret
        }
        lineHeights[key] = (usual.height, usual.strikes + 1)
        Log.shared.debug("placement: caret height \(Int(caret.height)) → usual \(Int(usual.height)) for this field")
        return CGRect(x: caret.minX, y: caret.midY - usual.height / 2, width: caret.width, height: usual.height)
    }

    // MARK: - Labs: pickers after a pause

    /// Watch the focused field's own notifications (re-created when focus moves).
    private func observeFocusedField() {
        guard let element = AccessibilityBridge.focusedElement() else { fieldObserver = nil; return }
        if let current = fieldObserver, CFEqual(current.element, element) { return }
        var pid: pid_t = 0
        AXUIElementGetPid(element, &pid)
        fieldObserver = AXFieldObserver(pid: pid, element: element) { [weak self] in
            MainActor.assumeIsolated {
                self?.pendingPlacement?()
                self?.selectionChanged()
            }
        }
    }

    /// The caret has left `anchor` (a typed or deleted character moved it).
    nonisolated static func caretMoved(_ caret: CGRect, from anchor: CGRect) -> Bool {
        abs(caret.maxX - anchor.maxX) >= 0.5 || abs(caret.minY - anchor.minY) >= 0.5
    }

    nonisolated static func sameCaret(_ a: CGRect, _ b: CGRect) -> Bool {
        abs(a.maxX - b.maxX) < 0.5 && abs(a.minY - b.minY) < 0.5 && abs(a.height - b.height) < 0.5
    }

    /// Wait for the keystroke to appear in the AX tree (host-publish), then predict.
    /// Polls on the main run loop without blocking; a token cancels stale schedules.
    private func schedulePrediction() {
        debounceWork?.cancel()
        scheduleToken += 1
        let token = scheduleToken
        let start = Date()

        func poll(_ delay: Double) {
            let work = DispatchWorkItem { [weak self] in
                guard let self, token == self.scheduleToken else { return }
                let elapsed = Date().timeIntervalSince(start)
                // With a local copy of the field, there's nothing to wait for.
                if self.expectedInput != nil || self.hostPublished() || elapsed > 0.4 {
                    self.runPrediction()
                } else {
                    poll(0.025)
                }
            }
            debounceWork = work
            DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
        }

        // Every app predicts as soon as the keystroke lands in the field: a newer
        // keystroke cancels the generation in flight (the engine's request gate),
        // so mid-burst requests never queue up behind each other, and the
        // stale-result guard drops anything the field has moved past.
        poll(0.02)
    }

    /// If the token just before the boundary is a known emoticon (":-)"), replace it
    /// with the emoji. Returns true if a replacement was made.
    private func replaceEmoticon(boundary: Character) -> Bool {
        guard buffer.count >= 2 else { return false }
        let withoutBoundary = String(buffer.dropLast())
        guard let token = withoutBoundary.split(whereSeparator: { $0 == " " || $0 == "\n" }).last,
              let emoji = Emoticons.emoji(for: String(token)) else { return false }
        let deleteCount = token.count + 1   // token + boundary
        buffer = String(buffer.dropLast(deleteCount)) + emoji + String(boundary)
        DispatchQueue.main.async {
            self.dropPendingEdits()   // text changed other than by typing
            TextInserter.backspace(count: deleteCount)
            TextInserter.insert(emoji + String(boundary), strategy: .keystroke)
        }
        return true
    }

    /// Correct the word just before the trailing boundary in the buffer, if SymSpell
    /// finds a confident fix. Applied asynchronously and only if the buffer tail is
    /// still intact (the user hasn't typed past it).
    private func maybeAutocorrect() {
        // buffer currently ends with the boundary char just typed.
        guard buffer.count >= 4 else { return }
        let withoutBoundary = String(buffer.dropLast())
        guard let word = withoutBoundary.split(whereSeparator: { $0 == " " || $0 == "\n" }).last,
              word.count >= 3, word.allSatisfy({ $0.isLetter }) else { return }
        let wordStr = String(word)
        let boundary = String(buffer.last!)
        let expectedSuffix = wordStr + boundary

        // Don't touch secure fields.
        if let f = AccessibilityBridge.focusedElement(), AccessibilityBridge.isSecureField(f) { return }

        SpellChecker.shared.correct(wordStr, language: settings.autocorrectLanguage) { [weak self] corrected in
            guard let self, let corrected else { return }
            guard self.buffer.hasSuffix(expectedSuffix) else { return }  // tail unchanged
            let deleteCount = expectedSuffix.count
            self.buffer = String(self.buffer.dropLast(deleteCount)) + corrected + boundary
            self.dropPendingEdits()   // text changed other than by typing
            TextInserter.backspace(count: deleteCount)
            TextInserter.insert(corrected + boundary, strategy: .keystroke)
            Log.shared.debug("autocorrect: \(wordStr) -> \(corrected)")
        }
    }

    /// Trims the suggestion's tail when it duplicates the text already after the
    /// caret ("…later today?" suggested while "?" already follows → drop the "?").
    /// Longest overlap wins, capped to keep the scan cheap.
    nonisolated static func trimSuffixOverlap(_ suggestion: String, afterCursor: String) -> String {
        let after = afterCursor.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !after.isEmpty, !suggestion.isEmpty else { return suggestion }
        let maxLen = min(20, min(suggestion.count, after.count))
        for len in stride(from: maxLen, through: 1, by: -1) {
            let candidate = String(after.prefix(len))
            guard suggestion.hasSuffix(candidate) else { continue }
            // Short overlaps of ordinary letters ("e" == "e") are coincidence, not
            // duplication — only trim them when they're punctuation.
            if len < 3 && candidate.contains(where: { $0.isLetter || $0.isNumber }) { continue }
            return String(suggestion.dropLast(len))
        }
        return suggestion
    }

    /// Gate junk predictions: need at least a couple of meaningful characters and a
    /// sensible boundary (don't fire mid-URL or right after a bare `/@`).
    nonisolated static func shouldPredict(_ input: String) -> Bool {
        let trimmed = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.count >= 2 else { return false }
        
        // Wait for at least 1 word on the current line before predicting (or a very long first word).
        let currentLine = input.split(separator: "\n", omittingEmptySubsequences: false).last ?? ""
        let lineTrimmed = currentLine.trimmingCharacters(in: .whitespaces)
        guard lineTrimmed.contains(where: { $0.isWhitespace }) || lineTrimmed.count >= 3 else { return false }
        if let last = input.last, "/@".contains(last) { return false }
        if let lastWord = input.split(whereSeparator: { $0 == " " || $0 == "\n" }).last {
            if lastWord.contains("://") { return false }
            // Typing an email address (content-based backstop for credential
            // fields the AX label check can't identify): "x@y" mid-word. A chat
            // @mention has nothing before the "@" and stays allowed.
            if let at = lastWord.firstIndex(of: "@"), at != lastWord.startIndex,
               lastWord.index(after: at) != lastWord.endIndex {
                return false
            }
        }
        return true
    }

    /// True once the field's AX text reflects the latest keystroke (or AX text isn't
    /// available, in which case the keystroke buffer is the source of truth).
    private func hostPublished() -> Bool {
        guard let baseline = hostBaselineLen,
              let element = AccessibilityBridge.focusedElement(),
              let len = AccessibilityBridge.textLength(of: element) else {
            return true
        }
        // After a Tab-accept, synthesized multi-char inserts land incrementally —
        // wait for the whole insert, not just the first character.
        if let expected = hostExpectedLen { return len >= expected }
        return len != baseline
    }

    private func runPrediction() {
        guard isRunning, settings.isEnabled, pickerTarget == nil, !isPaused,
              let field = AccessibilityBridge.focusedElement(),
              !AccessibilityBridge.isSecureField(field), !AccessibilityBridge.isCredentialField(field) else { return }
        let front = NSWorkspace.shared.frontmostApplication
        let frontApp = front?.localizedName
        let bundleId = front?.bundleIdentifier
        // Domain-specific overrides (browsers): most specific policy wins.
        let host = AccessibilityBridge.frontmostURLHost()
        let policy = AppPolicyStore.policy(forBundleId: bundleId, host: host)
        guard policy.isEnabled else { return }

        // The user is Tabbing through a suggestion word-by-word — the remainder
        // on screen must not be recomputed out from under them. But if the field
        // has emptied under the hold (message sent without a keystroke), the
        // remainder belongs to the sent text — drop it and continue normally.
        if session.isProtectingRemainder {
            let fieldText = AccessibilityBridge.focusedElement()
                .flatMap { AccessibilityBridge.stringValue(of: $0) } ?? ""
            if fieldText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                clearSuggestion()
            } else {
                Statistics.shared.record(.heldForRemainder)
                return
            }
        }

        // Paused after Escape.
        if let until = pausedUntil, Date() < until { return }
        // On battery, "only on demand": suggestions just from the force-activate shortcut.
        if PowerMonitor.shared.onBattery, settings.batteryOnDemandOnly, !forceNextPrediction { return }

        // Per-domain disable (browsers).
        if !settings.disabledDomains.isEmpty, let host = AccessibilityBridge.frontmostURLHost(),
           settings.disabledDomains.contains(where: { host == $0 || host.hasSuffix("." + $0) }) {
            Log.shared.debug("predict skipped: disabled domain \(host)")
            return
        }

        // Screen memory (throttled, off the typing path), unless this app opts out or
        // we're conserving battery. App recipes never override global consent.
        let screenContextEnabled = usesScreenContext(for: policy)
        if screenContextEnabled && !PowerMonitor.shared.shouldPauseCapture {
            ScreenContextProvider.shared.refreshIfStale()
        }
        _ = frontApp
        // One cap for both the fetch and the prompt budget so they can't diverge.
        // Host-aware: in browsers, only same-site entries count as current context.
        let screenCap = policy.screenContextCap ?? AppPolicyStore.defaultContextCap
        var screenContext = screenContextEnabled
            ? ScreenContextProvider.shared.contextText(for: bundleId, cap: screenCap, host: host) : ""
        if screenContextEnabled {
            let app = bundleId ?? ""
            // A thin capture (still loading, mostly chrome) isn't worth holding
            // on to once a fuller one exists.
            let thin = screenContext.count >= 200 && (lockedContext?.text.count ?? 0) < screenContext.count / 2
            if let locked = lockedContext, locked.app == app, locked.host == host,
               gapBeforeLastKey < 2.0, !locked.text.isEmpty, !thin {
                screenContext = locked.text   // mid-message: the context it started with
            } else {
                lockedContext = (app, host, screenContext)
            }
            // A chat's first conversation capture is on its way: wait for it
            // (once, at most 0.3s) — a suggestion from the window title alone is
            // a guess. The capture's arrival re-kicks prediction.
            let waitKey = app + "|" + (host ?? "")
            if waitedForContext?.key != waitKey { waitedForContext = (waitKey, Date()) }
            if screenContext.isEmpty, policy.forceScreenContext, ScreenContextProvider.shared.isCapturing,
               let started = waitedForContext?.since, Date().timeIntervalSince(started) < 0.3 {
                if awaitingFirstContext { return }   // already waiting; the capture or timer re-kicks
                awaitingFirstContext = true
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { [weak self] in
                    guard let self, self.awaitingFirstContext else { return }
                    self.awaitingFirstContext = false
                    self.lastPredictedPrompt = ""
                    self.schedulePrediction()
                }
                Log.shared.debug("predict: waiting for the first conversation capture")
                return
            }
            awaitingFirstContext = false
        }
        expectedLimit = policy.inputContextChars ?? AppSettings.inputContextChars
        let readAt = Engine.uptimeNow()
        var ctx = ContextReader.gather(
            fallbackBuffer: buffer,
            screenContext: screenContext,
            inputChars: expectedLimit,
            wantsDocumentHead: AppSafetyPolicy.screenContextEnabled && policy.documentProfile)
        let current = reconcile(axInput: ctx.input, readAt: readAt)
        if current != ctx.input {
            ctx.input = current
            ctx.dedupKey += "|pending|" + current
        }
        // Terminals: only an AI agent's prompt gets suggestions, and only its
        // input is continued (Cotypist hides completions otherwise).
        if policy.terminalAgentOnly {
            guard let typed = TerminalPrompt.input(before: ctx.input) else {
                if currentSuggestion != nil { clearSuggestion() }
                Log.shared.debug("predict skipped: no agent prompt detected in the terminal")
                return
            }
            ctx.input = typed
            ctx.afterCursor = ""
            ctx.hasInput = !typed.isEmpty
            ctx.dedupKey += "|agent"
        }

        // Google Docs renders to canvas — AX text is unavailable until the user
        // enables its accessibility mode. Tell them ONCE how to fix it.
        if !settings.didShowGoogleDocsHint,
           let host = AccessibilityBridge.frontmostURLHost(), host.hasSuffix("docs.google.com"),
           let focused = ctx.focused, AccessibilityBridge.stringValue(of: focused) == nil {
            settings.didShowGoogleDocsHint = true
            overlay.showHUD(text: "Google Docs: turn on View ▸ Show accessibility (⌘⌥Z) to get suggestions",
                            windowRect: ctx.focused.flatMap { ContextReader.windowRect(of: $0) })
            DispatchQueue.main.asyncAfter(deadline: .now() + 7) { [weak self] in
                guard let self, self.currentSuggestion == nil else { return }
                self.overlay.hide()
            }
            return
        }

        guard ctx.hasInput, forceNextPrediction || Engine.shouldPredict(ctx.input) else {
            // An empty field with a ghost still painted means the text left the
            // field without a keystroke (send click, programmatic clear) — the
            // suggestion belongs to text that no longer exists.
            if !ctx.hasInput, currentSuggestion != nil { clearSuggestion() }
            return
        }


        // Require an actual focused element — like Cotypist, never suggest when
        // nothing is focused/selected (even if the keystroke buffer has text, e.g.
        // from typing over a non-text control or between fields).
        guard ctx.focused != nil else {
            Log.shared.debug("predict skipped: no focused element")
            return
        }

        // Small fields (search boxes, single-word inputs) get no suggestions,
        // Cotypist's thresholds: ≥ 6400 pt² and at least 32pt tall or 300pt wide.
        if !policy.ignoreSizeThresholds, let f = ctx.focused, let frame = AccessibilityBridge.elementFrame(of: f),
           !Engine.fieldIsLargeEnough(frame) {
            Log.shared.debug("predict skipped: field too small (\(Int(frame.width))×\(Int(frame.height)))")
            return
        }

        // Code editors: only sidebar chat inputs, never the main editor.
        guard allowedByChatPanelPolicy(policy, element: ctx.focused, bundleId: bundleId) else { return }

        // Per-app temporary pause (shortcut-toggled, a few minutes).
        if let bid = bundleId, let until = pausedApps[bid] {
            if Date() < until { return }
            pausedApps[bid] = nil
        }

        // Never autocomplete a password field.
        if policy.excludesSecureField, let f = ctx.focused, AccessibilityBridge.isSecureField(f) {
            Log.shared.debug("predict skipped: secure field in \(bundleId ?? "?")")
            return
        }
        // …or the plain-text half of a login/payment form (email, username, OTP,
        // card number): suggestions there are noise at best.
        if let f = ctx.focused, AccessibilityBridge.isCredentialField(f) {
            Log.shared.debug("predict skipped: credential field in \(bundleId ?? "?")")
            return
        }

        // Per-app "mid-line completions" override.
        if !forceNextPrediction, !policy.allowsMidLine, let f = ctx.focused,
           AccessibilityBridge.hasTextAfterCaret(of: f) {
            Log.shared.debug("predict skipped: mid-line disabled for \(bundleId ?? "?")")
            return
        }

        // Remember the field's AX text — commitRecentInput reads this when the
        // message is sent (the keystroke buffer alone is lossy).
        let writingSnapshot = policy.terminalAgentOnly
            ? ctx.writingSnapshot.flatMap { TerminalPrompt.input(before: $0) }
            : ctx.writingSnapshot
        if let bid = bundleId, learnsFromWriting(bid, host: host),
           let snapshot = writingSnapshot, !snapshot.isEmpty {
            lastAXInput = (bid, snapshot, ctx.windowTitle, host)
        } else {
            lastAXInput = nil
        }

        // Skip redundant work if nothing changed since the last prediction.
        if ctx.dedupKey == lastPredictedPrompt { return }
        lastPredictedPrompt = ctx.dedupKey

        // A generation for an earlier prefix of this text is still running: let it
        // finish (it's at most ~100ms away) and splice its result, rather than
        // cancel it and start over.
        if let running = inFlight, ctx.input != running.input, ctx.input.hasPrefix(running.input) {
            deferredWhileInFlight = true
            lastPredictedPrompt = ""   // the follow-up run must not be deduped
            return
        }

        let engine = router.current
        let clipboard = settings.useClipboardContext ? freshClipboardText() : ""
        var req = CompletionRequest(
            beforeCursor: ctx.input,
            afterCursor: ctx.afterCursor,
            screenContext: screenContext,
            clipboard: clipboard,
            documentStart: ctx.documentStart,
            screenIsConversation: policy.transcriptViaAX,
            maxWords: (PowerMonitor.shared.onBattery && settings.batteryShorterCompletions)
                ? AppSettings.shorterWords(for: settings.completionLength) : settings.maxWords)
        applyWriterContext(&req, appName: frontApp, policy: policy)
        req.windowTitle = ctx.windowTitle
        req.fieldPlaceholder = ctx.placeholder
        req.learnsFromWriting = bundleId.map { learnsFromWriting($0, host: host) } ?? false
        Log.shared.debug("predict app=\(bundleId ?? "?") engine=\(engine.displayName) focused=\(ctx.focused != nil) screenCtx=\(screenContext.count) inputTail=\"\(String(ctx.input.suffix(40)))\"")
        let startedAt = DispatchTime.now()
        let revision = privacyRevision
        let token = scheduleToken
        let page = host == nil ? nil : ctx.focused.flatMap(AccessibilityBridge.pageURL)

        Task { [weak self] in
            guard let self, self.privacyRevision == revision, self.scheduleToken == token else { return }
            // Completing a misspelling is never what the user wants — skip the
            // generation while the word being typed looks like a typo (opt-out via
            // Settings ▸ Text Tools). Like Cotypist, only the CURRENT word counts:
            // finished words (slang, other languages, names) never block. It must
            // also be 4+ letters, lowercase, and not the start of any word on
            // screen or earlier in the text.
            if self.settings.skipOnTypo, let (token, isPartial) = Engine.typoCheckToken(ctx.input),
               isPartial, Engine.partialMayBeTypo(token, context: ctx.input + "\n" + screenContext) {
                let typo = await SpellChecker.shared.isLikelyTypo(
                    word: token, isPartial: isPartial, language: self.settings.autocorrectLanguage)
                guard self.privacyRevision == revision else { return }
                if typo {
                    Log.shared.debug("predict -> (typo before caret, skipped: \"\(token)\")")
                    Statistics.shared.record(.gatedTypo)
                    return
                }
            }
            guard self.privacyRevision == revision, self.isRunning, self.scheduleToken == token,
                  self.pickerTarget == nil else { return }
            Statistics.shared.record(.requested)
            self.inFlightCounter += 1
            let id = self.inFlightCounter
            self.inFlight = (ctx.input, id)
            let result = await engine.predict(req)
            guard self.privacyRevision == revision else { return }
            guard self.inFlight?.id == id else { return }
            self.inFlight = nil
            guard self.pickerTarget == nil, self.isRunning else { return }
            await self.handlePredictionResult(
                result: result, requestedElement: ctx.focused, window: ctx.window, page: page,
                req: req, ctxInput: ctx.input, policy: policy, startedAt: startedAt, revision: revision)
            // Typing that waited on this generation: if the splice didn't produce
            // a ghost, predict for what's in the field now.
            if self.deferredWhileInFlight, self.inFlight == nil {
                self.deferredWhileInFlight = false
                if self.currentSuggestion == nil { self.schedulePrediction() }
            }
        }
    }

    /// A half-typed word worth checking against the dictionary: long enough to
    /// judge, not capitalised (names), and not the start of any word already in
    /// the context (names and jargon the dictionary doesn't know).
    nonisolated static func partialMayBeTypo(_ partial: String, context: String) -> Bool {
        guard partial.count >= 4, partial.first?.isLowercase == true else { return false }
        let lower = partial.lowercased()
        let earlier = context.lowercased().dropLast(partial.count)
        return !earlier.split(whereSeparator: { !$0.isLetter }).contains { $0.hasPrefix(lower) }
    }

    /// Cotypist's minimum field size for suggestions.
    /// A hidden-input editor's caret-sized textarea doesn't say how big the
    /// editor is, so it passes.
    nonisolated static func fieldIsLargeEnough(_ frame: CGRect) -> Bool {
        if frame.width < 4 || frame.height < 4 { return true }
        return frame.width * frame.height >= 6400 && (frame.height >= 32 || frame.width >= 300)
    }

    /// What's left of `suggestion` (made for `requested`) once the field holds
    /// `current` — when the user typed exactly its start. nil when they typed
    /// something else, deleted, or used it up.
    nonisolated static func splice(_ suggestion: String, requested: String, current: String) -> String? {
        guard current != requested, current.hasPrefix(requested) else { return nil }
        let typed = current.dropFirst(requested.count)
        guard suggestion.hasPrefix(typed), suggestion.count > typed.count else { return nil }
        return String(suggestion.dropFirst(typed.count))
    }

    /// The token the typo gate should inspect: the trailing letter-run when the caret
    /// is mid-word (`isPartial`), or the last completed word right after a boundary.
    /// Returns nil when there's nothing meaningful to check (punctuation, digits…).
    nonisolated static func typoCheckToken(_ input: String) -> (String, Bool)? {
        guard let last = input.last else { return nil }
        if last.isLetter {
            let partial = String(input.reversed().prefix { $0.isLetter }.reversed())
            return partial.isEmpty ? nil : (partial, true)
        }
        guard last == " " || last == "\n" else { return nil }
        let trimmed = String(input.dropLast())
        guard let word = trimmed.split(whereSeparator: { $0 == " " || $0 == "\n" }).last else { return nil }
        let cleaned = String(word).trimmingCharacters(in: .punctuationCharacters)
        return cleaned.isEmpty ? nil : (cleaned, false)
    }

    /// Post-processing for a finished suggestion (already exact insertion text):
    /// after-cursor duplicate trim, staleness/remainder/repeat checks via the
    /// session, then presentation.
    private func handlePredictionResult(result: LlamaEngine.Prediction?, requestedElement: AXUIElement?,
                                        window: AXUIElement?, page: URL?, req: CompletionRequest, ctxInput: String,
                                        policy: AppPolicy, startedAt: DispatchTime, revision: PrivacyRevision) async {
        guard privacyRevision == revision, let requestedElement,
              let focused = AccessibilityBridge.focusedElement(), CFEqual(focused, requestedElement) else { return }
        let raw = result?.text
        let elapsedMs = (DispatchTime.now().uptimeNanoseconds - startedAt.uptimeNanoseconds) / 1_000_000
        if settings.verboseLog {
            Log.shared.debug("predict raw model output (pre-post-processing): \(raw.map { "\"\($0)\"" } ?? "nil")")
        }
        // nil: superseded by newer input, below the confidence bar, or nothing likely.
        guard let raw, !raw.isEmpty else {
            if let result, result.suitableForPause, currentSuggestion == nil {
                choiceSeed = ChoiceSeed(element: requestedElement, window: window, page: page,
                                        before: ctxInput, after: req.afterCursor,
                                        words: result.words, automatic: true)
                armAlternatives()
            }
            Log.shared.debug("predict -> (no suggestion) (\(elapsedMs)ms)")
            return
        }
        var suggestion = raw
        guard !suggestion.isEmpty else { return }

        // Don't duplicate what already follows the caret ("?" suggested when a "?"
        // is already there).
        suggestion = Engine.trimSuffixOverlap(suggestion, afterCursor: req.afterCursor)
        guard !suggestion.isEmpty else {
            Log.shared.debug("predict -> (entirely duplicated after-cursor text) (\(elapsedMs)ms)")
            Statistics.shared.record(.rejectedSuffixOverlap)
            return
        }

        // Reject a prediction that merely regenerates the text just accepted via Tab
        // (happens when the speculative refetch still raced the insert into the AX
        // tree — the accepted text isn't in the prefix yet, so stripEcho misses it).
        if session.evaluate(suggestion, requestedInput: ctxInput, currentInput: ctxInput) == .repeatOfAccepted {
            Log.shared.debug("predict -> (repeat of accepted text rejected) (\(elapsedMs)ms)")
            Statistics.shared.record(.rejectedRepeatAccepted)
            return
        }


        // The field may have changed while the model was generating (more typing,
        // deletions, Cmd+A wipe) — a result for stale input must never be shown.
        // Same guard the late-coalesced path has always had.
        let readAt = Engine.uptimeNow()
        var fresh = ContextReader.gather(fallbackBuffer: buffer, screenContext: req.screenContext,
                                         inputChars: expectedLimit)
        fresh.input = reconcile(axInput: fresh.input, readAt: readAt)
        if policy.terminalAgentOnly { fresh.input = TerminalPrompt.input(before: fresh.input) ?? "" }
        // Splice: the user typed ahead, and what they typed is the start of this
        // suggestion — show the rest of it for the text as it is now.
        var requestedInput = ctxInput
        if let tail = Engine.splice(suggestion, requested: ctxInput, current: fresh.input) {
            Log.shared.debug("predict -> spliced \"\(suggestion)\" → \"\(tail)\" after typing ahead")
            suggestion = tail
            requestedInput = fresh.input
        }
        switch session.evaluate(suggestion, requestedInput: requestedInput, currentInput: fresh.input) {
        case .present:
            break
        case .stale(let rekick):
            Log.shared.debug("predict -> (input changed during generation, discarded) (\(elapsedMs)ms)")
            Statistics.shared.record(.discardedStale)
            // Re-kick for the CURRENT input — without this, a burst whose requests
            // were all stale ends with the model idle and no suggestion ever shown.
            // (Not while a remainder is being Tabbed through: the "changed" input
            // is the accepted word itself.)
            if rekick { schedulePrediction() }
            return
        case .held:
            Statistics.shared.record(.heldForRemainder)
            return
        case .repeatOfAccepted:
            Statistics.shared.record(.rejectedRepeatAccepted)
            return
        case .empty:
            return
        }

        Log.shared.debug("predict -> \"\(suggestion)\" (\(elapsedMs)ms)")
        // Wrapped (multi-line) ghost is only safe when nothing follows the caret —
        // otherwise the wrapped lines paint over the user's own text below.
        let allowWrap = req.afterCursor.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        // Placement resolves inside the settle gate: presentation waits for a
        // typing pause and reads the caret THEN (mid-burst reads are stale).
        presentWhenSettled(suggestion: suggestion, isNewSuggestion: true, allowWrap: allowWrap)
        startLookahead(after: suggestion, input: requestedInput, request: req)
        let runners = requestedInput == ctxInput ? Array(result?.words.dropFirst() ?? []) : []
        choiceSeed = ChoiceSeed(element: requestedElement, window: window, page: page,
                                        before: requestedInput, after: req.afterCursor,
                                words: [suggestion] + runners, automatic: true)
        armAlternatives()
    }

    /// Compute the continuation of `input + suggestion` while `suggestion` is shown.
    private func startLookahead(after suggestion: String, input: String, request: CompletionRequest) {
        var ahead = request
        ahead.beforeCursor = input + suggestion
        ahead.afterCursor = ""
        ahead.speculative = true
        let entry = Lookahead(after: suggestion, input: input + suggestion, request: ahead, text: nil)
        lookahead = entry
        let engine = router.current
        let revision = privacyRevision
        Task { [weak self] in
            guard let self, self.privacyRevision == revision else { return }
            guard self.pickerTarget == nil, self.lookahead?.input == entry.input,
                  self.currentSuggestion == suggestion else { return }
            let text = await engine.complete(ahead)
            guard self.privacyRevision == revision, self.lookahead?.input == entry.input,
                  self.lookahead?.after == suggestion else { return }
            self.lookahead?.text = text ?? ""
            if let text { Log.shared.debug("lookahead: after \"\(suggestion)\" → \"\(text)\"") }
        }
    }

    /// Display the suggestion: inline ghost text when we have precise caret bounds,
    /// otherwise a HUD pill anchored to the focused window (Electron/Catalyst apps).
    private func present(suggestion: String, inlineCaret: CGRect?, windowRect: CGRect?,
                         policy: AppPolicy? = nil, isNewSuggestion: Bool = true,
                         allowWrap: Bool = false) {
        // Re-present paths don't carry a policy — resolve the frontmost app's so
        // per-app presentation rules (bubble vs inline) always apply.
        let policy = policy ?? AppPolicyStore.policy(forBundleId: AccessibilityBridge.frontmostBundleId())
        // A remainder being Tabbed through owns the display slot (see
        // presentWhenSettled — this is the direct-call backstop).
        if isNewSuggestion, session.text == suggestion {
            // Already registered by presentWhenSettled.
        } else {
            guard session.register(suggestion, isNew: isNewSuggestion) else { return }
        }
        if isNewSuggestion { Statistics.shared.recordShown() }
        shownAllowWrap = allowWrap
        // Text mirror (per-app opt-in): preview the line + suggestion in a
        // floating mirror instead of placing ghost text in the field.
        if policy.textMirror {
            let element = AccessibilityBridge.focusedElement()
            let anchor = element.flatMap { AccessibilityBridge.elementFrame(of: $0) }
                ?? inlineCaret.map { CGRect(x: $0.minX - 200, y: $0.minY, width: 400, height: $0.height) }
                ?? windowRect.map { CGRect(x: $0.minX + 40, y: $0.maxY - 120, width: $0.width - 80, height: 40) }
            let before = expectedInput
                ?? element.flatMap { AccessibilityBridge.textBeforeCaret(of: $0, maxChars: 120) } ?? ""
            let line = String(before.split(separator: "\n", omittingEmptySubsequences: false).last ?? "")
            if let anchor {
                overlay.showMirror(typedTail: line, suggestion: suggestion, fieldRect: anchor,
                                   opacity: settings.ghostOpacity)
            } else {
                overlay.showHUD(text: suggestion, windowRect: windowRect)
            }
            return
        }
        if var caretRect = inlineCaret {
            caretRect = normalizedLineHeight(caretRect)
            // The field's own font and text colour, as the app reports them over AX
            // (AXFont / AXForegroundColor); a caret-height guess only when it doesn't.
            let element = AccessibilityBridge.focusedElement()
            let caret = element.flatMap { AccessibilityBridge.caretOffset(of: $0) } ?? 0
            let style = element.flatMap { AccessibilityBridge.textStyle(of: $0, caret: caret) }
            let elementFrame = element.flatMap { AccessibilityBridge.elementFrame(of: $0) }
            // One placement record per field: app + input box + line height (the
            // window title changes per browser tab and would force refits).
            let fitKey = [AccessibilityBridge.frontmostBundleId() ?? "?",
                          "\(Int(caretRect.height.rounded()))",
                          "\(Int(elementFrame?.minX ?? 0)),\(Int(elementFrame?.minY ?? 0)),\(Int(elementFrame?.width ?? 0))"].joined(separator: "|")
            var base = style?.font ?? NSFont.systemFont(ofSize: max(11, caretRect.height * policy.fontSizeRatio))
            // Size-only reports (Chromium): the family measured for this field.
            if let style, !style.familyKnown, let family = fieldFamily[fitKey],
               let matched = NSFontManager.shared.font(withFamily: family, traits: [], weight: 5,
                                                       size: style.font.pointSize) {
                base = matched
            }
            let font = policy.fontFactor == 1 ? base
                : NSFont(descriptor: base.fontDescriptor, size: base.pointSize * policy.fontFactor) ?? base
            let anchored = caretRect.offsetBy(dx: 0, dy: policy.verticalOffset)
            Log.shared.debug("placement app=\(AccessibilityBridge.frontmostBundleId() ?? "?") caretRect=\(caretRect) axFont=\(style.map { "yes(\($0.font.fontName) \($0.font.pointSize)pt\($0.familyKnown ? "" : ", size only"))" } ?? "no, using \(base.pointSize)pt heuristic") axColor=\(style?.color != nil ? "yes" : "no") fontFactor=\(policy.fontFactor) verticalOffset=\(policy.verticalOffset)")
            var color = style?.color
            if color == nil, settings.useScreenshotAppearance {
                GhostAppearanceProbe.shared.refresh(caretRect: caretRect)
                color = GhostAppearanceProbe.shared.current?.ghostColor
            }
            // Wrapped (multi-line) ghost only with positive evidence the caret is at
            // the end of the text — otherwise wrapped lines would cover the user's.
            let caretAtEnd = element.map(AccessibilityBridge.caretConfirmedAtEnd) == true
            let fieldRect = (allowWrap && caretAtEnd) ? elementFrame : nil
            let leftX = fieldRect == nil ? nil
                : element.flatMap { AccessibilityBridge.visualLineStartX(of: $0, caret: caret)
                    ?? AccessibilityBridge.paragraphLeftX(of: $0, caret: caret) }
            // Clamp the ghost to the text INPUT BOX's right edge, not just the
            // window's — composers are narrower than their windows.
            let boxRight: CGFloat? = {
                var limit = windowRect.map { $0.maxX - 8 }
                if let f = elementFrame, f.width >= 60, f.width <= 2400,
                   f.insetBy(dx: -8, dy: -8).contains(CGPoint(x: anchored.midX, y: anchored.midY)) {
                    limit = min(limit ?? f.maxX - 6, f.maxX - 6)
                }
                return limit
            }()

            /// The fitted font, with the app's size adjustment applied.
            func fittedFont(_ fit: FieldFitCache.Fit) -> NSFont {
                guard policy.fontFactor != 1 else { return fit.font }
                return NSFont(descriptor: fit.font.fontDescriptor, size: fit.font.pointSize * policy.fontFactor)
                    ?? fit.font
            }

            // Paint at a specific caret rect, font and baseline (nil: derived from
            // the caret box) — the occupancy retry must render where it verified.
            let paint: (CGRect, NSFont, NSColor?, CGFloat?) -> Void = { [weak self] rect, useFont, useColor, baseline in
                guard let self else { return }
                let shown = self.overlay.showInline(
                    text: suggestion, at: rect, font: useFont,
                    opacity: self.settings.ghostOpacity,
                    color: policy.greySuggestion ? nil : (useColor ?? color),
                    maxRightX: boxRight, fieldRect: fieldRect, leftX: leftX,
                    baseline: baseline)
                if !shown {
                    // No room for even a couple of characters inline — HUD pill.
                    self.overlay.showHUD(text: suggestion, windowRect: windowRect)
                }
                self.lastPaintedCaret = rect
                Log.shared.debug("ghost painted \(Int(Date().timeIntervalSince(self.lastKeystrokeAt) * 1000))ms after the last edit")
            }
            /// AX-styled baseline: the caret-box estimate plus this field's measured
            /// correction, once known.
            let styledBaseline: (CGRect) -> CGFloat = { [weak self] rect in
                SuggestionOverlay.defaultBaseline(caret: rect, font: font)
                    + (self?.baselineAdjust[fitKey] ?? 0)
            }

            guard isNewSuggestion else {
                // Re-paint (type-through, Tab remainder): same font and baseline as
                // the field's first paint, so nothing flips between words.
                if style != nil {
                    paint(anchored, font, nil, styledBaseline(anchored))
                } else if let fit = FieldFitCache.shared.cached(key: fitKey) {
                    paint(anchored, fittedFont(fit), fit.textColor, anchored.minY + fit.baselineOffset)
                } else {
                    paint(anchored, font, nil, nil)
                }
                return
            }

            // Final occupancy check: AX caret geometry sometimes lies (stale
            // selection index, wrong y on wrapped lines in Electron) — before
            // painting inline, look at the actual PIXELS where the ghost would go.
            // Occupied → retry once at a freshly-read caret; still occupied → HUD.
            // Unknown → trust AX.
            // Skipped when AX vouches for the caret: nothing follows it in the text,
            // the app reports its text style, and the caret has moved off where it
            // was before the keystroke (so it isn't stale) — then there's nothing
            // the strip could reveal, and the screenshot would only cost time.
            let trustedCaret = caretAtEnd && style != nil
                && (caretAnchor.map { Self.caretMoved(caretRect, from: $0) } ?? false)
            if !trustedCaret { overlay.hide() }   // our own ghost must not trip the check
            Task { [weak self] in
                guard let self else { return }
                // Stop the strip well short of the input box's right edge — trailing
                // controls (send buttons, icons) live there and read as "occupied".
                func stripRight(of rect: CGRect) -> CGRect? {
                    var width: CGFloat = 120
                    if let boxRight { width = min(width, boxRight - 40 - (rect.maxX + 2)) }
                    guard width >= 24 else { return nil }   // too cramped to judge — trust AX
                    return CGRect(x: rect.maxX + 2, y: rect.minY + 2,
                                  width: width, height: max(rect.height - 4, 6))
                }
                func checkOccupied(_ rect: CGRect) async -> Bool? {
                    guard let strip = stripRight(of: rect) else { return nil }
                    return await GhostAppearanceProbe.hasTextPixels(in: strip)
                }
                var target = anchored
                var occupied = trustedCaret ? false : await checkOccupied(target)
                guard self.currentSuggestion == suggestion else { return }   // stale
                if occupied == true {
                    try? await Task.sleep(nanoseconds: 250_000_000)
                    guard self.currentSuggestion == suggestion else { return }
                    // Re-read the caret — the bounds may have settled by now — and
                    // both CHECK and PAINT at that fresh position.
                    target = (AccessibilityBridge.focusedElement()
                        .flatMap { AccessibilityBridge.caretRect(of: $0) } ?? anchored)
                        .offsetBy(dx: 0, dy: policy.verticalOffset)
                    occupied = await checkOccupied(target)
                    guard self.currentSuggestion == suggestion else { return }
                    if occupied == true {
                        // Never paint a ghost over real pixels; the HUD pill is
                        // anchored to the window, so it can't overlap the text.
                        Log.shared.debug("placement: strip still occupied — showing HUD pill instead")
                        Statistics.shared.record(.occupiedFallback)
                        self.overlay.showHUD(text: suggestion, windowRect: windowRect)
                        return
                    }
                }

                // The left strip of real text, for measuring the baseline.
                let leftStrip = CGRect(x: max(0, target.minX - 180), y: target.minY - 3,
                                       width: min(170, target.minX), height: target.height + 6)

                // Best: the app told us its font and colour. Paint now; measure this
                // field's baseline once from the real glyphs and correct if needed.
                if let style {
                    paint(target, font, nil, styledBaseline(target))
                    guard self.settings.useScreenshotAppearance else { return }
                    // Size-only report: measure the family once (size fixed), which
                    // also gives the exact baseline.
                    if !style.familyKnown, self.fieldFamily[fitKey] == nil,
                       self.familyTried.insert(fitKey).inserted {
                        let lineText = element.flatMap { AccessibilityBridge.textBeforeCaret(of: $0, maxChars: 120) } ?? ""
                        if let fit = await FieldFitCache.shared.fit(
                            caret: target, fieldFrame: elementFrame, key: fitKey + "|family", lineText: lineText,
                            verbose: self.settings.verboseLog, knownSize: style.font.pointSize),
                           fit.familyMatched, let family = fit.font.familyName {
                            guard self.currentSuggestion == suggestion else { return }
                            self.fieldFamily[fitKey] = family
                            let matched = NSFontManager.shared.font(withFamily: family, traits: [], weight: 5,
                                                                    size: font.pointSize) ?? font
                            let baseline = target.minY + fit.baselineOffset
                            self.baselineAdjust[fitKey] = baseline
                                - SuggestionOverlay.defaultBaseline(caret: target, font: matched)
                            Log.shared.debug("placement: field family \(family) (size \(font.pointSize)pt from AX)")
                            paint(target, matched, nil, baseline)
                            return
                        }
                    }
                    guard self.baselineAdjust[fitKey] == nil,
                          let band = await GhostAppearanceProbe.inkBand(in: leftStrip),
                          self.currentSuggestion == suggestion else { return }
                    let bandHeight = band.bottom - band.top
                    guard bandHeight >= 6, bandHeight <= target.height + 2 else { return }
                    let estimate = SuggestionOverlay.defaultBaseline(caret: target, font: font)
                    let delta = band.baseline - estimate
                    guard abs(delta) <= target.height / 2 else { return }   // a different line
                    self.baselineAdjust[fitKey] = delta
                    Log.shared.debug("placement: measured baseline correction \(String(format: "%.1f", delta))pt")
                    if abs(delta) >= 1 { paint(target, font, nil, estimate + delta) }
                    return
                }

                // No style over AX: the field's measured font/size/baseline/colour.
                if self.settings.useScreenshotAppearance {
                    let lineText = element.flatMap { AccessibilityBridge.textBeforeCaret(of: $0, maxChars: 120) } ?? ""
                    if let fit = await FieldFitCache.shared.fit(caret: target, fieldFrame: elementFrame, key: fitKey,
                                                                lineText: lineText, verbose: self.settings.verboseLog) {
                        guard self.currentSuggestion == suggestion else { return }
                        paint(target, fittedFont(fit), fit.textColor, target.minY + fit.baselineOffset)
                        return
                    }
                }

                // Last resort: size and baseline from the real text's ink band.
                var useFont = font
                var probedBaseline: CGFloat?
                if let band = await GhostAppearanceProbe.inkBand(in: leftStrip) {
                    guard self.currentSuggestion == suggestion else { return }
                    let bandHeight = band.bottom - band.top
                    // Taller than the caret's line box: the strip caught more than
                    // one line (or an icon) — distrust it.
                    if bandHeight >= 6, bandHeight <= target.height + 2 {
                        // Baseline-to-ascent span ≈ 0.78 × point size for typical text.
                        let ascentSpan = band.baseline - band.top
                        if ascentSpan >= 5 {
                            let size = min(max(ascentSpan * 1.28, 9), target.height * 0.95)
                            useFont = NSFont(descriptor: font.fontDescriptor, size: size) ?? font
                        }
                        probedBaseline = band.baseline
                        Log.shared.debug("placement: baseline \(String(format: "%.1f", band.baseline)) band \(String(format: "%.0f-%.0f", band.top, band.bottom)) -> font \(String(format: "%.1f", useFont.pointSize))pt")
                    }
                }

                paint(target, useFont, nil, probedBaseline)
            }
        } else {
            overlay.showHUD(text: suggestion, windowRect: windowRect)
        }
    }

    // MARK: - Accept / dismiss

    /// Accept the current inline command or LLM suggestion. Returns true if something
    /// was accepted (so the key is swallowed). `whole` = accept the entire suggestion.
    private func acceptCurrent(whole: Bool) -> Bool {
        // Inline command (emoji/macro) takes priority over LLM suggestions.
        if inlineCommand.isActive {
            if let (deleteCount, insert) = inlineCommand.accept() {
                buffer = String(buffer.dropLast(deleteCount)) + insert
                DispatchQueue.main.async {
                    self.dropPendingEdits()   // text changed other than by typing
                    TextInserter.backspace(count: deleteCount)
                    TextInserter.insert(insert, strategy: .keystroke)
                }
                return true
            }
            inlineCommand.cancel()
            return false
        }

        let options = SuggestionSession.AcceptOptions(
            includeTrailingPunctuation: settings.includeTrailingPunctuation,
            includeTrailingSpace: settings.includeTrailingSpace)
        let accepted = session.text ?? ""
        guard let (toInsert, remainder) = session.accept(whole: whole, options: options) else {
            Log.shared.debug("accept: nothing to accept")
            return false
        }
        Log.shared.debug("accept: \"\(toInsert)\" (rest \"\(remainder)\")")

        // Accepting the last word: the lookahead (when ready) is what comes next.
        var next: String?
        if remainder.isEmpty, let ahead = lookahead, ahead.after.hasSuffix(accepted),
           let text = ahead.text, !text.isEmpty {
            next = text
            session.register(text, isNew: true)
            Statistics.shared.recordShown()
            Log.shared.debug("predict -> \"\(text)\" [lookahead] (0ms)")
        }
        let shownNext = next ?? remainder
        // Slide the rest of the ghost (or the next words) to where the inserted text
        // will end — no gap while the app catches up; the settled caret confirms it.
        if shownNext.isEmpty || !overlay.advance(typed: toInsert, remainder: shownNext) { overlay.hide() }
        if let next, let ahead = lookahead {
            startLookahead(after: next, input: ahead.input, request: ahead.request)
        }
        if session.isProtectingRemainder {
            // Tear down the prediction machinery armed by earlier real keystrokes,
            // or it fires on the just-inserted word and replaces the remainder:
            // the host-publish poll (scheduleToken), the debounce, and any
            // in-flight generation whose stale result would re-kick — but not a
            // lookahead still computing what follows this suggestion.
            debounceWork?.cancel()
            scheduleToken += 1
            if lookahead == nil || lookahead?.text != nil { router.cancelInFlight() }
        }
        buffer += toInsert
        let insertPolicy = AppPolicyStore.policy(forBundleId: AccessibilityBridge.frontmostBundleId())
        acceptedInCurrentText = true
        let wordCount = toInsert.split(whereSeparator: { $0 == " " || $0 == "\n" }).count
        Statistics.shared.recordAccepted(wordCount: max(wordCount, toInsert.isEmpty ? 0 : 1))

        // Snapshot the pre-insertion field length so the speculative re-prediction
        // below can wait until the WHOLE insert has landed in the AX tree —
        // predicting on pre-insertion text regenerates the suggestion just accepted.
        let baselineLen = AccessibilityBridge.focusedElement()
            .flatMap { AccessibilityBridge.textLength(of: $0) }

        // Insert on the next tick so we return from the tap callback first.
        DispatchQueue.main.async {
            // Synthesized keystrokes are invisible to the tap (injected marker), so
            // stamp the keystroke clock manually — the settle gate must treat the
            // insertion like typing, or the remainder ghost paints at the
            // pre-insert caret and overlaps the inserted text.
            self.markEdit()
            self.recordKeystroke(chars: TextInserter.transformed(toInsert, options: insertPolicy.insertion),
                                 isDeletion: false, at: Engine.uptimeNow())
            TextInserter.insert(toInsert, policy: insertPolicy)
            self.advanceChoices(by: TextInserter.transformed(toInsert, options: insertPolicy.insertion),
                                remainder: shownNext)
            if let next {
                // Re-anchor at the settled caret — unless more Tabs already moved on.
                guard self.currentSuggestion == next else { return }
                self.presentWhenSettled(suggestion: next, isNewSuggestion: false,
                                        allowWrap: self.shownAllowWrap,
                                    earlyOnCaretMove: self.expectedCaret != nil)
                return
            }
            if remainder.isEmpty {
                // Suggestion exhausted with no lookahead ready — fetch the next
                // continuation as soon as the insert lands.
                guard self.currentSuggestion == nil else { return }
                self.hostBaselineLen = baselineLen
                self.hostExpectedLen = baselineLen.map { $0 + toInsert.utf16.count }
                self.schedulePrediction()
                return
            }
            // The synthesized keystrokes are processed by the target app slightly
            // after we post them — the settle gate re-reads the caret only after
            // things quiet down, so the remaining ghost lands at the new position.
            // A multi-character insert lands key by key: wait the full settle
            // instead of trusting the first caret move.
            // A quicker second Tab already took this remainder further: re-anchoring
            // it here would resurrect the older, longer text.
            guard self.currentSuggestion == remainder else { return }
            self.presentWhenSettled(suggestion: remainder, isNewSuggestion: false,
                                    allowWrap: self.shownAllowWrap,
                                    earlyOnCaretMove: self.expectedCaret != nil)
        }
        return true
    }

    /// Clipboard is context only for a short while after copying — stale contents
    /// (copied minutes/hours ago) are noise, not signal. Also skips non-prose
    /// content (logs, timestamps, hex dumps) via a letter-ratio gate.
    private func freshClipboardText() -> String {
        guard AppSafetyPolicy.clipboardContextEnabled, settings.useClipboardContext else { return "" }
        let pb = NSPasteboard.general
        guard !TextInserter.isTemporaryPasteboardContent(on: pb) else { return "" }
        if pb.changeCount != clipboardChangeCount {
            clipboardChangeCount = pb.changeCount
            clipboardFirstSeen = Date()
        }
        guard Date().timeIntervalSince(clipboardFirstSeen) < 120 else { return "" }
        let text = String((pb.string(forType: .string) ?? "").prefix(300))
        guard !text.isEmpty else { return "" }
        let letters = text.unicodeScalars.filter { CharacterSet.letters.contains($0) }.count
        guard Double(letters) / Double(text.count) >= 0.6 else { return "" }
        return SecretSanitizer.sanitize(text)
    }

    private func updateAccessoryButton() {
        let bundleId = AccessibilityBridge.frontmostBundleId()
        let policy = AppPolicyStore.policy(forBundleId: bundleId)
        guard settings.showAccessoryButton,
              let element = AccessibilityBridge.focusedElement(),
              AccessibilityBridge.isTextInput(element),   // not a button/link/web area
              allowedByChatPanelPolicy(policy, element: element, bundleId: bundleId),
              let windowRect = ContextReader.windowRect(of: element) else {
            accessory.hide(); return
        }
        accessory.show(near: windowRect)
    }

    /// `keepGeneration`: typing ahead — let a running generation finish so its
    /// result can be spliced (see `inFlight`).
    private func clearSuggestion(keepGeneration: Bool = false, caller: String = #function, line: Int = #line) {
        if currentSuggestion != nil { Log.shared.debug("suggestion cleared (\(caller):\(line))") }
        debounceWork?.cancel()
        scheduleToken += 1   // invalidate any in-flight host-publish poll
        if !keepGeneration {
            router.cancelInFlight()
            inFlight = nil
            deferredWhileInFlight = false
        }
        cancelPicker()
        choiceSeed = nil
        session.clear()
        hostExpectedLen = nil
        overlay.hide()
    }
}
