import Foundation
import Security

public enum Paths {
    public static let support: URL = {
        let url = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Altitude", isDirectory: true)
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }()
    public static var models: URL { support.appendingPathComponent("models", isDirectory: true) }
    public static var config: URL { support.appendingPathComponent("config.json") }
    public static var cache: URL {
        let url = support.appendingPathComponent("cache", isDirectory: true)
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }
}

public enum ProviderKind: String, Codable, CaseIterable, Sendable {
    case openai     // any OpenAI-compatible endpoint: OpenAI, OpenRouter, Groq, Ollama, LM Studio, llama.cpp, MLX, vLLM
    case anthropic
    case gemini
    case claudeCode   // the `claude` CLI (Claude Code): uses your Claude login, no API key
    case codex        // the `codex` CLI (OpenAI Codex): uses your ChatGPT login, no API key
    case antigravity  // the `agy` CLI (Antigravity): uses your Google login, no API key

    public var isCLI: Bool { self == .claudeCode || self == .codex || self == .antigravity }
}

public struct ProviderConfig: Codable, Hashable, Identifiable, Sendable {
    public var id: String
    public var name: String
    public var kind: ProviderKind
    public var baseURL: String
    public var model: String
    /// Env var to read the key from; the Keychain entry (account = id) wins when present.
    public var apiKeyEnv: String?
    public var vision: Bool = true
    /// How much an OpenAI-compatible model thinks before it answers: "none" to "high". Nil or empty: the model's own default.
    public var thinking: String?
    /// OpenRouter only: the one host that may answer, such as "fireworks/ultrafast". Nil or empty: OpenRouter picks.
    public var host: String?

    public static let thinkingLevels = ["none", "minimal", "low", "medium", "high"]
    public var isOpenRouter: Bool { kind == .openai && URL(string: baseURL)?.host == "openrouter.ai" }
    public var isDeepSeek: Bool { kind == .openai && URL(string: baseURL)?.host == "api.deepseek.com" }

    public init(id: String, name: String, kind: ProviderKind, baseURL: String, model: String, apiKeyEnv: String? = nil, vision: Bool = true,
                thinking: String? = nil, host: String? = nil) {
        self.thinking = thinking; self.host = host
        self.id = id; self.name = name; self.kind = kind; self.baseURL = baseURL; self.model = model
        self.apiKeyEnv = apiKeyEnv; self.vision = vision
    }

    public var apiKey: String? {
        if let k = Keychain.get(id), !k.isEmpty { return k }
        if let env = apiKeyEnv, let k = ProcessInfo.processInfo.environment[env], !k.isEmpty { return k }
        return nil
    }

    /// What a step asked for, for the log: "antigravity gemini-helium-low", "claude-code opus (effort low)".
    public var logName: String {
        "\(id) \(model.isEmpty ? "default model" : model)" + (kind == .claudeCode ? " (effort \(CLIModel.claudeEffort))" : "")
            + (kind == .openai && thinking?.isEmpty == false ? " (thinking \(thinking!))" : "") + (isOpenRouter && host?.isEmpty == false ? " on \(host!)" : "")
    }

    /// Gemini vision models are trained on 0–1000 normalized coordinates; speaking their native scale avoids pixel-offset misses.
    public var usesNormalizedCoords: Bool {
        kind == .gemini || (kind == .antigravity && !model.lowercased().contains("claude")) || (isOpenRouter && model.lowercased().contains("google/gemini"))
    }

    public static let presets: [ProviderConfig] = [
        .init(id: "claude-code", name: "Claude Code CLI", kind: .claudeCode, baseURL: "", model: "haiku"),
        .init(id: "antigravity", name: "Antigravity CLI", kind: .antigravity, baseURL: "", model: "gemini-4-hydrogen-low"),
        .init(id: "codex", name: "Codex CLI", kind: .codex, baseURL: "", model: ""),
        .init(id: "ollama", name: "Ollama (local)", kind: .openai, baseURL: "http://localhost:11434/v1", model: "qwen3.5:0.8b"),
        .init(id: "lmstudio", name: "LM Studio (local)", kind: .openai, baseURL: "http://localhost:1234/v1", model: "local-model"),
        .init(id: "llamacpp", name: "llama.cpp server (local)", kind: .openai, baseURL: "http://localhost:8080/v1", model: "local"),
        .init(id: "mlx", name: "MLX mlx_lm.server (local)", kind: .openai, baseURL: "http://localhost:8081/v1", model: "default"),
        .init(id: "openai", name: "OpenAI", kind: .openai, baseURL: "https://api.openai.com/v1", model: "gpt-5.4-mini", apiKeyEnv: "OPENAI_API_KEY"),
        .init(id: "anthropic", name: "Anthropic", kind: .anthropic, baseURL: "https://api.anthropic.com/v1", model: "claude-haiku-5-5", apiKeyEnv: "ANTHROPIC_API_KEY"),
        .init(id: "gemini", name: "Google Gemini", kind: .gemini, baseURL: "https://generativelanguage.googleapis.com/v1beta", model: "gemini-3-flash", apiKeyEnv: "GEMINI_API_KEY"),
        .init(id: "openrouter", name: "OpenRouter", kind: .openai, baseURL: "https://openrouter.ai/api/v1", model: "openrouter/auto", apiKeyEnv: "OPENROUTER_API_KEY"),
        .init(id: "groq", name: "Groq", kind: .openai, baseURL: "https://api.groq.com/openai/v1", model: "llama-4-scout", apiKeyEnv: "GROQ_API_KEY"),
        // Local SkyDive: DeepSeek's OpenAI-compatible API (sees screenshots and text when used).
        .init(id: "deepseek", name: "DeepSeek", kind: .openai, baseURL: "https://api.deepseek.com/v1", model: "deepseek-flash", apiKeyEnv: "DEEPSEEK_API_KEY"),
    ]
}

