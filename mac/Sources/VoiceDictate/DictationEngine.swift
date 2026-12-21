import Foundation

enum EngineStatus: Equatable {
    case stopped
    case connecting
    case loadingModel
    case listening
    case reconnecting(String)
    case error(String)
}

/// Always-on dictation pipeline:
///   mic (16 kHz) -> Silero VAD endpointer -> transcription -> ordered transcripts.
///
/// Transcription runs either on this Mac (Parakeet via FluidAudio, the default) or on
/// OpenAI Realtime (manual commit). For OpenAI, only speech (plus a short pre-roll) is sent, and each utterance's audio is kept
/// until its transcript arrives, so if the socket drops or rotates, unfinished utterances
/// are replayed into the next session instead of being lost.
///
/// Everything below runs on `queue`.
final class DictationEngine {
    // Reliability tuning (carried over from the Python version).
    static let sessionRecycleSec = 20.0 * 60    // rotate at this age when idle
    static let sessionMaxAgeSec = 28.0 * 60     // rotate even when busy (replay makes it lossless)
    static let idleQuietSec = 2.0
    static let configureTimeoutSec = 15.0
    static let staleTranscriptSec = 10.0        // give up on an utterance with no transcript
    static let staleReplaySec = 20.0            // don't replay speech older than this after an outage
    static let maxUtteranceSec = 28.0           // cap utterance length so noisy rooms can never freeze VAD
    static let silentStuckRMSThreshold: Float = 0.004  // ~-48 dB room silence floor for wedged-VAD detection
    static let silentStuckMaxScore: Float = 0.75       // wedged Silero LSTM sticks at ~0.51
    static let silentStuckMaxChunks = 78               // ~2.5 s at 32 ms/chunk
    static let stopFlushFreshnessSec = 1.8      // only commit in-progress speech on pause if recently active
    static let backoffInitial = 0.5
    static let backoffMax = 8.0                 // stays well inside staleReplaySec
    static let pausedDisconnectSec = 120.0      // drop the idle socket this long after pausing

    let queue = DispatchQueue(label: "vd.engine", qos: .userInteractive)

    // Callbacks are delivered on the main queue.
    var onStatus: ((EngineStatus) -> Void)?
    var onTranscript: ((String, Double?) -> Void)?   // text, ms from end of speech to text
    var onSpeaking: ((Bool) -> Void)?
    var onVerifiedSpeaking: ((Bool) -> Void)?         // fires ONLY once CAM++ confirms it's your voice (or raw VAD if Voice Lock off)
    var onSpeakerRejected: ((Float, Float) -> Void)? // score, threshold
    var onEnrollProgress: ((Int, Int, Bool) -> Void)? // collected, target, done
    var onMicInfo: ((ActiveMicInfo) -> Void)?

    private var enrollingSamplesRemaining = 0
    private var enrollingTarget = 3
    private var enrollingCollected = 0
    private var earlyVerifyStage = 0
    private var currentUtteranceVerified = false

    private var settings: DictationSettings
    private var apiKey: String
    private let vad: VoiceActivityDetector
    private let resampler = Resampler()
    private let capture = AudioCapture()
    let local = LocalTranscriber()
    let speaker = SpeakerVerifier()
    private var useLocal: Bool { settings.engine == "local" }
    private var captureEnabled = true

    // Endpointer state
    private var listening = false
    private var residual: [Float] = []
    private var preroll: [(pcm: Data, raw: [Float])] = []
    private var inSpeech = false
    private var speechChunks = 0
    private var silenceChunks = 0
    private var silentStuckChunks = 0
    private var loudSpeechChunks = 0
    private var lastSpeechAt = 0.0
    private var stoppedAt = 0.0

    // Self-healing: restart the mic if it goes quiet, and report if the engine queue hangs.
    static let audioStallSec = 3.0              // no samples at all for this long -> restart mic
    static let iphoneStartupStallSec = 6.0      // Continuity wireless handshake grace before falling back
    static let engineStallSec = 5.0             // engine queue unresponsive this long -> log it
    private var requestedMicSource: MicSource = .standard
    private var receivedAudioInCurrentCapture = false
    private var lastAudioAt = 0.0
    private var lastBadAudioWarn = -Double.infinity
    private var lastClipAudioWarn = -Double.infinity
    private let beatLock = NSLock()
    private var lastBeat = now()                // updated by tick(); guarded by beatLock
    private var watchdog: DispatchSourceTimer?

    // Diagnostics: every 30 s, log how loud the mic was and the highest speech score, so a
    // "stopped hearing me" moment shows whether the mic was too quiet or the detector missed it.
    static let levelLogSec = 30.0
    private var winSumSq = 0.0
    private var winSamples = 0
    private var winPeak: Float = 0
    private var winMaxScore: Float = 0
    private var winSpeech = 0
    private var lastLevelLog = now()

    // Utterances
    private final class Utterance {
        let seq: Int
        let micSource: MicSource
        var audio = Data()              // 24 kHz PCM16, for OpenAI (and replay)
        var samples: [Float] = []       // 16 kHz float (with pre-roll + tail), for Parakeet STT
        var voicedSamples: [Float] = [] // 16 kHz pure VAD-voiced speech (stripped of pre-roll/tail silence), for CAM++
        var speechMs: Int = 0
        var lastAudioAt = now()
        var committedAt: Double?
        var speechEndAt: Double?
        var itemId: String?
        var commitEventId: String?
        var transcript: String?
        var failed = false
        init(seq: Int, micSource: MicSource) {
            self.seq = seq
            self.micSource = micSource
        }
    }
    private var nextSeq = 1
    private var current: Utterance?
    private var pending: [Utterance] = []       // committed, in order, waiting for transcripts
    private var awaitingAck: [Utterance] = []   // commits sent on this session, oldest first

