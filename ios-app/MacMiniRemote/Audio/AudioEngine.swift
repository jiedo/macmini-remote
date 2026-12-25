import Foundation
import AVFoundation

enum MicCaptureStartResult {
    case started
    case permissionDenied
    case noInputDevice
    case engineError(String)
}

/// Bidirectional 16kHz mono IMA-ADPCM audio engine for iOS:
/// - Uplink: iPhone mic -> VAD silence gate -> IMA-ADPCM (`0x05`) -> Mac `BlackHole 2ch`
/// - Downlink: Mac system audio (`0x06`, IMA-ADPCM) -> Float32 PCM -> iPhone speaker / headphones
///
/// Owns the shared `AVAudioSession` (`.playback` for AirPods A2DP when only listening, upgrading to
/// `.playAndRecord` only while the microphone is active) and recovers from interruptions and route changes.
final class AudioEngine {
    // Downlink playback
    private var playEngine = AVAudioEngine()
    private var playerNode = AVAudioPlayerNode()
    private let playFormat = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 16_000, channels: 1, interleaved: false)!
    private let playLock = NSLock()
    private var wantsPlayback = false
    private var isPlaying = false
    private var pendingPlayBuffers = 0
    private let maxPendingPlayBuffers = 12

    // Uplink capture (all state below is confined to captureQueue)
    private let captureQueue = DispatchQueue(label: "com.macminiremote.ios.mic", qos: .userInteractive)
    private var captureEngine: AVAudioEngine?
    private var converter: AVAudioConverter?
    private let targetCaptureFormat = AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: 16_000, channels: 1, interleaved: true)!
    private var wantsCapture = false
    private var isCapturing = false
    private var adpcmStepIndex = 0
    private var preRollSamples: [Int16]?
    private var vadHangoverSamples = 0
    private let vadPeakThreshold = 360
    private let vadMeanThreshold = 110
    private let vadHangoverDurationSamples = 6400 // 400ms @ 16kHz

    private var sessionActive = false
    private var sessionNeedsCapture = false
    private let sessionLock = NSLock()
    private var observers: [NSObjectProtocol] = []
    private var playEngineObserver: NSObjectProtocol?

    var onUplinkADPCM: ((Data) -> Void)?
    var onMicLevelChange: ((Bool) -> Void)?
    /// Called on the main queue when the system stops audio (interruption without resume, etc.).
    var onAudioStoppedBySystem: ((String) -> Void)?

    private var playbackGraphBuilt = false

    init() {
        // The playback graph is built lazily so launching the app never touches audio hardware.
        installSessionObservers()
    }

    deinit {
        observers.forEach { NotificationCenter.default.removeObserver($0) }
        if let playEngineObserver {
            NotificationCenter.default.removeObserver(playEngineObserver)
        }
        stopAll()
    }

    // MARK: - Session

    private func activateSessionIfNeeded(needsCapture: Bool) throws {
        sessionLock.lock()
        let alreadyConfigured = sessionActive && (sessionNeedsCapture == needsCapture || (!needsCapture && sessionNeedsCapture))
        if alreadyConfigured {
            sessionLock.unlock()
            return
        }
        let targetCapture = needsCapture || (sessionActive && sessionNeedsCapture)
        let session = AVAudioSession.sharedInstance()
        do {
            if targetCapture {
                // HFP lets AirPods-style headsets act as the mic; our 16kHz uplink fits HFP bandwidth.
                let options: AVAudioSession.CategoryOptions = [.defaultToSpeaker, .allowBluetoothA2DP, .allowBluetoothHFP]
                try session.setCategory(.playAndRecord, mode: .default, options: options)
            } else {
                // Playback-only keeps AirPods in A2DP instead of switching them into HFP call mode.
                try session.setCategory(.playback, mode: .default, options: [])
            }
            try? session.setPreferredSampleRate(48_000)
            try? session.setPreferredIOBufferDuration(0.01)
            try session.setActive(true)
            sessionActive = true
            sessionNeedsCapture = targetCapture
            sessionLock.unlock()
        } catch {
            sessionLock.unlock()
            throw error
        }
    }

    private func downgradeOrDeactivateSessionIfIdle() {
        playLock.lock()
        let playbackWanted = wantsPlayback
        playLock.unlock()
        let captureWanted = wantsCaptureSnapshot()

        sessionLock.lock()
        guard sessionActive else {
            sessionLock.unlock()
            return
        }
        if !playbackWanted && !captureWanted {
            try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
            sessionActive = false
            sessionNeedsCapture = false
            sessionLock.unlock()
            return
        }
        if playbackWanted && !captureWanted && sessionNeedsCapture {
            let session = AVAudioSession.sharedInstance()
            try? session.setCategory(.playback, mode: .default, options: [])
            try? session.setActive(true)
            sessionNeedsCapture = false
            sessionLock.unlock()
            ensurePlaybackRunningIfWanted()
            return
        }
        sessionLock.unlock()
    }

    private func ensurePlaybackRunningIfWanted() {
        let needsRestart: Bool = playLock.withLock {
            guard wantsPlayback else { return false }
            if !playEngine.isRunning {
                isPlaying = false
                return true
            }
            return false
        }
        if needsRestart {
            startDownlinkPlayback()
        }
    }

    private func wantsCaptureSnapshot() -> Bool {
        captureQueue.sync { wantsCapture }
    }

    private func installSessionObservers() {
        let center = NotificationCenter.default
        observers.append(center.addObserver(forName: AVAudioSession.interruptionNotification, object: nil, queue: .main) { [weak self] note in
            self?.handleInterruption(note)
        })
        observers.append(center.addObserver(forName: AVAudioSession.mediaServicesWereResetNotification, object: nil, queue: .main) { [weak self] _ in
            self?.handleMediaServicesReset()
        })
        observers.append(center.addObserver(forName: AVAudioSession.routeChangeNotification, object: nil, queue: .main) { [weak self] note in
            self?.handleRouteChange(note)
        })
    }

    private func handleInterruption(_ note: Notification) {
        guard let raw = note.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt,
              let type = AVAudioSession.InterruptionType(rawValue: raw) else { return }
        switch type {
        case .began:
            sessionLock.withLock {
                sessionActive = false
                sessionNeedsCapture = false
            }
            playLock.withLock {
                isPlaying = false
                pendingPlayBuffers = 0
            }
            captureQueue.async { [weak self] in
                self?.teardownCaptureEngine()
            }
        case .ended:
            let optionsRaw = note.userInfo?[AVAudioSessionInterruptionOptionKey] as? UInt ?? 0
            let shouldResume = AVAudioSession.InterruptionOptions(rawValue: optionsRaw).contains(.shouldResume)
            if shouldResume {
                restartWantedEngines()
            } else if playLock.withLock({ wantsPlayback }) || wantsCaptureSnapshot() {
                onAudioStoppedBySystem?("音频被系统中断，请重新开启")
                restartWantedEngines()
            }
        @unknown default:
            break
        }
    }

    private func handleMediaServicesReset() {
        sessionLock.withLock {
            sessionActive = false
            sessionNeedsCapture = false
        }
        playLock.withLock {
            isPlaying = false
            pendingPlayBuffers = 0
        }
        buildPlaybackGraph()
        captureQueue.async { [weak self] in
            self?.teardownCaptureEngine()
        }
        restartWantedEngines()
    }

    private func handleRouteChange(_ note: Notification) {
        guard let raw = note.userInfo?[AVAudioSessionRouteChangeReasonKey] as? UInt,
              let reason = AVAudioSession.RouteChangeReason(rawValue: raw) else { return }
        switch reason {
        case .newDeviceAvailable, .oldDeviceUnavailable, .categoryChange, .override:
            // Input format may change (e.g. AirPods HFP mic); rebuild capture to pick up the new format.
            captureQueue.async { [weak self] in
                guard let self, self.wantsCapture, self.isCapturing else { return }
                self.teardownCaptureEngine()
                _ = self.startCaptureLocked()
            }
            playLock.lock()
            let needsRestart = wantsPlayback && !playEngine.isRunning
            playLock.unlock()
            if needsRestart {
                restartWantedEngines()
            }
        default:
            break
        }
    }

    private func restartWantedEngines() {
        if playLock.withLock({ wantsPlayback }) {
            playLock.withLock { isPlaying = false }
            startDownlinkPlayback()
        }
        captureQueue.async { [weak self] in
            guard let self, self.wantsCapture else { return }
            do {
                try self.activateSessionIfNeeded(needsCapture: true)
            } catch {
                return
            }
            self.teardownCaptureEngine()
            _ = self.startCaptureLocked()
            DispatchQueue.main.async { self.ensurePlaybackRunningIfWanted() }
        }
    }

    // MARK: - Downlink playback

    private func buildPlaybackGraph() {
        playLock.lock()
        defer { playLock.unlock() }
        if let playEngineObserver {
            NotificationCenter.default.removeObserver(playEngineObserver)
            self.playEngineObserver = nil
        }
        playerNode.stop()
        playEngine.stop()
        let engine = AVAudioEngine()
        let node = AVAudioPlayerNode()
        engine.attach(node)
        engine.connect(node, to: engine.mainMixerNode, format: playFormat)
        playEngine = engine
        playerNode = node
        playbackGraphBuilt = true
        isPlaying = false
        pendingPlayBuffers = 0
        playEngineObserver = NotificationCenter.default.addObserver(
            forName: .AVAudioEngineConfigurationChange,
            object: engine,
            queue: .main
        ) { [weak self] _ in
            self?.ensurePlaybackRunningIfWanted()
        }
    }

    func startDownlinkPlayback() {
        playLock.withLock { wantsPlayback = true }
        if !playLock.withLock({ playbackGraphBuilt }) {
            buildPlaybackGraph()
        }
        do {
            try activateSessionIfNeeded(needsCapture: false)
        } catch {
            print("[AudioEngine] Failed to activate session: \(error)")
            return
        }
        playLock.lock()
        defer { playLock.unlock() }
        guard !isPlaying || !playEngine.isRunning else { return }
        do {
            playEngine.prepare()
            try playEngine.start()
            playerNode.play()
            isPlaying = true
            pendingPlayBuffers = 0
        } catch {
            print("[AudioEngine] Failed to start playback engine: \(error)")
        }
    }

    func stopDownlinkPlayback() {
        playLock.lock()
        wantsPlayback = false
        if isPlaying {
            playerNode.stop()
            playEngine.stop()
            isPlaying = false
            pendingPlayBuffers = 0
        }
        playLock.unlock()
        downgradeOrDeactivateSessionIfIdle()
    }

    func enqueueDownlinkADPCM(_ adpcmData: Data) {
        let sampleCount = ImaAdpcmCodec.decodedSampleCount(adpcmData)
        guard sampleCount > 0 else { return }

        playLock.lock()
        let active = isPlaying
        let queued = pendingPlayBuffers
        let node = playerNode
        if active && queued < maxPendingPlayBuffers {
            pendingPlayBuffers += 1
        }
        playLock.unlock()

        // Drop excess buffered audio to keep live latency tight.
        guard active, queued < maxPendingPlayBuffers else { return }

        guard let buffer = AVAudioPCMBuffer(pcmFormat: playFormat, frameCapacity: AVAudioFrameCount(sampleCount)),
              let channelData = buffer.floatChannelData?[0] else {
            playLock.withLock { pendingPlayBuffers = max(0, pendingPlayBuffers - 1) }
            return
        }
        let decoded = ImaAdpcmCodec.decodeToFloat32(adpcmData, into: channelData, maxSamples: sampleCount)
        buffer.frameLength = AVAudioFrameCount(decoded)

        node.scheduleBuffer(buffer, completionCallbackType: .dataConsumed) { [weak self] _ in
            guard let self else { return }
            self.playLock.withLock {
                self.pendingPlayBuffers = max(0, self.pendingPlayBuffers - 1)
            }
        }
    }

    // MARK: - Uplink capture

    static func requestMicrophonePermission(completion: @escaping (Bool) -> Void) {
        switch AVAudioApplication.shared.recordPermission {
        case .granted:
            completion(true)
        case .denied:
            completion(false)
        default:
            AVAudioApplication.requestRecordPermission { granted in
                DispatchQueue.main.async { completion(granted) }
            }
        }
    }

    func startUplinkCapture(completion: ((MicCaptureStartResult) -> Void)? = nil) {
        Self.requestMicrophonePermission { [weak self] granted in
            guard let self else { return }
            guard granted else {
                completion?(.permissionDenied)
                return
            }
            self.captureQueue.async {
                self.wantsCapture = true
                let result: MicCaptureStartResult
                do {
                    try self.activateSessionIfNeeded(needsCapture: true)
                    result = self.startCaptureLocked()
                } catch {
                    result = .engineError(error.localizedDescription)
                }
                if case .started = result {
                    DispatchQueue.main.async { self.ensurePlaybackRunningIfWanted() }
                } else {
                    self.wantsCapture = false
                    DispatchQueue.main.async { self.downgradeOrDeactivateSessionIfIdle() }
                }
                DispatchQueue.main.async { completion?(result) }
            }
        }
    }

    func stopUplinkCapture() {
        captureQueue.async { [weak self] in
            guard let self else { return }
            self.wantsCapture = false
            self.teardownCaptureEngine()
            DispatchQueue.main.async { self.downgradeOrDeactivateSessionIfIdle() }
        }
    }

    func stopAll() {
        stopDownlinkPlayback()
        stopUplinkCapture()
    }

    private func startCaptureLocked() -> MicCaptureStartResult {
        if isCapturing { return .started }

        let engine = AVAudioEngine()
        let inputNode = engine.inputNode
        let inputFormat = inputNode.outputFormat(forBus: 0)
        guard inputFormat.sampleRate > 0, inputFormat.channelCount > 0 else {
            return .noInputDevice
        }
        guard let conv = AVAudioConverter(from: inputFormat, to: targetCaptureFormat) else {
            return .engineError("不支持的输入格式 \(Int(inputFormat.sampleRate))Hz/\(inputFormat.channelCount)ch")
        }

        converter = conv
        adpcmStepIndex = 0
        preRollSamples = nil
        vadHangoverSamples = 0

        let tapFrames = max(512, AVAudioFrameCount(inputFormat.sampleRate * 0.02)) // ~20ms
        inputNode.installTap(onBus: 0, bufferSize: tapFrames, format: inputFormat) { [weak self] buffer, _ in
            guard let self else { return }
            self.captureQueue.async {
                self.processCapturedBuffer(buffer)
            }
        }

        do {
            engine.prepare()
            try engine.start()
            captureEngine = engine
            isCapturing = true
            return .started
        } catch {
            inputNode.removeTap(onBus: 0)
            converter = nil
            return .engineError(error.localizedDescription)
        }
    }

    private func teardownCaptureEngine() {
        guard isCapturing || captureEngine != nil else { return }
        captureEngine?.inputNode.removeTap(onBus: 0)
        captureEngine?.stop()
        captureEngine = nil
        converter = nil
        isCapturing = false
        preRollSamples = nil
        vadHangoverSamples = 0
        adpcmStepIndex = 0
        onMicLevelChange?(false)
    }

    private func processCapturedBuffer(_ inputBuffer: AVAudioPCMBuffer) {
        guard isCapturing, let conv = converter else { return }
        let ratio = targetCaptureFormat.sampleRate / inputBuffer.format.sampleRate
        let estimatedFrames = AVAudioFrameCount(ceil(Double(inputBuffer.frameLength) * ratio)) + 32
        guard let outBuffer = AVAudioPCMBuffer(pcmFormat: targetCaptureFormat, frameCapacity: max(estimatedFrames, 64)) else {
            return
        }

        var error: NSError?
        var provided = false
        let status = conv.convert(to: outBuffer, error: &error) { _, outStatus in
            if provided {
                outStatus.pointee = .noDataNow
                return nil
            }
            provided = true
            outStatus.pointee = .haveData
            return inputBuffer
        }

        guard status != .error, error == nil, outBuffer.frameLength > 0,
              let int16Ptr = outBuffer.int16ChannelData?[0] else {
            return
        }
        let samples = Array(UnsafeBufferPointer(start: int16Ptr, count: Int(outBuffer.frameLength)))
        handleCapturedPCM16(samples)
    }

    private func handleCapturedPCM16(_ samples: [Int16]) {
        guard !samples.isEmpty else { return }
        var peak = 0
        var sum = 0
        for s in samples {
            let v = abs(Int(s))
            if v > peak { peak = v }
            sum += v
        }
        let mean = sum / samples.count
        let isVoice = peak >= vadPeakThreshold || mean >= vadMeanThreshold

        if isVoice {
            let wasSilent = vadHangoverSamples <= 0
            vadHangoverSamples = vadHangoverDurationSamples
            if wasSilent, let preRoll = preRollSamples {
                emitUplink(preRoll)
                preRollSamples = nil
            }
            emitUplink(samples)
            onMicLevelChange?(true)
        } else if vadHangoverSamples > 0 {
            vadHangoverSamples = max(0, vadHangoverSamples - samples.count)
            emitUplink(samples)
            onMicLevelChange?(true)
        } else {
            preRollSamples = samples
            adpcmStepIndex = 0
            onMicLevelChange?(false)
        }
    }

    private func emitUplink(_ samples: [Int16]) {
        let encoded = ImaAdpcmCodec.encode(samples, stepIndex: &adpcmStepIndex)
        if !encoded.isEmpty {
            onUplinkADPCM?(encoded)
        }
    }
}
