import Foundation
import AVFoundation
import CoreAudio
import AudioToolbox

struct AudioOutputDevice: Identifiable, Hashable {
    let id: AudioDeviceID
    let name: String
}

/// Routes incoming 16kHz mono 16-bit PCM audio from the client directly to BlackHole 2ch
/// (or another selected CoreAudio output device) so macOS apps can capture it as a virtual microphone.
final class AudioRouter {
    private var engine = AVAudioEngine()
    private var playerNode = AVAudioPlayerNode()
    private let inputFormat = AVAudioFormat(
        commonFormat: .pcmFormatFloat32,
        sampleRate: 16_000,
        channels: 1,
        interleaved: false
    )!

    private let queue = DispatchQueue(label: "com.macminiremote.audiorouter")
    private var isStarted = false
    private(set) var activeDevice: AudioOutputDevice?
    private var preferredDeviceName: String?
    private var pendingBuffers = 0
    private let maxPendingBuffers = 12
    private var engineGeneration: UInt64 = 0
    private var configChangeObserver: NSObjectProtocol?
    private var lastBufferConsumedAt: CFAbsoluteTime = 0
    private var lastUplinkLogAt: CFAbsoluteTime = 0

    init() {
        engine.attach(playerNode)
        installConfigChangeObserver(for: engine)
    }

    deinit {
        if let observer = configChangeObserver {
            NotificationCenter.default.removeObserver(observer)
        }
    }

    private func installConfigChangeObserver(for targetEngine: AVAudioEngine) {
        if let observer = configChangeObserver {
            NotificationCenter.default.removeObserver(observer)
            configChangeObserver = nil
        }
        configChangeObserver = NotificationCenter.default.addObserver(
            forName: .AVAudioEngineConfigurationChange,
            object: targetEngine,
            queue: nil
        ) { [weak self] _ in
            guard let self else { return }
            self.queue.async {
                guard self.engine === targetEngine else { return }
                ServerLogger.info("AudioRouter", "Audio engine configuration changed; marking for auto-recovery")
                self.stopLocked()
            }
        }
    }

    private func rebuildEngineLocked() {
        playerNode.stop()
        engine.stop()
        let nextEngine = AVAudioEngine()
        let nextPlayer = AVAudioPlayerNode()
        nextEngine.attach(nextPlayer)
        engine = nextEngine
        playerNode = nextPlayer
        installConfigChangeObserver(for: nextEngine)
    }

    static func listOutputDevices() -> [AudioOutputDevice] {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDevices,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var dataSize: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(
            AudioObjectID(kAudioObjectSystemObject),
            &address,
            0,
            nil,
            &dataSize
        ) == noErr else { return [] }

        let count = Int(dataSize) / MemoryLayout<AudioDeviceID>.size
        var deviceIDs = [AudioDeviceID](repeating: 0, count: count)
        guard AudioObjectGetPropertyData(
            AudioObjectID(kAudioObjectSystemObject),
            &address,
            0,
            nil,
            &dataSize,
            &deviceIDs
        ) == noErr else { return [] }

        var results: [AudioOutputDevice] = []
        for devID in deviceIDs {
            if hasOutputStreams(deviceID: devID), let name = deviceName(deviceID: devID) {
                results.append(AudioOutputDevice(id: devID, name: name))
            }
        }
        return results
    }

    static func findBlackHoleDevice() -> AudioOutputDevice? {
        let devices = listOutputDevices()
        if let exact = devices.first(where: { $0.name.localizedCaseInsensitiveContains("BlackHole 2ch") }) {
            return exact
        }
        return devices.first(where: { $0.name.localizedCaseInsensitiveContains("BlackHole") })
    }

