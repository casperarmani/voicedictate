import COrtSpeaker
import Foundation

/// On-device WeSpeaker CAM++ LM speaker verification (Voice Lock) for Voice Dictate.
///
/// Shares the exact same ONNX model (`~/.neon-jarvis/models/wespeaker_campplus_lm.onnx`)
/// and synced voiceprint file (`/Users/casper/Desktop/jarvis-brain/memory/voiceprint.json`)
/// as Mac Jarvis and iPhone Jarvis — zero re-enrollment required, ~8-12 ms CPU inference
/// running concurrently with Parakeet (0 ms added latency).
final class SpeakerVerifier: @unchecked Sendable {
    struct VerifyResult {
        let accepted: Bool
        let score: Float
        let threshold: Float
        let enrolled: Bool
        let modelReady: Bool
    }

    struct Status {
        let modelReady: Bool
        let enrolled: Bool
        let sampleCount: Int
        let voiceprintPath: String
    }

    private struct VoiceprintSample: Codable {
        let embedding: [Float]
        let source: String?
        let createdAt: Double?
    }

    private struct VoiceprintPayload: Codable {
        var version: Int?
        var enabled: Bool?
        var threshold: Float?
        var shortThreshold: Float?
        var samples: [VoiceprintSample]
    }

    static let defaultThreshold: Float = 0.42
    static let defaultShortThreshold: Float = 0.32
    static let maxSamples = 8
    static let shortSpeechCutoffMs = 750
    // Close-talk iPhone Continuity mic (⌘F5): Continuity Wi-Fi codec + AGC lowers CAM++ cosine
    // similarity on short/casual speech (~0.26–0.43), while other voices / room noise remain <0.20.
    static let iphoneShortSpeechCutoffMs = 1000
    static let iphoneThresholdOffset: Float = 0.16
    static let iphoneMinThreshold: Float = 0.26
    static let iphoneShortThresholdOffset: Float = 0.10
    static let iphoneMinShortThreshold: Float = 0.22
    static let minVerifySamples = 4000 // 250 ms @ 16 kHz

    /// Pure threshold resolver matching Jarvis (`voiceprint.json` 0.42 / 0.32 on Mac)
    /// with a close-talk Continuity adjustment on handheld iPhone mic (`⌘F5`).
    static func effectiveThreshold(
        speechMs: Int,
        micSource: MicSource = .standard,
        baseThreshold: Float,
        shortThreshold: Float
    ) -> Float {
        let effectiveShort = min(baseThreshold, shortThreshold)
        switch micSource {
        case .standard:
            return (speechMs > 0 && speechMs < shortSpeechCutoffMs) ? effectiveShort : baseThreshold
        case .iphone:
            let iphoneBase = min(baseThreshold, max(iphoneMinThreshold, baseThreshold - iphoneThresholdOffset))
            let iphoneShort = min(iphoneBase, max(iphoneMinShortThreshold, effectiveShort - iphoneShortThresholdOffset))
            return (speechMs > 0 && speechMs < iphoneShortSpeechCutoffMs) ? iphoneShort : iphoneBase
        }
    }

    /// Threshold for fast mid-utterance verified-speaking probes (stage 1 at ~448 ms, stage 2 at ~896 ms).
    static func earlyProbeThreshold(
        stage: Int,
        micSource: MicSource = .standard,
        baseThreshold: Float
    ) -> Float {
        switch micSource {
        case .standard:
            return stage <= 1
                ? min(baseThreshold, max(0.30, baseThreshold - 0.12))
                : min(baseThreshold, max(0.34, baseThreshold - 0.08))
        case .iphone:
            let iphoneBase = effectiveThreshold(
                speechMs: iphoneShortSpeechCutoffMs,
                micSource: .iphone,
                baseThreshold: baseThreshold,
                shortThreshold: defaultShortThreshold
            )
            return stage <= 1
                ? min(iphoneBase, max(0.20, iphoneBase - 0.06))
                : min(iphoneBase, max(0.22, iphoneBase - 0.04))
        }
    }

    /// Extract at most `maxLeadInChunks` of pre-onset audio plus the onset speech chunk from `preroll`,
    /// stripping the rest of the 500 ms pre-roll silence/music so CAM++ only sees vocal timbre.
    static func voicedLeadIn(from prerollChunks: [[Float]], maxLeadInChunks: Int = 1) -> [Float] {
        guard !prerollChunks.isEmpty else { return [] }
        let keepCount = max(1, maxLeadInChunks + 1)
        let slice = prerollChunks.suffix(keepCount)
        var out: [Float] = []
        out.reserveCapacity(slice.reduce(0) { $0 + $1.count })
        for chunk in slice {
            out.append(contentsOf: chunk)
        }
        return out
    }

