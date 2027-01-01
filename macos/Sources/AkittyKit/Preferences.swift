import AppKit
import Darwin
import SwiftUI

/// How panes that print heavily share the Mac's terminal devices. The raw values are the core's modes.
enum TerminalThroughput: String, Codable, CaseIterable {
    case standard, ultra
    var title: String { self == .standard ? "Standard" : "Ultra" }
    /// Applies to every ordinary terminal in this process, including open ones. Workspace daemons stay on Standard.
    func apply() throws { _ = try CoreBridge.call(["op": "throughput", "mode": rawValue]) }
}

struct TerminalPreferences: Codable, Equatable {
    var fontName = "System Monospaced"
    /// Empty means Automatic: the renderer follows the system language's preferred CJK face.
    var cjkFont = ""
    var fontSize = 14.0
    var shell = ""
    var directory = ""
    var scrollback = 5000
    var optionAsAlt = false
    var confirmPaste = true
    /// Ask before a program replaces the clipboard with OSC 52; Always Allow in that prompt turns it off.
    var confirmClipboardWrite = true
    /// AkiTTY is silent by default. Plays the alert sound when a program rings the bell (`BEL`).
    var audibleBell = false
    /// Plays the alert sound when a terminal action fails or a ⌘ shortcut has no command. Off by default.
    var errorSound = false
    /// Programs may update chrome only when this preference is enabled.
    var programChrome = true
    /// On by default; terminals whose shell is not bash or zsh start as ordinary login shells.
    var shellIntegration = true
    /// zsh integration also saves commands per folder for Tab and Up/Down; off starts it with AKITTY_FOLDER_HISTORY=0.
    var folderHistory = true
    /// Ultra lets busy panes read in turns: more output in total, slightly later redraws in the other panes.
    var throughput = TerminalThroughput.standard
    var quickTerminal = false
    var quickShortcut = 0
    /// Colour theme and cursor of panes opened without a profile.
    var theme = TerminalTheme.defaultID
    var cursorStyle = CursorStyle.outline
    /// Optional named profiles; New Tab/Window with Profile opens a pane with one of them.
    var profiles: [TerminalProfile] = []
    /// The system monospace face, then every installed fixed-pitch family, so CJK-optimised monospace fonts are selectable.
    @MainActor static func availableFonts() -> [String] {
        var families = Set<String>()
        for name in NSFontManager.shared.availableFontNames(with: .fixedPitchFontMask) ?? [] {
            if let family = GlyphFonts.installedFamily(name) { families.insert(family) }
        }
        for name in ["Menlo", "Monaco", "Courier"] where GlyphFonts.installed(name) { families.insert(name) }
        return ["System Monospaced"] + families.sorted()
    }
    /// CJK candidates for the picker; only the faces actually installed on this Mac.
    @MainActor static func availableCJKFonts() -> [String] {
        ["PingFang SC", "PingFang TC", "PingFang HK", "Hiragino Sans", "Apple SD Gothic Neo", "Songti SC", "Sarasa Mono SC", "Noto Sans Mono CJK SC"].filter(GlyphFonts.installed)
    }
    /// The file the zsh integration keeps; it defaults to the same place under the home directory.
    static var folderHistoryFile: URL {
        FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support/Akitty/folder-history")
    }
    static func clearFolderHistory(file supplied: URL? = nil) throws {
        let file: URL
        if let supplied { file = supplied }
        else if let configured = ProcessInfo.processInfo.environment["AKITTY_FOLDER_HISTORY_FILE"], !configured.isEmpty {
            guard configured.hasPrefix("/"), configured.utf8.count <= 4096 else { throw AkittyError.core("Command history must use a bounded absolute path.") }
            file = URL(fileURLWithPath: configured)
        } else { file = folderHistoryFile }
        let directory = Darwin.open(file.deletingLastPathComponent().path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        if directory < 0, errno == ENOENT { return }
        guard directory >= 0 else { throw AkittyError.core("Cannot safely open the command history directory.") }
        defer { Darwin.close(directory) }
        var parent = stat(), existing = stat()
        guard fstat(directory, &parent) == 0, parent.st_uid == getuid(), parent.st_mode & 0o022 == 0 else {
            throw AkittyError.core("Command history directory must be owned by you and not writable by others.")
        }
        let name = file.lastPathComponent
        if fstatat(directory, name, &existing, AT_SYMLINK_NOFOLLOW) < 0 {
            if errno == ENOENT { return }
            throw AkittyError.core("Cannot inspect command history.")
        }
        func safe(_ info: stat) -> Bool {
            info.st_mode & S_IFMT == S_IFREG && info.st_uid == getuid()
                && info.st_mode & 0o777 == 0o600 && info.st_nlink == 1
        }
        guard safe(existing) else { throw AkittyError.core("Command history must be a private regular file without links.") }
        let lock = openat(directory, name + ".lock", O_RDWR | O_CREAT | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC, 0o600)
        guard lock >= 0 else { throw AkittyError.core("Cannot safely open the command history lock.") }
        defer { Darwin.close(lock) }
        var info = stat(), range = Darwin.flock()
        guard fstat(lock, &info) == 0, safe(info) else { throw AkittyError.core("Command history lock must be a private regular file without links.") }
        // zsystem flock uses POSIX fcntl locks, not BSD flock. Never block the Settings UI.
        range.l_type = Int16(F_WRLCK); range.l_whence = Int16(SEEK_SET)
        guard fcntl(lock, F_SETLK, &range) == 0 else { throw AkittyError.core("Command history is busy. Try clearing it again.") }
        let descriptor = openat(directory, name, O_WRONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard descriptor >= 0 else { throw AkittyError.core("Cannot safely open command history.") }
        defer { Darwin.close(descriptor) }
        guard fstat(descriptor, &info) == 0, safe(info),
              fstatat(directory, name, &existing, AT_SYMLINK_NOFOLLOW) == 0,
              existing.st_dev == info.st_dev, existing.st_ino == info.st_ino else { throw AkittyError.core("Command history changed while clearing it.") }
        // Open after locking so a shell's compaction cannot leave us truncating an old inode.
        guard ftruncate(descriptor, 0) == 0 else { throw AkittyError.core("Cannot clear command history.") }
    }
    private static func installed(_ name: String) -> Bool { name == "System Monospaced" || GlyphFonts.installed(name) }
    private static func validShell(_ path: String) -> Bool {
        if path.isEmpty { return true }
        var isDirectory: ObjCBool = false
        // Execute permission on a directory means traversal, not a runnable shell.
        return path.hasPrefix("/") && FileManager.default.fileExists(atPath: path, isDirectory: &isDirectory)
            && !isDirectory.boolValue && FileManager.default.isExecutableFile(atPath: path)
    }
    func validated() throws -> Self {
        try validateProfiles()
        return try validatedFields()
    }
    /// Every check except profiles, so a profile can be validated as the settings it would produce.
    func validatedFields() throws -> Self {
        guard TerminalTheme.all.contains(where: { $0.id == theme }) else { throw AkittyError.core("Choose one of the listed colour themes.") }
        guard (0...2).contains(quickShortcut) else { throw AkittyError.core("Choose a valid quick terminal shortcut.") }
        guard Self.installed(fontName), fontSize.isFinite, (9...36).contains(fontSize), (0...20000).contains(scrollback) else { throw AkittyError.core("Choose a supported font, size 9–36, and scrollback 0–20,000.") }
        guard cjkFont.isEmpty || GlyphFonts.installed(cjkFont) else { throw AkittyError.core("Choose an installed CJK font, or Automatic.") }
        guard Self.validShell(shell) else { throw AkittyError.core("Shell must be an absolute path to an executable, without arguments.") }
        if !directory.isEmpty {
            var isDirectory: ObjCBool = false
            guard directory.hasPrefix("/"), FileManager.default.fileExists(atPath: directory, isDirectory: &isDirectory), isDirectory.boolValue else { throw AkittyError.core("Choose an existing absolute starting directory.") }
        }
        return self
    }
    static func load(from defaults: UserDefaults = .standard) -> Self {
        guard let data = defaults.data(forKey: "terminalPreferences"), var value = try? JSONDecoder().decode(Self.self, from: data) else { return Self() }
        if let valid = try? value.validated() { return valid }
        // Recover each invalid field independently, preserving other saved settings.
        value = value.recoveringFields(from: Self())
        // A profile is repaired the same way against the recovered defaults (a font uninstalled since, a folder
        // removed), then names are made unique and the list bounded, so one bad profile never drops the others.
        var names = Set<String>()
        value.profiles = value.profiles.prefix(TerminalProfile.maximumCount).map { profile in
            var profile = profile
            let repaired = profile.applied(to: value).recoveringFields(from: value)
            profile.fontName = repaired.fontName; profile.fontSize = repaired.fontSize; profile.theme = repaired.theme
            profile.shell = repaired.shell; profile.directory = repaired.directory; profile.scrollback = repaired.scrollback
            var name = String(profile.trimmedName.prefix(TerminalProfile.maximumNameLength))
            if name.isEmpty { name = "Profile" }
            if names.contains(name.lowercased()) { name = (2...).lazy.map { "\(name.prefix(TerminalProfile.maximumNameLength - 4)) \($0)" }.first { !names.contains($0.lowercased()) }! }
            names.insert(name.lowercased()); profile.name = name
            return profile
        }
        return (try? value.validated()) ?? fallback(keepingProfilesOf: value)
    }
    /// Settings that cannot be repaired at all still keep valid profiles when possible.
    private static func fallback(keepingProfilesOf value: Self) -> Self {
        var fallback = Self(); fallback.profiles = value.profiles
        return (try? fallback.validated()) ?? Self()
    }
    func recoveringFields(from fallback: Self) -> Self {
        var value = self
        var isDirectory: ObjCBool = false
        if !TerminalTheme.all.contains(where: { $0.id == value.theme }) { value.theme = fallback.theme }
        if !(0...2).contains(value.quickShortcut) { value.quickShortcut = fallback.quickShortcut }
        if !Self.installed(value.fontName) { value.fontName = fallback.fontName }
        if !value.cjkFont.isEmpty, !GlyphFonts.installed(value.cjkFont) { value.cjkFont = fallback.cjkFont }
        if !value.fontSize.isFinite || !(9...36).contains(value.fontSize) { value.fontSize = fallback.fontSize }
        if !(0...20000).contains(value.scrollback) { value.scrollback = fallback.scrollback }
        if !Self.validShell(value.shell) { value.shell = fallback.shell }
        if !value.directory.isEmpty, !(value.directory.hasPrefix("/") && FileManager.default.fileExists(atPath: value.directory, isDirectory: &isDirectory) && isDirectory.boolValue) { value.directory = fallback.directory }
        return value
    }
    func save(to defaults: UserDefaults = .standard) throws {
        defaults.set(try JSONEncoder().encode(validated()), forKey: "terminalPreferences")
        NotificationCenter.default.post(name: .terminalPreferencesChanged, object: nil)
    }
}
extension Notification.Name { static let terminalPreferencesChanged = Notification.Name("AkittyTerminalPreferencesChanged") }

extension TerminalPreferences {
    private enum CodingKeys: String, CodingKey {
        case fontName, cjkFont, fontSize, shell, directory, scrollback, optionAsAlt, confirmPaste, confirmClipboardWrite, audibleBell, errorSound, programChrome, shellIntegration, folderHistory, throughput, quickTerminal, quickShortcut, theme, cursorStyle, profiles
        /// Present once shell integration defaulted on; earlier saves stored the old default (off), not a user choice.
        case shellIntegrationDefaultOn
        /// Read only: earlier versions kept a Silent mode switch that muted the bell and error sounds.
        case silentMode
    }
    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.init()
        fontName = (try? container.decodeIfPresent(String.self, forKey: .fontName)) ?? fontName
        cjkFont = (try? container.decodeIfPresent(String.self, forKey: .cjkFont)) ?? cjkFont
        fontSize = (try? container.decodeIfPresent(Double.self, forKey: .fontSize)) ?? fontSize
        shell = (try? container.decodeIfPresent(String.self, forKey: .shell)) ?? shell
        directory = (try? container.decodeIfPresent(String.self, forKey: .directory)) ?? directory
        scrollback = (try? container.decodeIfPresent(Int.self, forKey: .scrollback)) ?? scrollback
        optionAsAlt = (try? container.decodeIfPresent(Bool.self, forKey: .optionAsAlt)) ?? optionAsAlt
        confirmPaste = (try? container.decodeIfPresent(Bool.self, forKey: .confirmPaste)) ?? confirmPaste
        confirmClipboardWrite = (try? container.decodeIfPresent(Bool.self, forKey: .confirmClipboardWrite)) ?? confirmClipboardWrite
        // Missing or malformed sound settings stay quiet while the rest of the saved preferences load.
        audibleBell = (try? container.decodeIfPresent(Bool.self, forKey: .audibleBell)) ?? audibleBell
        errorSound = (try? container.decodeIfPresent(Bool.self, forKey: .errorSound)) ?? errorSound
        // A saved Silent mode was a choice to hear nothing; keep it until the user turns a sound on.
        if (try? container.decodeIfPresent(Bool.self, forKey: .silentMode)) == true { audibleBell = false; errorSound = false }
        // Missing on preferences saved before this switch existed. Default on so current sessions keep program chrome.
        throughput = (try? container.decodeIfPresent(TerminalThroughput.self, forKey: .throughput)) ?? throughput
        quickTerminal = (try? container.decodeIfPresent(Bool.self, forKey: .quickTerminal)) ?? quickTerminal
        quickShortcut = (try? container.decodeIfPresent(Int.self, forKey: .quickShortcut)) ?? quickShortcut
        theme = (try? container.decodeIfPresent(String.self, forKey: .theme)) ?? theme
        cursorStyle = (try? container.decodeIfPresent(CursorStyle.self, forKey: .cursorStyle)) ?? cursorStyle
        // A malformed profile list must not reset every other setting.
        profiles = ((try? container.decodeIfPresent([LossyProfile].self, forKey: .profiles)) ?? []).compactMap(\.profile)
        if (try? container.decode(Bool.self, forKey: .shellIntegrationDefaultOn)) == true {
            shellIntegration = (try? container.decodeIfPresent(Bool.self, forKey: .shellIntegration)) ?? shellIntegration
        }
        programChrome = (try? container.decodeIfPresent(Bool.self, forKey: .programChrome)) ?? programChrome
        folderHistory = (try? container.decodeIfPresent(Bool.self, forKey: .folderHistory)) ?? folderHistory
    }
    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(fontName, forKey: .fontName)
        try container.encode(cjkFont, forKey: .cjkFont)
        try container.encode(fontSize, forKey: .fontSize)
        try container.encode(shell, forKey: .shell)
        try container.encode(directory, forKey: .directory)
        try container.encode(scrollback, forKey: .scrollback)
        try container.encode(optionAsAlt, forKey: .optionAsAlt)
        try container.encode(confirmPaste, forKey: .confirmPaste)
        try container.encode(confirmClipboardWrite, forKey: .confirmClipboardWrite)
        try container.encode(audibleBell, forKey: .audibleBell)
        try container.encode(errorSound, forKey: .errorSound)
        try container.encode(programChrome, forKey: .programChrome)
        try container.encode(shellIntegration, forKey: .shellIntegration)
        try container.encode(folderHistory, forKey: .folderHistory)
        try container.encode(true, forKey: .shellIntegrationDefaultOn)
        try container.encode(throughput, forKey: .throughput)
        try container.encode(quickTerminal, forKey: .quickTerminal)
        try container.encode(quickShortcut, forKey: .quickShortcut)
        try container.encode(theme, forKey: .theme)
        try container.encode(cursorStyle, forKey: .cursorStyle)
        try container.encode(profiles, forKey: .profiles)
    }
}