    // Session state
    private var conn: RealtimeConnection?
    private var connReady = false
    private var sessionStartedAt = 0.0
    private var generation = 0
    private var backoff = DictationEngine.backoffInitial
    private var reconnectScheduled = false
    private var fatal = false
    private var configError: String?            // OpenAI rejected our session settings
    private var reconnectToken = 0
    private var restartPending = false
    private var timer: DispatchSourceTimer?
    private var lastStatus: EngineStatus = .stopped

    init(apiKey: String, settings: DictationSettings, vad: VoiceActivityDetector) {
        self.apiKey = apiKey
        self.settings = settings
        self.vad = vad
        capture.onSamples = { [weak self] samples, rate in
            self?.queue.async { self?.ingest(samples, rate: rate) }
        }
        capture.onConfigurationChange = { [weak self] in
            self?.queue.async { self?.restartCapture(reason: "device change") }
        }
        local.onState = { [weak self] _ in
            self?.queue.async {
                guard let self else { return }
                self.drainLocalQueue()
                self.refreshStatus()
            }
        }
        let t = DispatchSource.makeTimerSource(queue: queue)
        t.schedule(deadline: .now() + 0.5, repeating: 0.5)
        t.setEventHandler { [weak self] in self?.tick() }
        t.resume()
        timer = t

        // Runs off the engine queue, so it still fires if that queue is stuck.
        let w = DispatchSource.makeTimerSource(queue: .global(qos: .utility))
        var stallReported = false
        w.schedule(deadline: .now() + 2, repeating: 2)
        w.setEventHandler { [weak self] in
            guard let self else { return }
            let age = self.beatLock.withLock { now() - self.lastBeat }
            if age > Self.engineStallSec && !stallReported {
                stallReported = true
                Log.warn("[Engine] Audio processing has been stuck for \(Int(age)) s")
            } else if age < 2 && stallReported {
                stallReported = false
                Log.info("[Engine] Audio processing recovered")
            }
        }
        w.resume()
        watchdog = w
    }

    /// For tests: feed audio yourself instead of using the microphone.
    func disableMicrophone() { queue.sync { captureEnabled = false } }

    /// For tests: inspect endpointer state synchronously after `feed(_:rate:)`.
    var debugInSpeech: Bool { queue.sync { inSpeech } }
    var debugPendingCount: Int { queue.sync { pending.count } }
    func flushQueueForTesting() { queue.sync {} }

    // MARK: - Public controls (thread-safe)

    func start(micSource: MicSource = .standard) { queue.async { self.startLocked(micSource: micSource) } }
    func switchMic(to source: MicSource) { queue.async { self.switchMicLocked(to: source) } }
    func stop() { queue.async { self.stopLocked() } }

    func beginVoiceEnrollment(targetSamples: Int = 3) {
        queue.async {
            self.enrollingTarget = max(1, targetSamples)
            self.enrollingCollected = 0
            self.enrollingSamplesRemaining = self.enrollingTarget
            self.speaker.prepare()
            Log.info("[VoiceLock] Started Mac voice enrollment (\(self.enrollingTarget) sentences)")
            self.main { self.onEnrollProgress?(0, self.enrollingTarget, false) }
        }
    }

    func cancelVoiceEnrollment() {
        queue.async {
            guard self.enrollingSamplesRemaining > 0 else { return }
            self.enrollingSamplesRemaining = 0
            self.enrollingCollected = 0
            self.main { self.onEnrollProgress?(0, self.enrollingTarget, false) }
        }
    }

    func update(settings new: DictationSettings, apiKey key: String) {
        queue.async {
            let old = self.settings
            let keyChanged = key != self.apiKey
            self.settings = new
            self.apiKey = key
            if keyChanged { self.fatal = false }
            if new.sessionDiffers(from: old) || keyChanged { self.configError = nil }
            if new.preferBuiltInMic != old.preferBuiltInMic && !self.capture.activeMicInfo.isIPhone {
                self.restartCapture(reason: "mic setting changed")
            }
            if new.engine != old.engine {
                Log.info("Transcription engine: \(new.engine == "local" ? "on this Mac (Parakeet)" : "OpenAI")")
                if self.useLocal {
                    self.dropSession()
                    self.reconnectToken += 1
                    self.reconnectScheduled = false
                    if self.listening || !self.pending.isEmpty { self.local.prepare() }
                    self.drainLocalQueue()
                } else {
                    self.fatal = false  // retry the key once; a rejection shows again if it's still bad
                    if self.wantsConnection { self.ensureConnected() }
                }
                self.refreshStatus()
                return
            }
            if self.useLocal { self.refreshStatus(); return }
            if (new.sessionDiffers(from: old) || keyChanged), self.conn != nil {
                Log.info("[Realtime] Settings changed; opening a new session")
                self.rotate(reason: "settings changed")
            } else if self.listening {
                self.ensureConnected()
                self.refreshStatus()
            }
        }
    }

