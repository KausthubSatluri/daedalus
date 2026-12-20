import Contacts
import CSherpa
import Foundation

// MARK: - Speech to text (NVIDIA Parakeet TDT 0.6B v2 via sherpa-onnx, in-process, on this Mac)

/// Local SkyDive: Parakeet is fast to load and very accurate for English. A few-second command decodes in a
/// fraction of the time Whisper Turbo needs, so it is cheap enough to also drive the live transcript.
/// Runs through the sherpa-onnx runtime Daedalus already ships for Kokoro: no new dependency.
public final class Parakeet: @unchecked Sendable {
    private let recognizer: OpaquePointer
    private let lock = NSLock()

    public static let name = "Parakeet TDT 0.6B v2 (English)"
    public static let megabytes = 482
    public static let url = URL(string: "https://github.com/k2-fsa/sherpa-onnx/releases/download/asr-models/sherpa-onnx-nemo-parakeet-tdt-0.6b-v2-int8.tar.bz2")!
    public static var defaultDir: URL { Paths.models.appendingPathComponent("parakeet-tdt-0.6b-v2-int8", isDirectory: true) }
    static let files = ["encoder.int8.onnx", "decoder.int8.onnx", "joiner.int8.onnx", "tokens.txt"]
    public static var installed: Bool {
        files.allSatisfy { FileManager.default.fileExists(atPath: defaultDir.appendingPathComponent($0).path) }
    }
    public static let runtimeAvailable = dlsym(UnsafeMutableRawPointer(bitPattern: -2), "SherpaOnnxCreateOfflineRecognizer") != nil

    public init(dir: URL = Parakeet.defaultDir,
                threads: Int32 = Int32(ProcessInfo.processInfo.environment["ALTITUDE_STT_THREADS"] ?? "") ?? 4) throws {
        guard Parakeet.runtimeAvailable else { throw ProviderError(message: "speech runtime unavailable on this Mac") }
        let owned = Parakeet.files.map { strdup(dir.appendingPathComponent($0).path) }
            + [strdup("cpu"), strdup("nemo_transducer"), strdup("greedy_search")]
        defer { owned.forEach { free($0) } }
        guard Parakeet.files.allSatisfy({ FileManager.default.fileExists(atPath: dir.appendingPathComponent($0).path) }) else {
            throw ProviderError(message: "the Parakeet speech model is missing in \(dir.path)")
        }
        var cfg = SherpaOnnxOfflineRecognizerConfig()
        cfg.feat_config.sample_rate = 16000
        cfg.feat_config.feature_dim = 80
        cfg.model_config.transducer.encoder = UnsafePointer(owned[0])
        cfg.model_config.transducer.decoder = UnsafePointer(owned[1])
        cfg.model_config.transducer.joiner = UnsafePointer(owned[2])
        cfg.model_config.tokens = UnsafePointer(owned[3])
        cfg.model_config.num_threads = threads
        cfg.model_config.provider = UnsafePointer(owned[4])
        cfg.model_config.model_type = UnsafePointer(owned[5])
        // Stay on greedy_search: sherpa-onnx TDT modified_beam_search hallucinates on quiet/silence frames and loops hotwords.
        cfg.decoding_method = UnsafePointer(owned[6])
        guard let r = SherpaOnnxCreateOfflineRecognizer(&cfg) else {
            throw ProviderError(message: "could not load Parakeet from \(dir.path)")
        }
        recognizer = r
    }
    deinit { SherpaOnnxDestroyOfflineRecognizer(recognizer) }

    /// Collects runtime app, core Daedalus, and (if authorized) macOS Contacts names for post-ASR matching.
    public static func defaultHotwords() -> [String] {
        var result: [String] = []
        var seen: Set<String> = []
        func add(_ raw: String) {
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard trimmed.count > 1, seen.insert(trimmed.lowercased()).inserted else { return }
            result.append(trimmed)
        }

        for term in ["Daedalus", "Mission Control"] { add(term) }
        for app in QuickCommand.installedApps() { add(app.name) }

        if CNContactStore.authorizationStatus(for: .contacts) == .authorized {
            let store = CNContactStore()
            let keys: [CNKeyDescriptor] = [
                CNContactGivenNameKey as CNKeyDescriptor,
                CNContactFamilyNameKey as CNKeyDescriptor,
                CNContactNicknameKey as CNKeyDescriptor,
            ]
            let request = CNContactFetchRequest(keysToFetch: keys)
            var contactCount = 0
            let maxContacts = 250
            func addContact(_ raw: String) {
                guard contactCount < maxContacts else { return }
                let before = result.count
                add(raw)
                if result.count > before { contactCount += 1 }
            }
            try? store.enumerateContacts(with: request) { contact, stop in
                let given = contact.givenName.trimmingCharacters(in: .whitespacesAndNewlines)
                let family = contact.familyName.trimmingCharacters(in: .whitespacesAndNewlines)
                let nick = contact.nickname.trimmingCharacters(in: .whitespacesAndNewlines)
                addContact(given)
                addContact(family)
                addContact(nick)
                if !given.isEmpty && !family.isEmpty {
                    addContact("\(given) \(family)")
                }
                if contactCount >= maxContacts { stop.pointee = true }
            }
        }
        return result
    }

