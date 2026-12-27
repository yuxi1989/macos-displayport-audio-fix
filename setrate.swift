import Foundation
import CoreAudio

// setrate — 切换默认输出设备的采样率 48k→44.1k→48k，强制 DCP 重建音频引擎。
// 这是 macOS 27 DCP 音频 timeline bug（error 1937010544 'stop'）唯一验证有效的软件修复。
// 针对当前默认输出设备，不写死设备名，换显示器也通用。

let SYS = AudioObjectID(kAudioObjectSystemObject)

func defaultOutput() -> AudioDeviceID {
    var d = AudioDeviceID(0)
    var a = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyDefaultOutputDevice,
        mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
    var size: UInt32 = UInt32(MemoryLayout<AudioDeviceID>.size)
    AudioObjectGetPropertyData(SYS, &a, 0, nil, &size, &d)
    return d
}

func deviceName(_ d: AudioDeviceID) -> String {
    var a = AudioObjectPropertyAddress(mSelector: kAudioObjectPropertyName,
        mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
    var size: UInt32 = UInt32(MemoryLayout<Unmanaged<CFString>>.size)
    var n: Unmanaged<CFString>? = nil
    AudioObjectGetPropertyData(d, &a, 0, nil, &size, &n)
    return n?.takeRetainedValue() as String? ?? "?"
}

func getRate(_ d: AudioDeviceID) -> Float64 {
    var r: Float64 = 0
    var a = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyNominalSampleRate,
        mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
    var size: UInt32 = UInt32(MemoryLayout<Float64>.size)
    AudioObjectGetPropertyData(d, &a, 0, nil, &size, &r)
    return r
}

func setRate(_ d: AudioDeviceID, _ rate: Float64) -> OSStatus {
    var r = rate
    var a = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyNominalSampleRate,
        mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
    return AudioObjectSetPropertyData(d, &a, 0, nil, UInt32(MemoryLayout<Float64>.size), &r)
}

let dev = defaultOutput()
guard dev != 0 else {
    print("no default output device")
    exit(1)
}
let name = deviceName(dev)
let orig = getRate(dev)
print("device=\(name) rate=\(orig)")
guard orig > 0 else {
    print("cannot read nominal sample rate")
    exit(1)
}

// 目标：如果当前是 48k 就切 44.1k，否则切 48k（反之亦然）
let other: Float64 = abs(orig - 48000) < 100 ? 44100 : 48000
let r1 = setRate(dev, other)
Thread.sleep(forTimeInterval: 1.5)
let r2 = setRate(dev, orig)
let finalRate = getRate(dev)
print("toggle \(orig) -> \(other) -> \(finalRate)")
print("result=\(r1)/\(r2)")
// OSStatus can be noErr while the device silently keeps the alternate rate.
let restored = abs(finalRate - orig) < 100
exit(r1 == noErr && r2 == noErr && restored ? 0 : 1)
