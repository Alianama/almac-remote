// SPDX-License-Identifier: GPL-2.0-or-later
// Almac Remote — based on mRemoteNXT, Copyright (c) 2026 Razvan Cremenescu
// See LICENSE for full text.

import SwiftUI
import AppKit
import MRNGCore

// MARK: - Local safety checks

/// Decides locally whether a command is safe to auto-run. The model's own
/// opinion is never trusted: anything not on this short allowlist waits for
/// an explicit click.
enum AgentSafety {
    private static let readOnly: Set<String> = [
        "ls", "cat", "head", "tail", "grep", "egrep", "wc", "sort", "uniq", "cut", "tr", "df", "du",
        "free", "uname", "hostname", "uptime", "whoami", "id", "date", "pwd", "ps", "ss", "netstat",
        "lsblk", "lscpu", "lsmod", "stat", "file", "which", "echo", "ping", "nslookup", "dig", "getent",
    ]
    private static let filters: Set<String> = ["grep", "egrep", "head", "tail", "wc", "sort", "uniq", "cut", "tr"]
    private static let subReadOnly: [String: Set<String>] = [
        "kubectl": ["get", "describe", "logs", "top", "version", "api-resources", "cluster-info"],
        "oc": ["get", "describe", "logs", "top", "version"],
        "helm": ["list", "status", "history", "version"],
        "docker": ["ps", "images", "logs", "version", "info"],
        "crictl": ["ps", "images", "logs", "version"],
        "systemctl": ["status", "is-active", "is-enabled", "list-units", "list-timers", "show", "cat"],
    ]
    private static let ipReadOnly: Set<String> = ["a", "addr", "address", "r", "route", "l", "link", "neigh", "-4", "-6", "-br", "-c"]

    /// True only for simple, side-effect-free inspection commands.
    static func isReadOnly(_ cmd: String) -> Bool { whyNot(cmd) == nil }

    /// nil = safe to auto-run; otherwise the reason it needs a manual Run.
    static func whyNot(_ cmd: String) -> String? {
        // Discarding stderr is harmless and models add it constantly.
        var c = cmd
        for harmless in ["2>/dev/null", "2> /dev/null", "2>&1"] { c = c.replacingOccurrences(of: harmless, with: "") }
        c = c.trimmingCharacters(in: .whitespacesAndNewlines)
        if c.isEmpty { return "empty command" }
        if let bad = c.first(where: { ";&><`\\\n\r".contains($0) }) {
            return "contains \"\(bad == "\n" ? "newline" : String(bad))\" (chaining or redirect)"
        }
        if c.contains("$(") { return "contains $( ) substitution" }
        for (i, seg) in c.components(separatedBy: "|").enumerated() {
            let w = seg.split(separator: " ", omittingEmptySubsequences: true).map(String.init)
            guard let first = w.first else { return "empty pipe segment" }
            if i > 0 {
                guard filters.contains(first) else { return "after | only grep/head/tail/wc/sort/uniq/cut/tr are allowed, not \(first)" }
                continue
            }
            if let subs = subReadOnly[first] {
                guard w.count > 1, subs.contains(w[1]) else { return "\(first) \(w.dropFirst().first ?? "") is not on the read-only list" }
                let lower = c.lowercased()
                if lower.contains("secret") || lower.contains("--raw") { return "may expose secrets" }
            } else if first == "ip" {
                guard w.count > 1, ipReadOnly.contains(w[1]) else { return "ip \(w.dropFirst().first ?? "") is not on the read-only list" }
                let verbs: Set<String> = ["add", "del", "delete", "set", "flush", "change", "replace", "up", "down"]
                if w.contains(where: { verbs.contains($0) }) { return "ip command that changes state" }
            } else if first == "journalctl" {
                if c.contains("vacuum") || c.contains("--rotate") || c.contains("--flush") { return "journalctl that changes logs" }
            } else if first == "find" {
                if c.contains("-exec") || c.contains("-delete") || c.contains("-ok") || c.contains("-fprint") { return "find that runs or deletes" }
            } else if first == "ping" {
                if !c.contains(" -c") { return "ping without -c never ends" }
            } else if !readOnly.contains(first) {
                return "\(first) is not on the read-only list"
            }
        }
        return nil
    }