    /// Mac woke from sleep: the socket is almost certainly dead; replace it now.
    func handleWake() {
        queue.async {
            guard self.conn != nil || self.listening else { return }
            if self.useLocal {
                if self.listening { self.restartCapture(reason: "wake from sleep") }
                return
            }
            Log.info("[Realtime] Mac woke from sleep; reconnecting")
            self.backoff = Self.backoffInitial
            self.rotate(reason: "wake from sleep")
            if self.listening { self.restartCapture(reason: "wake from sleep") }
        }
    }

    /// For tests: push audio at any sample rate.
    func feed(_ samples: [Float], rate: Double) { queue.async { self.ingest(samples, rate: rate) } }

    // MARK: - Start / stop

    private func startLocked(micSource: MicSource = .standard) {
        guard !listening else { return }
        listening = true
        requestedMicSource = micSource
        receivedAudioInCurrentCapture = false
        fatal = false
        residual.removeAll()
        preroll.removeAll()
        silentStuckChunks = 0
        loudSpeechChunks = 0
        resampler.reset()
        vad.reset()   // a bad state in the speech detector must not survive pause/resume
        // Drop any stale pre-pause pending utterances so toggling off->on NEVER pastes old text.
        let t = now()
        let dropped = pending.filter { $0.transcript == nil && t - $0.lastAudioAt > 4.0 }.count
        if dropped > 0 {
            pending.removeAll { $0.transcript == nil && t - $0.lastAudioAt > 4.0 }
            Log.info("[Engine] Cleared \(dropped) stale pre-pause utterance(s) on resume")
        }
        lastAudioAt = now()
        speaker.prepare()
        if captureEnabled {
            do {
                try capture.start(source: micSource, preferBuiltIn: settings.preferBuiltInMic)
                let info = capture.activeMicInfo
                main { self.onMicInfo?(info) }
            } catch {
                Log.error("[Audio] Could not start microphone: \(error.localizedDescription)")
                listening = false
                setStatus(.error("Microphone unavailable: \(error.localizedDescription)"))
                return
            }
        }
        if useLocal {
            Log.info("Listening (on this Mac: Parakeet, mic \(capture.activeMicInfo.actual.label), silence \(settings.silenceMs) ms)")
            local.prepare()
        } else {
            Log.info("Listening (OpenAI \(settings.model), mic \(capture.activeMicInfo.actual.label), delay \(settings.delay), silence \(settings.silenceMs) ms)")
        }
        ensureConnected()
        refreshStatus()
    }

    private func switchMicLocked(to source: MicSource) {
        if !listening {
            startLocked(micSource: source)
            return
        }
        requestedMicSource = source
        if captureEnabled && capture.isRunning && capture.activeMicInfo.actual == source && capture.activeMicInfo.requested == source {
            let info = capture.activeMicInfo
            main { self.onMicInfo?(info) }
            return
        }
        restartCapture(reason: "mic switched to \(source.label)")
    }

    private func stopLocked() {
        guard listening else { return }
        listening = false
        restartPending = false
        micError = nil
        stoppedAt = now()
        capture.stop()
        if inSpeech {
            let freshSpeech = (now() - lastSpeechAt) <= Self.stopFlushFreshnessSec
            if freshSpeech {
                endUtterance()
            } else {
                // Discard stale stuck buffer instead of pasting ancient noise on toggle-off
                discardCurrentUtterance(logMessage: "[VAD] Discarded stale speech buffer on pause")
            }
        }
        Log.info("Paused listening")
        refreshStatus()
    }

    private func restartCapture(reason: String, isRetry: Bool = false, fallbackIPhoneToStandard: Bool = false) {
        guard listening, captureEnabled else { return }
        if restartPending && !isRetry { return }  // a retry chain is already running
        restartPending = false
        Log.info("[Audio] Restarting microphone (\(reason))")
        if inSpeech { endUtterance() }
        residual.removeAll()
        preroll.removeAll()
        silentStuckChunks = 0
        loudSpeechChunks = 0
        resampler.reset()
        vad.reset()
        receivedAudioInCurrentCapture = false
        lastAudioAt = now()
        let wasBuiltIn = capture.isBuiltIn
        do {
            if fallbackIPhoneToStandard {
                try capture.startFallbackToStandard(preferBuiltIn: settings.preferBuiltInMic)
            } else {
                try capture.start(source: requestedMicSource, preferBuiltIn: settings.preferBuiltInMic)
            }
            micError = nil
            let info = capture.activeMicInfo
            main { self.onMicInfo?(info) }
            refreshStatus()
            // Noise reduction "auto" depends on the mic type; re-apply it if that changed.
            if settings.noiseReduction == "auto", capture.isBuiltIn != wasBuiltIn, conn != nil {
                rotate(reason: "input device changed")
            }
        } catch {
            Log.error("[Audio] Restart failed: \(error.localizedDescription); retrying in 2s")
            micError = "Microphone unavailable: \(error.localizedDescription)"
            refreshStatus()
            restartPending = true
            queue.asyncAfter(deadline: .now() + 2) { [weak self] in
                self?.restartCapture(reason: "retry", isRetry: true)
            }
        }
    }

    private var micError: String?

    // MARK: - Audio -> VAD -> utterances

