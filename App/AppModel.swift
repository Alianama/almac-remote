// SPDX-License-Identifier: GPL-2.0-or-later
// Almac Remote — based on mRemoteNXT, Copyright (c) 2026 Razvan Cremenescu
// See LICENSE for full text.

import SwiftUI
import AppKit
import MRNGCore
import LocalAuthentication
import SwiftTerm

/// An open session backed by a tab.
struct Session: Identifiable {
    enum Kind { case ssh, telnet, http, externalApp, rdp, sftp, externalTool, localShell, unsupported }
    /// Whether this session needs to tunnel through an SSH jump host before the
    /// real protocol connection can start, and how that's going.
    enum ProxyState: Equatable {
        case none                  // no ProxyJump configured — connect directly
        case connecting            // tunnel process starting / port not ready yet
        case ready(Int)            // tunnel up — connect to 127.0.0.1:<port> instead
        case failed(String)
    }
    /// Side by side (new pane to the right) or stacked (new pane below).
    enum SplitDirection { case horizontal, vertical }
    let id = UUID()
    var title: String
    let kind: Kind
    let node: MRNGNode
    let password: String
    let panel: String
    var command: String? = nil // for .externalTool: the resolved command line
    var proxyState: ProxyState = .none
    /// When set, this session is one pane of a multi-pane split (up to
    /// `AppModel.maxSplitPanes`); every session sharing the same group id renders
    /// together. Only the primary appears in the tab bar — see `sessions(inPanel:)`.
    var splitGroupID: UUID? = nil
    /// True for exactly one session per split group: the one that appears in the
    /// tab bar and owns the group's layout direction.
    var isSplitPrimary: Bool = false
    var splitDirection: SplitDirection? = nil
}

/// External tool: a command line with macros (%Host%, %Username%, %Port%, %Password%, %Domain%, %Name%).
struct ExternalTool: Codable, Identifiable, Hashable {
    var id = UUID()
    var name: String
    var commandLine: String
}

/// A standalone TOTP (2FA) entry — a personal-authenticator-style vault, independent
/// of any RDP/SSH connection. The secret is stored encrypted, same scheme as
/// connection passwords (see `AppModel.encryptAuthenticatorSecret`).
enum MasterPasswordSheetMode { case unlock, change }

struct AuthenticatorEntry: Codable, Identifiable, Hashable {
    var id = UUID()
    var label: String
    var encryptedSecret: String
}

/// A visible row in the flattened tree (carrying its depth for indentation).
struct FlatRow: Identifiable {
    let node: MRNGNode
    let depth: Int
    var id: String { node.id }
}

enum DropPos { case above, below, into }
struct DropIndicator: Equatable { let id: String; let pos: DropPos }

/// On-disk record of the open sessions for a given file, so they can be
/// reopened on next launch. Stores only node IDs + panel — never passwords
/// (those are re-derived from the confCons file on restore).
private struct SavedSessionState: Codable {
    struct Item: Codable { let nodeID: String; let sftp: Bool; let panel: String }
    let file: String
    let items: [Item]
    let selectedNodeID: String?
    let selectedSftp: Bool
    let selectedPanel: String?
}

@MainActor
final class AppModel: ObservableObject {
    @Published var doc: ConfCons?
    @Published var loadError: String?
    @Published var fileURL: URL?
    @Published var selectedNodeID: String?
    /// Node whose sidebar row should show an inline rename text field right
    /// now — set when a new folder/connection is created, like Finder.
    @Published var renamingNodeID: String?
    @Published var searchText: String = ""
    @Published var sessions: [Session] = [] {
        didSet { persistSessionState() }
    }
    @Published var selectedSessionID: UUID? {
        didSet {
            persistSessionState()
            focusedSessionID = selectedSessionID
        }
    }
    /// Which pane has keyboard focus within the selected tab — usually the same as
    /// `selectedSessionID`, but differs while a split tab's second pane is focused.
    @Published var focusedSessionID: UUID? {
        didSet {
            let id = focusedSessionID.map { String($0.uuidString.prefix(8)) } ?? "nil"
            AppLog.log("focusedSessionID -> \(id)")
        }
    }
    @Published var selectedPanel: String? {
        didSet { persistSessionState() }
    }
    @Published var expandedIDs: Set<String> = [] {
        didSet { saveExpanded() }
    }
    @Published var dirty = false
    @Published var treeVersion = 0
    @Published var pendingDelete: MRNGNode?
    @Published var dropIndicator: DropIndicator?
    private var dropClearWork: DispatchWorkItem?