    // Kaldi 80-dim Fbank constants (bit-identical to neon-jarvis & neondock-stt)
    private static let frameLen = 400
    private static let frameShift = 160
    private static let nFFT = 512
    private static let nBins = 257
    private static let nMels = 80

    private let queue = DispatchQueue(label: "vd.speaker-verify", qos: .userInitiated)
    private var handle: OpaquePointer?
    private var loaded = false

    private let modelPath: String
    private let voiceprintPath: String

    // Cached voiceprint file (auto-reloads when mtime changes, e.g. enrolled on iPhone!)
    private var cachedMtime: TimeInterval = -1
    private var cachedSamples: [[Float]] = []
    private var cachedThreshold: Float = SpeakerVerifier.defaultThreshold
    private var cachedShortThreshold: Float = SpeakerVerifier.defaultShortThreshold

    // Precomputed FFT & Mel tables
    private let poveyWin: [Double]
    private let melBank: [Double]   // [nBins * nMels]
    private let bitRev: [Int]
    private let twCos: [Double]
    private let twSin: [Double]

    init(
        modelPath: String? = nil,
        voiceprintPath: String? = nil
    ) {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        self.modelPath = modelPath ?? "\(home)/.neon-jarvis/models/wespeaker_campplus_lm.onnx"
        let desktopVP = "\(home)/Desktop/jarvis-brain/memory/voiceprint.json"
        let homeVP = "\(home)/jarvis-brain/memory/voiceprint.json"
        if let explicit = voiceprintPath {
            self.voiceprintPath = explicit
        } else if FileManager.default.fileExists(atPath: desktopVP) {
            self.voiceprintPath = desktopVP
        } else if FileManager.default.fileExists(atPath: homeVP) {
            self.voiceprintPath = homeVP
        } else {
            self.voiceprintPath = desktopVP
        }

        // Povey window (400 samples)
        var win = [Double](repeating: 0, count: Self.frameLen)
        for n in 0..<Self.frameLen {
            win[n] = pow(0.5 - 0.5 * cos(2.0 * Double.pi * Double(n) / Double(Self.frameLen - 1)), 0.85)
        }
        self.poveyWin = win

        // HTK Mel filterbank (20 Hz .. 7600 Hz, 80 bins)
        func hzToMel(_ hz: Double) -> Double { 1127.0 * log(1.0 + hz / 700.0) }
        func melToHz(_ mel: Double) -> Double { 700.0 * (exp(mel / 1127.0) - 1.0) }
        let lowMel = hzToMel(20.0)
        let highMel = hzToMel(7600.0)
        var hzPts = [Double](repeating: 0, count: Self.nMels + 2)
        for i in 0..<(Self.nMels + 2) {
            let m = lowMel + ((highMel - lowMel) * Double(i)) / Double(Self.nMels + 1)
            hzPts[i] = melToHz(m)
        }
        var bank = [Double](repeating: 0, count: Self.nBins * Self.nMels)
        for b in 0..<Self.nBins {
            let freq = (8000.0 * Double(b)) / Double(Self.nBins - 1)
            for m in 0..<Self.nMels {
                let left = hzPts[m]
                let center = hzPts[m + 1]
                let right = hzPts[m + 2]
                if center <= left || right <= center { continue }
                let up = (freq - left) / (center - left)
                let down = (right - freq) / (right - center)
                bank[b * Self.nMels + m] = max(0.0, min(up, down))
            }
        }
        self.melBank = bank

        // Radix-2 FFT tables (N_FFT = 512, 9 bits)
        var rev = [Int](repeating: 0, count: Self.nFFT)
        for i in 0..<Self.nFFT {
            var x = i
            var r = 0
            for _ in 0..<9 {
                r = (r << 1) | (x & 1)
                x >>= 1
            }
            rev[i] = r
        }
        self.bitRev = rev

        var tc = [Double](repeating: 0, count: Self.nFFT / 2)
        var ts = [Double](repeating: 0, count: Self.nFFT / 2)
        for k in 0..<(Self.nFFT / 2) {
            let angle = (-2.0 * Double.pi * Double(k)) / Double(Self.nFFT)
            tc[k] = cos(angle)
            ts[k] = sin(angle)
        }
        self.twCos = tc
        self.twSin = ts
    }

    deinit {
        if let h = handle {
            ort_speaker_destroy(h)
        }
    }

