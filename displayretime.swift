import Foundation
import CoreGraphics

// displayretime — 通过分辨率循环触发 DP 链路重训，不碰显示器电源。
// 用法：
//   displayretime list            列出所有显示器的 id / 分辨率 / 主屏标记
//   displayretime probe [--id N]  列出目标屏当前模式与可用模式
//   displayretime cycle [--id N]  切到不同分辨率再切回（触发重训）
//   displayretime refresh [--id N] 切刷新率再切回（更轻微，但常不触发物理层重训）
//   不传 --id 时用 CGMainDisplayID()。注意：从 App fork 的子进程里 CGMainDisplayID()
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

let targetID: CGDirectDisplayID = explicitID ?? CGMainDisplayID()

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
    var conf: CGDisplayConfigRef?
    guard CGBeginDisplayConfiguration(&conf) == CGError.success, let c = conf else { return .failure }
    CGConfigureDisplayWithDisplayMode(c, targetID, mode, nil)
    return CGCompleteDisplayConfiguration(c, .permanently)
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
        let e = apply(cand)
        lastErr = e.rawValue
        if e == CGError.success {
            applied = cand
            print("cycle id=\(targetID): \(modeDesc(cur)) -> \(modeDesc(cand)) -> \(modeDesc(cur))")
            break
        }
    }
    Thread.sleep(forTimeInterval: 2)
    let e2 = apply(cur)
    if let a = applied, e2 == CGError.success {
        print("done alt=\(modeDesc(a)) back=\(e2.rawValue)")
    } else {
        print("FAILED all alt modes, lastErr=\(lastErr) back=\(e2.rawValue)")
        exit(1)
    }

case "refresh":
    guard let alt = modes.first(where: { m in
        m.width == cur.width && m.height == cur.height && m.refreshRate != cur.refreshRate
    }) else {
        print("NO_ALT_REFRESH"); exit(1)
    }
    print("refresh: \(Int(cur.refreshRate))Hz -> \(Int(alt.refreshRate))Hz -> \(Int(cur.refreshRate))Hz")
    _ = apply(alt)
    Thread.sleep(forTimeInterval: 2)
    _ = apply(cur)
    print("done")

default:
    print("usage: displayretime list|probe|cycle|refresh [--id N]"); exit(1)
}
