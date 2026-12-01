import AVFoundation

class MicrophoneRecorder {
    private var engine = AVAudioEngine()
    private var converter: AVAudioConverter?
    // The device the current engine was pointed at; nil means it was left on the
    // system default.
    private var engineDevice: AudioDeviceID?
    // Appended on the audio render thread, read from the main thread (stop() and
    // live-mode snapshots), so guard it.
    private var samples: [Float] = []
    private let samplesLock = NSLock()
    // When the tap last delivered a buffer (system uptime); guarded by samplesLock.
    private var lastBufferArrival: TimeInterval = 0
    private(set) var isRecording = false

    private let targetFormat = AVAudioFormat(
        commonFormat: .pcmFormatFloat32,
        sampleRate: 16000,
        channels: 1,
        interleaved: false
    )!

    enum RecorderError: LocalizedError {
        case noInputDevice
        case converterUnavailable

        var errorDescription: String? {
            switch self {
            case .noInputDevice: return "No usable audio input device"
            case .converterUnavailable: return "Could not create audio converter"
            }
        }
    }

    /// Whether the chosen microphone (or the system default) is usable right now.
    var hasInputDevice: Bool { refreshInputNodeIfNeeded() }

    // Call once after mic permission is granted. Primes the converter and format
    // negotiation, then releases the mic so macOS doesn't show the "in use" indicator
    // while idle. The engine is re-started on each start() call.
    func warmUp() async {
        // With no input device (e.g. a Mac Studio with no mic attached) installTap
        // raises an ObjC exception that Swift can't catch, so bail out first.
        guard refreshInputNodeIfNeeded() else { return }
        let inputNode = engine.inputNode
        let nativeFormat = inputNode.outputFormat(forBus: 0)
        _ = converter(for: nativeFormat)
        inputNode.installTap(onBus: 0, bufferSize: 4096, format: nativeFormat) { _, _ in }
        guard (try? engine.start()) != nil else {
            inputNode.removeTap(onBus: 0)
            return
        }
        try? await Task.sleep(for: .milliseconds(200))
        inputNode.removeTap(onBus: 0)
        engine.stop()
    }

    func start() throws {
        samplesLock.withLock {
            samples = []
            lastBufferArrival = 0
        }
        guard refreshInputNodeIfNeeded() else { throw RecorderError.noInputDevice }
        let inputNode = engine.inputNode
        let nativeFormat = inputNode.outputFormat(forBus: 0)
        guard let converter = converter(for: nativeFormat) else {
            throw RecorderError.converterUnavailable
        }
        inputNode.installTap(onBus: 0, bufferSize: 4096, format: nativeFormat) { [weak self] buffer, _ in
            self?.convert(buffer, using: converter)
        }
        if !engine.isRunning {
            do {
                try engine.start()
            } catch {
                inputNode.removeTap(onBus: 0)
                throw error
            }
        }
        isRecording = true
    }

    /// Stops once the audio up to `delay` seconds from now has been captured.
    ///
    /// The tap delivers audio in chunks (about 0.1 s), so stopping the instant
    /// the key is released would throw away whatever was in the chunk still
    /// being filled: the end of the last word. Instead, wait for the first
    /// chunk that arrives after the deadline, which adds up to one chunk of
    /// waiting on top of `delay`. `isRecording` stays true meanwhile.
    @MainActor
    func stop(after delay: TimeInterval) async -> [Float] {
        let deadline = ProcessInfo.processInfo.systemUptime + max(0, delay)
        // Don't hang if the device stops delivering (e.g. it was unplugged).
        let giveUp = deadline + 0.5
        while samplesLock.withLock({ lastBufferArrival }) < deadline,
              ProcessInfo.processInfo.systemUptime < giveUp {
            try? await Task.sleep(for: .milliseconds(5))
        }
        return stop()
    }

    func stop() -> [Float] {
        engine.inputNode.removeTap(onBus: 0)
        engine.stop()
        isRecording = false
        // The tap is gone, so nothing else is using the converter now.
        let tail = converter.map { Self.flush($0, to: targetFormat) } ?? []
        return samplesLock.withLock {
            samples.append(contentsOf: tail)
            return samples
        }
    }

