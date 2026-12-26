import Foundation
import AppKit
import AVFoundation

enum MicCaptureStartResult {
    case started
    case missingUsageDescription
    case permissionDenied(status: String)
    case noInputDevice
    case engineError(String)
}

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
    private var captureConfigObserver: NSObjectProtocol?
    private var converter: AVAudioConverter?
    private let targetCaptureFormat = AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: 16_000, channels: 1, interleaved: true)!
    private var wantsCapture = false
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

    private func authStatusDescription(_ status: AVAuthorizationStatus) -> String {
        switch status {
        case .authorized: return "authorized"
        case .notDetermined: return "notDetermined"
        case .denied: return "denied"
        case .restricted: return "restricted"
        @unknown default: return "unknown(\(status.rawValue))"
        }
    }

    func requestMicrophonePermission(completion: @escaping (MicCaptureStartResult?) -> Void) {
        let usageDesc = Bundle.main.object(forInfoDictionaryKey: "NSMicrophoneUsageDescription") as? String
        if usageDesc == nil || usageDesc?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == true {
            print("[AudioEngine] Missing NSMicrophoneUsageDescription in Bundle.main (\(Bundle.main.bundlePath))")
            DispatchQueue.main.async {
                completion(.missingUsageDescription)
            }
            return
        }

        let recordPerm = AVAudioApplication.shared.recordPermission
        let avStatus = AVCaptureDevice.authorizationStatus(for: .audio)
        print("[AudioEngine] Mic permission check: AVAudioApplication=\(recordPerm.rawValue), AVCaptureDevice=\(authStatusDescription(avStatus)), bundleID=\(Bundle.main.bundleIdentifier ?? "nil")")

        if recordPerm == .granted || avStatus == .authorized {
            DispatchQueue.main.async {
                completion(nil)
            }
            return
        }

        if recordPerm == .denied || avStatus == .denied || avStatus == .restricted {
            let statusText = authStatusDescription(avStatus)
            DispatchQueue.main.async {
                completion(.permissionDenied(status: statusText))
            }
            return
        }

        // .undetermined / .notDetermined: ensure app is active so macOS TCC can present the authorization dialog
        DispatchQueue.main.async {
            NSApp.activate(ignoringOtherApps: true)
            AVAudioApplication.requestRecordPermission { [weak self] granted in
                if granted {
                    DispatchQueue.main.async {
                        completion(nil)
                    }
                    return
                }
                // Fallback to AVCaptureDevice.requestAccess if status is still notDetermined
                let currentStatus = AVCaptureDevice.authorizationStatus(for: .audio)
                if currentStatus == .notDetermined {
                    AVCaptureDevice.requestAccess(for: .audio) { avGranted in
                        DispatchQueue.main.async {
                            if avGranted {
                                completion(nil)
                            } else {
                                let after = self?.authStatusDescription(AVCaptureDevice.authorizationStatus(for: .audio)) ?? "denied"
                                print("[AudioEngine] AVCaptureDevice.requestAccess denied (after=\(after))")
                                completion(.permissionDenied(status: after))
                            }
                        }
                    }
                } else {
                    let after = self?.authStatusDescription(currentStatus) ?? "denied"
                    print("[AudioEngine] AVAudioApplication.requestRecordPermission denied (after=\(after))")
                    DispatchQueue.main.async {
                        completion(.permissionDenied(status: after))
                    }
                }
            }
        }
    }

    func startUplinkCapture(completion: ((MicCaptureStartResult) -> Void)? = nil) {
        requestMicrophonePermission { [weak self] failure in
            guard let self else {
                completion?(.engineError("AudioEngine 已释放"))
                return
            }
            if let failure {
                completion?(failure)
                return
            }
            self.captureQueue.async {
                self.wantsCapture = true
                let result = self.startCaptureLocked()
                if case .started = result {
                    // keep wantsCapture = true
                } else {
                    self.wantsCapture = false
                }
                DispatchQueue.main.async {
                    completion?(result)
                }
            }
        }
    }

    func stopUplinkCapture() {
        captureQueue.async { [weak self] in
            guard let self else { return }
            self.wantsCapture = false
            self.stopCaptureLocked()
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
            print("[AudioEngine] No valid audio input device (rate=\(inputFormat.sampleRate), ch=\(inputFormat.channelCount))")
            return .noInputDevice
        }

        guard let conv = AVAudioConverter(from: inputFormat, to: targetCaptureFormat) else {
            let msg = "不支持的输入格式 \(Int(inputFormat.sampleRate))Hz/\(inputFormat.channelCount)ch"
            print("[AudioEngine] Failed to create AVAudioConverter: \(msg)")
            return .engineError(msg)
        }

        converter = conv
        adpcmStepIndex = 0
        preRollSamples = nil
        vadHangoverSamples = 0

        let tapBufferFrames: AVAudioFrameCount = max(512, AVAudioFrameCount(inputFormat.sampleRate * 0.02)) // ~20ms
        inputNode.installTap(onBus: 0, bufferSize: tapBufferFrames, format: inputFormat) { [weak self] buffer, _ in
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
            captureConfigObserver = NotificationCenter.default.addObserver(
                forName: .AVAudioEngineConfigurationChange,
                object: engine,
                queue: nil
            ) { [weak self] _ in
                guard let self else { return }
                self.captureQueue.async {
                    guard self.captureEngine === engine, self.wantsCapture else { return }
                    print("[AudioEngine] Mic engine configuration changed; restarting capture")
                    self.stopCaptureLocked()
                    _ = self.startCaptureLocked()
                }
            }
            return .started
        } catch {
            inputNode.removeTap(onBus: 0)
            converter = nil
            print("[AudioEngine] Failed to start mic capture: \(error)")
            return .engineError(error.localizedDescription)
        }
    }

    private func stopCaptureLocked() {
        if let observer = captureConfigObserver {
            NotificationCenter.default.removeObserver(observer)
            captureConfigObserver = nil
        }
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