struct PreferencesDraft {
    private(set) var saved: TerminalPreferences
    var draft: TerminalPreferences
    private(set) var savedAutomaticChecks: Bool
    var automaticChecks: Bool
    init(preferences: TerminalPreferences, automaticChecks: Bool) {
        saved = preferences; draft = preferences
        savedAutomaticChecks = automaticChecks; self.automaticChecks = automaticChecks
    }
    var hasChanges: Bool { draft != saved || automaticChecks != savedAutomaticChecks }
    mutating func markSaved() { saved = draft; savedAutomaticChecks = automaticChecks }
    mutating func mergePasteConfirmation(_ enabled: Bool) {
        // A choice made in a terminal updates an open Settings window without discarding other draft edits.
        if draft.confirmPaste == saved.confirmPaste { draft.confirmPaste = enabled }
        saved.confirmPaste = enabled
    }
    mutating func mergeClipboardWriteConfirmation(_ enabled: Bool) {
        if draft.confirmClipboardWrite == saved.confirmClipboardWrite { draft.confirmClipboardWrite = enabled }
        saved.confirmClipboardWrite = enabled
    }
}

enum SettingsTab: String, CaseIterable {
    case appearance = "Appearance", profiles = "Profiles", sessions = "Sessions"
    case sound = "Sound", keyboard = "Keyboard", siri = "Siri", agents = "Agents"
    case remoteControl = "Remote Control", updates = "Updates"