    /// The audio captured so far in the current recording (16 kHz mono), for
    /// live transcription while the key is still held.
    func snapshot() -> [Float] {
        samplesLock.withLock { samples }
    }

    // An AVAudioEngine's input node stays bound to whatever device it had when it
    // was created. So build a fresh engine when the microphone chosen in Settings
    // changes (including falling back to the system default while the chosen one
    // is unplugged), or when the current one has no device (hardware-side format
    // of 0 Hz / 0 ch; the output side still shows a placeholder 44.1k format) so a
    // mic plugged in since then gets picked up. Returns whether a usable input is
    // available.
    @discardableResult
    private func refreshInputNodeIfNeeded() -> Bool {
        let wanted = InputDeviceSettings.selectedDeviceID()
        let usable = Self.isUsable(engine.inputNode.inputFormat(forBus: 0))
        if usable, wanted == engineDevice { return true }
        guard !isRecording, !engine.isRunning else { return usable }
        engine = AVAudioEngine()
        engineDevice = wanted
        if let wanted { Self.bind(engine.inputNode, to: wanted) }
        return Self.isUsable(engine.inputNode.inputFormat(forBus: 0))
    }

    // Points the input node at a specific device instead of the system default.
    // Must happen before the engine starts and before the node's format is read.
    private static func bind(_ inputNode: AVAudioInputNode, to device: AudioDeviceID) {
        guard let unit = inputNode.audioUnit else { return }
        var device = device
        AudioUnitSetProperty(unit, kAudioOutputUnitProperty_CurrentDevice, kAudioUnitScope_Global, 0,
                             &device, UInt32(MemoryLayout<AudioDeviceID>.size))
    }

    // Rebuilds the converter when the input format changes (e.g. switching mics).
    private func converter(for nativeFormat: AVAudioFormat) -> AVAudioConverter? {
        if let converter, converter.inputFormat == nativeFormat { return converter }
        converter = AVAudioConverter(from: nativeFormat, to: targetFormat)
        return converter
    }

    static func isUsable(_ format: AVAudioFormat) -> Bool {
        format.sampleRate > 0 && format.channelCount > 0
    }

    private func convert(_ inputBuffer: AVAudioPCMBuffer, using converter: AVAudioConverter) {
        let converted = Self.resample(inputBuffer, using: converter, to: targetFormat)
        samplesLock.withLock {
            samples.append(contentsOf: converted)
            lastBufferArrival = ProcessInfo.processInfo.systemUptime
        }
    }

    /// Drains the few milliseconds the sample-rate converter holds back in its
    /// filter, then resets it for the next recording.
    static func flush(_ converter: AVAudioConverter, to targetFormat: AVAudioFormat) -> [Float] {
        defer { converter.reset() }
        guard let outputBuffer = AVAudioPCMBuffer(pcmFormat: targetFormat, frameCapacity: 4096) else { return [] }
        let status = converter.convert(to: outputBuffer, error: nil) { _, outStatus in
            outStatus.pointee = .endOfStream
            return nil
        }
        guard status != .error,
              let channelData = outputBuffer.floatChannelData?[0] else { return [] }
        return Array(UnsafeBufferPointer(start: channelData, count: Int(outputBuffer.frameLength)))
    }

    /// Converts one captured buffer (device rate/channels) to the target format
    /// (16 kHz mono float) and returns the samples.
    static func resample(_ inputBuffer: AVAudioPCMBuffer, using converter: AVAudioConverter,
                         to targetFormat: AVAudioFormat) -> [Float] {
        let ratio = targetFormat.sampleRate / inputBuffer.format.sampleRate
        let outputFrames = AVAudioFrameCount(Double(inputBuffer.frameLength) * ratio)
        guard outputFrames > 0,
              let outputBuffer = AVAudioPCMBuffer(pcmFormat: targetFormat, frameCapacity: outputFrames)
        else { return [] }

        var consumed = false
        let status = converter.convert(to: outputBuffer, error: nil) { _, outStatus in
            if consumed { outStatus.pointee = .noDataNow; return nil }
            consumed = true
            outStatus.pointee = .haveData
            return inputBuffer
        }

        guard status != .error,
              let channelData = outputBuffer.floatChannelData?[0] else { return [] }
        return Array(UnsafeBufferPointer(start: channelData, count: Int(outputBuffer.frameLength)))
    }
}
