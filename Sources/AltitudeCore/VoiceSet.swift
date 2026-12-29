import AVFoundation
import CCatch
import Foundation

/// A small set of recordings of the user reading known sentences, the same ones in a quiet room and over noise, to measure what is misheard
/// and why. Kept in Application Support on this Mac, never in the project folder: the repo is public.
public struct VoiceSet: Sendable {
    public enum Setting: String, CaseIterable, Codable, Sendable {
        case quiet, music, talking
        public var title: String { self == .quiet ? "Quiet room" : self == .music ? "Music playing" : "Someone talking" }
        public var ask: String {
            switch self {
            case .quiet: return "Turn off music, TV and anything else making noise."
            case .music: return "Play music with singing from your phone or a speaker, about as loud as you'd normally have it. Not from this Mac: Daedalus already removes the Mac's own sound."
            case .talking: return "Play a podcast or a video of someone talking from your phone or a speaker. Not from this Mac."
            }
        }
    }

    public struct Item: Sendable, Equatable, Identifiable {
        public let setting: Setting, number: Int
        /// Nil: say nothing for `silence` seconds, to have the noise by itself.
        public let sentence: String?
        public var id: String { "\(setting.rawValue)-\(String(format: "%02d", number))" }
        public var file: String { id + ".wav" }
    }

    public static let silence = 5.0
    /// Like real requests: short names, commands, questions, a long one that gets softer, one with a pause.
    public static let sentences = [
        "Open Zen.",
        "Go to Antigravity and check my usage.",
        "Switch to Claude.",
        "Close this tab.",
        "Open my email in a new tab.",
        "How long does it take to drive to Boston without tolls?",
        "Can you identify how much money it would cost to run these exact same requests?",
        "Is it supported on the command line, or only on the API?",
        "Note down that the page loaded slowly, and ask it to look at the logs.",
        "Dismissed.",
    ]
    public static let items: [Item] = Setting.allCases.flatMap { s in
        [Item(setting: s, number: 0, sentence: nil)] + sentences.enumerated().map { Item(setting: s, number: $0.offset + 1, sentence: $0.element) }
    }

    public let folder: URL
    public init(folder: URL = Paths.support.appendingPathComponent("voice-set", isDirectory: true)) { self.folder = folder }

    public func url(_ i: Item) -> URL { folder.appendingPathComponent(i.file) }
    public func has(_ i: Item) -> Bool { FileManager.default.fileExists(atPath: url(i).path) }
    public var recorded: Int { Self.items.filter(has).count }
    /// Where to carry on: the first one still missing.
    public var next: Int? { Self.items.firstIndex { !has($0) } }

    /// Saves a take as the microphone gave it (its own rate, nothing removed), replacing an earlier one only once the new one is complete.
    public func save(_ samples: [Float], rate: Double, as item: Item) throws {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        guard let format = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: rate, channels: 1, interleaved: false),
              let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(max(1, samples.count))), !samples.isEmpty else { throw ProviderError(message: "nothing was recorded") }
        buffer.frameLength = AVAudioFrameCount(samples.count)
        samples.withUnsafeBufferPointer { buffer.floatChannelData![0].update(from: $0.baseAddress!, count: samples.count) }
        let part = folder.appendingPathComponent("new-" + item.file)
        try? FileManager.default.removeItem(at: part)
        do {   // the file is complete once it's closed, at the end of this block
            let f = try AVAudioFile(forWriting: part, settings: [AVFormatIDKey: kAudioFormatLinearPCM, AVSampleRateKey: rate, AVNumberOfChannelsKey: 1,
                                                                 AVLinearPCMBitDepthKey: 24, AVLinearPCMIsFloatKey: false], commonFormat: .pcmFormatFloat32, interleaved: false)
            try f.write(from: buffer)
        }
        _ = try FileManager.default.replaceItemAt(url(item), withItemAt: part)
    }

    /// Words wrong (changed, missing or extra) out of the words that should be there.
    public static func errors(_ heard: String, for wanted: String) -> (wrong: Int, of: Int) {
        func words(_ s: String) -> [String] {
            s.lowercased().replacingOccurrences(of: "anti-gravity", with: "antigravity").split { !$0.isLetter && !$0.isNumber && $0 != "'" }.map(String.init)
        }
        let a = words(wanted), b = words(heard)
        var row = Array(0...b.count)
        for i in 0..<a.count {
            var diagonal = row[0]; row[0] = i + 1
            for j in 0..<b.count {
                let up = row[j + 1]
                row[j + 1] = min(up + 1, row[j] + 1, diagonal + (a[i] == b[j] ? 0 : 1)); diagonal = up
            }
        }
        return (row[b.count], a.count)
    }
}

/// The microphone as it is, for `VoiceSet`. Keeps the last half second, so a take has the start of the first word.
public final class TakeRecorder: @unchecked Sendable {
    private var engine = AVAudioEngine()
    private let lock = NSLock()
    private var samples: [Float] = [], taking = false, rate = 48000.0, received = 0, peak: Float = 0
    private var changes: NSObjectProtocol?
    public var onLevel: (@Sendable (Float) -> Void)?
    public init() {}
    deinit { stop() }

    public func start() throws {
        guard AVCaptureDevice.default(for: .audio) != nil else { throw ProviderError(message: "No microphone found.") }
        engine = AVAudioEngine()   // new each time, like `Listener.open`
        let input = engine.inputNode, format = input.outputFormat(forBus: 0)
        guard format.sampleRate > 0, format.channelCount > 0 else { throw ProviderError(message: "The microphone isn't available.") }
        lock.withLock { rate = format.sampleRate; if !taking { samples = [] } }
        let raised = CatchException {
            input.installTap(onBus: 0, bufferSize: 2048, format: format) { [weak self] b, _ in
                guard let ch = b.floatChannelData?[0] else { return }
                self?.add(Array(UnsafeBufferPointer(start: ch, count: Int(b.frameLength))))
            }
        }
        guard raised == nil else { throw ProviderError(message: "The microphone isn't available.") }
        engine.prepare()
        do { try engine.start() } catch { input.removeTap(onBus: 0); throw error }
        if changes == nil {   // AirPods put in, another microphone chosen
            changes = NotificationCenter.default.addObserver(forName: .AVAudioEngineConfigurationChange, object: engine, queue: .main) { [weak self] _ in
                guard let self else { return }
                self.stop()   // also lets go of this observer: it's tied to the old engine
                _ = self.lock.withLock { self.taking = false; self.samples = [] }
                try? self.start()
            }
        }
    }

    public func stop() {
        if let changes { NotificationCenter.default.removeObserver(changes) }; changes = nil
        if engine.isRunning { engine.inputNode.removeTap(onBus: 0); engine.stop() }
    }

    /// Audio from the microphone, or from a file in tests.
    public func add(_ x: [Float]) {
        lock.withLock { received += x.count; peak = max(peak, x.map(abs).max() ?? 0); samples += x; if !taking { samples = Array(samples.suffix(Int(rate / 2))) } }
        onLevel?(sqrt(x.reduce(0) { $0 + $1 * $1 } / Float(max(1, x.count))))
    }

    /// What has come in since it was made: how many samples, their rate and the loudest.
    public var input: (samples: Int, rate: Double, peak: Float) { lock.withLock { (received, rate, peak) } }

    public func begin() { lock.withLock { taking = true } }
    /// The take, and its rate.
    public func end() -> ([Float], Double) { lock.withLock { defer { taking = false; samples = [] }; return (samples, rate) } }
    public var isTaking: Bool { lock.withLock { taking } }
}