    /// Requests macOS Contacts access non-blockingly if status is `.notDetermined`.
    public static func requestContactsIfNeeded(_ onGranted: (@Sendable () -> Void)? = nil) {
        guard CNContactStore.authorizationStatus(for: .contacts) == .notDetermined else { return }
        CNContactStore().requestAccess(for: .contacts) { granted, _ in
            if granted { onGranted?() }
        }
    }

    /// 16 kHz mono float samples in, text out.
    public func transcribe(_ samples: [Float]) -> String { hear(samples).text }

    /// The text, and the sample at which its last word ends (nil: no words, or the model didn't say).
    public func hear(_ samples: [Float]) -> (text: String, wordsEnd: Int?) {
        guard !samples.isEmpty else { return ("", nil) }
        lock.lock(); defer { lock.unlock() }
        guard let stream = SherpaOnnxCreateOfflineStream(recognizer) else { return ("", nil) }
        defer { SherpaOnnxDestroyOfflineStream(stream) }
        samples.withUnsafeBufferPointer { SherpaOnnxAcceptWaveformOffline(stream, 16000, $0.baseAddress, Int32($0.count)) }
        SherpaOnnxDecodeOfflineStream(recognizer, stream)
        guard let result = SherpaOnnxGetOfflineStreamResult(stream) else { return ("", nil) }
        defer { SherpaOnnxDestroyOfflineRecognizerResult(result) }
        guard let cText = result.pointee.text else { return ("", nil) }
        let text = Whisper.clean(String(cString: cText)), n = Int(result.pointee.count)
        guard !text.isEmpty, n > 0, let at = result.pointee.timestamps else { return (text, nil) }
        // The final "." or "?" is placed in the silence after the words: go by the last token with a letter or digit in it.
        var last = n - 1
        if let tokens = result.pointee.tokens_arr {
            while last > 0, let t = tokens[last], !String(cString: t).contains(where: { $0.isLetter || $0.isNumber }) { last -= 1 }
        }
        return (text, Int((Double(at[last]) + 0.2) * 16000))   // a token's time is when it starts
    }

    /// Downloads and unpacks the model into `defaultDir` (moved into place only when complete).
    public static func download(progress: @escaping @Sendable (Double) -> Void = { _ in }) async throws {
        let parent = defaultDir.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: true)
        let tmp = parent.appendingPathComponent("parakeet.tar.bz2")
        try await Download.fetch(url, to: tmp) { progress($0 * 0.95) }   // unpacking is the last 5 %
        defer { try? FileManager.default.removeItem(at: tmp) }
        let staging = parent.appendingPathComponent("parakeet-download")
        try? FileManager.default.removeItem(at: staging)
        try FileManager.default.createDirectory(at: staging, withIntermediateDirectories: true)
        let tar = Process()
        tar.executableURL = URL(fileURLWithPath: "/usr/bin/tar")
        tar.arguments = ["-xjf", tmp.path, "-C", staging.path, "--strip-components", "1"]
        try tar.run(); tar.waitUntilExit()
        guard tar.terminationStatus == 0,
              files.allSatisfy({ FileManager.default.fileExists(atPath: staging.appendingPathComponent($0).path) }) else {
            try? FileManager.default.removeItem(at: staging); throw ProviderError(message: "could not unpack the Parakeet model")
        }
        try? FileManager.default.removeItem(at: defaultDir)
        try FileManager.default.moveItem(at: staging, to: defaultDir)
        progress(1)
    }
}

/// Parakeet on its way (~0.8 s): words finished before it's ready wait for it, instead of going to the small model.
public final class ParakeetLoad: @unchecked Sendable {
    private let lock = NSCondition()
    private var result: Parakeet?, over = false
    public init() {}
    public func finish(_ p: Parakeet?) { lock.lock(); result = p; over = true; lock.broadcast(); lock.unlock() }
    /// The model, or nil if it couldn't be loaded or takes longer than `seconds`.
    public func wait(_ seconds: Double = 3) -> Parakeet? {
        lock.lock(); defer { lock.unlock() }
        let end = Date() + seconds
        while !over, lock.wait(until: end) {}
        return result
    }
}

/// Which speech engine turns your voice into text. Stored in UserDefaults ("sttEngine"), not config.json.
public enum SpeechEngine: String, CaseIterable, Sendable {
    case parakeet, apple, whisper
    public var title: String {
        switch self {
        case .parakeet: return "Parakeet (most accurate, fast)"
        case .apple: return "Apple live speech (macOS 26)"
        case .whisper: return "Whisper"
        }
    }
    public static var current: SpeechEngine {
        SpeechEngine(rawValue: UserDefaults.standard.string(forKey: "sttEngine") ?? "") ?? .parakeet
    }
}
