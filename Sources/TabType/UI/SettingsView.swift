import SwiftUI
import AppKit

struct SettingsView: View {
    enum Section: String, CaseIterable, Identifiable {
        case setup = "Setup"
        case general = "General"
        case engine = "Model"
        case context = "Context"
        case personalization = "Personalization"
        case textTools = "Text Tools"
        case emoji = "Emoji"
        case shortcuts = "Shortcuts"
        case apps = "Apps"
        case advanced = "Advanced"
        case statistics = "Statistics"
        case about = "About"

        var id: String { rawValue }
        var icon: String {
            switch self {
            case .setup: return "checkmark.seal"
            case .general: return "gearshape"
            case .engine: return "cpu"
            case .context: return "doc.text.magnifyingglass"
            case .personalization: return "person.crop.circle"
            case .textTools: return "character.cursor.ibeam"
            case .emoji: return "face.smiling"
            case .shortcuts: return "keyboard"
            case .apps: return "app.badge"
            case .advanced: return "slider.horizontal.3"
            case .statistics: return "chart.bar"
            case .about: return "info.circle"
            }
        }
    }

    @State private var selection: Section? = .setup
    @ObservedObject private var navigator = SettingsNavigator.shared

    var body: some View {
        NavigationSplitView {
            List(Section.allCases, selection: $selection) { section in
                HStack(spacing: 8) {
                    SidebarIconBadge(systemImage: section.icon, color: SectionAccent.color(for: section))
                    Text(section.rawValue)
                }
                .tag(section)
            }
            .navigationSplitViewColumnWidth(min: 190, ideal: 200, max: 230)
        } detail: {
            detail
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .navigationTitle((selection ?? .general).rawValue)
        .frame(minWidth: 680, minHeight: 460)
        .onAppear {
            if let pending = navigator.pendingSection {
                selection = pending
                navigator.pendingSection = nil
            }
            navigator.desiredContentWidth = Self.contentWidth(for: selection ?? .general)
        }
        .onChange(of: navigator.pendingSection) { _, pending in
            guard let pending else { return }
            selection = pending
            navigator.pendingSection = nil
        }
        .onChange(of: selection) { _, newValue in
            navigator.desiredContentWidth = Self.contentWidth(for: newValue ?? .general)
        }
    }

    /// The Apps pane hosts a nested HSplitView (app list + detail) that needs more
    /// room; every other pane is a single column and reads better narrower.
    static func contentWidth(for section: Section) -> CGFloat {
        section == .apps ? 980 : 760
    }

    @ViewBuilder private var detail: some View {
        switch selection ?? .setup {
        case .setup: SetupPane()
        case .general: GeneralSettingsView()
        case .engine: ModelSettingsView()
        case .context: ContextPane()
        case .personalization: PersonalizationPane()
        case .textTools: TextToolsPane()
        case .emoji: EmojiPane()
        case .shortcuts: ShortcutsPane()
        case .apps: AppsSettingsView()
        case .advanced: AdvancedSettingsView()
        case .statistics: StatisticsPane()
        case .about: AboutPane()
        }
    }
}

// MARK: - Live ghost-text preview

private struct GhostPreview: View {
    let opacity: Double
    var body: some View {
        HStack(spacing: 0) {
            Text("I'll send the report ")
            Text("by end of day.")
                .foregroundStyle(.secondary.opacity(opacity))
        }
        .font(.system(size: 15))
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 8).fill(Color(nsColor: .textBackgroundColor)))
        .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(.quaternary))
    }
}

// MARK: - General

struct GeneralSettingsView: View {
    @EnvironmentObject var settings: AppSettings
    @State private var loginStatus = LaunchAtLogin.Status.disabled
    @State private var loginError: String?

