import AVFoundation
import CoreAudio
import Foundation

/// Requested or resolved microphone input source.
enum MicSource: Equatable, Sendable {
    case standard  // Normal Mac behavior: built-in if preferBuiltIn, else system default
    case iphone    // iPhone Continuity microphone pinned via AUHAL

    var label: String {
        switch self {
        case .standard: return "Mac"
        case .iphone: return "iPhone"
        }
    }
}

struct InputDeviceCandidate: Equatable, Sendable {
    let deviceID: AudioDeviceID
    let name: String
    let transportType: UInt32
}

struct ResolvedInputDevice: Equatable, Sendable {
    let deviceID: AudioDeviceID
    let name: String
    let actualSource: MicSource
    let isBuiltIn: Bool
    let followsDefault: Bool
    let fellBackFromIPhone: Bool
}

struct ActiveMicInfo: Equatable, Sendable {
    let requested: MicSource
    let actual: MicSource
    let deviceName: String
    let fellBackFromIPhone: Bool

    var isIPhone: Bool { actual == .iphone }
}

/// Captures microphone audio straight from Core Audio (an AUHAL input unit) and delivers
/// mono Float32 samples at the device's native rate via `onSamples`.
///
/// AVAudioEngine isn't used on purpose: it always opens the *system default* input first.
/// When that's AirPods, merely opening their mic flips them into low-quality call mode,
/// even if we switch to the built-in mic a moment later. Here the device is chosen before
/// anything is opened, so AirPods are never touched and macOS's system default input is
/// never modified (even when capturing from an iPhone Continuity microphone).
final class AudioCapture {
    var onSamples: (([Float], Double) -> Void)?
    /// Called when the device we use goes away or changes format (or, when following the
    /// system default, when the default input changes, or when iPhone availability changes
    /// while iPhone mic is requested).
    var onConfigurationChange: (() -> Void)?

    private var unit: AudioUnit?
    private var deviceID: AudioDeviceID = 0
    private var sampleRate: Double = 48000
    private var followsDefault = false
    private var requestedSource: MicSource = .standard
    private var failedIPhoneDeviceID: AudioDeviceID?
    private var listeners: [(AudioObjectID, AudioObjectPropertyAddress, AudioObjectPropertyListenerBlock)] = []
    private var renderBuffer = [Float](repeating: 0, count: 16_384)
    private(set) var deviceName = "none"
    private(set) var isBuiltIn = false
    private(set) var activeMicInfo = ActiveMicInfo(
        requested: .standard, actual: .standard, deviceName: "none", fellBackFromIPhone: false
    )

    var isRunning: Bool { unit != nil }

    func start(preferBuiltIn: Bool) throws {
        try start(source: .standard, preferBuiltIn: preferBuiltIn)
    }

    func start(source: MicSource, preferBuiltIn: Bool) throws {
        stop()
        guard let resolved = AudioDevices.resolveInputDevice(source: source, preferBuiltIn: preferBuiltIn) else {
            throw Self.error("No microphone found")
        }
        if resolved.fellBackFromIPhone {
            Log.info("[Audio] iPhone Continuity mic unavailable; falling back to \(resolved.name)")
        }

        do {
            failedIPhoneDeviceID = nil
            try openAndStart(resolved: resolved, requested: source)
        } catch {
            // If iPhone Continuity appeared in CoreAudio but failed to open/start (e.g. phone locked
            // or wireless handshake failed), fall back cleanly to the normal Mac/default mic.
            if source == .iphone && resolved.actualSource == .iphone,
               let fallback = AudioDevices.resolveInputDevice(source: .standard, preferBuiltIn: preferBuiltIn) {
                Log.warn("[Audio] Could not start iPhone mic (\(resolved.name)): \(error.localizedDescription); falling back to \(fallback.name)")
                failedIPhoneDeviceID = resolved.deviceID
                let markedFallback = ResolvedInputDevice(
                    deviceID: fallback.deviceID,
                    name: fallback.name,
                    actualSource: .standard,
                    isBuiltIn: fallback.isBuiltIn,
                    followsDefault: fallback.followsDefault,
                    fellBackFromIPhone: true
                )
                try openAndStart(resolved: markedFallback, requested: .iphone)
                return
            }
            throw error
        }
    }

