import AppKit
import CoreAudio
import AudioToolbox
import CoreGraphics
import IOKit.pwr_mgt
import Darwin
import QuartzCore
import UserNotifications

// MARK: - Localization (en / zh)
private enum L10n {
    static let table: [String: [String: String]] = [
        "en": [
            "fix": "Fix audio now…", "off": "Turn display off",
            "auto": "Auto fix", "sleep": "Prevent display sleep", "login": "Launch at login",
            "quit": "Quit", "lang": "Language", "version": "Version",
            "stuck": "Status: audio stuck", "healthy": "Status: healthy",
            "last": "Last check:", "fixes": "Fixes:",
            "tipStuck": "Audio stuck — click to retrain display", "tipHealthy": "Audio healthy",
            "notify": "Fix notifications", "notifyNeedsAuth": "needs permission", "export": "Export diagnostics…",
            "update": "Check for updates", "updateAvail": "Update available",
            "fixOK": "Audio is back! (゜-゜)つロ", "fixOKBody": "Display audio is restored. Cheers~ 🍻",
            "fixFail": "Audio recovery failed", "fixFailBody": "Retries exhausted. Check the cable or use \"Fix audio now…\" in the menu bar.",
            "exportFail": "Diagnostics export failed", "exportFailBody": "Could not write the report to the Desktop. Check file permissions.",
        ],
        "zh": [
            "fix": "立即修复音频…", "off": "关闭显示器",
            "auto": "自动修复", "sleep": "防止显示器休眠", "login": "开机自启",
            "quit": "退出", "lang": "语言", "version": "版本",
            "stuck": "状态：音频卡死", "healthy": "状态：正常",
            "last": "上次检查：", "fixes": "修复次数：",
            "tipStuck": "音频卡死 — 点击重训显示器", "tipHealthy": "音频正常",
            "notify": "修复结果通知", "notifyNeedsAuth": "需授权", "export": "导出诊断报告…",
            "update": "检查更新", "updateAvail": "发现新版本",
            "fixOK": "音频回来啦！(゜-゜)つロ", "fixOKBody": "显示器音频已恢复，干杯~ 🍻",
            "fixFail": "自动修复失败", "fixFailBody": "已重试仍无音频，请检查线缆或点击菜单栏「立即修复音频…」",
            "exportFail": "诊断报告导出失败", "exportFailBody": "无法写入桌面，请检查文件权限。",
        ],
    ]
}
private func L(_ key: String, _ lang: String) -> String {
    L10n.table[lang]?[key] ?? L10n.table["en"]?[key] ?? key
}

private let logFile = "/tmp/audiowake.log"
private let maxLogBytes = 2 * 1024 * 1024
// ASCII numeric dates must not follow the user's system calendar (e.g. Buddhist/Japanese).
private func fixedDateFormatter(_ format: String) -> DateFormatter {
    let f = DateFormatter()
    f.dateFormat = format
    f.locale = Locale(identifier: "en_US_POSIX")
    f.calendar = Calendar(identifier: .gregorian)
    return f
}
// Shared-lock snapshot so diagnostics export never reads a half-written or half-trimmed line.
private func readLogSnapshot() -> String? {
    let fd = open(logFile, O_RDONLY)
    guard fd >= 0 else { return nil }
    flock(fd, LOCK_SH)
    defer { flock(fd, LOCK_UN); close(fd) }
    var data = Data()
    var buf = [UInt8](repeating: 0, count: 64 * 1024)
    while true {
        let n = read(fd, &buf, buf.count)
        if n <= 0 { break }
        data.append(buf, count: n)
    }
    return String(data: data, encoding: .utf8)
}
private func awlog(_ msg: String) {
    // flock protects concurrent writes from multiple app instances; NSLock alone is process-local.
    let fd = open(logFile, O_WRONLY | O_CREAT | O_APPEND, 0o644)
    guard fd >= 0 else { return }
    flock(fd, LOCK_EX)
    defer { flock(fd, LOCK_UN); close(fd) }
    let fm = FileManager.default
    // Keep the log bounded: trim to the last 256 KB on a line boundary.
    if let attrs = try? fm.attributesOfItem(atPath: logFile),
       let sz = attrs[.size] as? NSNumber, sz.intValue > maxLogBytes,
       let data = try? Data(contentsOf: URL(fileURLWithPath: logFile)) {
        let start = max(0, data.count - 256 * 1024)
        var lineStart = start
        while lineStart < data.count && data[lineStart] != 10 { lineStart += 1 }
        if lineStart < data.count { lineStart += 1 }
        let tail = data.subdata(in: lineStart..<data.count)
        try? tail.write(to: URL(fileURLWithPath: logFile))
        _ = lseek(fd, 0, SEEK_END)
    }
    let s = Data("\(Date()) \(msg)\n".utf8)
    s.withUnsafeBytes { _ = write(fd, $0.baseAddress, s.count) }
}

// AudioFix — menu bar audio guardian
// Core fix: switch default output sample rate 48k -> 44.1k -> 48k, forcing the DCP
// audio engine to rebuild (workaround for the macOS 27 DP audio loss after display sleep).
//
// Key design decisions:
//   1) Event-driven: probe audio after wake and display reconfiguration events instead of
//      waiting for the 30s fallback poll. Display hot-plug gets a proactive retrain.
//   2) Launch at login: menu toggle installs/removes a LaunchAgent.
//   3) Status bar icon styles: selectable from the menu, persisted via UserDefaults.

// Custom slider cell: [small speaker] adaptive track/fill/thumb [large speaker].
// Use dynamic system colors so the slider stays visible in both light and dark menus.
private final class VolumeSliderCell: NSSliderCell {
    override func knobRect(flipped: Bool) -> NSRect {
        // Center follows the value fraction so 100% puts the center at the track's right edge.
        let track = super.barRect(flipped: flipped)
        let k: CGFloat = 16
        let span = maxValue - minValue
        let frac = span > 0 ? CGFloat((doubleValue - minValue) / span) : 0
        let cx = track.minX + track.width * frac
        return NSRect(x: cx - k / 2, y: track.midY - k / 2, width: k, height: k)
    }
    override func drawBar(inside rect: NSRect, flipped: Bool) {
        let h: CGFloat = 5
        let track = NSRect(x: rect.minX, y: rect.midY - h / 2, width: rect.width, height: h)
        NSColor.tertiaryLabelColor.setFill()
        NSBezierPath(roundedRect: track, xRadius: h / 2, yRadius: h / 2).fill()
        // Fill by value fraction so 100% reaches the right edge
        let span = maxValue - minValue
        let frac = span > 0 ? CGFloat((doubleValue - minValue) / span) : 0
        let fw = max(0, min(track.width, track.width * frac))
        if fw > 0.5 {
            NSColor.labelColor.setFill()
            NSBezierPath(roundedRect: NSRect(x: track.minX, y: track.minY, width: fw, height: h),
                         xRadius: h / 2, yRadius: h / 2).fill()
        }
    }
    override func drawKnob(_ knobRect: NSRect) {
        NSColor.windowBackgroundColor.setFill()
        NSBezierPath(ovalIn: knobRect).fill()
        NSColor.labelColor.setStroke()
        let outline = NSBezierPath(ovalIn: knobRect.insetBy(dx: 0.5, dy: 0.5))
        outline.lineWidth = 1
        outline.stroke()
    }
}

private final class VolumeView: NSView {
    private let slider = NSSlider()
    private let leftIcon = NSImageView()
    private let rightIcon = NSImageView()
    private let tickSound: NSSound? = {
        if let url = Bundle.main.url(forResource: "bili_tick", withExtension: "wav"),
           let s = NSSound(contentsOfFile: url.path, byReference: false) { return s }
        return NSSound(named: "Pop")
    }()
    private var lastTick: TimeInterval = 0
    var onSet: ((Int) -> Void)?
    private var updating = false

    // Short feedback tone on volume change; throttled so scrolling doesn't stack sounds.
    private func playTick() {
        let now = Date().timeIntervalSinceReferenceDate
        guard now - lastTick > 0.05 else { return }
        lastTick = now
        tickSound?.stop()
        tickSound?.play()
    }

    init() {
        // View width 276pt (matches the icon picker); separators span 31..274.5pt in view coords
        super.init(frame: NSRect(x: 0, y: 0, width: 276, height: 30))
        let pad: CGFloat = 31

        func configIcon(_ iv: NSImageView, _ name: String, _ x: CGFloat, _ w: CGFloat) {
            iv.frame = NSRect(x: x, y: 6, width: w, height: 18)
            iv.imageScaling = .scaleProportionallyDown
            if let s = NSImage(systemSymbolName: name, accessibilityDescription: nil) {
                let cfg = NSImage.SymbolConfiguration(pointSize: 13, weight: .semibold)
                iv.image = s.withSymbolConfiguration(cfg) ?? s
            }
            iv.contentTintColor = .controlTextColor
        }
        configIcon(leftIcon, "speaker.fill", pad, 18)
        configIcon(rightIcon, "speaker.wave.3.fill", 276 - pad - 20, 22)
        addSubview(leftIcon); addSubview(rightIcon)

        // Leave room for the knob at both ends so it never overlaps the speaker icons
        slider.frame = NSRect(x: pad + 30, y: 4, width: 276 - pad * 2 - 60, height: 22)
        slider.cell = VolumeSliderCell()
        slider.isContinuous = false   // write DDC only on release, avoid a burst of calls while dragging
        slider.minValue = 0; slider.maxValue = 100
        slider.target = self; slider.action = #selector(sliderChanged)
        addSubview(slider)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
    override var intrinsicContentSize: NSSize { frame.size }

    func setVolume(_ v: Int, available: Bool) {
        updating = true
        slider.intValue = Int32(available ? v : 0)
        slider.isEnabled = available
        leftIcon.contentTintColor = available ? .controlTextColor : .tertiaryLabelColor
        rightIcon.contentTintColor = available ? .controlTextColor : .tertiaryLabelColor
        updating = false
    }
    @objc private func sliderChanged() {
        guard !updating else { return }
        playTick()
        onSet?(Int(slider.intValue))
    }

    override func scrollWheel(with event: NSEvent) {
        let dy = event.scrollingDeltaY
        guard slider.isEnabled, dy != 0 else { return }
        let cur = Int(slider.intValue)
        let next = max(0, min(100, cur + (dy > 0 ? 1 : -1)))
        guard next != cur else { return }
        updating = true
        slider.intValue = Int32(next)
        updating = false
        playTick()
        onSet?(next)
    }
}

// Horizontal icon picker: a row of icon buttons, tap to switch, no text.
private final class IconPickerView: NSView {
    private let cell: CGFloat = 28
    private let pad: CGFloat = 26
    private var buttons: [NSButton] = []
    var onSelect: ((Int) -> Void)?

