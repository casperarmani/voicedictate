import AVFoundation
import AppKit
import ServiceManagement
import SwiftUI

struct TranscriptEntry: Identifiable {
    let id = UUID()
    let text: String
    let latencyMs: Double?
    let date = Date()
}

enum MicKeyRoute: Equatable, Sendable {
    case start(MicSource)
    case stop
}

@MainActor
final class AppState: ObservableObject {
    @Published var status: EngineStatus = .stopped
    @Published var wantsListening = false
    @Published var speaking = false
    @Published var recent: [TranscriptEntry] = []
    @Published var hasAPIKey = false
    @Published var usesOpenAI = DictationSettings.load().engine == "openai"
    /// An API key is only required when transcribing with OpenAI.
    var needsAPIKey: Bool { usesOpenAI && !hasAPIKey }
    @Published var micGranted = AVCaptureDevice.authorizationStatus(for: .audio) == .authorized
    @Published var accessibilityGranted = Permissions.accessibility
    @Published var micKeyActive = false
    @Published var launchAtLogin = SMAppService.mainApp.status == .enabled
    @Published var launchNeedsApproval = SMAppService.mainApp.status == .requiresApproval
    @Published var keySaveFailed = false
    @Published var fatalMessage: String?
    @Published var voiceLockEnabled = DictationSettings.load().voiceLock
    @Published var voiceLockEnrolled = false
    @Published var voiceLockSamples = 0
    @Published var voiceLockModelReady = false
    @Published var lastRejectedAt: Date?
    @Published var duckMusicEnabled = DictationSettings.load().duckMusic
    @Published var isEnrollingVoice = false
    @Published var enrollCollected = 0
    @Published var enrollTarget = 3
    @Published var activeMicSource: MicSource = .standard
    @Published var activeMicName = ""
    @Published var iphoneFallbackNotice = false
    var usingIPhoneMic: Bool { wantsListening && activeMicSource == .iphone }

    private var engine: DictationEngine?
    private let paster = Paster()
    private let micKey = MicKeyMonitor()
    private let ducker = MusicDucker()
    private let notchHUD = DictationNotchHUD()
    private var duckRestoreWork: DispatchWorkItem?
    private var fallbackNoticeWork: DispatchWorkItem?
    private var verifiedSpeaking = false
    private var settings = DictationSettings.load()
    private var pollTimer: Timer?
    private var settingsDebounce: DispatchWorkItem?
    private var apiKey: String?