    /// Forces a fallback to the standard Mac/default mic while preserving `requested = .iphone`
    /// so later iPhone arrival can still be observed.
    func startFallbackToStandard(preferBuiltIn: Bool) throws {
        let stalledDevice = activeMicInfo.isIPhone ? deviceID : failedIPhoneDeviceID
        stop()
        failedIPhoneDeviceID = stalledDevice
        guard let fallback = AudioDevices.resolveInputDevice(source: .standard, preferBuiltIn: preferBuiltIn) else {
            throw Self.error("No microphone found")
        }
        let markedFallback = ResolvedInputDevice(
            deviceID: fallback.deviceID,
            name: fallback.name,
            actualSource: .standard,
            isBuiltIn: fallback.isBuiltIn,
            followsDefault: fallback.followsDefault,
            fellBackFromIPhone: true
        )
        try openAndStart(resolved: markedFallback, requested: .iphone)
    }

    private func openAndStart(resolved: ResolvedInputDevice, requested: MicSource) throws {
        let device = resolved.deviceID
        followsDefault = resolved.followsDefault
        requestedSource = requested
        deviceID = device
        deviceName = resolved.name
        isBuiltIn = resolved.isBuiltIn
        activeMicInfo = ActiveMicInfo(
            requested: requested,
            actual: resolved.actualSource,
            deviceName: resolved.name,
            fellBackFromIPhone: resolved.fellBackFromIPhone
        )

        var desc = AudioComponentDescription(
            componentType: kAudioUnitType_Output, componentSubType: kAudioUnitSubType_HALOutput,
            componentManufacturer: kAudioUnitManufacturer_Apple, componentFlags: 0, componentFlagsMask: 0)
        guard let comp = AudioComponentFindNext(nil, &desc) else { throw Self.error("No audio input unit") }
        var newUnit: AudioUnit?
        try Self.check(AudioComponentInstanceNew(comp, &newUnit), "create input unit")
        guard let u = newUnit else { throw Self.error("No audio input unit") }

        do {
            var on: UInt32 = 1, off: UInt32 = 0
            let u32 = UInt32(MemoryLayout<UInt32>.size)
            try Self.check(AudioUnitSetProperty(u, kAudioOutputUnitProperty_EnableIO, kAudioUnitScope_Input, 1, &on, u32), "enable input")
            try Self.check(AudioUnitSetProperty(u, kAudioOutputUnitProperty_EnableIO, kAudioUnitScope_Output, 0, &off, u32), "disable output")
            var dev = device
            try Self.check(AudioUnitSetProperty(u, kAudioOutputUnitProperty_CurrentDevice, kAudioUnitScope_Global, 0,
                                                &dev, UInt32(MemoryLayout<AudioDeviceID>.size)), "select device")

            var hw = AudioStreamBasicDescription()
            var size = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
            try Self.check(AudioUnitGetProperty(u, kAudioUnitProperty_StreamFormat, kAudioUnitScope_Input, 1, &hw, &size), "read format")
            sampleRate = hw.mSampleRate > 0 ? hw.mSampleRate : 48000

            var fmt = AudioStreamBasicDescription(
                mSampleRate: sampleRate, mFormatID: kAudioFormatLinearPCM,
                mFormatFlags: kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked | kAudioFormatFlagIsNonInterleaved,
                mBytesPerPacket: 4, mFramesPerPacket: 1, mBytesPerFrame: 4, mChannelsPerFrame: 1,
                mBitsPerChannel: 32, mReserved: 0)
            try Self.check(AudioUnitSetProperty(u, kAudioUnitProperty_StreamFormat, kAudioUnitScope_Output, 1, &fmt, size), "set format")

            var cb = AURenderCallbackStruct(inputProc: audioInputCallback,
                                            inputProcRefCon: Unmanaged.passUnretained(self).toOpaque())
            try Self.check(AudioUnitSetProperty(u, kAudioOutputUnitProperty_SetInputCallback, kAudioUnitScope_Global, 0,
                                                &cb, UInt32(MemoryLayout<AURenderCallbackStruct>.size)), "set callback")
            try Self.check(AudioUnitInitialize(u), "initialize")
            unit = u
            try Self.check(AudioOutputUnitStart(u), "start")
        } catch {
            AudioUnitUninitialize(u)
            AudioComponentInstanceDispose(u)
            unit = nil
            throw error
        }

        addListeners()
        Log.info("[Audio] Capturing from \(deviceName) at \(Int(sampleRate)) Hz (source=\(resolved.actualSource.label))")
    }

