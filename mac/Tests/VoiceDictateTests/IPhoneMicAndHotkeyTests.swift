import CoreAudio
import CoreGraphics
import XCTest
@testable import VoiceDictate

final class IPhoneMicAndHotkeyTests: XCTestCase {

    // MARK: - CoreAudio iPhone Continuity Device Selection

    func testSelectIPhoneByContinuityWiredTransport() {
        let candidates = [
            InputDeviceCandidate(deviceID: 10, name: "MacBook Pro Microphone", transportType: kAudioDeviceTransportTypeBuiltIn),
            InputDeviceCandidate(deviceID: 20, name: "Casper's Phone", transportType: kAudioDeviceTransportTypeContinuityCaptureWired),
        ]

        let resolved = AudioDevices.selectInputDevice(
            source: .iphone, preferBuiltIn: true, from: candidates, fallbackDefaultID: 10
        )

        XCTAssertEqual(resolved, ResolvedInputDevice(
            deviceID: 20,
            name: "Casper's Phone",
            actualSource: .iphone,
            isBuiltIn: false,
            followsDefault: false,
            fellBackFromIPhone: false
        ))
    }

    func testSelectIPhoneByContinuityWirelessTransport() {
        let candidates = [
            InputDeviceCandidate(deviceID: 10, name: "MacBook Pro Microphone", transportType: kAudioDeviceTransportTypeBuiltIn),
            InputDeviceCandidate(deviceID: 21, name: "Pocket Mic", transportType: kAudioDeviceTransportTypeContinuityCaptureWireless),
        ]

        let resolved = AudioDevices.selectInputDevice(
            source: .iphone, preferBuiltIn: true, from: candidates, fallbackDefaultID: 10
        )

        XCTAssertEqual(resolved?.deviceID, 21)
        XCTAssertEqual(resolved?.actualSource, .iphone)
        XCTAssertEqual(resolved?.fellBackFromIPhone, false)
        XCTAssertEqual(resolved?.followsDefault, false)
    }

    func testSelectIPhoneByNameFallbackWhenTransportUnknown() {
        let candidates = [
            InputDeviceCandidate(deviceID: 10, name: "MacBook Pro Microphone", transportType: kAudioDeviceTransportTypeBuiltIn),
            InputDeviceCandidate(deviceID: 22, name: "iPhone Microphone", transportType: 0),
        ]

        let resolved = AudioDevices.selectInputDevice(
            source: .iphone, preferBuiltIn: true, from: candidates, fallbackDefaultID: 10
        )

        XCTAssertEqual(resolved?.deviceID, 22)
        XCTAssertEqual(resolved?.actualSource, .iphone)
        XCTAssertEqual(resolved?.fellBackFromIPhone, false)
    }

    func testSelectIPhonePrefersContinuityTransportOverNameOnlyMatch() {
        let candidates = [
            InputDeviceCandidate(deviceID: 30, name: "Virtual iPhone Aggregate", transportType: kAudioDeviceTransportTypeVirtual),
            InputDeviceCandidate(deviceID: 31, name: "Continuity Mic", transportType: kAudioDeviceTransportTypeContinuityCaptureWireless),
        ]

        let resolved = AudioDevices.selectInputDevice(
            source: .iphone, preferBuiltIn: true, from: candidates, fallbackDefaultID: 30
        )

        XCTAssertEqual(resolved?.deviceID, 31)
        XCTAssertEqual(resolved?.actualSource, .iphone)
    }

    func testIPhoneFallbackToBuiltInWhenUnavailable() {
        let candidates = [
            InputDeviceCandidate(deviceID: 10, name: "MacBook Pro Microphone", transportType: kAudioDeviceTransportTypeBuiltIn),
            InputDeviceCandidate(deviceID: 40, name: "AirPods Pro", transportType: kAudioDeviceTransportTypeBluetooth),
        ]

        let resolved = AudioDevices.selectInputDevice(
            source: .iphone, preferBuiltIn: true, from: candidates, fallbackDefaultID: 40
        )

        XCTAssertEqual(resolved, ResolvedInputDevice(
            deviceID: 10,
            name: "MacBook Pro Microphone",
            actualSource: .standard,
            isBuiltIn: true,
            followsDefault: false,
            fellBackFromIPhone: true
        ))
    }