public enum ActionSpeed: String, Codable, CaseIterable, Sendable {
    case deliberate, balanced, fast
    /// Seconds the visible cursor takes to glide to a target.
    public var glide: Double { switch self { case .deliberate: 0.45; case .balanced: 0.18; case .fast: 0.04 } }
    /// Delay between typed characters.
    public var keyDelay: Double { switch self { case .deliberate: 0.03; case .balanced: 0.008; case .fast: 0 } }
}

public enum ModelSpeed: String, Codable, CaseIterable, Sendable { case `default`, fastest }

/// When the agent may draw labels, arrows, circles and checklists over your screen.
public enum DrawMode: String, Codable, CaseIterable, Sendable { case helpful, off }

public struct Hotkey: Codable, Hashable, Sendable {
    public var keyCode: UInt32 = 49        // space
    public var modifiers: UInt32 = 0x0800  // Carbon optionKey: ⌥Space
    public init(keyCode: UInt32 = 49, modifiers: UInt32 = 0x0800) { self.keyCode = keyCode; self.modifiers = modifiers }
}

public struct Settings: Codable, Sendable {
    public var providers: [ProviderConfig] = ProviderConfig.presets
    public var activeProvider: String = "claude-code"
    /// Optional cheaper/faster provider used when model speed = fastest.
    public var fastProvider: String? = nil
    public var customInstructions: String = ""
    public var actionSpeed: ActionSpeed = .balanced
    public var modelSpeed: ModelSpeed = .default
    public var keepFocus: Bool = true
    public var autoListen: Bool = true   // the overlay starts listening when you open it; clicking it switches to typing
    public var hotkey = Hotkey()
    /// Mutes and unmutes the microphone from anywhere (⌃⌥M): nothing is heard, not even its name, until pressed again.
    public var muteHotkey = Hotkey(keyCode: 46, modifiers: 0x1800)
    /// The MacBook's microphone key (F5, the Dictation key) mutes and unmutes instead of starting Dictation.
    public var micKeyMutes: Bool = true
    public var memory: [String] = []
    public var useMemory: Bool = true
    // Voice
    public var sttModel: String = ""      // "" = Recommended for this Mac (WhisperModel.recommended)
    public var showPhases: Bool = true    // beside the orb: when it takes a screenshot, and what it spends its time on
    public var speakReplies: Bool = true  // Kokoro reads replies aloud; downloaded on first use
    public var ttsVoice: Int32 = 3        // Heart; see Kokoro.englishVoices
    public var ttsSpeed: Float = 1.15
    public var drawings: DrawMode = .helpful
    // Agent / token budget
    public var maxSteps: Int = 200        // a usage check-in after this many steps; long tasks then continue on OK
    /// 1512 matches a 14-inch MacBook's points: small text was found 26 times of 30 against 21 at 1024, for ~0.1 s a step. 1800 was slower, not better.
    public var screenshotWidth: Int = 1512
    public var historyTurns: Int = 10
    public var contextBudgetTokens: Int = 12000
    public var dryRun: Bool = false
    /// Only your voice: ignore speech that doesn't match your enrolled voice (videos, music, other people).
    public var onlyMyVoice: Bool = true
    /// While closed, keep listening for "Daedalus" (and nothing else) to open again.
    public var wakeByName: Bool = true
    /// Subtract what this Mac is playing from the microphone, so you're heard over a video.
    public var removeMacSound: Bool = true
    /// How closely a turn must match your voice, 0–1. Higher ignores more; too high may ignore you.
    public var voiceMatch: Double = 0.42

    /// Other programs you run (Claude Code) may read and use the Mac through Daedalus: see `ControlServer`.
    public var agentControl: Bool = false

    public init() {}

    /// `ALTITUDE_TRIAL={"provider":"openrouter","model":"...","thinking":"none","host":"..."}`: uses that model for this launch only.
    /// The user's settings file is never changed by it (scripts/compare-models.py).
    static let trial = ProcessInfo.processInfo.environment["ALTITUDE_TRIAL"]
    public static var isTrial: Bool { trial != nil }

    public func trying(_ json: String) -> ProviderConfig? {
        guard let o = try? JSONSerialization.jsonObject(with: Data(json.utf8)) as? [String: String], var p = providers.first(where: { $0.id == o["provider"] }) else { return nil }
        if let m = o["model"] { p.model = m }
        p.thinking = o["thinking"]; p.host = o["host"]
        return p
    }