    /// Sets the indicator and schedules auto-clear (~0.35s after the drag stops).
    func setDropIndicator(_ ind: DropIndicator) {
        if dropIndicator != ind { dropIndicator = ind }
        dropClearWork?.cancel()
        let w = DispatchWorkItem { [weak self] in self?.dropIndicator = nil }
        dropClearWork = w
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.35, execute: w)
    }

    func clearDropIndicator() {
        dropClearWork?.cancel()
        dropIndicator = nil
    }
    @Published var uiFontSize: Double = 13 {
        didSet { UserDefaults.standard.set(uiFontSize, forKey: "uiFontSize") }
    }
    @Published var terminalFontSize: Double = 13 {
        didSet { UserDefaults.standard.set(terminalFontSize, forKey: "terminalFontSize") }
    }
    @Published var terminalTheme: String = "Implicit" {
        didSet { UserDefaults.standard.set(terminalTheme, forKey: "terminalTheme") }
    }
    /// Drives the theme picker sheet from both the toolbar (quick access) and
    /// the Settings > Appearance tab. Transient UI state — not persisted.
    @Published var showThemePicker: Bool = false
    @Published var rowHeight: Double = 22 {
        didSet { UserDefaults.standard.set(rowHeight, forKey: "rowHeight") }
    }
    /// Terminal scrollback line count (SwiftTerm defaults to 500).
    @Published var terminalScrollback: Double = 5000 {
        didSet { UserDefaults.standard.set(terminalScrollback, forKey: "terminalScrollback") }
    }
    @Published var appTheme: AppTheme = .native {
        didSet {
            UserDefaults.standard.set(appTheme.rawValue, forKey: "appTheme")
            guard appTheme != oldValue else { return }
            // Terminal follows the skin; leaving Classic remembers the user's own terminal theme
            // so switching back restores it.
            let key = "terminalThemeBeforePixel"
            if oldValue == .native { UserDefaults.standard.set(terminalTheme, forKey: key) }
            terminalTheme = appTheme == .native
                ? UserDefaults.standard.string(forKey: key) ?? "Implicit"
                : appTheme.terminalThemeName
        }
    }
    /// nil = native macOS look.
    var themePalette: AppTheme.Palette? { appTheme.palette }
    @Published var showProtocol: Bool = false {
        didSet { UserDefaults.standard.set(showProtocol, forKey: "showProtocol") }
    }
    /// Sidebar tree shows each connection's hostname/IP instead of its name.
    @Published var sidebarShowsHostname: Bool = false {
        didSet { UserDefaults.standard.set(sidebarShowsHostname, forKey: "sidebarShowsHostname") }
    }
    @Published var showPasswordPlain: Bool = false {
        didSet { UserDefaults.standard.set(showPasswordPlain, forKey: "showPasswordPlain") }
    }
    @Published var cursorBlinkSpeed: CursorBlinkSpeed = .medium {
        didSet { UserDefaults.standard.set(cursorBlinkSpeed.rawValue, forKey: "cursorBlinkSpeed") }
    }
    @Published var updateTabTitleFromTerminal: Bool = true {
        didSet { UserDefaults.standard.set(updateTabTitleFromTerminal, forKey: "updateTabTitleFromTerminal") }
    }
    // Not persisted: the editor sheet is tied to a live `selectedNodeID`, which
    // isn't itself restored across launches — persisting this flag alone left
    // the app launching into an empty, input-blocking sheet (isPresented=true,
    // no node to show). Always start closed.
    @Published var editorVisible: Bool = false
    /// Set right before `editorVisible` when opening the editor for a
    /// brand-new (never-saved) connection, so its Discard button can delete
    /// the node instead of just reverting attribute edits on it.
    @Published var editingIsNewConnection: Bool = false
    @Published var showAskAI: Bool = false
    /// Inside the AI panel: false = Chat, true = Agent (types commands into a terminal tab).
    @Published var agentMode: Bool = false
    let agent = TerminalAgent()
    /// User-draggable width of the Ask AI panel, like the sidebar's own resize
    /// handle. No `didSet` persist-on-every-mutation on purpose — the drag
    /// handle updates this on every pixel of mouse movement, and a native
    /// NSSplitView resize doesn't touch disk mid-drag either. The handle
    /// calls `persistAskAIPanelWidth()` once, only when the drag ends.
    @Published var askAIPanelWidth: Double = 360
    func persistAskAIPanelWidth() {
        UserDefaults.standard.set(askAIPanelWidth, forKey: "askAIPanelWidth")
    }
    /// Which installed AI CLI "Ask AI" shells out to for the next message.
    @Published var aiProvider: AIProvider = .claude {
        didSet { UserDefaults.standard.set(aiProvider.rawValue, forKey: "aiProvider") }
    }
    /// Providers offered in the picker/settings — disabling one hides it
    /// without touching whether its CLI is actually installed.
    @Published var aiEnabledProviders: Set<AIProvider> = Set(AIProvider.allCases) {
        didSet {
            UserDefaults.standard.set(aiEnabledProviders.map(\.rawValue), forKey: "aiEnabledProviders")
            if !aiEnabledProviders.contains(aiProvider), let fallback = aiEnabledProviders.first {
                aiProvider = fallback
            }
        }
    }
    /// Per-provider override for the CLI binary to run (empty = auto-detect
    /// via PATH / common install dirs, see `AIAssistant.binaryPath`).
    @Published var aiCLIPathOverrides: [String: String] = [:] {
        didSet { UserDefaults.standard.set(aiCLIPathOverrides, forKey: "aiCLIPathOverrides") }
    }
    func aiCLIPath(for provider: AIProvider) -> String { aiCLIPathOverrides[provider.rawValue] ?? "" }
    func setAICLIPath(_ path: String, for provider: AIProvider) { aiCLIPathOverrides[provider.rawValue] = path }

    /// Per-provider extra environment variables, kept as raw "KEY=VALUE"
    /// lines (one per line) so the Settings text box round-trips exactly
    /// what the user typed, including a line they're still editing.
    @Published var aiEnvironmentText: [String: String] = [:] {
        didSet { UserDefaults.standard.set(aiEnvironmentText, forKey: "aiEnvironmentText") }
    }
    func aiEnvironmentText(for provider: AIProvider) -> String { aiEnvironmentText[provider.rawValue] ?? "" }
    func setAIEnvironmentText(_ text: String, for provider: AIProvider) { aiEnvironmentText[provider.rawValue] = text }
    /// Parses that provider's environment text into a dictionary — blank
    /// lines, comments ("#...") and lines without "=" are ignored.
    func aiEnvironment(for provider: AIProvider) -> [String: String] {
        var out: [String: String] = [:]
        for line in aiEnvironmentText(for: provider).split(separator: "\n") {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            guard !trimmed.isEmpty, !trimmed.hasPrefix("#"), let eq = trimmed.firstIndex(of: "=") else { continue }
            let key = String(trimmed[trimmed.startIndex..<eq]).trimmingCharacters(in: .whitespaces)
            guard !key.isEmpty else { continue }
            out[key] = String(trimmed[trimmed.index(after: eq)...]).trimmingCharacters(in: .whitespaces)
        }
        return out
    }

    /// Configured `--model`/`-m` choices per provider (add/remove in
    /// Settings) — keyed by `AIProvider.rawValue`.
    @Published var aiModelEntries: [String: [AIModelEntry]] = [:] {
        didSet { saveAIModelEntries() }
    }
    /// Which entry's `modelID` is the default for a provider. Empty means
    /// "no --model flag" — let that CLI use its own account default.
    @Published var aiDefaultModelID: [String: String] = [:] {
        didSet { UserDefaults.standard.set(aiDefaultModelID, forKey: "aiDefaultModelID") }
    }
    func models(for provider: AIProvider) -> [AIModelEntry] { aiModelEntries[provider.rawValue] ?? [] }
    func setModels(_ entries: [AIModelEntry], for provider: AIProvider) { aiModelEntries[provider.rawValue] = entries }
    func defaultModelID(for provider: AIProvider) -> String { aiDefaultModelID[provider.rawValue] ?? "" }
    func setDefaultModel(_ modelID: String, for provider: AIProvider) { aiDefaultModelID[provider.rawValue] = modelID }

    /// "Ask AI" conversation threads — the panel can hold several and switch
    /// between them (all persisted).
    @Published var aiChatSessions: [AIChatSession] = [] {
        didSet { saveAIChatSessions() }
    }
    @Published var activeAIChatSessionID: UUID? {
        didSet { UserDefaults.standard.set(activeAIChatSessionID?.uuidString, forKey: "activeAIChatSessionID") }
    }
    var activeAIChatSession: AIChatSession? {
        aiChatSessions.first { $0.id == activeAIChatSessionID }
    }
    /// Returns the id of a valid active session, creating one if none exists yet.
    @discardableResult
    func ensureActiveAIChatSession() -> UUID {
        if let id = activeAIChatSessionID, aiChatSessions.contains(where: { $0.id == id }) { return id }
        return newAIChatSession()
    }
    @discardableResult
    func newAIChatSession() -> UUID {
        let session = AIChatSession()
        aiChatSessions.insert(session, at: 0)
        activeAIChatSessionID = session.id
        return session.id
    }
    func deleteAIChatSession(_ id: UUID) {
        aiChatSessions.removeAll { $0.id == id }
        if activeAIChatSessionID == id {
            activeAIChatSessionID = aiChatSessions.first?.id
        }
    }
    func appendAIChatMessage(_ message: AIChatMessage, toSession id: UUID) {
        guard let idx = aiChatSessions.firstIndex(where: { $0.id == id }) else { return }
        aiChatSessions[idx].messages.append(message)
        aiChatSessions[idx].updatedAt = Date()
        if aiChatSessions[idx].title.isEmpty, message.role == .user {
            aiChatSessions[idx].title = String(message.text.prefix(40))
        }
    }
    /// That provider's own conversation id for this chat thread, if any turn
    /// has happened yet — passed back as `--resume` so the next message
    /// continues with context instead of starting over.
    func providerSessionToken(for provider: AIProvider, sessionID: UUID) -> String? {
        aiChatSessions.first(where: { $0.id == sessionID })?.providerSessionTokens[provider.rawValue]
    }
    func setProviderSessionToken(_ token: String?, for provider: AIProvider, sessionID: UUID) {
        guard let token, let idx = aiChatSessions.firstIndex(where: { $0.id == sessionID }) else { return }
        aiChatSessions[idx].providerSessionTokens[provider.rawValue] = token
    }
    @Published var closeTabOnDisconnect: Bool = false {
        didSet { UserDefaults.standard.set(closeTabOnDisconnect, forKey: "closeTabOnDisconnect") }
    }
    /// Reopen (and reconnect) the connections that were open when the app last
    /// quit. Default on. Restored on launch after the file auto-loads.
    @Published var restoreSessions: Bool = true {
        didSet { UserDefaults.standard.set(restoreSessions, forKey: "restoreSessions") }
    }
    /// When on, FreeRDP writes a DEBUG log to ~/Library/Logs/AlmacRemote/AlmacRemote.log
    /// so RDP connection failures can be diagnosed. Off by default (verbose).
    @Published var diagnosticLogging: Bool = false {
        didSet {
            UserDefaults.standard.set(diagnosticLogging, forKey: "diagnosticLogging")
            AppModel.applyDiagnosticLogging(diagnosticLogging)
        }
    }
    @Published var externalTools: [ExternalTool] = [] {
        didSet { saveTools() }
    }
    /// Standalone TOTP vault (not tied to any connection) — see `AuthenticatorEntry`.
    @Published var authenticatorEntries: [AuthenticatorEntry] = [] {
        didSet { saveAuthenticatorEntries() }
    }
    /// User-created terminal themes (start from a Ghostty-sourced built-in,
    /// tweak colors, save as new) — a name here shadows a built-in of the same name.
    @Published var customThemes: [String: TerminalTheme] = [:] {
        didSet {
            TerminalThemes.custom = customThemes
            saveCustomThemes()
        }
    }

    /// Auto-lock the app after `idleLockMinutes` of no keyboard/mouse activity
    /// in this app (including time spent away in another app), requiring
    /// Touch ID / the Mac password to get back in. Off by default.
    @Published var lockEnabled: Bool = false {
        didSet {
            UserDefaults.standard.set(lockEnabled, forKey: "lockEnabled")
            startIdleMonitoring()
        }
    }
    @Published var idleLockMinutes: Double = 5 {
        didSet { UserDefaults.standard.set(idleLockMinutes, forKey: "idleLockMinutes") }
    }
    @Published var isLocked: Bool = false
    @Published var lockAuthError: String?
    private var idleCheckTimer: Timer?
    /// Polling fallback for terminal focus reclaim — see `installLifecycleLogging`.
    private var focusWatchdogTimer: Timer?
    private var localActivityMonitor: Any?
    private var lastActivityDate = Date()

    func lockNow() {
        guard lockEnabled, !isLocked else { return }
        isLocked = true
        lockAuthError = nil
        // Prompting while the app isn't frontmost (e.g. the lock fired while
        // the user was away in another app) can't present properly and just
        // spawns a broken, repeating Touch ID sheet — wait for
        // didBecomeActiveNotification instead in that case.
        if NSApp.isActive { authenticateToUnlock() }
    }

    /// Prompts Touch ID with fallback to the Mac account password — the OS
    /// handles both, we just ask for "device owner authentication".
    func authenticateToUnlock() {
        let context = LAContext()
        var error: NSError?
        guard context.canEvaluatePolicy(.deviceOwnerAuthentication, error: &error) else {
            lockAuthError = error?.localizedDescription
            return
        }
        context.evaluatePolicy(.deviceOwnerAuthentication, localizedReason: t("Security.UnlockReason")) { [weak self] success, evalError in
            DispatchQueue.main.async {
                guard let self else { return }
                if success {
                    self.isLocked = false
                    self.lockAuthError = nil
                    self.lastActivityDate = Date()
                } else {
                    self.lockAuthError = evalError?.localizedDescription
                }
            }
        }
    }

    private func startIdleMonitoring() {
        idleCheckTimer?.invalidate()
        idleCheckTimer = nil
        if let m = localActivityMonitor { NSEvent.removeMonitor(m) }
        localActivityMonitor = nil
        guard lockEnabled else { return }
        lastActivityDate = Date()
        // Local monitor only sees events delivered to this app — no
        // Accessibility/Input Monitoring permission required, unlike a
        // system-wide idle read.
        localActivityMonitor = NSEvent.addLocalMonitorForEvents(matching: [.keyDown, .leftMouseDown, .rightMouseDown, .scrollWheel]) { [weak self] event in
            self?.lastActivityDate = Date()
            return event
        }
        idleCheckTimer = Timer.scheduledTimer(withTimeInterval: 5, repeats: true) { [weak self] _ in
            guard let self, self.lockEnabled, !self.isLocked else { return }
            if Date().timeIntervalSince(self.lastActivityDate) >= self.idleLockMinutes * 60 {
                self.lockNow()
            }
        }
    }

    /// Directory where diagnostic logs are written.
    static var logDirectory: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Logs/AlmacRemote", isDirectory: true)
    }

    static func applyDiagnosticLogging(_ on: Bool) {
        if on {
            try? FileManager.default.createDirectory(at: logDirectory, withIntermediateDirectories: true)
        }
        RDPClient.setDiagnosticLogging(on, directory: logDirectory.path)
    }

    /// Active passphrase for encrypting/decrypting every stored connection
    /// password, proxy-jump password, and TOTP secret (this document's and the
    /// standalone Authenticator vault's). Defaults to mRemoteNG's well-known
    /// default until the user unlocks a custom-protected file or sets one via
    /// `changeMasterPassword(to:)` — see `Security.Menu` in the app's menu bar.
    private(set) var masterPassword = MRNGCrypto.defaultPassword
    @Published var masterPasswordSheetVisible = false
    @Published var masterPasswordSheetMode: MasterPasswordSheetMode = .unlock
    @Published var masterPasswordError: String?
    /// Whether the master password is currently saved in the Keychain
    /// (Touch ID / account password gated) — see `MasterPasswordKeychain`.
    @Published var masterPasswordKeychainSaved: Bool = MasterPasswordKeychain.isSaved
    /// Set when `tryUnlockFromKeychainOrPrompt` runs before the app is
    /// frontmost (e.g. during launch's auto-reopen) — Touch ID can't present
    /// properly yet, same issue `lockNow()` works around. Retried once the
    /// app actually becomes active.
    private var pendingKeychainUnlockAttempt = false

    init() {
        if let v = UserDefaults.standard.object(forKey: "uiFontSize") as? Double { uiFontSize = v }
        if let v = UserDefaults.standard.object(forKey: "terminalFontSize") as? Double { terminalFontSize = v }
        if let v = UserDefaults.standard.string(forKey: "terminalTheme") { terminalTheme = v }
        if let v = UserDefaults.standard.object(forKey: "rowHeight") as? Double { rowHeight = v }
        if let v = UserDefaults.standard.object(forKey: "terminalScrollback") as? Double { terminalScrollback = v }
        if let v = UserDefaults.standard.object(forKey: "askAIPanelWidth") as? Double { askAIPanelWidth = v }
        if let v = UserDefaults.standard.string(forKey: "aiProvider"), let p = AIProvider(rawValue: v) { aiProvider = p }
        if let v = UserDefaults.standard.object(forKey: "showProtocol") as? Bool { showProtocol = v }
        if let v = UserDefaults.standard.string(forKey: "appTheme"), let th = AppTheme(rawValue: v) { appTheme = th }
        if let v = UserDefaults.standard.object(forKey: "sidebarShowsHostname") as? Bool { sidebarShowsHostname = v }
        if let v = UserDefaults.standard.object(forKey: "showPasswordPlain") as? Bool { showPasswordPlain = v }
        if let v = UserDefaults.standard.string(forKey: "cursorBlinkSpeed"),
           let s = CursorBlinkSpeed(rawValue: v) { cursorBlinkSpeed = s }
        if let v = UserDefaults.standard.object(forKey: "updateTabTitleFromTerminal") as? Bool { updateTabTitleFromTerminal = v }
        if let v = UserDefaults.standard.object(forKey: "closeTabOnDisconnect") as? Bool { closeTabOnDisconnect = v }
        if let v = UserDefaults.standard.object(forKey: "restoreSessions") as? Bool { restoreSessions = v }
        if let v = UserDefaults.standard.object(forKey: "diagnosticLogging") as? Bool { diagnosticLogging = v }
        if let v = UserDefaults.standard.object(forKey: "lockEnabled") as? Bool { lockEnabled = v }
        if let v = UserDefaults.standard.object(forKey: "idleLockMinutes") as? Double { idleLockMinutes = v }
        AppModel.applyDiagnosticLogging(diagnosticLogging)
        startIdleMonitoring()
        loadTools()
        loadCustomThemes()
        loadAuthenticatorEntries()
        loadAIChatState()
        // Auto-reopen the last file used (if it still exists on disk).
        if let saved = UserDefaults.standard.string(forKey: "lastOpenedFile"),
           FileManager.default.fileExists(atPath: saved) {
            load(url: URL(fileURLWithPath: saved))
            restoreOpenSessions()
        }
        // Flush any pending debounced auto-save before the app quits.
        NotificationCenter.default.addObserver(
            forName: NSApplication.willTerminateNotification, object: nil, queue: .main
        ) { [weak self] _ in
            guard let self, self.dirty else { return }
            self.autoSaveWorkItem?.cancel()
            self.save()
        }
        // If idle-lock fired while the app was in the background, the Touch
        // ID sheet couldn't present — ask now that the app is frontmost again.
        NotificationCenter.default.addObserver(
            forName: NSApplication.didBecomeActiveNotification, object: nil, queue: .main
        ) { [weak self] _ in
            guard let self, self.isLocked else { return }
            self.authenticateToUnlock()
        }
        // Retry a Keychain unlock deferred from before the app was frontmost.
        NotificationCenter.default.addObserver(
            forName: NSApplication.didBecomeActiveNotification, object: nil, queue: .main
        ) { [weak self] _ in
            guard let self, self.pendingKeychainUnlockAttempt else { return }
            self.pendingKeychainUnlockAttempt = false
            Task { await self.tryUnlockFromKeychainOrPrompt() }
        }
        installLifecycleLogging()
    }

    /// Coarse app/window activation trail in the Logs window — lets a user
    /// correlate "I alt-tabbed back and couldn't type" against exactly which
    /// notifications macOS actually sent, instead of having to reproduce the
    /// issue live for a developer.
    private func installLifecycleLogging() {
        let center = NotificationCenter.default
        for name in [NSApplication.didBecomeActiveNotification, NSApplication.didResignActiveNotification] {
            center.addObserver(forName: name, object: nil, queue: .main) { note in
                AppLog.log("app \(note.name.rawValue)")
            }
        }
        for name in [NSWindow.didBecomeKeyNotification, NSWindow.didResignKeyNotification] {
            center.addObserver(forName: name, object: nil, queue: .main) { note in
                let title = (note.object as? NSWindow)?.title ?? "?"
                AppLog.log("window \(note.name.rawValue) title=\(title)")
            }
        }
        // Reclaim keyboard focus for the focused terminal pane on app/window
        // reactivation. This used to be one NotificationCenter observer PER
        // terminal pane, each gating on its own `isActivePane` flag mirrored
        // from SwiftUI's `updateNSView` — logs showed that flag going stale
        // under real use (rapid split-pane focus changes), silently skipping
        // the reclaim with nothing to show for it. Centralizing here and
        // reading `focusedSessionID` live (the actual source of truth, not a
        // mirror of it) removes that whole class of race.
        for name in [NSApplication.didBecomeActiveNotification, NSWindow.didBecomeKeyNotification] {
            center.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                self?.reclaimTerminalFocus()
            }
        }
        // Belt-and-suspenders: logs showed real cases of the window resigning
        // key repeatedly after Cmd-Tab back with neither didBecomeActive nor
        // didBecomeKey ever firing again — so the observers above never ran at
        // all. A cheap poll while the app is active catches that regardless of
        // which (if any) notification macOS actually sends for a given reactivation.
        focusWatchdogTimer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
            guard let self, NSApp.isActive else { return }
            self.reclaimTerminalFocus()
        }
    }

    private func reclaimTerminalFocus() {
        // Runs once a second unconditionally — its only "don't steal focus"
        // guard below checks `firstResponder is NSText`, which a plain SwiftUI
        // `Text(...).textSelection(.enabled)` (the chat bubbles in Ask AI,
        // read-only, not an editable NSTextView) doesn't satisfy. Without this,
        // any text selection in that panel got wiped within a second of
        // starting it — the reclaim yanked focus back to the terminal mid-drag.
        guard !showAskAI else { return }
        guard let id = focusedSessionID else { return }
        // RDP panes have the exact same backgrounding/reclaim problem terminal
        // panes did — they just weren't covered by the original fix because
        // they live in `RDPViewRegistry`, not `TerminalViewRegistry`.
        if let entry = TerminalViewRegistry.shared.existing(for: id) {
            reclaimFocus(for: entry.term, label: entry.term.debugLabel)
        } else if let rdpView = RDPViewRegistry.shared.existing(for: id) {
            reclaimFocus(for: rdpView, label: "rdp-\(id.uuidString.prefix(8))")
        }
    }

    private func reclaimFocus(for view: NSView, label: String) {
        guard let window = view.window else { return }
        // Logs showed the pathological case: after Cmd-Tab back, the window
        // resigns key repeatedly and NOTHING (recognizable) ever becomes key
        // again. SwiftTerm's cursor renders hollow whenever `hasFocus` is
        // false, and `hasFocus` requires `window.isKeyWindow` — so firstResponder
        // can be correctly set and the cursor still shows hollow if the window
        // itself never re-keys. Force that case by activating and bringing our
        // window forward — but never when a different Almac window
        // (Settings/Authenticator/Logs) is the one legitimately key, so we
        // don't yank focus away from a field the user is actually typing in.
        let auxWindowIDs: Set<String> = ["preferences", "authenticator", "logs"]
        let keyIsAux = NSApp.keyWindow?.identifier.map { auxWindowIDs.contains($0.rawValue) } ?? false
        if !keyIsAux {
            if !NSApp.isActive { NSApp.activate(ignoringOtherApps: true) }
            if !window.isKeyWindow { window.makeKeyAndOrderFront(nil) }
        }
        guard window.isKeyWindow else { return }
        let cur = window.firstResponder.map { String(describing: $0) } ?? "nil"
        if window.firstResponder is NSText {
            AppLog.log("reclaim pane=\(label) skipped, firstResponder=\(cur) is NSText")
            return
        }
        guard window.firstResponder !== view else { return }
        let ok = window.makeFirstResponder(view)
        AppLog.log("reclaim pane=\(label) firstResponder was \(cur), makeFirstResponder->\(ok)")
    }

    func zoomTerminal(_ delta: Double) {
        terminalFontSize = min(28, max(8, terminalFontSize + delta))
    }

    func openFilePanel() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = []
        panel.allowsOtherFileTypes = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        if panel.runModal() == .OK, let url = panel.url {
            load(url: url)
        }
    }

    /// Create a new, empty confCons.xml at a user-chosen location and open it.
    func newDocumentPanel() {
        let panel = NSSavePanel()
        panel.allowedContentTypes = []
        panel.allowsOtherFileTypes = true
        panel.nameFieldStringValue = "confCons.xml"
        panel.message = t("NewDoc.Prompt")
        if panel.runModal() == .OK, let url = panel.url {
            createNewDocument(at: url)
        }
    }

    /// Build an empty ConfCons (mRemoteNG 2.6, default passphrase) and save it.
    func createNewDocument(at url: URL) {
        let iterations = 1000
        let protectedEnc = MRNGCrypto.encrypt(
            plaintext: "ThisIsNotProtected",
            password: MRNGCrypto.defaultPassword,
            iterations: iterations)
        let blank = ConfCons(
            encryptionEngine: "AES",
            blockCipherMode: "GCM",
            kdfIterations: iterations,
            fullFileEncryption: false,
            protected: protectedEnc,
            confVersion: "2.6",
            roots: []
        )
        do {
            let xml = ConfConsSerializer.serialize(blank)
            try xml.write(to: url, atomically: true, encoding: String.Encoding.utf8)
            load(url: url)
        } catch {
            loadError = String(format: t("Error.SaveFailed"), error.localizedDescription)
        }
    }

    /// Close the current document and return to the empty state.
    /// Disconnects all sessions; the next launch will not auto-reopen anything.
    func closeDocument() {
        // Flush any pending auto-save before tearing the document down.
        autoSaveWorkItem?.cancel()
        if dirty { save() }
        // Stop all open sessions (RDP threads, terminal subprocesses, etc.).
        for s in sessions { closeSession(s.id) }
        sessions.removeAll()
        selectedSessionID = nil
        selectedPanel = nil
        doc = nil
        fileURL = nil
        loadError = nil
        selectedNodeID = nil
        searchText = ""
        expandedIDs.removeAll()
        editorVisible = false
        pendingDelete = nil
        dirty = false
        UserDefaults.standard.removeObject(forKey: "lastOpenedFile")
    }

    func load(url: URL) {
        do {
            let parsed = try ConfConsParser.parse(fileURL: url)
            self.fileURL = url
            self.doc = parsed
            self.loadError = nil
            UserDefaults.standard.set(url.path, forKey: "lastOpenedFile")
            loadExpanded(for: parsed)
            // The default passphrase almost always matches (nothing in this app's
            // UI sets a different one except `changeMasterPassword(to:)` below) —
            // only prompt when it actually doesn't validate.
            if !parsed.protected.isEmpty,
               !MRNGCrypto.passwordIsCorrect(protectedBase64: parsed.protected,
                                             password: masterPassword,
                                             iterations: parsed.kdfIterations) {
                self.loadError = t("Error.CustomMaster")
                masterPasswordError = nil
                Task { await tryUnlockFromKeychainOrPrompt() }
            }
        } catch {
            self.doc = nil
            self.loadError = String(format: t("Error.ParseFailed"), "\(error)")
        }
    }

    func node(byID id: String?) -> MRNGNode? {
        guard let id, let doc else { return nil }
        return doc.allNodes().first { $0.id == id }
    }

    /// Node shown in the bottom status bar: the currently open session tab's
    /// connection when one is active, else the sidebar tree selection.
    var statusBarNode: MRNGNode? {
        if let sid = selectedSessionID, let session = sessions.first(where: { $0.id == sid }) {
            return session.node
        }
        return node(byID: selectedNodeID)
    }

    func decryptedPassword(for node: MRNGNode) -> String {
        let enc = node.encryptedPassword
        guard !enc.isEmpty, let doc else { return "" }
        return MRNGCrypto.decrypt(base64: enc, password: masterPassword, iterations: doc.kdfIterations) ?? ""
    }

    func encrypt(_ plaintext: String) -> String {
        guard let doc, !plaintext.isEmpty else { return "" }
        return MRNGCrypto.encrypt(plaintext: plaintext, password: masterPassword, iterations: doc.kdfIterations)
    }

    /// Decrypted Base32 TOTP secret for a connection, or "" if 2FA isn't set up.
    func decryptedTOTPSecret(for node: MRNGNode) -> String {
        let enc = node.encryptedTOTPSecret
        guard !enc.isEmpty, let doc else { return "" }
        return MRNGCrypto.decrypt(base64: enc, password: masterPassword, iterations: doc.kdfIterations) ?? ""
    }

    /// Current 6-digit TOTP code for a connection, or nil if 2FA isn't set up
    /// or the stored secret isn't valid Base32.
    func totpCode(for node: MRNGNode, date: Date = Date()) -> String? {
        let secret = decryptedTOTPSecret(for: node)
        guard !secret.isEmpty else { return nil }
        return TOTP.code(secretBase32: secret, date: date)
    }

    // MARK: - Standalone Authenticator vault

    /// Fixed iterations for the standalone vault — unlike connection secrets, entries
    /// aren't tied to any confCons document (`doc.kdfIterations`), so this can't
    /// borrow that value; 1000 matches what a new document defaults to.
    private static let authenticatorKdfIterations = 1000

    func addAuthenticatorEntry(label: String, secret: String) {
        let trimmedLabel = label.trimmingCharacters(in: .whitespacesAndNewlines)
        let encrypted = MRNGCrypto.encrypt(plaintext: secret, password: masterPassword,
                                            iterations: AppModel.authenticatorKdfIterations)
        authenticatorEntries.append(AuthenticatorEntry(
            label: trimmedLabel.isEmpty ? t("Authenticator.UntitledLabel") : trimmedLabel,
            encryptedSecret: encrypted))
    }

    func deleteAuthenticatorEntry(_ entry: AuthenticatorEntry) {
        authenticatorEntries.removeAll { $0.id == entry.id }
    }

    func decryptedAuthenticatorSecret(_ entry: AuthenticatorEntry) -> String {
        MRNGCrypto.decrypt(base64: entry.encryptedSecret, password: masterPassword,
                            iterations: AppModel.authenticatorKdfIterations) ?? ""
    }

    private func loadAuthenticatorEntries() {
        guard let data = UserDefaults.standard.data(forKey: "authenticatorEntries"),
              let entries = try? JSONDecoder().decode([AuthenticatorEntry].self, from: data) else { return }
        authenticatorEntries = entries
    }

    private func saveAuthenticatorEntries() {
        if let data = try? JSONEncoder().encode(authenticatorEntries) {
            UserDefaults.standard.set(data, forKey: "authenticatorEntries")
        }
    }

    private func loadAIChatState() {
        if let data = UserDefaults.standard.data(forKey: "aiChatSessions"),
           let sessions = try? JSONDecoder().decode([AIChatSession].self, from: data) {
            aiChatSessions = sessions
        }
        if let idString = UserDefaults.standard.string(forKey: "activeAIChatSessionID"),
           let id = UUID(uuidString: idString), aiChatSessions.contains(where: { $0.id == id }) {
            activeAIChatSessionID = id
        } else {
            activeAIChatSessionID = aiChatSessions.first?.id
        }
        if let raw = UserDefaults.standard.array(forKey: "aiEnabledProviders") as? [String] {
            let enabled = Set(raw.compactMap(AIProvider.init(rawValue:)))
            if !enabled.isEmpty { aiEnabledProviders = enabled }
        }
        if let overrides = UserDefaults.standard.dictionary(forKey: "aiCLIPathOverrides") as? [String: String] {
            aiCLIPathOverrides = overrides
        }
        if let env = UserDefaults.standard.dictionary(forKey: "aiEnvironmentText") as? [String: String] {
            aiEnvironmentText = env
        }
        if let defaults = UserDefaults.standard.dictionary(forKey: "aiDefaultModelID") as? [String: String] {
            aiDefaultModelID = defaults
        }
        if let data = UserDefaults.standard.data(forKey: "aiModelEntries"),
           let entries = try? JSONDecoder().decode([String: [AIModelEntry]].self, from: data) {
            aiModelEntries = entries
        } else {
            // First run — seed Claude with its current published model catalog.
            // Codex/Gemini have no catalog this app can verify, so they start
            // empty; the user adds whichever models their account offers.
            aiModelEntries = [AIProvider.claude.rawValue: AIProvider.seedClaudeModels()]
        }
    }

    private func saveAIChatSessions() {
        if let data = try? JSONEncoder().encode(aiChatSessions) {
            UserDefaults.standard.set(data, forKey: "aiChatSessions")
        }
    }

    private func saveAIModelEntries() {
        if let data = try? JSONEncoder().encode(aiModelEntries) {
            UserDefaults.standard.set(data, forKey: "aiModelEntries")
        }
    }

    /// Decrypted password for this connection's SSH jump host (ProxyJump), or "".
    func decryptedProxyJumpPassword(for node: MRNGNode) -> String {
        let enc = node.encryptedProxyJumpPassword
        guard !enc.isEmpty, let doc else { return "" }
        return MRNGCrypto.decrypt(base64: enc, password: masterPassword, iterations: doc.kdfIterations) ?? ""
    }

    // MARK: - Master password

    /// Opens the sheet to set a brand new master password (or change the
    /// current custom one) for this document + the Authenticator vault.
    func beginChangeMasterPassword() {
        // If the open document is still locked under a custom password we
        // haven't verified, `changeMasterPassword` couldn't decrypt its secrets
        // to re-encrypt them — it would silently leave them stuck under that
        // unknown password while `Protected` claims the new one. Unlock first.
        if let doc, !doc.protected.isEmpty,
           !MRNGCrypto.passwordIsCorrect(protectedBase64: doc.protected, password: masterPassword, iterations: doc.kdfIterations) {
            masterPasswordError = nil
            masterPasswordSheetMode = .unlock
            masterPasswordSheetVisible = true
            return
        }
        masterPasswordError = nil
        masterPasswordSheetMode = .change
        masterPasswordSheetVisible = true
    }

    /// Tries `password` against the open document's `Protected` check value.
    /// On success, adopts it as the active master password used for every
    /// subsequent encrypt/decrypt call and dismisses the sheet.
    @discardableResult
    func tryMasterPassword(_ password: String) -> Bool {
        guard let doc, MRNGCrypto.passwordIsCorrect(
            protectedBase64: doc.protected, password: password, iterations: doc.kdfIterations
        ) else {
            masterPasswordError = t("Security.WrongMasterPassword")
            return false
        }
        masterPassword = password
        masterPasswordSheetVisible = false
        masterPasswordError = nil
        loadError = nil
        return true
    }

    /// Tries the Keychain-saved master password (Touch ID / account password)
    /// first, falling back to the manual-entry sheet. Safe to call any time —
    /// no-ops if the doc is already unlocked (or there's no doc). Defers
    /// itself via `pendingKeychainUnlockAttempt` if the app isn't frontmost yet.
    func tryUnlockFromKeychainOrPrompt() async {
        guard let doc, !doc.protected.isEmpty,
              !MRNGCrypto.passwordIsCorrect(protectedBase64: doc.protected, password: masterPassword,
                                             iterations: doc.kdfIterations)
        else { return }
        guard NSApp.isActive else {
            pendingKeychainUnlockAttempt = true
            return
        }
        if let saved = await MasterPasswordKeychain.load(reason: t("Security.UnlockReason")),
           tryMasterPassword(saved) {
            return
        }
        // `load` deletes a Keychain item it couldn't actually read (stale
        // ACL from a previous ad-hoc build) — reflect that here so the sheet
        // doesn't keep offering a Touch ID button that can only fail.
        masterPasswordKeychainSaved = MasterPasswordKeychain.isSaved
        masterPasswordSheetMode = .unlock
        masterPasswordSheetVisible = true
    }

    /// Saves or removes the Keychain-stored master password to match the
    /// sheet's checkbox — called after a successful unlock/change.
    func syncMasterPasswordKeychain(enabled: Bool, password: String) {
        if enabled {
            let ok = MasterPasswordKeychain.save(password)
            AppLog.log("masterPassword: save to Keychain \(ok ? "succeeded" : "FAILED")")
        } else {
            MasterPasswordKeychain.delete()
        }
        masterPasswordKeychainSaved = MasterPasswordKeychain.isSaved
    }

    /// Re-encrypts every stored secret this app knows about — the open
    /// document's connection/proxy-jump passwords and TOTP secrets, plus the
    /// standalone Authenticator vault — under `newPassword`, then adopts it as
    /// the active master password. Anything that fails to decrypt under the
    /// old password (shouldn't happen; defensive) is left untouched rather than
    /// silently wiped.
    func changeMasterPassword(to newPassword: String) {
        let oldPassword = masterPassword
        if let doc {
            for node in doc.allNodes() {
                reencryptAttribute(node, key: "Password", old: oldPassword, new: newPassword, iterations: doc.kdfIterations)
                reencryptAttribute(node, key: "ProxyJumpPassword", old: oldPassword, new: newPassword, iterations: doc.kdfIterations)
                reencryptAttribute(node, key: "TOTPSecret", old: oldPassword, new: newPassword, iterations: doc.kdfIterations)
            }
            self.doc?.protected = MRNGCrypto.encrypt(
                plaintext: "ThisIsNotProtected", password: newPassword, iterations: doc.kdfIterations)
            markDirty()
            save()
        }
        for i in authenticatorEntries.indices {
            guard let plain = MRNGCrypto.decrypt(
                base64: authenticatorEntries[i].encryptedSecret, password: oldPassword,
                iterations: AppModel.authenticatorKdfIterations) else { continue }
            authenticatorEntries[i].encryptedSecret = MRNGCrypto.encrypt(
                plaintext: plain, password: newPassword, iterations: AppModel.authenticatorKdfIterations)
        }
        masterPassword = newPassword
        masterPasswordSheetVisible = false
        masterPasswordError = nil
    }

    private func reencryptAttribute(_ node: MRNGNode, key: String, old: String, new: String, iterations: Int) {
        guard let enc = node.attributes[key], !enc.isEmpty,
              let plain = MRNGCrypto.decrypt(base64: enc, password: old, iterations: iterations) else { return }
        node.attributes[key] = MRNGCrypto.encrypt(plaintext: plain, password: new, iterations: iterations)
    }

    // MARK: - Editing / saving

    private var autoSaveWorkItem: DispatchWorkItem?

    /// Cancels a pending debounced auto-save, e.g. right before saving synchronously.
    func cancelPendingAutoSave() { autoSaveWorkItem?.cancel() }

    func markDirty() {
        dirty = true
        treeVersion &+= 1
        // Auto-save shortly after edits stop, so rapid keystrokes in the
        // editor coalesce into one write instead of one per character.
        autoSaveWorkItem?.cancel()
        let item = DispatchWorkItem { [weak self] in self?.save() }
        autoSaveWorkItem = item
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.6, execute: item)
    }

    /// Container into which new nodes are inserted, derived from the current selection.
    private func targetContainer() -> MRNGNode? {
        if let sel = node(byID: selectedNodeID) {
            return sel.isContainer ? sel : sel.parent
        }
        return nil
    }

    func addConnection() {
        let node = MRNGNode.makeConnection(name: t("Connection.NewConnectionName"))
        insertNew(node)
        // Skip inline tree rename in favor of jumping straight to the full
        // editor (hostname, credentials, etc.) — same sheet as "Edit...".
        renamingNodeID = nil
        editingIsNewConnection = true
        editorVisible = true
    }

    func addFolder() {
        let node = MRNGNode.makeContainer(name: t("Connection.NewFolderName"))
        insertNew(node)
    }

    func duplicateNode(_ node: MRNGNode) {
        let copied = node.deepCopy(name: duplicateName(for: node))
        if let parent = node.parent {
            let idx = parent.children.firstIndex { $0 === node } ?? parent.children.count - 1
            parent.addChild(copied, at: idx + 1)
            expandedIDs.insert(parent.id)
        } else {
            let idx = doc?.roots.firstIndex { $0 === node } ?? ((doc?.roots.count ?? 1) - 1)
            doc?.roots.insert(copied, at: min(idx + 1, doc?.roots.count ?? 0))
            copied.parent = nil
        }
        if copied.isContainer {
            expandedIDs.insert(copied.id)
        }
        selectedNodeID = copied.id
        markDirty()
    }

    private func duplicateName(for node: MRNGNode) -> String {
        let base = String(format: t("Connection.CopyNameFormat"), node.name)
        let siblingNames: Set<String>
        if let parent = node.parent {
            siblingNames = Set(parent.children.map(\.name))
        } else {
            siblingNames = Set(doc?.roots.map(\.name) ?? [])
        }
        guard siblingNames.contains(base) else { return base }
        var index = 2
        while true {
            let candidate = String(format: t("Connection.CopyNameNumberedFormat"), node.name, index)
            if !siblingNames.contains(candidate) { return candidate }
            index += 1
        }
    }

    private func insertNew(_ node: MRNGNode) {
        if let parent = targetContainer() {
            parent.addChild(node)
            expandedIDs.insert(parent.id)
        } else {
            doc?.roots.append(node) // new root node
        }
        selectedNodeID = node.id
        renamingNodeID = node.id
        markDirty()
    }

    func deleteNode(_ node: MRNGNode) {
        // Close any open sessions on this node or any of its descendants.
        let ids = Set([node] + descendants(of: node))
        sessions.filter { ids.contains($0.node) }.forEach { closeSession($0.id) }
        if node.parent != nil {
            node.removeFromParent()
        } else {
            doc?.roots.removeAll { $0 === node }
        }
        if selectedNodeID == node.id { selectedNodeID = nil }
        markDirty()
    }

    private func descendants(of node: MRNGNode) -> [MRNGNode] {
        var out: [MRNGNode] = []
        func walk(_ n: MRNGNode) { n.children.forEach { out.append($0); walk($0) } }
        walk(node)
        return out
    }

    /// Move `node` to `newParent` (or root, if nil) at the given index.
    /// Rejects moving into one of its own descendants.
    @discardableResult
    func moveNode(_ node: MRNGNode, into newParent: MRNGNode?, at index: Int?) -> Bool {
        if let newParent {
            guard newParent !== node, !newParent.isDescendant(of: node), newParent.isContainer else { return false }
        }
        // A root-level node has no parent, so addChild/removeFromParent can't detach it:
        // drop it from roots first or it ends up both at root and in the folder.
        doc?.roots.removeAll { $0 === node }
        if let newParent {
            newParent.addChild(node, at: index)
            expandedIDs.insert(newParent.id)
        } else {
            node.removeFromParent()
            if let index, index >= 0, index <= (doc?.roots.count ?? 0) { doc?.roots.insert(node, at: index) }
            else { doc?.roots.append(node) }
        }
        markDirty()
        return true
    }

    /// Apply a move based on the drop indicator position.
    func performMove(draggedID: String, target: MRNGNode, pos: DropPos) {
        dropIndicator = nil
        guard let dragged = node(byID: draggedID), dragged !== target else { return }
        guard !target.isDescendant(of: dragged) else { return } // don't move a folder into itself
        switch pos {
        case .into:
            guard target.isContainer else { return }
            moveNode(dragged, into: target, at: nil)
        case .above, .below:
            moveNode(dragged, relativeTo: target, after: pos == .below)
        }
    }

    /// Insert `node` next to `ref` (above/below), inside ref's parent (or roots).
    func moveNode(_ node: MRNGNode, relativeTo ref: MRNGNode, after: Bool) {
        guard node !== ref else { return }
        let newParent = ref.parent
        if let newParent, newParent === node || newParent.isDescendant(of: node) { return }
        // Detach the node from its current location (parent or roots).
        node.removeFromParent()
        doc?.roots.removeAll { $0 === node }
        // Recompute ref's index after removal.
        if let newParent {
            let idx = newParent.children.firstIndex { $0 === ref } ?? newParent.children.count
            let insertAt = after ? idx + 1 : idx
            newParent.children.insert(node, at: min(insertAt, newParent.children.count))
            node.parent = newParent
        } else {
            let roots = doc?.roots ?? []
            let idx = roots.firstIndex { $0 === ref } ?? roots.count
            let insertAt = after ? idx + 1 : idx
            doc?.roots.insert(node, at: min(insertAt, doc?.roots.count ?? 0))
            node.parent = nil
        }
        markDirty()
    }

    /// Recursive alphabetical sort (flat): at every level everything sorts A-Z by name,
    /// folders and connections mixed together.
    func sortAlphabetical() {
        guard var d = doc else { return }
        func cmp(_ a: MRNGNode, _ b: MRNGNode) -> Bool {
            // caseInsensitiveCompare = ordinal (no locale) -> matches Windows sort order.
            a.name.caseInsensitiveCompare(b.name) == .orderedAscending
        }
        func sortNode(_ n: MRNGNode) {
            for c in n.children where c.isContainer { sortNode(c) }
            n.children.sort(by: cmp)
        }
        d.roots.forEach(sortNode)
        d.roots.sort(by: cmp)
        doc = d
        markDirty()
    }

    func save() {
        guard let doc, let url = fileURL else { return }
        let xml = ConfConsSerializer.serialize(doc)
        let dir = url.deletingLastPathComponent()
        let backups = dir.appendingPathComponent("backups", isDirectory: true)
        try? FileManager.default.createDirectory(at: backups, withIntermediateDirectories: true)
        // Back up the current file before overwriting it.
        if FileManager.default.fileExists(atPath: url.path) {
            let fmt = DateFormatter(); fmt.dateFormat = "yyyy-MM-dd_HHmmss"
            let bak = backups.appendingPathComponent("confCons-\(fmt.string(from: Date())).xml")
            try? FileManager.default.copyItem(at: url, to: bak)
        }
        do {
            try xml.write(to: url, atomically: true, encoding: .utf8)
            dirty = false
        } catch {
            loadError = String(format: t("Error.SaveFailed"), error.localizedDescription)
        }
    }

    func kind(for node: MRNGNode) -> Session.Kind {
        switch node.protocolType {
        case "SSH1", "SSH2": return .ssh
        case "Telnet": return .telnet
        case "HTTP", "HTTPS": return .http
        case "RDP": return .rdp
        case "IntApp": return .externalApp
        case "LocalShell": return .localShell
        default: return .unsupported
        }
    }

    /// Opens a plain local shell tab (like Terminal.app) — no remote host involved.
    func openLocalTerminal() {
        let node = MRNGNode.makeConnection(name: t("Terminal.LocalTitle"), protocolType: "LocalShell")
        // Not a bundled icon name on purpose — falls through NodeIconView to the
        // SF Symbol fallback (a plain terminal/cmd glyph) instead of reusing the
        // generic "Linux" PNG every SSH-to-a-Linux-host connection also shows.
        node.attributes["Icon"] = "Local Terminal"
        let session = Session(title: node.name, kind: .localShell, node: node, password: "",
                              panel: selectedPanel ?? "General")
        sessions.append(session)
        selectedSessionID = session.id
        selectedPanel = session.panel
    }

    /// Background SSH jump-host tunnels, one per session that needs one, keyed
    /// by session id so `closeSession` can tear the right one down.
    private var tunnels: [UUID: SSHTunnel] = [:]

    private func makeSession(for node: MRNGNode) -> Session {
        var session = Session(
            title: node.name,
            kind: kind(for: node),
            node: node,
            password: decryptedPassword(for: node),
            panel: node.panel.isEmpty ? "General" : node.panel
        )
        if ProxyJumpTarget(node.proxyJump) != nil {
            // Tunnel through the jump host first; the real RDP/SSH/Telnet/HTTP
            // connection starts once the view sees proxyState go .ready.
            session.proxyState = .connecting
        }
        return session
    }

    func connect(_ node: MRNGNode) {
        guard !node.isContainer else { return }
        let session = makeSession(for: node)
        sessions.append(session)
        selectedSessionID = session.id
        selectedPanel = session.panel
        startProxyTunnel(for: session)
    }

    private func startProxyTunnel(for session: Session) {
        guard session.proxyState == .connecting, let proxy = ProxyJumpTarget(session.node.proxyJump) else { return }
        let node = session.node
        let sessionID = session.id
        let proxyPassword = decryptedProxyJumpPassword(for: node)
        let targetHost = node.hostname
        let targetPort = node.port
        Task {
            guard let tunnel = SSHTunnel(proxy: proxy, proxyPassword: proxyPassword,
                                         targetHost: targetHost, targetPort: targetPort) else {
                setProxyState(sessionID, .failed(t("Proxy.CouldNotStart")))
                return
            }
            if await tunnel.waitUntilReady() {
                tunnels[sessionID] = tunnel
                setProxyState(sessionID, .ready(tunnel.localPort))
            } else {
                tunnel.stop()
                setProxyState(sessionID, .failed(t("Proxy.TimedOut")))
            }
        }
    }

    private func setProxyState(_ id: UUID, _ state: Session.ProxyState) {
        guard let idx = sessions.firstIndex(where: { $0.id == id }) else { return }
        sessions[idx].proxyState = state
    }

    /// Distinct panels (in first-seen order) among the currently open sessions.
    func panels() -> [String] {
        var seen = Set<String>(); var out: [String] = []
        for s in sessions where !seen.contains(s.panel) { seen.insert(s.panel); out.append(s.panel) }
        return out
    }

    func sessions(inPanel panel: String?) -> [Session] {
        sessions.filter { $0.panel == panel && ($0.splitGroupID == nil || $0.isSplitPrimary) }
    }

    /// Sessions that appear as their own tab (excludes non-primary split panes).
    func topLevelSessions() -> [Session] {
        sessions.filter { $0.splitGroupID == nil || $0.isSplitPrimary }
    }

    /// All panes of a split group, in stable (creation) order — the primary is
    /// always first since it existed before any pane was added to the group.
    func splitGroupMembers(_ groupID: UUID) -> [Session] {
        sessions.filter { $0.splitGroupID == groupID }
    }

    /// Kinds where an interactive shell makes sense to split — not RDP/HTTP/GUI sessions.
    private static let splittableKinds: Set<Session.Kind> = [.ssh, .telnet, .externalTool, .localShell]
    static let maxSplitPanes = 6

    /// Whether the selected session's kind can ever be split — used to hide
    /// (not just disable) the split buttons for kinds like RDP where splitting
    /// never makes sense.
    var selectedSessionIsSplittable: Bool {
        guard let id = selectedSessionID, let s = sessions.first(where: { $0.id == id }) else { return false }
        return isSplittable(s)
    }

    func isSplittable(_ session: Session) -> Bool {
        Self.splittableKinds.contains(session.kind)
    }

    /// Whether `session`'s tab can gain another pane in `direction`. Once a tab
    /// is split, its direction is locked in — the other direction stays
    /// disabled until the group is back down to a single pane.
    func canSplit(_ session: Session, direction: Session.SplitDirection) -> Bool {
        guard isSplittable(session) else { return false }
        guard let groupID = session.splitGroupID else { return true }
        return session.splitDirection == direction && splitGroupMembers(groupID).count < Self.maxSplitPanes
    }

    func canSplitSelectedSession(direction: Session.SplitDirection) -> Bool {
        guard let id = selectedSessionID, let s = sessions.first(where: { $0.id == id }) else { return false }
        return canSplit(s, direction: direction)
    }

    /// Adds a new pane to the selected tab, alongside its existing panes (if any).
    /// The first split picks `direction`; further panes just extend that same
    /// group up to `maxSplitPanes` — the group's layout direction doesn't change.
    /// Duplicates the tab's own host; use `addSplitPane(_:)` for a different one.
    func splitSelectedSession(direction: Session.SplitDirection) {
        guard let id = selectedSessionID, let s = sessions.first(where: { $0.id == id }) else { return }
        split(s, direction: direction)
    }

    /// Adds a new pane to `session`'s tab — same as `splitSelectedSession` but
    /// for any tab, not just the selected one (e.g. from a tab's context menu).
    func split(_ session: Session, direction: Session.SplitDirection) {
        guard isSplittable(session), let idx = sessions.firstIndex(where: { $0.id == session.id }) else { return }
        addPane(makeSession(for: sessions[idx].node), toTabAt: idx, direction: direction)
    }

    /// Whether `node`'s own kind could ever be one pane of a split (no
    /// RDP/HTTP/GUI panes) — independent of whether there's a split tab open
    /// right now to add it to. Used to always *show* "Add to Split" in the
    /// tree's context menu (vs. `canAddToSplit`, which decides if it's enabled).
    func nodeKindIsSplittable(_ node: MRNGNode) -> Bool {
        !node.isContainer && Self.splittableKinds.contains(kind(for: node))
    }

    /// Whether `node` could join the selected tab's split group (or start one)
    /// right now — same kind restriction as `nodeKindIsSplittable`, plus a
    /// currently selected tab of a splittable kind with room left in its group.
    func canAddToSplit(_ node: MRNGNode) -> Bool {
        guard nodeKindIsSplittable(node),
              let id = selectedSessionID, let s = sessions.first(where: { $0.id == id }),
              Self.splittableKinds.contains(s.kind)
        else { return false }
        guard let groupID = s.splitGroupID else { return true }
        return splitGroupMembers(groupID).count < Self.maxSplitPanes
    }

    /// Adds `node` — any host, independent of the selected tab's own — as a new
    /// pane of the selected tab's split group, turning it into a split first if
    /// it isn't one already. This is how a split ends up with panes on
    /// *different* addresses (`splitSelectedSession` above only ever duplicates
    /// the current one).
    func addSplitPane(_ node: MRNGNode, direction: Session.SplitDirection = .horizontal) {
        guard canAddToSplit(node), let id = selectedSessionID,
              let idx = sessions.firstIndex(where: { $0.id == id })
        else { return }
        addPane(makeSession(for: node), toTabAt: idx, direction: direction)
    }

    /// Shared bookkeeping for both split entry points above: makes the tab at
    /// `idx` a split (if it isn't one yet) and appends `pane` to its group.
    private func addPane(_ pane: Session, toTabAt idx: Int, direction: Session.SplitDirection) {
        let groupID: UUID
        if let existing = sessions[idx].splitGroupID {
            guard splitGroupMembers(existing).count < Self.maxSplitPanes else { return }
            groupID = existing
        } else {
            groupID = UUID()
            sessions[idx].splitGroupID = groupID
            sessions[idx].isSplitPrimary = true
            sessions[idx].splitDirection = direction
        }
        var fresh = pane
        fresh.splitGroupID = groupID
        sessions.append(fresh)
        focusedSessionID = fresh.id
        startProxyTunnel(for: fresh)
    }

    /// Sends `text` + Enter to every pane in `groupID` as if typed there
    /// directly — bulk remote: run one command across every VM in a split at
    /// once. Panes still mid-connect (proxy tunnel not ready, process not yet
    /// started) simply have nothing listening on the pty and drop it, same as
    /// typing into a not-yet-connected terminal would.
    /// Terminal pane the Ask AI panel talks to: the focused one (nil for RDP/HTTP/SFTP tabs).
    var activeTerminalTitle: String? {
        guard let id = focusedSessionID, TerminalViewRegistry.shared.existing(for: id) != nil else { return nil }
        return sessions.first { $0.id == id }?.title
    }

    /// Types `text` into the focused terminal; `execute` presses Return after it.
    @discardableResult
    func sendToActiveTerminal(_ text: String, execute: Bool) -> Bool {
        guard let id = focusedSessionID, let entry = TerminalViewRegistry.shared.existing(for: id) else { return false }
        let body = text.replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\n", with: "\r")
        entry.term.send(data: Array((execute ? body + "\r" : body).utf8)[...])
        return true
    }

    /// Last `lines` non-blank lines of the focused terminal (scrollback included), for AI context.
    func activeTerminalOutput(lines: Int = 120) -> String? {
        guard let id = focusedSessionID, let entry = TerminalViewRegistry.shared.existing(for: id) else { return nil }
        let data = entry.term.getTerminal().getBufferAsData()
        let all = String(decoding: data, as: UTF8.self).components(separatedBy: "\n")
            .map { $0.replacingOccurrences(of: "\\s+$", with: "", options: .regularExpression) }
            .filter { !$0.isEmpty }
        return all.suffix(lines).joined(separator: "\n")
    }

    func broadcastCommand(_ text: String, toGroup groupID: UUID) {
        guard !text.isEmpty else { return }
        let bytes = Array((text + "\r").utf8)[...]
        for member in splitGroupMembers(groupID) {
            TerminalViewRegistry.shared.existing(for: member.id)?.term.send(data: bytes)
        }
    }

    /// Closes just this one pane. The rest of its split group keeps running; if
    /// that leaves only one pane, it reverts to a normal (non-split) tab.
    func closeSplitPane(_ id: UUID) {
        guard let idx = sessions.firstIndex(where: { $0.id == id }), let groupID = sessions[idx].splitGroupID else {
            closeSession(id)
            return
        }
        let wasPrimary = sessions[idx].isSplitPrimary
        let remaining = splitGroupMembers(groupID).filter { $0.id != id }

        if remaining.count <= 1 {
            if let last = remaining.first, let lastIdx = sessions.firstIndex(where: { $0.id == last.id }) {
                sessions[lastIdx].splitGroupID = nil
                sessions[lastIdx].isSplitPrimary = false
                sessions[lastIdx].splitDirection = nil
                if wasPrimary {
                    selectedSessionID = last.id
                    selectedPanel = sessions[lastIdx].panel
                }
            }
        } else if wasPrimary, let newPrimaryIdx = sessions.firstIndex(where: { $0.id == remaining[0].id }) {
            sessions[newPrimaryIdx].isSplitPrimary = true
            selectedSessionID = remaining[0].id
            selectedPanel = sessions[newPrimaryIdx].panel
        }

        if focusedSessionID == id {
            focusedSessionID = remaining.first?.id ?? selectedSessionID
        }
        closeSession(id)
    }

    func selectPanel(_ panel: String) {
        selectedPanel = panel
        if let first = topLevelSessions().first(where: { $0.panel == panel }) {
            selectedSessionID = first.id
        }
    }

    func closeSession(_ id: UUID) {
        tunnels[id]?.stop()
        tunnels[id] = nil
        TerminalViewRegistry.shared.remove(id)
        SFTPBrowserModel.remove(id)
        sessions.removeAll { $0.id == id }
        if selectedSessionID == id {
            // Prefer a session in the current panel; otherwise the last session.
            let top = topLevelSessions()
            let inPanel = top.last { $0.panel == selectedPanel }
            let next = inPanel ?? top.last
            selectedSessionID = next?.id
            selectedPanel = next?.panel
        }
    }

    /// Reconnect: replace the session with a new one (fresh id) -> the view is
    /// recreated and the underlying process restarts.
    func reconnect(_ session: Session) {
        guard let idx = sessions.firstIndex(where: { $0.id == session.id }) else { return }
        tunnels[session.id]?.stop()
        tunnels[session.id] = nil
        TerminalViewRegistry.shared.remove(session.id)
        SFTPBrowserModel.remove(session.id)
        var fresh = makeSession(for: session.node)
        fresh.splitGroupID = session.splitGroupID
        fresh.isSplitPrimary = session.isSplitPrimary
        fresh.splitDirection = session.splitDirection
        sessions[idx] = fresh
        selectedSessionID = fresh.id
        selectedPanel = fresh.panel
        startProxyTunnel(for: fresh)
    }

    func duplicate(_ session: Session) {
        connect(session.node)
    }

    // MARK: - Session restore (remember open connections across launches)

    /// Persist the currently open connections for the loaded file. Only node IDs
    /// + panel are written (never passwords); external-tool tabs are excluded.
    private func persistSessionState() {
        guard restoreSessions, let file = fileURL?.path else {
            UserDefaults.standard.removeObject(forKey: "openSessions")
            return
        }
        let restorable: Set<Session.Kind> = [.ssh, .telnet, .http, .rdp, .sftp]
        let open = sessions.filter { restorable.contains($0.kind) }
        let items = open.map {
            SavedSessionState.Item(nodeID: $0.node.id, sftp: $0.kind == .sftp, panel: $0.panel)
        }
        let sel = sessions.first { $0.id == selectedSessionID }
        let state = SavedSessionState(
            file: file,
            items: items,
            selectedNodeID: sel.map { $0.node.id },
            selectedSftp: sel?.kind == .sftp,
            selectedPanel: selectedPanel
        )
        if let data = try? JSONEncoder().encode(state) {
            UserDefaults.standard.set(data, forKey: "openSessions")
        }
    }

    /// Reopen the connections saved from the previous launch, if the setting is
    /// on and the saved state belongs to the file that just loaded. Nodes that
    /// no longer exist in the file are skipped.
    private func restoreOpenSessions() {
        guard restoreSessions,
              let file = fileURL?.path,
              let data = UserDefaults.standard.data(forKey: "openSessions"),
              let state = try? JSONDecoder().decode(SavedSessionState.self, from: data),
              state.file == file else { return }
        for item in state.items {
            guard let node = node(byID: item.nodeID), !node.isContainer else { continue }
            if item.sftp { openSFTP(node) } else { connect(node) }
        }
        if let sn = state.selectedNodeID,
           let match = sessions.first(where: { $0.node.id == sn && ($0.kind == .sftp) == state.selectedSftp }) {
            selectedSessionID = match.id
        }
        if let p = state.selectedPanel { selectedPanel = p }
    }

    // MARK: - External Tools

    private func loadTools() {
        if let data = UserDefaults.standard.data(forKey: "externalTools"),
           let tools = try? JSONDecoder().decode([ExternalTool].self, from: data) {
            externalTools = tools
        } else {
            externalTools = [
                ExternalTool(name: "Ping", commandLine: "ping -c 5 %Host%"),
                ExternalTool(name: "Traceroute", commandLine: "traceroute %Host%"),
                ExternalTool(name: "Open in browser", commandLine: "open http://%Host%"),
            ]
        }
    }

    private func saveTools() {
        if let data = try? JSONEncoder().encode(externalTools) {
            UserDefaults.standard.set(data, forKey: "externalTools")
        }
    }

    // MARK: - Custom terminal themes

    private func loadCustomThemes() {
        guard let data = UserDefaults.standard.data(forKey: "customThemes"),
              let themes = try? JSONDecoder().decode([String: TerminalTheme].self, from: data) else { return }
        customThemes = themes
    }

    private func saveCustomThemes() {
        if let data = try? JSONEncoder().encode(customThemes) {
            UserDefaults.standard.set(data, forKey: "customThemes")
        }
    }

    /// Creates or overwrites a custom theme and switches to it immediately.
    func saveCustomTheme(name: String, _ theme: TerminalTheme) {
        let trimmed = name.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty else { return }
        customThemes[trimmed] = theme
        terminalTheme = trimmed
    }

    func deleteCustomTheme(_ name: String) {
        customThemes[name] = nil
        if terminalTheme == name { terminalTheme = "Implicit" }
    }

    func substituteMacros(_ template: String, node: MRNGNode) -> String {
        var s = template
        let map: [String: String] = [
            "%Host%": node.hostname, "%Hostname%": node.hostname,
            "%Username%": node.username, "%User%": node.username,
            "%Port%": "\(node.port)", "%Domain%": node.domain,
            "%Name%": node.name, "%Description%": node.descr,
            "%Password%": decryptedPassword(for: node),
        ]
        for (k, v) in map { s = s.replacingOccurrences(of: k, with: v) }
        return s
    }

    /// Run an external tool in a terminal tab (via /bin/sh -lc).
    func runTool(_ tool: ExternalTool, on node: MRNGNode) {
        let cmd = substituteMacros(tool.commandLine, node: node)
        let session = Session(
            title: "\(tool.name): \(node.name)",
            kind: .externalTool,
            node: node,
            password: "",
            panel: node.panel.isEmpty ? "General" : node.panel,
            command: cmd
        )
        sessions.append(session)
        selectedSessionID = session.id
        selectedPanel = session.panel
    }

    func addTool() { externalTools.append(ExternalTool(name: "New tool", commandLine: "")) }
    func deleteTool(_ tool: ExternalTool) { externalTools.removeAll { $0.id == tool.id } }

    /// Open an SFTP tab (two-pane file browser, see SFTPBrowser.swift) for an SSH connection.
    func openSFTP(_ node: MRNGNode, password: String? = nil) {
        guard !node.isContainer else { return }
        let session = Session(
            title: node.name + " (SFTP)",
            kind: .sftp,
            node: node,
            password: password ?? decryptedPassword(for: node),
            panel: node.panel.isEmpty ? "General" : node.panel
        )
        sessions.append(session)
        selectedSessionID = session.id
        selectedPanel = session.panel
    }

    /// FileZilla-style quick connect: host/port/user/password typed in, not
    /// saved to the connections file (the throwaway node isn't in the doc, so
    /// session restore skips it too). Host/port/user are remembered; the
    /// password never is.
    func quickSFTP() {
        let d = UserDefaults.standard
        // Plain frames, not NSGridView/Auto Layout: an accessory view sized via
        // fittingSize left the fields uneditable (likely drawn outside its
        // hit-test bounds).
        let rowH: CGFloat = 30, labelW: CGFloat = 80, fieldW: CGFloat = 240
        let box = NSView(frame: NSRect(x: 0, y: 0, width: labelW + fieldW, height: rowH * 4))
        func field(_ row: Int, _ label: String, _ key: String, _ fallback: String = "", secure: Bool = false) -> NSTextField {
            let y = CGFloat(3 - row) * rowH
            let l = NSTextField(labelWithString: label)
            l.frame = NSRect(x: 0, y: y + 3, width: labelW - 8, height: 20)
            let f = secure ? NSSecureTextField(frame: .zero) : NSTextField(frame: .zero)
            f.frame = NSRect(x: labelW, y: y, width: fieldW, height: 24)
            f.stringValue = key.isEmpty ? "" : d.string(forKey: key) ?? fallback
            box.addSubview(l)
            box.addSubview(f)
            return f
        }
        let host = field(0, "Host", "quickSFTP.host"), port = field(1, "Port", "quickSFTP.port", "22"),
            user = field(2, "Username", "quickSFTP.user"), pass = field(3, "Password", "", secure: true)
        host.nextKeyView = port; port.nextKeyView = user; user.nextKeyView = pass; pass.nextKeyView = host
        let alert = NSAlert()
        alert.messageText = t("Menu.QuickSFTP")
        alert.accessoryView = box
        alert.addButton(withTitle: t("Context.Connect"))
        alert.addButton(withTitle: t("Delete.Cancel"))
        alert.window.initialFirstResponder = host.stringValue.isEmpty ? host : pass
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        let h = host.stringValue.trimmingCharacters(in: .whitespaces)
        let u = user.stringValue.trimmingCharacters(in: .whitespaces)
        guard !h.isEmpty, let p = Int(port.stringValue), (1...65535).contains(p) else { return }
        d.set(h, forKey: "quickSFTP.host")
        d.set(String(p), forKey: "quickSFTP.port")
        d.set(u, forKey: "quickSFTP.user")
        let node = MRNGNode.makeConnection(name: u.isEmpty ? h : "\(u)@\(h)", hostname: h)
        node.attributes["Port"] = String(p)
        node.attributes["Username"] = u
        openSFTP(node, password: pass.stringValue)
    }

    func renameSession(_ id: UUID, to title: String) {
        guard let idx = sessions.firstIndex(where: { $0.id == id }), !title.isEmpty else { return }
        sessions[idx].title = title
    }

    /// Called by the terminal coordinator when the remote shell emits an OSC
    /// 0/1/2 title (typical zsh precmd: "user@host:cwd"). Gated by a setting.
    func updateTitleFromTerminal(_ id: UUID, _ title: String) {
        guard updateTabTitleFromTerminal else { return }
        renameSession(id, to: title)
    }

    func copyPassword(_ session: Session) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(session.password, forType: .string)
    }

    /// Send Ctrl+Alt+Del to the given RDP session.
    func sendCtrlAltDel(_ session: Session) {
        NotificationCenter.default.post(name: .mrngSendCAD, object: session.id)
    }

    func promptAndRename(_ session: Session) {
        let alert = NSAlert()
        alert.messageText = t("Rename.Title")
        let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 240, height: 24))
        field.stringValue = session.title
        alert.accessoryView = field
        alert.addButton(withTitle: "OK")
        alert.addButton(withTitle: t("Delete.Cancel"))
        if alert.runModal() == .alertFirstButtonReturn {
            renameSession(session.id, to: field.stringValue)
        }
    }

    // MARK: - Tree (expansion / visibility)

    /// Visible rows (DFS). When search is active -> filter (matching connections + their parent folders).
    func visibleRows() -> [FlatRow] {
        guard let doc else { return [] }
        let q = searchText.trimmingCharacters(in: .whitespaces).lowercased()

        if q.isEmpty {
            var out: [FlatRow] = []
            func walk(_ node: MRNGNode, depth: Int) {
                out.append(FlatRow(node: node, depth: depth))
                if node.isContainer && expandedIDs.contains(node.id) {
                    for child in node.children { walk(child, depth: depth + 1) }
                }
            }
            for root in doc.roots { walk(root, depth: 0) }
            return out
        }

        // Filtering: include matching nodes + their ancestors (context).
        // Search also matches Panel. If a FOLDER matches, include its whole subtree.
        func matches(_ n: MRNGNode) -> Bool {
            n.name.lowercased().contains(q)
                || n.hostname.lowercased().contains(q)
                || n.protocolType.lowercased().contains(q)
                || n.descr.lowercased().contains(q)
                || n.panel.lowercased().contains(q)
        }
        var keep = Set<String>()
        @discardableResult
        func mark(_ n: MRNGNode, ancestorMatched: Bool) -> Bool {
            let effectiveMatch = matches(n) || ancestorMatched
            var childMatch = false
            for c in n.children where mark(c, ancestorMatched: effectiveMatch) { childMatch = true }
            if effectiveMatch || childMatch {
                keep.insert(n.id)
                return true
            }
            return false
        }
        doc.roots.forEach { mark($0, ancestorMatched: false) }

        var out: [FlatRow] = []
        func emit(_ n: MRNGNode, depth: Int) {
            guard keep.contains(n.id) else { return }
            out.append(FlatRow(node: n, depth: depth))
            for c in n.children { emit(c, depth: depth + 1) }
        }
        doc.roots.forEach { emit($0, depth: 0) }
        return out
    }

    /// "hostname:port" keys (lowercased hostname) shared by more than one
    /// connection — used to flag likely-duplicate connections in the sidebar.
    /// Empty hostnames are excluded (an unconfigured connection isn't a
    /// "duplicate" of another unconfigured one).
    // ponytail: rescans the whole tree per call — O(n) here, O(n²) if every
    // row in the sidebar calls it independently on every render. Fine for
    // typical connection-tree sizes (tens to low hundreds); cache by
    // `treeVersion` in AppModel if this ever needs to scale to thousands.
    func duplicateHostPortKeys() -> Set<String> {
        guard let doc else { return [] }
        var counts: [String: Int] = [:]
        for node in doc.allNodes() where !node.isContainer && !node.hostname.isEmpty {
            counts["\(node.hostname.lowercased()):\(node.port)", default: 0] += 1
        }
        return Set(counts.filter { $0.value > 1 }.keys)
    }

    func toggleExpanded(_ id: String) {
        if expandedIDs.contains(id) { expandedIDs.remove(id) } else { expandedIDs.insert(id) }
    }

    func expandAll() {
        guard let doc else { return }
        expandedIDs = Set(doc.allNodes().filter { $0.isContainer }.map { $0.id })
    }

    func collapseAll() {
        expandedIDs = []
    }

    var isAllExpanded: Bool {
        guard let doc else { return false }
        let containerIDs = doc.allNodes().filter { $0.isContainer }.map { $0.id }
        return !containerIDs.isEmpty && containerIDs.allSatisfy { expandedIDs.contains($0) }
    }

    func toggleExpandCollapseAll() {
        if isAllExpanded { collapseAll() } else { expandAll() }
    }

    private func expandedKey() -> String? {
        fileURL.map { "expanded:" + $0.path }
    }

    private func saveExpanded() {
        guard let key = expandedKey() else { return }
        UserDefaults.standard.set(Array(expandedIDs), forKey: key)
    }

    /// Load saved state; if none, fall back to the Expanded attribute from the XML.
    private func loadExpanded(for doc: ConfCons) {
        if let key = expandedKey(), let saved = UserDefaults.standard.array(forKey: key) as? [String] {
            expandedIDs = Set(saved)
        } else {
            expandedIDs = Set(doc.allNodes()
                .filter { $0.isContainer && $0.attributes["Expanded"] == "true" }
                .map { $0.id })
        }
    }
}
