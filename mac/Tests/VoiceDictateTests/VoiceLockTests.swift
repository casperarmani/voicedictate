import Foundation
import XCTest
@testable import VoiceDictate

final class VoiceLockTests: XCTestCase {

    // MARK: - Settings Defaults & Jarvis Voiceprint Sync

    func testDefaultSettingsMatchJarvisVoiceprintThreshold() {
        let suiteName = "VoiceLockTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let s = DictationSettings.load(defaults)
        XCTAssertEqual(s.voiceLockThreshold, SpeakerVerifier.defaultThreshold, accuracy: 0.0001)
        XCTAssertEqual(s.voiceLockThreshold, 0.42, accuracy: 0.0001)
        XCTAssertFalse(s.voiceLockThresholdCustomized)
        XCTAssertNil(s.customVoiceLockThreshold)
        XCTAssertFalse(s.duckMusic)
    }

    func testCustomVoiceLockThresholdPreservedAndClamped() {
        let suiteName = "VoiceLockTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        defaults.set(Float(0.54), forKey: DictationSettings.Key.voiceLockThreshold)
        let custom = DictationSettings.load(defaults)
        XCTAssertTrue(custom.voiceLockThresholdCustomized)
        XCTAssertEqual(custom.customVoiceLockThreshold ?? 0, 0.54, accuracy: 0.0001)

        defaults.set(Float(0.10), forKey: DictationSettings.Key.voiceLockThreshold)
        let clampedLow = DictationSettings.load(defaults)
        XCTAssertEqual(clampedLow.customVoiceLockThreshold ?? 0, 0.30, accuracy: 0.0001)

        defaults.set(Float(0.95), forKey: DictationSettings.Key.voiceLockThreshold)
        let clampedHigh = DictationSettings.load(defaults)
        XCTAssertEqual(clampedHigh.customVoiceLockThreshold ?? 0, 0.70, accuracy: 0.0001)
    }

    // MARK: - Mac Mic Thresholds (Exact Jarvis Parity)

    func testStandardMacThresholdsMatchJarvis() {
        let base: Float = 0.42
        let short: Float = 0.32

        // Short speech (< 750 ms) uses shortThreshold (0.32)
        XCTAssertEqual(
            SpeakerVerifier.effectiveThreshold(speechMs: 320, micSource: .standard, baseThreshold: base, shortThreshold: short),
            0.32, accuracy: 0.0001
        )
        XCTAssertEqual(
            SpeakerVerifier.effectiveThreshold(speechMs: 749, micSource: .standard, baseThreshold: base, shortThreshold: short),
            0.32, accuracy: 0.0001
        )

        // Normal speech (>= 750 ms) and unknown duration (0 ms) use baseThreshold (0.42)
        XCTAssertEqual(
            SpeakerVerifier.effectiveThreshold(speechMs: 750, micSource: .standard, baseThreshold: base, shortThreshold: short),
            0.42, accuracy: 0.0001
        )
        XCTAssertEqual(
            SpeakerVerifier.effectiveThreshold(speechMs: 2500, micSource: .standard, baseThreshold: base, shortThreshold: short),
            0.42, accuracy: 0.0001
        )
        XCTAssertEqual(
            SpeakerVerifier.effectiveThreshold(speechMs: 0, micSource: .standard, baseThreshold: base, shortThreshold: short),
            0.42, accuracy: 0.0001
        )

        // Short threshold is never stricter than base threshold
        XCTAssertEqual(
            SpeakerVerifier.effectiveThreshold(speechMs: 500, micSource: .standard, baseThreshold: 0.30, shortThreshold: 0.32),
            0.30, accuracy: 0.0001
        )
    }

    // MARK: - iPhone Continuity Close-Talk Policy

