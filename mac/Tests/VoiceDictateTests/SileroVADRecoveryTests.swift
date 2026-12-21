import Foundation
import XCTest
@testable import VoiceDictate

final class SileroVADRecoveryTests: XCTestCase {

    // MARK: - Helpers

    private static func bundledModelURL() throws -> URL {
        let fromSource = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()  // VoiceDictateTests
            .deletingLastPathComponent()  // Tests
            .deletingLastPathComponent()  // mac
            .appendingPathComponent("Resources/silero_vad.mlmodelc")
        if FileManager.default.fileExists(atPath: fromSource.path) {
            return fromSource
        }
        if let fallback = SileroVAD.bundledModelURL() {
            return fallback
        }
        throw XCTSkip("Resources/silero_vad.mlmodelc not found")
    }

    private static func makeQuietRoomNoise(count: Int, amplitude: Float = 0.001) -> [Float] {
        (0..<count).map { i in
            Float(sin(Double(i) * 0.13) * 0.6 + sin(Double(i) * 0.37) * 0.4) * amplitude
        }
    }

    private static func makeHotSine(count: Int, amplitude: Float = 16.0, sampleRate: Double = 16000) -> [Float] {
        (0..<count).map { i in
            Float(sin(2.0 * .pi * 440.0 * Double(i) / sampleRate)) * amplitude
        }
    }

    private static func makeSyntheticSpeech(durationSec: Double, sampleRate: Double) -> [Float] {
        let n = Int(durationSec * sampleRate)
        var out = [Float](repeating: 0, count: n)
        var phase = 0.0
        for i in 0..<n {
            let t = Double(i) / sampleRate
            // Dynamic pitch & sweeping formants like natural multi-syllable speech
            let f0 = 140.0 + 30.0 * sin(2.0 * .pi * 1.9 * t) + 12.0 * sin(2.0 * .pi * 4.7 * t)
            phase += 2.0 * .pi * f0 / sampleRate
            let f1 = 550.0 + 220.0 * sin(2.0 * .pi * 2.5 * t)
            let f2 = 1500.0 + 550.0 * cos(2.0 * .pi * 2.1 * t)
            let f3 = 2600.0 + 300.0 * sin(2.0 * .pi * 1.3 * t)
            var s = 0.0
            for h in 1...22 {
                let freq = Double(h) * f0
                let g1 = exp(-pow((freq - f1) / 130.0, 2))
                let g2 = 0.65 * exp(-pow((freq - f2) / 200.0, 2))
                let g3 = 0.35 * exp(-pow((freq - f3) / 280.0, 2))
                s += (g1 + g2 + g3) * sin(Double(h) * phase)
            }
            let syllable = max(0.0, 0.25 + 0.75 * sin(2.0 * .pi * 3.2 * t))
            out[i] = Float(s * 0.12 * syllable)
        }
        return out
    }

    private static func testSettings() -> DictationSettings {
        var s = DictationSettings()
        s.engine = "openai"    // avoids loading 440 MB Parakeet model in unit tests; empty API key skips network
        s.voiceLock = false
        s.vadThreshold = 0.5
        s.silenceMs = 250
        s.minSpeechMs = 200
        s.prefixMs = 256
        return s
    }

    private func drainMainQueue() {
        let exp = expectation(description: "drain main queue")
        DispatchQueue.main.async { exp.fulfill() }
        wait(for: [exp], timeout: 2.0)
    }

    // MARK: - Layer 1: Input Sanitization & Clamping on Real SileroVAD