    var symbol: String {
        switch self {
        case .appearance: "paintpalette"
        case .profiles: "person.crop.rectangle"
        case .sessions: "terminal"
        case .sound: "speaker.wave.2"
        case .keyboard: "keyboard"
        case .siri: "waveform"
        case .agents: "person.2"
        case .remoteControl: "iphone"
        case .updates: "arrow.triangle.2.circlepath"
        }
    }
}

@MainActor final class SettingsNavigation: ObservableObject { @Published var tab = SettingsTab.appearance }

struct SettingsFontChoices {
    let monospaced: [String]
    let cjk: [String]
}

@MainActor private struct PreferencesView: View {
    @State private var state: PreferencesDraft
    @State private var error = ""
    @State private var selectedProfile: UUID?
    @State private var agentDraft = AgentIntegrationsView.Draft()
    @State private var tunnelDraft = RemoteControlSettingsView.TunnelDraft()
    @ObservedObject var navigation: SettingsNavigation
    let updater: UpdateController
    let defaults: UserDefaults
    let fonts: SettingsFontChoices?
    init(updater: UpdateController, defaults: UserDefaults, navigation: SettingsNavigation, fonts: SettingsFontChoices?) {
        self.updater = updater; self.defaults = defaults; self.navigation = navigation
        self.fonts = fonts
        _state = State(initialValue: PreferencesDraft(preferences: .load(from: defaults), automaticChecks: updater.automaticChecks))
    }
    private var draft: TerminalPreferences {
        get { state.draft }
        nonmutating set { state.draft = newValue }
    }
    private var automaticChecks: Bool {
        get { state.automaticChecks }
        nonmutating set { state.automaticChecks = newValue }
    }
    private var hasChanges: Bool { state.hasChanges }
    /// Keep a saved face selectable even when it is not installed any more, so the picker round-trips it.
    private var fontChoices: [String] { fontChoices(including: draft.fontName) }
    private var cjkChoices: [String] {
        let choices = fonts?.cjk ?? TerminalPreferences.availableCJKFonts()
        return draft.cjkFont.isEmpty || choices.contains(draft.cjkFont) ? choices : choices + [draft.cjkFont]
    }
    /// Binds to one profile by id, so deleting another profile never shifts the editor onto the wrong one.
    private func profileBinding(_ id: UUID) -> Binding<TerminalProfile>? {
        guard let profile = state.draft.profiles.first(where: { $0.id == id }) else { return nil }
        return Binding(get: { state.draft.profiles.first { $0.id == id } ?? profile },
                       set: { value in if let index = state.draft.profiles.firstIndex(where: { $0.id == id }) { state.draft.profiles[index] = value } })
    }
    private func fontChoices(including name: String) -> [String] {
        let choices = fonts?.monospaced ?? TerminalPreferences.availableFonts()
        return choices.contains(name) ? choices : choices + [name]
    }
    @ViewBuilder private func profileEditor(_ profile: Binding<TerminalProfile>) -> some View {
        Form {
            TextField("Name", text: profile.name).accessibilityIdentifier("profile-name")
            Picker("Font", selection: profile.fontName) { ForEach(fontChoices(including: profile.wrappedValue.fontName), id: \.self) { Text($0) } }
            Stepper("Font size: \(Int(profile.wrappedValue.fontSize)) pt", value: profile.fontSize, in: 9...36)
            Picker("Colours", selection: profile.theme) { ForEach(TerminalTheme.all) { Text($0.name).tag($0.id) } }
                .accessibilityIdentifier("profile-theme")
            Picker("Cursor", selection: profile.cursorStyle) { ForEach(CursorStyle.allCases, id: \.self) { Text($0.title).tag($0) } }
            TextField("Shell", text: profile.shell, prompt: Text("Default login shell"))
            HStack {
                TextField("Starting directory", text: profile.directory, prompt: Text("Home directory"))
                Button("Choose…") {
                    let panel = NSOpenPanel(); panel.canChooseDirectories = true; panel.canChooseFiles = false; panel.allowsMultipleSelection = false
                    if panel.runModal() == .OK { profile.wrappedValue.directory = panel.url?.path ?? "" }
                }.accessibilityLabel("Choose profile starting directory")
            }
            Stepper("Scrollback: \(profile.wrappedValue.scrollback) lines", value: profile.scrollback, in: 0...20000, step: 1000)
        }.formStyle(.grouped)
    }
    private var profilesTab: some View {
        HStack(alignment: .top, spacing: 12) {
            VStack(alignment: .leading, spacing: 6) {
                List(selection: $selectedProfile) {
                    ForEach(state.draft.profiles) { Text($0.name.isEmpty ? "Untitled" : $0.name).tag($0.id) }
                }.frame(width: 170).accessibilityIdentifier("profile-list")
                HStack(spacing: 4) {
                    Button { addProfile(copying: nil) } label: { Image(systemName: "plus") }
                        .help("New profile from the current defaults").accessibilityLabel("Add profile").accessibilityIdentifier("add-profile")
                        .disabled(state.draft.profiles.count >= TerminalProfile.maximumCount)
                    Button { if let id = selectedProfile { addProfile(copying: id) } } label: { Image(systemName: "plus.square.on.square") }
                        .help("Duplicate the selected profile").accessibilityLabel("Duplicate profile")
                        .disabled(selectedProfile == nil || state.draft.profiles.count >= TerminalProfile.maximumCount)
                    Button {
                        if let id = selectedProfile { state.draft.profiles.removeAll { $0.id == id }; selectedProfile = state.draft.profiles.first?.id }
                    } label: { Image(systemName: "minus") }
                        .help("Delete the selected profile").accessibilityLabel("Delete profile").accessibilityIdentifier("delete-profile")
                        .disabled(selectedProfile == nil)
                }
            }
            VStack(alignment: .leading) {
                if let id = selectedProfile, let profile = profileBinding(id) { profileEditor(profile) }
                else {
                    Text(state.draft.profiles.isEmpty ? "No profiles yet. Add one to keep different fonts, colours and shells for different projects." : "Select a profile to edit it.")
                        .foregroundStyle(.secondary).frame(maxWidth: .infinity, maxHeight: .infinity)
                }
                Text("Open one with Shell → New Window/Tab with Profile. Tabs and splits keep the profile of the pane they open from. Other options use your defaults.")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }.padding()
            .onAppear { if selectedProfile == nil { selectedProfile = state.draft.profiles.first?.id } }
    }
    /// Both sounds start off. Each switch names the one event that makes a sound, so turning one on cannot surprise.
    private var soundTab: some View {
        Form {
            Section {
                Toggle("Play a sound when a program rings the bell", isOn: $state.draft.audibleBell)
                    .accessibilityIdentifier("audible-bell")
                Text("Programs ring the terminal bell (BEL) for attention, for example at the end of a long command. At most once a second. Background tabs show 🔔 either way.").font(.caption).foregroundStyle(.secondary)
                Toggle("Play a sound for errors", isOn: $state.draft.errorSound)
                    .accessibilityIdentifier("error-sound")
                Text("When a terminal action fails or a ⌘ shortcut does nothing. The status bar shows errors either way.").font(.caption).foregroundStyle(.secondary)
                HStack {
                    Text("AkiTTY is silent by default. Changes apply to open terminals when you click Apply. The sound and its volume follow macOS Settings → Sound → Alert sound.").font(.caption).foregroundStyle(.secondary)
                    Spacer()
                    Button("Play Sample") { NSSound.beep() }
                        .help("Play the macOS alert sound at its current volume")
                        .accessibilityIdentifier("play-alert-sample")
                }
            } header: { Text("Alert Sounds") }
        }.formStyle(.grouped)
    }
    private func addProfile(copying id: UUID?) {
        var profile: TerminalProfile
        if let id, let source = state.draft.profiles.first(where: { $0.id == id }) {
            profile = source; profile.id = UUID(); profile.name = state.draft.unusedProfileName("\(source.trimmedName) Copy")
        } else { profile = TerminalProfile(name: state.draft.unusedProfileName(), from: state.draft) }
        state.draft.profiles.append(profile); selectedProfile = profile.id
    }
    @ViewBuilder private var detail: some View {
        switch navigation.tab {
        case .appearance:
            Form {
                Section("Text and Colours") {
                    Picker("Font", selection: $state.draft.fontName) { ForEach(fontChoices, id: \.self) { Text($0) } }
                    Picker("CJK font", selection: $state.draft.cjkFont) {
                        Text("Automatic").tag("")
                        ForEach(cjkChoices, id: \.self) { Text($0).tag($0) }
                    }
                    Text("Chinese, Japanese and Korean text. Automatic follows your system language.").font(.caption).foregroundStyle(.secondary)
                    Stepper("Font size: \(Int(draft.fontSize)) pt", value: $state.draft.fontSize, in: 9...36)
                    Text("Applies to open terminals. ⌘+ and ⌘− adjust an individual pane.").font(.caption).foregroundStyle(.secondary)
                    Picker("Colours", selection: $state.draft.theme) { ForEach(TerminalTheme.all) { Text($0.name).tag($0.id) } }
                        .accessibilityIdentifier("default-theme")
                    Picker("Cursor", selection: $state.draft.cursorStyle) { ForEach(CursorStyle.allCases, id: \.self) { Text($0.title).tag($0) } }
                    Text("Programs can still change colours while they run. Panes opened with a profile use the profile's choices.").font(.caption).foregroundStyle(.secondary)
                }
            }.formStyle(.grouped)
        case .profiles:
            profilesTab
        case .sessions:
            Form {
                Section("Clipboard") {
                    Toggle("Confirm multiline and control-character pastes", isOn: $state.draft.confirmPaste)
                        .accessibilityIdentifier("confirm-paste")
                    Text("Applies to open terminals. Turn this on to restore confirmation after choosing Don't ask again.").font(.caption).foregroundStyle(.secondary)
                    Toggle("Ask before programs copy to the clipboard", isOn: $state.draft.confirmClipboardWrite)
                        .accessibilityIdentifier("confirm-clipboard-write")
                    Text("Programs copy with OSC 52. When off, copies happen silently and the status bar notes them. Programs can never read the clipboard.").font(.caption).foregroundStyle(.secondary)
                }
                Section("New Terminals") {
                    Toggle("Shell integration (bash and zsh)", isOn: $state.draft.shellIntegration)
                    Text("Records command boundaries, exit status and working directories in new terminals. Does not modify startup files. Other shells start normally.").font(.caption).foregroundStyle(.secondary)
                    Toggle("Command history on Tab and Up/Down (zsh)", isOn: $state.draft.folderHistory)
                        .disabled(!draft.shellIntegration)
                    VStack(alignment: .leading, spacing: 8) {
                        Text("Type the start of a command, then Tab lists the five most recent matches, this folder's first. Commands starting with a space are not saved.").font(.caption).foregroundStyle(.secondary)
                        Button("Clear History") {
                            do { try TerminalPreferences.clearFolderHistory(); error = "" }
                            catch { self.error = error.localizedDescription }
                        }
                            .help("Delete the saved command history")
                            .accessibilityIdentifier("clear-folder-history")
                    }
                    TextField("Shell", text: $state.draft.shell, prompt: Text("Default login shell"))
                    HStack {
                        TextField("Starting directory", text: $state.draft.directory, prompt: Text("Home directory"))
                            .accessibilityIdentifier("starting-directory")
                        Button("Clear") { draft.directory = "" }
                            .disabled(draft.directory.isEmpty)
                            .help("Use your home directory for new terminals")
                            .accessibilityLabel("Clear starting directory")
                            .accessibilityIdentifier("clear-starting-directory")
                        Button("Choose…") {
                            let panel = NSOpenPanel(); panel.canChooseDirectories = true; panel.canChooseFiles = false; panel.allowsMultipleSelection = false
                            if panel.runModal() == .OK { draft.directory = panel.url?.path ?? "" }
                        }.accessibilityLabel("Choose starting directory")
                    }
                    Stepper("Scrollback: \(draft.scrollback) lines", value: $state.draft.scrollback, in: 0...20000, step: 1000)
                    Text("Shell, directory and scrollback changes apply to new tabs and splits.").font(.caption).foregroundStyle(.secondary)
                }
                Section("Performance") {
                    Picker("Terminal throughput", selection: $state.draft.throughput) {
                        ForEach(TerminalThroughput.allCases, id: \.self) { Text($0.title).tag($0) }
                    }.pickerStyle(.segmented)
                        .accessibilityIdentifier("terminal-throughput")
                    Text("Ultra finishes heavy output sooner and with less CPU when three or more panes print at once. Other panes may redraw a few milliseconds later meanwhile. One or two busy panes run no faster. Applies to open terminals, but not to persistent workspaces.").font(.caption).foregroundStyle(.secondary)
                }
            }.formStyle(.grouped)
        case .sound:
            soundTab
        case .keyboard:
            Form {
                Section("Quick Terminal") {
                    Toggle("Enable global quick terminal", isOn: $state.draft.quickTerminal)
                    Picker("Shortcut", selection: $state.draft.quickShortcut) {
                        ForEach(0..<GlobalShortcut.names.count, id: \.self) { Text(GlobalShortcut.names[$0]).tag($0) }
                    }.disabled(!draft.quickTerminal)
                    Text("Enable Quick Terminal to choose a shortcut. It opens on the display under the pointer and keeps running when hidden.").font(.caption).foregroundStyle(.secondary)
                }
                Section("Terminal Behaviour") {
                    Toggle("Use Option as Alt", isOn: $state.draft.optionAsAlt)
                    Text("Sends Escape-prefixed keys to terminal apps. Leave off to type accented characters using Option.").font(.caption).foregroundStyle(.secondary)
                    Toggle("Allow programs to set the status bar", isOn: $state.draft.programChrome)
                    Text("Programs can show a status line, progress, and a small mark on their tab while they work. Turning this off ignores their updates.").font(.caption).foregroundStyle(.secondary)
                }
            }.formStyle(.grouped)
        case .siri:
            SiriSettingsView()
        case .agents:
            AgentIntegrationsView(defaults: defaults, draft: agentDraft)
        case .remoteControl:
            RemoteControlSettingsView(draft: tunnelDraft)
        case .updates:
            Form {
                Section("Software Updates") {
                    Toggle("Check for updates automatically", isOn: $state.automaticChecks)
                    Text("Available updates appear in the title bar. Downloads and restarts require your action.").font(.caption).foregroundStyle(.secondary)
                    Button("Check for Updates…") { updater.checkForUpdates(nil) }
                }
            }.formStyle(.grouped)
        }
    }

    var body: some View {
        HStack(spacing: 0) {
            List(selection: Binding<SettingsTab?>(
                get: { navigation.tab },
                set: { if let tab = $0 { navigation.tab = tab } }
            )) {
                ForEach(SettingsTab.allCases, id: \.self) { tab in
                    Label(tab.rawValue, systemImage: tab.symbol).tag(tab)
                }
            }
            .listStyle(.sidebar)
            .accessibilityLabel("Settings categories")
            .frame(width: 176)
            Divider()
            VStack(spacing: 0) {
                Text(navigation.tab == .siri ? "Siri and Shortcuts" : navigation.tab.rawValue)
                    .font(.title2.bold()).accessibilityAddTraits(.isHeader)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 20).padding(.top, 16)
                detail.frame(maxWidth: .infinity, maxHeight: .infinity)
                if hasChanges || !error.isEmpty {
                    Divider()
                    HStack {
                        if !error.isEmpty {
                            Text(error).foregroundStyle(.red).font(.caption).accessibilityIdentifier("settings-error")
                            Button("Dismiss") { error = "" }.accessibilityLabel("Dismiss settings error")
                        } else if hasChanges {
                            Text("Unsaved changes").foregroundStyle(.secondary)
                        }
                        Spacer()
                        Button("Apply") {
                            do {
                                _ = try draft.validated()
                                try (NSApp.delegate as? AkittyApplication)?.configureQuickTerminal(draft)
                                try draft.throughput.apply()
                                try draft.save(to: defaults); updater.automaticChecks = automaticChecks
                                state.markSaved(); error = ""
                            } catch { self.error = error.localizedDescription }
                        }.keyboardShortcut(.defaultAction)
                            .disabled(!hasChanges)
                            .accessibilityIdentifier("apply-preferences")
                    }.padding(12)
                }
            }
        }
        .frame(minWidth: PreferencesWindow.minimumSize.width, minHeight: PreferencesWindow.minimumSize.height)
        .background(.background)
        .onReceive(NotificationCenter.default.publisher(for: .terminalPreferencesChanged)) { _ in
            let current = TerminalPreferences.load(from: defaults)
            state.mergePasteConfirmation(current.confirmPaste)
            state.mergeClipboardWriteConfirmation(current.confirmClipboardWrite)
        }
    }
}

