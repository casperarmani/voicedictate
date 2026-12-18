import FluidAudio
import Foundation

/// Serializes Core ML Parakeet inference so two utterances can never collide inside FluidAudio's
/// single `AsrManager` instance (which previously caused occasional freezes / queued backlog).
private actor SerialAsrRunner {
    private var asr: AsrManager?
    private var decoderLayers = 0

    func setModel(_ asr: AsrManager, decoderLayers: Int) {
        self.asr = asr
        self.decoderLayers = decoderLayers
    }

    func transcribe(_ samples: [Float]) async throws -> String {
        guard let asr else {
            throw NSError(domain: "VoiceDictate", code: 2,
                          userInfo: [NSLocalizedDescriptionKey: "Speech model not loaded"])
        }
        // Very short clips (a lone "send") are more reliable with a little trailing silence.
        var audio = samples
        if audio.count < 16000 {
            audio += [Float](repeating: 0, count: 16000 - audio.count)
        }
        var st = TdtDecoderState.make(decoderLayers: decoderLayers)
        return try await asr.transcribe(audio, decoderState: &st).text
    }
}

/// On-device speech-to-text with NVIDIA Parakeet TDT 0.6B v2 (Core ML, Neural Engine) via
/// FluidAudio. One finished utterance in (16 kHz mono floats), text out in ~40 ms.
/// The model (~440 MB) downloads once to ~/Library/Application Support/FluidAudio/Models.
final class LocalTranscriber {
    enum State: Equatable { case idle, loading, ready, failed(String) }

    /// Called on the main queue whenever the state changes.
    var onState: ((State) -> Void)?
    private(set) var state: State = .idle {
        didSet { let s = state; DispatchQueue.main.async { self.onState?(s) } }
    }

    private let runner = SerialAsrRunner()
    private let lock = NSLock()

    var isReady: Bool { lock.withLock { state == .ready } }
    var currentState: State { lock.withLock { state } }
    private var lastAttemptAt = -Double.infinity

    /// Loads the model (downloading it the first time). Safe to call repeatedly.
    func prepare() {
        let shouldLoad: Bool = lock.withLock {
            switch state {
            case .idle: break
            // After a failure (e.g. offline first launch), retry at most every 30 s
            // instead of on every sentence.
            case .failed where now() - lastAttemptAt > 30: break
            default: return false
            }
            state = .loading
            lastAttemptAt = now()
            return true
        }
        guard shouldLoad else { return }
        Task.detached(priority: .userInitiated) { [weak self] in
            guard let self else { return }
            let t0 = now()
            do {
                Log.info("[Local] Loading Parakeet model (downloads ~440 MB the first time)…")
                let models = try await AsrModels.downloadAndLoad(version: .v2)
                let asr = AsrManager(config: .default)
                try await asr.loadModels(models)
                let layers = await asr.decoderLayerCount
                await self.runner.setModel(asr, decoderLayers: layers)
                // Warm-up so the first real sentence isn't slow.
                _ = try? await self.runner.transcribe([Float](repeating: 0, count: 16000))
                self.lock.withLock {
                    self.state = .ready
                }
                Log.info(String(format: "[Local] Parakeet ready in %.1f s", now() - t0))
            } catch {
                Log.error("[Local] Could not load Parakeet: \(error.localizedDescription)")
                self.lock.withLock { self.state = .failed(error.localizedDescription) }
            }
        }
    }

    /// Transcribes one utterance serially with an 8-second safety timeout so CoreML can never
    /// wedge the dictation pipeline.
    func transcribe(_ samples: [Float]) async throws -> String {
        guard isReady else {
            throw NSError(domain: "VoiceDictate", code: 2,
                          userInfo: [NSLocalizedDescriptionKey: "Speech model not loaded"])
        }
        let runner = self.runner
        return try await withThrowingTaskGroup(of: String.self) { group in
            group.addTask {
                try await runner.transcribe(samples)
            }
            group.addTask {
                try await Task.sleep(nanoseconds: 8_000_000_000)
                throw NSError(domain: "VoiceDictate", code: 3,
                              userInfo: [NSLocalizedDescriptionKey: "Parakeet transcription timed out"])
            }
            let first = try await group.next()!
            group.cancelAll()
            return first
        }
    }

    /// Parakeet sometimes starts lowercase or skips the final period; tidy that up so pasted
    /// text looks like OpenAI's output did.
    static func tidy(_ raw: String) -> String {
        var text = raw.split(whereSeparator: { $0.isWhitespace }).joined(separator: " ")
        guard let first = text.first else { return text }
        if first.isLowercase { text = first.uppercased() + text.dropFirst() }
        if let last = text.last, last.isLetter || last.isNumber { text += "." }
        return text
    }
}
