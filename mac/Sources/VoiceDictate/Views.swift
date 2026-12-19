import ServiceManagement
import SwiftUI

struct VoiceDictateApp: App {
    @StateObject private var state = AppState()

    var body: some Scene {
        Window("Voice Dictate", id: "main") {
            MainView()
                .environmentObject(state)
                .frame(minWidth: 460, minHeight: 560)
        }
        .windowResizability(.contentMinSize)

        MenuBarExtra {
            MenuContent().environmentObject(state)
        } label: {
            Image(systemName: state.wantsListening ? "mic.fill" : "mic.slash")
        }
    }
}

struct MenuContent: View {
    @EnvironmentObject var state: AppState
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        Text(statusTitle(state))
        if state.wantsListening {
            Button("Pause Listening") { state.stop() }
            Button(state.usingIPhoneMic
                   ? "Switch to Mac Mic"
                   : "Switch to iPhone Mic (⌘F5)") {
                state.switchMic(to: state.usingIPhoneMic ? .standard : .iphone)
            }
        } else {
            Button("Start Listening (F5)") { state.start(source: .standard) }
            Button("Start with iPhone Mic (⌘F5)") { state.start(source: .iphone) }
        }
        Divider()
        Button(state.voiceLockEnabled
               ? "✓ Voice Lock (Only My Voice)"
               : "Voice Lock (Off)") { state.toggleVoiceLock() }
        Button(state.duckMusicEnabled
               ? "✓ Duck Music While Speaking"
               : "Duck Music (Off)") { state.toggleDuckMusic() }
        Divider()
        Button("Open Voice Dictate") {
            openWindow(id: "main")
            NSApp.activate(ignoringOtherApps: true)
        }
        Button("Quit") { NSApp.terminate(nil) }.keyboardShortcut("q")
    }
}

@MainActor func statusTitle(_ state: AppState) -> String {
    if let m = state.fatalMessage { return m }
    if state.needsAPIKey { return "Add your OpenAI API key" }
    if state.wantsListening && !state.micGranted { return "Microphone access needed" }
    switch state.status {
    case .stopped: return "Paused"
    case .connecting: return "Connecting…"
    case .loadingModel: return "Loading speech model…"
    case .listening:
        let base = state.speaking ? "Hearing you…" : "Listening"
        if state.usingIPhoneMic { return "\(base) (iPhone)" }
        if state.iphoneFallbackNotice { return "\(base) (Mac — iPhone unavailable)" }
        return base
    case .reconnecting: return "Reconnecting…"
    case .error(let e): return e
    }
}