    /// Loads the CAM++ ONNX session in the background. Safe to call repeatedly.
    func prepare(completion: ((Status) -> Void)? = nil) {
        queue.async {
            if !self.loaded {
                self.loadModelLocked()
            }
            self.reloadVoiceprintIfNeededLocked()
            let st = self.statusLocked()
            if let completion {
                DispatchQueue.main.async { completion(st) }
            }
        }
    }

    func getStatus(completion: @escaping (Status) -> Void) {
        queue.async {
            self.reloadVoiceprintIfNeededLocked()
            let st = self.statusLocked()
            DispatchQueue.main.async { completion(st) }
        }
    }

    /// Extract a normalized 512-dim CAM++ speaker embedding from 16 kHz mono Float32 samples.
    func extractEmbedding(_ samples: [Float]) async -> [Float]? {
        await withCheckedContinuation { cont in
            queue.async {
                if !self.loaded { self.loadModelLocked() }
                let emb = self.extractEmbeddingLocked(samples)
                cont.resume(returning: emb)
            }
        }
    }

    /// Verify 16 kHz mono Float32 speech samples against the enrolled voiceprint.
    /// Designed to run concurrently alongside Parakeet transcription (0 ms added latency).
    func verify(
        _ samples: [Float],
        speechMs: Int,
        micSource: MicSource = .standard,
        customThreshold: Float? = nil
    ) async -> VerifyResult {
        await withCheckedContinuation { cont in
            queue.async {
                if !self.loaded { self.loadModelLocked() }
                self.reloadVoiceprintIfNeededLocked()
                let baseThresh = customThreshold ?? self.cachedThreshold
                let thresh = Self.effectiveThreshold(
                    speechMs: speechMs,
                    micSource: micSource,
                    baseThreshold: baseThresh,
                    shortThreshold: self.cachedShortThreshold
                )
                cont.resume(returning: self.verifyLocked(samples, threshold: thresh))
            }
        }
    }

    /// Fast mid-utterance probe for voice-verified speaking feedback (notch HUD).
    func verifyEarlyProbe(
        _ samples: [Float],
        stage: Int,
        micSource: MicSource = .standard,
        customThreshold: Float? = nil
    ) async -> VerifyResult {
        await withCheckedContinuation { cont in
            queue.async {
                if !self.loaded { self.loadModelLocked() }
                self.reloadVoiceprintIfNeededLocked()
                let baseThresh = customThreshold ?? self.cachedThreshold
                let thresh = Self.earlyProbeThreshold(
                    stage: stage,
                    micSource: micSource,
                    baseThreshold: baseThresh
                )
                cont.resume(returning: self.verifyLocked(samples, threshold: thresh))
            }
        }
    }

    private func verifyLocked(_ samples: [Float], threshold: Float) -> VerifyResult {
        let enrolled = !self.cachedSamples.isEmpty
        guard self.loaded, enrolled else {
            return VerifyResult(
                accepted: true,
                score: 1.0,
                threshold: threshold,
                enrolled: enrolled,
                modelReady: self.loaded
            )
        }

        // Very short blips (< 250 ms of voiced speech) don't carry reliable vocal timbre; pass through
        guard samples.count >= Self.minVerifySamples, let emb = self.extractEmbeddingLocked(samples) else {
            return VerifyResult(
                accepted: true,
                score: 1.0,
                threshold: threshold,
                enrolled: enrolled,
                modelReady: self.loaded
            )
        }

        var best: Float = -1.0
        for proto in self.cachedSamples {
            let sim = Self.cosineSimilarity(emb, proto)
            if sim > best { best = sim }
        }
        return VerifyResult(
            accepted: best >= threshold,
            score: best,
            threshold: threshold,
            enrolled: enrolled,
            modelReady: self.loaded
        )
    }

    /// Enroll one sample directly into the shared voiceprint.json file.
    func addEnrollmentSample(_ samples: [Float], source: String = "voicedictate-mac") async -> Status? {
        await withCheckedContinuation { cont in
            queue.async {
                if !self.loaded { self.loadModelLocked() }
                guard let emb = self.extractEmbeddingLocked(samples) else {
                    cont.resume(returning: nil)
                    return
                }
                self.saveSampleLocked(emb, source: source)
                cont.resume(returning: self.statusLocked())
            }
        }
    }

    // MARK: - Internals (called on `queue`)