    /// Commands that deserve a red warning on the approval card.
    static func isDangerous(_ cmd: String) -> Bool {
        cmd.range(of: #"(^|[\s;&|])(rm\s+-[a-zA-Z]*[rf]|mkfs|dd\s|shutdown|reboot|halt|poweroff|init\s+0|userdel|passwd|truncate|fdisk|parted|wipefs)|:\(\)\s*\{|>\s*/dev/sd|chmod\s+-R|chown\s+-R|kubectl\s+(delete|drain|cordon)|iptables\s+-F|systemctl\s+(stop|disable|mask)|drop\s+(table|database)"#,
                  options: [.regularExpression, .caseInsensitive]) != nil
    }

    /// The terminal is waiting for a secret the agent must never see or type.
    static func isAskingSecret(_ lastLine: String) -> Bool {
        lastLine.range(of: #"(password|passphrase|passcode|verification code|\[sudo\]).*:\s*$"#,
                       options: [.regularExpression, .caseInsensitive]) != nil
    }
}

// MARK: - Engine

@MainActor
final class TerminalAgent: ObservableObject {
    struct Step: Identifiable, Codable {
        enum Kind: String, Codable { case user, say, command, output, note, error }
        var id = UUID()
        let kind: Kind
        var text: String
        var state: String = ""      // command: "ran" / "skipped" / "auto"
    }
    enum Phase: Equatable { case idle, thinking, awaiting, running }

    @Published var steps: [Step] = []
    @Published var phase: Phase = .idle
    @Published var pendingCmd = ""
    /// True while the terminal waits for a secret the user must type by hand.
    @Published var needsManual = false
    @Published var targetID: UUID?
    @Published var autoRead: Bool = UserDefaults.standard.bool(forKey: "agentAutoRead") {
        didSet { UserDefaults.standard.set(autoRead, forKey: "agentAutoRead") }
    }

    /// Max commands per goal — a runaway loop stops by itself.
    private let maxCommands = 12
    private var commandCount = 0
    private var sessionToken: String?
    private var lockedProvider: AIProvider?
    private var handle: AIAskHandle?
    private var runTask: Task<Void, Never>?
    private var pendingStepID: UUID?
    private var lastCmd = ""

    /// What one server's conversation looks like on disk.
    private struct Saved: Codable {
        var steps: [Step]
        var token: String?
        var provider: String?
        var extras: String
    }
    private static let storeKey = "agentHistories"
    private var currentKey: String?