    private func ingest(_ samples: [Float], rate: Double) {
        guard listening, !samples.isEmpty else { return }
        receivedAudioInCurrentCapture = true
        lastAudioAt = now()

        var hadNonFinite = false
        var maxAbs: Float = 0
        var sanitized = [Float](repeating: 0, count: samples.count)
        for i in 0..<samples.count {
            let v = samples[i]
            if !v.isFinite {
                hadNonFinite = true
                sanitized[i] = 0
            } else {
                let a = abs(v)
                if a > maxAbs { maxAbs = a }
                sanitized[i] = min(1.0, max(-1.0, v))
            }
        }
        if hadNonFinite && now() - lastBadAudioWarn > 10 {
            lastBadAudioWarn = now()
            Log.warn("[Audio] Microphone sent invalid samples; replacing them with silence")
        }
        if maxAbs > 2.0 && now() - lastClipAudioWarn > 10 {
            lastClipAudioWarn = now()
            let peakDb = 20.0 * log10(Double(maxAbs))
            Log.warn(String(format: "[Audio] Clamped extreme microphone spike (peak %.0f dB) to [-1, 1]", peakDb))
        }

        // FIR resamplers can overshoot 1.0 even on clamped input; sanitize & clamp 16 kHz output too.
        var resampled = resampler.to16k(sanitized, rate: rate)
        for i in 0..<resampled.count {
            resampled[i] = SileroVAD.sanitizeSample(resampled[i])
        }
        residual += resampled
        let n = SileroVAD.chunkSamples
        var offset = 0
        while residual.count - offset >= n {
            processChunk(residual[offset..<offset + n])
            offset += n
        }
        residual.removeFirst(offset)
    }

    private func processChunk(_ chunk: ArraySlice<Float>) {
        let p = vad.process(chunk)
        guard p.isFinite else {
            // Once the detector's memory holds NaN it reports "no speech" forever.
            Log.warn("[VAD] Invalid speech score (\(p)); resetting the speech detector")
            vad.reset()
            silentStuckChunks = 0
            loudSpeechChunks = 0
            if inSpeech { endUtterance() }
            return
        }
        var chunkSumSq = 0.0
        for v in chunk {
            let d = Double(v)
            chunkSumSq += d * d
            winPeak = max(winPeak, abs(v))
        }
        winSumSq += chunkSumSq
        winSamples += chunk.count
        winMaxScore = max(winMaxScore, p)
        let chunkRMS = Float((chunkSumSq / Double(chunk.count)).squareRoot())
        let pcm = Self.pcm24k(chunk)
        let chunkMs = 32
        if !inSpeech {
            silentStuckChunks = 0
            loudSpeechChunks = 0
            preroll.append((pcm, Array(chunk)))
            let maxPre = max(1, settings.prefixMs / chunkMs)
            if preroll.count > maxPre { preroll.removeFirst(preroll.count - maxPre) }
            if p >= settings.vadThreshold {
                inSpeech = true
                speechChunks = 1
                silenceChunks = 0
                if chunkRMS < Self.silentStuckRMSThreshold && p < Self.silentStuckMaxScore {
                    silentStuckChunks = 1
                    loudSpeechChunks = 0
                } else {
                    silentStuckChunks = 0
                    loudSpeechChunks = chunkRMS >= Self.silentStuckRMSThreshold ? 1 : 0
                }
                currentUtteranceVerified = false
                earlyVerifyStage = 0
                let u = Utterance(seq: nextSeq, micSource: capture.activeMicInfo.actual)
                nextSeq += 1
                current = u
                // Keep only 1 lead-in chunk (32 ms) + the onset chunk for CAM++ so 500 ms of
                // pre-roll silence/music never dilutes Kaldi Fbank CMVN on short utterances.
                u.voicedSamples = SpeakerVerifier.voicedLeadIn(from: preroll.map(\.raw), maxLeadInChunks: 1)
                for d in preroll { appendAudio(d.pcm, raw: d.raw) }
                preroll.removeAll()
                lastSpeechAt = now()
                connectNowIfWaiting()
                winSpeech += 1
                Log.debug("[VAD] Speech started")
                main { self.onSpeaking?(true) }
                if !settings.voiceLock {
                    currentUtteranceVerified = true
                    main { self.onVerifiedSpeaking?(true) }
                }
            }
            return
        }

        appendAudio(pcm, raw: Array(chunk))
        // Hysteresis as in Silero's reference: stay in speech until p drops 0.15 below threshold.
        if p >= settings.vadThreshold - 0.15 {
            silenceChunks = 0
            speechChunks += 1
            if chunkRMS < Self.silentStuckRMSThreshold && p < Self.silentStuckMaxScore {
                silentStuckChunks += 1
            } else {
                silentStuckChunks = 0
                if chunkRMS >= Self.silentStuckRMSThreshold {
                    loudSpeechChunks += 1
                }
                lastSpeechAt = now()
            }
            current?.voicedSamples.append(contentsOf: chunk)
            // Pure-speech mid-utterance CAM++ probes (using `voicedSamples`, already stripped of
            // 500 ms pre-roll & pauses). Stage 1 at 448 ms (14 chunks), Stage 2 at 896 ms (28 chunks).
            if settings.voiceLock,
               !currentUtteranceVerified,
               let u = current,
               (speechChunks == 14 && earlyVerifyStage < 1) || (speechChunks == 28 && earlyVerifyStage < 2) {
                let stage = speechChunks == 14 ? 1 : 2
                earlyVerifyStage = stage
                let seq = u.seq
                let micSource = u.micSource
                let probeSamples = u.voicedSamples
                let customThresh = settings.customVoiceLockThreshold
                Task.detached(priority: .userInitiated) { [weak self] in
                    guard let self else { return }
                    let res = await self.speaker.verifyEarlyProbe(
                        probeSamples,
                        stage: stage,
                        micSource: micSource,
                        customThreshold: customThresh
                    )
                    self.queue.async {
                        guard self.inSpeech, self.current?.seq == seq, !self.currentUtteranceVerified, res.accepted else { return }
                        self.currentUtteranceVerified = true
                        self.main { self.onVerifiedSpeaking?(true) }
                    }
                }
            }
        } else {
            silenceChunks += 1
            silentStuckChunks = 0
        }

        if silentStuckChunks >= Self.silentStuckMaxChunks {
            let hadRealSpeech = loudSpeechChunks > 0 && loudSpeechChunks * chunkMs >= settings.minSpeechMs
            Log.warn(String(format: "[VAD] Speech detector stuck during silence (p=%.2f, rms=%.5f for %.1fs); resetting VAD",
                            p, chunkRMS, Double(silentStuckChunks * chunkMs) / 1000.0))
            vad.reset()
            if hadRealSpeech {
                endUtterance()
            } else {
                discardCurrentUtterance()
            }
        } else if silenceChunks * chunkMs >= settings.silenceMs {
            endUtterance()
        } else if let u = current, u.samples.count >= Int(Self.maxUtteranceSec * 16000) {
            Log.info("[VAD] Reached \(Int(Self.maxUtteranceSec))s utterance cap; splitting cleanly")
            endUtterance()
            vad.reset()
        }
    }