    var body: some View {
        Form {
            Section {
                Toggle("Enable suggestions", isOn: Binding(
                    get: { AppSafetyPolicy.inputMonitoringEnabled && settings.isEnabled },
                    set: { settings.isEnabled = $0 }))
                    .disabled(!AppSafetyPolicy.inputMonitoringEnabled)
                if !AppSafetyPolicy.inputMonitoringEnabled {
                    Text("Input monitoring is off in this build.")
                        .font(.caption).foregroundStyle(.secondary)
                }
                Toggle("Launch KeyTypist at login", isOn: Binding(
                    get: { loginStatus.isRequested }, set: setLaunchAtLogin))
                if loginStatus == .requiresApproval {
                    Text("Allow KeyTypist in System Settings → General → Login Items before it can launch at login.")
                        .font(.caption).foregroundStyle(.secondary)
                    Button("Open Login Items…") { LaunchAtLogin.openSystemSettings() }
                } else if loginStatus == .unavailable {
                    Text("No login item is registered. Turn on the switch to request registration.")
                        .font(.caption).foregroundStyle(.secondary)
                }
                if let loginError {
                    Text(loginError).font(.caption).foregroundStyle(.red)
                }
                Toggle("Show menu bar icon", isOn: $settings.showMenuBarIcon)
                Toggle("Show floating accessory button", isOn: $settings.showAccessoryButton)
                Text("macOS text suggestions are managed in System Settings. KeyTypist does not change that preference.")
                    .font(.caption).foregroundStyle(.secondary)
            }

            Section("Accepting") {
                Picker("Completion length", selection: $settings.completionLength) {
                    Text("Short (1–2 words)").tag("short")
                    Text("Medium (2–4 words)").tag("medium")
                    Text("Long (4–7 words)").tag("long")
                    Text("Very long (7–10 words)").tag("verylong")
                }
            }

            Section("On battery power") {
                Toggle("Only show suggestions on demand", isOn: $settings.batteryOnDemandOnly)
                Toggle("Generate slightly shorter suggestions", isOn: $settings.batteryShorterCompletions)
                Toggle("Use a smaller model", isOn: $settings.batterySmallerModel)
                    .onChange(of: settings.batterySmallerModel) { _, on in
                        LlamaModelManager.shared.applyPower(onBattery: PowerMonitor.shared.onBattery, useSmallerModel: on)
                    }
                Text("Saves battery. \"On demand\" shows suggestions only when you press the force-activate shortcut; the smaller model is the next smaller one you've downloaded (Settings ▸ Model).")
                    .font(.caption).foregroundStyle(.secondary)
            }

            Section("Appearance") {
                GhostPreview(opacity: settings.ghostOpacity)
                    .listRowInsets(EdgeInsets())
                    .padding(.vertical, 4)
                HStack {
                    Text("Ghost text opacity")
                    Slider(value: $settings.ghostOpacity, in: 0.2...1.0)
                }
            }
        }
        .formStyle(.grouped)
        .onAppear(perform: refreshLoginStatus)
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            refreshLoginStatus()
        }
    }

    private func refreshLoginStatus() {
        let actual = LaunchAtLogin.status
        if actual != loginStatus { loginError = nil }
        loginStatus = actual
    }

    private func setLaunchAtLogin(_ enabled: Bool) {
        switch LaunchAtLogin.set(enabled) {
        case .success(let status):
            loginStatus = status
            loginError = status.isRequested == enabled ? nil : "macOS did not change the login-item setting. Try again from the installed app."
        case .failure(let error):
            loginStatus = LaunchAtLogin.status
            loginError = "Could not change launch at login: \(error.localizedDescription)"
        }
    }
}

// MARK: - Model

struct ModelSettingsView: View {
    var body: some View {
        Form {
            Section {
                Label("Suggestions come from a model that runs entirely on this Mac — nothing is sent anywhere. It shows a suggestion only when it's confident, and completes half-typed words.",
                      systemImage: "cpu")
                    .font(.callout).foregroundStyle(.secondary)
            }
            LlamaModelSections()
        }
        .formStyle(.grouped)
    }
}

// MARK: - Apps

/// Per-app override editor: a searchable app list on the left, a detail form of
/// tri-state overrides on the right — matching Cotypist's App Settings pane.
struct AppsSettingsView: View {
    @EnvironmentObject var settings: AppSettings
    @State private var apps: [RunningApp] = []
    @State private var search = ""
    @State private var selected: String?
    @State private var showingDomains = false

    struct RunningApp: Identifiable {
        let id: String       // bundle id
        let name: String
        let icon: NSImage?
    }

    private var filteredApps: [RunningApp] {
        search.isEmpty ? apps : apps.filter { $0.name.localizedCaseInsensitiveContains(search) }
    }