    /// User's own standing instructions (Settings > AI), appended to the built-in rules.
    static var extraInstructions: String {
        (UserDefaults.standard.string(forKey: "agentExtraInstructions") ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
    }
    static var fullSystemPrompt: String {
        let x = extraInstructions
        return x.isEmpty ? systemPrompt : systemPrompt + "\n\nStanding instructions from the user (always follow):\n" + x
    }

    static let systemPrompt = """
    You operate a shell on a server through a terminal. You cannot execute anything yourself: \
    the user's app runs the command you propose and sends you its output.
    Reply with ONE JSON object and nothing else:
    {"say":"short note for the user, in the user's language","cmd":"ONE shell command to run next, or null","done":true|false}
    Rules: one command per turn; non-interactive only (no vim, top, less; use head/tail, -n, --no-pager); \
    never ask for or type passwords; inspect read-only first; explain any change in "say" before proposing it; \
    set done=true and cmd=null when the goal is met or you need input from the user.
    """

    // MARK: persistence (per server tab title)

    private static func loadAll() -> [String: Saved] {
        guard let d = UserDefaults.standard.data(forKey: storeKey),
              let m = try? JSONDecoder().decode([String: Saved].self, from: d) else { return [:] }
        return m
    }

    private func save() {
        guard let key = currentKey else { return }
        var all = Self.loadAll()
        if steps.isEmpty { all[key] = nil } else {
            // Outputs can hold sensitive data: keep only a short excerpt on disk.
            let trimmed = steps.suffix(80).map { st -> Step in
                var c = st
                if c.kind == .output, c.text.count > 1500 { c.text = String(c.text.suffix(1500)) }
                if c.kind == .command, c.state.isEmpty { c.state = "skipped" }
                return c
            }
            all[key] = Saved(steps: trimmed, token: sessionToken, provider: lockedProvider?.rawValue,
                             extras: Self.extraInstructions)
        }
        if let d = try? JSONEncoder().encode(all) { UserDefaults.standard.set(d, forKey: Self.storeKey) }
    }

    /// Switch to another terminal tab: save this one's conversation, load the other's.
    func select(_ id: UUID?, model: AppModel) {
        guard phase == .idle else { return }
        let key = id.map { model.agentKey($0) }
        if key == currentKey, targetID == id { return }
        save()
        targetID = id
        currentKey = key
        steps = []; sessionToken = nil; lockedProvider = nil; commandCount = 0; needsManual = false
        guard let key, let saved = Self.loadAll()[key] else { return }
        steps = saved.steps
        lockedProvider = saved.provider.flatMap(AIProvider.init(rawValue:))
        // Standing instructions changed since: the CLI's remembered session still
        // has the old ones, so start a fresh CLI session (history is re-sent).
        sessionToken = saved.extras == Self.extraInstructions ? saved.token : nil
    }

    /// Full context for a CLI session that remembers nothing: rules, terminal tail,
    /// and the conversation so far (minus the trailing user/output turn, which the
    /// caller sends as `latest`).
    private func contextual(_ latest: String, model: AppModel) -> String {
        var past = steps
        while let l = past.last, l.kind == .user || l.kind == .output { past.removeLast() }
        let log = past.suffix(30).map { st -> String in
            switch st.kind {
            case .user: return "User: \(st.text)"
            case .say: return "You: \(st.text)"
            case .command: return "Command \(st.state == "skipped" ? "(declined)" : "run"): \(st.text)"
            case .output: return "Output:\n\(String(st.text.suffix(800)))"
            case .note, .error: return ""
            }
        }.filter { !$0.isEmpty }.joined(separator: "\n")
        let tail = targetID.flatMap { model.agentLines($0) }?.suffix(40).joined(separator: "\n") ?? ""
        let name = targetID.map { model.agentTitle($0) } ?? "?"
        return "\(Self.fullSystemPrompt)\n\n<terminal name=\"\(name)\">\n\(tail)\n</terminal>\n\n"
            + (log.isEmpty ? "" : "Conversation so far:\n\(log)\n\n") + latest
    }

    func reset() {
        cancel()
        needsManual = false
        steps = []; commandCount = 0; sessionToken = nil; lockedProvider = nil; pendingCmd = ""
        phase = .idle
        save()   // empty steps = delete this server's stored history
    }

    func cancel() {
        needsManual = false
        handle?.cancel(); handle = nil
        runTask?.cancel(); runTask = nil
        if phase != .idle { steps.append(Step(kind: .note, text: tf("Agent.Stopped", "Stopped."))) }
        phase = .idle
    }

    // MARK: user input

    /// A goal (first message) or a follow-up in the same conversation.
    func send(_ text: String, model: AppModel) {
        let q = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !q.isEmpty, phase == .idle else { return }
        guard let id = resolveTarget(model) else {
            steps.append(Step(kind: .error, text: tf("Agent.NoTerminal", "Open an SSH or local terminal tab first, then pick it above.")))
            return
        }
        select(id, model: model)
        needsManual = false
        steps.append(Step(kind: .user, text: q))
        commandCount = 0
        think(sessionToken == nil ? "Goal: \(q)" : q, model: model)
    }

    func approve(model: AppModel) {
        guard phase == .awaiting else { return }
        let cmd = pendingCmd.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cmd.isEmpty else { return }
        mark(pendingStepID, "ran", text: cmd)
        run(cmd, model: model, auto: false)
    }

    func skip(model: AppModel) {
        guard phase == .awaiting else { return }
        mark(pendingStepID, "skipped", text: nil)
        save()
        pendingCmd = ""
        think("The user declined to run that command. Propose a different approach, or set done=true.", model: model)
    }

    /// After the user typed a password (or otherwise handled a prompt) by hand.
    func continueAfterManual(model: AppModel) {
        guard phase == .idle, let id = targetID, let lines = model.agentLines(id) else { return }
        needsManual = false
        let tail = lines.suffix(40).joined(separator: "\n")
        think("The user handled the prompt manually. Current terminal tail:\n```\n\(tail)\n```\nContinue.", model: model)
    }

    // MARK: engine

    private func resolveTarget(_ model: AppModel) -> UUID? {
        if let t = targetID, model.agentLines(t) != nil { return t }
        return model.agentTargets.first(where: { $0.id == model.focusedSessionID })?.id ?? model.agentTargets.first?.id
    }

    private func mark(_ id: UUID?, _ state: String, text: String?) {
        guard let i = steps.firstIndex(where: { $0.id == id }) else { return }
        steps[i].state = state
        if let text { steps[i].text = text }
    }

    private func think(_ prompt: String, model: AppModel) {
        phase = .thinking
        let provider = lockedProvider ?? model.aiProvider
        lockedProvider = provider
        let h = AIAskHandle()
        handle = h
        let modelID = model.defaultModelID(for: provider)
        let cli = model.aiCLIPath(for: provider)
        let env = model.aiEnvironment(for: provider)
        let token = sessionToken
        // No CLI memory (new task, or stale session): send rules + history too.
        let full = contextual(prompt, model: model)
        Task {
            let result = await AIAssistant.ask(provider, prompt: token == nil ? full : prompt, model: modelID,
                                               cliPath: cli.isEmpty ? nil : cli, extraEnv: env,
                                               resumeToken: token, handle: h, retryPrompt: full)
            guard handle === h, !h.cancelled else { return }
            handle = nil
            switch result {
            case .failure(let e):
                steps.append(Step(kind: .error, text: e.message)); phase = .idle
            case .success(let a):
                sessionToken = a.sessionToken ?? sessionToken
                handleReply(a.text, model: model)
                save()
            }
        }
    }

    private struct Reply: Decodable { var say: String?; var cmd: String?; var done: Bool? }

    private func handleReply(_ text: String, model: AppModel) {
        guard let s = text.firstIndex(of: "{"), let e = text.lastIndex(of: "}"), s < e,
              let r = try? JSONDecoder().decode(Reply.self, from: Data(text[s...e].utf8)) else {
            // Model answered in plain prose: show it, wait for the user.
            steps.append(Step(kind: .say, text: text)); phase = .idle
            return
        }
        if let say = r.say, !say.isEmpty { steps.append(Step(kind: .say, text: say)) }
        guard let cmd = r.cmd?.trimmingCharacters(in: .whitespacesAndNewlines), !cmd.isEmpty, r.done != true else {
            phase = .idle
            return
        }
        guard commandCount < maxCommands else {
            steps.append(Step(kind: .note, text: String(format: tf("Agent.Limit", "Stopped after %d commands. Send a message to continue."), maxCommands)))
            phase = .idle
            return
        }
        let step = Step(kind: .command, text: cmd)
        steps.append(step)
        pendingStepID = step.id
        pendingCmd = cmd
        phase = .awaiting
        if autoRead {
            if let why = AgentSafety.whyNot(cmd) {
                // Say why, otherwise "it didn't auto-run" looks like a bug.
                steps.append(Step(kind: .note, text: "Not auto-run: \(why). Press Run to execute it."))
            } else {
                mark(step.id, "auto", text: nil)
                run(cmd, model: model, auto: true)
            }
        }
    }

    private func run(_ cmd: String, model: AppModel, auto: Bool) {
        guard let id = targetID, let before = model.agentLines(id) else {
            steps.append(Step(kind: .error, text: tf("Agent.TabClosed", "The target terminal tab is gone."))); phase = .idle
            return
        }
        phase = .running
        commandCount += 1
        lastCmd = cmd
        AppLog.log("agent run target=\(model.agentTitle(id)) auto=\(auto) cmd=\(cmd)")
        model.agentSend(id, cmd)
        runTask = Task {
            // No reliable "command finished" signal over a plain pty, so: done when
            // quiet AND the last line looks like a shell prompt (long commands like
            // `du` stay silent for ages but have no prompt yet). Fallback: quiet 45s
            // (interactive/odd prompt). Hard cap 10 min.
            func atPrompt(_ t: String) -> Bool {
                guard let l = t.split(separator: "\n", omittingEmptySubsequences: true).last?
                    .trimmingCharacters(in: .whitespaces), let c = l.last else { return false }
                return "$#%>❯➜".contains(c)
            }
            var last = before.joined(separator: "\n"), quietSince = Date(), started = Date()
            while !Task.isCancelled, Date().timeIntervalSince(started) < 600 {
                try? await Task.sleep(nanoseconds: 300_000_000)
                guard let now = model.agentLines(id) else { break }
                let joined = now.joined(separator: "\n")
                if joined != last { last = joined; quietSince = Date() }
                else {
                    let quiet = Date().timeIntervalSince(quietSince)
                    if quiet > 1.5, Date().timeIntervalSince(started) > 0.8, atPrompt(joined) { break }
                    if quiet > 45 { break }
                }
            }
            guard !Task.isCancelled else { return }
            runTask = nil
            let after = model.agentLines(id) ?? []
            var p = 0
            while p < before.count, p < after.count, before[p] == after[p] { p += 1 }
            var out = Array(after[p...])
            if out.isEmpty || p == 0 { out = Array(after.suffix(60)) }
            var text = out.suffix(150).joined(separator: "\n")
            if text.count > 8000 { text = "…" + String(text.suffix(8000)) }
            steps.append(Step(kind: .output, text: text))
            save()
            if let lastLine = after.last, AgentSafety.isAskingSecret(lastLine) {
                // Never forward or type a secret; hand control back.
                steps.append(Step(kind: .note, text: tf("Agent.Secret", "The terminal is asking for a password or code. Type it yourself in the tab (the agent never sees it), then press Continue.")))
                needsManual = true
                phase = .idle
                return
            }
            think("Output of `\(cmd)`:\n```\n\(text)\n```\nNext command, or done.", model: model)
        }
    }

}

// MARK: - AppModel bridge

extension AppModel {
    /// Open terminal panes the agent may drive (SSH / local shell / tools).
    var agentTargets: [(id: UUID, title: String)] {
        sessions.filter { TerminalViewRegistry.shared.existing(for: $0.id) != nil }.map { ($0.id, $0.title) }
    }
    /// Stable per-server key for stored history: host and port of the connection,
    /// not the tab title (which follows the shell's cwd). All local shells share "local".
    func agentKey(_ id: UUID) -> String {
        guard let s = sessions.first(where: { $0.id == id }) else { return "?" }
        let h = s.node.hostname.trimmingCharacters(in: .whitespaces).lowercased()
        return (s.kind == .localShell || s.kind == .externalTool || h.isEmpty) ? "local" : "\(h):\(s.node.port)"
    }
    func agentTitle(_ id: UUID) -> String { sessions.first { $0.id == id }?.title ?? "?" }