    init(icons: [NSImage?], selected: Int) {
        super.init(frame: NSRect(x: 0, y: 0,
                                 width: CGFloat(icons.count) * cell + pad * 2,
                                 height: cell + 10))
        for (i, img) in icons.enumerated() {
            let b = NSButton(frame: NSRect(x: pad + CGFloat(i) * cell, y: 7,
                                           width: cell - 4, height: cell - 4))
            b.image = img
            b.imagePosition = .imageOnly
            b.isBordered = false
            b.focusRingType = .none
            b.target = self
            b.action = #selector(tap(_:))
            b.tag = i
            b.wantsLayer = true
            b.layer?.cornerRadius = 4
            b.layer?.backgroundColor = (i == selected)
                ? NSColor.selectedContentBackgroundColor.cgColor
                : NSColor.clear.cgColor
            buttons.append(b)
            addSubview(b)
        }
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func setSelected(_ index: Int) {
        for b in buttons {
            b.layer?.backgroundColor = (b.tag == index)
                ? NSColor.selectedContentBackgroundColor.cgColor
                : NSColor.clear.cgColor
        }
    }

    @objc private func tap(_ sender: NSButton) {
        setSelected(sender.tag)
        onSelect?(sender.tag)
    }

    override var intrinsicContentSize: NSSize { frame.size }
}

// Fullscreen easter-egg overlay: borderless, click-through, auto-dismiss.
// True Bilibili look, mirrored from egg-debug/index.html: white stroked danmaku,
// brand pink #FB7299 / blue #00AEEC, transparent stage over the desktop.
private final class FullscreenEggView: NSView {
    private let effect: Int
    private let w: CGFloat
    private let h: CGFloat
    // Mirrored from egg-debug/index.html DEFAULT
    private let dur: CFTimeInterval = 2.8
    private let density: CGFloat = 1
    private let fontSize: CGFloat = 26
    private let gap: CGFloat = 44
    private let speed: CGFloat = 1

    private let pink = NSColor(calibratedRed: 0.984, green: 0.447, blue: 0.600, alpha: 1)
    private let blue = NSColor(calibratedRed: 0, green: 0.682, blue: 0.925, alpha: 1)
    private let ink = NSColor(calibratedRed: 0.094, green: 0.098, blue: 0.110, alpha: 1)
    private let sub = NSColor(calibratedRed: 0.380, green: 0.400, blue: 0.427, alpha: 1)
    private let gray = NSColor(calibratedRed: 0.945, green: 0.949, blue: 0.953, alpha: 1)

    init(effect: Int, frame: NSRect) {
        self.effect = effect
        self.w = frame.width
        self.h = frame.height
        super.init(frame: frame)
        wantsLayer = true
        layer?.isOpaque = false
        layer?.backgroundColor = NSColor.clear.cgColor
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window != nil { build() }
    }

    // CSS y is measured from the top; CoreAnimation y from the bottom.
    private func py(_ cssY: CGFloat) -> CGFloat { h - cssY }

    private func timing(_ linear: Bool) -> CAMediaTimingFunction {
        linear ? CAMediaTimingFunction(name: .linear) : CAMediaTimingFunction(controlPoints: 0.22, 1, 0.36, 1)
    }
    private func anim(_ l: CALayer, _ key: String, from: Any, to: Any,
                      dur: CFTimeInterval, delay: CFTimeInterval = 0,
                      autorev: Bool = false, reps: Float = 0, linear: Bool = false) {
        let a = CABasicAnimation(keyPath: key)
        a.fromValue = from; a.toValue = to
        a.duration = dur; a.beginTime = CACurrentMediaTime() + delay
        a.fillMode = .forwards; a.isRemovedOnCompletion = false
        a.autoreverses = autorev; a.repeatCount = reps
        a.timingFunction = timing(linear)
        l.add(a, forKey: key + "\(delay)")
    }
    private func keyframes(_ l: CALayer, _ key: String, values: [Any],
                           dur: CFTimeInterval, delay: CFTimeInterval = 0,
                           reps: Float = 0, linear: Bool = false) {
        let a = CAKeyframeAnimation(keyPath: key)
        a.values = values
        a.duration = dur; a.beginTime = CACurrentMediaTime() + delay
        a.fillMode = .forwards; a.isRemovedOnCompletion = false
        a.repeatCount = reps
        a.timingFunction = timing(linear)
        l.add(a, forKey: key + "k\(delay)")
    }
    private func pop(_ l: CALayer, delay: CFTimeInterval) {
        keyframes(l, "transform.scale", values: [0.5, 1.06, 1], dur: 0.45, delay: delay)
        anim(l, "opacity", from: 0, to: 1, dur: 0.2, delay: delay)
    }
    private func rotateValues(_ degrees: [CGFloat]) -> [Any] {
        degrees.map { NSValue(caTransform3D: CATransform3DMakeRotation($0 * .pi / 180, 0, 0, 1)) }
    }

    private func text(_ s: String, _ size: CGFloat, _ color: NSColor,
                      _ cssX: CGFloat, _ cssY: CGFloat, stroke: Bool = false) -> CATextLayer {
        let l = CATextLayer()
        if stroke {
            let attrs: [NSAttributedString.Key: Any] = [
                .font: NSFont.systemFont(ofSize: size, weight: .medium),
                .foregroundColor: color,
                .strokeColor: NSColor.black.withAlphaComponent(0.82),
                .strokeWidth: -3.0,
                .shadow: {
                    let sh = NSShadow(); sh.shadowColor = NSColor.black.withAlphaComponent(0.45)
                    sh.shadowOffset = NSSize(width: 0, height: -1); sh.shadowBlurRadius = 2
                    return sh
                }()
            ]
            l.string = NSAttributedString(string: s, attributes: attrs)
        } else {
            l.string = s as NSString
            l.font = NSFont.systemFont(ofSize: size, weight: .semibold)
            l.fontSize = size
            l.foregroundColor = color.cgColor
        }
        l.alignmentMode = .center
        l.contentsScale = 2
        let tw = max(80, CGFloat((s as NSString).length) * size * 1.05)
        l.frame = CGRect(x: 0, y: 0, width: tw, height: size * 1.7)
        l.position = CGPoint(x: cssX, y: py(cssY))
        layer?.addSublayer(l)
        return l
    }
    private func block(_ s: String, _ color: NSColor, _ cssX: CGFloat, _ cssY: CGFloat,
                       _ bw: CGFloat, _ bh: CGFloat, size: CGFloat, radius: CGFloat = 0) -> CALayer {
        let l = CALayer()
        l.frame = CGRect(x: 0, y: 0, width: bw, height: bh)
        l.position = CGPoint(x: cssX, y: py(cssY))
        l.backgroundColor = color.cgColor
        l.cornerRadius = radius
        layer?.addSublayer(l)
        if !s.isEmpty {
            let t = CATextLayer()
            t.string = s as NSString
            t.font = NSFont.systemFont(ofSize: size, weight: .bold)
            t.fontSize = size
            t.foregroundColor = NSColor.white.cgColor
            t.alignmentMode = .center
            t.contentsScale = 2
            t.frame = l.bounds
            l.addSublayer(t)
        }
        return l
    }
    private func card(_ s: String, _ color: NSColor, _ cssX: CGFloat, _ cssY: CGFloat,
                      _ cw: CGFloat, _ ch: CGFloat, size: CGFloat,
                      fill: NSColor = .white, radius: CGFloat = 6) -> CALayer {
        let l = CALayer()
        l.frame = CGRect(x: 0, y: 0, width: cw, height: ch)
        l.position = CGPoint(x: cssX, y: py(cssY))
        l.backgroundColor = fill.cgColor
        l.cornerRadius = radius
        l.borderColor = NSColor(calibratedWhite: 0.89, alpha: 1).cgColor
        l.borderWidth = 1
        layer?.addSublayer(l)
        if !s.isEmpty {
            let t = CATextLayer()
            t.string = s as NSString
            t.font = NSFont.systemFont(ofSize: size, weight: .semibold)
            t.fontSize = size
            t.foregroundColor = color.cgColor
            t.alignmentMode = .center
            t.contentsScale = 2
            t.frame = l.bounds
            l.addSublayer(t)
        }
        return l
    }
    private func danmakuLoop(_ texts: [String], _ count: Int,
                             size: CGFloat? = nil, color: NSColor = .white) {
        let tracks = max(3, Int((h - 50) / gap))
        let n = max(1, Int(round(CGFloat(count) * density)))
        let sz = size ?? fontSize
        let spawnSpan = min(dur * 0.32, 1.2)
        let travel = min(dur * 0.68, 2.1) / Double(speed)
        for i in 0..<n {
            let s = texts[i % texts.count]
            let cssY = 30 + CGFloat(i % tracks) * gap
            let l = text(s, sz, color, w + 40, cssY, stroke: true)
            let tw = l.frame.width
            let dist = w + tw + 120
            anim(l, "position.x", from: w + 40, to: w + 40 - dist,
                 dur: travel, delay: Double(i) / Double(n) * spawnSpan, linear: true)
        }
    }

