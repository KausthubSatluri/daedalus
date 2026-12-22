import Foundation

/// Uses a coding-agent CLI as a plain vision model: Claude Code (`claude`), Antigravity (`agy`), or Codex (`codex`).
/// Each call is one reply with every tool turned off, so the CLI only "thinks"; Daedalus does the clicking.
/// They use the user's existing CLI login (Claude, Google, or ChatGPT plan), so no API key is needed.
public enum CLIModel {
    /// Login-shell PATH, so a GUI app finds CLIs installed by npm, Homebrew, bun, etc.
    static let shellPath: String = {
        let p = Process(); let out = Pipe()
        p.executableURL = URL(fileURLWithPath: "/bin/zsh"); p.arguments = ["-lc", "printf %s \"$PATH\""]
        p.standardOutput = out; p.standardError = FileHandle.nullDevice
        guard (try? p.run()) != nil else { return "/usr/bin:/bin" }
        p.waitUntilExit()
        let home = NSHomeDirectory()
        let extra = ["\(home)/.local/bin", "/opt/homebrew/bin", "/usr/local/bin", "\(home)/.bun/bin", "\(home)/.npm-global/bin"]
        return (String(decoding: out.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self).split(separator: ":").map(String.init) + extra)
            .reduce(into: [String]()) { if !$0.contains($1) { $0.append($1) } }.joined(separator: ":")
    }()

    /// What a command prints, or nil if it fails or takes too long.
    static func output(_ bin: String, _ args: [String], timeout: Double) -> String? {
        let p = Process(), o = Pipe()
        p.executableURL = URL(fileURLWithPath: bin); p.arguments = args; p.standardOutput = o; p.standardError = FileHandle.nullDevice; p.standardInput = FileHandle.nullDevice
        var env = ProcessInfo.processInfo.environment; env["PATH"] = shellPath; p.environment = env
        guard (try? p.run()) != nil else { return nil }
        let end = DispatchWorkItem { if p.isRunning { p.terminate() } }
        DispatchQueue.global().asyncAfter(deadline: .now() + timeout, execute: end)
        let d = o.fileHandleForReading.readDataToEndOfFile(); p.waitUntilExit(); end.cancel()
        return p.terminationStatus == 0 ? String(decoding: d, as: UTF8.self) : nil
    }

    public static func binary(_ kind: ProviderKind) -> String? {
        let name: String
        switch kind {
        case .claudeCode: name = "claude"
        case .antigravity: name = "agy"
        default: name = "codex"
        }
        return shellPath.split(separator: ":").map { "\($0)/\(name)" }.first { FileManager.default.isExecutableFile(atPath: $0) }
    }

    public static func installHint(_ kind: ProviderKind) -> String {
        switch kind {
        case .claudeCode: return "Install Claude Code: curl -fsSL https://claude.ai/install.sh | bash, then run `claude` once to sign in."
        case .antigravity: return "Install Antigravity CLI (`agy`), then run `agy login` once to sign in."
        default: return "Install Codex: npm i -g @openai/codex (or brew install codex), then run `codex` once to sign in."
        }
    }

    /// Model slugs from `agy models` (first whitespace-delimited token on each line).
    public static func antigravityModels() async -> [String] {
        guard let bin = binary(.antigravity) else { return [] }
        return await withCheckedContinuation { cont in
            DispatchQueue.global().async {
                let p = Process(), out = Pipe()
                p.executableURL = URL(fileURLWithPath: bin); p.arguments = ["models"]
                p.currentDirectoryURL = Paths.cache
                var env = ProcessInfo.processInfo.environment; env["PATH"] = shellPath
                p.environment = env; p.standardOutput = out; p.standardError = FileHandle.nullDevice
                guard (try? p.run()) != nil else { cont.resume(returning: []); return }
                let timer = DispatchWorkItem { if p.isRunning { p.terminate() } }
                DispatchQueue.global().asyncAfter(deadline: .now() + 8, execute: timer)
                let data = out.fileHandleForReading.readDataToEndOfFile()
                p.waitUntilExit(); timer.cancel()
                let raw = String(decoding: data, as: UTF8.self)
                let slugs = raw.components(separatedBy: .newlines).compactMap { line -> String? in
                    // Spinner progress updates use `\r`; keep only the final segment of each line.
                    let clean = (line.split(separator: "\r").last.map(String.init) ?? line).trimmingCharacters(in: .whitespaces)
                    guard let slug = clean.split(whereSeparator: \.isWhitespace).first.map(String.init),
                          slug.contains("-"), slug.allSatisfy({ $0.isLetter || $0.isNumber || $0 == "-" || $0 == "." || $0 == "_" }) else { return nil }
                    return slug
                }
                cont.resume(returning: slugs)
            }
        }
    }