    func stop() {
        removeListeners()
        guard let u = unit else { return }
        unit = nil
        AudioOutputUnitStop(u)
        AudioUnitUninitialize(u)
        AudioComponentInstanceDispose(u)
    }

    /// Runs on the Core Audio I/O thread.
    fileprivate func render(_ flags: UnsafeMutablePointer<AudioUnitRenderActionFlags>,
                            _ timestamp: UnsafePointer<AudioTimeStamp>, _ frames: UInt32) -> OSStatus {
        guard let u = unit else { return noErr }
        let n = Int(frames)
        if renderBuffer.count < n { return noErr }  // never allocate here; skip absurd sizes
        return renderBuffer.withUnsafeMutableBufferPointer { buf -> OSStatus in
            var abl = AudioBufferList(
                mNumberBuffers: 1,
                mBuffers: AudioBuffer(mNumberChannels: 1, mDataByteSize: frames * 4,
                                      mData: UnsafeMutableRawPointer(buf.baseAddress)))
            let status = AudioUnitRender(u, flags, timestamp, 1, frames, &abl)
            if status == noErr { onSamples?(Array(buf[0..<n]), sampleRate) }
            return status
        }
    }

    // MARK: device change listeners

    private func addListeners() {
        func listen(_ object: AudioObjectID, _ selector: AudioObjectPropertySelector,
                    handler: @escaping () -> Void) {
            var addr = AudioObjectPropertyAddress(mSelector: selector, mScope: kAudioObjectPropertyScopeGlobal,
                                                  mElement: kAudioObjectPropertyElementMain)
            let block: AudioObjectPropertyListenerBlock = { _, _ in handler() }
            if AudioObjectAddPropertyListenerBlock(object, &addr, DispatchQueue.main, block) == noErr {
                listeners.append((object, addr, block))
            }
        }
        listen(deviceID, kAudioDevicePropertyDeviceIsAlive) { [weak self] in
            Log.info("[Audio] Microphone changed (device disconnected)")
            self?.onConfigurationChange?()
        }
        listen(deviceID, kAudioDevicePropertyNominalSampleRate) { [weak self] in
            Log.info("[Audio] Microphone changed (sample rate)")
            self?.onConfigurationChange?()
        }
        if followsDefault {
            listen(AudioObjectID(kAudioObjectSystemObject), kAudioHardwarePropertyDefaultInputDevice) { [weak self] in
                Log.info("[Audio] Microphone changed (default input)")
                self?.onConfigurationChange?()
            }
        }
        if requestedSource == .iphone {
            let capturedDeviceID = deviceID
            let currentlyIPhone = activeMicInfo.isIPhone
            listen(AudioObjectID(kAudioObjectSystemObject), kAudioHardwarePropertyDevices) { [weak self] in
                guard let self else { return }
                let iphone = AudioDevices.findIPhoneInput()
                if currentlyIPhone {
                    if iphone?.deviceID != capturedDeviceID {
                        Log.info("[Audio] iPhone Continuity mic disappeared; falling back to Mac mic")
                        self.onConfigurationChange?()
                    }
                } else if let iphone {
                    if iphone.deviceID != self.failedIPhoneDeviceID {
                        Log.info("[Audio] iPhone Continuity mic became available (\(iphone.name)); switching")
                        self.onConfigurationChange?()
                    }
                } else {
                    self.failedIPhoneDeviceID = nil
                }
            }
        }
    }

    private func removeListeners() {
        for (object, addr, block) in listeners {
            var a = addr
            AudioObjectRemovePropertyListenerBlock(object, &a, DispatchQueue.main, block)
        }
        listeners.removeAll()
    }

    private static func error(_ msg: String) -> NSError {
        NSError(domain: "VoiceDictate", code: 1, userInfo: [NSLocalizedDescriptionKey: msg])
    }

    private static func check(_ status: OSStatus, _ what: String) throws {
        if status != noErr { throw error("Could not \(what) (\(status))") }
    }
}

