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
                if let dev = self.activeDevice {
                    Self.ensureBlackHoleUnityGainIfNeeded(dev)
                }
                var peak: Float = 0
                for i in 0..<written {
                    let v = abs(floatChannel[i])
                    if v > peak { peak = v }
                }
                let devName = self.activeDevice?.name ?? "unknown"
                ServerLogger.info("AudioRouter", String(format: "Receiving uplink audio -> %@ (samples=%d, peak=%.3f)", devName, written, peak))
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
        Self.ensureBlackHoleUnityGainIfNeeded(target)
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

    /// BlackHole is a pure virtual loopback device that applies both its Output and Input scalar
    /// volumes (logarithmic dB curve). If macOS volume keys turn BlackHole down (e.g. to 32%),
    /// the double attenuation (-22dB + -22dB = -44dB) makes relayed mic speech inaudible.
    /// Restoring unity gain (1.0, unmuted) on BlackHole only affects the virtual loopback path.
    private static func ensureBlackHoleUnityGainIfNeeded(_ device: AudioOutputDevice) {
        guard device.name.localizedCaseInsensitiveContains("BlackHole") else { return }
        var adjusted = false
        for scope in [kAudioDevicePropertyScopeOutput, kAudioDevicePropertyScopeInput] {
            for elem: UInt32 in [0, 1, 2] {
                var volAddr = AudioObjectPropertyAddress(
                    mSelector: kAudioDevicePropertyVolumeScalar,
                    mScope: scope,
                    mElement: elem
                )
                var settable: DarwinBoolean = false
                if AudioObjectIsPropertySettable(device.id, &volAddr, &settable) == noErr && settable.boolValue {
                    var currentVol: Float32 = 1.0
                    var size = UInt32(MemoryLayout<Float32>.size)
                    if AudioObjectGetPropertyData(device.id, &volAddr, 0, nil, &size, &currentVol) == noErr,
                       currentVol < 0.99 {
                        var unity: Float32 = 1.0
                        if AudioObjectSetPropertyData(device.id, &volAddr, 0, nil, size, &unity) == noErr {
                            adjusted = true
                        }
                    }
                }

                var muteAddr = AudioObjectPropertyAddress(
                    mSelector: kAudioDevicePropertyMute,
                    mScope: scope,
                    mElement: elem
                )
                settable = false
                if AudioObjectIsPropertySettable(device.id, &muteAddr, &settable) == noErr && settable.boolValue {
                    var currentMute: UInt32 = 0
                    var size = UInt32(MemoryLayout<UInt32>.size)
                    if AudioObjectGetPropertyData(device.id, &muteAddr, 0, nil, &size, &currentMute) == noErr,
                       currentMute != 0 {
                        var unmute: UInt32 = 0
                        if AudioObjectSetPropertyData(device.id, &muteAddr, 0, nil, size, &unmute) == noErr {
                            adjusted = true
                        }
                    }
                }
            }
        }
        if adjusted {
            ServerLogger.info("AudioRouter", "Restored unity gain (100%, unmuted) on virtual device \(device.name)")
        }
    }
}