    private func discardCurrentUtterance(logMessage: String? = nil) {
        if let logMessage { Log.info(logMessage) }
        let wasVerified = currentUtteranceVerified
        currentUtteranceVerified = false
        earlyVerifyStage = 0
        inSpeech = false
        current = nil
        speechChunks = 0
        silenceChunks = 0
        silentStuckChunks = 0
        loudSpeechChunks = 0
        if connReady && !useLocal { conn?.send(["type": "input_audio_buffer.clear"]) }
        main {
            self.onSpeaking?(false)
            if wasVerified { self.onVerifiedSpeaking?(false) }
        }
    }

    /// Speech ended (or capture stopped): commit or discard the current utterance.
    private func endUtterance() {
        guard let u = current else {
            inSpeech = false
            silentStuckChunks = 0
            loudSpeechChunks = 0
            return
        }
        let wasVerified = currentUtteranceVerified
        currentUtteranceVerified = false
        earlyVerifyStage = 0
        inSpeech = false
        current = nil
        let speechMs = speechChunks * 32
        u.speechMs = speechMs
        speechChunks = 0
        silenceChunks = 0
        silentStuckChunks = 0
        loudSpeechChunks = 0
        main {
            self.onSpeaking?(false)
            if wasVerified { self.onVerifiedSpeaking?(false) }
        }
        if speechMs < settings.minSpeechMs {
            Log.debug("[VAD] Ignored \(speechMs) ms blip")
            if connReady && !useLocal { conn?.send(["type": "input_audio_buffer.clear"]) }
            return
        }
        u.speechEndAt = lastSpeechAt
        u.committedAt = now()
        pending.append(u)
        Log.debug("[VAD] Speech ended (\(speechMs) ms); committing #\(u.seq)")
        if useLocal { transcribeLocally(u) }
        else if connReady { sendCommit(u) } else { connectNowIfWaiting() }
    }

    private func appendAudio(_ pcm: Data, raw: [Float]) {
        guard let u = current else { return }
        u.audio.append(pcm)
        u.samples += raw
        u.lastAudioAt = now()
        if useLocal { return }
        if connReady { sendAppend(pcm) }
        else { ensureConnected() }
    }

    // MARK: - Local transcription

    private var localInFlight = Set<Int>()

    /// Runs Parakeet and WeSpeaker CAM++ Voice Lock IN PARALLEL on a finished utterance
    /// (CAM++ takes ~10 ms while Parakeet takes ~40-100 ms -> 0 ms added latency).
    private func transcribeLocally(_ u: Utterance) {
        guard local.isReady else { local.prepare(); return }
        guard !localInFlight.contains(u.seq) else { return }
        localInFlight.insert(u.seq)
        let samples = u.samples
        let voiceSamples = u.voicedSamples.isEmpty ? u.samples : u.voicedSamples
        let speechMs = u.speechMs
        let micSource = u.micSource
        let voiceLockEnabled = settings.voiceLock
        let customVoiceThreshold = settings.customVoiceLockThreshold
        let isEnrolling = enrollingSamplesRemaining > 0

        // During Mac voice enrollment, capture sample into shared voiceprint.json instead of pasting
        if isEnrolling {
            let enrollSource = micSource == .iphone ? "voicedictate-iphone" : "voicedictate-mac"
            Task.detached(priority: .userInitiated) { [weak self] in
                guard let self else { return }
                let status = speechMs >= 450
                    ? await self.speaker.addEnrollmentSample(voiceSamples, source: enrollSource)
                    : nil
                self.queue.async {
                    self.localInFlight.remove(u.seq)
                    u.transcript = ""
                    if status != nil && self.enrollingSamplesRemaining > 0 {
                        self.enrollingCollected += 1
                        self.enrollingSamplesRemaining -= 1
                        let done = self.enrollingSamplesRemaining == 0
                        let collected = self.enrollingCollected
                        let target = self.enrollingTarget
                        Log.info("[VoiceLock] Enrolled \(enrollSource) sample \(collected)/\(target)")
                        self.main { self.onEnrollProgress?(collected, target, done) }
                    }
                    self.flush()
                }
            }
            return
        }

        Task.detached(priority: .userInitiated) { [weak self] in
            guard let self else { return }
            async let transcriptTask: Result<String, Error> = {
                do { return .success(try await self.local.transcribe(samples)) }
                catch { return .failure(error) }
            }()
            async let verifyTask: SpeakerVerifier.VerifyResult? = voiceLockEnabled
                ? await self.speaker.verify(
                    voiceSamples,
                    speechMs: speechMs,
                    micSource: micSource,
                    customThreshold: customVoiceThreshold
                )
                : nil

            let result = await transcriptTask
            let verify = await verifyTask

            self.queue.async {
                self.localInFlight.remove(u.seq)
                switch result {
                case .success(let text):
                    let tidy = LocalTranscriber.tidy(text)
                    if let v = verify, !v.accepted {
                        Log.info(String(format: "[VoiceLock] Rejected other voice (score=%.3f < %.2f, %d ms, mic=%@): \"%@\"",
                                        v.score, v.threshold, speechMs, micSource.label, String(tidy.prefix(64))))
                        u.transcript = ""
                        self.main { self.onSpeakerRejected?(v.score, v.threshold) }
                    } else {
                        if let v = verify, v.enrolled && v.modelReady {
                            Log.debug(String(format: "[VoiceLock] Accepted (score=%.3f >= %.2f, %d ms, mic=%@)",
                                             v.score, v.threshold, speechMs, micSource.label))
                        }
                        u.transcript = tidy
                    }
                case .failure(let error):
                    Log.warn("[Local] Transcription failed: \(error.localizedDescription)")
                    u.failed = true
                }
                self.flush()
            }
        }
    }