    init() {
        micKey.onPress = { [weak self] action in self?.handleMicKey(action) }

        // build.sh passes the key from .env at launch; keep a copy in the Keychain so later
        // launches (Dock, login) have it. Items the app writes itself never prompt.
        let stored = Keychain.load()
        if let env = ProcessInfo.processInfo.environment["OPENAI_API_KEY"], !env.isEmpty {
            if env != stored { Keychain.save(env) }
            apiKey = env
        } else {
            apiKey = stored
        }
        hasAPIKey = apiKey != nil

        guard let url = SileroVAD.bundledModelURL(), let vad = try? SileroVAD(modelURL: url) else {
            fatalMessage = "The speech detector model is missing from the app bundle. Rebuild with mac/build.sh."
            return
        }
        let engine = DictationEngine(apiKey: apiKey ?? "", settings: settings, vad: vad)
        engine.onStatus = { [weak self] s in self?.status = s }
        engine.onSpeaking = { [weak self] isSpeaking in
            self?.speaking = isSpeaking
            self?.syncNotchHUD()
        }
        engine.onVerifiedSpeaking = { [weak self] isVerifiedSpeaking in
            guard let self else { return }
            self.verifiedSpeaking = isVerifiedSpeaking
            self.handleSpeakingForDucking(isVerifiedSpeaking)
            self.syncNotchHUD()
        }
        engine.onTranscript = { [weak self] text, latency in self?.deliver(text, latency) }
        engine.onMicInfo = { [weak self] info in self?.applyMicInfo(info) }
        engine.onSpeakerRejected = { [weak self] _, _ in
            guard let self else { return }
            let stamp = Date()
            self.lastRejectedAt = stamp
            self.syncNotchHUD()
            DispatchQueue.main.asyncAfter(deadline: .now() + 2.0) { [weak self] in
                if self?.lastRejectedAt == stamp {
                    self?.lastRejectedAt = nil
                    self?.syncNotchHUD()
                }
            }
        }
        engine.onEnrollProgress = { [weak self] collected, target, done in
            guard let self else { return }
            self.enrollCollected = collected
            self.enrollTarget = target
            self.isEnrollingVoice = !done && target > 0 && collected < target
            if done {
                self.isEnrollingVoice = false
                NSSound(named: "Glass")?.play()
                self.engine?.speaker.getStatus { [weak self] st in
                    self?.applyVoiceLockStatus(st)
                }
            }
        }
        self.engine = engine

        ducker.configure(enabled: settings.duckMusic, duckPercent: settings.duckPercent)
        engine.speaker.prepare { [weak self] st in
            self?.applyVoiceLockStatus(st)
        }

        NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didWakeNotification, object: nil, queue: .main
        ) { [weak self] _ in
            Task { @MainActor in self?.engine?.handleWake() }
        }
        NotificationCenter.default.addObserver(
            forName: NSApplication.willTerminateNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.notchHUD.hideImmediately()
                self?.ducker.restoreSync()
            }
        }
        NotificationCenter.default.addObserver(
            forName: UserDefaults.didChangeNotification, object: nil, queue: .main
        ) { [weak self] _ in
            Task { @MainActor in self?.scheduleSettingsCheck() }
        }

        if !accessibilityGranted { Permissions.promptAccessibility() }
        startMicKeyIfPossible()
        // Permissions can be granted while the app runs; pick that up without a relaunch.
        pollTimer = Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.refreshPermissions() }
        }

        // Like the old script: opening the app starts listening (deferred off @StateObject init
        // so secondary NSPanel/NSHostingView creation never nests inside SwiftUI's initial graph pass).
        DispatchQueue.main.async { [weak self] in
            self?.start()
        }
    }

    // MARK: - Controls

    nonisolated static func routeMicKey(_ action: MicKeyAction, isListening: Bool) -> MicKeyRoute {
        if isListening { return .stop }
        switch action {
        case .standard: return .start(.standard)
        case .iphone: return .start(.iphone)
        }
    }

    func handleMicKey(_ action: MicKeyAction) {
        switch Self.routeMicKey(action, isListening: wantsListening) {
        case .stop: stop()
        case .start(let source): start(source: source)
        }
    }

    func toggle() { wantsListening ? stop() : start(source: .standard) }

    func start(source: MicSource = .standard) {
        guard let engine else { return }
        guard !needsAPIKey else { wantsListening = false; return }
        switch AVCaptureDevice.authorizationStatus(for: .audio) {
        case .authorized:
            micGranted = true
            wantsListening = true
            activeMicSource = source
            fallbackNoticeWork?.cancel()
            fallbackNoticeWork = nil
            iphoneFallbackNotice = false
            engine.start(micSource: source)
            syncNotchHUD()
            NSSound(named: "Pop")?.play()
        case .notDetermined:
            AVCaptureDevice.requestAccess(for: .audio) { granted in
                Task { @MainActor in
                    self.micGranted = granted
                    if granted { self.start(source: source) }
                }
            }
        default:
            micGranted = false
            wantsListening = false
        }
    }

    func switchMic(to source: MicSource) {
        if !wantsListening {
            start(source: source)
            return
        }
        activeMicSource = source
        fallbackNoticeWork?.cancel()
        fallbackNoticeWork = nil
        iphoneFallbackNotice = false
        engine?.switchMic(to: source)
        syncNotchHUD()
    }

    func stop() {
        wantsListening = false
        verifiedSpeaking = false
        activeMicSource = .standard
        fallbackNoticeWork?.cancel()
        fallbackNoticeWork = nil
        iphoneFallbackNotice = false
        duckRestoreWork?.cancel()
        duckRestoreWork = nil
        engine?.stop()
        ducker.restore()
        syncNotchHUD()
        NSSound(named: "Pop")?.play()
    }

    private func applyMicInfo(_ info: ActiveMicInfo) {
        guard wantsListening else { return }
        activeMicSource = info.actual
        activeMicName = info.deviceName
        fallbackNoticeWork?.cancel()
        fallbackNoticeWork = nil
        if info.fellBackFromIPhone {
            iphoneFallbackNotice = true
            let work = DispatchWorkItem { [weak self] in
                guard let self else { return }
                self.iphoneFallbackNotice = false
                self.syncNotchHUD()
            }
            fallbackNoticeWork = work
            DispatchQueue.main.asyncAfter(deadline: .now() + 3.0, execute: work)
        } else {
            iphoneFallbackNotice = false
        }
        syncNotchHUD()
    }

    private func syncNotchHUD() {
        let show = settings.showNotchIndicator && wantsListening
        let rejected = lastRejectedAt != nil
        notchHUD.update(
            visible: show,
            speaking: verifiedSpeaking || (speaking && !settings.voiceLock),
            rejected: rejected,
            isIPhone: usingIPhoneMic,
            fallbackNotice: iphoneFallbackNotice
        )
    }

    func toggleVoiceEnrollment() {
        if isEnrollingVoice {
            isEnrollingVoice = false
            engine?.cancelVoiceEnrollment()
        } else {
            if !wantsListening { start() }
            isEnrollingVoice = true
            enrollCollected = 0
            enrollTarget = 3
            engine?.beginVoiceEnrollment(targetSamples: 3)
        }
    }

    private func handleSpeakingForDucking(_ isSpeaking: Bool) {
        guard settings.duckMusic else { return }
        if isSpeaking {
            duckRestoreWork?.cancel()
            duckRestoreWork = nil
            ducker.duck()
        } else {
            scheduleDuckRestore(delay: 2.2)
        }
    }

    private func scheduleDuckRestore(delay: TimeInterval) {
        duckRestoreWork?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self, !self.verifiedSpeaking else { return }
            self.ducker.restore()
        }
        duckRestoreWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
    }

    func toggleVoiceLock() {
        let next = !voiceLockEnabled
        UserDefaults.standard.set(next, forKey: DictationSettings.Key.voiceLock)
        settingsChanged()
    }

    func toggleDuckMusic() {
        let next = !duckMusicEnabled
        UserDefaults.standard.set(next, forKey: DictationSettings.Key.duckMusic)
        settingsChanged()
    }

    private func applyVoiceLockStatus(_ st: SpeakerVerifier.Status) {
        voiceLockModelReady = st.modelReady
        voiceLockEnrolled = st.enrolled
        voiceLockSamples = st.sampleCount
    }

    func saveAPIKey(_ key: String) {
        let trimmed = key.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        keySaveFailed = !Keychain.save(trimmed)
        apiKey = trimmed
        hasAPIKey = true
        engine?.update(settings: settings, apiKey: trimmed)
        if !wantsListening { start() }
    }

    func setLaunchAtLogin(_ on: Bool) {
        do {
            if on { try SMAppService.mainApp.register() } else { try SMAppService.mainApp.unregister() }
        } catch {
            Log.warn("[Login] \(error.localizedDescription)")
        }
        launchAtLogin = SMAppService.mainApp.status == .enabled
        launchNeedsApproval = SMAppService.mainApp.status == .requiresApproval
        if launchNeedsApproval { SMAppService.openSystemSettingsLoginItems() }
    }

    // MARK: - Internals

    private func deliver(_ text: String, _ latency: Double?) {
        let isSend = settings.sendCommand && settings.autoPaste && DictationSettings.isSendCommand(text)
        recent.insert(TranscriptEntry(text: isSend ? "⏎ Enter" : text, latencyMs: latency), at: 0)
        if recent.count > 30 { recent.removeLast(recent.count - 30) }
        if isSend {
            Log.info("[Paste] Heard \"\(text)\" → pressing Enter")
            paster.pressEnter()
        } else {
            paster.deliver(text, autoPaste: settings.autoPaste, restoreClipboard: settings.restoreClipboard)
        }
    }

    /// Text fields write on every keystroke; wait until typing pauses before applying.
    private func scheduleSettingsCheck() {
        settingsDebounce?.cancel()
        let work = DispatchWorkItem { [weak self] in self?.settingsChanged() }
        settingsDebounce = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.8, execute: work)
    }

    private func settingsChanged() {
        let new = DictationSettings.load()
        guard new != settings else { return }
        settings = new
        usesOpenAI = new.engine == "openai"
        voiceLockEnabled = new.voiceLock
        duckMusicEnabled = new.duckMusic
        ducker.configure(enabled: new.duckMusic, duckPercent: new.duckPercent)
        if !new.duckMusic {
            duckRestoreWork?.cancel()
            duckRestoreWork = nil
            ducker.restore()
        }
        engine?.update(settings: new, apiKey: apiKey ?? "")
        engine?.speaker.getStatus { [weak self] st in
            self?.applyVoiceLockStatus(st)
        }
        syncNotchHUD()
    }

    private func refreshPermissions() {
        let wasGranted = accessibilityGranted
        accessibilityGranted = Permissions.accessibility
        if wasGranted && !accessibilityGranted { micKey.stop() }
        launchAtLogin = SMAppService.mainApp.status == .enabled
        launchNeedsApproval = SMAppService.mainApp.status == .requiresApproval
        micGranted = AVCaptureDevice.authorizationStatus(for: .audio) == .authorized
        startMicKeyIfPossible()
        micKeyActive = micKey.isActive
    }

    private func startMicKeyIfPossible() {
        if accessibilityGranted { micKey.start() }
        micKeyActive = micKey.isActive
    }
}
