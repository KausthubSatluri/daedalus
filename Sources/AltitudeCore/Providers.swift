import Foundation

public struct ChatMessage: Sendable {
    public enum Role: String, Sendable { case system, user, assistant }
    public var role: Role
    public var text: String
    public var jpeg: Data?   // at most one image per message; only the newest is ever sent
    var before: Data?        // a picture of the moments before, sent ahead of it (Antigravity)
    public init(_ role: Role, _ text: String, jpeg: Data? = nil) { self.role = role; self.text = text; self.jpeg = jpeg }
}

public struct Usage: Sendable {
    public var input = 0, output = 0, cached = 0
    public var firstTokenSeconds: Double?
    /// The exact model the service says answered ("opus" → "claude-opus-5-5"); nil when it doesn't say.
    public var model: String?
    /// The part of `output` spent on hidden thinking, when the service says.
    public var thinking: Int?
    /// What the request cost in dollars, when the service says (OpenRouter).
    public var cost: Double?
    public init() {}
}

public struct ProviderError: LocalizedError {
    public let message: String
    public var errorDescription: String? { message }
}

/// One streaming chat call against any supported API. Text deltas go to `onDelta` as they arrive.
public struct ChatClient: Sendable {
    public let config: ProviderConfig
    public var maxTokens = 700
    public var temperature = 0.2
    public init(_ config: ProviderConfig) { self.config = config }

    public func stream(_ messages: [ChatMessage], onDelta: (String) -> Void) async throws -> (String, Usage) {
        if config.kind.isCLI { return try await CLIModel.stream(config, messages, onDelta: onDelta) }
        let request = try buildRequest(messages)
        let started = Date()
        let (bytes, response) = try await URLSession.shared.bytes(for: request)
        guard let http = response as? HTTPURLResponse else { throw ProviderError(message: "no HTTP response") }
        if http.statusCode >= 300 {
            var body = ""
            for try await line in bytes.lines { body += line; if body.count > 2000 { break } }
            throw ProviderError(message: "\(config.name) HTTP \(http.statusCode): \(body.prefix(600))")
        }
        var text = "", usage = Usage(), raw: [String] = []
        for try await line in bytes.lines {
            guard line.hasPrefix("data:") else { continue }
            let payload = line.dropFirst(5).trimmingCharacters(in: .whitespaces)
            if payload == "[DONE]" { break }
            if Self.rawLog != nil, text.isEmpty { raw.append(payload) }
            guard let obj = try? JSONSerialization.jsonObject(with: Data(payload.utf8)) as? [String: Any] else { continue }
            let delta = Self.parseDelta(obj, kind: config.kind, usage: &usage)
            if !delta.isEmpty {
                if usage.firstTokenSeconds == nil { usage.firstTokenSeconds = Date().timeIntervalSince(started) }
                text += delta
                onDelta(delta)
            }
        }
        // `ALTITUDE_RAW=<file>`: what the service really sent when a reply came out empty.
        if text.isEmpty, let path = Self.rawLog { try? (raw.joined(separator: "\n") + "\n").write(toFile: path, atomically: true, encoding: .utf8) }
        return (text, usage)
    }
    static let rawLog = ProcessInfo.processInfo.environment["ALTITUDE_RAW"]