    private static func hasOutputStreams(deviceID: AudioDeviceID) -> Bool {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyStreams,
            mScope: kAudioDevicePropertyScopeOutput,
            mElement: kAudioObjectPropertyElementMain
        )
        var size: UInt32 = 0
        let status = AudioObjectGetPropertyDataSize(deviceID, &address, 0, nil, &size)
        return status == noErr && size > 0
    }

    private static func deviceName(deviceID: AudioDeviceID) -> String? {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyDeviceNameCFString,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var name: Unmanaged<CFString>?
        var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        let status = AudioObjectGetPropertyData(deviceID, &address, 0, nil, &size, &name)
        guard status == noErr, let cfName = name?.takeRetainedValue() else { return nil }
        return cfName as String
    }

    func configure(device: AudioOutputDevice?) -> Bool {
        queue.sync {
            if let device {
                preferredDeviceName = device.name
            }
            stopLocked()
            guard let target = device ?? resolveTargetDeviceLocked() else {
                activeDevice = nil
                return false
            }
            return startWithDeviceLocked(target)
        }
    }

    func stop() {
        queue.sync {
            stopLocked()
        }
    }

    private func stopLocked() {
        engineGeneration &+= 1
        playerNode.stop()
        engine.stop()
        isStarted = false
        pendingBuffers = 0
    }

    /// Decodes a self-contained 16kHz mono IMA-ADPCM packet directly into Float32 and enqueues into BlackHole 2ch.
    func enqueueADPCM(_ data: Data) {
        queue.async { [weak self] in
            guard let self else { return }
            let now = CFAbsoluteTimeGetCurrent()

            if !self.isStarted || !self.engine.isRunning {
                if self.isStarted && !self.engine.isRunning {
                    ServerLogger.warn("AudioRouter", "Output engine stopped unexpectedly; restarting for uplink audio")
                }
                _ = self.recoverEngineLocked()
                guard self.isStarted && self.engine.isRunning else { return }
            }

            if self.pendingBuffers >= self.maxPendingBuffers {
                if self.lastBufferConsumedAt > 0 && (now - self.lastBufferConsumedAt) > 1.5 {
                    ServerLogger.warn("AudioRouter", "Output buffer queue stalled (pending=\(self.pendingBuffers)); resetting engine")
                    _ = self.recoverEngineLocked()
                    guard self.isStarted && self.engine.isRunning else { return }
                } else {
                    return
                }
            }

            let sampleCount = ImaAdpcmCodec.decodedSampleCount(data)
            guard sampleCount > 0,
                  let buffer = AVAudioPCMBuffer(pcmFormat: self.inputFormat, frameCapacity: AVAudioFrameCount(sampleCount)),
                  let floatChannel = buffer.floatChannelData?[0] else { return }

            let written = ImaAdpcmCodec.decodeToFloat32(data, into: floatChannel, maxSamples: sampleCount)
            guard written > 0 else { return }
            buffer.frameLength = AVAudioFrameCount(written)

            if self.pendingBuffers == 0 {
                self.lastBufferConsumedAt = now
            }
            if now - self.lastUplinkLogAt > 30.0 {
                self.lastUplinkLogAt = now
                let devName = self.activeDevice?.name ?? "unknown"
                ServerLogger.info("AudioRouter", "Receiving uplink audio -> \(devName) (samples=\(written))")
            }

            let generation = self.engineGeneration
            self.pendingBuffers += 1
            if !self.playerNode.isPlaying {
                self.playerNode.play()
            }
            self.playerNode.scheduleBuffer(buffer, completionCallbackType: .dataConsumed) { [weak self] _ in
                self?.queue.async {
                    guard let self, self.engineGeneration == generation else { return }
                    self.pendingBuffers = max(0, self.pendingBuffers - 1)
                    self.lastBufferConsumedAt = CFAbsoluteTimeGetCurrent()
                }
            }
        }
    }

    private func resolveTargetDeviceLocked() -> AudioOutputDevice? {
        let devices = Self.listOutputDevices()
        if let preferredName = preferredDeviceName,
           let match = devices.first(where: { $0.name == preferredName }) {
            return match
        }
        if let current = activeDevice,
           let match = devices.first(where: { $0.id == current.id || $0.name == current.name }) {
            return match
        }
        return Self.findBlackHoleDevice()
    }

    private func recoverEngineLocked() -> Bool {
        stopLocked()
        guard let target = resolveTargetDeviceLocked() else {
            activeDevice = nil
            ServerLogger.warn("AudioRouter", "No target output device found during recovery")
            return false
        }
        return startWithDeviceLocked(target)
    }

    private func startWithDeviceLocked(_ target: AudioOutputDevice) -> Bool {
        rebuildEngineLocked()
        var deviceID = target.id
        guard let audioUnit = engine.outputNode.audioUnit else {
            activeDevice = nil
            return false
        }

        let status = AudioUnitSetProperty(
            audioUnit,
            kAudioOutputUnitProperty_CurrentDevice,
            kAudioUnitScope_Global,
            0,
            &deviceID,
            UInt32(MemoryLayout<AudioDeviceID>.size)
        )
        guard status == noErr else {
            ServerLogger.warn("AudioRouter", "Failed to bind output device \(target.name) (id=\(target.id)): OSStatus \(status)")
            activeDevice = nil
            return false
        }

        engine.disconnectNodeOutput(playerNode)
        engine.connect(playerNode, to: engine.mainMixerNode, format: inputFormat)
        engine.prepare()

        do {
            try engine.start()
            playerNode.play()
            isStarted = true
            activeDevice = target
            preferredDeviceName = target.name
            lastBufferConsumedAt = CFAbsoluteTimeGetCurrent()
            ServerLogger.info("AudioRouter", "Routing uplink audio -> \(target.name) (id=\(target.id))")
            return true
        } catch {
            ServerLogger.error("AudioRouter", "Failed to start AVAudioEngine for \(target.name): \(error)")
            activeDevice = nil
            return false
        }
    }
}