    private func drainLocalQueue() {
        guard useLocal, local.isReady else { return }
        // Speech captured while the model was loading (e.g. first-time download) is only
        // worth pasting if it's recent.
        let t = now()
        let before = pending.count
        pending.removeAll { $0.transcript == nil && !$0.failed && !localInFlight.contains($0.seq)
            && t - $0.lastAudioAt > Self.staleReplaySec }
        if pending.count < before { Log.warn("[Local] Dropped \(before - pending.count) old utterance(s) spoken while the model loaded") }
        for u in pending where u.transcript == nil && !u.failed { transcribeLocally(u) }
    }

    private func sendAppend(_ pcm: Data) {
        conn?.send(["type": "input_audio_buffer.append", "audio": pcm.base64EncodedString()])
    }

    private func sendCommit(_ u: Utterance) {
        let id = "commit_\(generation)_\(u.seq)"
        u.commitEventId = id
        u.itemId = nil
        awaitingAck.append(u)
        conn?.send(["type": "input_audio_buffer.commit", "event_id": id])
    }

    /// 16 kHz float -> 24 kHz PCM16 little-endian (linear interpolation, as before).
    static func pcm24k(_ x: ArraySlice<Float>) -> Data {
        let src = Array(x)
        let n = src.count
        let m = n * 3 / 2
        var out = [Int16](repeating: 0, count: m)
        for k in 0..<m {
            let pos = Float(k) * Float(n - 1) / Float(m - 1)
            let i = Int(pos)
            let f = pos - Float(i)
            let a = src[i]
            let b = i + 1 < n ? src[i + 1] : a
            let v = max(-1, min(1, a + (b - a) * f))
            out[k] = Int16(v * 32767)
        }
        return out.withUnsafeBufferPointer { Data(buffer: $0) }
    }

    // MARK: - Session lifecycle

    private var wantsConnection: Bool {
        !useLocal && (listening || current != nil || !pending.isEmpty)
    }

    private func ensureConnected() {
        guard !useLocal, conn == nil, !reconnectScheduled, !fatal, configError == nil, !apiKey.isEmpty else { return }
        connect()
    }

    /// Someone is talking while we wait out a reconnect backoff: try again right away
    /// so their speech isn't held long enough to go stale.
    private func connectNowIfWaiting() {
        if conn == nil && reconnectScheduled {
            reconnectToken += 1
            reconnectScheduled = false
            backoff = Self.backoffInitial
        }
        ensureConnected()
    }

    /// Forget the current socket and everything tied to it. Pending utterances stay
    /// and are replayed into the next session.
    private func dropSession() {
        conn?.close()
        conn = nil
        connReady = false
        awaitingAck.removeAll()
        for u in pending { u.itemId = nil }
    }

    private func connect() {
        generation += 1
        let c = RealtimeConnection(apiKey: apiKey, queue: queue, generation: generation)
        c.onEvent = { [weak self, weak c] ev in
            guard let self, let c, c === self.conn else { return }
            self.handle(ev)
        }
        c.onClose = { [weak self, weak c] reason, fatal in
            guard let self, let c, c === self.conn else { return }
            self.connectionLost(reason: reason, fatal: fatal)
        }
        conn = c
        connReady = false
        refreshStatus()
        c.open(sessionConfig: sessionConfig())
    }

