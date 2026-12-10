import Foundation
import AVFoundation
import CoreAudio
import AudioToolbox

struct AudioOutputDevice: Identifiable, Hashable {
    let id: AudioDeviceID
    let name: String
}

/// Routes incoming 16kHz mono 16-bit PCM audio from the MatePad directly to BlackHole 2ch
/// (or another selected CoreAudio output device) so macOS apps can capture it as a virtual microphone.
final class AudioRouter {
    private let engine = AVAudioEngine()
    private let playerNode = AVAudioPlayerNode()
    private let inputFormat = AVAudioFormat(
        commonFormat: .pcmFormatFloat32,
        sampleRate: 16_000,
        channels: 1,
        interleaved: false
    )!

    private let queue = DispatchQueue(label: "com.macminiremote.audiorouter")
    private var isStarted = false
    private(set) var activeDevice: AudioOutputDevice?
    private var pendingBuffers = 0
    private let maxPendingBuffers = 12

    init() {
        engine.attach(playerNode)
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
            stopLocked()
            guard let target = device ?? Self.findBlackHoleDevice() else {
                activeDevice = nil
                return false
            }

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
                print("[AudioRouter] Failed to bind output device \(target.name): OSStatus \(status)")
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
                print("[AudioRouter] Routing uplink audio -> \(target.name) (id=\(target.id))")
                return true
            } catch {
                print("[AudioRouter] Failed to start AVAudioEngine: \(error)")
                activeDevice = nil
                return false
            }
        }
    }

    func stop() {
        queue.sync {
            stopLocked()
        }
    }

    private func stopLocked() {
        if isStarted {
            playerNode.stop()
            engine.stop()
            isStarted = false
            pendingBuffers = 0
        }
    }

    /// Enqueues raw 16kHz mono signed 16-bit little-endian PCM data into BlackHole 2ch.
    func enqueuePCM16LE(_ data: Data) {
        queue.async { [weak self] in
            guard let self else { return }
            if !self.isStarted {
                _ = self.configureUnlockedIfNeeded()
                guard self.isStarted else { return }
            }
            // Drop excess packets if network jitter causes backlog, keeping latency low
            if self.pendingBuffers >= self.maxPendingBuffers {
                return
            }

            let sampleCount = data.count / 2
            guard sampleCount > 0,
                  let buffer = AVAudioPCMBuffer(pcmFormat: self.inputFormat, frameCapacity: AVAudioFrameCount(sampleCount)),
                  let floatChannel = buffer.floatChannelData?[0] else { return }

            buffer.frameLength = AVAudioFrameCount(sampleCount)
            data.withUnsafeBytes { rawBuf in
                let int16Ptr = rawBuf.bindMemory(to: Int16.self)
                let scale: Float = 1.0 / 32768.0
                for i in 0..<sampleCount {
                    let sample = Int16(littleEndian: int16Ptr[i])
                    floatChannel[i] = Float(sample) * scale
                }
            }

            self.pendingBuffers += 1
            if !self.playerNode.isPlaying {
                self.playerNode.play()
            }
            self.playerNode.scheduleBuffer(buffer) { [weak self] in
                self?.queue.async {
                    guard let self else { return }
                    self.pendingBuffers = max(0, self.pendingBuffers - 1)
                }
            }
        }
    }

    /// Decodes a self-contained 16kHz mono IMA-ADPCM packet directly into Float32 and enqueues into BlackHole 2ch.
    func enqueueADPCM(_ data: Data) {
        queue.async { [weak self] in
            guard let self else { return }
            if !self.isStarted {
                _ = self.configureUnlockedIfNeeded()
                guard self.isStarted else { return }
            }
            if self.pendingBuffers >= self.maxPendingBuffers {
                return
            }

            let sampleCount = ImaAdpcmCodec.decodedSampleCount(data)
            guard sampleCount > 0,
                  let buffer = AVAudioPCMBuffer(pcmFormat: self.inputFormat, frameCapacity: AVAudioFrameCount(sampleCount)),
                  let floatChannel = buffer.floatChannelData?[0] else { return }

            let written = ImaAdpcmCodec.decodeToFloat32(data, into: floatChannel, maxSamples: sampleCount)
            guard written > 0 else { return }
            buffer.frameLength = AVAudioFrameCount(written)

            self.pendingBuffers += 1
            if !self.playerNode.isPlaying {
                self.playerNode.play()
            }
            self.playerNode.scheduleBuffer(buffer) { [weak self] in
                self?.queue.async {
                    guard let self else { return }
                    self.pendingBuffers = max(0, self.pendingBuffers - 1)
                }
            }
        }
    }

    private func configureUnlockedIfNeeded() -> Bool {
        guard let target = activeDevice ?? Self.findBlackHoleDevice(),
              let audioUnit = engine.outputNode.audioUnit else { return false }
        var deviceID = target.id
        let status = AudioUnitSetProperty(
            audioUnit,
            kAudioOutputUnitProperty_CurrentDevice,
            kAudioUnitScope_Global,
            0,
            &deviceID,
            UInt32(MemoryLayout<AudioDeviceID>.size)
        )
        guard status == noErr else { return false }
        engine.disconnectNodeOutput(playerNode)
        engine.connect(playerNode, to: engine.mainMixerNode, format: inputFormat)
        engine.prepare()
        do {
            try engine.start()
            playerNode.play()
            isStarted = true
            activeDevice = target
            return true
        } catch {
            return false
        }
    }
}
