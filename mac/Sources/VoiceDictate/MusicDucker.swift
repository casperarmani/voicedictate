import Foundation

/// Smoothly ducks Spotify, Apple Music, and Google Chrome media tabs (YouTube, SoundCloud,
/// Spotify Web) while Voice Dictate is actively listening, and smoothly restores them on pause
/// or quit — unless the user manually adjusted volume in the meantime.
///
/// Mirrors neon-jarvis's `MusicDucker` safely: checks `if application "..." is running` before
/// touching any app so it NEVER launches Spotify/Music/Chrome.
final class MusicDucker: @unchecked Sendable {
    private struct DuckedApp {
        let app: String
        let originalVol: Int
        let duckedVol: Int
    }

    private let queue = DispatchQueue(label: "vd.music-ducker", qos: .userInitiated)
    private let chromeQueue = DispatchQueue(label: "vd.music-ducker.chrome", qos: .utility)
    private var enabled = true
    private var duckRatio = 0.56        // matches Mac Jarvis perceptual slider (56%)
    private let minVolume = 26          // warm & audible floor matching Mac Jarvis
    private let duckSteps = 6
    private let duckStepDelaySec = 0.020
    private let restoreSteps = 8
    private let restoreStepDelaySec = 0.030
    private let overrideTolerance = 5

    private var ducked = false
    private var duckedApps: [DuckedApp] = []
    private var duckedChrome = false

    func configure(enabled: Bool, duckPercent: Int) {
        queue.async {
            let clamped = max(15, min(85, duckPercent))
            let ratio = Double(clamped) / 100.0
            let wasEnabled = self.enabled
            self.enabled = enabled
            self.duckRatio = ratio
            if wasEnabled && !enabled && self.ducked {
                self.restoreLocked()
            }
        }
    }

    func duck() {
        queue.async {
            guard self.enabled, !self.ducked else { return }
            self.ducked = true
            self.duckLocked()
        }
    }

    func restore() {
        queue.async {
            guard self.ducked else { return }
            self.restoreLocked()
        }
    }

    /// Synchronous best-effort restore for app termination so music isn't left lowered.
    func restoreSync() {
        queue.sync {
            guard self.ducked else { return }
            self.restoreLocked()
        }
    }

    // MARK: - AppleScript execution (serialized on `queue`)

    private func duckLocked() {
        // Duck Spotify & Apple Music FIRST with zero Chrome tab-iteration latency (~150 ms)
        let appScript = Self.buildDuckScript(
            duckRatio: duckRatio,
            minVolume: minVolume,
            steps: duckSteps,
            stepDelaySec: duckStepDelaySec,
            includeChrome: false
        )
        // Duck Chrome media tabs (YouTube / YouTube Music / SoundCloud) concurrently so
        // having many Chrome tabs never delays Spotify's volume glide!
        let ratioCopy = duckRatio
        let minCopy = minVolume
        let stepsCopy = duckSteps
        let delayCopy = duckStepDelaySec
        chromeQueue.async { [weak self] in
            let chromeScript = Self.buildChromeOnlyDuckScript(
                duckRatio: ratioCopy,
                minVolume: minCopy,
                steps: stepsCopy,
                stepDelaySec: delayCopy
            )
            let cOut = Self.runOsascript(chromeScript)
            if cOut.contains("Chrome:"), !cOut.contains("js_disabled") {
                self?.queue.async {
                    guard let self, self.ducked else { return }
                    self.duckedChrome = true
                    Log.info("[Duck] Lowered Chrome")
                }
            }
        }

        let out = Self.runOsascript(appScript)
        var apps: [DuckedApp] = []
        for rawLine in out.split(whereSeparator: \.isNewline) {
            let parts = rawLine.split(separator: ":").map(String.init)
            if parts.count >= 3,
               let orig = Int(parts[1]),
               let target = Int(parts[2]) {
                apps.append(DuckedApp(app: parts[0], originalVol: orig, duckedVol: target))
            }
        }
        duckedApps = apps
        if !apps.isEmpty {
            let names = apps.map { "\($0.app) \($0.originalVol)→\($0.duckedVol)" }
            Log.info("[Duck] Lowered \(names.joined(separator: ", "))")
        }
    }

    private func restoreLocked() {
        let apps = duckedApps
        let chrome = duckedChrome
        ducked = false
        duckedApps = []
        duckedChrome = false
        guard !apps.isEmpty || chrome else { return }
        if chrome {
            let stepsCopy = restoreSteps
            let delayCopy = restoreStepDelaySec
            chromeQueue.async {
                let cScript = Self.buildChromeOnlyRestoreScript(steps: stepsCopy, stepDelaySec: delayCopy)
                let cOut = Self.runOsascript(cScript)
                if !cOut.isEmpty { Log.info("[Duck] Restore: Chrome:restored") }
            }
        }
        if !apps.isEmpty {
            let script = Self.buildRestoreScript(
                apps: apps,
                restoreChrome: false,
                steps: restoreSteps,
                stepDelaySec: restoreStepDelaySec,
                tolerance: overrideTolerance
            )
            let out = Self.runOsascript(script)
            if !out.isEmpty {
                let summary = out.split(whereSeparator: \.isNewline).joined(separator: ", ")
                Log.info("[Duck] Restore: \(summary)")
            }
        }
    }

