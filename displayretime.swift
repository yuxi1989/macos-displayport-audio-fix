import Foundation
import CoreGraphics
import CoreAudio

// displayretime — 通过分辨率循环触发 DP 链路重训，不碰显示器电源。
// 用法：
//   displayretime list            列出所有显示器的 id / 分辨率 / 主屏标记
//   displayretime probe [--id N]  列出目标屏当前模式与可用模式
//   displayretime cycle [--id N]  切到不同分辨率再切回（触发重训）
//   displayretime refresh [--id N] 切刷新率再切回（更轻微，但常不触发物理层重训）
//   cycle/refresh 必须传外接显示器 --id；probe 不传时用 CGMainDisplayID()。注意：从 App fork 的子进程里 CGMainDisplayID()
//   可能与父进程不一致，App 必须显式传 --id。

let args = CommandLine.arguments
let cmd = args.count > 1 ? args[1] : "cycle"

// 解析 --id N
var explicitID: CGDirectDisplayID? = nil
if let i = args.firstIndex(of: "--id"), i + 1 < args.count, let v = UInt32(args[i + 1]) {
    explicitID = v
}

func onlineIDs() -> [CGDirectDisplayID] {
    var cnt: UInt32 = 0
    CGGetOnlineDisplayList(0, nil, &cnt)
    var ids = [CGDirectDisplayID](repeating: 0, count: Int(cnt))
    CGGetOnlineDisplayList(cnt, &ids, &cnt)
    return ids
}

if cmd == "list" {
    for id in onlineIDs() {
        let m = CGDisplayCopyDisplayMode(id)
        let d = m.map { "\($0.width)x\($0.height)@\(Int($0.refreshRate))Hz" } ?? "?"
        print("id=\(id) main=\(id == CGMainDisplayID()) active=\(CGDisplayIsActive(id) != 0) asleep=\(CGDisplayIsAsleep(id) != 0) mode=\(d)")
    }
    exit(0)
}

if cmd == "cycle" || cmd == "refresh" {
    guard let id = explicitID, id != 0, CGDisplayIsBuiltin(id) == 0 else {
        print("explicit external --id required")
        exit(1)
    }
}
let targetID: CGDirectDisplayID = explicitID ?? CGMainDisplayID()
// Keep an identity fingerprint across a temporary mode cycle. A recycled ID
// belonging to a different monitor must never receive the saved old mode.
func displayIdentity(_ id: CGDirectDisplayID) -> [UInt32] {
    [CGDisplayVendorNumber(id), CGDisplayModelNumber(id),
     CGDisplaySerialNumber(id), CGDisplayUnitNumber(id)]
}
let targetIdentity = displayIdentity(targetID)

func targetStillSame() -> Bool {
    CGDisplayIsOnline(targetID) != 0 && displayIdentity(targetID) == targetIdentity
}

// For App-triggered recovery, reject a stale or ambiguous target inside the helper
// itself, before making the first change. Standalone explicit-ID CLI retains its
// direct operation, but never defaults to a built-in/unknown display.
let expectedUID: String? = args.firstIndex(of: "--uid").flatMap { idx in
    idx + 1 < args.count ? args[idx + 1] : nil
}
func appTargetIsCurrent() -> Bool {
    guard let expected = expectedUID else { return !args.contains("--uid") }
    let external = onlineIDs().filter { $0 != 0 && CGDisplayIsBuiltin($0) == 0 }
    guard external == [targetID], !expected.isEmpty else { return false }
    let system = AudioObjectID(kAudioObjectSystemObject)
    var id = AudioDeviceID(0)
    var a = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyDefaultOutputDevice,
        mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
    var size = UInt32(MemoryLayout<AudioDeviceID>.size)
    guard AudioObjectGetPropertyData(system, &a, 0, nil, &size, &id) == noErr, id != 0 else { return false }
    a.mSelector = kAudioDevicePropertyTransportType
    var transport: UInt32 = 0
    size = UInt32(MemoryLayout<UInt32>.size)
    guard AudioObjectGetPropertyData(id, &a, 0, nil, &size, &transport) == noErr,
          transport == kAudioDeviceTransportTypeDisplayPort || transport == kAudioDeviceTransportTypeHDMI else { return false }
    a.mSelector = kAudioDevicePropertyDeviceUID
    var uid: Unmanaged<CFString>?
    size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
    guard AudioObjectGetPropertyData(id, &a, 0, nil, &size, &uid) == noErr else { return false }
    return uid?.takeRetainedValue() as String? == expected
}

func currentMode() -> CGDisplayMode? {
    CGDisplayCopyDisplayMode(targetID)
}

func allModes() -> [CGDisplayMode] {
    (CGDisplayCopyAllDisplayModes(targetID, nil) as? [CGDisplayMode]) ?? []
}