    var body: some View {
        HSplitView {
            VStack(spacing: 0) {
                HStack(spacing: 6) {
                    Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                    TextField("Search", text: $search).textFieldStyle(.plain)
                }
                .padding(8)
                Divider()
                List(selection: $selected) {
                    Section("Apps") {
                        ForEach(filteredApps) { app in
                            HStack(spacing: 8) {
                                if let icon = app.icon {
                                    Image(nsImage: icon).resizable().frame(width: 18, height: 18)
                                }
                                Text(app.name)
                                Spacer()
                                if !(settings.appOverrides[app.id]?.isDefault ?? true) {
                                    Image(systemName: "slider.horizontal.3")
                                        .font(.caption2).foregroundStyle(Color.accentColor)
                                }
                                ProfileBadge(profile: AppPolicyStore.policy(forBundleId: app.id).profile)
                            }
                            .tag(app.id)
                        }
                    }
                    Section {
                        Label("Websites", systemImage: "globe")
                            .tag("__domains__")
                    }
                }
                .listStyle(.sidebar)
            }
            // Narrow, capped list column so the detail pane always has room — the
            // whole Apps pane must fit at the base window width WITHOUT relying on
            // the window growing (sidebar ~200 + list ~220 + detail ≥300 ≤ 760).
            .frame(minWidth: 200, idealWidth: 220, maxWidth: 280, maxHeight: .infinity)

            Group {
                if selected == "__domains__" {
                    DomainsPane()
                } else if let id = selected, let app = apps.first(where: { $0.id == id }) {
                    AppOverrideDetail(app: app, override: overrideBinding(for: id))
                } else {
                    ContentUnavailableView("Select an app",
                        systemImage: "app.badge",
                        description: Text("Choose an app to customize KeyTypist for it."))
                }
            }
            .frame(minWidth: 300, maxWidth: .infinity, maxHeight: .infinity)
        }
        .onAppear(perform: reload)
    }

    private func overrideBinding(for id: String) -> Binding<AppOverride> {
        Binding(
            get: { settings.appOverrides[id] ?? AppOverride() },
            set: { newValue in
                if newValue.isDefault { settings.appOverrides.removeValue(forKey: id) }
                else { settings.appOverrides[id] = newValue }
            }
        )
    }

    private func reload() {
        apps = NSWorkspace.shared.runningApplications
            .filter { $0.activationPolicy == .regular && $0.bundleIdentifier != nil }
            .map { RunningApp(id: $0.bundleIdentifier!, name: $0.localizedName ?? $0.bundleIdentifier!, icon: $0.icon) }
            .reduce(into: [RunningApp]()) { acc, app in
                if !acc.contains(where: { $0.id == app.id }) { acc.append(app) }
            }
            .sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
    }
}

/// Small colored tag showing the app's effective context profile — makes the
/// per-app behavior visible at a glance instead of buried in code.
private struct ProfileBadge: View {
    let profile: AppPolicy.Profile

    private var color: Color {
        switch profile {
        case .chat: return .blue
        case .document: return .purple
        case .codeEditor: return .orange
        case .disabled: return .gray
        case .standard: return .secondary.opacity(0.6)
        }
    }

    var body: some View {
        if profile != .standard {
            Text(profile.rawValue)
                .font(.caption2).fontWeight(.medium)
                .padding(.horizontal, 5).padding(.vertical, 1)
                .background(color.opacity(0.18), in: Capsule())
                .foregroundStyle(color)
        }
    }
}

/// Tri-state: nil = "Default", true = "On", false = "Off".
private struct TriStatePicker: View {
    let title: String
    @Binding var value: Bool?
    var onLabel = "On"
    var offLabel = "Off"

    var body: some View {
        Picker(title, selection: Binding(
            get: { value == nil ? "default" : (value! ? "on" : "off") },
            set: { s in value = s == "default" ? nil : (s == "on") }
        )) {
            Text("Default").tag("default")
            Text(onLabel).tag("on")
            Text(offLabel).tag("off")
        }
    }
}

/// Detail form for one app's override.
private struct AppOverrideDetail: View {
    let app: AppsSettingsView.RunningApp
    @Binding var override: AppOverride

    /// The RESOLVED policy (built-ins + this override) — the card below always
    /// tells the truth, including the effect of edits made right here.
    private var resolved: AppPolicy { AppPolicyStore.policy(forBundleId: app.id) }