    private func loadModelLocked() {
        guard !loaded else { return }
        guard FileManager.default.fileExists(atPath: modelPath) else {
            Log.warn("[VoiceLock] CAM++ model not found at \(modelPath); Voice Lock inactive")
            return
        }
        var errBuf = [CChar](repeating: 0, count: 512)
        let t0 = now()
        let h = modelPath.withCString { cPath in
            ort_speaker_create(cPath, 2, &errBuf, errBuf.count)
        }
        if let h {
            self.handle = h
            self.loaded = true
            Log.info(String(format: "[VoiceLock] CAM++ speaker model ready in %.0f ms", (now() - t0) * 1000))
        } else {
            let msg = String(cString: errBuf)
            Log.error("[VoiceLock] Failed to load CAM++ model: \(msg)")
        }
    }

    private func reloadVoiceprintIfNeededLocked() {
        let fm = FileManager.default
        guard let attrs = try? fm.attributesOfItem(atPath: voiceprintPath),
              let modDate = attrs[.modificationDate] as? Date else {
            cachedSamples = []
            cachedThreshold = Self.defaultThreshold
            cachedShortThreshold = Self.defaultShortThreshold
            cachedMtime = -1
            return
        }
        let mtime = modDate.timeIntervalSince1970
        if mtime == cachedMtime { return }
        guard let data = try? Data(contentsOf: URL(fileURLWithPath: voiceprintPath)),
              let payload = try? JSONDecoder().decode(VoiceprintPayload.self, from: data) else {
            return
        }
        let valid = payload.samples.map(\.embedding).filter { $0.count >= 64 }
        cachedSamples = Array(valid.suffix(Self.maxSamples))
        cachedThreshold = Self.defaultThreshold
        cachedShortThreshold = Self.defaultShortThreshold
        if let t = payload.threshold, t > 0.1 && t < 0.95 { cachedThreshold = t }
        if let st = payload.shortThreshold, st > 0.1 && st < 0.95 { cachedShortThreshold = st }
        cachedMtime = mtime
        Log.info(String(format: "[VoiceLock] Loaded %d voiceprint sample(s) (threshold=%.2f, short=%.2f) from %@",
                        cachedSamples.count, cachedThreshold, cachedShortThreshold, voiceprintPath))
    }

    private func saveSampleLocked(_ emb: [Float], source: String) {
        let fm = FileManager.default
        let url = URL(fileURLWithPath: voiceprintPath)
        try? fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        var payload: VoiceprintPayload
        if let data = try? Data(contentsOf: url),
           let decoded = try? JSONDecoder().decode(VoiceprintPayload.self, from: data) {
            payload = decoded
        } else {
            payload = VoiceprintPayload(
                version: 1,
                enabled: true,
                threshold: Self.defaultThreshold,
                shortThreshold: Self.defaultShortThreshold,
                samples: []
            )
        }
        let rounded = emb.map { Float((Double($0) * 100_000.0).rounded() / 100_000.0) }
        payload.samples.append(VoiceprintSample(
            embedding: rounded,
            source: source,
            createdAt: Date().timeIntervalSince1970 * 1000.0
        ))
        if payload.samples.count > Self.maxSamples {
            payload.samples = Array(payload.samples.suffix(Self.maxSamples))
        }
        payload.enabled = true
        if let out = try? JSONEncoder().encode(payload) {
            let tmp = url.appendingPathExtension("tmp.\(ProcessInfo.processInfo.processIdentifier)")
            if (try? out.write(to: tmp)) != nil {
                _ = try? fm.replaceItemAt(url, withItemAt: tmp)
            }
        }
        cachedMtime = -1
        reloadVoiceprintIfNeededLocked()
    }

    private func statusLocked() -> Status {
        Status(
            modelReady: loaded,
            enrolled: !cachedSamples.isEmpty,
            sampleCount: cachedSamples.count,
            voiceprintPath: voiceprintPath
        )
    }

    private func extractEmbeddingLocked(_ samples: [Float]) -> [Float]? {
        guard let h = handle else { return nil }
        guard let (feats, numFrames) = extractKaldiFbank(samples) else { return nil }

        var outEmb = [Float](repeating: 0, count: 1024)
        let maxEmbLen = Int64(outEmb.count)
        var outLen: Int64 = 0
        var errBuf = [CChar](repeating: 0, count: 512)
        let errLen = errBuf.count
        let rc = feats.withUnsafeBufferPointer { fPtr in
            outEmb.withUnsafeMutableBufferPointer { oPtr in
                ort_speaker_run(
                    h,
                    fPtr.baseAddress,
                    Int64(numFrames),
                    Int64(Self.nMels),
                    oPtr.baseAddress,
                    maxEmbLen,
                    &outLen,
                    &errBuf,
                    errLen
                )
            }
        }
        if rc != 0 || outLen < 64 {
            let msg = String(cString: errBuf)
            Log.warn("[VoiceLock] CAM++ inference failed (rc=\(rc)): \(msg)")
            return nil
        }
        let raw = Array(outEmb.prefix(Int(outLen)))
        return Self.l2Normalize(raw)
    }