    public var active: ProviderConfig {
        if let t = Self.trial, let p = trying(t) { return p }
        let id = (modelSpeed == .fastest ? fastProvider : nil) ?? activeProvider
        return providers.first { $0.id == id } ?? providers[0]
    }

    public static func load() -> Settings {
        guard let data = try? Data(contentsOf: Paths.config) else { return Settings() }
        do { return try JSONDecoder().decode(Settings.self, from: data) } catch {
            FileHandle.standardError.write("altitude: config.json unreadable (\(error)); using defaults\n".data(using: .utf8)!)
            return Settings()
        }
    }

    public func save() {
        let enc = JSONEncoder(); enc.outputFormatting = [.prettyPrinted, .sortedKeys]
        guard let data = try? enc.encode(self) else { return }
        try? data.write(to: Paths.config, options: .atomic)
    }
}

// Missing keys decode to defaults so old config files keep working.
extension Settings {
    public init(from decoder: Decoder) throws {
        self.init()
        let c = try decoder.container(keyedBy: AnyKey.self)
        func v<T: Decodable>(_ k: String, _ cur: T) -> T { (try? c.decodeIfPresent(T.self, forKey: AnyKey(k))) ?? nil ?? cur }
        providers = v("providers", providers); activeProvider = v("activeProvider", activeProvider)
        fastProvider = v("fastProvider", fastProvider); customInstructions = v("customInstructions", customInstructions)
        actionSpeed = v("actionSpeed", actionSpeed); modelSpeed = v("modelSpeed", modelSpeed)
        keepFocus = v("keepFocus", keepFocus); autoListen = v("autoListen", autoListen); hotkey = v("hotkey", hotkey); if hotkey == Hotkey(modifiers: 0x1000) { hotkey = Hotkey() }   // ⌃Space was the default before 1.0
        muteHotkey = v("muteHotkey", muteHotkey); micKeyMutes = v("micKeyMutes", micKeyMutes)
        memory = v("memory", memory); agentControl = v("agentControl", agentControl)
        useMemory = v("useMemory", useMemory); sttModel = v("sttModel", sttModel)
        if sttModel == "ggml-base.en-q5_1.bin" { sttModel = "" }   // the pre-1.1 default: now the Mac's recommended model
        // `speakReplies` replaces `ttsEnabled` (off by default before 1.1), so spoken replies start on for everyone.
        speakReplies = v("speakReplies", speakReplies); ttsVoice = v("ttsVoice", ttsVoice); ttsSpeed = v("ttsSpeed", ttsSpeed)
        drawings = v("drawings", drawings); showPhases = v("showPhases", showPhases)
        maxSteps = v("maxSteps", maxSteps); if maxSteps == 40 { maxSteps = 200 }
        screenshotWidth = v("screenshotWidth", screenshotWidth)
        if screenshotWidth == 1024 { screenshotWidth = 1512 }   // the old default
        historyTurns = v("historyTurns", historyTurns); contextBudgetTokens = v("contextBudgetTokens", contextBudgetTokens)
        dryRun = v("dryRun", dryRun); onlyMyVoice = v("onlyMyVoice", onlyMyVoice); wakeByName = v("wakeByName", wakeByName); removeMacSound = v("removeMacSound", removeMacSound); voiceMatch = v("voiceMatch", voiceMatch)
        // Migrate old files: drop removed providers, add new presets, keep the user's edits to existing ones.
        let saved = providers.filter { $0.id != "dexter" }
        providers = ProviderConfig.presets.map { preset in saved.first { $0.id == preset.id } ?? preset }
            + saved.filter { p in !ProviderConfig.presets.contains { $0.id == p.id } }
        if !providers.contains(where: { $0.id == activeProvider }) { activeProvider = "claude-code" }
        if let f = fastProvider, !providers.contains(where: { $0.id == f }) { fastProvider = nil }
    }
}

struct AnyKey: CodingKey {
    var stringValue: String; var intValue: Int? { nil }
    init(_ s: String) { stringValue = s }
    init?(stringValue: String) { self.stringValue = stringValue }
    init?(intValue: Int) { nil }
}

/// API keys live in the login Keychain, never in config.json.
public enum Keychain {
    static let service = "dev.altitude.apikeys"
    public static func get(_ account: String) -> String? {
        let q: [String: Any] = [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service,
                                kSecAttrAccount as String: account, kSecReturnData as String: true]
        var out: AnyObject?
        guard SecItemCopyMatching(q as CFDictionary, &out) == errSecSuccess, let d = out as? Data else { return nil }
        return String(data: d, encoding: .utf8)
    }
    public static func set(_ account: String, _ value: String) {
        let q: [String: Any] = [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service,
                                kSecAttrAccount as String: account]
        SecItemDelete(q as CFDictionary)
        guard !value.isEmpty else { return }
        var add = q; add[kSecValueData as String] = Data(value.utf8)
        SecItemAdd(add as CFDictionary, nil)
    }
}
