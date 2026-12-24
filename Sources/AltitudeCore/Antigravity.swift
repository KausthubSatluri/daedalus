import os
import Foundation

/// One running `agy acp` process that several requests share: each reply goes back to the request it belongs to,
/// and a request that fails or is cancelled leaves the others alone.
final class ACPConnection: @unchecked Sendable {
    struct Message: @unchecked Sendable { let body: [String: Any] }

    private let process = Process(), input = Pipe(), output = Pipe()
    private let lock = NSLock()
    /// All writes go through here in order, so a large screenshot never blocks the reader or mixes with another request.
    private let writer = DispatchQueue(label: "daedalus.agy.write")
    private var nextID = 0
    private var byID: [Int: AsyncStream<Message>.Continuation] = [:]
    private var bySession: [String: AsyncStream<Message>.Continuation] = [:]
    private var closed = false

    var alive: Bool { lock.withLock { !closed } && process.isRunning }

    init(bin: String, args: [String]) throws {
        process.executableURL = URL(fileURLWithPath: bin); process.arguments = args
        process.currentDirectoryURL = Paths.cache
        var env = ProcessInfo.processInfo.environment; env["PATH"] = CLIModel.shellPath
        process.environment = env
        process.standardInput = input; process.standardOutput = output; process.standardError = FileHandle.nullDevice
        // Writing to a process that has just exited must be an error, not a signal that ends Daedalus.
        _ = fcntl(input.fileHandleForWriting.fileDescriptor, F_SETNOSIGPIPE, 1)
        try process.run()
        let out = output.fileHandleForReading
        Thread.detachNewThread { [weak self] in
            var buffer = Data()
            while true {
                let data = out.availableData
                if data.isEmpty { break }
                buffer.append(data)
                while let nl = buffer.firstIndex(of: 10) {
                    let line = Data(buffer[buffer.startIndex..<nl])
                    buffer = Data(buffer[buffer.index(after: nl)...])
                    if let o = try? JSONSerialization.jsonObject(with: line) as? [String: Any] { self?.deliver(o) }
                }
            }
            self?.close()
        }
    }

    deinit { if process.isRunning { process.terminate() } }

    /// Ends the process; every request still waiting gets "closed" (its stream ends without an answer).
    func close() {
        let waiting: [AsyncStream<Message>.Continuation] = lock.withLock {
            closed = true
            defer { byID = [:]; bySession = [:] }
            return Array(byID.values)
        }
        for c in waiting { c.finish() }
        if process.isRunning { process.terminate() }
    }

    private func deliver(_ o: [String: Any]) {
        if let method = o["method"] as? String {
            if method == "session/request_permission", let id = o["id"] {
                // Never allow tool execution from the planner CLI.
                send(["jsonrpc": "2.0", "id": id, "result": ["outcome": ["outcome": "cancelled"]]])
            } else if let sid = (o["params"] as? [String: Any])?["sessionId"] as? String {
                _ = lock.withLock { bySession[sid] }?.yield(Message(body: o))
            }
            return
        }
        guard let id = o["id"] as? Int, let c = lock.withLock({ byID.removeValue(forKey: id) }) else { return }
        c.yield(Message(body: o)); c.finish()
    }

    private func send(_ o: [String: Any]) {
        guard let data = try? JSONSerialization.data(withJSONObject: o) else { return }
        writer.async { [weak self] in
            guard let self else { return }
            do { try self.input.fileHandleForWriting.write(contentsOf: data + Data([10])) } catch { self.close() }
        }
    }

    /// Sends a request. The stream carries its session's updates (if `session` is given), then the answer, then ends.
    /// Ending without an answer means: timed out, cancelled, or the process closed.
    func request(_ method: String, _ params: [String: Any], session: String? = nil, timeout: Double) -> (id: Int, messages: AsyncStream<Message>) {
        let (stream, c) = AsyncStream<Message>.makeStream()
        let id: Int? = lock.withLock {
            guard !closed else { return nil }
            nextID += 1
            byID[nextID] = c
            if let session { bySession[session] = c }
            return nextID
        }
        guard let id else { c.finish(); return (0, stream) }
        let timer = DispatchWorkItem { c.finish() }
        DispatchQueue.global().asyncAfter(deadline: .now() + timeout, execute: timer)
        c.onTermination = { [weak self] _ in
            timer.cancel()
            guard let self else { return }
            self.lock.withLock { self.byID[id] = nil; if let session { self.bySession[session] = nil } }
        }
        send(["jsonrpc": "2.0", "id": id, "method": method, "params": params])
        return (id, stream)
    }