    private func build() {
        switch effect {
        case 1:
            danmakuLoop(["前方高能", "2333", "awsl", "打卡", "干杯~", "bilibili", "爷青回", "好耶", "空降成功", "UP主加油"], 16)
        case 2:
            let tv = card("📺", ink, w / 2, h / 2 - 30, 180, 150, size: 84,
                          fill: gray, radius: 12)
            keyframes(tv, "transform", values: rotateValues([0, 3, -3, 0]),
                      dur: 0.12, reps: 24, linear: true)
            let label = text("正在加载...", 20, sub, w / 2, h / 2 + 90)
            pop(label, delay: 0.2)
            for i in 0..<3 {
                let dot = block("", pink, w / 2 - 30 + CGFloat(i) * 30, h / 2 + 130, 14, 14, size: 1, radius: 7)
                keyframes(dot, "position.y", values: [dot.position.y, dot.position.y + 8, dot.position.y],
                          dur: 0.5, delay: Double(i) * 0.15, reps: 5)
            }
        case 3:
            for (i, s) in ["👍", "🪙", "⭐"].enumerated() {
                let x = w / 2 + CGFloat(i - 1) * 180
                let d = card(s, pink, x, h / 2 + 30, 120, 120, size: 64)
                pop(d, delay: Double(i) * 0.35)
                let label = text(["点赞", "投币", "收藏"][i], 20, pink, x, h / 2 + 130)
                pop(label, delay: Double(i) * 0.35 + 0.2)
            }
        case 4:
            danmakuLoop(["干杯~(゜-゜)つロ", "干杯~", "好耶", "再来一杯", "2333"], 18)
            let c = text("🍻", 96, .white, w / 2, h / 2, stroke: true)
            pop(c, delay: 0.6)
        case 5:
            danmakuLoop(["再来一遍", "再来一遍", "再来一遍", "前方高能", "666666"], 22, size: fontSize + 4)
            let s = text("再来一遍", fontSize + 18, .white, w / 2, h / 2, stroke: true)
            keyframes(s, "position.x", values: [s.position.x, s.position.x + 6, s.position.x - 6, s.position.x],
                      dur: 0.1, delay: 0.5, reps: 12, linear: true)
        case 6:
            let a = block("22", pink, w / 2 - 140, h / 2 + 30, 180, 180, size: 88)
            let b = block("33", blue, w / 2 + 140, h / 2 + 30, 180, 180, size: 88)
            anim(a, "position.x", from: -(w / 2 + 300), to: w / 2 - 140, dur: 0.8)
            anim(b, "position.x", from: w + w / 2 + 300, to: w / 2 + 140, dur: 0.8)
        case 7:
            for (i, s) in ["3  小伙伴", "2  好友", "1  你"].enumerated() {
                let cssY = h / 2 - 110 + CGFloat(2 - i) * 92
                let d = card(s, i == 2 ? pink : ink, w / 2, -120, 420, 66,
                             size: i == 2 ? 34 : 26)
                anim(d, "position.y", from: py(-120), to: py(cssY), dur: 0.6, delay: Double(i) * 0.12)
            }
        case 8:
            let box = card("", .white, w / 2, h / 2 + 30, 560, 120, size: 1, radius: 6)
            pop(box, delay: 0.1)
            _ = block("", gray, w / 2, h / 2 + 30, 500, 34, size: 1, radius: 4)
            let fill = block("", pink, w / 2 - 250, h / 2 + 13, 500, 34, size: 1, radius: 4)
            fill.anchorPoint = CGPoint(x: 0, y: 0.5)
            fill.position = CGPoint(x: w / 2 - 250, y: py(h / 2 + 30))
            anim(fill, "transform.scale.x", from: 0, to: 1, dur: min(dur - 0.5, 1.6), delay: 0.25)
            let bolt = text("⚡", 64, .white, w / 2, h / 2 - 60, stroke: true)
            pop(bolt, delay: 1.5)
        case 9:
            let line = block("", .white, w / 2, h / 2, min(w * 0.7, 560), 4, size: 1)
            keyframes(line, "opacity", values: [0, 1, 1, 0], dur: 1.6, linear: true)
            anim(line, "transform.scale.x", from: 0.02, to: 1, dur: 0.6)
            let flash = block("", .white, w / 2, h / 2, min(w * 0.7, 560), min(h * 0.7, 340), size: 1)
            keyframes(flash, "transform.scale.y", values: [0.005, 1], dur: 0.7, delay: 0.35)
            keyframes(flash, "opacity", values: [0.9, 0.12], dur: 0.7, delay: 0.35)
            let logo = text("bilibili", 64, pink, w / 2, h / 2 - 10)
            pop(logo, delay: 0.95)
            let sub2 = text("(゜-゜)つロ 乾杯~", 22, NSColor(calibratedWhite: 0.79, alpha: 1), w / 2, h / 2 + 70)
            pop(sub2, delay: 1.25)
        default:
            let g = text("🎁", 120, .white, w / 2, h / 2 + 20, stroke: true)
            pop(g, delay: 0.2)
            danmakuLoop(["感谢打赏", "好耶", "老板大气", "2333", "bilibili"], 14)
        }
    }
}

private final class EggWindow: NSWindow {
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
}

final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate, UNUserNotificationCenterDelegate {
    private let prefs = UserDefaults.standard
    private lazy var lang: String = {
        // Manual choice wins; otherwise follow the system's preferred language.
        if let v = prefs.string(forKey: "lang"), L10n.table[v] != nil { return v }
        let sys = Locale.preferredLanguages.first ?? "en"
        return sys.lowercased().hasPrefix("zh") ? "zh" : "en"
    }()
    private func t(_ key: String) -> String { L(key, lang) }
    private var appVersion: String {
        Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "0.01"
    }

    // Easter egg: double-click the menu bar icon → 2s B-style animation.
    private var eggActive = false
    private var eggPhase = 0
    private var eggAnimTimer: Timer?
    private var eggSession = 0
    private let eggIcons = ["📺", "🫘", "🍀", "🐧"]
    private let eggSound: NSSound? = {
        if let url = Bundle.main.url(forResource: "bili_egg", withExtension: "wav"),
           let s = NSSound(contentsOfFile: url.path, byReference: false) { return s }
        return NSSound(named: "Tink")
    }()
    @objc private func eggTick() {
        eggPhase = (eggPhase + 1) % eggIcons.count
        refreshUI()
    }
    private func triggerEgg() {
        eggSession += 1
        let session = eggSession
        eggActive = true
        eggPhase = 0
        eggSound?.stop(); eggSound?.play()
        awlog("easter egg triggered (゜-゜)つロ 干杯~")
        eggAnimTimer?.invalidate()
        eggAnimTimer = Timer.scheduledTimer(timeInterval: 0.25, target: self,
                                            selector: #selector(eggTick), userInfo: nil, repeats: true)
        refreshUI()
        DispatchQueue.main.asyncAfter(deadline: .now() + 2) { [weak self] in
            guard let self = self, self.eggSession == session else { return }
            self.eggActive = false
            self.eggAnimTimer?.invalidate()
            self.eggAnimTimer = nil
            self.refreshUI()
        }
    }

    // Status bar icon candidates: symbol = SF Symbol (mono template); emoji = colorful icon.
    private let iconStyles: [(title: String, symbol: String, emoji: String)] = [
        ("Speaker",    "speaker.wave.2.fill", ""),
        ("Headphones", "headphones", ""),
        ("Note",       "music.note", ""),
        ("HiFi",       "hifispeaker.fill", ""),
        ("Waveform",   "waveform.path.ecg", ""),
        ("Waves",      "dot.radiowaves.left.and.right", ""),
        ("🫘 Bean",    "", "🫘"),
        ("🍀 Clover",  "", "🍀"),
    ]
    private var iconStyle = 0

    // Target display = widest active EXTERNAL display by logical resolution.
    // Prefer external over built-in: on MacBook Pro the built-in 3456x2234 panel is wider
    // than a 2560x1440 external DP display, so max-width alone would cycle the wrong screen.
    // Do NOT use CGMainDisplayID(): from a CLI child process it can point at another display.
    private var displayID: CGDirectDisplayID {
        var cnt: UInt32 = 0
        CGGetOnlineDisplayList(0, nil, &cnt)
        var ids = [CGDirectDisplayID](repeating: 0, count: Int(cnt))
        CGGetOnlineDisplayList(cnt, &ids, &cnt)
        let active = ids.filter { CGDisplayIsActive($0) != 0 }
        let online = active.isEmpty ? ids : active
        let external = online.filter { CGDisplayIsBuiltin($0) == 0 }
        let pool = external.isEmpty ? online : external
        return pool.max(by: {
            (CGDisplayCopyDisplayMode($0)?.width ?? 0) < (CGDisplayCopyDisplayMode($1)?.width ?? 0)
        }) ?? CGMainDisplayID()
    }

    private var statusItem: NSStatusItem!
    private var statusMenu: NSMenu!
    private var timer: Timer?
    private var updateTimer: Timer?
    private let pollInterval: TimeInterval = 30    // fallback poll; event-driven path handles fast response
    private let recheckDelay: TimeInterval = 3     // re-check wait: act once the stuck state is confirmed
    private let suppressInterval: TimeInterval = 20 // cooldown after a fix, prevents repeat triggers
    private var autoFix = true
    private var preventSleep = false         // display sleep stays enabled by default; auto-fix covers audio loss
    private func loadBoolPreference(_ key: String, default defaultValue: Bool) -> Bool {
        prefs.object(forKey: key) == nil ? defaultValue : prefs.bool(forKey: key)
    }
    private var sleepAssertion: IOPMAssertionID = 0
    private var isStuck = false
    private var lastCheck = "--"
    private var fixCount = 0

    private var fixing = false
    private var manualFixInFlight = false
    private var suppressUntil = Date()
    private var wakeCheckPending = false
    private var ddcResetWorkItem: DispatchWorkItem?
    private var displayCheckWorkItem: DispatchWorkItem?
    private var recoveryRetryWorkItem: DispatchWorkItem?
    private var recoveryRetries = 0
    private var recoveryCycleID = 0
    private var knownGoodOutputUID = ""
    private var knownGoodOutputName = ""

    // Auto update check (GitHub Releases API, on launch and every 6h)
    private var updateAvailableVersion: String?
    private let updateCheckURL = "https://api.github.com/repos/yuxi1989/macos-displayport-audio-fix/releases/latest"
    private let updateCheckInterval: TimeInterval = 6 * 3600  // 6h
    private let updateReleaseURL = "https://github.com/yuxi1989/macos-displayport-audio-fix/releases/latest"

    // Fix-result notifications (opt-in via menu)
    private var notifyEnabled: Bool {
        get { loadBoolPreference("notify", default: true) }
        set { prefs.set(newValue, forKey: "notify") }
    }
    private var notificationAuthorized = false

    // coreaudiod timeline failures are the real symptom of the macOS 27 DCP bug;
    // monitor them as a second signal alongside the AudioUnit probe.
    private var lastTimelineFailureAt = Date.distantPast
    private var ignoreTimelineFailuresUntil = Date.distantPast
    private var logScanCursor = Date()
    private var logMonitorTimer: Timer?
    private var logScanInFlight = false
    private var logScanSuccessCount = 0

    private struct AudioOutputSnapshot {
        let id: AudioDeviceID
        let uid: String
        let name: String
        let transport: UInt32
        let outputChannels: UInt32
    }

    // DDC volume: auto-detect the first external display with a non-empty AN Serial (DDC-capable)
    private var ddcSerial = ""
    private var ddcDetecting = false
    private var ddcDetectGeneration = 0
    private var ddcVolume: Int = 0
    private var ddcAvailable = false
    private weak var volumeView: VolumeView?

    // Launch-at-login LaunchAgent
    private let agentLabel = "com.local.audiofix"
    private var agentPath: String { NSHomeDirectory() + "/Library/LaunchAgents/com.local.audiofix.plist" }
    private var launchAtLoginOn = false   // cached; verified on menu open and toggle
    // A plist pointing at an old app location is not "enabled" for this build.
    private func isLaunchAtLogin() -> Bool {
        guard let dict = NSDictionary(contentsOfFile: agentPath),
              let args = dict["ProgramArguments"] as? [String],
              args.contains(Bundle.main.bundlePath) else { return false }
        // A plist can exist on disk yet be disabled via `launchctl disable`.
        let disabled = runLaunchctl(["print-disabled", "gui/\(getuid())"])
        guard disabled.contains("exit=0") else { return false }
        for line in disabled.split(separator: "\n") {
            // `launchctl print-disabled` prints `"com.local.audiofix" => disabled` (or `enabled`).
            if line.contains("\"\(agentLabel)\"") && line.contains("=> disabled") { return false }
        }
        return true
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        iconStyle = prefs.integer(forKey: "iconStyle")
        if iconStyle < 0 || iconStyle >= iconStyles.count { iconStyle = 0 }
        autoFix = loadBoolPreference("autoFix", default: true)
        preventSleep = loadBoolPreference("preventSleep", default: false)
        launchAtLoginOn = isLaunchAtLogin()
        awlog("app started, displayID=\(displayID), preventSleep=\(preventSleep), poll=\(Int(pollInterval))s, launchAtLogin=\(launchAtLoginOn)")
        NSApp.setActivationPolicy(.accessory)
        if preventSleep { startPreventSleep() }
        registerWakeObserver()
        registerDisplayObserver()
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        installStatusItemClickHandling()
        buildMenu()
        refreshUI()
        refreshVolume()   // read volume once at startup so the badge shows immediately
        check()
        timer = Timer.scheduledTimer(timeInterval: pollInterval, target: self,
                                     selector: #selector(check), userInfo: nil, repeats: true)

        // Fix-result notifications
        UNUserNotificationCenter.current().delegate = self
        refreshNotificationAuthorization()
        startCoreAudioLogMonitor()
        // Auto update check: 3s after launch, then every 6h.
        DispatchQueue.main.asyncAfter(deadline: .now() + 3) { [weak self] in
            self?.checkForUpdates()
        }
        updateTimer = Timer.scheduledTimer(timeInterval: updateCheckInterval, target: self,
                                           selector: #selector(checkForUpdates), userInfo: nil, repeats: true)
    }

    // Display/system wake -> probe 2s later. Bypasses the up-to-30s fallback poll to cut fix latency.
    private func registerWakeObserver() {
        let nc = NSWorkspace.shared.notificationCenter
        nc.addObserver(forName: NSWorkspace.screensDidWakeNotification, object: nil, queue: .main) { [weak self] _ in
            self?.onWake()
        }
        nc.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) { [weak self] _ in
            self?.onWake()
        }
    }

    private func onWake() {
        guard !wakeCheckPending else { return }
        wakeCheckPending = true
        suppressUntil = Date()   // a new sleep cycle is an independent event; bypass the previous cooldown
        awlog("wake event → check in 2s")
        DispatchQueue.main.asyncAfter(deadline: .now() + 2) { [weak self] in
            self?.wakeCheckPending = false
            self?.check()
        }
    }

    // Display hot-plug can silently break the existing DP audio timeline. AppKit's screen
    // parameters notification covers both unplug and plug; debounce until topology settles.
    private func registerDisplayObserver() {
        NotificationCenter.default.addObserver(forName: NSApplication.didChangeScreenParametersNotification,
                                                object: nil, queue: .main) { [weak self] _ in
            self?.onDisplayReconfiguration()
        }
    }

    private func onDisplayReconfiguration() {
        ddcResetWorkItem?.cancel()
        displayCheckWorkItem?.cancel()
        awlog("display reconfiguration → check in 3s")
        // DDC cache invalidation must run regardless of the auto-fix toggle:
        // turning auto-fix off must not leave the volume slider bound to an old display.
        let ddcWork = DispatchWorkItem { [weak self] in
            guard let self = self else { return }
            // Invalidate any in-flight detection so it cannot write back a stale serial.
            self.ddcDetectGeneration += 1
            self.ddcDetecting = false
            self.ddcSerial = ""
            self.refreshVolume()
        }
        ddcResetWorkItem = ddcWork
        DispatchQueue.main.asyncAfter(deadline: .now() + 3, execute: ddcWork)

        let work = DispatchWorkItem { [weak self] in
            guard let self = self, self.autoFix else { return }
            self.runCheck(forceRecovery: true, reason: "display reconfiguration")
        }
        displayCheckWorkItem = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 3, execute: work)
    }

    // Uniform 18pt line height for menu text items (compact look)
    private func styledTitle(_ s: String) -> NSAttributedString {
        let p = NSMutableParagraphStyle()
        p.minimumLineHeight = 18
        p.maximumLineHeight = 18
        return NSAttributedString(string: s, attributes: [
            .font: NSFont.systemFont(ofSize: 13),
            .paragraphStyle: p,
        ])
    }
    private func menuItem(_ title: String, action: Selector?, key: String) -> NSMenuItem {
        let it = NSMenuItem(title: "", action: action, keyEquivalent: key)
        it.attributedTitle = styledTitle(title)
        return it
    }

    // Menu bar icon gestures: right-click opens menu; single click ignored;
    // double-click triggers the small egg; triple-click fires a random fullscreen egg.
    private var eventMonitor: Any?
    private var iconTaps = 0
    private var iconTapTimer: Timer?
    private var eggWindow: NSWindow?
    private var eggDismissTimer: Timer?
    private func installStatusItemClickHandling() {
        eventMonitor = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown]) { [weak self] event in
            guard let self = self,
                  let button = self.statusItem.button,
                  event.window === button.window,
                  button.frame.contains(event.locationInWindow) else { return event }
            if event.type == .rightMouseDown {
                let b = button
                // Pin the menu to the system appearance, not the status item button's
                // wallpaper-derived vibrant appearance (macOS 26+ can make the button
                // DarkAqua over a dark wallpaper region while the system is in Light mode).
                self.statusMenu.appearance = NSApp.effectiveAppearance
                self.statusMenu.popUp(positioning: nil,
                                      at: NSPoint(x: 0, y: b.bounds.height + 4),
                                      in: b)
                return nil
            }
            self.countIconTap()
            return nil
        }
    }
    private func countIconTap() {
        iconTaps += 1
        iconTapTimer?.invalidate()
        iconTapTimer = Timer.scheduledTimer(timeInterval: 0.32, target: self,
                                            selector: #selector(resolveIconTaps), userInfo: nil, repeats: false)
    }
    @objc private func resolveIconTaps() {
        let n = iconTaps
        iconTaps = 0
        if n == 2 { triggerEgg() }
        else if n >= 3 { showFullscreenEgg() }
    }
    private func showFullscreenEgg() {
        eggDismissTimer?.invalidate()
        eggWindow?.orderOut(nil)
        eggWindow = nil

        let screen = NSScreen.main?.frame ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
        let win = EggWindow(contentRect: screen, styleMask: .borderless, backing: .buffered, defer: false)
        win.level = .screenSaver
        win.isOpaque = false
        win.backgroundColor = .clear
        win.ignoresMouseEvents = true
        win.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary]
        win.alphaValue = 0
        let picked = Int.random(in: 1...10)
        win.contentView = FullscreenEggView(effect: picked, frame: screen)
        win.orderFrontRegardless()
        eggWindow = win
        NSAnimationContext.runAnimationGroup { $0.duration = 0.18; win.animator().alphaValue = 1 }
        eggSound?.stop(); eggSound?.play()
        awlog("fullscreen easter egg #\(picked)")
        // Do not rely on NSAnimationContext completion: it can stay pending on an
        // accessory-app overlay and leave the click-through window on screen forever.
        eggDismissTimer = Timer.scheduledTimer(withTimeInterval: 2.8, repeats: false) { [weak self] _ in
            win.orderOut(nil)
            if self?.eggWindow === win {
                self?.eggWindow = nil
                self?.eggDismissTimer = nil
            }
            awlog("fullscreen easter egg dismissed")
        }
    }