    /// Turns the chat into one prompt: earlier turns as text, the newest screenshot attached.
    public static func flatten(_ messages: [ChatMessage]) -> (system: String, prompt: String, jpeg: Data?) {
        let system = messages.filter { $0.role == .system }.map(\.text).joined(separator: "\n\n")
        let convo = messages.filter { $0.role != .system }
        var prompt = ""
        if convo.count > 1 {
            prompt += "Earlier in this task:\n"
            for m in convo.dropLast() { prompt += (m.role == .user ? "User: " : "You: ") + m.text + "\n" }
            prompt += "\nNow:\n"
        }
        prompt += convo.last?.text ?? ""
        return (system, prompt, convo.last(where: { $0.jpeg != nil })?.jpeg)
    }

    static let claudeEffort = "low"

    public static func claudeArgs(system: String, model: String) -> [String] {
        // No tools, no MCP servers, no user/project settings or hooks, nothing saved: a bare model call.
        var a = ["-p", "--input-format", "stream-json", "--output-format", "stream-json", "--verbose", "--include-partial-messages",
                 "--tools", "", "--strict-mcp-config", "--no-session-persistence", "--setting-sources", "", "--system-prompt", system]
        if !model.isEmpty { a += ["--model", model] }
        a += ["--effort", claudeEffort]   // less thinking before each reply: ~0.5 s faster per step
        return a
    }

    static func codexArgs(model: String, image: String?) -> [String] {
        var a = ["exec"]
        if let image { a += ["--image", image] }   // before other flags: --image takes several values
        a += ["--json", "--skip-git-repo-check", "--sandbox", "read-only", "--color", "never"]
        if !model.isEmpty { a += ["-m", model] }
        return a + ["-"]                            // prompt on stdin
    }

    public static let timeout: Double = 150

    /// Gets the provider's process running before the request is known (the wake word, the first words you say).
    /// Only Antigravity needs it: `claude` is started with its instructions, so `Pool` keeps its own spare.
    public static func warm(_ config: ProviderConfig) {
        guard config.kind == .antigravity else { return }
        Task.detached(priority: .userInitiated) { await Antigravity.shared.warm() }
    }