    func testHotPlus24dBTransientAndNonFiniteNeverLockSileroVAD() throws {
        let vad = try SileroVAD(modelURL: try Self.bundledModelURL())
        let n = SileroVAD.chunkSamples

        // Feed the exact failure inputs that previously wedged Silero at 0.514648 forever:
        // +24 dB (16.0) sine, +24 dB DC, +30 dB alternating spikes, and NaN/Inf.
        let hotSine = Self.makeHotSine(count: n, amplitude: 16.0)
        let hotDC = [Float](repeating: 16.0, count: n)
        let hotAlt = (0..<n).map { ($0 % 2 == 0) ? Float(32.0) : Float(-32.0) }
        var nonFinite = [Float](repeating: 0, count: n)
        nonFinite[0] = .nan
        nonFinite[10] = .infinity
        nonFinite[20] = -.infinity
        nonFinite[100] = 1e12

        for badChunk in [hotSine, hotSine, hotDC, hotDC, hotAlt, nonFinite] {
            let p = vad.process(badChunk[...])
            XCTAssertTrue(p.isFinite, "VAD score must remain finite on hot/invalid input")
        }

        // Subsequent room silence must drop cleanly near 0.0 (never stuck at 0.51).
        let silence = Self.makeQuietRoomNoise(count: n, amplitude: 0.001)
        var scores: [Float] = []
        for _ in 0..<40 {
            scores.append(vad.process(silence[...]))
        }
        let tailScores = Array(scores.suffix(20))
        for p in tailScores {
            XCTAssertLessThan(p, 0.1, "Silero VAD stayed elevated (\(p)) on silence after +24 dB spike")
        }

        // Verify the model still responds accurately to real speech afterwards.
        let speech = Self.makeSyntheticSpeech(durationSec: 1.5, sampleRate: 16000)
        var maxSpeechScore: Float = 0
        var offset = 0
        while offset + n <= speech.count {
            maxSpeechScore = max(maxSpeechScore, vad.process(speech[offset..<(offset + n)]))
            offset += n
        }
        XCTAssertGreaterThanOrEqual(maxSpeechScore, 0.50, "Silero VAD failed to detect speech after recovery")
    }

    // MARK: - Layer 2: LSTM State Health Check & Self-Reset

    func testCorruptedLSTMStateTriggersLayer2SelfReset() throws {
        let vad = try SileroVAD(modelURL: try Self.bundledModelURL())
        let silence = Self.makeQuietRoomNoise(count: SileroVAD.chunkSamples, amplitude: 0.001)

        // 1. All-NaN hidden/cell: without Layer 2, CoreML returns finite 0.514648 forever.
        vad.corruptStateForTesting(hiddenValue: .nan, cellValue: .nan)
        let pAfterNaN = vad.process(silence[...])
        XCTAssertEqual(pAfterNaN, 0.0, accuracy: 0.0001, "Layer 2 must return 0 and reset on NaN LSTM state")
        for _ in 0..<10 {
            let p = vad.process(silence[...])
            XCTAssertLessThan(p, 0.1, "VAD stayed stuck (\(p)) after NaN state reset")
        }

        // 2. Infinite hidden/cell state.
        vad.corruptStateForTesting(hiddenValue: .infinity, cellValue: -.infinity)
        let pAfterInf = vad.process(silence[...])
        XCTAssertEqual(pAfterInf, 0.0, accuracy: 0.0001, "Layer 2 must return 0 and reset on Inf LSTM state")
        XCTAssertLessThan(vad.process(silence[...]), 0.1)

        // 3. Extreme finite cell-state blow-up (> 1e4).
        vad.corruptStateForTesting(hiddenValue: 0, cellValue: 1e5)
        let pAfterBlowup = vad.process(silence[...])
        XCTAssertEqual(pAfterBlowup, 0.0, accuracy: 0.0001, "Layer 2 must return 0 and reset on >1e4 cell blow-up")
        XCTAssertLessThan(vad.process(silence[...]), 0.1)
    }

    // MARK: - End-to-End DictationEngine Recovery with Real SileroVAD

