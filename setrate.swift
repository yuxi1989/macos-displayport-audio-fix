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

func deviceUID(_ d: AudioDeviceID) -> String? {
    var a = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyDeviceUID,
        mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
    var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
    var uid: Unmanaged<CFString>?
    guard AudioObjectGetPropertyData(d, &a, 0, nil, &size, &uid) == noErr else { return nil }
    return uid?.takeRetainedValue() as String?
}

func isDisplayAudio(_ d: AudioDeviceID) -> Bool {
    var a = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyTransportType,
        mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
    var size = UInt32(MemoryLayout<UInt32>.size)
    var transport: UInt32 = 0
    guard AudioObjectGetPropertyData(d, &a, 0, nil, &size, &transport) == noErr else { return false }
    return transport == kAudioDeviceTransportTypeDisplayPort || transport == kAudioDeviceTransportTypeHDMI
}

let args = CommandLine.arguments
guard args.count == 3, args[1] == "--uid", !args[2].isEmpty else {
    print("usage: setrate --uid <selected display audio UID>")
    exit(1)
}
let expected = args[2]
let dev = defaultOutput()
guard dev != 0, deviceUID(dev) == expected, isDisplayAudio(dev) else {
    print("selected display audio device changed or is ineligible")
    exit(1)
}
let orig = getRate(dev)
print("device=\(deviceName(dev)) rate=\(orig)")
guard orig > 0 else {
    print("cannot read nominal sample rate")
    exit(1)
}
// Revalidate immediately before changing anything. Never follow a new default.
guard defaultOutput() == dev, deviceUID(dev) == expected else { exit(1) }
let other: Float64 = abs(orig - 48000) < 100 ? 44100 : 48000
let r1 = setRate(dev, other)
Thread.sleep(forTimeInterval: 1.5)
let switched = deviceUID(dev) == expected && abs(getRate(dev) - other) < 100
// Even if the user changed their default output (or the parent cancelled), restore
// the original device if it still has the captured UID. Do not modify a reused ID.
var r2: OSStatus = -1
var finalRate: Float64 = 0
for attempt in 0..<3 {
    guard deviceUID(dev) == expected else { break }
    r2 = setRate(dev, orig)
    Thread.sleep(forTimeInterval: 0.15)
    finalRate = deviceUID(dev) == expected ? getRate(dev) : 0
    if r2 == noErr && abs(finalRate - orig) < 100 { break }
    if attempt < 2 { Thread.sleep(forTimeInterval: 0.3) }
}
print("toggle \(orig) -> \(other) -> \(finalRate)")
print("result=\(r1)/\(r2)")
// 2 specifically means the original sample rate could not be confirmed.
guard r2 == noErr && abs(finalRate - orig) < 100 else {
    print("ROLLBACK_FAILED: original sample rate not confirmed")
    exit(2)
}
exit(r1 == noErr && switched ? 0 : 1)