    func testIPhoneFallbackToSystemDefaultWhenPreferBuiltInFalse() {
        let candidates = [
            InputDeviceCandidate(deviceID: 10, name: "MacBook Pro Microphone", transportType: kAudioDeviceTransportTypeBuiltIn),
            InputDeviceCandidate(deviceID: 41, name: "USB Studio Mic", transportType: kAudioDeviceTransportTypeUSB),
        ]

        let resolved = AudioDevices.selectInputDevice(
            source: .iphone, preferBuiltIn: false, from: candidates, fallbackDefaultID: 41
        )

        XCTAssertEqual(resolved, ResolvedInputDevice(
            deviceID: 41,
            name: "USB Studio Mic",
            actualSource: .standard,
            isBuiltIn: false,
            followsDefault: true,
            fellBackFromIPhone: true
        ))
    }

    func testStandardSelectionUnchangedWhenIPhonePresent() {
        let candidates = [
            InputDeviceCandidate(deviceID: 20, name: "iPhone Microphone", transportType: kAudioDeviceTransportTypeContinuityCaptureWired),
            InputDeviceCandidate(deviceID: 10, name: "MacBook Pro Microphone", transportType: kAudioDeviceTransportTypeBuiltIn),
        ]

        let builtInResolved = AudioDevices.selectInputDevice(
            source: .standard, preferBuiltIn: true, from: candidates, fallbackDefaultID: 10
        )
        XCTAssertEqual(builtInResolved, ResolvedInputDevice(
            deviceID: 10,
            name: "MacBook Pro Microphone",
            actualSource: .standard,
            isBuiltIn: true,
            followsDefault: false,
            fellBackFromIPhone: false
        ))

        let defaultResolved = AudioDevices.selectInputDevice(
            source: .standard, preferBuiltIn: false, from: candidates, fallbackDefaultID: 10
        )
        XCTAssertEqual(defaultResolved?.deviceID, 10)
        XCTAssertEqual(defaultResolved?.followsDefault, true)
        XCTAssertEqual(defaultResolved?.fellBackFromIPhone, false)
    }

    func testSelectInputDeviceReturnsNilWhenNoCandidates() {
        XCTAssertNil(AudioDevices.selectInputDevice(source: .iphone, preferBuiltIn: true, from: []))
        XCTAssertNil(AudioDevices.selectInputDevice(source: .standard, preferBuiltIn: true, from: []))
    }

    // MARK: - Hotkey Classification (Plain F5 / Dictation vs ⌘F5)

    func testPlainDictationKeyPreservesStandardBehavior() {
        var swallowed: Set<Int64> = []

        let down = MicKeyMonitor.classify(
            type: .keyDown, keyCode: MicKeyMonitor.dictationKeyCode, flags: [], isAutorepeat: false, swallowedKeyCodes: &swallowed
        )
        XCTAssertEqual(down, MicKeyDecision(swallow: true, action: .standard))

        let rep = MicKeyMonitor.classify(
            type: .keyDown, keyCode: MicKeyMonitor.dictationKeyCode, flags: [], isAutorepeat: true, swallowedKeyCodes: &swallowed
        )
        XCTAssertEqual(rep, MicKeyDecision(swallow: true, action: nil))

        let up = MicKeyMonitor.classify(
            type: .keyUp, keyCode: MicKeyMonitor.dictationKeyCode, flags: [], isAutorepeat: false, swallowedKeyCodes: &swallowed
        )
        XCTAssertEqual(up, MicKeyDecision(swallow: true, action: nil))
    }

    func testCommandPlusDictationKeyTriggersIPhoneAndSwallows() {
        var swallowed: Set<Int64> = []

        let down = MicKeyMonitor.classify(
            type: .keyDown, keyCode: MicKeyMonitor.dictationKeyCode, flags: [.maskCommand], isAutorepeat: false, swallowedKeyCodes: &swallowed
        )
        XCTAssertEqual(down, MicKeyDecision(swallow: true, action: .iphone))

        let rep = MicKeyMonitor.classify(
            type: .keyDown, keyCode: MicKeyMonitor.dictationKeyCode, flags: [.maskCommand], isAutorepeat: true, swallowedKeyCodes: &swallowed
        )
        XCTAssertEqual(rep, MicKeyDecision(swallow: true, action: nil))

        let up = MicKeyMonitor.classify(
            type: .keyUp, keyCode: MicKeyMonitor.dictationKeyCode, flags: [.maskCommand], isAutorepeat: false, swallowedKeyCodes: &swallowed
        )
        XCTAssertEqual(up, MicKeyDecision(swallow: true, action: nil))
    }