    /// Tells the service to stop working on a request nobody is waiting for any more.
    func cancel(session: String) { send(["jsonrpc": "2.0", "method": "session/cancel", "params": ["sessionId": session]]) }

    /// A request with one plain answer.
    func call(_ method: String, _ params: [String: Any], timeout: Double = 30) async throws -> Message {
        for await m in request(method, params, timeout: timeout).messages {
            if let err = m.body["error"] as? [String: Any] { throw ProviderError(message: "Antigravity CLI: \((err["message"] as? String) ?? "error")") }
            return Message(body: (m.body["result"] as? [String: Any]) ?? [:])
        }
        try Task.checkCancellation()
        throw ProviderError(message: "Antigravity CLI didn't respond. Is it signed in? Run `agy login` once in Terminal.")
    }

    func newSession(system: String, model: String) async throws -> String {
        let made = try await call("session/new", ["cwd": Paths.cache.path, "mcpServers": [], "_meta": ["antigravity": ["systemPrompt": ["append": system]]]])
        guard let sid = made.body["sessionId"] as? String else { throw ProviderError(message: "Antigravity did not return a session ID.") }
        if !model.isEmpty { _ = try await call("session/set_model", ["sessionId": sid, "modelId": model]) }
        return sid
    }
}

/// Keeps one Antigravity process warm and runs any number of requests on it at once. Each request has its own session;
/// consecutive steps of one task reuse theirs for a few turns (hitting the prompt cache while capping old screenshots).
/// The process exits after 10 minutes without a request (60 s made most requests start it again: 1.2 s).
public actor Antigravity {
    public static let shared = Antigravity()
    private static let maxIdleSessions = 8
    // Over 100 replies: a step in the session of the one before began after 2.2 s on average (one in ten over 3.8), in a new one after 1.7 (2.4).
    private let maxReusedTurns: Int
    private let hedgeAfter: Double

    /// Which of two copies of a request is used.
    private final class Race: @unchecked Sendable {
        let ids = OSAllocatedUnfairLock<[Int: (Int, String)]>(initialState: [:])
        private let lock = NSLock()
        private var open: Set<Int> = [0], over = false
        func enter() -> Bool { lock.withLock { if over || open.isEmpty { return false }; open.insert(1); return true } }
        func decided() { lock.withLock { over = true } }
        func othersOpen(_ n: Int) -> Bool { lock.withLock { !open.subtracting([n]).isEmpty } }
        /// True when no copy is left.
        func closed(_ n: Int) -> Bool { lock.withLock { open.remove(n); if open.isEmpty { over = true }; return open.isEmpty } }
    }

    /// Writing a program takes thinking first, and isn't JSON.
    private static func writes(_ system: String) -> Bool { system.contains("```js block") }
    private static func rules(_ system: String) -> String { "\nDo not call any tools, read files, or run commands." + (writes(system) ? "" : " Reply with ONE JSON object only.") }
    private let args: [String]
    private let timeout: Double, idleSeconds: Double
    private var connection: ACPConnection?
    private var starting: (id: Int, task: Task<ACPConnection, Error>)?
    private var starts = 0
    private var active = 0
    private var idle: Task<Void, Never>?
    /// Sessions no request is using now, oldest first.
    private var sessions: [(id: String, state: CLIModel.ACPSessionState)] = []
    private var pictured: Set<String> = []   // sessions that were sent a screenshot

    /// The arguments are for tests, which stand in a small script for `agy`.
    public init(args: [String] = CLIModel.acpArgs(), timeout: Double = CLIModel.timeout, idleSeconds: Double = 600, maxReusedTurns: Int = 0, hedgeAfter: Double = 2.6) {
        self.maxReusedTurns = maxReusedTurns; self.hedgeAfter = hedgeAfter
        self.args = args; self.timeout = timeout; self.idleSeconds = idleSeconds
    }

    public var isWarm: Bool { connection?.alive == true }

    /// Starts the process and its first session (~1.2 s) before there's anything to ask, so the first request doesn't wait.
    public func warm(bin: String? = nil) async {
        guard let bin = bin ?? CLIModel.binary(.antigravity) else { return }
        _ = try? await ready(bin)
        restIfIdle()
    }

    /// Ends the process now; requests still waiting fail.
    public func drain() {
        idle?.cancel(); idle = nil
        starting?.task.cancel(); starting = nil
        connection?.close(); connection = nil
        sessions = []
    }

    private func restIfIdle() {
        idle?.cancel(); idle = nil
        guard active == 0 else { return }
        let wait = idleSeconds
        idle = Task {
            try? await Task.sleep(nanoseconds: UInt64(wait * 1e9))
            if !Task.isCancelled, self.active == 0 { self.drain() }
        }
    }

    private func ready(_ bin: String) async throws -> ACPConnection {
        if let c = connection, c.alive { return c }
        if starting == nil {
            connection = nil; sessions = []
            starts += 1
            let args = args
            starting = (starts, Task {
                let c = try ACPConnection(bin: bin, args: args)
                do {
                    _ = try await c.call("initialize", ["protocolVersion": 1, "clientCapabilities": [String: Any](), "clientInfo": ["name": "daedalus", "version": "1.0"]])
                    _ = try await c.newSession(system: "", model: "")   // the first one takes ~0.9 s, later ones ~0.01 s
                    return c
                } catch { c.close(); throw error }
            })
        }
        let mine = starting!
        do {
            let c = try await mine.task.value
            if starting?.id == mine.id { starting = nil; connection = c }
            else if connection !== c { c.close(); throw CancellationError() }   // drained while it was starting
            return c
        } catch {
            if starting?.id == mine.id { starting = nil }
            throw error
        }
    }

    func stream(bin: String, config: ProviderConfig, messages: [ChatMessage], onDelta: (String) -> Void) async throws -> (String, Usage) {
        active += 1
        idle?.cancel(); idle = nil
        defer { active -= 1; restIfIdle() }
        let started = Date()
        let c = try await ready(bin)
        try Task.checkCancellation()

        // Taken out of the list while in use, so no other request can land in the same session.
        var plan = CLIModel.acpPlan(messages, activeSession: nil, model: config.model, maxReusedTurns: maxReusedTurns)
        var sid: String?, turns = 0
        // A step without a screenshot starts afresh: the old one in its session made the reply take 2-4.7 s instead of 1.7.
        for (i, s) in sessions.enumerated().reversed() where messages.last?.jpeg != nil || !pictured.contains(s.id) {
            let p = CLIModel.acpPlan(messages, activeSession: s.state, model: config.model, maxReusedTurns: maxReusedTurns)
            if p.reuseSession { plan = p; sid = s.id; turns = s.state.turns; sessions.remove(at: i); break }
        }
        do {
            let session: String
            if let sid { session = sid } else {
                session = try await c.newSession(system: plan.system + Self.rules(plan.system),
                                                 model: config.model)
            }
            var blocks: [[String: Any]] = []
            if plan.jpeg != nil { if pictured.count > 200 { pictured = [] }; pictured.insert(session) }
            if plan.jpeg != nil, let b = messages.last?.before { blocks.append(["type": "image", "data": b.base64EncodedString(), "mimeType": "image/jpeg"]) }
            if let jpeg = plan.jpeg { blocks.append(["type": "image", "data": jpeg.base64EncodedString(), "mimeType": "image/jpeg"]) }
            blocks.append(["type": "text", "text": plan.prompt])
            // ALTITUDE_DUMP=<folder>: each request as sent, for trying other wordings without the app.
            if let d = ProcessInfo.processInfo.environment["ALTITUDE_DUMP"] {
                let o: [String: Any] = ["system": sid == nil ? plan.system : "", "prompt": plan.prompt, "jpeg": plan.jpeg?.base64EncodedString() ?? "", "reused": sid != nil]
                try? JSONSerialization.data(withJSONObject: o).write(to: URL(fileURLWithPath: d).appendingPathComponent("\(Int(Date().timeIntervalSince1970 * 1000)).json"))
            }
            // A reply that hasn't begun after `hedgeAfter` is asked for a second time, and whichever begins first is used: one in ten
            // took 4-8 s to begin, the rest 1.7.
            let (merged, feed) = AsyncStream<(Int, ACPConnection.Message)>.makeStream()
            let prompt = blocks.compactMap { try? JSONSerialization.data(withJSONObject: $0) }
            let race = Race()
            @Sendable func ask(_ n: Int, _ sid: String) async {
                let parts = prompt.compactMap { try? JSONSerialization.jsonObject(with: $0) }
                let (id, incoming) = c.request("session/prompt", ["sessionId": sid, "prompt": parts], session: sid, timeout: timeout)
                race.ids.withLock { $0[n] = (id, sid) }
                for await m in incoming { feed.yield((n, m)) }
                if race.closed(n) { feed.finish() }
            }
            let firstAsk = Task { await ask(0, session) }
            // A request without a picture begins sooner (1.3 s; one in twenty over 2.0), so it's late sooner.
            let model = config.model, hedge = Self.writes(plan.system) ? 25 : plan.jpeg == nil ? hedgeAfter * 0.73 : hedgeAfter, system = plan.system + Self.rules(plan.system)
            let secondAsk = Task {
                try await Task.sleep(nanoseconds: UInt64(hedge * 1e9))
                guard race.enter(), let s2 = try? await c.newSession(system: system, model: model) else { return }
                await ask(1, s2)
            }
            defer { firstAsk.cancel(); secondAsk.cancel(); feed.finish() }
            var winner: Int?

            var usage = Usage(), text = "", failure: String?, answered = false
            for await (n, m) in merged {
                if let winner, n != winner { continue }
                let pID = race.ids.withLock { $0[n]?.0 ?? 0 }
                // An error from one while the other is still going isn't the end.
                if winner == nil, m.body["error"] != nil, (m.body["id"] as? Int) == pID, race.othersOpen(n) { continue }
                let ev = CLIModel.acpEvent(m.body, promptID: pID, &usage, &text, &failure)
                if winner == nil, !ev.delta.isEmpty || ev.done {
                    winner = n; race.decided()
                    race.ids.withLock { for (k, v) in $0 where k != n { c.cancel(session: v.1) } }
                }
                if !ev.delta.isEmpty {
                    if usage.firstTokenSeconds == nil { usage.firstTokenSeconds = Date().timeIntervalSince(started) }
                    onDelta(ev.delta)
                }
                if ev.done { answered = true; break }
            }
            if Task.isCancelled || !answered { race.ids.withLock { for v in $0.values { c.cancel(session: v.1) } } }   // the session is dropped, not reused
            try Task.checkCancellation()
            if let failure { throw ProviderError(message: "\(config.name): \(failure.prefix(400))") }
            guard answered else {
                throw ProviderError(message: c.alive ? "\(config.name) didn't answer within \(Int(timeout)) seconds."
                                                     : "Antigravity CLI closed unexpectedly. Is it signed in? Run `agy login` once in Terminal.")
            }
            // Its own trouble comes as if it were the model's words; one was read out as the answer.
            if text.trimmingCharacters(in: .whitespacesAndNewlines).hasPrefix("⚠"), !text.contains("{\"actions\"") {
                throw ProviderError(message: "\(config.name): \(text.trimmingCharacters(in: .whitespacesAndNewlines).prefix(200))")
            }
            guard !text.isEmpty else { throw ProviderError(message: "\(config.name) gave no answer. Is it signed in? Run `agy login` once in Terminal.") }
            if connection === c, winner != 1 {
                sessions.append((session, CLIModel.ACPSessionState(system: plan.system, model: config.model, lastUserText: plan.lastUserText, turns: turns + 1)))
                if sessions.count > Self.maxIdleSessions { sessions.removeFirst() }
            }
            return (text, usage)
        } catch {
            // After a failure (not a cancel) the next step starts with a new process. Others still using this one finish first.
            if !(error is CancellationError), connection === c { connection = nil; sessions = [] }
            throw error
        }
    }

    /// For tests: one request on its own, with any script as `agy`.
    public func ask(bin: String, _ messages: [ChatMessage], model: String = "m") async throws -> String {
        let cfg = ProviderConfig(id: "antigravity", name: "Antigravity", kind: .antigravity, baseURL: "", model: model)
        return try await stream(bin: bin, config: cfg, messages: messages) { _ in }.0
    }
}