    /// Exact Kaldi 80-dim Fbank + utterance global-mean CMVN matching `neon-jarvis` and `neondock-stt`.
    private func extractKaldiFbank(_ samples: [Float]) -> ([Float], Int)? {
        guard samples.count >= Self.frameLen else { return nil }
        let numFrames = 1 + (samples.count - Self.frameLen) / Self.frameShift
        guard numFrames >= 5 else { return nil }

        var feats = [Float](repeating: 0, count: numFrames * Self.nMels)
        var re = [Double](repeating: 0, count: Self.nFFT)
        var im = [Double](repeating: 0, count: Self.nFFT)
        var frameBuf = [Double](repeating: 0, count: Self.frameLen)
        var power = [Double](repeating: 0, count: Self.nBins)

        for t in 0..<numFrames {
            let start = t * Self.frameShift
            var mean = 0.0
            for n in 0..<Self.frameLen {
                let v = Double(samples[start + n]) * 32768.0
                frameBuf[n] = v
                mean += v
            }
            mean /= Double(Self.frameLen)
            for n in 0..<Self.frameLen {
                frameBuf[n] -= mean
            }

            // Pre-emphasis (0.97) + Povey window -> bit-reversed FFT input
            for i in 0..<Self.nFFT { re[i] = 0; im[i] = 0 }
            re[bitRev[0]] = frameBuf[0] * 0.03 * poveyWin[0]
            for n in 1..<Self.frameLen {
                let pre = (frameBuf[n] - 0.97 * frameBuf[n - 1]) * poveyWin[n]
                re[bitRev[n]] = pre
            }

            // Iterative Cooley-Tukey radix-2 FFT
            var size = 2
            while size <= Self.nFFT {
                let half = size >> 1
                let step = Self.nFFT / size
                var i = 0
                while i < Self.nFFT {
                    for j in 0..<half {
                        let k = j * step
                        let wr = twCos[k]
                        let wi = twSin[k]
                        let uIdx = i + j
                        let vIdx = uIdx + half
                        let tr = wr * re[vIdx] - wi * im[vIdx]
                        let ti = wr * im[vIdx] + wi * re[vIdx]
                        re[vIdx] = re[uIdx] - tr
                        im[vIdx] = im[uIdx] - ti
                        re[uIdx] += tr
                        im[uIdx] += ti
                    }
                    i += size
                }
                size <<= 1
            }

            for b in 0..<Self.nBins {
                power[b] = re[b] * re[b] + im[b] * im[b]
            }

            let rowOffset = t * Self.nMels
            for m in 0..<Self.nMels {
                var sum = 0.0
                for b in 0..<Self.nBins {
                    let w = melBank[b * Self.nMels + m]
                    if w > 0 { sum += power[b] * w }
                }
                feats[rowOffset + m] = Float(log(max(sum, 1e-10)))
            }
        }

        // Per-utterance global-mean CMVN
        for m in 0..<Self.nMels {
            var mean: Float = 0
            for t in 0..<numFrames {
                mean += feats[t * Self.nMels + m]
            }
            mean /= Float(numFrames)
            for t in 0..<numFrames {
                feats[t * Self.nMels + m] -= mean
            }
        }

        return (feats, numFrames)
    }

    private static func l2Normalize(_ vec: [Float]) -> [Float]? {
        var sumSq = 0.0
        for v in vec {
            if !v.isFinite { return nil }
            sumSq += Double(v) * Double(v)
        }
        let norm = sqrt(sumSq)
        guard norm.isFinite && norm > 1e-8 else { return nil }
        return vec.map { Float(Double($0) / norm) }
    }

    static func cosineSimilarity(_ a: [Float], _ b: [Float]) -> Float {
        let len = min(a.count, b.count)
        guard len > 0 else { return 0 }
        var dot = 0.0, na = 0.0, nb = 0.0
        for i in 0..<len {
            let av = Double(a[i])
            let bv = Double(b[i])
            dot += av * bv
            na += av * av
            nb += bv * bv
        }
        let denom = sqrt(na) * sqrt(nb)
        return denom > 1e-8 ? Float(dot / denom) : 0
    }
}
