import AudioToolbox
import CoreAudio
import Foundation

final class PlaybackProbe {
    enum Mode {
        case silent, testTone
    }

    enum Result: Equatable {
        case played
        case unavailable
        case superseded
        case busy
        case timedOut
        case failed(String, OSStatus)

        var diagnostic: AudioProbeReading {
            switch self {
            case .played: return AudioProbeReading(source: "AudioQueue", state: .healthy, osStatus: noErr)
            case .unavailable: return AudioProbeReading(source: "AudioQueue", state: .deviceUnavailable)
            case .superseded: return AudioProbeReading(source: "AudioQueue", state: .superseded)
            case .busy: return AudioProbeReading(source: "AudioQueue", state: .busy)
            case .timedOut: return AudioProbeReading(source: "AudioQueue", state: .timedOut)
            case .failed(let step, let code):
                let state: AudioProbeReading.State = code == coreAudioTimelineStopStatus ? .timelineFault : .apiFailure
                return AudioProbeReading(source: "AudioQueue", state: state, osStatus: code, detail: step)
            }
        }
    }

    private final class Attempt {
        let done = DispatchSemaphore(value: 0)
        var result: Result = .timedOut
    }

    private let lock = NSLock()
    private var running = false
    private let queue = DispatchQueue(label: "SleepAudioFix.playbackProbe", qos: .userInitiated)

    func check(
        uid: String,
        mode: Mode = .silent,
        resolveTarget: @escaping () -> (id: AudioDeviceID, channels: UInt32)?,
        isCurrent: @escaping () -> Bool
    ) -> Result {
        waitForPlayback(timeout: .seconds(3)) { deadline in
            guard isCurrent() else { return .superseded }
            guard let target = resolveTarget() else { return .unavailable }
            return Self.play(uid: uid, deviceID: target.id, channels: target.channels,
                             mode: mode, deadline: deadline, isCurrent: isCurrent)
        }
    }

    // Called by the recovery worker. Keep a timed-out CoreAudio call reserved
    // until it actually returns, so retries cannot pile up behind it.
    func waitForPlayback(
        timeout: DispatchTimeInterval,
        play: @escaping (DispatchTime) -> Result
    ) -> Result {
        let admitted = lock.withLock {
            guard !running else { return false }
            running = true
            return true
        }
        guard admitted else { return .busy }

        let attempt = Attempt()
        let deadline = DispatchTime.now() + timeout
        queue.async {
            attempt.result = play(deadline)
            self.lock.withLock { self.running = false }
            attempt.done.signal()
        }
        guard attempt.done.wait(timeout: deadline) == .success else { return .timedOut }
        return attempt.result
    }

    private static func play(
        uid: String, deviceID: AudioDeviceID, channels: UInt32, mode: Mode, deadline: DispatchTime,
        isCurrent: () -> Bool
    ) -> Result {
        var sampleRate: Float64 = 0
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyNominalSampleRate,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var size = UInt32(MemoryLayout<Float64>.size)
        let rateStatus = AudioObjectGetPropertyData(deviceID, &address, 0, nil, &size, &sampleRate)
        guard rateStatus == noErr else { return .failed("read sample rate", rateStatus) }
        guard sampleRate.isFinite, sampleRate > 0, channels > 0 else { return .unavailable }
        guard DispatchTime.now() < deadline else { return .timedOut }

        let channelCount = min(channels, 2)
        let bytesPerFrame = channelCount * UInt32(MemoryLayout<Int16>.size)
        var format = AudioStreamBasicDescription(
            mSampleRate: sampleRate, mFormatID: kAudioFormatLinearPCM,
            mFormatFlags: kAudioFormatFlagIsSignedInteger | kAudioFormatFlagIsPacked,
            mBytesPerPacket: bytesPerFrame, mFramesPerPacket: 1, mBytesPerFrame: bytesPerFrame,
            mChannelsPerFrame: channelCount, mBitsPerChannel: 16, mReserved: 0
        )
        let bufferCompleted = DispatchSemaphore(value: 0)
        var audioQueue: AudioQueueRef?
        var status = AudioQueueNewOutputWithDispatchQueue(
            &audioQueue, &format, 0, DispatchQueue.global(qos: .userInitiated)
        ) { _, _ in
            bufferCompleted.signal()
        }
        guard status == noErr, let audioQueue else { return .failed("create queue", status) }
        defer { AudioQueueDispose(audioQueue, true) }

        let deviceUID = uid as CFString
        var deviceUIDReference = Unmanaged.passUnretained(deviceUID)
        status = withExtendedLifetime(deviceUID) {
            AudioQueueSetProperty(audioQueue, kAudioQueueProperty_CurrentDevice, &deviceUIDReference,
                                  UInt32(MemoryLayout<Unmanaged<CFString>>.size))
        }
        guard status == noErr else { return .failed("bind device UID", status) }

        let frames = UInt32(min(max(sampleRate * (mode == .testTone ? 0.4 : 0.08), 256), 65_536))
        let bufferBytes = frames * bytesPerFrame
        for index in 0..<2 {
            var buffer: AudioQueueBufferRef?
            status = AudioQueueAllocateBuffer(audioQueue, bufferBytes, &buffer)
            guard status == noErr, let buffer else { return .failed("allocate buffer", status) }
            if mode == .testTone {
                let samples = buffer.pointee.mAudioData.assumingMemoryBound(to: Int16.self)
                let fadeFrames = max(sampleRate * 0.015, 1)
                for frame in 0..<Int(frames) {
                    let position = index * Int(frames) + frame
                    let tail = 2 * Int(frames) - 1 - position
                    let gain = min(Double(min(position, tail)) / fadeFrames, 1) * 0.12
                    let sample = Int16(sin(2 * .pi * 880 * Double(position) / sampleRate) * gain * Double(Int16.max))
                    for channel in 0..<Int(channelCount) {
                        samples[frame * Int(channelCount) + channel] = sample
                    }
                }
            } else {
                memset(buffer.pointee.mAudioData, 0, Int(bufferBytes))
            }
            buffer.pointee.mAudioDataByteSize = bufferBytes
            status = AudioQueueEnqueueBuffer(audioQueue, buffer, 0, nil)
            guard status == noErr else { return .failed("enqueue buffer", status) }
        }

        guard isCurrent() else { return .superseded }
        guard DispatchTime.now() < deadline else { return .timedOut }
        status = AudioQueueStart(audioQueue, nil)
        guard status == noErr else { return .failed("start queue", status) }
        guard bufferCompleted.wait(timeout: deadline) == .success else { return .timedOut }
        guard mode == .testTone else { return .played }

        // A tone must drain completely before disposing of the queue.
        status = AudioQueueStop(audioQueue, false)
        guard status == noErr else { return .failed("drain test tone", status) }
        while DispatchTime.now() < deadline {
            guard isCurrent() else { return .superseded }
            var running: UInt32 = 0
            var size = UInt32(MemoryLayout<UInt32>.size)
            status = AudioQueueGetProperty(audioQueue, kAudioQueueProperty_IsRunning, &running, &size)
            guard status == noErr else { return .failed("read queue state", status) }
            if running == 0 { return .played }
            Thread.sleep(forTimeInterval: 0.02)
        }
        return .timedOut
    }
}