    private static func runOsascript(_ script: String) -> String {
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
        proc.arguments = ["-e", script]
        let pipe = Pipe()
        proc.standardOutput = pipe
        proc.standardError = FileHandle.nullDevice
        do {
            try proc.run()
        } catch {
            return ""
        }
        let deadline = Date().addingTimeInterval(3.0)
        while proc.isRunning && Date() < deadline {
            Thread.sleep(forTimeInterval: 0.02)
        }
        if proc.isRunning {
            proc.terminate()
            return ""
        }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        return (String(data: data, encoding: .utf8) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static let chromeDomains = [
        "youtube.com",
        "music.youtube.com",
        "soundcloud.com",
        "open.spotify.com",
    ]

    private static func escapeForAppleScript(_ s: String) -> String {
        s.replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
    }

    private static func buildChromeDuckJs(duckRatio: Double, rampMs: Int) -> String {
        let ratio = max(0.05, min(1.0, duckRatio))
        let chromeRatio = max(0.12, min(0.85, pow(ratio, 2.25)))
        let rStr = String(format: "%.3f", chromeRatio)
        let ms = max(50, rampMs)
        return
            "(function(r,m,ms){" +
            "var els=document.querySelectorAll('video,audio'),c=0;" +
            "for(var i=0;i<els.length;i++){" +
            "var e=els[i];" +
            "if(!e.paused&&!e.ended&&!e.muted&&e.volume>0.04){" +
            "var o=typeof e.__vdOrigVol==='number'?e.__vdOrigVol:e.volume;" +
            "var t=Math.max(m,Math.min(o,o*r));" +
            "if(t>=o-0.005)continue;" +
            "e.__vdOrigVol=o;e.__vdDuckedVol=t;" +
            "if(e.__vdFadeTimer)clearInterval(e.__vdFadeTimer);" +
            "(function(n,f,to){var st=8,k=0;n.__vdFadeTimer=setInterval(function(){" +
            "k++;n.volume=Math.max(0,Math.min(1,f+((to-f)*k/st)));" +
            "if(k>=st){clearInterval(n.__vdFadeTimer);n.__vdFadeTimer=null;}" +
            "},Math.max(12,Math.round(ms/st)));})(e,e.volume,t);" +
            "c++;}}return c;" +
            "})(\(rStr),0.040,\(ms));"
    }

    private static func buildChromeRestoreJs(rampMs: Int) -> String {
        let ms = max(50, rampMs)
        return
            "(function(ms){" +
            "var els=document.querySelectorAll('video,audio'),c=0;" +
            "for(var i=0;i<els.length;i++){" +
            "var e=els[i];" +
            "if(typeof e.__vdOrigVol==='number'){" +
            "var o=e.__vdOrigVol;" +
            "var d=typeof e.__vdDuckedVol==='number'?e.__vdDuckedVol:e.volume;" +
            "var f=Boolean(e.__vdFadeTimer);" +
            "if(e.__vdFadeTimer){clearInterval(e.__vdFadeTimer);e.__vdFadeTimer=null;}" +
            "delete e.__vdOrigVol;delete e.__vdDuckedVol;" +
            "var tol=Math.max(0.03,d*0.35);" +
            "if(f||Math.abs(e.volume-d)<=tol){" +
            "(function(n,fr,to){var st=12,k=0;n.__vdFadeTimer=setInterval(function(){" +
            "k++;n.volume=Math.max(0,Math.min(1,fr+((to-fr)*k/st)));" +
            "if(k>=st){clearInterval(n.__vdFadeTimer);n.__vdFadeTimer=null;}" +
            "},Math.max(12,Math.round(ms/st)));})(e,e.volume,o);" +
            "c++;}}}return c;" +
            "})(\(ms));"
    }

    private static func buildDuckScript(
        duckRatio: Double,
        minVolume: Int,
        steps: Int,
        stepDelaySec: Double,
        includeChrome: Bool = true
    ) -> String {
        let rampMs = Int(Double(steps) * stepDelaySec * 1000.0)
        let delayStr = String(format: "%.3f", stepDelaySec)
        let ratioStr = String(format: "%.3f", duckRatio)

        func appBlock(_ app: String) -> String {
            """
            if application "\(app)" is running then
              try
                tell application "\(app)"
                  if player state is playing then
                    set v0 to sound volume
                    if v0 > \(minVolume) then
                      set targetVol to round (v0 * \(ratioStr))
                      if targetVol < \(minVolume) then set targetVol to \(minVolume)
                      if targetVol < v0 then
                        repeat with i from 1 to \(steps)
                          set nextVol to round (v0 + ((targetVol - v0) * i / \(steps)))
                          set sound volume to nextVol
                          delay \(delayStr)
                        end repeat
                        set end of results to "\(app):" & (v0 as text) & ":" & (targetVol as text)
                      end if
                    end if
                  end if
                end tell
              end try
            end if
            """
        }

        let chromeBlock = includeChrome ? buildChromeOnlyDuckBlock(duckRatio: duckRatio, rampMs: rampMs) : ""

        return """
        set results to {}
        \(appBlock("Spotify"))
        \(appBlock("Music"))
        \(chromeBlock)
        set AppleScript's text item delimiters to linefeed
        return results as text
        """
    }

    private static func buildChromeOnlyDuckScript(
        duckRatio: Double,
        minVolume: Int,
        steps: Int,
        stepDelaySec: Double
    ) -> String {
        let rampMs = Int(Double(steps) * stepDelaySec * 1000.0)
        return """
        set results to {}
        \(buildChromeOnlyDuckBlock(duckRatio: duckRatio, rampMs: rampMs))
        set AppleScript's text item delimiters to linefeed
        return results as text
        """
    }

    private static func buildChromeOnlyDuckBlock(duckRatio: Double, rampMs: Int) -> String {
        let urlCond = chromeDomains.map { "u contains \"\($0)\"" }.joined(separator: " or ")
        let chromeJs = escapeForAppleScript(buildChromeDuckJs(duckRatio: duckRatio, rampMs: rampMs))
        return """
        if application "Google Chrome" is running then
          try
            tell application "Google Chrome"
              set chromeDucked to 0
              repeat with w in windows
                repeat with t in tabs of w
                  set u to URL of t
                  if \(urlCond) then
                    try
                      set r to execute t javascript "\(chromeJs)"
                      if (r as integer) > 0 then set chromeDucked to chromeDucked + (r as integer)
                    on error errMsg
                      if errMsg contains "JavaScript through AppleScript is turned off" or errMsg contains "Apple Events" then
                        set end of results to "Chrome:js_disabled"
                        error "CHROME_JS_DISABLED"
                      end if
                    end try
                  end if
                end repeat
              end repeat
              if chromeDucked > 0 then
                set end of results to "Chrome:" & (chromeDucked as text) & ":0"
              end if
            end tell
          end try
        end if
        """
    }

    private static func buildChromeOnlyRestoreScript(steps: Int, stepDelaySec: Double) -> String {
        let rampMs = Int(Double(steps) * stepDelaySec * 1000.0)
        let urlCond = chromeDomains.map { "u contains \"\($0)\"" }.joined(separator: " or ")
        let chromeJs = escapeForAppleScript(buildChromeRestoreJs(rampMs: rampMs))
        return """
        set restored to {}
        if application "Google Chrome" is running then
          try
            tell application "Google Chrome"
              set chromeRestored to 0
              repeat with w in windows
                repeat with t in tabs of w
                  set u to URL of t
                  if \(urlCond) then
                    try
                      set r to execute t javascript "\(chromeJs)"
                      if (r as integer) > 0 then set chromeRestored to chromeRestored + (r as integer)
                    end try
                  end if
                end repeat
              end repeat
              if chromeRestored > 0 then
                set end of restored to "Chrome:restored"
              end if
            end tell
          end try
        end if
        set AppleScript's text item delimiters to linefeed
        return restored as text
        """
    }

    private static func buildRestoreScript(
        apps: [DuckedApp],
        restoreChrome: Bool,
        steps: Int,
        stepDelaySec: Double,
        tolerance: Int
    ) -> String {
        let rampMs = Int(Double(steps) * stepDelaySec * 1000.0)
        let delayStr = String(format: "%.3f", stepDelaySec)

        let appBlocks = apps.map { item -> String in
            """
            if application "\(item.app)" is running then
              try
                tell application "\(item.app)"
                  set curVol to sound volume
                  set diffVol to curVol - \(item.duckedVol)
                  if diffVol < 0 then set diffVol to -diffVol
                  if diffVol <= \(tolerance) then
                    repeat with i from 1 to \(steps)
                      set nextVol to round (curVol + ((\(item.originalVol) - curVol) * i / \(steps)))
                      set sound volume to nextVol
                      delay \(delayStr)
                    end repeat
                    set end of restored to "\(item.app):restored"
                  else
                    set end of restored to "\(item.app):manual_override"
                  end if
                end tell
              end try
            end if
            """
        }.joined(separator: "\n")

        let urlCond = chromeDomains.map { "u contains \"\($0)\"" }.joined(separator: " or ")
        let chromeJs = escapeForAppleScript(buildChromeRestoreJs(rampMs: rampMs))
        let chromeBlock = restoreChrome ? """
        if application "Google Chrome" is running then
          try
            tell application "Google Chrome"
              set chromeRestored to 0
              repeat with w in windows
                repeat with t in tabs of w
                  set u to URL of t
                  if \(urlCond) then
                    try
                      set r to execute t javascript "\(chromeJs)"
                      if (r as integer) > 0 then set chromeRestored to chromeRestored + (r as integer)
                    end try
                  end if
                end repeat
              end repeat
              if chromeRestored > 0 then
                set end of restored to "Chrome:restored"
              end if
            end tell
          end try
        end if
        """ : ""

        return """
        set restored to {}
        \(appBlocks)
        \(chromeBlock)
        set AppleScript's text item delimiters to linefeed
        return restored as text
        """
    }
}