    @objc private func openGitHub() {
        if let url = URL(string: "https://github.com/yuxi1989/macos-displayport-audio-fix") {
            NSWorkspace.shared.open(url)
        }
    }

    // MARK: - Auto update check
    private func compareVersions(_ a: String, _ b: String) -> Int {
        let nums = { (s: String) -> [Int] in
            let core = s.trimmingCharacters(in: .whitespacesAndNewlines)
                       .replacingOccurrences(of: "v", with: "")
                       .split(separator: "-").first ?? ""
            return core.split(separator: ".").map { Int($0) ?? 0 }
        }
        let x = nums(a), y = nums(b)
        for i in 0..<max(x.count, y.count) {
            let xi = i < x.count ? x[i] : 0
            let yi = i < y.count ? y[i] : 0
            if xi != yi { return xi > yi ? 1 : -1 }
        }
        return 0
    }

    @objc private func checkForUpdates() {
        guard let url = URL(string: updateCheckURL) else { return }
        var req = URLRequest(url: url)
        req.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        req.timeoutInterval = 10
        URLSession.shared.dataTask(with: req) { [weak self] data, response, error in
            guard let self = self else { return }
            if let e = error { awlog("update check failed: \(e.localizedDescription)"); return }
            guard let data = data,
                  let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let tag = json["tag_name"] as? String else {
                awlog("update check: bad response")
                return
            }
            let remote = tag.trimmingCharacters(in: .whitespacesAndNewlines)
            let newer = self.compareVersions(remote, self.appVersion) > 0
            awlog("update check: remote=\(remote) local=\(self.appVersion) newer=\(newer)")
            DispatchQueue.main.async {
                self.updateAvailableVersion = newer ? remote : nil
                self.refreshUI()
            }
        }.resume()
    }

    @objc private func openReleases() {
        if let url = URL(string: updateReleaseURL) { NSWorkspace.shared.open(url) }
    }

    // MARK: - Fix-result notifications
    // Opt-in from the menu. Never prompt on launch; ask only when the user
    // explicitly enables notifications, and keep the menu state truthful.
    private func refreshNotificationAuthorization() {
        UNUserNotificationCenter.current().getNotificationSettings { [weak self] settings in
            let status = settings.authorizationStatus
            let ok = status == .authorized
            DispatchQueue.main.async {
                guard let self = self else { return }
                self.notificationAuthorized = ok
                // Respect a system-level denial instead of showing "needs permission" forever.
                if status == .denied && self.notifyEnabled { self.notifyEnabled = false }
                self.refreshUI()
            }
        }
    }