    public static func parseDelta(_ o: [String: Any], kind: ProviderKind, usage: inout Usage) -> String {
        switch kind {
        case .openai:
            if let m = o["model"] as? String { usage.model = m }
            if let u = o["usage"] as? [String: Any] {
                usage.input = u["prompt_tokens"] as? Int ?? usage.input
                usage.output = u["completion_tokens"] as? Int ?? usage.output
                usage.cached = ((u["prompt_tokens_details"] as? [String: Any])?["cached_tokens"] as? Int) ?? usage.cached
                usage.thinking = ((u["completion_tokens_details"] as? [String: Any])?["reasoning_tokens"] as? Int) ?? usage.thinking
                usage.cost = (u["cost"] as? NSNumber)?.doubleValue ?? usage.cost
            }
            let d = ((o["choices"] as? [[String: Any]])?.first?["delta"] as? [String: Any])
            return d?["content"] as? String ?? ""
        case .anthropic:
            if let name = (o["message"] as? [String: Any])?["model"] as? String { usage.model = name }
            if let m = (o["message"] as? [String: Any])?["usage"] as? [String: Any] {
                usage.input = m["input_tokens"] as? Int ?? 0
                usage.cached = m["cache_read_input_tokens"] as? Int ?? 0
            }
            if let u = o["usage"] as? [String: Any], let out = u["output_tokens"] as? Int { usage.output = out }
            guard o["type"] as? String == "content_block_delta" else { return "" }
            return (o["delta"] as? [String: Any])?["text"] as? String ?? ""
        case .gemini:
            if let m = o["modelVersion"] as? String { usage.model = m }
            if let u = o["usageMetadata"] as? [String: Any] {
                usage.input = u["promptTokenCount"] as? Int ?? usage.input
                usage.output = u["candidatesTokenCount"] as? Int ?? usage.output
                usage.cached = u["cachedContentTokenCount"] as? Int ?? usage.cached
            }
            let parts = (((o["candidates"] as? [[String: Any]])?.first?["content"] as? [String: Any])?["parts"] as? [[String: Any]]) ?? []
            return parts.compactMap { $0["text"] as? String }.joined()
        case .claudeCode, .codex, .antigravity: return ""   // see CLIModels.swift
        }
    }

    /// The JSON request body as text (for tests and debugging).
    public func body(_ messages: [ChatMessage]) throws -> String { String(decoding: try buildRequest(messages).httpBody ?? Data(), as: UTF8.self) }