    func testIPhoneContinuityCloseTalkThresholdsAcceptObservedCasualUtterances() {
        let base: Float = 0.42
        let short: Float = 0.32

        XCTAssertEqual(
            SpeakerVerifier.effectiveThreshold(speechMs: 320, micSource: .iphone, baseThreshold: base, shortThreshold: short),
            0.22, accuracy: 0.0001
        )
        XCTAssertEqual(
            SpeakerVerifier.effectiveThreshold(speechMs: 928, micSource: .iphone, baseThreshold: base, shortThreshold: short),
            0.22, accuracy: 0.0001
        )
        XCTAssertEqual(
            SpeakerVerifier.effectiveThreshold(speechMs: 1000, micSource: .iphone, baseThreshold: base, shortThreshold: short),
            0.26, accuracy: 0.0001
        )
        XCTAssertEqual(
            SpeakerVerifier.effectiveThreshold(speechMs: 1856, micSource: .iphone, baseThreshold: base, shortThreshold: short),
            0.26, accuracy: 0.0001
        )

        // Regression: all 8 previously-dropped Casper iPhone Continuity utterances must pass.
        let observedValidIPhoneUtterances: [(speechMs: Int, score: Float, text: String)] = [
            (320, 0.284, "Yeah."),
            (832, 0.419, "I think what we need."),
            (448, 0.314, "Is."),
            (1856, 0.337, "Yeah, but like if we can have it."),
            (928, 0.266, "Yeah, okay."),
            (1312, 0.280, "Yeah, yeah, yeah, yeah, yeah."),
            (768, 0.429, "Yeah, okay."),
            (320, 0.278, "Yes."),
        ]
        for sample in observedValidIPhoneUtterances {
            let thresh = SpeakerVerifier.effectiveThreshold(
                speechMs: sample.speechMs, micSource: .iphone, baseThreshold: base, shortThreshold: short
            )
            XCTAssertGreaterThanOrEqual(
                sample.score, thresh,
                "Expected valid iPhone utterance \"\(sample.text)\" (\(sample.speechMs) ms, score=\(sample.score)) to pass threshold \(thresh)"
            )
        }

        // Background room noise / TV / other speakers must still be rejected on both mics.
        let observedNoiseAndOtherVoices: [(speechMs: Int, score: Float)] = [
            (28000, 0.041),
            (28000, 0.091),
            (28000, 0.132),
            (3104, 0.032),
            (4608, 0.182),
            (2944, -0.013),
            (416, 0.066),
            (512, -0.130),
        ]
        for noise in observedNoiseAndOtherVoices {
            let iphoneThresh = SpeakerVerifier.effectiveThreshold(
                speechMs: noise.speechMs, micSource: .iphone, baseThreshold: base, shortThreshold: short
            )
            let macThresh = SpeakerVerifier.effectiveThreshold(
                speechMs: noise.speechMs, micSource: .standard, baseThreshold: base, shortThreshold: short
            )
            XCTAssertLessThan(noise.score, iphoneThresh)
            XCTAssertLessThan(noise.score, macThresh)
        }
    }

    func testIPhoneThresholdNeverExceedsBaseThreshold() {
        for base in [Float(0.20), 0.30, 0.42, 0.55, 0.65] {
            let ipShort = SpeakerVerifier.effectiveThreshold(
                speechMs: 500, micSource: .iphone, baseThreshold: base, shortThreshold: 0.32
            )
            let ipLong = SpeakerVerifier.effectiveThreshold(
                speechMs: 1500, micSource: .iphone, baseThreshold: base, shortThreshold: 0.32
            )
            XCTAssertLessThanOrEqual(ipShort, ipLong)
            XCTAssertLessThanOrEqual(ipLong, base)
        }
    }

    func testEarlyProbeThresholdsByMicSource() {
        XCTAssertEqual(SpeakerVerifier.earlyProbeThreshold(stage: 1, micSource: .standard, baseThreshold: 0.42), 0.30, accuracy: 0.0001)
        XCTAssertEqual(SpeakerVerifier.earlyProbeThreshold(stage: 2, micSource: .standard, baseThreshold: 0.42), 0.34, accuracy: 0.0001)
        XCTAssertEqual(SpeakerVerifier.earlyProbeThreshold(stage: 1, micSource: .iphone, baseThreshold: 0.42), 0.20, accuracy: 0.0001)
        XCTAssertEqual(SpeakerVerifier.earlyProbeThreshold(stage: 2, micSource: .iphone, baseThreshold: 0.42), 0.22, accuracy: 0.0001)
    }

    // MARK: - Pure Voiced Lead-In Extraction (Stripping 500 ms Pre-Roll)