    func testDictationEngineRecoversFromHot48kHzSpikesAndDetectsNormalSpeech() throws {
        let vad = try SileroVAD(modelURL: try Self.bundledModelURL())
        let engine = DictationEngine(apiKey: "", settings: Self.testSettings(), vad: vad)
        engine.disableMicrophone()

        var speakingTransitions: [Bool] = []
        engine.onSpeaking = { speakingTransitions.append($0) }

        engine.start()
        defer { engine.stop(); engine.flushQueueForTesting() }

        // Feed 48 kHz audio (exercising Resampler.to16k + pre/post clamping):
        // hot +24 dB spikes + NaN/Inf + 5 seconds of quiet room silence.
        var hotBurst = Self.makeHotSine(count: 48_000 / 2, amplitude: 16.0, sampleRate: 48000)
        hotBurst[100] = .nan
        hotBurst[200] = .infinity
        hotBurst[300] = -.infinity
        let hotDC = [Float](repeating: 16.0, count: 48_000 / 4)
        let fiveSecSilence = Self.makeQuietRoomNoise(count: 48_000 * 5, amplitude: 0.001)

        engine.feed(hotBurst, rate: 48000)
        engine.feed(hotDC, rate: 48000)
        engine.feed(fiveSecSilence, rate: 48000)
        engine.flushQueueForTesting()
        drainMainQueue()

        XCTAssertFalse(engine.debugInSpeech, "Engine must not be stuck in speech after hot spikes + silence")
        let pendingAfterSpikes = engine.debugPendingCount

        // Now feed normal speech at 48 kHz followed by trailing silence -> must detect & end cleanly.
        let speech48k = Self.makeSyntheticSpeech(durationSec: 2.0, sampleRate: 48000)
        let trailingSilence48k = Self.makeQuietRoomNoise(count: 48_000, amplitude: 0.001)
        engine.feed(speech48k, rate: 48000)
        engine.feed(trailingSilence48k, rate: 48000)
        engine.flushQueueForTesting()
        drainMainQueue()

        XCTAssertFalse(engine.debugInSpeech, "Engine should have cleanly ended the speech utterance")
        XCTAssertGreaterThanOrEqual(engine.debugPendingCount, pendingAfterSpikes + 1, "Normal speech after hot spikes must be committed")
        XCTAssertTrue(speakingTransitions.contains(true), "onSpeaking(true) should fire on normal speech")
        XCTAssertEqual(speakingTransitions.last, false, "onSpeaking(false) should fire when speech ends")
    }

    // MARK: - Layer 3: Silent-Stuck-VAD Watchdog & 28s Cap Reset

    private final class MockVAD: VoiceActivityDetector {
        var resetCount = 0
        var handler: (ArraySlice<Float>, Int) -> Float

        init(handler: @escaping (ArraySlice<Float>, Int) -> Float) {
            self.handler = handler
        }

        func process(_ chunk: ArraySlice<Float>) -> Float {
            handler(chunk, resetCount)
        }

        func reset() {
            resetCount += 1
        }
    }

    func testLayer3SilentStuckWatchdogDiscardsSilentWedgedStateAndResetsVAD() {
        // Before watchdog resets it (resetCount == 1 from start()), mock VAD outputs 0.51 forever.
        // Once resetCount >= 2, it behaves normally and returns 0.0 on silence.
        let mock = MockVAD { _, resets in
            resets <= 1 ? 0.51 : 0.0
        }
        let engine = DictationEngine(apiKey: "", settings: Self.testSettings(), vad: mock)
        engine.disableMicrophone()

        var speakingEvents: [Bool] = []
        var verifiedEvents: [Bool] = []
        engine.onSpeaking = { speakingEvents.append($0) }
        engine.onVerifiedSpeaking = { verifiedEvents.append($0) }

        engine.start()
        defer { engine.stop(); engine.flushQueueForTesting() }

        // Feed 3.5s of dead room silence (rms ~ 0.001 < 0.004) at 16 kHz.
        let silence = Self.makeQuietRoomNoise(count: Int(3.5 * 16000), amplitude: 0.001)
        engine.feed(silence, rate: 16000)
        engine.flushQueueForTesting()
        drainMainQueue()

        XCTAssertGreaterThanOrEqual(mock.resetCount, 2, "Silent-stuck watchdog must call vad.reset()")
        XCTAssertFalse(engine.debugInSpeech, "Watchdog must exit stuck speech state")
        XCTAssertEqual(engine.debugPendingCount, 0, "Stuck silence with no real speech must be discarded, not committed")
        XCTAssertEqual(speakingEvents, [true, false])
        XCTAssertEqual(verifiedEvents, [true, false])
    }