private func audioInputCallback(refCon: UnsafeMutableRawPointer,
                                flags: UnsafeMutablePointer<AudioUnitRenderActionFlags>,
                                timestamp: UnsafePointer<AudioTimeStamp>, bus: UInt32, frames: UInt32,
                                data: UnsafeMutablePointer<AudioBufferList>?) -> OSStatus {
    Unmanaged<AudioCapture>.fromOpaque(refCon).takeUnretainedValue().render(flags, timestamp, frames)
}

enum AudioDevices {
    /// CoreAudio Continuity Capture transport types: wired (`'ccwd'`) and wireless (`'ccwl'`).
    static let continuityWiredTransportType: UInt32 = kAudioDeviceTransportTypeContinuityCaptureWired
    static let continuityWirelessTransportType: UInt32 = kAudioDeviceTransportTypeContinuityCaptureWireless

    private static func prop(_ selector: AudioObjectPropertySelector,
                             _ scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal)
        -> AudioObjectPropertyAddress {
        AudioObjectPropertyAddress(mSelector: selector, mScope: scope, mElement: kAudioObjectPropertyElementMain)
    }

    static func allDevices() -> [AudioDeviceID] {
        var addr = prop(kAudioHardwarePropertyDevices)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(AudioObjectID(kAudioObjectSystemObject), &addr, 0, nil, &size) == noErr
        else { return [] }
        var ids = [AudioDeviceID](repeating: 0, count: Int(size) / MemoryLayout<AudioDeviceID>.size)
        guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &addr, 0, nil, &size, &ids) == noErr
        else { return [] }
        return ids
    }

    static func hasInput(_ id: AudioDeviceID) -> Bool {
        var addr = prop(kAudioDevicePropertyStreams, kAudioDevicePropertyScopeInput)
        var size: UInt32 = 0
        return AudioObjectGetPropertyDataSize(id, &addr, 0, nil, &size) == noErr && size > 0
    }

    static func transportType(_ id: AudioDeviceID) -> UInt32 {
        var addr = prop(kAudioDevicePropertyTransportType)
        var type: UInt32 = 0
        var size = UInt32(MemoryLayout<UInt32>.size)
        guard AudioObjectGetPropertyData(id, &addr, 0, nil, &size, &type) == noErr else { return 0 }
        return type
    }

    static func isBuiltIn(_ id: AudioDeviceID) -> Bool {
        transportType(id) == kAudioDeviceTransportTypeBuiltIn
    }

    static func isContinuityTransport(_ transportType: UInt32) -> Bool {
        transportType == continuityWiredTransportType || transportType == continuityWirelessTransportType
    }

    static func isIPhoneContinuity(name: String, transportType: UInt32) -> Bool {
        isContinuityTransport(transportType) || name.lowercased().contains("iphone")
    }

    static func name(_ id: AudioDeviceID) -> String? {
        var addr = prop(kAudioObjectPropertyName)
        var name: Unmanaged<CFString>?
        var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        guard AudioObjectGetPropertyData(id, &addr, 0, nil, &size, &name) == noErr,
              let cf = name?.takeRetainedValue() else { return nil }
        return cf as String
    }

    static func builtInInput() -> AudioDeviceID? {
        allDevices().first { hasInput($0) && isBuiltIn($0) }
    }

    static func defaultInput() -> AudioDeviceID? {
        var addr = prop(kAudioHardwarePropertyDefaultInputDevice)
        var id: AudioDeviceID = 0
        var size = UInt32(MemoryLayout<AudioDeviceID>.size)
        let status = AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &addr, 0, nil, &size, &id)
        return status == noErr && id != 0 ? id : nil
    }

    static func inputCandidates() -> [InputDeviceCandidate] {
        allDevices()
            .filter { hasInput($0) }
            .map { id in
                InputDeviceCandidate(
                    deviceID: id,
                    name: name(id) ?? "microphone",
                    transportType: transportType(id)
                )
            }
    }

    static func findIPhoneInput() -> InputDeviceCandidate? {
        let candidates = inputCandidates()
        if let continuity = candidates.first(where: { isContinuityTransport($0.transportType) }) {
            return continuity
        }
        return candidates.first(where: { $0.name.lowercased().contains("iphone") })
    }

    /// Pure, deterministic CoreAudio input selector.
    /// - `.standard`: preserves existing behavior (built-in when `preferBuiltIn`, else system default).
    /// - `.iphone`: prefers iPhone Continuity (wired/wireless transport or "iphone" in name), falling back
    ///   cleanly to the standard Mac/default mic if no iPhone mic is connected.
    static func selectInputDevice(
        source: MicSource,
        preferBuiltIn: Bool,
        from candidates: [InputDeviceCandidate],
        fallbackDefaultID: AudioDeviceID? = nil
    ) -> ResolvedInputDevice? {
        func resolveStandard(fellBack: Bool) -> ResolvedInputDevice? {
            if preferBuiltIn,
               let builtIn = candidates.first(where: { $0.transportType == kAudioDeviceTransportTypeBuiltIn }) {
                return ResolvedInputDevice(
                    deviceID: builtIn.deviceID,
                    name: builtIn.name,
                    actualSource: .standard,
                    isBuiltIn: true,
                    followsDefault: false,
                    fellBackFromIPhone: fellBack
                )
            }
            if let defID = fallbackDefaultID,
               let match = candidates.first(where: { $0.deviceID == defID }) {
                return ResolvedInputDevice(
                    deviceID: match.deviceID,
                    name: match.name,
                    actualSource: .standard,
                    isBuiltIn: match.transportType == kAudioDeviceTransportTypeBuiltIn,
                    followsDefault: true,
                    fellBackFromIPhone: fellBack
                )
            }
            if let first = candidates.first {
                return ResolvedInputDevice(
                    deviceID: first.deviceID,
                    name: first.name,
                    actualSource: .standard,
                    isBuiltIn: first.transportType == kAudioDeviceTransportTypeBuiltIn,
                    followsDefault: true,
                    fellBackFromIPhone: fellBack
                )
            }
            return nil
        }

        switch source {
        case .standard:
            return resolveStandard(fellBack: false)

        case .iphone:
            if let match = candidates.first(where: { isContinuityTransport($0.transportType) })
                ?? candidates.first(where: { $0.name.lowercased().contains("iphone") }) {
                return ResolvedInputDevice(
                    deviceID: match.deviceID,
                    name: match.name,
                    actualSource: .iphone,
                    isBuiltIn: false,
                    followsDefault: false,
                    fellBackFromIPhone: false
                )
            }
            return resolveStandard(fellBack: true)
        }
    }

    static func resolveInputDevice(source: MicSource, preferBuiltIn: Bool) -> ResolvedInputDevice? {
        selectInputDevice(
            source: source,
            preferBuiltIn: preferBuiltIn,
            from: inputCandidates(),
            fallbackDefaultID: defaultInput()
        )
    }
}

