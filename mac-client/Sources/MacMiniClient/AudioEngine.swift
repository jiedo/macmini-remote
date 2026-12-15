import Foundation
import AVFoundation

/// Bidirectional 16kHz Mono IMA-ADPCM audio engine:
/// - Uplink: MacBook Air Microphone -> VAD silence gate -> IMA-ADPCM -> Mac mini BlackHole 2ch
/// - Downlink: Mac mini System Audio (IMA-ADPCM) -> Float32 PCM -> MacBook Air Speaker
final class AudioEngine {
    // Downlink playback engine
    private let playEngine = AVAudioEngine()
    private let playerNode = AVAudioPlayerNode()
    private let playFormat = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 16_000, channels: 1, interleaved: false)!
    private let playLock = NSLock()
    private var isPlaying = false
    private var pendingPlayBuffers = 0
    private let maxPendingPlayBuffers = 12

    // Uplink microphone capture engine
    private let captureQueue = DispatchQueue(label: "com.macminiclient.mic", qos: .userInteractive)
    private var captureEngine: AVAudioEngine?
    private var converter: AVAudioConverter?
    private let targetCaptureFormat = AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: 16_000, channels: 1, interleaved: true)!
    private var isCapturing = false
    private var adpcmStepIndex: Int = 0
    private var preRollSamples: [Int16]? = nil
    private var vadHangoverSamples: Int = 0
    private let vadPeakThreshold: Int = 360
    private let vadMeanThreshold: Int = 110
    private let vadHangoverDurationSamples: Int = 6400 // 400ms @ 16kHz

    var onUplinkADPCM: ((Data) -> Void)?
    var onMicLevelChange: ((Bool) -> Void)?

    init() {
        playEngine.attach(playerNode)
        playEngine.connect(playerNode, to: playEngine.mainMixerNode, format: playFormat)
    }

    deinit {
        stopAll()
    }

    // MARK: - Downlink Playback

    func startDownlinkPlayback() {
        playLock.lock()
        defer { playLock.unlock() }
        guard !isPlaying else { return }
        do {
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
        defer { playLock.unlock() }
        guard isPlaying else { return }
        playerNode.stop()
        playEngine.stop()
        isPlaying = false
        pendingPlayBuffers = 0
    }

    func enqueueDownlinkADPCM(_ adpcmData: Data) {
        let sampleCount = ImaAdpcmCodec.decodedSampleCount(adpcmData)
        guard sampleCount > 0 else { return }

        playLock.lock()
        let active = isPlaying
        let queued = pendingPlayBuffers
        if active && queued < maxPendingPlayBuffers {
            pendingPlayBuffers += 1
        }
        playLock.unlock()

        guard active else { return }
        if queued >= maxPendingPlayBuffers {
            // Drop excess buffered audio to keep live latency tight
            return
        }

        guard let buffer = AVAudioPCMBuffer(pcmFormat: playFormat, frameCapacity: AVAudioFrameCount(sampleCount)),
              let channelData = buffer.floatChannelData?[0] else {
            playLock.withLock { pendingPlayBuffers = max(0, pendingPlayBuffers - 1) }
            return
        }

        let decoded = ImaAdpcmCodec.decodeToFloat32(adpcmData, into: channelData, maxSamples: sampleCount)
        buffer.frameLength = AVAudioFrameCount(decoded)

        playerNode.scheduleBuffer(buffer, completionCallbackType: .dataConsumed) { [weak self] _ in
            guard let self else { return }
            self.playLock.withLock {
                self.pendingPlayBuffers = max(0, self.pendingPlayBuffers - 1)
            }
        }
    }

    // MARK: - Uplink Microphone Capture

    func requestMicrophonePermission(completion: @escaping (Bool) -> Void) {
        switch AVCaptureDevice.authorizationStatus(for: .audio) {
        case .authorized:
            completion(true)
        case .notDetermined:
            AVCaptureDevice.requestAccess(for: .audio) { granted in
                DispatchQueue.main.async {
                    completion(granted)
                }
            }
        default:
            completion(false)
        }
    }

    func startUplinkCapture(completion: ((Bool) -> Void)? = nil) {
        requestMicrophonePermission { [weak self] granted in
            guard let self else {
                completion?(false)
                return
            }
            guard granted else {
                completion?(false)
                return
            }
            self.captureQueue.async {
                let ok = self.startCaptureLocked()
                DispatchQueue.main.async {
                    completion?(ok)
                }
            }
        }
    }

    func stopUplinkCapture() {
        captureQueue.async { [weak self] in
            self?.stopCaptureLocked()
        }
    }

    func stopAll() {
        stopDownlinkPlayback()
        stopUplinkCapture()
    }

    private func startCaptureLocked() -> Bool {
        if isCapturing { return true }

        let engine = AVAudioEngine()
        let inputNode = engine.inputNode
        let inputFormat = inputNode.outputFormat(forBus: 0)
        guard inputFormat.sampleRate > 0, inputFormat.channelCount > 0 else {
            return false
        }

        guard let conv = AVAudioConverter(from: inputFormat, to: targetCaptureFormat) else {
            return false
        }

        converter = conv
        adpcmStepIndex = 0
        preRollSamples = nil
        vadHangoverSamples = 0

        let tapBufferFrames: AVAudioFrameCount = max(512, AVAudioFrameCount(inputFormat.sampleRate * 0.02)) // ~20ms
        inputNode.installTap(onBus: 0, bufferSize: tapBufferFrames, format: inputFormat) { [weak self] buffer, _ in
            self?.processCapturedBuffer(buffer)
        }

        do {
            engine.prepare()
            try engine.start()
            captureEngine = engine
            isCapturing = true
            return true
        } catch {
            inputNode.removeTap(onBus: 0)
            converter = nil
            print("[AudioEngine] Failed to start mic capture: \(error)")
            return false
        }
    }

    private func stopCaptureLocked() {
        guard isCapturing else { return }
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
        guard let conv = converter else { return }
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

        let count = Int(outBuffer.frameLength)
        let samples = Array(UnsafeBufferPointer(start: int16Ptr, count: count))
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
