import AudioToolbox
import CoreAudio
import CoreMedia
import Foundation
import ScreenCaptureKit

/// Captures macOS system audio natively via `ScreenCaptureKit` (zero virtual audio driver needed!)
/// at 48kHz stereo and emits low-latency interleaved 16-bit signed PCM (`S16LE`) chunks for
/// direct playback on INMO Future's stereo temple speakers.
final class SpatialAudioCapture: NSObject, SCStreamOutput, SCStreamDelegate {
    let sampleRate: Int = 48_000
    let channels: Int = 2

    var onAudioConfig: ((UInt32, UInt16, UInt16) -> Void)?
    var onAudioData: ((Data) -> Void)?
    var onError: ((String) -> Void)?

    private let audioQueue = DispatchQueue(label: "dev.dsworkspace.spatial.audio", qos: .userInteractive)
    private let lock = NSLock()
    private var stream: SCStream?
    private var isRunning = false
    private var configSent = false

    // Optional Mac speaker mute-while-streaming state (always restored cleanly on stop/quit)
    private var savedMuteState: (deviceID: AudioDeviceID, wasMuted: Bool)?

    deinit {
        stop()
    }

    func start(muteMacSpeakers: Bool = false) {
        lock.lock()
        if isRunning {
            lock.unlock()
            applyMacSpeakerMute(muteMacSpeakers)
            return
        }
        isRunning = true
        configSent = false
        lock.unlock()

        Task {
            do {
                let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: false)
                guard let disp = content.displays.first else {
                    self.fail("未找到可用显示器以启动系统音频捕获")
                    return
                }
                let filter = SCContentFilter(display: disp, excludingWindows: [])
                let cfg = SCStreamConfiguration()
                // Minimal dummy video footprint so ScreenCaptureKit spends ~0% GPU/CPU on video here
                cfg.width = 64
                cfg.height = 64
                cfg.minimumFrameInterval = CMTime(value: 1, timescale: 1)
                cfg.showsCursor = false
                cfg.queueDepth = 2
                cfg.capturesAudio = true
                cfg.excludesCurrentProcessAudio = true
                cfg.sampleRate = sampleRate
                cfg.channelCount = channels

                let s = SCStream(filter: filter, configuration: cfg, delegate: self)
                try s.addStreamOutput(self, type: .audio, sampleHandlerQueue: audioQueue)
                try await s.startCapture()

                let shouldKeep: Bool = self.lock.withLock {
                    if !self.isRunning { return false }
                    self.stream = s
                    return true
                }
                if !shouldKeep {
                    try? await s.stopCapture()
                    return
                }

                if muteMacSpeakers {
                    self.applyMacSpeakerMute(true)
                }
                self.onAudioConfig?(UInt32(self.sampleRate), UInt16(self.channels), 16)
                self.lock.withLock {
                    self.configSent = true
                }
            } catch {
                self.fail("系统音频捕获启动失败：\(error.localizedDescription)")
            }
        }
    }

    func resendConfigIfRunning() {
        lock.lock()
        let active = isRunning
        lock.unlock()
        if active {
            onAudioConfig?(UInt32(sampleRate), UInt16(channels), 16)
        }
    }

    func stop() {
        lock.lock()
        isRunning = false
        configSent = false
        let s = stream
        stream = nil
        lock.unlock()

        restoreMacSpeakerMuteIfSaved()

        if let s {
            Task { try? await s.stopCapture() }
        }
    }

    func setMuteMacSpeakers(_ muted: Bool) {
        lock.lock()
        let active = isRunning
        lock.unlock()
        if active {
            applyMacSpeakerMute(muted)
        } else if !muted {
            restoreMacSpeakerMuteIfSaved()
        }
    }

    private func fail(_ msg: String) {
        lock.lock()
        isRunning = false
        stream = nil
        lock.unlock()
        restoreMacSpeakerMuteIfSaved()
        DispatchQueue.main.async { [weak self] in
            self?.onError?(msg)
        }
    }

    // MARK: - SCStreamOutput

    func stream(_ stream: SCStream, didOutputSampleBuffer sampleBuffer: CMSampleBuffer, of type: SCStreamOutputType) {
        guard type == .audio, CMSampleBufferIsValid(sampleBuffer) else { return }
        guard let fmtDesc = CMSampleBufferGetFormatDescription(sampleBuffer),
              let asbdPtr = CMAudioFormatDescriptionGetStreamBasicDescription(fmtDesc) else {
            return
        }
        let asbd = asbdPtr.pointee
        let numFrames = CMSampleBufferGetNumSamples(sampleBuffer)
        guard numFrames > 0 else { return }

        // Ensure config has been pushed before first PCM payload
        lock.lock()
        let needCfg = !configSent
        if needCfg { configSent = true }
        lock.unlock()
        if needCfg {
            let sr = UInt32(asbd.mSampleRate > 0 ? Int(asbd.mSampleRate.rounded()) : sampleRate)
            onAudioConfig?(sr, UInt16(channels), 16)
        }

        // Pull AudioBufferList safely for both planar (2 buffers) and interleaved (1 buffer) formats
        var neededSize = 0
        let sizeStatus = CMSampleBufferGetAudioBufferListWithRetainedBlockBuffer(
            sampleBuffer,
            bufferListSizeNeededOut: &neededSize,
            bufferListOut: nil,
            bufferListSize: 0,
            blockBufferAllocator: nil,
            blockBufferMemoryAllocator: nil,
            flags: 0,
            blockBufferOut: nil
        )
        guard (sizeStatus == noErr || sizeStatus == kCMSampleBufferError_BufferHasNoSampleSizes),
              neededSize >= MemoryLayout<AudioBufferList>.size else {
            return
        }

        let rawABL = UnsafeMutableRawPointer.allocate(
            byteCount: neededSize,
            alignment: MemoryLayout<AudioBufferList>.alignment
        )
        defer { rawABL.deallocate() }
        let ablPtr = rawABL.bindMemory(to: AudioBufferList.self, capacity: 1)

        var blockBuffer: CMBlockBuffer?
        let status = CMSampleBufferGetAudioBufferListWithRetainedBlockBuffer(
            sampleBuffer,
            bufferListSizeNeededOut: nil,
            bufferListOut: ablPtr,
            bufferListSize: neededSize,
            blockBufferAllocator: kCFAllocatorDefault,
            blockBufferMemoryAllocator: kCFAllocatorDefault,
            flags: kCMSampleBufferFlag_AudioBufferList_Assure16ByteAlignment,
            blockBufferOut: &blockBuffer
        )
        guard status == noErr, blockBuffer != nil else { return }

        let buffers = UnsafeMutableAudioBufferListPointer(ablPtr)
        let isFloat = (asbd.mFormatFlags & kAudioFormatFlagIsFloat) != 0
        let isNonInterleaved = (asbd.mFormatFlags & kAudioFormatFlagIsNonInterleaved) != 0
        let bits = Int(asbd.mBitsPerChannel)

        var outSamples = [Int16](repeating: 0, count: numFrames * 2)

        @inline(__always)
        func floatToInt16(_ x: Float) -> Int16 {
            let clamped = max(-1.0, min(1.0, x))
            return Int16(clamped * 32767.0)
        }

        if isFloat && bits == 32 {
            if isNonInterleaved && buffers.count >= 2,
               let pL = buffers[0].mData?.assumingMemoryBound(to: Float.self),
               let pR = buffers[1].mData?.assumingMemoryBound(to: Float.self) {
                let count = min(
                    numFrames,
                    Int(buffers[0].mDataByteSize) / MemoryLayout<Float>.size,
                    Int(buffers[1].mDataByteSize) / MemoryLayout<Float>.size
                )
                for i in 0..<count {
                    outSamples[i * 2]     = floatToInt16(pL[i])
                    outSamples[i * 2 + 1] = floatToInt16(pR[i])
                }
            } else if isNonInterleaved && buffers.count == 1,
                      let pM = buffers[0].mData?.assumingMemoryBound(to: Float.self) {
                let count = min(numFrames, Int(buffers[0].mDataByteSize) / MemoryLayout<Float>.size)
                for i in 0..<count {
                    let v = floatToInt16(pM[i])
                    outSamples[i * 2] = v
                    outSamples[i * 2 + 1] = v
                }
            } else if !isNonInterleaved && buffers.count >= 1,
                      let p = buffers[0].mData?.assumingMemoryBound(to: Float.self) {
                let srcCh = max(1, Int(asbd.mChannelsPerFrame))
                let availFrames = Int(buffers[0].mDataByteSize) / (MemoryLayout<Float>.size * srcCh)
                let count = min(numFrames, availFrames)
                for i in 0..<count {
                    outSamples[i * 2]     = floatToInt16(p[i * srcCh])
                    outSamples[i * 2 + 1] = floatToInt16(p[i * srcCh + min(1, srcCh - 1)])
                }
            } else {
                return
            }
        } else if !isFloat && bits == 16 && !isNonInterleaved && buffers.count >= 1,
                  let p = buffers[0].mData?.assumingMemoryBound(to: Int16.self) {
            let srcCh = max(1, Int(asbd.mChannelsPerFrame))
            let availFrames = Int(buffers[0].mDataByteSize) / (MemoryLayout<Int16>.size * srcCh)
            let count = min(numFrames, availFrames)
            for i in 0..<count {
                outSamples[i * 2]     = p[i * srcCh]
                outSamples[i * 2 + 1] = p[i * srcCh + min(1, srcCh - 1)]
            }
        } else {
            return
        }

        let pcmData = outSamples.withUnsafeBytes { Data($0) }
        onAudioData?(pcmData)
    }

    func stream(_ stream: SCStream, didStopWithError error: Error) {
        fail("系统音频捕获中断：\(error.localizedDescription)")
    }

    // MARK: - CoreAudio Default Output Mute Helper

    private func defaultOutputDeviceID() -> AudioDeviceID? {
        var deviceID = AudioDeviceID(0)
        var size = UInt32(MemoryLayout<AudioDeviceID>.size)
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultOutputDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        let err = AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &addr, 0, nil, &size, &deviceID)
        return (err == noErr && deviceID != 0) ? deviceID : nil
    }

    private func getDeviceMute(_ deviceID: AudioDeviceID) -> Bool? {
        var muted: UInt32 = 0
        var size = UInt32(MemoryLayout<UInt32>.size)
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyMute,
            mScope: kAudioDevicePropertyScopeOutput,
            mElement: kAudioObjectPropertyElementMain
        )
        guard AudioObjectHasProperty(deviceID, &addr) else { return nil }
        let err = AudioObjectGetPropertyData(deviceID, &addr, 0, nil, &size, &muted)
        return err == noErr ? (muted != 0) : nil
    }

    private func setDeviceMute(_ deviceID: AudioDeviceID, muted: Bool) {
        var val: UInt32 = muted ? 1 : 0
        let size = UInt32(MemoryLayout<UInt32>.size)
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyMute,
            mScope: kAudioDevicePropertyScopeOutput,
            mElement: kAudioObjectPropertyElementMain
        )
        var settable: DarwinBoolean = false
        if AudioObjectIsPropertySettable(deviceID, &addr, &settable) == noErr, settable.boolValue {
            _ = AudioObjectSetPropertyData(deviceID, &addr, 0, nil, size, &val)
        }
    }

    private func applyMacSpeakerMute(_ wantMuted: Bool) {
        if wantMuted {
            lock.lock()
            let alreadySaved = (savedMuteState != nil)
            lock.unlock()
            guard !alreadySaved, let dev = defaultOutputDeviceID(), let cur = getDeviceMute(dev) else {
                return
            }
            lock.lock()
            if savedMuteState != nil {
                lock.unlock()
                return
            }
            savedMuteState = (dev, cur)
            lock.unlock()
            if !cur {
                setDeviceMute(dev, muted: true)
            }
        } else {
            restoreMacSpeakerMuteIfSaved()
        }
    }

    private func restoreMacSpeakerMuteIfSaved() {
        lock.lock()
        let saved = savedMuteState
        savedMuteState = nil
        lock.unlock()
        guard let saved else { return }
        if !saved.wasMuted {
            setDeviceMute(saved.deviceID, muted: false)
        }
    }
}