    /// A Bool? override field as a toggle (off = nil, i.e. the default).
    private func optionalFlag(_ key: WritableKeyPath<AppOverride, Bool?>) -> Binding<Bool> {
        Binding(get: { override[keyPath: key] ?? false },
                set: { override[keyPath: key] = $0 ? true : nil })
    }

    var body: some View {
        Form {
            Section {
                HStack(spacing: 10) {
                    if let icon = app.icon {
                        Image(nsImage: icon).resizable().frame(width: 32, height: 32)
                    }
                    VStack(alignment: .leading) {
                        Text(app.name).font(.title3).bold()
                        Text(app.id).font(.caption).foregroundStyle(.secondary)
                    }
                    Spacer()
                    ProfileBadge(profile: resolved.profile)
                }
            }
            Section("How KeyTypist works here") {
                VStack(alignment: .leading, spacing: 5) {
                    ForEach(resolved.summaryLines, id: \.self) { line in
                        HStack(alignment: .top, spacing: 6) {
                            Text("•").foregroundStyle(.secondary)
                            Text(line).font(.callout)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                }
                .padding(.vertical, 2)
            }
            Section("Context") {
                TriStatePicker(title: "Read conversation",
                               value: $override.readConversation)
                    .disabled(!AppSafetyPolicy.screenContextEnabled)
                Text("Allows conversation context for this app when context is enabled. Screen text is tried when permitted; accessible conversation text can provide context without Screen Recording.")
                    .font(.caption).foregroundStyle(.secondary)
                Picker("Context size", selection: Binding(
                    get: { override.contextSize ?? "default" },
                    set: { override.contextSize = $0 == "default" ? nil : $0 }
                )) {
                    Text("Default (\(AppPolicyStore.builtinContextCap(forBundleId: app.id).formatted()) characters)")
                        .tag("default")
                    Text("Small (\(300.formatted()) characters)").tag("small")
                    Text("Large (\(AppPolicyStore.chatContextCap.formatted()) characters)").tag("large")
                }
                Text("How much surrounding text (conversation/screen) is given to the model in this app.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            Section("Completions") {
                TriStatePicker(title: "Enable completions", value: $override.enabled)
                TriStatePicker(title: "Mid-line completions", value: $override.midLineEnabled)
                Text("Mid-line: show completions even when there's text after the cursor on the same line.")
                    .font(.caption).foregroundStyle(.secondary)
                TriStatePicker(title: "Autocorrect", value: $override.autocorrectEnabled)
                TriStatePicker(title: "Learn from my writing here", value: $override.learnFromWriting)
                    .disabled(!AppSafetyPolicy.writingEnabled)
                TriStatePicker(title: "Disable Tab key", value: $override.disableTabKey,
                              onLabel: "Disabled", offLabel: "Enabled")
                Text("Turn this on for apps where Tab has important native functionality (e.g. indenting, switching fields).")
                    .font(.caption).foregroundStyle(.secondary)
            }
            Section("Appearance") {
                LabeledContent("Ghost text size") {
                    HStack {
                        Slider(value: Binding(
                            get: { override.ghostFontScale ?? 1 },
                            set: { override.ghostFontScale = abs($0 - 1) < 0.005 ? nil : $0 }
                        ), in: 0.8...1.2, step: 0.01)
                        Text("\(Int(((override.ghostFontScale ?? 1) * 100).rounded()))%")
                            .monospacedDigit().frame(width: 44, alignment: .trailing)
                    }
                }
                LabeledContent("Vertical offset") {
                    Stepper(value: Binding(
                        get: { override.ghostVerticalOffset ?? 0 },
                        set: { override.ghostVerticalOffset = $0 == 0 ? nil : $0 }
                    ), in: -6...6, step: 0.5) {
                        Text(String(format: "%+.1f pt", override.ghostVerticalOffset ?? 0)).monospacedDigit()
                    }
                }
                Text("Fine-tune the suggestion text if it doesn't line up with this app's text. KeyTypist normally measures the app's font automatically.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            Section("Troubleshooting") {
                Toggle("Preview suggestions in a mirror", isOn: Binding(
                    get: { override.textMirror ?? false },
                    set: { override.textMirror = $0 ? true : nil }))
                Text("If suggestions can't be shown in line with the cursor in this app, KeyTypist previews them in a small floating mirror of the line you're typing.")
                    .font(.caption).foregroundStyle(.secondary)
                Toggle("Suggest in small fields too", isOn: Binding(
                    get: { override.ignoreSizeThresholds ?? false },
                    set: { override.ignoreSizeThresholds = $0 ? true : nil }))
                Text("Normally KeyTypist skips small fields like search boxes.")
                    .font(.caption).foregroundStyle(.secondary)
                Toggle("Improve compatibility with this app", isOn: $override.improveCompatibility)
                Text("If completions don't appear reliably in this app, try turning this on — it switches to clipboard-paste insertion.")
                    .font(.caption).foregroundStyle(.secondary)
                Toggle("Use grey suggestion color", isOn: Binding(
                    get: { override.greySuggestion ?? false },
                    set: { override.greySuggestion = $0 ? true : nil }))
            }
            Section("Insertion workarounds") {
                Picker("Insert accepted text by", selection: Binding(
                    get: { override.insertionChunkSize ?? Int.min },
                    set: { override.insertionChunkSize = $0 == Int.min ? nil : $0 })) {
                    Text("Default").tag(Int.min)
                    Text("Typing it").tag(16)
                    Text("Typing character by character").tag(1)
                    Text("Typing in chunks of 4").tag(4)
                    Text("Pasting it").tag(0)
                    Text("Typing the first word, pasting the rest").tag(-1)
                }
                Toggle("Use non-breaking spaces", isOn: optionalFlag(\.nonBreakingSpaces))
                Toggle("Send spaces as Space key presses", isOn: optionalFlag(\.spaceKeyEvents))
                Toggle("Paste and Match Style", isOn: optionalFlag(\.pasteMatchStyle))
                Toggle("Press Backspace after pasting", isOn: optionalFlag(\.backspaceAfterPaste))
                Toggle("Use straight quotes", isOn: optionalFlag(\.straightQuotes))
                Text("Only for apps that mangle inserted text: dropped or doubled spaces, lost formatting, an extra character after pasting, or curly quotes where they don't belong.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            Section("Custom instructions") {
                TextField("e.g. Use technical, concise language.", text: $override.customInstructions, axis: .vertical)
                    .lineLimit(2...5)
                Text("Additional instructions for the model when completing text in this app.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            if !override.isDefault {
                Section {
                    Button("Reset to Default", role: .destructive) { override = AppOverride() }
                }
            }
        }
        .formStyle(.grouped)
        .id(app.id)
    }
}

/// Per-domain (browser website) disable list.
private struct DomainsPane: View {
    @EnvironmentObject var settings: AppSettings
    @State private var newDomain = ""

    var body: some View {
        Form {
            Section {
                Text("Suggestions are disabled on these domains (and subdomains) in browsers.")
                    .font(.callout).foregroundStyle(.secondary)
            }
            Section("Built-in chat websites") {
                Text("On these sites, KeyTypist reads the visible conversation via the accessibility tree (like a chat app) so suggestions follow the discussion. Add a rule below to disable a site instead.")
                    .font(.caption).foregroundStyle(.secondary)
                ForEach(Array(AppPolicyStore.chatDomains).sorted(), id: \.self) { domain in
                    HStack {
                        Image(systemName: "bubble.left.and.bubble.right")
                            .foregroundStyle(.blue)
                        Text(domain)
                        Spacer()
                        Text("Chat").font(.caption2).fontWeight(.medium)
                            .padding(.horizontal, 5).padding(.vertical, 1)
                            .background(Color.blue.opacity(0.18), in: Capsule())
                            .foregroundStyle(.blue)
                    }
                }
            }
            Section("Disabled websites") {
                HStack {
                    TextField("e.g. mail.google.com", text: $newDomain)
                        .textFieldStyle(.roundedBorder)
                        .onSubmit(addDomain)
                    Button("Add", action: addDomain)
                        .disabled(newDomain.trimmingCharacters(in: .whitespaces).isEmpty)
                }
                ForEach(Array(settings.disabledDomains).sorted(), id: \.self) { domain in
                    HStack {
                        Image(systemName: "globe").foregroundStyle(.secondary)
                        Text(domain)
                        Spacer()
                        Button {
                            settings.disabledDomains.remove(domain)
                        } label: { Image(systemName: "minus.circle.fill").foregroundStyle(.secondary) }
                        .buttonStyle(.borderless)
                    }
                }
            }
            Section("Website instructions") {
                Text("Tune suggestions per website — e.g. a different language or tone on a specific site. Applied on top of app settings.")
                    .font(.caption).foregroundStyle(.secondary)
                HStack {
                    TextField("Domain (e.g. linkedin.com)", text: $newInstructionDomain)
                        .textFieldStyle(.roundedBorder)
                        .frame(width: 190)
                    TextField("Instructions (e.g. Formal tone, no emoji)", text: $newInstructionText)
                        .textFieldStyle(.roundedBorder)
                    Button("Add", action: addDomainInstructions)
                        .disabled(newInstructionDomain.trimmingCharacters(in: .whitespaces).isEmpty
                                  || newInstructionText.trimmingCharacters(in: .whitespaces).isEmpty)
                }
                ForEach(domainInstructionKeys, id: \.self) { key in
                    let host = String(key.dropFirst("domain:".count))
                    HStack(alignment: .top) {
                        Image(systemName: "text.bubble").foregroundStyle(.secondary)
                        VStack(alignment: .leading) {
                            Text(host).fontWeight(.medium)
                            Text(settings.appOverrides[key]?.customInstructions ?? "")
                                .font(.caption).foregroundStyle(.secondary)
                        }
                        Spacer()
                        Button {
                            settings.appOverrides.removeValue(forKey: key)
                        } label: { Image(systemName: "minus.circle.fill").foregroundStyle(.secondary) }
                        .buttonStyle(.borderless)
                    }
                }
            }
        }
        .formStyle(.grouped)
    }

    @State private var newInstructionDomain = ""
    @State private var newInstructionText = ""

    private var domainInstructionKeys: [String] {
        settings.appOverrides.keys.filter { $0.hasPrefix("domain:") }.sorted()
    }

    private func addDomainInstructions() {
        var d = newInstructionDomain.trimmingCharacters(in: .whitespaces).lowercased()
        d = d.replacingOccurrences(of: "https://", with: "")
             .replacingOccurrences(of: "http://", with: "")
        if let slash = d.firstIndex(of: "/") { d = String(d[..<slash]) }
        let text = newInstructionText.trimmingCharacters(in: .whitespaces)
        guard !d.isEmpty, !text.isEmpty else { return }
        var override = settings.appOverrides[AppPolicyStore.domainKey(d)] ?? AppOverride()
        override.customInstructions = text
        settings.appOverrides[AppPolicyStore.domainKey(d)] = override
        newInstructionDomain = ""
        newInstructionText = ""
    }

    private func addDomain() {
        var d = newDomain.trimmingCharacters(in: .whitespaces).lowercased()
        d = d.replacingOccurrences(of: "https://", with: "")
             .replacingOccurrences(of: "http://", with: "")
        if let slash = d.firstIndex(of: "/") { d = String(d[..<slash]) }
        guard !d.isEmpty else { return }
        settings.disabledDomains.insert(d)
        newDomain = ""
    }
}

// MARK: - Advanced

struct AdvancedSettingsView: View {
    @ObservedObject private var picker = PickerDiagnostics.shared
    @State private var showPickerReport = false
    @EnvironmentObject var settings: AppSettings

    var body: some View {
        Form {
            Section("Word choices") {
                DisclosureGroup("This session", isExpanded: $showPickerReport) {
                    Text(picker.report).monospacedDigit().textSelection(.enabled).font(.caption)
                    Button("Clear Counts") { picker.clear() }
                }
                Text("These local counts and wait times contain no writing and reset when you quit.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            Section("Diagnostics") {
                Toggle("Verbose logging", isOn: $settings.verboseLog)
                Text("Verbose logs include snippets of what you type. Keep it off unless you're reporting a bug.")
                    .font(.caption).foregroundStyle(.secondary)
                HStack {
                    Button("Open Log in Console") {
                        NSWorkspace.shared.open(Log.fileURL)
                    }
                    Button("Delete Logs") { Log.shared.clear() }
                }
            }
            Section {
                Label("KeyTypist runs 100% locally. Your text never leaves this Mac.",
                      systemImage: "lock.shield")
                    .font(.callout).foregroundStyle(.secondary)
            }
            Section {
                Button("Reset to Defaults", role: .destructive) {
                    settings.verboseLog = false
                }
            }
        }
        .formStyle(.grouped)
    }
}