    func agentLines(_ id: UUID) -> [String]? {
        guard let entry = TerminalViewRegistry.shared.existing(for: id) else { return nil }
        return String(decoding: entry.term.getTerminal().getBufferAsData(), as: UTF8.self)
            .components(separatedBy: "\n")
            .map { $0.replacingOccurrences(of: "\\s+$", with: "", options: .regularExpression) }
            .filter { !$0.isEmpty }
    }

    func agentSend(_ id: UUID, _ cmd: String) {
        // One line only: a newline inside a command would run several in a row.
        let one = cmd.replacingOccurrences(of: "\r", with: " ").replacingOccurrences(of: "\n", with: " ")
        TerminalViewRegistry.shared.existing(for: id)?.term.send(data: Array((one + "\r").utf8)[...])
    }
}

/// Chat | Agent switch shown at the top of the one AI panel.
struct AIModePicker: View {
    @EnvironmentObject var model: AppModel
    var body: some View {
        Picker("", selection: $model.agentMode) {
            Label(tf("Mode.Chat", "Chat"), systemImage: "sparkles").tag(false)
            Label(tf("Mode.Agent", "Agent"), systemImage: "terminal").tag(true)
        }
        .pickerStyle(.segmented).labelsHidden().frame(width: 170)
        .help(tf("Mode.Help", "Chat: ask questions. Agent: the AI types commands into a terminal tab, after your OK."))
    }
}

// MARK: - Panel

struct AgentPanel: View {
    @EnvironmentObject var model: AppModel
    @ObservedObject var agent: TerminalAgent
    @State private var input = ""
    @State private var showInfo = false