struct MainView: View {
    @EnvironmentObject var state: AppState
    @State private var showSettings = false

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider()
            if needsSetup { setup; Divider() }
            transcripts
            Divider()
            DisclosureGroup("Settings", isExpanded: $showSettings) { SettingsView() }
                .padding(14)
        }
    }

    private var needsSetup: Bool {
        state.needsAPIKey || !state.micGranted || !state.accessibilityGranted || !state.micKeyActive
    }

    private var color: Color {
        guard state.wantsListening else { return .secondary }
        switch state.status {
        case .listening: return .red
        case .connecting, .reconnecting, .loadingModel: return .orange
        case .error: return .yellow
        case .stopped: return .secondary
        }
    }

    private var header: some View {
        HStack(spacing: 16) {
            ZStack {
                Circle().fill(color.opacity(0.18)).frame(width: 64, height: 64)
                    .scaleEffect(state.speaking ? 1.15 : 1)
                    .animation(.easeOut(duration: 0.2), value: state.speaking)
                Image(systemName: state.wantsListening ? "mic.fill" : "mic.slash.fill")
                    .font(.system(size: 26, weight: .semibold))
                    .foregroundStyle(color)
            }
            VStack(alignment: .leading, spacing: 4) {
                Text(statusTitle(state)).font(.title2.weight(.semibold)).lineLimit(2)
                Text(state.wantsListening ? "Speak anywhere — text is typed where your cursor is."
                                          : "Press F5 to start, or ⌘F5 for iPhone mic.")
                    .font(.callout).foregroundStyle(.secondary)
                HStack(spacing: 8) {
                    if state.usingIPhoneMic {
                        Label(state.activeMicName.isEmpty ? "iPhone Mic" : state.activeMicName, systemImage: "iphone")
                            .font(.caption.weight(.medium))
                            .foregroundStyle(.cyan)
                    } else if state.wantsListening && state.iphoneFallbackNotice {
                        Label("iPhone unavailable — Mac mic", systemImage: "iphone.slash")
                            .font(.caption.weight(.medium))
                            .foregroundStyle(.orange)
                    }
                    if state.voiceLockEnabled && state.voiceLockEnrolled && state.voiceLockModelReady {
                        let recentReject = state.lastRejectedAt.map { Date().timeIntervalSince($0) < 3.0 } ?? false
                        Label(recentReject ? "Ignored other voice" : "Voice Lock (\(state.voiceLockSamples))",
                              systemImage: recentReject ? "person.crop.circle.badge.xmark" : "person.wave.2.fill")
                            .font(.caption.weight(.medium))
                            .foregroundStyle(recentReject ? .orange : .green)
                    }
                    if state.duckMusicEnabled {
                        Label("Auto-duck", systemImage: "speaker.wave.1.fill")
                            .font(.caption.weight(.medium))
                            .foregroundStyle(.secondary)
                    }
                }
            }
            Spacer()
            Button(state.wantsListening ? "Pause" : "Start") { state.toggle() }
                .controlSize(.large)
                .disabled(state.needsAPIKey)
        }
        .padding(18)
    }

    private var setup: some View {
        VStack(alignment: .leading, spacing: 10) {
            if state.needsAPIKey { APIKeyField() }
            if !state.micGranted {
                SetupRow(ok: false, title: "Microphone access", detail: "Needed to hear you.",
                         action: "Open Settings") { Permissions.openMicrophoneSettings() }
            }
            if !state.accessibilityGranted {
                SetupRow(ok: false, title: "Accessibility access",
                         detail: "Needed to paste text and use the F5 key. Turn on Voice Dictate in the list.",
                         action: "Open Settings") { Permissions.openAccessibilitySettings() }
            } else if !state.micKeyActive {
                SetupRow(ok: false, title: "F5 key not active",
                         detail: "Quit and reopen Voice Dictate after granting Accessibility.",
                         action: nil, perform: {})
            }
        }
        .padding(14)
        .background(Color.yellow.opacity(0.08))
    }

    private var transcripts: some View {
        Group {
            if state.recent.isEmpty {
                VStack(spacing: 6) {
                    Spacer()
                    Text("Nothing dictated yet").foregroundStyle(.secondary)
                    Text("Tip: turn off Apple's Dictation shortcut in Keyboard settings so only Voice Dictate uses F5.")
                        .font(.caption).foregroundStyle(.tertiary).multilineTextAlignment(.center)
                        .padding(.horizontal, 30)
                    Button("Keyboard Settings…") { Permissions.openKeyboardSettings() }
                        .buttonStyle(.link).font(.caption)
                    Spacer()
                }
                .frame(maxWidth: .infinity)
            } else {
                List(state.recent) { entry in
                    VStack(alignment: .leading, spacing: 2) {
                        Text(entry.text).textSelection(.enabled)
                        HStack(spacing: 8) {
                            Text(entry.date, style: .time)
                            if let ms = entry.latencyMs { Text("\(Int(ms)) ms") }
                        }
                        .font(.caption2).foregroundStyle(.secondary)
                    }
                    .padding(.vertical, 2)
                }
                .listStyle(.inset)
            }
        }
        .frame(maxHeight: .infinity)
    }
}

struct SetupRow: View {
    let ok: Bool
    let title: String
    let detail: String
    let action: String?
    let perform: () -> Void

    var body: some View {
        HStack(alignment: .top) {
            Image(systemName: ok ? "checkmark.circle.fill" : "exclamationmark.circle.fill")
                .foregroundStyle(ok ? .green : .orange)
            VStack(alignment: .leading, spacing: 2) {
                Text(title).fontWeight(.medium)
                Text(detail).font(.caption).foregroundStyle(.secondary)
            }
            Spacer()
            if let action { Button(action, action: perform) }
        }
    }
}

struct APIKeyField: View {
    @EnvironmentObject var state: AppState
    @State private var key = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(state.hasAPIKey ? "Replace OpenAI API key" : "OpenAI API key").fontWeight(.medium)
            HStack {
                SecureField("sk-…", text: $key).textFieldStyle(.roundedBorder)
                Button("Save") { state.saveAPIKey(key); key = "" }.disabled(key.isEmpty)
            }
            Text(state.keySaveFailed ? "Couldn't save to the Keychain; it will be forgotten when the app quits."
                                     : "Stored in your macOS Keychain.")
                .font(.caption).foregroundStyle(state.keySaveFailed ? .orange : .secondary)
        }
    }
}

struct SettingsView: View {
    @EnvironmentObject var state: AppState
    typealias K = DictationSettings.Key
    private static let d = DictationSettings()