    func testVoicedLeadInStripsExcessPreRollSilence() {
        // Simulate 15 chunks (480 ms) of pre-roll where only chunk 14 is speech onset.
        let preroll: [[Float]] = (0..<15).map { idx in
            [Float](repeating: Float(idx), count: 512)
        }

        let leadIn = SpeakerVerifier.voicedLeadIn(from: preroll, maxLeadInChunks: 1)
        XCTAssertEqual(leadIn.count, 1024) // chunk 13 (32 ms lead-in) + chunk 14 (onset)
        XCTAssertEqual(leadIn.first, 13)
        XCTAssertEqual(leadIn.last, 14)

        let single = SpeakerVerifier.voicedLeadIn(from: [[Float](repeating: 7, count: 512)], maxLeadInChunks: 1)
        XCTAssertEqual(single.count, 512)
        XCTAssertEqual(single.first, 7)

        XCTAssertTrue(SpeakerVerifier.voicedLeadIn(from: [], maxLeadInChunks: 1).isEmpty)
    }

    // MARK: - Voiceprint JSON Threshold Loading & Short-Blip Pass-Through

    func testVerifyUsesVoiceprintJSONThresholdsAndPassesShortVoicedBlips() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("vd-vl-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let vpURL = dir.appendingPathComponent("voiceprint.json")
        let dummyEmbedding = [Float](repeating: 0.1, count: 64)
        let payload: [String: Any] = [
            "version": 1,
            "enabled": true,
            "threshold": 0.41,
            "shortThreshold": 0.31,
            "samples": [
                ["embedding": dummyEmbedding, "source": "iphone-mic", "createdAt": 1000],
            ],
        ]
        let data = try JSONSerialization.data(withJSONObject: payload)
        try data.write(to: vpURL)

        let verifier = SpeakerVerifier(
            modelPath: dir.appendingPathComponent("missing.onnx").path,
            voiceprintPath: vpURL.path
        )

        // Mac mic honors voiceprint.json's 0.41 / 0.31 when customThreshold is nil.
        let macLong = await verifier.verify([Float](repeating: 0, count: 1600), speechMs: 1200, micSource: .standard, customThreshold: nil)
        XCTAssertTrue(macLong.accepted)
        XCTAssertTrue(macLong.enrolled)
        XCTAssertEqual(macLong.threshold, 0.41, accuracy: 0.0001)

        let macShort = await verifier.verify([Float](repeating: 0, count: 1600), speechMs: 500, micSource: .standard, customThreshold: nil)
        XCTAssertTrue(macShort.accepted)
        XCTAssertEqual(macShort.threshold, 0.31, accuracy: 0.0001)

        // iPhone mic applies close-talk adjustment on top of voiceprint.json's thresholds.
        let iphoneShort = await verifier.verify([Float](repeating: 0, count: 1600), speechMs: 800, micSource: .iphone, customThreshold: nil)
        XCTAssertTrue(iphoneShort.accepted)
        XCTAssertEqual(iphoneShort.threshold, 0.22, accuracy: 0.0001)

        let iphoneLong = await verifier.verify([Float](repeating: 0, count: 1600), speechMs: 1856, micSource: .iphone, customThreshold: nil)
        XCTAssertTrue(iphoneLong.accepted)
        XCTAssertEqual(iphoneLong.threshold, 0.26, accuracy: 0.0001)
    }

    func testShortVoicedBlipPassesThroughEvenWithRealModel() async throws {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        let realModel = "\(home)/.neon-jarvis/models/wespeaker_campplus_lm.onnx"
        guard FileManager.default.fileExists(atPath: realModel) else { return }

        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("vd-vl-real-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let vpURL = dir.appendingPathComponent("voiceprint.json")
        let dummyEmbedding = [Float](repeating: 0.044, count: 512)
        let payload: [String: Any] = [
            "version": 1,
            "enabled": true,
            "threshold": 0.42,
            "shortThreshold": 0.32,
            "samples": [
                ["embedding": dummyEmbedding, "source": "iphone-mic", "createdAt": 1000],
            ],
        ]
        try JSONSerialization.data(withJSONObject: payload).write(to: vpURL)

        let verifier = SpeakerVerifier(modelPath: realModel, voiceprintPath: vpURL.path)

        // < 250 ms of pure voiced audio (< 4000 samples) must pass through cleanly.
        let blip = [Float](repeating: 0.01, count: 3200)
        let res = await verifier.verify(blip, speechMs: 200, micSource: .standard, customThreshold: nil)
        XCTAssertTrue(res.modelReady)
        XCTAssertTrue(res.enrolled)
        XCTAssertTrue(res.accepted)
        XCTAssertEqual(res.score, 1.0, accuracy: 0.0001)
    }
}