    private static let radius: CGFloat = 6

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider()
            targetBar
            Divider()
            if agent.steps.isEmpty { emptyState } else { stepsList }
            Divider()
            composer
        }
        .frame(width: model.askAIPanelWidth)
        .background {
            if let p = model.themePalette { PixelBackground(palette: p).overlay(p.glass) } else { SidebarMaterialView() }
        }
        .onAppear {
            // Load this server's saved conversation when the panel opens.
            agent.select(agent.targetID ?? model.agentTargets.first(where: { $0.id == model.focusedSessionID })?.id
                         ?? model.agentTargets.first?.id, model: model)
        }
    }

    // MARK: header / target

    private var header: some View {
        HStack(spacing: 8) {
            AIModePicker()
            Spacer()
            Button { showInfo.toggle() } label: { Image(systemName: "info.circle") }
                .buttonStyle(.borderless)
                .popover(isPresented: $showInfo) { info }
            Button { agent.reset() } label: { Image(systemName: "square.and.pencil") }
                .buttonStyle(.borderless).help(tf("Agent.New", "New task"))
            Button { model.showAskAI = false } label: { Image(systemName: "xmark") }
                .buttonStyle(.borderless).help(t("Common.Close"))
        }
        .padding(10)
    }

    private var info: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(tf("Agent.InfoTitle", "How it works")).font(.headline)
            Text(tf("Agent.Info1", "1. You describe a goal. The AI proposes ONE command at a time."))
            Text(tf("Agent.Info2", "2. You review, optionally edit, then press Run. The app types it into the chosen tab."))
            Text(tf("Agent.Info3", "3. The command's output goes back to the AI to decide the next step."))
            Divider()
            Text(tf("Agent.Info4", "Passwords are never typed or sent: when a prompt asks for one, you type it yourself."))
            Text(tf("Agent.Info5", "Terminal output is sent to the AI CLI you picked (Claude, Codex...). Do not use it where output must not leave the machine."))
            Text(tf("Agent.Info6", "Auto-run only applies to simple read-only commands (ls, cat, kubectl get...) checked by the app itself."))
        }
        .font(.callout).padding(14).frame(width: 300)
    }

    private var targetBar: some View {
        HStack(spacing: 6) {
            Image(systemName: "scope").foregroundStyle(.secondary)
            if model.agentTargets.isEmpty {
                Text(tf("Agent.NoTargets", "No open terminal tab")).font(.caption).foregroundStyle(.secondary)
            } else {
                Picker("", selection: Binding(
                    get: { agent.targetID ?? model.agentTargets.first(where: { $0.id == model.focusedSessionID })?.id ?? model.agentTargets[0].id },
                    set: { agent.select($0, model: model) })) {
                    ForEach(model.agentTargets, id: \.id) { Text($0.title).lineLimit(1).tag($0.id) }
                }
                .labelsHidden()
            }
            Spacer(minLength: 4)
            Toggle(isOn: $agent.autoRead) { Image(systemName: "bolt.shield") }
                .toggleStyle(.button).buttonStyle(.borderless)
                .foregroundStyle(agent.autoRead ? Color.accentColor : .secondary)
                .help(tf("Agent.AutoRead", "Auto-run read-only commands (everything else still asks)"))
        }
        .padding(.horizontal, 10).padding(.vertical, 6)
    }

    // MARK: content

    private var emptyState: some View {
        VStack(spacing: 10) {
            Spacer()
            Image(systemName: "terminal").font(.system(size: 30)).foregroundStyle(Color.accentColor)
            Text(tf("Agent.Welcome", "What should I do on this server?")).font(.title3.bold())
            Text(tf("Agent.Hint", "I propose one command at a time. Nothing runs until you press Run. History is kept per server."))
                .font(.caption).foregroundStyle(.secondary).multilineTextAlignment(.center).padding(.horizontal, 20)
            VStack(alignment: .leading, spacing: 6) {
                ForEach(["Agent.S1|Check disk, memory and load on this server",
                         "Agent.S2|Find which process listens on port 8080",
                         "Agent.S3|Show the last errors from the system log"], id: \.self) { item in
                    let parts = item.split(separator: "|", maxSplits: 1).map(String.init)
                    Button { input = tf(parts[0], parts[1]) } label: {
                        HStack(spacing: 6) {
                            Image(systemName: "lightbulb").foregroundStyle(.secondary)
                            Text(tf(parts[0], parts[1])).multilineTextAlignment(.leading)
                            Spacer(minLength: 0)
                        }
                        .font(.callout).padding(.horizontal, 10).padding(.vertical, 7)
                        .background(Color.secondary.opacity(0.08))
                        .clipShape(RoundedRectangle(cornerRadius: Self.radius))
                        .overlay(RoundedRectangle(cornerRadius: Self.radius).stroke(Color.secondary.opacity(0.2)))
                        .contentShape(Rectangle())
                    }.buttonStyle(.plain)
                }
            }
            .padding(.horizontal, 14)
            Spacer()
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var stepsList: some View {
        ScrollViewReader { proxy in
            ScrollView {
                VStack(alignment: .leading, spacing: 10) {
                    ForEach(agent.steps) { step in row(step).id(step.id) }
                    if agent.phase == .thinking || agent.phase == .running {
                        HStack(spacing: 6) {
                            ProgressView().controlSize(.small)
                            Text(agent.phase == .thinking ? tf("Agent.Thinking", "Thinking…") : tf("Agent.Running", "Running in the terminal…"))
                                .font(.caption).foregroundStyle(.secondary)
                        }.id("busy")
                    }
                    if agent.needsManual {
                        Button(tf("Agent.Continue", "Continue")) { agent.continueAfterManual(model: model) }
                            .buttonStyle(.borderedProminent).controlSize(.small)
                    }
                }
                .padding(10)
            }
            .onChange(of: agent.steps.count) { _, _ in
                if let last = agent.steps.last { withAnimation { proxy.scrollTo(last.id, anchor: .bottom) } }
            }
            .onChange(of: agent.phase) { _, p in
                if p == .thinking || p == .running { withAnimation { proxy.scrollTo("busy", anchor: .bottom) } }
            }
        }
    }

    @ViewBuilder private func row(_ step: TerminalAgent.Step) -> some View {
        switch step.kind {
        case .user:
            Text(step.text).textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading).padding(8)
                .background(Color.accentColor.opacity(0.14))
                .clipShape(RoundedRectangle(cornerRadius: Self.radius))
        case .say:
            MarkdownMessageView(text: step.text)
        case .command:
            commandCard(step)
        case .output:
            DisclosureGroup(tf("Agent.Output", "Output sent to the AI")) {
                Text(step.text).font(.system(.caption, design: .monospaced)).textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .font(.caption).foregroundStyle(.secondary)
        case .note:
            Label(step.text, systemImage: "info.circle").font(.caption).foregroundStyle(.secondary)
        case .error:
            Label(step.text, systemImage: "exclamationmark.triangle.fill")
                .foregroundStyle(.red).padding(8).frame(maxWidth: .infinity, alignment: .leading)
                .background(Color.red.opacity(0.12)).clipShape(RoundedRectangle(cornerRadius: Self.radius))
        }
    }

    private func commandCard(_ step: TerminalAgent.Step) -> some View {
        let live = agent.phase == .awaiting && step.state.isEmpty
        let danger = AgentSafety.isDangerous(live ? agent.pendingCmd : step.text)
        return VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                Image(systemName: "chevron.right.square").foregroundStyle(.secondary)
                Text(live ? tf("Agent.Proposed", "Proposed command") : stateLabel(step.state))
                    .font(.caption.bold()).foregroundStyle(.secondary)
                if danger {
                    Label(tf("Agent.Danger", "Can change or delete data"), systemImage: "exclamationmark.triangle.fill")
                        .font(.caption2.bold()).foregroundStyle(.red)
                }
                Spacer()
            }
            if live {
                TextField("", text: $agent.pendingCmd, axis: .vertical)
                    .textFieldStyle(.plain).font(.system(.callout, design: .monospaced))
                    .padding(6).background(Color.black.opacity(0.18))
                    .clipShape(RoundedRectangle(cornerRadius: 4))
                HStack {
                    Button { agent.approve(model: model) } label: { Label(tf("Agent.Run", "Run"), systemImage: "play.fill") }
                        .buttonStyle(.borderedProminent).controlSize(.small)
                        .tint(danger ? .red : .accentColor)
                        .keyboardShortcut(.return, modifiers: .command)
                    Button(tf("Agent.Skip", "Skip")) { agent.skip(model: model) }
                        .buttonStyle(.bordered).controlSize(.small)
                    Spacer()
                }
            } else {
                Text(step.text).font(.system(.callout, design: .monospaced)).textSelection(.enabled)
                    .opacity(step.state == "skipped" ? 0.5 : 1)
                    .strikethrough(step.state == "skipped")
            }
        }
        .padding(8)
        .background(Color.secondary.opacity(0.08))
        .clipShape(RoundedRectangle(cornerRadius: Self.radius))
        .overlay(RoundedRectangle(cornerRadius: Self.radius).stroke(danger ? Color.red.opacity(0.6) : Color.secondary.opacity(0.3)))
    }

    private func stateLabel(_ s: String) -> String {
        switch s {
        case "ran": return tf("Agent.Ran", "Ran")
        case "auto": return tf("Agent.RanAuto", "Ran (auto, read-only)")
        case "skipped": return tf("Agent.Skipped", "Skipped")
        default: return tf("Agent.Proposed", "Proposed command")
        }
    }

    // MARK: composer

    private var composer: some View {
        VStack(alignment: .leading, spacing: 0) {
            ZStack(alignment: .topLeading) {
                if input.isEmpty {
                    Text(agent.steps.isEmpty ? tf("Agent.Placeholder", "Describe the goal…") : tf("Agent.PlaceholderMore", "Reply or give the next instruction…"))
                        .foregroundStyle(.secondary).padding(.horizontal, 10).padding(.top, 9).allowsHitTesting(false)
                }
                ComposerTextView(text: $input, onSubmit: submit).frame(height: 60)
            }
            HStack {
                Text(tf("Agent.Footer", "Nothing runs without your OK")).font(.caption2).foregroundStyle(.secondary)
                Spacer()
                if agent.phase == .thinking || agent.phase == .running {
                    Button { agent.cancel() } label: { Image(systemName: "stop.circle.fill").font(.system(size: 20)) }
                        .buttonStyle(.plain).foregroundStyle(.red).help(tf("AskAI.Stop", "Stop"))
                } else {
                    Button(action: submit) { Image(systemName: "arrow.up.circle.fill").font(.system(size: 20)) }
                        .buttonStyle(.plain)
                        .foregroundStyle(canSend ? Color.accentColor : Color.secondary.opacity(0.5))
                        .disabled(!canSend)
                }
            }
            .padding(.horizontal, 10).padding(.vertical, 8)
        }
        .background(Color.secondary.opacity(0.06))
        .clipShape(RoundedRectangle(cornerRadius: Self.radius))
        .overlay(RoundedRectangle(cornerRadius: Self.radius).stroke(Color.secondary.opacity(0.3)))
        .padding(10)
    }

    private var canSend: Bool {
        agent.phase == .idle && !input.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    private func submit() {
        guard canSend else { return }
        let q = input; input = ""
        agent.send(q, model: model)
    }
}