    func testCommandPlusStandardF5TriggersIPhoneAndSwallowsBeforeVoiceOver() {
        var swallowed: Set<Int64> = []

        // macOS sets .maskSecondaryFn on F1-F12; it must still match ⌘F5 cleanly.
        let down = MicKeyMonitor.classify(
            type: .keyDown,
            keyCode: MicKeyMonitor.f5KeyCode,
            flags: [.maskCommand, .maskSecondaryFn],
            isAutorepeat: false,
            swallowedKeyCodes: &swallowed
        )
        XCTAssertEqual(down, MicKeyDecision(swallow: true, action: .iphone))

        let rep = MicKeyMonitor.classify(
            type: .keyDown,
            keyCode: MicKeyMonitor.f5KeyCode,
            flags: [.maskCommand, .maskSecondaryFn],
            isAutorepeat: true,
            swallowedKeyCodes: &swallowed
        )
        XCTAssertEqual(rep, MicKeyDecision(swallow: true, action: nil))

        // Release ⌘ BEFORE releasing F5: the orphaned F5 keyUp must still be swallowed.
        let upWithoutCmd = MicKeyMonitor.classify(
            type: .keyUp,
            keyCode: MicKeyMonitor.f5KeyCode,
            flags: [.maskSecondaryFn],
            isAutorepeat: false,
            swallowedKeyCodes: &swallowed
        )
        XCTAssertEqual(upWithoutCmd, MicKeyDecision(swallow: true, action: nil))
        XCTAssertTrue(swallowed.isEmpty)

        // Subsequent plain F5 must pass through untouched.
        let plainF5 = MicKeyMonitor.classify(
            type: .keyDown,
            keyCode: MicKeyMonitor.f5KeyCode,
            flags: [.maskSecondaryFn],
            isAutorepeat: false,
            swallowedKeyCodes: &swallowed
        )
        XCTAssertEqual(plainF5, MicKeyDecision(swallow: false, action: nil))
    }

    func testPlainStandardF5AndOtherModifierCombosPassThrough() {
        var swallowed: Set<Int64> = []

        // Plain standard F5 (keycode 96 without Command) -> untouched
        XCTAssertEqual(
            MicKeyMonitor.classify(type: .keyDown, keyCode: 96, flags: [], isAutorepeat: false, swallowedKeyCodes: &swallowed),
            MicKeyDecision(swallow: false, action: nil)
        )
        XCTAssertEqual(
            MicKeyMonitor.classify(type: .keyUp, keyCode: 96, flags: [], isAutorepeat: false, swallowedKeyCodes: &swallowed),
            MicKeyDecision(swallow: false, action: nil)
        )

        // ⌥⌘F5 (macOS Accessibility Shortcuts) -> untouched on both keycodes 96 and 176
        XCTAssertEqual(
            MicKeyMonitor.classify(type: .keyDown, keyCode: 96, flags: [.maskCommand, .maskAlternate], isAutorepeat: false, swallowedKeyCodes: &swallowed),
            MicKeyDecision(swallow: false, action: nil)
        )
        XCTAssertEqual(
            MicKeyMonitor.classify(type: .keyDown, keyCode: 176, flags: [.maskCommand, .maskAlternate], isAutorepeat: false, swallowedKeyCodes: &swallowed),
            MicKeyDecision(swallow: false, action: nil)
        )

        // ⇧⌘F5 -> untouched
        XCTAssertEqual(
            MicKeyMonitor.classify(type: .keyDown, keyCode: 96, flags: [.maskCommand, .maskShift], isAutorepeat: false, swallowedKeyCodes: &swallowed),
            MicKeyDecision(swallow: false, action: nil)
        )

        // Unrelated key (⌘V) -> untouched
        XCTAssertEqual(
            MicKeyMonitor.classify(type: .keyDown, keyCode: 9, flags: [.maskCommand], isAutorepeat: false, swallowedKeyCodes: &swallowed),
            MicKeyDecision(swallow: false, action: nil)
        )
    }

    // MARK: - AppState Routing (Idle vs Already Dictating)

    func testMicKeyRoutingIdleAndActive() {
        XCTAssertEqual(AppState.routeMicKey(.standard, isListening: false), .start(.standard))
        XCTAssertEqual(AppState.routeMicKey(.iphone, isListening: false), .start(.iphone))
        XCTAssertEqual(AppState.routeMicKey(.standard, isListening: true), .stop)
        XCTAssertEqual(AppState.routeMicKey(.iphone, isListening: true), .stop)
    }
}