    @AppStorage(K.engine) private var engine = d.engine
    @AppStorage(K.model) private var model = d.model
    @AppStorage(K.delay) private var delay = d.delay
    @AppStorage(K.language) private var language = d.language
    @AppStorage(K.prompt) private var prompt = d.prompt
    @AppStorage(K.vadThreshold) private var threshold = Double(d.vadThreshold)
    @AppStorage(K.silenceMs) private var silenceMs = d.silenceMs
    @AppStorage(K.autoPaste) private var autoPaste = d.autoPaste
    @AppStorage(K.restoreClipboard) private var restoreClipboard = d.restoreClipboard
    @AppStorage(K.sendCommand) private var sendCommand = d.sendCommand
    @AppStorage(K.noiseReduction) private var noiseReduction = d.noiseReduction
    @AppStorage(K.preferBuiltInMic) private var builtIn = d.preferBuiltInMic
    @AppStorage(K.voiceLock) private var voiceLock = d.voiceLock
    @AppStorage(K.voiceLockThreshold) private var voiceLockThreshold = Double(d.voiceLockThreshold)
    @AppStorage(K.duckMusic) private var duckMusic = d.duckMusic
    @AppStorage(K.duckPercent) private var duckPercent = d.duckPercent
    @AppStorage(K.showNotchIndicator) private var showNotchIndicator = d.showNotchIndicator

    var body: some View {
        Form {
            Picker("Transcription", selection: $engine) {
                Text("On this Mac (Parakeet) — free, offline").tag("local")
                Text("OpenAI — cloud").tag("openai")
            }
            if engine == "openai" {
            Picker("OpenAI model", selection: $model) {
                ForEach(DictationSettings.models, id: \.self) { Text($0) }
            }
            }
            if engine == "openai" && model == "gpt-live-transcribe" {
                Picker("Speed vs accuracy", selection: $delay) {
                    ForEach(DictationSettings.delays, id: \.self) { Text($0) }
                }
            }
            if engine == "openai" {
                TextField("Language (blank = auto)", text: $language)
                TextField("Vocabulary hint (optional)", text: $prompt)
            }
            Stepper("Pause before sending: \(silenceMs) ms", value: $silenceMs, in: 100...2000, step: 50)
            HStack {
                Text("Speech sensitivity")
                Slider(value: $threshold, in: 0.2...0.9)
                Text(String(format: "%.2f", threshold)).monospacedDigit().frame(width: 36)
            }
            Toggle("Use built-in microphone", isOn: $builtIn)
            Toggle("Voice Lock — only transcribe my voice", isOn: $voiceLock)
            if voiceLock {
                HStack {
                    Text("Voice Lock strictness")
                    Slider(value: $voiceLockThreshold, in: 0.30...0.65, step: 0.02)
                    Text(String(format: "%.2f", voiceLockThreshold)).monospacedDigit().frame(width: 38)
                }
                HStack {
                    Text(state.isEnrollingVoice
                         ? "Speak \(state.enrollTarget - state.enrollCollected) natural sentence(s) into Mac mic (\(state.enrollCollected)/\(state.enrollTarget))…"
                         : state.voiceLockModelReady && state.voiceLockEnrolled
                           ? "Synced with Jarvis voiceprint (\(state.voiceLockSamples) samples)."
                           : "Enroll your voice below or in Jarvis to activate.")
                        .font(.caption).foregroundStyle(state.isEnrollingVoice ? .orange : .secondary)
                    Spacer()
                    Button(state.isEnrollingVoice ? "Cancel" : "Add Mac Mic Samples") {
                        state.toggleVoiceEnrollment()
                    }
                    .controlSize(.small)
                }
            }
            Toggle("Duck Spotify / Music / YouTube while speaking", isOn: $duckMusic)
            if duckMusic {
                HStack {
                    Text("Music level while dictating")
                    Slider(value: Binding(
                        get: { Double(duckPercent) },
                        set: { duckPercent = Int($0.rounded()) }
                    ), in: 15...80, step: 5)
                    Text("\(duckPercent)%").monospacedDigit().frame(width: 38)
                }
            }
            if engine == "openai" {
                Toggle("OpenAI noise reduction (can drop \"s\" sounds on short words)", isOn: Binding(
                    get: { noiseReduction != "off" }, set: { noiseReduction = $0 ? "auto" : "off" }))
            }
            Toggle("Show floating notch indicator (visible in full-screen)", isOn: $showNotchIndicator)
            Toggle("Paste automatically", isOn: $autoPaste)
            Toggle("Restore my clipboard after pasting", isOn: $restoreClipboard)
            Toggle("Say \"send\" on its own to press Enter", isOn: $sendCommand)
            Toggle("Open at login", isOn: Binding(
                get: { state.launchAtLogin }, set: { state.setLaunchAtLogin($0) }))
            if state.launchNeedsApproval {
                Button("Approve in Login Items settings…") { SMAppService.openSystemSettingsLoginItems() }
                    .buttonStyle(.link).font(.caption)
            }
            if state.usesOpenAI && state.hasAPIKey { APIKeyField() }
            Button("Show log file") { NSWorkspace.shared.activateFileViewerSelecting([Log.url]) }
                .buttonStyle(.link)
        }
        .formStyle(.grouped)
        .scrollDisabled(true)
    }
}