    private func sendNotification(title: String, body: String) {
        guard notifyEnabled else { return }
        guard notificationAuthorized else {
            awlog("notification skipped — system permission not granted")
            return
        }
        let content = UNMutableNotificationContent()
        content.title = title
        content.body = body
        content.sound = .default
        let request = UNNotificationRequest(identifier: "audiofix.\(UUID().uuidString)",
                                            content: content, trigger: nil)
        UNUserNotificationCenter.current().add(request) { error in
            if let e = error { awlog("notification error: \(e.localizedDescription)") }
        }
    }

    func userNotificationCenter(_ center: UNUserNotificationCenter,
                                willPresent notification: UNNotification,
                                withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void) {
        completionHandler([.banner, .sound])
    }

    @objc private func toggleNotify() {
        // Default-on but not yet authorized: first click grants permission instead of turning it off.
        if notifyEnabled && !notificationAuthorized {
            UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound]) { [weak self] granted, _ in
                awlog("notification authorization granted=\(granted)")
                DispatchQueue.main.async {
                    guard let self = self else { return }
                    self.notificationAuthorized = granted
                    if !granted { self.notifyEnabled = false }
                    self.refreshUI()
                }
            }
            return
        }
        notifyEnabled.toggle()
        if notifyEnabled {
            UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound]) { [weak self] granted, _ in
                awlog("notification authorization granted=\(granted)")
                DispatchQueue.main.async {
                    guard let self = self else { return }
                    self.notificationAuthorized = granted
                    if !granted { self.notifyEnabled = false }
                    self.refreshUI()
                }
            }
        } else {
            refreshNotificationAuthorization()
        }
        awlog("notifications → \(notifyEnabled)")
        refreshUI()
    }

    // MARK: - Diagnostics export
    @objc private func exportDiagnostics() {
        var lines: [String] = []
        lines.append("=== SleepAudioFix Diagnostics ===")
        lines.append("Generated: \(Date())")
        lines.append("App version: \(appVersion)")
        lines.append("macOS: \(ProcessInfo.processInfo.operatingSystemVersionString)")
        lines.append("Auto fix: \(autoFix), fixes so far: \(fixCount), stuck now: \(isStuck)")
        lines.append("Known-good output: \(knownGoodOutputName) uid=\(knownGoodOutputUID)")
        lines.append("Target display ID: \(displayID)")
        lines.append("Last coreaudiod timeline failure: \(lastTimelineFailureAt)")
        lines.append("")
        lines.append("--- Displays ---")
        var cnt: UInt32 = 0
        CGGetOnlineDisplayList(0, nil, &cnt)
        var ids = [CGDirectDisplayID](repeating: 0, count: Int(cnt))
        CGGetOnlineDisplayList(cnt, &ids, &cnt)
        for id in ids {
            let mode = CGDisplayCopyDisplayMode(id)
            lines.append("id=\(id) active=\(CGDisplayIsActive(id) != 0) main=\(CGDisplayIsMain(id) != 0) builtin=\(CGDisplayIsBuiltin(id) != 0) logical=\(mode?.width ?? 0)x\(mode?.height ?? 0) backing=\(mode?.pixelWidth ?? 0)x\(mode?.pixelHeight ?? 0) @\(Int(mode?.refreshRate ?? 0))Hz")
        }
        lines.append("")
        lines.append("--- Audio outputs ---")
        if let out = defaultOutputSnapshot() {
            lines.append("default: \(out.name) uid=\(out.uid) transport=\(out.transport) channels=\(out.outputChannels)")
        } else {
            lines.append("default: (none)")
        }
        lines.append("")
        lines.append("--- Log tail (last 200 lines) ---")
        if let log = readLogSnapshot() {
            let tail = log.split(separator: "\n").suffix(200).joined(separator: "\n")
            lines.append(tail)
        } else {
            lines.append("(no log file)")
        }
        let text = lines.joined(separator: "\n")

        let fmt = fixedDateFormatter("yyyyMMdd-HHmmss.SSS")
        let path = NSHomeDirectory() + "/Desktop/AudioFix-diagnostics-\(fmt.string(from: Date())).txt"
        do {
            try text.write(toFile: path, atomically: true, encoding: .utf8)
            awlog("diagnostics exported: \(path)")
            NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: path)])
        } catch {
            awlog("diagnostics export failed: \(error)")
            sendNotification(title: t("exportFail"), body: t("exportFailBody"))
        }
    }

    private func buildMenu() {
        let m = NSMenu()

        // ① Volume slider: top of the menu
        let vv = VolumeView()
        vv.onSet = { [weak self] v in self?.setVolume(v) }
        vv.setVolume(ddcVolume, available: ddcAvailable)
        volumeView = vv
        let volItem = NSMenuItem(title: "", action: nil, keyEquivalent: "")
        volItem.tag = 8
        volItem.view = vv
        m.addItem(volItem)
        m.addItem(NSMenuItem.separator())

        // ② Icon picker: below the volume slider, no text label
        let iconItem = NSMenuItem(title: "", action: nil, keyEquivalent: "")
        iconItem.tag = 7
        let picker = IconPickerView(icons: iconStyles.indices.map { menuImage(for: $0) },
                                    selected: iconStyle)
        picker.onSelect = { [weak self] i in self?.selectIcon(i) }
        iconItem.view = picker
        m.addItem(iconItem)
        m.addItem(NSMenuItem.separator())

        // ③ Status section
        for tag in 1...3 {
            let item = NSMenuItem(title: "", action: nil, keyEquivalent: "")
            item.isEnabled = false
            item.tag = tag
            m.addItem(item)
        }
        m.addItem(NSMenuItem.separator())

        // ④ Actions
        m.addItem(menuItem(t("fix"), action: #selector(fixManual), key: "f"))
        m.addItem(menuItem(t("off"), action: #selector(turnOffDisplay), key: "d"))
        m.addItem(menuItem(t("export"), action: #selector(exportDiagnostics), key: "e"))
        m.addItem(NSMenuItem.separator())

        // ⑤ Toggles (settings, at the bottom)
        let auto = menuItem(t("auto"), action: #selector(toggleAuto), key: "a")
        auto.tag = 4
        m.addItem(auto)
        let ps = menuItem(t("sleep"), action: #selector(togglePreventSleep), key: "s")
        ps.tag = 5
        m.addItem(ps)
        let la = menuItem(t("login"), action: #selector(toggleLaunchAtLogin), key: "l")
        la.tag = 6
        m.addItem(la)
        let notify = menuItem(t("notify"), action: #selector(toggleNotify), key: "n")
        notify.tag = 12
        m.addItem(notify)
        m.addItem(NSMenuItem.separator())

        // ⑥ Language switch + version display
        let langItem = menuItem("\(t("lang")): \(lang == "zh" ? "中文" : "English")",
                                action: #selector(toggleLanguage), key: "")
        langItem.tag = 9
        m.addItem(langItem)
        let verItem = menuItem("\(t("version")) \(appVersion)", action: #selector(openGitHub), key: "")
        verItem.tag = 10
        m.addItem(verItem)
        let updItem = menuItem(t("updateAvail"), action: #selector(openReleases), key: "")
        updItem.tag = 11
        m.addItem(updItem)
        m.addItem(NSMenuItem.separator())

        m.addItem(menuItem(t("quit"), action: #selector(quitApp), key: ""))
        statusMenu = m
        statusMenu.delegate = self
        // No statusItem.menu: left-click must stay inert; right-click opens via NSMenu.popUp.
    }

    func menuWillOpen(_ menu: NSMenu) {
        launchAtLoginOn = isLaunchAtLogin()
        refreshVolume()
    }

    // Fixed-size SF Symbol so menu items render correctly
    private func symbolImage(_ symbol: String, pointSize: CGFloat) -> NSImage? {
        guard let base = NSImage(systemSymbolName: symbol, accessibilityDescription: nil) else { return nil }
        let cfg = NSImage.SymbolConfiguration(pointSize: pointSize, weight: .regular)
        let img = base.withSymbolConfiguration(cfg) ?? base
        img.isTemplate = true
        return img
    }

    // Icon preview inside the menu (small)
    private func menuImage(for index: Int) -> NSImage? {
        let s = iconStyles[index]
        if !s.emoji.isEmpty {
            return emojiImage(s.emoji, size: 16, point: 13)
        }
        return symbolImage(s.symbol, pointSize: 14)
    }

    // Render an emoji as a colorful NSImage (isTemplate=false keeps the original colors)
    private func emojiImage(_ emoji: String, size: CGFloat, point: CGFloat) -> NSImage {
        let img = NSImage(size: NSSize(width: size, height: size))
        let a = NSAttributedString(string: emoji,
                                   attributes: [.font: NSFont.systemFont(ofSize: point)])
        img.lockFocus()
        a.draw(at: NSPoint(x: (size - point) / 2, y: (size - point) / 2))
        img.unlockFocus()
        img.isTemplate = false
        return img
    }

    // Overlay a volume number badge at the icon's top-right corner
    private func withVolumeBadge(_ base: NSImage?, volume: Int, available: Bool) -> NSImage? {
        guard let base = base, available else { return base }
        let w: CGFloat = 30, h: CGFloat = 20
        let out = NSImage(size: NSSize(width: w, height: h))
        out.lockFocus()
        base.draw(in: NSRect(x: 0, y: 0, width: 18, height: 18))
        let text = "\(volume)" as NSString
        let font = NSFont.boldSystemFont(ofSize: 9)
        let tw = text.size(withAttributes: [.font: font]).width
        let bw = max(12, tw + 3)
        let bx = w - bw          // right side
        let by = h - 12          // top (NSImage origin is bottom-left)
        NSColor.controlAccentColor.setFill()
        NSBezierPath(roundedRect: NSRect(x: bx, y: by, width: bw, height: 12),
                     xRadius: 4, yRadius: 4).fill()
        text.draw(at: NSPoint(x: bx + (bw - tw) / 2, y: by + 2),
                  withAttributes: [.font: font, .foregroundColor: NSColor.white])
        out.unlockFocus()
        out.isTemplate = false
        return out
    }

    private func statusImage() -> NSImage? {
        if eggActive {
            let e = emojiImage(eggIcons[eggPhase], size: 20, point: 16)
            return withVolumeBadge(e, volume: ddcVolume, available: ddcAvailable)
        }
        if isStuck {
            let i = NSImage(systemSymbolName: "speaker.slash.fill", accessibilityDescription: nil)
            i?.isTemplate = true
            return i
        }
        let idx = max(0, min(iconStyle, iconStyles.count - 1))
        let s = iconStyles[idx]
        let base: NSImage?
        if !s.emoji.isEmpty {
            base = emojiImage(s.emoji, size: 20, point: 16)
        } else if let i = symbolImage(s.symbol, pointSize: 16) {
            base = i
        } else {
            let f = NSImage(systemSymbolName: "speaker.wave.2.fill", accessibilityDescription: nil)
            f?.isTemplate = true
            base = f
        }
        return withVolumeBadge(base, volume: ddcVolume, available: ddcAvailable)
    }

    private func refreshUI() {
        statusMenu.item(withTag: 1)?.attributedTitle = styledTitle(isStuck ? t("stuck") : t("healthy"))
        statusMenu.item(withTag: 2)?.attributedTitle = styledTitle("\(t("last")) \(lastCheck)")
        statusMenu.item(withTag: 3)?.attributedTitle = styledTitle("\(t("fixes")) \(fixCount)")
        statusMenu.item(withTag: 4)?.state = autoFix ? .on : .off
        statusMenu.item(withTag: 5)?.state = preventSleep ? .on : .off
        statusMenu.item(withTag: 6)?.state = launchAtLoginOn ? .on : .off
        statusMenu.item(withTag: 12)?.state = notifyEnabled ? .on : .off
        statusMenu.item(withTag: 12)?.attributedTitle = styledTitle(
            notifyEnabled && !notificationAuthorized
                ? "\(t("notify")) (\(t("notifyNeedsAuth")))"
                : t("notify"))
        (statusMenu.item(withTag: 7)?.view as? IconPickerView)?.setSelected(iconStyle)
        statusMenu.item(withTag: 10)?.attributedTitle =
            styledTitle(eggActive ? "bilibili (゜-゜)つロ 干杯~" : "\(t("version")) \(appVersion)")
        if let v = updateAvailableVersion {
            let item = statusMenu.item(withTag: 11)
            item?.isHidden = false
            item?.attributedTitle = styledTitle("⬆️ \(t("updateAvail")) \(v)")
        } else {
            statusMenu.item(withTag: 11)?.isHidden = true
        }

        guard let button = statusItem.button else { return }
        button.image = statusImage()
        button.toolTip = eggActive ? "bilibili (゜-゜)つロ 干杯~" : (isStuck ? t("tipStuck") : t("tipHealthy"))
    }

    @objc private func toggleLanguage() {
        lang = (lang == "zh") ? "en" : "zh"
        prefs.set(lang, forKey: "lang")
        awlog("language → \(lang)")
        buildMenu()
        refreshUI()
    }

    private func selectIcon(_ i: Int) {
        guard i >= 0 && i < iconStyles.count else { return }
        iconStyle = i
        prefs.set(i, forKey: "iconStyle")
        awlog("icon style → \(iconStyles[i].title)")
        refreshUI()
    }

    // LaunchAgent: on = write plist + bootstrap; off = bootout + delete plist
    private func runLaunchctl(_ args: [String]) -> String {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/bin/launchctl")
        p.arguments = args
        let pipe = Pipe()
        p.standardOutput = pipe; p.standardError = pipe
        do { try p.run() } catch { return "spawn error: \(error)" }
        p.waitUntilExit()
        let out = String(data: pipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
        return "exit=\(p.terminationStatus) \(out.trimmingCharacters(in: .whitespacesAndNewlines))"
    }

    @objc private func toggleLaunchAtLogin() {
        let fm = FileManager.default
        let installed = launchAtLoginOn
        if fm.fileExists(atPath: agentPath) && !installed {
            // Stale agent from an older app location: clean it up before installing.
            let a = runLaunchctl(["bootout", "gui/\(getuid())", agentPath])
            let b = runLaunchctl(["unload", "-w", agentPath])
            try? fm.removeItem(atPath: agentPath)
            awlog("launchAtLogin stale agent removed: bootout=\(a) unload=\(b)")
        }
        if installed {
            let a = runLaunchctl(["bootout", "gui/\(getuid())", agentPath])
            let b = runLaunchctl(["unload", "-w", agentPath])
            try? fm.removeItem(atPath: agentPath)
            awlog("launchAtLogin OFF: bootout=\(a) unload=\(b)")
        } else {
            // Launch the bundle via `open` so it goes through LaunchServices with a normal
            // GUI session. Letting launchd run the binary directly lands it in an
            // accessory/daemon context with restricted CG permissions.
            let bundle = Bundle.main.bundlePath
            let xml = """
            <?xml version="1.0" encoding="UTF-8"?>
            <!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
            <plist version="1.0">
            <dict>
              <key>Label</key><string>\(agentLabel)</string>
              <key>ProgramArguments</key>
              <array><string>/usr/bin/open</string><string>\(bundle)</string></array>
              <key>RunAtLoad</key><true/>
              <key>KeepAlive</key><false/>
            </dict>
            </plist>
            """
            let dir = (agentPath as NSString).deletingLastPathComponent
            try? fm.createDirectory(atPath: dir, withIntermediateDirectories: true)
            do {
                try xml.write(toFile: agentPath, atomically: true, encoding: .utf8)
                let a = runLaunchctl(["bootstrap", "gui/\(getuid())", agentPath])
                let b = a.contains("exit=0") ? "" : runLaunchctl(["load", "-w", agentPath])
                if !a.contains("exit=0") && !b.contains("exit=0") {
                    // Roll back the plist so the menu checkbox reflects reality.
                    try? fm.removeItem(atPath: agentPath)
                    awlog("launchAtLogin FAILED, rolled back: bootstrap=\(a) load=\(b)")
                } else {
                    awlog("launchAtLogin ON: bootstrap=\(a) load=\(b)")
                }
            } catch {
                awlog("launchAtLogin write error: \(error)")
            }
        }
        launchAtLoginOn = isLaunchAtLogin()
        refreshUI()
    }

    private func defaultOutputSnapshot() -> AudioOutputSnapshot? {
        let system = AudioObjectID(kAudioObjectSystemObject)
        var id = AudioDeviceID(0)
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultOutputDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain)
        var size = UInt32(MemoryLayout<AudioDeviceID>.size)
        guard AudioObjectGetPropertyData(system, &address, 0, nil, &size, &id) == noErr, id != 0 else {
            return nil
        }

        var uid: Unmanaged<CFString>?
        address.mSelector = kAudioDevicePropertyDeviceUID
        size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        guard AudioObjectGetPropertyData(id, &address, 0, nil, &size, &uid) == noErr else { return nil }
        let uidValue = uid?.takeRetainedValue() as String? ?? ""

        var name: Unmanaged<CFString>?
        address.mSelector = kAudioObjectPropertyName
        size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        AudioObjectGetPropertyData(id, &address, 0, nil, &size, &name)

        var transport = UInt32(0)
        address.mSelector = kAudioDevicePropertyTransportType
        size = UInt32(MemoryLayout<UInt32>.size)
        AudioObjectGetPropertyData(id, &address, 0, nil, &size, &transport)

        address.mSelector = kAudioDevicePropertyStreamConfiguration
        address.mScope = kAudioObjectPropertyScopeOutput
        guard AudioObjectGetPropertyDataSize(id, &address, 0, nil, &size) == noErr else { return nil }
        let buffer = UnsafeMutableRawPointer.allocate(byteCount: Int(size), alignment: MemoryLayout<AudioBufferList>.alignment)
        defer { buffer.deallocate() }
        let bufferList = buffer.assumingMemoryBound(to: AudioBufferList.self)
        let channels = AudioObjectGetPropertyData(id, &address, 0, nil, &size, bufferList) == noErr
            ? UnsafeMutableAudioBufferListPointer(bufferList).reduce(UInt32(0)) { $0 + $1.mNumberChannels }
            : 0

        return AudioOutputSnapshot(id: id, uid: uidValue,
                                   name: name?.takeRetainedValue() as String? ?? "?",
                                   transport: transport, outputChannels: channels)
    }

    private func rememberHealthyOutput() {
        guard let output = defaultOutputSnapshot(), !output.uid.isEmpty,
              output.transport == kAudioDeviceTransportTypeDisplayPort
                || output.transport == kAudioDeviceTransportTypeHDMI
                || output.transport == kAudioDeviceTransportTypeThunderbolt,
              output.outputChannels > 0 else { return }
        if knownGoodOutputUID != output.uid {
            knownGoodOutputUID = output.uid
            knownGoodOutputName = output.name
            awlog("remembered healthy output: \(output.name) uid=\(output.uid) channels=\(output.outputChannels)")
        }
    }

    // If hot-plug moved the default endpoint away from the last known display-audio device,
    // switch back before retraining. Device IDs can change across hot-plug, so match by UID.
    private func restoreKnownGoodOutputIfNeeded() {
        guard !knownGoodOutputUID.isEmpty else { return }
        if defaultOutputSnapshot()?.uid == knownGoodOutputUID { return }

        let system = AudioObjectID(kAudioObjectSystemObject)
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDevices,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain)
        var size = UInt32(0)
        guard AudioObjectGetPropertyDataSize(system, &address, 0, nil, &size) == noErr, size > 0 else { return }
        var ids = [AudioDeviceID](repeating: 0, count: Int(size) / MemoryLayout<AudioDeviceID>.size)
        guard AudioObjectGetPropertyData(system, &address, 0, nil, &size, &ids) == noErr else { return }

        for id in ids {
            var uid: Unmanaged<CFString>?
            address.mSelector = kAudioDevicePropertyDeviceUID
            var uidSize = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
            guard AudioObjectGetPropertyData(id, &address, 0, nil, &uidSize, &uid) == noErr,
                  uid?.takeRetainedValue() as String? == knownGoodOutputUID else { continue }

            address.mSelector = kAudioHardwarePropertyDefaultOutputDevice
            var value = id
            let result = AudioObjectSetPropertyData(system, &address, 0, nil,
                                                    UInt32(MemoryLayout<AudioDeviceID>.size), &value)
            awlog("restore output: \(knownGoodOutputName) result=\(result)")
            return
        }
        awlog("restore output: \(knownGoodOutputName) not currently connected")
    }

    // MARK: - coreaudiod timeline failure monitor
    private func startCoreAudioLogMonitor() {
        logScanCursor = Date()
        logMonitorTimer = Timer.scheduledTimer(withTimeInterval: 10, repeats: true) { [weak self] _ in
            self?.scanCoreAudioLogs()
        }
        DispatchQueue.global(qos: .utility).async { [weak self] in self?.scanCoreAudioLogs() }
    }

    private func stopCoreAudioLogMonitor() {
        logMonitorTimer?.invalidate()
        logMonitorTimer = nil
    }

    private func scanCoreAudioLogs() {
        guard !logScanInFlight else { return }
        logScanInFlight = true
        let cursor = logScanCursor
        let cycle = recoveryCycleID
        let end = Date()
        // Cap lookback so a prolonged log failure cannot make one scan replay hours of logs.
        let start = max(cursor, end.addingTimeInterval(-600)).addingTimeInterval(-1)
        DispatchQueue.global(qos: .utility).async { [weak self] in
            guard let self = self else { return }
            func finish(_ output: String?, ok: Bool) {
                DispatchQueue.main.async {
                    self.logScanInFlight = false
                    // Discard stale results from before a recovery cycle reset the cursor.
                    guard self.recoveryCycleID == cycle, ok else { return }
                    // Advance even on zero matches; otherwise every 10s would rescan
                    // from app startup and grow without bound.
                    self.logScanCursor = max(self.logScanCursor, end)
                    let out = output ?? ""
                    // --style compact emits millisecond precision: "2026-12-27 09:37:39.183 Df ..."
                    let tsFmt = fixedDateFormatter("yyyy-MM-dd HH:mm:ss.SSS")
                    var found = false
                    for line in out.split(separator: "\n") {
                        guard line.count >= 23 else { continue }
                        guard let ts = tsFmt.date(from: String(line.prefix(23))) else { continue }
                        if ts > cursor { found = true; break }
                    }
                    if found {
                        if Date() < self.ignoreTimelineFailuresUntil {
                            awlog("coreaudiod timeline failure ignored (transient during repair)")
                        } else {
                            self.lastTimelineFailureAt = Date()
                            awlog("coreaudiod timeline failure detected")
                        }
                    }
                    self.logScanSuccessCount += 1
                    if self.logScanSuccessCount == 1 || self.logScanSuccessCount % 6 == 0 {
                        awlog("coreaudiod log scan ok: matches=\(found) count=\(self.logScanSuccessCount)")
                    }
                }
            }
            let fmt = fixedDateFormatter("yyyy-MM-dd HH:mm:ss")
            let p = Process()
            p.executableURL = URL(fileURLWithPath: "/usr/bin/log")
            p.arguments = [
                "show", "--start", fmt.string(from: start), "--end", fmt.string(from: end),
                "--style", "compact",
                "--predicate", "process == \"coreaudiod\" AND (eventMessage CONTAINS[c] \"1937010544\" OR eventMessage CONTAINS[c] \"could not establish a timeline\" OR eventMessage CONTAINS[c] \"stopIOEngineGated\")"
            ]
            let pipe = Pipe()
            p.standardOutput = pipe; p.standardError = pipe
            do { try p.run() } catch {
                awlog("coreaudiod log scan spawn failed: \(error.localizedDescription)")
                finish(nil, ok: false)
                return
            }
            let out = String(data: pipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
            p.waitUntilExit()
            if p.terminationStatus != 0 {
                awlog("coreaudiod log scan exit=\(p.terminationStatus): \(out.prefix(200))")
                finish(nil, ok: false)
                return
            }
            finish(out, ok: true)
        }
    }

    private func defaultOutputIsRunning() -> Bool {
        let system = AudioObjectID(kAudioObjectSystemObject)
        var id = AudioDeviceID(0)
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultOutputDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain)
        var size = UInt32(MemoryLayout<AudioDeviceID>.size)
        guard AudioObjectGetPropertyData(system, &address, 0, nil, &size, &id) == noErr, id != 0 else {
            return true
        }
        var flag: UInt32 = 0
        address.mSelector = kAudioDevicePropertyDeviceIsAlive
        size = UInt32(MemoryLayout<UInt32>.size)
        if AudioObjectGetPropertyData(id, &address, 0, nil, &size, &flag) == noErr && flag == 0 {
            return false
        }
        address.mSelector = kAudioDevicePropertyDeviceIsRunning
        size = UInt32(MemoryLayout<UInt32>.size)
        guard AudioObjectGetPropertyData(id, &address, 0, nil, &size, &flag) == noErr else {
            return true   // property unsupported: fail open
        }
        return flag != 0
    }

    // AudioUnit start + device-is-running + recent coreaudiod timeline failure.
    // AudioUnit alone misses silent DCP failures where StartIO returns noErr but the
    // device never actually runs (`Device ... is not running` / error 1937010544).
    private func probeAudio() -> Bool {
        var au: AudioUnit?
        var desc = AudioComponentDescription(componentType: kAudioUnitType_Output,
                                             componentSubType: kAudioUnitSubType_DefaultOutput,
                                             componentManufacturer: kAudioUnitManufacturer_Apple,
                                             componentFlags: 0, componentFlagsMask: 0)
        guard let comp = AudioComponentFindNext(nil, &desc) else { return false }
        guard AudioComponentInstanceNew(comp, &au) == noErr, let unit = au else { return false }
        guard AudioUnitInitialize(unit) == noErr else {
            AudioComponentInstanceDispose(unit)
            return false
        }

        let render: AURenderCallback = { _, _, _, _, _, ioData in
            guard let ioData = ioData else { return noErr }
            let abl = UnsafeMutableAudioBufferListPointer(ioData)
            for i in 0..<abl.count {
                if let data = abl[i].mData { memset(data, 0, Int(abl[i].mDataByteSize)) }
            }
            return noErr
        }
        var cb = AURenderCallbackStruct(inputProc: render, inputProcRefCon: nil)
        AudioUnitSetProperty(unit, kAudioUnitProperty_SetRenderCallback,
                             kAudioUnitScope_Input, 0, &cb,
                             UInt32(MemoryLayout<AURenderCallbackStruct>.size))

        let result = AudioOutputUnitStart(unit)
        let running = result == noErr ? defaultOutputIsRunning() : false
        if result == noErr { AudioOutputUnitStop(unit) }
        AudioUnitUninitialize(unit)
        AudioComponentInstanceDispose(unit)
        let recentTimelineFailure = Date().timeIntervalSince(lastTimelineFailureAt) < 12
        return result == noErr && running && !recentTimelineFailure
    }

    @objc private func check() {
        runCheck(forceRecovery: false, reason: "periodic check")
    }

    private func runCheck(forceRecovery: Bool, reason: String) {
        let fmt = fixedDateFormatter("HH:mm:ss")
        lastCheck = fmt.string(from: Date())

        // A topology change is a new event, not part of the previous fix cooldown.
        if forceRecovery { suppressUntil = Date() }
        guard Date() >= suppressUntil else { return }

        let healthy = probeAudio()
        if healthy { rememberHealthyOutput() }
        isStuck = !healthy
        let shouldRecover = forceRecovery || isStuck
        awlog("check: reason=\(reason) healthy=\(healthy) force=\(forceRecovery) autoFix=\(autoFix) fixing=\(fixing)")
        refreshUI()

        guard shouldRecover && autoFix && !fixing else { return }
        beginRecoveryCycle()
        fixing = true

        if forceRecovery {
            // Probe can falsely report healthy during a silent hot-plug failure, so retrain once
            // after the topology settles even when the endpoint still starts normally.
            awlog("proactive recovery after display reconfiguration")
            retimeDisplay(reason: reason)
            return
        }

        awlog("scheduled recheck in \(Int(recheckDelay))s")
        let cycle = recoveryCycleID
        DispatchQueue.main.asyncAfter(deadline: .now() + recheckDelay) { [weak self] in
            guard let self = self else { return }
            guard self.recoveryCycleID == cycle else { return }  // superseded by a newer event
            guard self.autoFix else {
                self.fixing = false
                self.refreshUI()
                return
            }
            let still = !self.probeAudio()
            awlog("recheck: stillStuck=\(still)")
            if still {
                self.retimeDisplay(reason: reason)
            } else {
                self.fixing = false
                if self.probeAudio() { self.rememberHealthyOutput() }
                awlog("recheck recovered, skip")
            }
        }
    }

    // Hold a "prevent display idle sleep" assertion: no DPMS sleep, no DP audio loss on wake.
    private func startPreventSleep() {
        guard sleepAssertion == 0 else { return }
        let r = IOPMAssertionCreateWithName(
            kIOPMAssertionTypePreventUserIdleDisplaySleep as CFString,
            IOPMAssertionLevel(kIOPMAssertionLevelOn),
            "AudioFix: keep display awake to avoid DP audio loss" as CFString,
            &sleepAssertion)
        awlog("preventSleep ON: result=\(r) assertion=\(sleepAssertion)")
    }
    private func stopPreventSleep() {
        guard sleepAssertion != 0 else { return }
        IOPMAssertionRelease(sleepAssertion)
        awlog("preventSleep OFF: released \(sleepAssertion)")
        sleepAssertion = 0
    }
    @objc private func togglePreventSleep() {
        preventSleep.toggle()
        prefs.set(preventSleep, forKey: "preventSleep")
        if preventSleep { startPreventSleep() } else { stopPreventSleep() }
        refreshUI()
    }

    // Declare user activity to wake the display. While asleep CGDisplayIsActive=false
    // and every CG configuration call gets rejected.
    private var userActivityAssertion: IOPMAssertionID = 0
    private func wakeDisplay() {
        if userActivityAssertion != 0 {
            IOPMAssertionRelease(userActivityAssertion)
            userActivityAssertion = 0
        }
        IOPMAssertionDeclareUserActivity("AudioFix: wake display for DP retrain" as CFString,
                                         kIOPMUserActiveLocal, &userActivityAssertion)
    }

    // Poll until the target display is active, up to timeout seconds.
    private func waitDisplayActive(_ timeout: TimeInterval) -> Bool {
        let did = displayID
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if CGDisplayIsActive(did) != 0 { return true }
            wakeDisplay()
            Thread.sleep(forTimeInterval: 0.5)
        }
        return CGDisplayIsActive(did) != 0
    }

    // Run a CLI tool bundled in Resources, returns (exitCode, output)
    private func runCLI(_ name: String, _ args: [String]) -> (Int32, String) {
        let exe = Bundle.main.executablePath ?? CommandLine.arguments[0]
        let contents = URL(fileURLWithPath: exe).deletingLastPathComponent().deletingLastPathComponent()
        let cli = contents.appendingPathComponent("Resources").appendingPathComponent(name).path
        guard FileManager.default.isExecutableFile(atPath: cli) else { return (-1, "not found: \(cli)") }
        let p = Process()
        p.executableURL = URL(fileURLWithPath: cli)
        p.arguments = args
        let pipe = Pipe()
        p.standardOutput = pipe
        p.standardError = pipe
        do { try p.run() } catch { return (-1, "spawn error: \(error)") }
        p.waitUntilExit()
        let out = String(data: pipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
        return (p.terminationStatus, out.trimmingCharacters(in: .whitespacesAndNewlines))
    }

    // ---- DDC volume ----
    private func ddcCall(_ args: [String]) -> (Int32, String) {
        guard !ddcSerial.isEmpty else { return (1, "no ddc display") }
        return runCLI("m1ddc", ["display", "serial=\(ddcSerial)"] + args)
    }

    // Detection: prefer the DDC-capable display whose Display ID matches the target
    // displayID; fall back to the first non-(null) AN Serial on other displays.
    private func detectDDCSerial(onDone: @escaping () -> Void) {
        if !ddcSerial.isEmpty || ddcDetecting { onDone(); return }
        ddcDetecting = true
        let generation = ddcDetectGeneration
        let targetID = self.displayID
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            guard let self = self else { return }
            var firstValid = ""
            var matched = ""
            var blockSerial = ""
            var blockID: UInt32 = 0
            func flushBlock() {
                guard !blockSerial.isEmpty, blockSerial != "(null)" else { return }
                if firstValid.isEmpty { firstValid = blockSerial }
                if blockID == targetID { matched = blockSerial }
            }
            let r = self.runCLI("m1ddc", ["display", "list", "detailed"])
            for line in r.1.split(separator: "\n") {
                let s = String(line)
                if s.hasPrefix("[") {
                    flushBlock()
                    blockSerial = ""
                    blockID = 0
                }
                if let range = s.range(of: "AN Serial:") {
                    blockSerial = s[range.upperBound...].trimmingCharacters(in: .whitespaces)
                } else if let range = s.range(of: "Display ID:") {
                    let v = s[range.upperBound...].trimmingCharacters(in: .whitespaces)
                    blockID = UInt32(v) ?? 0
                }
            }
            flushBlock()
            let found = matched.isEmpty ? firstValid : matched
            let via = found.isEmpty ? "none" : (matched.isEmpty ? "fallback" : "matched")
            awlog("ddc detect serial: target=\(targetID) exit=\(r.0) via=\(via) found=\(found.isEmpty ? "none" : found)")
            DispatchQueue.main.async {
                guard self.ddcDetectGeneration == generation else {
                    awlog("ddc detect result discarded — display topology changed")
                    onDone()
                    return
                }
                self.ddcSerial = found
                self.ddcDetecting = false
                if found.isEmpty {
                    self.ddcAvailable = false
                    self.volumeView?.setVolume(self.ddcVolume, available: false)
                    self.refreshUI()
                }
                onDone()
            }
        }
    }

    private func applyVolumeResult(_ r: (Int32, String), op: String) {
        // m1ddc may print extra text (e.g. display index); take the last numeric token
        // from the last non-empty line instead of stripping all non-digits globally.
        let v = r.1.split(separator: "\n")
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .last(where: { !$0.isEmpty })
            .flatMap { line in
                line.split(whereSeparator: { !$0.isNumber }).last.flatMap { Int($0) }
            }
        let ok = r.0 == 0 && v != nil
        awlog("ddc volume \(op): exit=\(r.0) out=\(r.1)")
        DispatchQueue.main.async {
            self.ddcAvailable = ok
            if let v = v { self.ddcVolume = v }
            self.volumeView?.setVolume(self.ddcVolume, available: ok)
            self.refreshUI()   // update the status bar volume badge
        }
    }

    private func refreshVolume() {
        detectDDCSerial { [weak self] in
            guard let self = self, !self.ddcSerial.isEmpty else { return }
            DispatchQueue.global(qos: .userInitiated).async {
                self.applyVolumeResult(self.ddcCall(["get", "volume"]), op: "get")
            }
        }
    }

    private var volumeSetWork: DispatchWorkItem?

    private func setVolume(_ value: Int) {
        let v = max(0, min(100, value))
        ddcVolume = v   // update locally first so the badge reacts instantly
        refreshUI()
        // Debounce: wheel/drag fires continuously; send a single DDC write 200ms after
        // the last event. Otherwise out-of-order async responses yank the thumb back
        // to stale values (visible jitter).
        volumeSetWork?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self = self else { return }
            DispatchQueue.global(qos: .userInitiated).async {
                self.applyVolumeResult(self.ddcCall(["set", "volume", "\(v)"]), op: "set \(v)")
            }
        }
        volumeSetWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.2, execute: work)
    }

    // Each new recovery event (wake, hot-plug, manual fix, periodic check) gets a
    // fresh retry budget. Otherwise recoveryRetries stays at 2 after the first
    // failed event and all later events silently lose their retries.
    private func beginRecoveryCycle() {
        recoveryCycleID += 1
        recoveryRetryWorkItem?.cancel()
        recoveryRetryWorkItem = nil
        recoveryRetries = 0
        // Only count coreaudiod failures logged after this recovery starts; delayed
        // pre-fix log lines must not make a successful fix look like a failure.
        logScanCursor = Date()
        lastTimelineFailureAt = Date.distantPast
        ignoreTimelineFailuresUntil = Date.distantPast
    }

    private func retimeDisplay(reason: String) {
        // Capture the recovery cycle: turning auto-fix off or starting a new recovery
        // must not let an in-flight repair mutate audio/display state or UI counters.
        let cycle = recoveryCycleID
        // The sample-rate toggle can emit a transient timeline failure while the DCP
        // engine rebuilds; ignore log-detected failures for the whole repair window.
        ignoreTimelineFailuresUntil = Date().addingTimeInterval(10)
        lastTimelineFailureAt = Date.distantPast
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            guard let self = self else { return }
            guard self.recoveryCycleID == cycle else {
                awlog("retimeDisplay skipped — stale cycle \(cycle)")
                return
            }

            self.restoreKnownGoodOutputIfNeeded()
            // Primary fix: sample-rate switch forces the DCP audio engine rebuild
            // (verified effective for the stuck state after deep sleep wake)
            let sr = self.runCLI("setrate", [])
            awlog("setrate: reason=\(reason) exit=\(sr.0) out=\(sr.1)")
            Thread.sleep(forTimeInterval: 2)

            // Fallback: if the rate switch failed, wake the display + resolution cycle
            if sr.0 != 0 {
                awlog("setrate failed, fallback to display cycle")
                self.wakeDisplay()
                _ = self.waitDisplayActive(8)
                let cyc = self.runCLI("displayretime", ["cycle", "--id", "\(self.displayID)"])
                awlog("cycle: exit=\(cyc.0) out=\(cyc.1)")
                Thread.sleep(forTimeInterval: 2)
            }

            DispatchQueue.main.async {
                guard self.recoveryCycleID == cycle else {
                    awlog("retimeDisplay result discarded — stale cycle \(cycle)")
                    return
                }
                // Tearing down/rebuilding the DCP audio engine can emit a transient
                // `1937010544` / timeline failure log; ignore failures for 2s after repair.
                self.ignoreTimelineFailuresUntil = Date().addingTimeInterval(2)
                self.lastTimelineFailureAt = Date.distantPast
                self.fixCount += 1
                self.isStuck = !self.probeAudio()
                if !self.isStuck { self.rememberHealthyOutput() }
                awlog("after fix: reason=\(reason) stuck=\(self.isStuck) retries=\(self.recoveryRetries) fixCount=\(self.fixCount)")

                if self.isStuck && self.autoFix && self.recoveryRetries < 2 {
                    self.recoveryRetries += 1
                    self.suppressUntil = Date()
                    // The current repair attempt is over; free `fixing` so the retry
                    // work item can actually run (it guards on !fixing).
                    self.fixing = false
                    awlog("schedule recovery retry \(self.recoveryRetries) in 5s")
                    let owner = self
                    let cycle = self.recoveryCycleID
                    let retry = DispatchWorkItem { [weak owner] in
                        guard let owner = owner, owner.recoveryCycleID == cycle else { return }
                        guard owner.autoFix else {
                            owner.fixing = false
                            owner.refreshUI()
                            return
                        }
                        guard !owner.fixing else { return }
                        owner.fixing = true
                        owner.retimeDisplay(reason: "retry \(owner.recoveryRetries)")
                    }
                    self.recoveryRetryWorkItem = retry
                    DispatchQueue.main.asyncAfter(deadline: .now() + 5, execute: retry)
                } else {
                    // Terminal state: notify once (success or exhausted retries).
                    // If auto-fix was turned off mid-repair, stay quiet unless this was
                    // an explicit manual fix.
                    let shouldNotify = self.manualFixInFlight || self.autoFix
                    self.manualFixInFlight = false
                    self.fixing = false
                    self.suppressUntil = Date().addingTimeInterval(self.suppressInterval)
                    if shouldNotify {
                        if self.isStuck {
                            self.sendNotification(title: self.t("fixFail"), body: self.t("fixFailBody"))
                        } else {
                            self.sendNotification(title: self.t("fixOK"), body: self.t("fixOKBody"))
                        }
                    } else {
                        awlog("result notification skipped — auto-fix disabled during repair")
                    }
                }
                self.refreshUI()
            }
        }
    }

    @objc private func fixManual() {
        guard !fixing else { return }
        beginRecoveryCycle()
        fixing = true
        manualFixInFlight = true
        retimeDisplay(reason: "manual fix")
    }

    // One-click display off (pmset displaysleepnow). After the display wakes,
    // the wake observer triggers an audio check — auto fix covers the DP audio
    // loss that this sleep cycle may cause.
    @objc private func turnOffDisplay() {
        awlog("display off requested (pmset displaysleepnow)")
        // Small delay so the menu finishes closing before the screen blanks.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
            let p = Process()
            p.executableURL = URL(fileURLWithPath: "/usr/bin/pmset")
            p.arguments = ["displaysleepnow"]
            let pipe = Pipe()
            p.standardOutput = pipe; p.standardError = pipe
            do { try p.run() } catch { awlog("pmset spawn error: \(error)"); return }
            p.waitUntilExit()
            awlog("pmset displaysleepnow exit=\(p.terminationStatus)")
        }
    }
    @objc private func toggleAuto() {
        autoFix.toggle()
        prefs.set(autoFix, forKey: "autoFix")
        if !autoFix {
            // Cancel any in-flight recovery so `fixing` can never stay stuck true.
            recoveryCycleID += 1
            recoveryRetryWorkItem?.cancel()
            recoveryRetryWorkItem = nil
            displayCheckWorkItem?.cancel()
            displayCheckWorkItem = nil
            // Keep ddcResetWorkItem: an in-flight hot-plug DDC re-detect must still finish.
            manualFixInFlight = false
            fixing = false
            suppressUntil = Date()
        }
        refreshUI()
    }
    @objc private func quitApp() {
        if userActivityAssertion != 0 {
            IOPMAssertionRelease(userActivityAssertion)
            userActivityAssertion = 0
        }
        stopPreventSleep()
        stopCoreAudioLogMonitor()
        NSApp.terminate(nil)
    }
}

let app = NSApplication.shared
let delegate = AppDelegate()
app.delegate = delegate
app.setActivationPolicy(.accessory)
app.run()