    func buildRequest(_ messages: [ChatMessage]) throws -> URLRequest {
        let base = config.baseURL.hasSuffix("/") ? String(config.baseURL.dropLast()) : config.baseURL
        guard !base.isEmpty, !config.kind.isCLI else { throw ProviderError(message: "\(config.name) has no HTTP endpoint") }
        let key = config.apiKey
        var url: URL, body: [String: Any], headers = ["Content-Type": "application/json"]
        let system = messages.filter { $0.role == .system }.map(\.text).joined(separator: "\n\n")
        let convo = messages.filter { $0.role != .system }
        switch config.kind {
        case .openai:
            url = URL(string: base + "/chat/completions")!
            if let key { headers["Authorization"] = "Bearer \(key)" }
            // "low" shrinks a screenshot to 512 px on these two: too small to read a button.
            let detail = config.isOpenRouter || config.isDeepSeek ? "high" : "low"
            var msgs: [[String: Any]] = system.isEmpty ? [] : [["role": "system", "content": system]]
            for m in convo {
                if let jpeg = m.jpeg, config.vision {
                    msgs.append(["role": m.role.rawValue, "content": [
                        ["type": "text", "text": m.text],
                        ["type": "image_url", "image_url": ["url": "data:image/jpeg;base64," + jpeg.base64EncodedString(), "detail": detail]],
                    ]])
                } else { msgs.append(["role": m.role.rawValue, "content": m.text]) }
            }
            body = ["model": config.model, "messages": msgs, "stream": true, "max_tokens": maxTokens,
                    "temperature": temperature, "stream_options": ["include_usage": true]]
            if let level = config.thinking, !level.isEmpty {
                if level != "none" { body["max_tokens"] = maxTokens + 2048 }   // hidden thinking counts towards the limit
                if config.isOpenRouter { body["reasoning"] = ["effort": level] }
                else if config.isDeepSeek {
                    body["thinking"] = ["type": level == "none" ? "disabled" : "enabled"]
                    if level != "none" { body["reasoning_effort"] = level == "high" ? "high" : "low" }
                } else { body["reasoning_effort"] = level }
            }
            // DeepSeek sometimes answers with a tool call nobody offered ("open" with nothing in it), which arrives as an empty reply:
            // held to JSON it doesn't. Its API wants the word JSON in the prompt for that.
            if config.isDeepSeek || (config.isOpenRouter && config.model.lowercased().hasPrefix("deepseek/")), system.contains("JSON") {
                body["response_format"] = ["type": "json_object"]
            }
            // No fallback: a slower host answering instead would go unnoticed.
            if config.isOpenRouter, let host = config.host, !host.isEmpty { body["provider"] = ["order": [host], "allow_fallbacks": false] as [String: Any] }
        case .anthropic:
            url = URL(string: base + "/messages")!
            if let key { headers["x-api-key"] = key }
            headers["anthropic-version"] = "2023-06-01"
            let msgs: [[String: Any]] = convo.map { m in
                var content: [[String: Any]] = []
                if let jpeg = m.jpeg, config.vision {
                    content.append(["type": "image", "source": ["type": "base64", "media_type": "image/jpeg", "data": jpeg.base64EncodedString()]])
                }
                content.append(["type": "text", "text": m.text])
                return ["role": m.role.rawValue, "content": content]
            }
            // The system prompt is the stable prefix: mark it cacheable so repeat steps bill it at the cache rate.
            body = ["model": config.model, "max_tokens": maxTokens, "stream": true, "temperature": temperature,
                    "system": [["type": "text", "text": system, "cache_control": ["type": "ephemeral"]]], "messages": msgs]
        case .gemini:
            url = URL(string: base + "/models/\(config.model):streamGenerateContent?alt=sse")!
            if let key { headers["x-goog-api-key"] = key }
            let contents: [[String: Any]] = convo.map { m in
                var parts: [[String: Any]] = [["text": m.text]]
                if let jpeg = m.jpeg, config.vision { parts.append(["inline_data": ["mime_type": "image/jpeg", "data": jpeg.base64EncodedString()]]) }
                return ["role": m.role == .assistant ? "model" : "user", "parts": parts]
            }
            body = ["contents": contents, "systemInstruction": ["parts": [["text": system]]],
                    "generationConfig": ["maxOutputTokens": maxTokens, "temperature": temperature]]
        case .claudeCode, .codex, .antigravity: throw ProviderError(message: "CLI providers have no HTTP request")
        }
        var req = URLRequest(url: url, timeoutInterval: 120)
        req.httpMethod = "POST"
        headers.forEach { req.setValue($1, forHTTPHeaderField: $0) }
        req.httpBody = try JSONSerialization.data(withJSONObject: body, options: [.withoutEscapingSlashes])
        return req
    }

    /// Lists models from an OpenAI-compatible /models endpoint (Ollama, LM Studio, llama.cpp, OpenRouter...).
    public func listModels() async throws -> [String] {
        switch config.kind {   // the CLIs take aliases
        case .claudeCode: return ["haiku", "sonnet", "opus"]
        case .antigravity: return await CLIModel.antigravityModels()
        case .codex: return []
        default: break
        }
        let base = config.baseURL.hasSuffix("/") ? String(config.baseURL.dropLast()) : config.baseURL
        var req = URLRequest(url: URL(string: base + "/models")!, timeoutInterval: 5)
        if let key = config.apiKey {
            switch config.kind {
            case .openai: req.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization")
            case .anthropic: req.setValue(key, forHTTPHeaderField: "x-api-key"); req.setValue("2023-06-01", forHTTPHeaderField: "anthropic-version")
            case .gemini: req.setValue(key, forHTTPHeaderField: "x-goog-api-key")
            case .claudeCode, .codex, .antigravity: break
            }
        }
        let (data, _) = try await URLSession.shared.data(for: req)
        let obj = try JSONSerialization.jsonObject(with: data) as? [String: Any]
        let list = (obj?["data"] as? [[String: Any]]) ?? (obj?["models"] as? [[String: Any]]) ?? []
        return list.compactMap { ($0["id"] as? String) ?? ($0["name"] as? String) }
    }
}