    private func sessionConfig() -> [String: Any] {
        let s = settings
        let newStyle = s.model == "gpt-live-transcribe" || s.model == "gpt-transcribe"
        var tr: [String: Any] = ["model": s.model]
        if let lang = s.languageCode {
            if newStyle { tr["languages"] = [lang] } else { tr["language"] = lang }
        }
        let prompt = s.prompt.trimmingCharacters(in: .whitespacesAndNewlines)
        if !prompt.isEmpty { tr["prompt"] = String(prompt.prefix(1000)) }
        if s.model == "gpt-live-transcribe", !s.delay.isEmpty { tr["delay"] = s.delay }
        var input: [String: Any] = [
            "format": ["type": "audio/pcm", "rate": 24000],
            "transcription": tr,
            "turn_detection": NSNull(),   // our own VAD decides when an utterance ends
        ]
        var nr = s.noiseReduction
        if nr == "auto" { nr = capture.isBuiltIn || !captureEnabled ? "far_field" : "near_field" }
        if nr != "off" { input["noise_reduction"] = ["type": nr] }
        return ["type": "transcription", "audio": ["input": input]]
    }

    private func sessionReady() {
        connReady = true
        sessionStartedAt = now()
        Log.info("[Realtime] Session #\(generation) ready")
        replayUnfinished()
        refreshStatus()
    }

    /// Re-send utterances the previous session never transcribed, in order.
    private func replayUnfinished() {
        let t = now()
        var dropped = 0
        pending.removeAll { u in
            let stale = u.transcript == nil && !u.failed && t - u.lastAudioAt > Self.staleReplaySec
            if stale { dropped += 1 }
            return stale
        }
        if dropped > 0 { Log.warn("[Realtime] Dropped \(dropped) utterance(s) older than \(Int(Self.staleReplaySec))s after the outage") }
        var replayed = 0
        for u in pending where u.transcript == nil && !u.failed {
            sendAudioInPieces(u.audio)
            sendCommit(u)
            replayed += 1
        }
        if let u = current {
            sendAudioInPieces(u.audio)
            replayed += 1
        }
        if replayed > 0 { Log.info("[Realtime] Replayed \(replayed) unfinished utterance(s) into the new session") }
        flush()
    }

    private func sendAudioInPieces(_ audio: Data) {
        let piece = 48_000  // 1 s of 24 kHz PCM16
        var i = 0
        while i < audio.count {
            sendAppend(audio.subdata(in: i..<min(i + piece, audio.count)))
            i += piece
        }
    }

    private func connectionLost(reason: String, fatal isFatal: Bool) {
        let wasReady = connReady
        dropSession()
        if isFatal {
            fatal = true
            Log.error("[Realtime] OpenAI rejected the API key: \(reason)")
            setStatus(.error("OpenAI rejected the API key. Check it in Settings."))
            return
        }
        Log.warn("[Realtime] Connection lost: \(reason)")
        // Only a session that actually worked for a while resets the backoff.
        if wasReady && t(sessionStartedAt) > 60 { backoff = Self.backoffInitial }
        scheduleReconnect(after: backoff)
        backoff = min(backoff * 2, Self.backoffMax)
        refreshStatus(reason: reason)
    }

    private func t(_ since: Double) -> Double { now() - since }

    private func scheduleReconnect(after delay: Double) {
        guard !reconnectScheduled else { return }
        reconnectScheduled = true
        let token = reconnectToken
        queue.asyncAfter(deadline: .now() + delay) { [weak self] in
            guard let self, token == self.reconnectToken else { return }
            self.reconnectScheduled = false
            if self.conn == nil && self.wantsConnection && !self.fatal && self.configError == nil { self.connect() }
            else { self.refreshStatus() }
        }
    }

    /// Planned replacement of the session. Unfinished utterances are replayed.
    private func rotate(reason: String) {
        Log.info("[Realtime] Rotating session (\(reason))")
        dropSession()
        reconnectToken += 1
        reconnectScheduled = false
        if wantsConnection && !fatal && configError == nil { connect() } else { refreshStatus() }
    }

    // MARK: - Events

    private func handle(_ ev: [String: Any]) {
        guard let type = ev["type"] as? String else { return }
        switch type {
        case "session.created":
            Log.debug("[Realtime] Session created")
        case "session.updated":
            if !connReady { sessionReady() }
        case "input_audio_buffer.committed":
            guard let item = ev["item_id"] as? String else { return }
            if !awaitingAck.isEmpty {
                let u = awaitingAck.removeFirst()
                u.itemId = item
            }
        case "conversation.item.input_audio_transcription.completed":
            guard let item = ev["item_id"] as? String else { return }
            if let u = pending.first(where: { $0.itemId == item }) {
                u.transcript = (ev["transcript"] as? String) ?? ""
                flush()
            }
        case "conversation.item.input_audio_transcription.failed":
            let item = ev["item_id"] as? String
            Log.warn("[Realtime] Transcription failed: \(ev["error"] ?? "")")
            if let u = pending.first(where: { $0.itemId == item }) { u.failed = true; flush() }
        case "error":
            let err = ev["error"] as? [String: Any] ?? [:]
            let code = err["code"] as? String ?? ""
            let message = err["message"] as? String ?? "\(err)"
            let eventId = err["event_id"] as? String
            Log.warn("[Realtime] Server error (\(code)): \(message)")
            let param = err["param"] as? String ?? ""
            let transient = code.contains("server") || code.contains("rate_limit")
                || (err["type"] as? String) == "server_error"
            if !transient && (!connReady || param.hasPrefix("session")) {
                // OpenAI refused our session settings; retrying the same settings won't help.
                configError = message
                dropSession()
                Log.error("[Realtime] Session settings rejected: \(message)")
                setStatus(.error("OpenAI rejected the settings: \(message)"))
                return
            }
            if let eventId, let i = awaitingAck.firstIndex(where: { $0.commitEventId == eventId }) {
                let u = awaitingAck.remove(at: i)
                u.failed = true
                flush()
            }
            if code == "session_expired" || code == "session_not_found" {
                rotate(reason: code)
            }
        default:
            break
        }
    }