func modeDesc(_ m: CGDisplayMode) -> String {
    "\(m.width)x\(m.height)@\(Int(m.refreshRate))Hz"
}

func apply(_ mode: CGDisplayMode) -> CGError {
    guard targetStillSame() else { return .failure }
    var conf: CGDisplayConfigRef?
    guard CGBeginDisplayConfiguration(&conf) == CGError.success, let c = conf else { return .failure }
    let configured = CGConfigureDisplayWithDisplayMode(c, targetID, mode, nil)
    guard configured == .success else {
        CGCancelDisplayConfiguration(c)
        return configured
    }
    // Do not persist a temporary mode to disk if the process is interrupted.
    return CGCompleteDisplayConfiguration(c, .forSession)
}

func modeMatches(_ wanted: CGDisplayMode) -> Bool {
    guard targetStillSame(), let actual = currentMode() else { return false }
    return actual.ioDisplayModeID == wanted.ioDisplayModeID &&
           actual.width == wanted.width && actual.height == wanted.height &&
           actual.pixelWidth == wanted.pixelWidth && actual.pixelHeight == wanted.pixelHeight &&
           abs(actual.refreshRate - wanted.refreshRate) < 0.1
}

func restore(_ mode: CGDisplayMode) -> Bool {
    for attempt in 0..<3 {
        if modeMatches(mode) { return true }
        let result = apply(mode)
        Thread.sleep(forTimeInterval: 0.35)
        if modeMatches(mode) { return true }
        print("rollback attempt \(attempt+1): \(result.rawValue)")
    }
    return false
}

guard CGDisplayIsActive(targetID) != 0 else {
    print("display \(targetID) not active"); exit(1)
}

guard let cur = currentMode() else {
    print("display \(targetID) no mode"); exit(1)
}
let modes = allModes()

switch cmd {
case "probe":
    let refreshRates = Set(modes.map { Int($0.refreshRate) }).sorted()
    let resolutions = Set(modes.filter { $0.refreshRate == cur.refreshRate }.map { "\($0.width)x\($0.height)" }).sorted()
    print("TARGET: id=\(targetID)")
    print("CURRENT: \(modeDesc(cur))")
    print("REFRESH RATES: \(refreshRates)")
    print("RESOLUTIONS@\(Int(cur.refreshRate))Hz: \(resolutions.count) options")
    print(resolutions.prefix(40).joined(separator: ", "))

case "cycle":
    // 候选：与当前不同的分辨率，按面积升序（断开幅度大更易触发物理层重训）。
    // 过滤掉过小的虚拟模式（实测 720x400 会返回 CGError 1001 非法参数），并逐个尝试。
    let candidates = modes
        .filter { ($0.width != cur.width || $0.height != cur.height) && $0.width >= 800 && $0.height >= 600 }
        .sorted { ($0.width * $0.height) < ($1.width * $1.height) }

    guard !candidates.isEmpty else {
        print("no alternative resolution"); exit(1)
    }

    var applied: CGDisplayMode? = nil
    var lastErr: Int32 = 0
    for cand in candidates.prefix(4) {
        // Stop starting new mutations when the output changes, but always restore
        // any temporary mode already applied below.
        guard appTargetIsCurrent() else { break }
        let e = apply(cand)
        lastErr = e.rawValue
        if e == CGError.success {
            Thread.sleep(forTimeInterval: 0.35)
            guard modeMatches(cand) else { continue }
            applied = cand
            print("cycle id=\(targetID): \(modeDesc(cur)) -> \(modeDesc(cand)) -> \(modeDesc(cur))")
            break
        }
    }
    Thread.sleep(forTimeInterval: 2)
    guard restore(cur) else {
        print("ROLLBACK_FAILED: original display mode not confirmed")
        exit(2)
    }
    guard let a = applied else {
        print("FAILED all alt modes, lastErr=\(lastErr)")
        exit(1)
    }
    print("done alt=\(modeDesc(a)) original restored")

case "refresh":
    guard let alt = modes.first(where: { m in
        m.width == cur.width && m.height == cur.height && m.refreshRate != cur.refreshRate
    }) else {
        print("NO_ALT_REFRESH"); exit(1)
    }
    print("refresh: \(Int(cur.refreshRate))Hz -> \(Int(alt.refreshRate))Hz -> \(Int(cur.refreshRate))Hz")
    guard appTargetIsCurrent() else { exit(1) }
    let result = apply(alt)
    Thread.sleep(forTimeInterval: 2)
    let switched = modeMatches(alt)
    guard restore(cur) else {
        print("ROLLBACK_FAILED: original display mode not confirmed")
        exit(2)
    }
    guard result == .success, switched else { exit(1) }
    print("done")

default:
    print("usage: displayretime list|probe|cycle|refresh [--id N]"); exit(1)
}