@MainActor final class PreferencesWindow: NSWindowController {
    static let minimumSize = NSSize(width: 740, height: 420)
    private let navigation = SettingsNavigation()
    var selectedTab: SettingsTab { navigation.tab }
    func select(_ tab: SettingsTab) { navigation.tab = tab }
    init(updater: UpdateController, defaults: UserDefaults = .standard, fonts: SettingsFontChoices? = nil) {
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 920, height: 620), styleMask: [.titled, .closable, .miniaturizable, .resizable], backing: .buffered, defer: false)
        window.title = "Settings"; window.isReleasedWhenClosed = false
        window.contentMinSize = Self.minimumSize
        let host = NSHostingController(rootView: PreferencesView(updater: updater, defaults: defaults, navigation: navigation, fonts: fonts))
        // Prefer the window's content size so Forms receive a bounded height and scroll, instead of
        // growing to their ideal size and clipping in the window.
        host.sizingOptions = [.minSize]
        window.contentViewController = host
        window.center(); super.init(window: window)
    }
    required init?(coder: NSCoder) { nil }
}

/// Decodes one saved profile without failing the list: a malformed entry becomes nil instead of dropping every profile.
private struct LossyProfile: Decodable {
    let profile: TerminalProfile?
    init(from decoder: Decoder) throws { profile = try? TerminalProfile(from: decoder) }
}