    /// Emit finished transcripts strictly in speaking order.
    private func flush() {
        let t = now()
        while let u = pending.first {
            if let text = u.transcript {
                pending.removeFirst()
                emit(text, u)
            } else if u.failed {
                pending.removeFirst()
            } else if let c = u.committedAt, t - c > Self.staleTranscriptSec, !localInFlight.contains(u.seq),
                      connReady || useLocal {
                Log.warn("[Realtime] No transcript for utterance #\(u.seq) after \(Int(Self.staleTranscriptSec))s; skipping it")
                pending.removeFirst()
                if awaitingAck.contains(where: { $0 === u }) {
                    // Its commit was never acknowledged, so commit/item pairing can't be trusted.
                    rotate(reason: "lost commit acknowledgement")
                    return
                }
            } else {
                break
            }
        }
    }

    private func emit(_ raw: String, _ u: Utterance) {
        let text = raw.split(whereSeparator: { $0.isWhitespace }).joined(separator: " ")
        guard !text.isEmpty else { Log.debug("[Realtime] Empty transcript"); return }
        let latency = u.speechEndAt.map { (now() - $0) * 1000 }
        Log.info("[Text] \(text)" + (latency.map { String(format: "  (%.0f ms after speech)", $0) } ?? ""))
        main { self.onTranscript?(text, latency) }
    }

    // MARK: - Maintenance

    private func logLevelsIfDue() {
        guard t(lastLevelLog) >= Self.levelLogSec else { return }
        defer {
            lastLevelLog = now()
            winSumSq = 0; winSamples = 0; winPeak = 0; winMaxScore = 0; winSpeech = 0
        }
        guard listening, winSamples > 0 else { return }
        let db = { (x: Double) in x > 0 ? 20 * log10(x) : -120 }
        let rms = (winSumSq / Double(winSamples)).squareRoot()
        Log.info(String(format: "[Level] last %.0f s: mic avg %.0f dB, peak %.0f dB, top speech score %.2f (needs %.2f), %d utterance(s) — %@",
                        t(lastLevelLog), db(rms), db(Double(winPeak)), winMaxScore, settings.vadThreshold, winSpeech,
                        capture.deviceName))
    }

    private func tick() {
        beatLock.withLock { lastBeat = now() }
        if listening && captureEnabled && !restartPending {
            let waitingIPhoneHandshake = capture.activeMicInfo.isIPhone && !receivedAudioInCurrentCapture
            let stallLimit = waitingIPhoneHandshake ? Self.iphoneStartupStallSec : Self.audioStallSec
            if t(lastAudioAt) > stallLimit {
                if waitingIPhoneHandshake {
                    Log.warn(String(format: "[Audio] No audio from iPhone mic after %.0f s; falling back to Mac mic", t(lastAudioAt)))
                    restartCapture(reason: "iPhone mic no audio", fallbackIPhoneToStandard: true)
                } else {
                    Log.warn(String(format: "[Audio] No audio from the microphone for %.0f s; restarting it", t(lastAudioAt)))
                    restartCapture(reason: "no audio")
                }
            }
        }
        logLevelsIfDue()
        flush()
        if let c = conn {
            if !connReady {
                if t(c.openedAt) > Self.configureTimeoutSec {
                    c.close()
                    connectionLost(reason: "session setup timed out", fatal: false)
                }
                return
            }
            c.keepalive()
            let age = t(sessionStartedAt)
            let idle = current == nil && pending.isEmpty && t(lastSpeechAt) > Self.idleQuietSec
            if age > Self.sessionMaxAgeSec {
                rotate(reason: "hard age cap \(Int(age / 60)) min")
            } else if age > Self.sessionRecycleSec && idle {
                rotate(reason: "proactive refresh \(Int(age / 60)) min")
            } else if !listening && idle && t(stoppedAt) > Self.pausedDisconnectSec {
                Log.info("[Realtime] Paused for a while; closing the idle session")
                dropSession()
                refreshStatus()
            }
        }
    }

    // MARK: - Status

    private func refreshStatus(reason: String? = nil) {
        if fatal && !useLocal {
            setStatus(.error("OpenAI rejected the API key. Check it in Settings."))
            return
        }
        let s: EngineStatus
        if !listening {
            s = .stopped
        } else if useLocal {
            if let e = micError { s = .error(e) }
            else {
                switch local.currentState {
                case .ready: s = .listening
                case .failed(let e): s = .error("Couldn't load the speech model: \(e)")
                default: s = .loadingModel
                }
            }
        } else if let e = configError {
            s = .error("OpenAI rejected the settings: \(e)")
        } else if let e = micError {
            s = .error(e)
        } else if connReady || (conn != nil && lastStatus == .listening) {
            s = .listening  // planned rotations are invisible: audio is buffered and replayed
        } else if generation <= 1 && reason == nil {
            s = .connecting
        } else {
            s = .reconnecting(reason ?? "reconnecting")
        }
        setStatus(s)
    }

    private func setStatus(_ s: EngineStatus) {
        guard s != lastStatus else { return }
        lastStatus = s
        main { self.onStatus?(s) }
    }

    private func main(_ block: @escaping () -> Void) { DispatchQueue.main.async(execute: block) }
}