    static func stream(_ config: ProviderConfig, _ messages: [ChatMessage], onDelta: (String) -> Void) async throws -> (String, Usage) {
        guard let bin = binary(config.kind) else { throw ProviderError(message: installHint(config.kind)) }
        if config.kind == .antigravity { return try await Antigravity.shared.stream(bin: bin, config: config, messages: messages, onDelta: onDelta) }
        let (system, prompt, jpeg) = flatten(messages)
        let started = Date()
        var usage = Usage(), text = ""
        let job: Spare
        var imageFile: URL?
        defer { if let imageFile { try? FileManager.default.removeItem(at: imageFile) } }

        switch config.kind {
        case .claudeCode:
            job = try Pool.shared.take(bin, claudeArgs(system: system, model: config.model))
            var content: [[String: Any]] = []
            if let jpeg { content.append(["type": "image", "source": ["type": "base64", "media_type": "image/jpeg", "data": jpeg.base64EncodedString()]]) }
            content.append(["type": "text", "text": prompt])
            let line = try JSONSerialization.data(withJSONObject: ["type": "user", "message": ["role": "user", "content": content]])
            try job.input.write(contentsOf: line + Data([10]))
        default:
            if let jpeg {
                imageFile = Paths.cache.appendingPathComponent("codex-\(UUID().uuidString).jpg")
                try jpeg.write(to: imageFile!)
            }
            job = try Spare.launch(bin, codexArgs(model: config.model, image: imageFile?.path))
            let full = "<instructions>\n\(system)\nDo not run commands, read files or edit anything. Reply only as instructed.\n</instructions>\n\n\(prompt)"
            try job.input.write(contentsOf: Data(full.utf8))
        }
        try job.input.close()
        // A CLI that hangs (network, a login prompt) is ended, so the step fails and gets its one retry.
        let watchdog = DispatchWorkItem { job.process.terminate() }
        DispatchQueue.global().asyncAfter(deadline: .now() + timeout, execute: watchdog)
        defer { watchdog.cancel() }

        return try await withTaskCancellationHandler {
            var failure: String?
            for try await line in job.output.bytes.lines {
                guard let o = try? JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any] else { continue }
                let delta = config.kind == .claudeCode ? claudeEvent(o, &usage, &text, &failure) : codexEvent(o, &usage, &text, &failure)
                if !delta.isEmpty {
                    if usage.firstTokenSeconds == nil { usage.firstTokenSeconds = Date().timeIntervalSince(started) }
                    onDelta(delta)
                }
                // The reply is complete at message_stop; Claude Code then spends ~2.5 s on a turn summary
                // before its `result` line. Nothing after the reply is needed, so stop there.
                if config.kind == .claudeCode, !text.isEmpty, Self.isMessageStop(o) { job.process.terminate(); break }
            }
            // Not waitUntilExit(): after terminate() it can miss the exit and block forever (the step never
            // returns and Daedalus stops taking requests). Poll briefly instead; a CLI still running is ended.
            for _ in 0..<100 where job.process.isRunning { try? await Task.sleep(nanoseconds: 20_000_000) }
            if job.process.isRunning { kill(job.process.processIdentifier, SIGKILL) }
            if let failure { throw ProviderError(message: "\(config.name): \(failure.prefix(400))") }
            if text.isEmpty && Date().timeIntervalSince(started) >= timeout {
                throw ProviderError(message: "\(config.name) didn't answer within \(Int(timeout)) seconds.")
            }
            if text.isEmpty && (job.process.isRunning || job.process.terminationStatus != 0) {
                throw ProviderError(message: "\(config.name) gave no answer. Is it signed in? Run `\(config.kind == .claudeCode ? "claude" : "codex")` once in Terminal.")
            }
            return (text, usage)
        } onCancel: { job.process.terminate() }
    }

    /// Claude Code stream-json: partial text deltas, then a final `result`.
    public static func claudeEvent(_ o: [String: Any], _ usage: inout Usage, _ text: inout String, _ failure: inout String?) -> String {
        switch o["type"] as? String {
        case "stream_event":
            guard let e = o["event"] as? [String: Any] else { return "" }
            let d = ChatClient.parseDelta(e, kind: .anthropic, usage: &usage)
            if let u = (e["message"] as? [String: Any])?["usage"] as? [String: Any] {   // message_start: count cached input too
                usage.input = (u["input_tokens"] as? Int ?? 0) + (u["cache_creation_input_tokens"] as? Int ?? 0) + (u["cache_read_input_tokens"] as? Int ?? 0)
            }
            text += d
            return d
        case "result":
            if let u = o["usage"] as? [String: Any] {
                usage.input = (u["input_tokens"] as? Int ?? 0) + (u["cache_creation_input_tokens"] as? Int ?? 0) + (u["cache_read_input_tokens"] as? Int ?? 0)
                usage.cached = u["cache_read_input_tokens"] as? Int ?? 0
                usage.output = u["output_tokens"] as? Int ?? usage.output
            }
            if o["is_error"] as? Bool == true { failure = o["result"] as? String ?? "error" }
            else if text.isEmpty, let r = o["result"] as? String { text = r; return r }   // no partial deltas arrived
            return ""
        default: return ""
        }
    }

    public static func isMessageStop(_ o: [String: Any]) -> Bool {
        o["type"] as? String == "stream_event" && (o["event"] as? [String: Any])?["type"] as? String == "message_stop"
    }

    /// Codex `exec --json` events (current and older shapes). Codex sends whole messages, not token deltas.
    public static func codexEvent(_ o: [String: Any], _ usage: inout Usage, _ text: inout String, _ failure: inout String?) -> String {
        let type = o["type"] as? String
        if type == "item.completed", let item = o["item"] as? [String: Any],
           ["agent_message", "assistant_message"].contains(item["type"] as? String ?? ""), let t = item["text"] as? String {
            text += t; return t
        }
        if type == "turn.completed", let u = o["usage"] as? [String: Any] {
            usage.input = u["input_tokens"] as? Int ?? 0; usage.cached = u["cached_input_tokens"] as? Int ?? 0
            usage.output = u["output_tokens"] as? Int ?? 0
        }
        if type == "turn.failed" || type == "error" {
            failure = ((o["error"] as? [String: Any])?["message"] as? String) ?? o["message"] as? String ?? "failed"
        }
        if let msg = o["msg"] as? [String: Any] {   // older codex
            if msg["type"] as? String == "agent_message", let t = msg["message"] as? String { text += t; return t }
            if msg["type"] as? String == "error" { failure = msg["message"] as? String ?? "failed" }
        }
        return ""
    }

    /// Antigravity `agy acp` JSON-RPC message parser: extracts text chunks, final usage, errors, or permission requests.
    public static func acpEvent(_ o: [String: Any], promptID: Int, _ usage: inout Usage, _ text: inout String, _ failure: inout String?) -> (delta: String, done: Bool, permissionID: Any?) {
        if let method = o["method"] as? String {
            if method == "session/update", let upd = (o["params"] as? [String: Any])?["update"] as? [String: Any],
               upd["sessionUpdate"] as? String == "agent_message_chunk",
               let chunk = (upd["content"] as? [String: Any])?["text"] as? String {
                text += chunk
                return (chunk, false, nil)
            }
            if method == "session/request_permission", let reqID = o["id"] {
                return ("", false, reqID)
            }
            return ("", false, nil)
        }
        guard (o["id"] as? Int) == promptID else { return ("", false, nil) }
        if let err = o["error"] as? [String: Any] {
            failure = (err["message"] as? String) ?? "error"
            return ("", true, nil)
        }
        if let res = o["result"] as? [String: Any], let u = res["usage"] as? [String: Any] {
            usage.input = u["inputTokens"] as? Int ?? usage.input
            usage.output = u["outputTokens"] as? Int ?? usage.output
            usage.cached = u["cachedReadTokens"] as? Int ?? usage.cached
        }
        return ("", true, nil)
    }

    /// Isolated `.gemini` directory so `agy acp` doesn't inject ~/.gemini plugins, skills, MCP schemas, or GEMINI.md.
    static let acpGeminiDir: URL = {
        let url = Paths.cache.appendingPathComponent("agy-gemini", isDirectory: true)
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }()

    public static func acpArgs(geminiDir: String? = nil) -> [String] {
        ["acp", "--include-default-customizations=false", "--gemini-dir", geminiDir ?? acpGeminiDir.path, "--disable-telemetry"]
    }

    public struct ACPSessionState: Equatable, Sendable {
        public let system: String
        public let model: String
        public let lastUserText: String
        public let turns: Int
        public init(system: String, model: String, lastUserText: String, turns: Int) {
            self.system = system; self.model = model; self.lastUserText = lastUserText; self.turns = turns
        }
    }

    public struct ACPRequestPlan: Equatable, Sendable {
        public let reuseSession: Bool
        public let system: String
        public let prompt: String
        public let lastUserText: String
        public let jpeg: Data?
    }

    /// Decides whether an `agy acp` call can reuse the active session (sending only the newest turn + image
    /// for a warm-cache hit without duplicating history) or needs a fresh `session/new` with flattened context.
    public static func acpPlan(_ messages: [ChatMessage], activeSession: ACPSessionState?, model: String, maxReusedTurns: Int = 3) -> ACPRequestPlan {
        let system = messages.filter { $0.role == .system }.map(\.text).joined(separator: "\n\n")
        let convo = messages.filter { $0.role != .system }
        let lastText = convo.last?.text ?? ""
        let jpeg = convo.last(where: { $0.jpeg != nil })?.jpeg
        if let s = activeSession,
           s.turns < maxReusedTurns,
           s.system == system,
           s.model == model,
           !lastText.hasPrefix("NEW REQUEST"),
           convo.count >= 3,
           convo[convo.count - 2].role == .assistant,
           convo[convo.count - 3].role == .user {
            let prev = convo[convo.count - 3].text
            let omitted = ContextWindow.remembered(s.lastUserText) + " [old screenshot omitted]"
            if prev == s.lastUserText || prev == omitted {
                return ACPRequestPlan(reuseSession: true, system: system, prompt: lastText, lastUserText: lastText, jpeg: jpeg)
            }
        }
        let flat = flatten(messages)
        return ACPRequestPlan(reuseSession: false, system: flat.system, prompt: flat.prompt, lastUserText: lastText, jpeg: flat.jpeg)
    }

    /// A launched CLI waiting for its prompt on stdin.
    final class Spare: @unchecked Sendable {
        let process: Process, input: FileHandle, output: FileHandle, key: String
        init(process: Process, input: FileHandle, output: FileHandle, key: String) {
            self.process = process; self.input = input; self.output = output; self.key = key
        }
        static func launch(_ bin: String, _ args: [String]) throws -> Spare {
            let p = Process(), i = Pipe(), o = Pipe()
            p.executableURL = URL(fileURLWithPath: bin); p.arguments = args
            p.currentDirectoryURL = Paths.cache   // a neutral folder: no project files or CLAUDE.md
            var env = ProcessInfo.processInfo.environment; env["PATH"] = shellPath
            p.environment = env
            p.standardInput = i; p.standardOutput = o; p.standardError = FileHandle.nullDevice
            try p.run()
            return Spare(process: p, input: i.fileHandleForWriting, output: o.fileHandleForReading, key: ([bin] + args).joined(separator: "\u{1}"))
        }
    }

    /// Keeps one `claude` process started ahead of time, which hides its ~1.3 s startup. The spare is
    /// replaced after each use and ended after 60 idle seconds, so nothing lingers when Daedalus is idle.
    public final class Pool: @unchecked Sendable {
        public static let shared = Pool()
        private var spare: Spare?
        private var idle: DispatchWorkItem?
        private let lock = NSLock()

        func take(_ bin: String, _ args: [String]) throws -> Spare {
            let key = ([bin] + args).joined(separator: "\u{1}")
            let ready: Spare? = lock.withLock { defer { spare = nil }; return spare }
            let job: Spare
            if let ready, ready.key == key, ready.process.isRunning { job = ready }
            else { ready?.process.terminate(); job = try Spare.launch(bin, args) }
            DispatchQueue.global().async { self.refill(bin, args) }
            return job
        }

        private func refill(_ bin: String, _ args: [String]) {
            guard let s = try? Spare.launch(bin, args) else { return }
            let old: Spare? = lock.withLock { defer { spare = s }; return spare }
            old?.process.terminate()
            let w = DispatchWorkItem { [weak self] in self?.drain() }
            lock.withLock { idle?.cancel(); idle = w }
            DispatchQueue.global().asyncAfter(deadline: .now() + 60, execute: w)
        }

        public func drain() {
            let s: Spare? = lock.withLock { defer { spare = nil }; return spare }
            s?.process.terminate()
            Task { await Antigravity.shared.drain() }
        }
    }
}