    func testLayer3SilentStuckWatchdogCommitsPrecedingGenuineSpeech() {
        // Loud chunks return 0.85; subsequent silent chunks wedge at 0.51 until reset().
        let mock = MockVAD { chunk, resets in
            if resets >= 2 { return 0.0 }
            let sumSq = chunk.reduce(0.0) { $0 + Double($1) * Double($1) }
            let rms = (sumSq / Double(chunk.count)).squareRoot()
            return rms >= 0.01 ? 0.85 : 0.51
        }
        let engine = DictationEngine(apiKey: "", settings: Self.testSettings(), vad: mock)
        engine.disableMicrophone()

        engine.start()
        defer { engine.stop(); engine.flushQueueForTesting() }

        // 0.5s of genuine loud speech followed by 3.0s of wedged silence.
        let loud = Self.makeHotSine(count: 8000, amplitude: 0.15, sampleRate: 16000)
        let silence = Self.makeQuietRoomNoise(count: 48_000, amplitude: 0.001)
        engine.feed(loud, rate: 16000)
        engine.feed(silence, rate: 16000)
        engine.flushQueueForTesting()
        drainMainQueue()

        XCTAssertGreaterThanOrEqual(mock.resetCount, 2, "Watchdog must reset wedged VAD after silence")
        XCTAssertFalse(engine.debugInSpeech, "Engine must exit speech state")
        XCTAssertEqual(engine.debugPendingCount, 1, "Preceding genuine loud speech must be committed via endUtterance()")
    }

    func testLayer3SilentStuckCounterResetsWhenLoudOrHighScoreOccurs() {
        var chunkIndex = 0
        let mock = MockVAD { _, _ in
            defer { chunkIndex += 1 }
            // Chunk 50 has high confidence (0.85 >= 0.75) which must reset the consecutive counter.
            if chunkIndex == 50 { return 0.85 }
            return 0.51
        }
        let engine = DictationEngine(apiKey: "", settings: Self.testSettings(), vad: mock)
        engine.disableMicrophone()

        engine.start()
        defer { engine.stop(); engine.flushQueueForTesting() }

        // 100 chunks = 50 quiet 0.51 + 1 quiet 0.85 (resets counter) + 49 quiet 0.51 (< 78 consecutive).
        let silence = Self.makeQuietRoomNoise(count: 100 * SileroVAD.chunkSamples, amplitude: 0.001)
        engine.feed(silence, rate: 16000)
        engine.flushQueueForTesting()

        XCTAssertEqual(mock.resetCount, 1, "Watchdog must NOT fire when consecutive count was reset before 78 chunks")
        XCTAssertTrue(engine.debugInSpeech)
    }

    func testLayer3MaxUtteranceCapCallsVADReset() {
        // Continuous loud audio with p = 0.90 so the silent-stuck watchdog never triggers;
        // once reset() is called at the 28s cap, mock returns 0.0 so no second utterance starts.
        let mock = MockVAD { _, resets in
            resets <= 1 ? 0.90 : 0.0
        }
        let engine = DictationEngine(apiKey: "", settings: Self.testSettings(), vad: mock)
        engine.disableMicrophone()

        engine.start()
        defer { engine.stop(); engine.flushQueueForTesting() }

        // Feed 29 seconds of continuous loud audio at 16 kHz.
        let loud29s = Self.makeHotSine(count: 29 * 16000, amplitude: 0.15, sampleRate: 16000)
        engine.feed(loud29s, rate: 16000)
        engine.flushQueueForTesting()
        drainMainQueue()

        XCTAssertGreaterThanOrEqual(mock.resetCount, 2, "28s utterance cap must call vad.reset()")
        XCTAssertFalse(engine.debugInSpeech, "After 28s cap + reset, engine must not loop back into speech")
        XCTAssertEqual(engine.debugPendingCount, 1, "28s cap should commit exactly one utterance")
    }
}