/// Streaming sample-rate converter: any mono rate -> 16 kHz mono Float32.
final class Resampler {
    private var converter: AVAudioConverter?
    private var inFormat: AVAudioFormat?
    private let outFormat = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 16000,
                                          channels: 1, interleaved: false)!

    func to16k(_ samples: [Float], rate: Double) -> [Float] {
        if samples.isEmpty { return [] }
        if rate == 16000 { return samples }
        if inFormat?.sampleRate != rate {
            inFormat = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: rate, channels: 1, interleaved: false)
            converter = AVAudioConverter(from: inFormat!, to: outFormat)
        }
        guard let converter, let inFormat,
              let inBuf = AVAudioPCMBuffer(pcmFormat: inFormat, frameCapacity: AVAudioFrameCount(samples.count))
        else { return [] }
        inBuf.frameLength = AVAudioFrameCount(samples.count)
        samples.withUnsafeBufferPointer { src in
            inBuf.floatChannelData![0].update(from: src.baseAddress!, count: samples.count)
        }
        let cap = AVAudioFrameCount(Double(samples.count) * 16000 / rate) + 64
        guard let outBuf = AVAudioPCMBuffer(pcmFormat: outFormat, frameCapacity: cap) else { return [] }
        var fed = false
        var error: NSError?
        converter.convert(to: outBuf, error: &error) { _, status in
            if fed { status.pointee = .noDataNow; return nil }
            fed = true
            status.pointee = .haveData
            return inBuf
        }
        if let error { Log.warn("[Audio] resample failed: \(error)"); return [] }
        return Array(UnsafeBufferPointer(start: outBuf.floatChannelData![0], count: Int(outBuf.frameLength)))
    }

    func reset() { converter?.reset() }
}
