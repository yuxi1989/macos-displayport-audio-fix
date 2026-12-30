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
            "testTone": "Play test tone", "testToneFailed": "Test tone could not play",
            "testToneFailedBody": "The selected display audio output did not complete playback. Export diagnostics for details.",
            "auto": "Auto fix", "sleep": "Prevent display sleep", "login": "Launch at login",
            "iconDisplayAudioOnly": "Show icon only for display audio",
            "quit": "Quit", "lang": "Language", "version": "Version",
            "stuck": "Status: audio stuck", "healthy": "Status: healthy",
            "otherOutput": "Status: no display audio selected", "repairFailed": "Status: recovery failed",
            "rollbackFailed": "Status: original setting not restored",
            "rollbackBody": "Could not restore the original audio rate or display mode. Check the system settings before trying again.",
            "otherOutputBody": "Select a DisplayPort / HDMI display as the default sound output first.",
            "last": "Last check:", "fixes": "Fixes:",
            "tipStuck": "Audio stuck — click to retrain display", "tipHealthy": "Audio healthy",
            "notify": "Fix notifications", "notifyNeedsAuth": "needs permission", "export": "Export diagnostics…",
            "update": "Check for updates", "updateAvail": "Update available",
            "fixOK": "Audio is back! (゜-゜)つロ", "fixOKBody": "Display audio is restored. Cheers~ 🍻",
            "fixFail": "Audio recovery failed", "fixFailBody": "Recovery could not be verified. Check the cable or use \"Fix audio now…\" in the menu bar.",
            "exportFail": "Diagnostics export failed", "exportFailBody": "Could not write the report to the Desktop. Check file permissions.",
        ],
        "zh": [
            "fix": "立即修复音频…", "off": "关闭显示器",
            "testTone": "播放测试音", "testToneFailed": "测试音播放失败",
            "testToneFailedBody": "所选显示器音频输出未完成播放。可导出诊断报告查看详情。",
            "auto": "自动修复", "sleep": "防止显示器休眠", "login": "开机自启",
            "iconDisplayAudioOnly": "仅在使用显示器音频时显示图标",
            "quit": "退出", "lang": "语言", "version": "版本",
            "stuck": "状态：音频卡死", "healthy": "状态：正常",
            "otherOutput": "状态：未选择显示器音频", "repairFailed": "状态：修复失败",
            "rollbackFailed": "状态：原始设置未恢复",
            "rollbackBody": "无法还原原采样率或显示模式。再次修复前请检查系统设置。",
            "otherOutputBody": "请先将 DP / HDMI 显示器设为默认声音输出设备。",
            "last": "上次检查：", "fixes": "修复次数：",
            "tipStuck": "音频卡死 — 点击重训显示器", "tipHealthy": "音频正常",
            "notify": "修复结果通知", "notifyNeedsAuth": "需授权", "export": "导出诊断报告…",
            "update": "检查更新", "updateAvail": "发现新版本",
            "fixOK": "音频回来啦！(゜-゜)つロ", "fixOKBody": "显示器音频已恢复，干杯~ 🍻",
            "fixFail": "音频修复失败", "fixFailBody": "无法确认修复成功，请检查线缆或点击菜单栏「立即修复音频…」",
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

final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate, NSMenuItemValidation, UNUserNotificationCenterDelegate {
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

    private static func onlineDisplayIDs() -> [CGDirectDisplayID]? {
        var count: UInt32 = 0
        guard CGGetOnlineDisplayList(0, nil, &count) == .success else { return nil }
        guard count > 0 else { return [] }
        var ids = [CGDirectDisplayID](repeating: 0, count: Int(count))
        guard CGGetOnlineDisplayList(count, &ids, &count) == .success else { return nil }
        return ids.prefix(Int(count)).filter { $0 != 0 }
    }

    // There is no reliable audio UID -> CG display mapping for every monitor.
    // A mode-cycle fallback is safe only with one unambiguous external display.
    private func externalDisplayIDs() -> [CGDirectDisplayID] {
        Self.onlineDisplayIDs()?.filter { CGDisplayIsBuiltin($0) == 0 } ?? []
    }

    private var displayID: CGDirectDisplayID? {
        let ids = externalDisplayIDs()
        return ids.count == 1 ? ids.first : nil
    }

    private var statusItem: NSStatusItem!
    private var statusMenu: NSMenu!
    private var iconDisplayAudioOnly = false
    private var iconHasDisplayOutput = false
    private var iconOutputRetry: DispatchWorkItem?
    private var reopenRevealDeadline: DispatchTime?
    private var statusMenuIsOpen = false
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
    // Keep a running (possibly cancelled) worker reserved until its helper has
    // completed rollback. A later click cannot race that helper.
    private var repairWorkerBusy = false
    private var terminating = false
    private var manualFixInFlight = false
    private var suppressUntil = Date()
    private var wakeCheckPending = false
    private var ddcResetWorkItem: DispatchWorkItem?
    private var displayCheckWorkItem: DispatchWorkItem?
    private var recoveryRetryWorkItem: DispatchWorkItem?
    private var recoveryRetries = 0
    private let recoveryEpoch = OperationEpoch()
    private let recoveryQueue = DispatchQueue(label: "SleepAudioFix.recovery", qos: .userInitiated)
    private let playbackProbe = PlaybackProbe()
    private let testToneEpoch = OperationEpoch()
    private var testingTone = false
    private var repairDiagnostics: [RepairDiagnostic] = []
    private var lastTestTone: (uid: String, reading: AudioProbeReading)?
    private var diagnosticAudioReadInFlight = false
    private var recoveryCycleID: Int { recoveryEpoch.current }
    private var recoveryTargetUID: String?
    private var outputObserver: AudioObjectPropertyListenerBlock?
    private var repairIssue: RepairOutcome?
    private var eligibleOutput = false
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
    private var timelineSignal = TimelineSignal()
    private var logOutputUID: String?
    private var ignoreTimelineFailuresFrom = Date.distantPast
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

        var isDisplayTransport: Bool {
            transport == kAudioDeviceTransportTypeDisplayPort || transport == kAudioDeviceTransportTypeHDMI
        }

        var isDisplayOutput: Bool {
            isDisplayTransport && !uid.isEmpty && outputChannels > 0
        }
    }

    // DDC volume: one unambiguous external DDC-capable display (ID + EDID serial).
    private var ddcTarget: DDCDisplay?
    private var ddcDetecting = false
    private let ddcEpoch = OperationEpoch()
    private let ddcQueue = DispatchQueue(label: "SleepAudioFix.ddc", qos: .userInitiated)
    private var ddcSequence = 0
    private var volumeSetPending = false
    private let ddcWriteEpoch = OperationEpoch()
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
        iconDisplayAudioOnly = prefs.bool(forKey: "iconDisplayAudioOnly")
        autoFix = loadBoolPreference("autoFix", default: true)
        preventSleep = loadBoolPreference("preventSleep", default: false)
        if prefs.bool(forKey: "rollbackInterlock") { repairIssue = .rollbackFailed }
        launchAtLoginOn = isLaunchAtLogin()
        awlog("app started, displayID=\(String(describing: displayID)), preventSleep=\(preventSleep), poll=\(Int(pollInterval))s, launchAtLogin=\(launchAtLoginOn)")
        NSApp.setActivationPolicy(.accessory)
        if preventSleep { startPreventSleep() }
        registerWakeObserver()
        registerDisplayObserver()
        registerAudioOutputObserver()
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        installStatusItemClickHandling()
        buildMenu()
        refreshIconOutput()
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
        guard !terminating, !wakeCheckPending else { return }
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
        guard !terminating else { return }
        ddcResetWorkItem?.cancel()
        displayCheckWorkItem?.cancel()
        // Invalidate at notification time, not three seconds later: queued requests
        // and their responses must not target a replaced monitor.
        ddcWriteEpoch.advance()
        ddcEpoch.advance()
        ddcSequence += 1
        volumeSetWork?.cancel()
        volumeSetPending = false
        ddcDetecting = false
        ddcTarget = nil
        ddcAvailable = false
        volumeView?.setVolume(ddcVolume, available: false)
        refreshUI()
        awlog("display reconfiguration → check in 3s")
        let ddcWork = DispatchWorkItem { [weak self] in
            self?.ddcResetWorkItem = nil
            self?.refreshIconOutput()
            self?.refreshVolume()
        }
        ddcResetWorkItem = ddcWork
        DispatchQueue.main.asyncAfter(deadline: .now() + 3, execute: ddcWork)

        // Our own display mode cycle also generates screen notifications.
        // Don't enqueue a second recovery while a repair is running or cooling down.
        guard !fixing, !repairWorkerBusy, Date() >= suppressUntil else { return }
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
        let knownGoodUID = knownGoodOutputUID
        let onlineIDs = Self.onlineDisplayIDs()
        let externalIDs = onlineIDs?.filter { CGDisplayIsBuiltin($0) == 0 }
        let externalIDList = externalIDs.map { $0.isEmpty ? "(none)" : $0.map(String.init).joined(separator: ", ") }
        let targetDisplayID = externalIDs?.count == 1 ? externalIDs?.first : nil
        lines.append("Known-good output: \(knownGoodOutputName) uid=\(knownGoodUID)")
        lines.append("Target display ID: \(String(describing: targetDisplayID))")
        lines.append("Pending coreaudiod timeline failure: \(String(describing: timelineSignal.detectedAt))")
        lines.append("")
        lines.append("--- Displays ---")
        if onlineIDs == nil { lines.append("(enumeration unavailable)") }
        for id in onlineIDs ?? [] {
            let mode = CGDisplayCopyDisplayMode(id)
            lines.append("id=\(id) active=\(CGDisplayIsActive(id) != 0) main=\(CGDisplayIsMain(id) != 0) builtin=\(CGDisplayIsBuiltin(id) != 0) logical=\(mode?.width ?? 0)x\(mode?.height ?? 0) backing=\(mode?.pixelWidth ?? 0)x\(mode?.pixelHeight ?? 0) @\(Int(mode?.refreshRate ?? 0))Hz")
        }
        lines.append("")
        lines.append("--- Audio outputs ---")
        let reportPrefix = lines
        lines = []
        lines.append("")
        lines.append("--- Recent recovery attempts (this session) ---")
        if repairDiagnostics.isEmpty { lines.append("(none)") }
        for diagnostic in repairDiagnostics.reversed() {
            lines.append(contentsOf: diagnostic.reportLines)
        }
        if let lastTestTone {
            lines.append("Latest manual test tone: uid=\(lastTestTone.uid) \(lastTestTone.reading.reportLine)")
        }
        lines.append("")
        lines.append("--- Log tail (last 200 lines) ---")
        if let log = readLogSnapshot() {
            let tail = log.split(separator: "\n").suffix(200).joined(separator: "\n")
            lines.append(tail)
        } else {
            lines.append("(no log file)")
        }
        let reportSuffix = lines
        let fmt = fixedDateFormatter("yyyyMMdd-HHmmss.SSS")
        let path = NSHomeDirectory() + "/Desktop/AudioFix-diagnostics-\(fmt.string(from: Date())).txt"
        readDiagnosticAudio(knownGoodUID: knownGoodUID, externalIDs: externalIDs) { output, status in
            var audio = [
                output,
                "",
                "--- Display audio endpoint ---",
                "Last known-good UID: \(knownGoodUID.isEmpty ? "(none this session)" : knownGoodUID)",
                "Online external display IDs: \(externalIDList ?? "unavailable")",
                "Status: \(status.rawValue)",
            ]
            if let attribution = status.attribution { audio.append(attribution) }
            self.writeDiagnostics((reportPrefix + audio + reportSuffix).joined(separator: "\n"), to: path)
        }
    }

    private func writeDiagnostics(_ text: String, to path: String) {
        do {
            try text.write(toFile: path, atomically: true, encoding: .utf8)
            awlog("diagnostics exported: \(path)")
            NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: path)])
        } catch {
            awlog("diagnostics export failed: \(error)")
            sendNotification(title: t("exportFail"), body: t("exportFailBody"))
        }
    }

    private func readDiagnosticAudio(
        knownGoodUID: String, externalIDs: [CGDirectDisplayID]?,
        completion: @escaping (String, DisplayAudioEndpointStatus) -> Void
    ) {
        let unavailable = DisplayAudioEndpointStatus(knownGoodUID: knownGoodUID, onlineExternalIDs: externalIDs,
                                                     presence: .unavailable)
        guard !diagnosticAudioReadInFlight else {
            completion("default: (audio query already in progress)", unavailable)
            return
        }
        diagnosticAudioReadInFlight = true
        let deadline = DispatchTime.now() + .seconds(2)
        var delivered = false
        func finish(_ output: String, _ status: DisplayAudioEndpointStatus) {
            guard !delivered else { return }
            delivered = true
            completion(output, status)
        }
        DispatchQueue.main.asyncAfter(deadline: deadline) {
            finish("default: (audio query timed out)", unavailable)
        }
        DispatchQueue.global(qos: .utility).async {
            var presence: AudioUIDPresence = .unavailable
            if !knownGoodUID.isEmpty, let externalIDs, !externalIDs.isEmpty {
                presence = Self.enumeratedAudioUID(knownGoodUID)
                if presence == .absent,
                   Self.onlineDisplayIDs()?.filter({ CGDisplayIsBuiltin($0) == 0 }).sorted() != externalIDs.sorted() {
                    presence = .unavailable
                }
            }
            let status = DisplayAudioEndpointStatus(knownGoodUID: knownGoodUID, onlineExternalIDs: externalIDs,
                                                    presence: presence)
            let output = self.defaultOutputSnapshot().map {
                "default: \($0.name) uid=\($0.uid) transport=\($0.transport) channels=\($0.outputChannels)"
            } ?? "default: (none)"
            DispatchQueue.main.async {
                self.diagnosticAudioReadInFlight = false
                if DispatchTime.now() < deadline { finish(output, status) }
            }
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
        m.addItem(menuItem(t("testTone"), action: #selector(playTestTone), key: ""))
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
        let iconVisibility = menuItem(t("iconDisplayAudioOnly"), action: #selector(toggleIconDisplayAudioOnly), key: "")
        iconVisibility.tag = 13
        m.addItem(iconVisibility)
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
        statusMenuIsOpen = true
        launchAtLoginOn = isLaunchAtLogin()
        refreshVolume()
    }

    func menuDidClose(_ menu: NSMenu) {
        statusMenuIsOpen = false
        DispatchQueue.main.async { [weak self] in self?.expireReopenReveal() }
    }

    func validateMenuItem(_ menuItem: NSMenuItem) -> Bool {
        guard menuItem.action == #selector(playTestTone) else { return true }
        return eligibleOutput && !terminating && !fixing && !repairWorkerBusy && !testingTone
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
        if isStuck || repairIssue != nil {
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
        let statusKey = repairIssue == .rollbackFailed ? "rollbackFailed" :
            (!eligibleOutput ? "otherOutput" :
                (repairIssue == .failed ? "repairFailed" : (isStuck ? "stuck" : "healthy")))
        statusMenu.item(withTag: 1)?.attributedTitle = styledTitle(t(statusKey))
        statusMenu.item(withTag: 2)?.attributedTitle = styledTitle("\(t("last")) \(lastCheck)")
        statusMenu.item(withTag: 3)?.attributedTitle = styledTitle("\(t("fixes")) \(fixCount)")
        statusMenu.item(withTag: 4)?.state = autoFix ? .on : .off
        statusMenu.item(withTag: 5)?.state = preventSleep ? .on : .off
        statusMenu.item(withTag: 6)?.state = launchAtLoginOn ? .on : .off
        statusMenu.item(withTag: 13)?.state = iconDisplayAudioOnly ? .on : .off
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

        refreshStatusItemVisibility()
        guard let button = statusItem.button else { return }
        button.image = statusImage()
        button.toolTip = eggActive ? "bilibili (゜-゜)つロ 干杯~" : t(statusKey)
    }

    private func refreshStatusItemVisibility() {
        let visible = !iconDisplayAudioOnly || iconHasDisplayOutput || reopenRevealDeadline != nil || repairIssue == .rollbackFailed
        guard statusItem.isVisible != visible else { return }
        statusItem.isVisible = visible
        awlog("menu bar icon \(visible ? "shown" : "hidden")")
    }

    @objc private func toggleIconDisplayAudioOnly() {
        iconDisplayAudioOnly.toggle()
        prefs.set(iconDisplayAudioOnly, forKey: "iconDisplayAudioOnly")
        reopenRevealDeadline = nil
        iconOutputRetry?.cancel()
        iconOutputRetry = nil
        if iconDisplayAudioOnly { refreshIconOutput() }
        refreshUI()
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows: Bool) -> Bool {
        guard !terminating, iconDisplayAudioOnly,
              !statusItem.isVisible || reopenRevealDeadline != nil else { return false }
        let deadline = DispatchTime.now() + 15
        reopenRevealDeadline = deadline
        refreshStatusItemVisibility()
        DispatchQueue.main.asyncAfter(deadline: deadline) { [weak self] in self?.expireReopenReveal() }
        return false
    }

    private func expireReopenReveal() {
        guard !terminating, !statusMenuIsOpen,
              let deadline = reopenRevealDeadline, DispatchTime.now() >= deadline else { return }
        reopenRevealDeadline = nil
        refreshStatusItemVisibility()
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

        guard let uidValue = Self.audioDeviceUID(id) else { return nil }

        var name: Unmanaged<CFString>?
        address.mSelector = kAudioObjectPropertyName
        size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        AudioObjectGetPropertyData(id, &address, 0, nil, &size, &name)

        var transport = kAudioDeviceTransportTypeUnknown
        address.mSelector = kAudioDevicePropertyTransportType
        size = UInt32(MemoryLayout<UInt32>.size)
        if AudioObjectGetPropertyData(id, &address, 0, nil, &size, &transport) != noErr {
            transport = kAudioDeviceTransportTypeUnknown
        }

        address.mSelector = kAudioDevicePropertyStreamConfiguration
        address.mScope = kAudioObjectPropertyScopeOutput
        guard AudioObjectGetPropertyDataSize(id, &address, 0, nil, &size) == noErr,
              size >= UInt32(MemoryLayout<AudioBufferList>.size) else { return nil }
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

    private func selectedDisplayOutput() -> AudioOutputSnapshot? {
        guard let output = defaultOutputSnapshot(), output.isDisplayOutput else { return nil }
        return output
    }

    private func refreshIconOutput() {
        guard !terminating, iconDisplayAudioOnly else { return }
        updateIconOutput(defaultOutputSnapshot())
    }

    private func updateIconOutput(_ output: AudioOutputSnapshot?, retryUnavailable: Bool = true) {
        guard iconDisplayAudioOnly else { return }
        // Keep the current visibility while Core Audio rebuilds a display endpoint.
        let unavailable = output == nil || output?.transport == kAudioDeviceTransportTypeUnknown ||
            (output?.isDisplayTransport == true && output?.isDisplayOutput == false)
        if unavailable && retryUnavailable {
            guard iconOutputRetry == nil else { return }
            let retry = DispatchWorkItem { [weak self] in
                guard let self, !self.terminating else { return }
                self.iconOutputRetry = nil
                self.updateIconOutput(self.defaultOutputSnapshot(), retryUnavailable: false)
            }
            iconOutputRetry = retry
            DispatchQueue.main.asyncAfter(deadline: .now() + 2, execute: retry)
            return
        }
        iconOutputRetry?.cancel()
        iconOutputRetry = nil
        iconHasDisplayOutput = output?.isDisplayOutput == true
        refreshStatusItemVisibility()
    }

    private static func audioDeviceUID(_ id: AudioDeviceID) -> String? {
        var address = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyDeviceUID,
            mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
        var uid: Unmanaged<CFString>?
        var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        guard AudioObjectGetPropertyData(id, &address, 0, nil, &size, &uid) == noErr else { return nil }
        return uid?.takeRetainedValue() as String? ?? ""
    }

    private static func audioDeviceIDs() -> [AudioDeviceID]? {
        let system = AudioObjectID(kAudioObjectSystemObject)
        var address = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyDevices,
            mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
        var size: UInt32 = 0
        let stride = UInt32(MemoryLayout<AudioDeviceID>.stride)
        guard AudioObjectGetPropertyDataSize(system, &address, 0, nil, &size) == noErr else { return nil }
        guard size > 0 else { return [] }
        let capacity = size
        guard capacity % stride == 0 else { return nil }
        var ids = [AudioDeviceID](repeating: 0, count: Int(capacity / stride))
        let status = ids.withUnsafeMutableBufferPointer {
            AudioObjectGetPropertyData(system, &address, 0, nil, &size, $0.baseAddress!)
        }
        guard status == noErr, size <= capacity, size % stride == 0 else { return nil }
        return Array(ids.prefix(Int(size / stride)))
    }

    private static func enumeratedAudioUID(_ expectedUID: String) -> AudioUIDPresence {
        guard let ids = audioDeviceIDs() else { return .unavailable }
        var complete = true
        for id in ids {
            guard let uid = audioDeviceUID(id), !uid.isEmpty else { complete = false; continue }
            if uid == expectedUID { return .present }
        }
        // A negative result needs a complete walk and stable device enumeration.
        guard complete, audioDeviceIDs()?.sorted() == ids.sorted() else { return .unavailable }
        return .absent
    }

    private func displayAudioEndpointCount() -> Int {
        guard let ids = Self.audioDeviceIDs() else { return 0 }
        var address = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyTransportType,
            mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
        return ids.filter { id in
            var transport: UInt32 = 0
            var transportSize = UInt32(MemoryLayout<UInt32>.size)
            return AudioObjectGetPropertyData(id, &address, 0, nil, &transportSize, &transport) == noErr &&
                (transport == kAudioDeviceTransportTypeDisplayPort || transport == kAudioDeviceTransportTypeHDMI)
        }.count
    }

    private func rememberHealthyOutput() {
        guard let output = selectedDisplayOutput() else { return }
        if knownGoodOutputUID != output.uid {
            knownGoodOutputUID = output.uid
            knownGoodOutputName = output.name
            awlog("remembered healthy output: \(output.name) uid=\(output.uid) channels=\(output.outputChannels)")
        }
    }

    private var defaultOutputAddress: AudioObjectPropertyAddress {
        AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyDefaultOutputDevice,
            mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
    }

    private func registerAudioOutputObserver() {
        var address = defaultOutputAddress
        let observer: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
            self?.onAudioOutputChanged()
        }
        if AudioObjectAddPropertyListenerBlock(AudioObjectID(kAudioObjectSystemObject), &address,
                                               DispatchQueue.main, observer) == noErr {
            outputObserver = observer
        }
    }

    private func onAudioOutputChanged() {
        guard !terminating else { return }
        testToneEpoch.advance()
        let output = defaultOutputSnapshot()
        updateIconOutput(output)
        let uid = output.flatMap { $0.isDisplayOutput ? $0.uid : nil }
        logOutputUID = uid
        logScanCursor = Date()
        timelineSignal.clear()
        eligibleOutput = uid != nil
        if let target = recoveryTargetUID, target != uid {
            recoveryEpoch.advance()
            recoveryRetryWorkItem?.cancel()
            recoveryRetryWorkItem = nil
            finishCancelledCycle()
            awlog("repair cancelled — default output changed")
        }
        if !eligibleOutput { isStuck = false }
        if repairIssue == .failed { repairIssue = nil }
        refreshUI()
        // The new output may be settling. Never forcibly restore the previous UID.
        DispatchQueue.main.asyncAfter(deadline: .now() + 2) { [weak self] in self?.check() }
    }

    // Never set the system default output: a Bluetooth/USB/internal selection may
    // be deliberate. Capture the selected display UID for every repair cycle.

    // MARK: - coreaudiod timeline failure monitor
    private func startCoreAudioLogMonitor() {
        logScanCursor = Date()
        logMonitorTimer = Timer.scheduledTimer(withTimeInterval: 10, repeats: true) { [weak self] _ in
            self?.scanCoreAudioLogs()
        }
        scanCoreAudioLogs()
    }

    private func stopCoreAudioLogMonitor() {
        logMonitorTimer?.invalidate()
        logMonitorTimer = nil
    }

    private func scanCoreAudioLogs() {
        guard !terminating else { return }
        // This entry point and all cursor mutations are main-queue only.
        let selected = selectedDisplayOutput()
        let uid = selected?.uid
        if uid != logOutputUID {
            logOutputUID = uid
            logScanCursor = Date()
            timelineSignal.clear()
        }
        guard let uid = uid, let selected = selected, !logScanInFlight else { return }
        let uniqueEndpoint = displayAudioEndpointCount() == 1
        logScanInFlight = true
        let cursor = logScanCursor
        let cycle = recoveryCycleID
        // log show accepts second precision. Advance only to the queried boundary.
        let end = Date(timeIntervalSince1970: floor(Date().timeIntervalSince1970))
        let start = max(cursor, end.addingTimeInterval(-60)).addingTimeInterval(-1)
        let repairFrom = ignoreTimelineFailuresFrom
        let repairUntil = ignoreTimelineFailuresUntil
        DispatchQueue.global(qos: .utility).async { [weak self] in
            guard let self = self else { return }
            func finish(_ output: String?, ok: Bool) {
                DispatchQueue.main.async {
                    self.logScanInFlight = false
                    guard self.recoveryCycleID == cycle, self.logOutputUID == uid,
                          self.selectedDisplayOutput()?.uid == uid, ok else { return }
                    let effectiveCursor = max(self.logScanCursor, cursor)
                    self.logScanCursor = max(self.logScanCursor, end)
                    let tsFmt = fixedDateFormatter("yyyy-MM-dd HH:mm:ss.SSS")
                    var failure: Date?
                    var reportedOSStatus: Int32?
                    for line in (output ?? "").split(separator: "\n") {
                        guard line.count >= 23,
                              let ts = tsFmt.date(from: String(line.prefix(23))),
                              ts > effectiveCursor, ts <= end,
                              ts >= end.addingTimeInterval(-60),
                              matchesTimelineFault(String(line), uid: uid, name: selected.name, uniqueEndpoint: uniqueEndpoint),
                              !(ts >= repairFrom && ts <= repairUntil),
                              !(ts >= self.ignoreTimelineFailuresFrom && ts <= self.ignoreTimelineFailuresUntil)
                        else { continue }
                        failure = max(failure ?? ts, ts)
                        if line.contains(String(coreAudioTimelineStopStatus)) { reportedOSStatus = coreAudioTimelineStopStatus }
                    }
                    if let failure = failure {
                        self.timelineSignal.record(uid: uid, at: failure, osStatus: reportedOSStatus)
                        awlog("coreaudiod timeline failure detected for selected display output")
                        // Consume now, not at a later 30-second poll. If repairing or
                        // cooling down, the pending signal survives until next check.
                        self.runCheck(forceRecovery: false, reason: "coreaudiod timeline failure")
                    }
                    self.logScanSuccessCount += 1
                    if self.logScanSuccessCount == 1 || self.logScanSuccessCount % 6 == 0 {
                        awlog("coreaudiod log scan ok: matches=\(failure != nil) count=\(self.logScanSuccessCount)")
                    }
                }
            }
            let fmt = fixedDateFormatter("yyyy-MM-dd HH:mm:ss")
            let p = Process()
            p.executableURL = URL(fileURLWithPath: "/usr/bin/log")
            p.arguments = [
                "show", "--start", fmt.string(from: start), "--end", fmt.string(from: end),
                "--style", "compact",
                "--predicate", "process == \"coreaudiod\" AND (eventMessage CONTAINS[c] \"1937010544\" OR eventMessage CONTAINS[c] \"could not establish a timeline\")"
            ]
            let pipe = Pipe()
            p.standardOutput = pipe; p.standardError = pipe
            do { try p.run() } catch {
                awlog("coreaudiod log scan spawn failed: \(error.localizedDescription)")
                finish(nil, ok: false); return
            }
            let out = String(data: pipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
            p.waitUntilExit()
            if p.terminationStatus != 0 {
                awlog("coreaudiod log scan exit=\(p.terminationStatus): \(out.prefix(200))")
                finish(nil, ok: false); return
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
    private func probeAudio(uid: String, timeline: TimelineSignal) -> AudioProbeReading {
        func reading(_ state: AudioProbeReading.State, _ code: OSStatus? = nil, _ detail: String? = nil) -> AudioProbeReading {
            AudioProbeReading(source: "AudioUnit", state: state, osStatus: code, detail: detail,
                              timelineOSStatus: timeline.pending(for: uid) ? timeline.osStatus : nil)
        }
        var au: AudioUnit?
        var desc = AudioComponentDescription(componentType: kAudioUnitType_Output,
                                             componentSubType: kAudioUnitSubType_DefaultOutput,
                                             componentManufacturer: kAudioUnitManufacturer_Apple,
                                             componentFlags: 0, componentFlagsMask: 0)
        guard let comp = AudioComponentFindNext(nil, &desc) else { return reading(.componentUnavailable) }
        let create = AudioComponentInstanceNew(comp, &au)
        guard create == noErr, let unit = au else { return reading(.apiFailure, create, "create unit") }
        defer { AudioComponentInstanceDispose(unit) }
        let initialize = AudioUnitInitialize(unit)
        guard initialize == noErr else { return reading(.apiFailure, initialize, "initialize unit") }
        defer { AudioUnitUninitialize(unit) }

        let render: AURenderCallback = { _, _, _, _, _, ioData in
            guard let ioData = ioData else { return noErr }
            let abl = UnsafeMutableAudioBufferListPointer(ioData)
            for i in 0..<abl.count {
                if let data = abl[i].mData { memset(data, 0, Int(abl[i].mDataByteSize)) }
            }
            return noErr
        }
        var cb = AURenderCallbackStruct(inputProc: render, inputProcRefCon: nil)
        let renderStatus = AudioUnitSetProperty(unit, kAudioUnitProperty_SetRenderCallback,
                                                kAudioUnitScope_Input, 0, &cb,
                                                UInt32(MemoryLayout<AURenderCallbackStruct>.size))

        let result = AudioOutputUnitStart(unit)
        guard result == noErr else {
            let state: AudioProbeReading.State = result == coreAudioTimelineStopStatus ? .timelineFault : .apiFailure
            return reading(state, result, "start unit")
        }
        let running = defaultOutputIsRunning()
        AudioOutputUnitStop(unit)
        guard selectedDisplayOutput()?.uid == uid else { return reading(.superseded, result) }
        let state: AudioProbeReading.State = timeline.pending(for: uid) ? .timelineFault :
            (running ? .healthy : .deviceNotRunning)
        return renderStatus == noErr ? reading(state, result, "start unit") :
            reading(state, renderStatus, "set render callback")
    }

    @objc private func check() {
        refreshIconOutput()
        runCheck(forceRecovery: false, reason: "periodic check")
    }

    private func runCheck(forceRecovery: Bool, reason: String) {
        // Keep ownership across the delayed recheck and retry; periodic/wake events
        // must not start a new cycle and reset the retry budget.
        guard !terminating, !fixing, !repairWorkerBusy, !testingTone else { return }
        lastCheck = fixedDateFormatter("HH:mm:ss").string(from: Date())
        guard let output = selectedDisplayOutput() else {
            eligibleOutput = false
            isStuck = false
            timelineSignal.clear()
            refreshUI()
            return
        }
        eligibleOutput = true
        // A sleeping external display is not a fault. Wait for a real wake;
        // the periodic probe must never defeat intentional display sleep.
        guard externalDisplayIDs().contains(where: { CGDisplayIsActive($0) != 0 && CGDisplayIsAsleep($0) == 0 }),
              Date() >= suppressUntil else { refreshUI(); return }

        let before = probeAudio(uid: output.uid, timeline: timelineSignal)
        guard before.state != .superseded else { return }
        let healthy = before.healthy
        if healthy { rememberHealthyOutput() }
        isStuck = !healthy
        awlog("check: reason=\(reason) healthy=\(healthy) force=\(forceRecovery) autoFix=\(autoFix)")
        refreshUI()
        // A rollback failure is sticky: never take another temporary mode/rate as
        // the new baseline automatically. Manual action can explicitly retry.
        guard repairIssue != .rollbackFailed,
              (forceRecovery || isStuck) && autoFix else { return }
        beginRecoveryCycle(uid: output.uid)
        fixing = true
        if forceRecovery {
            awlog("proactive recovery after display reconfiguration")
            retimeDisplay(reason: reason, before: before)
            return
        }

        awlog("scheduled recheck in \(Int(recheckDelay))s")
        let cycle = recoveryCycleID
        DispatchQueue.main.asyncAfter(deadline: .now() + recheckDelay) { [weak self] in
            guard let self = self, self.recoveryEpoch.isCurrent(cycle) else { return }
            guard self.autoFix, self.selectedDisplayOutput()?.uid == output.uid else {
                self.finishCancelledCycle()
                return
            }
            let confirmation = self.probeAudio(uid: output.uid, timeline: self.timelineSignal)
            guard confirmation.state != .superseded else { self.finishCancelledCycle(); return }
            let still = !confirmation.healthy
            awlog("recheck: stillStuck=\(still)")
            if still {
                self.retimeDisplay(reason: reason, before: before, confirmation: confirmation)
            } else {
                self.fixing = false
                self.recoveryTargetUID = nil
                self.isStuck = false
                self.rememberHealthyOutput()
                self.refreshUI()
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

    // User activity assertions belong to the serialized worker and are released
    // after the fallback. Stale cycles cannot declare new activity.
    private func waitDisplayActive(_ did: CGDirectDisplayID, cycle: Int, uid: String,
                                   timeout: TimeInterval) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        var assertion: IOPMAssertionID = 0
        defer { if assertion != 0 { IOPMAssertionRelease(assertion) } }
        while Date() < deadline {
            guard recoveryEpoch.isCurrent(cycle), selectedDisplayOutput()?.uid == uid,
                  displayID == did else { return false }
            if CGDisplayIsActive(did) != 0 { return true }
            if assertion == 0 {
                _ = recoveryEpoch.admit(cycle) {
                    IOPMAssertionDeclareUserActivity("AudioFix: wake display for DP retrain" as CFString,
                                                     kIOPMUserActiveLocal, &assertion)
                }
            }
            Thread.sleep(forTimeInterval: 0.5)
        }
        return recoveryEpoch.isCurrent(cycle) && selectedDisplayOutput()?.uid == uid &&
               displayID == did && CGDisplayIsActive(did) != 0
    }

    // Run a CLI tool bundled in Resources, returns (exitCode, output)
    private func runCLI(_ name: String, _ args: [String], epoch: OperationEpoch? = nil, token: Int = 0) -> (Int32, String) {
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
        do {
            if let epoch = epoch {
                guard try epoch.admit(token, { try p.run() }) != nil else { return (-2, "cancelled") }
            } else { try p.run() }
        } catch { return (-1, "spawn error: \(error)") }
        let out = String(data: pipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
        p.waitUntilExit()
        // A killed/crashed hardware helper might have changed a setting before
        // its rollback. Treat an abnormal exit as an unverified rollback.
        let status = (name == "setrate" || name == "displayretime") &&
                     p.terminationReason != .exit ? Int32(2) : p.terminationStatus
        return (status, out.trimmingCharacters(in: .whitespacesAndNewlines))
    }

    // ---- DDC volume ----
    private func detectDDCSerial(onDone: @escaping () -> Void) {
        if ddcTarget != nil { onDone(); return }
        guard !ddcDetecting else { return }
        ddcDetecting = true
        let generation = ddcEpoch.current
        let ids = externalDisplayIDs()
        ddcQueue.async { [weak self] in
            guard let self = self else { return }
            let r = self.runCLI("m1ddc", ["display", "list", "detailed"], epoch: self.ddcEpoch, token: generation)
            let found = r.0 == 0 ? chooseDDCDisplay(r.1, externalIDs: ids) : nil
            DispatchQueue.main.async {
                guard self.ddcEpoch.isCurrent(generation) else { return }
                self.ddcTarget = found
                self.ddcDetecting = false
                if found == nil {
                    self.ddcAvailable = false
                    self.volumeView?.setVolume(self.ddcVolume, available: false)
                    self.refreshUI()
                }
                awlog("ddc detect: exit=\(r.0) display=\(String(describing: found?.id))")
                onDone()
            }
        }
    }

    private func applyVolumeResult(_ r: (Int32, String), generation: Int, sequence: Int, target: DDCDisplay) {
        // All app state and response validation run on the main queue.
        guard acceptsDDCResponse(requestGeneration: generation, currentGeneration: ddcEpoch.current,
                                 requestSequence: sequence, currentSequence: ddcSequence,
                                 requestTarget: target, currentTarget: ddcTarget) else { return }
        let value = r.0 == 0 ? parsedDDCVolume(r.1) : nil
        ddcAvailable = value != nil
        if let value = value { ddcVolume = value }
        else { ddcTarget = nil }
        volumeView?.setVolume(ddcVolume, available: ddcAvailable)
        refreshUI()
        awlog("ddc volume: exit=\(r.0) out=\(r.1)")
    }

    private func refreshVolume() {
        guard !terminating, !volumeSetPending, ddcResetWorkItem == nil else { return }
        detectDDCSerial { [weak self] in
            guard let self = self, let target = self.ddcTarget, !self.volumeSetPending else { return }
            let generation = self.ddcEpoch.current
            self.ddcSequence += 1
            let sequence = self.ddcSequence
            self.ddcQueue.async {
                let list = self.runCLI("m1ddc", ["display", "list", "detailed"],
                                       epoch: self.ddcEpoch, token: generation)
                let same = list.0 == 0 &&
                    chooseDDCDisplay(list.1, externalIDs: self.externalDisplayIDs()) == target
                let r = same
                    ? self.runCLI("m1ddc", ["display", "id=\(target.id)", "get", "volume"],
                                  epoch: self.ddcEpoch, token: generation)
                    : (-1, "display disconnected or replaced")
                DispatchQueue.main.async {
                    self.applyVolumeResult(r, generation: generation, sequence: sequence, target: target)
                }
            }
        }
    }

    private var volumeSetWork: DispatchWorkItem?

    private func setVolume(_ value: Int) {
        guard !terminating, let target = ddcTarget, ddcAvailable else { return }
        let v = max(0, min(100, value))
        let generation = ddcEpoch.current
        ddcSequence += 1
        let sequence = ddcSequence
        let writeToken = ddcWriteEpoch.advance()
        volumeSetPending = true
        ddcVolume = v
        refreshUI()
        volumeSetWork?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self = self else { return }
            self.ddcQueue.async {
                guard self.ddcEpoch.isCurrent(generation), self.ddcWriteEpoch.isCurrent(writeToken) else { return }
                // Resolve the actual captured ID+serial again immediately before a
                // write: display IDs can be recycled after a missed hot-plug event.
                let list = self.runCLI("m1ddc", ["display", "list", "detailed"],
                                       epoch: self.ddcWriteEpoch, token: writeToken)
                let same = list.0 == 0 &&
                    chooseDDCDisplay(list.1, externalIDs: self.externalDisplayIDs()) == target
                // Hardware calls are serial; cancellation rejects queued old writes.
                let r = same ? self.runCLI("m1ddc", ["display", "id=\(target.id)", "set", "volume", "\(v)"],
                                           epoch: self.ddcWriteEpoch, token: writeToken)
                             : (-1, "display changed; volume not written")
                DispatchQueue.main.async {
                    guard self.ddcEpoch.isCurrent(generation), sequence == self.ddcSequence else { return }
                    self.volumeSetPending = false
                    // Some m1ddc versions print no value on set; read back rather than
                    // treating an empty success response as volume zero.
                    if r.0 == 0 {
                        self.refreshVolume()
                    } else {
                        self.applyVolumeResult(r, generation: generation, sequence: sequence, target: target)
                    }
                }
            }
        }
        volumeSetWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.2, execute: work)
    }

    private func beginRecoveryCycle(uid: String) {
        recoveryEpoch.advance()
        recoveryTargetUID = uid
        recoveryRetryWorkItem?.cancel()
        recoveryRetryWorkItem = nil
        recoveryRetries = 0
    }

    private func finishCancelledCycle() {
        fixing = false
        manualFixInFlight = false
        recoveryTargetUID = nil
        eligibleOutput = selectedDisplayOutput() != nil
        if !eligibleOutput { isStuck = false; timelineSignal.clear() }
        refreshUI()
    }

    private func retimeDisplay(reason: String, before: AudioProbeReading? = nil, confirmation: AudioProbeReading? = nil) {
        guard !terminating, !repairWorkerBusy else { return }
        let cycle = recoveryCycleID
        guard let uid = recoveryTargetUID, selectedDisplayOutput()?.uid == uid else {
            finishCancelledCycle(); return
        }
        let fallbackID = displayID
        let preRepairTimeline = timelineSignal
        repairWorkerBusy = true
        // Ignore failures timestamped during this repair, not merely scans that
        // happen to return during it. Clear only when actually starting repair.
        ignoreTimelineFailuresFrom = Date()
        ignoreTimelineFailuresUntil = Date.distantFuture
        logScanCursor = Date()
        timelineSignal.clear()
        recoveryQueue.async { [weak self] in
            guard let self = self else { return }
            func current() -> Bool {
                self.recoveryEpoch.isCurrent(cycle) && self.selectedDisplayOutput()?.uid == uid
            }
            let before = before ?? (current() ?
                self.probeAudio(uid: uid, timeline: preRepairTimeline) :
                AudioProbeReading(source: "AudioUnit", state: .superseded))
            let result = executeRecovery(
                isCurrent: current,
                setRate: {
                    let r = self.runCLI("setrate", ["--uid", uid], epoch: self.recoveryEpoch, token: cycle)
                    awlog("setrate: reason=\(reason) exit=\(r.0) out=\(r.1)")
                    Thread.sleep(forTimeInterval: 2)
                    return r.0
                },
                fallbackTarget: { self.displayID == fallbackID ? fallbackID : nil },
                waitForDisplay: { did in
                    awlog("setrate failed, fallback to display cycle")
                    return self.waitDisplayActive(did, cycle: cycle, uid: uid, timeout: 8)
                },
                cycleDisplay: { did in
                    let r = self.runCLI("displayretime", ["cycle", "--id", "\(did)", "--uid", uid],
                                        epoch: self.recoveryEpoch, token: cycle)
                    awlog("cycle: exit=\(r.0) out=\(r.1)")
                    Thread.sleep(forTimeInterval: 2)
                    return r.0
                })
            let sr = result.sampleRate
            let displayResult = result.display
            let rollbackFailed = sr == 2 || displayResult == 2
            let after: AudioProbeReading
            if !rollbackFailed, self.recoveryEpoch.isCurrent(cycle) {
                let playback = self.checkPlayback(uid: uid, isCurrent: { self.recoveryEpoch.isCurrent(cycle) })
                after = playback.diagnostic
                awlog("post-repair playback: uid=\(uid) result=\(playback)")
            } else {
                after = AudioProbeReading(source: "AudioQueue", state: .skipped,
                                          detail: rollbackFailed ? "rollback failed" : "repair superseded")
            }
            DispatchQueue.main.async {
                // Rollback failures are always logged by the helper even if the
                // user cancelled. Never mask one with a playback probe.
                self.repairWorkerBusy = false
                self.ignoreTimelineFailuresUntil = Date().addingTimeInterval(2)
                let cycleCurrent = self.recoveryEpoch.isCurrent(cycle)
                let targetCurrent = cycleCurrent && (rollbackFailed || current())
                let outcome: RepairOutcome = rollbackFailed ? .rollbackFailed : (targetCurrent ?
                    recoveryOutcome(sampleRate: sr, display: displayResult, audioHealthy: after.healthy) : .cancelled)
                let diagnostic = RepairDiagnostic(uid: uid, reason: reason, outcome: outcome,
                                                  before: before, confirmation: confirmation, after: after)
                self.repairDiagnostics.append(diagnostic)
                if self.repairDiagnostics.count > 10 { self.repairDiagnostics.removeFirst() }
                awlog("repair diagnostic: \(diagnostic.reportLines.joined(separator: " | "))")
                guard cycleCurrent else {
                    awlog("retimeDisplay result discarded — stale cycle \(cycle)")
                    if rollbackFailed {
                        self.repairIssue = .rollbackFailed
                        self.prefs.set(true, forKey: "rollbackInterlock")
                        self.sendNotification(title: self.t("rollbackFailed"), body: self.t("rollbackBody"))
                    }
                    self.refreshUI()
                    return
                }
                self.timelineSignal.clear()
                guard targetCurrent else {
                    self.finishCancelledCycle(); return
                }
                self.fixCount += 1
                self.isStuck = !after.healthy
                self.repairIssue = outcome == .success ? nil : outcome
                if outcome == .rollbackFailed { self.prefs.set(true, forKey: "rollbackInterlock") }
                if outcome == .success { self.rememberHealthyOutput() }
                awlog("after fix: reason=\(reason) outcome=\(outcome) retries=\(self.recoveryRetries) fixCount=\(self.fixCount)")
                if let retryNumber = nextRetry(after: outcome, completedRetries: self.recoveryRetries, enabled: self.autoFix) {
                    self.recoveryRetries = retryNumber
                    let retry = DispatchWorkItem { [weak owner = self] in
                        guard let self = owner, self.recoveryEpoch.isCurrent(cycle) else { return }
                        guard self.autoFix, self.selectedDisplayOutput()?.uid == uid else {
                            self.finishCancelledCycle(); return
                        }
                        self.retimeDisplay(reason: "retry \(self.recoveryRetries)", before: after)
                    }
                    // The same cycle owns fixing across the retry delay.
                    self.recoveryRetryWorkItem = retry
                    DispatchQueue.main.asyncAfter(deadline: .now() + 5, execute: retry)
                } else {
                    let shouldNotify = self.manualFixInFlight || self.autoFix
                    self.manualFixInFlight = false
                    self.fixing = false
                    self.recoveryTargetUID = nil
                    self.recoveryRetryWorkItem = nil
                    self.suppressUntil = Date().addingTimeInterval(self.suppressInterval)
                    if shouldNotify {
                        if outcome == .rollbackFailed {
                            self.sendNotification(title: self.t("rollbackFailed"), body: self.t("rollbackBody"))
                        } else if outcome == .success {
                            self.sendNotification(title: self.t("fixOK"), body: self.t("fixOKBody"))
                        } else {
                            self.sendNotification(title: self.t("fixFail"), body: self.t("fixFailBody"))
                        }
                    }
                }
                self.refreshUI()
            }
        }
    }

    @objc private func fixManual() {
        guard !terminating, !fixing, !repairWorkerBusy, !testingTone else { return }
        guard let output = selectedDisplayOutput() else {
            eligibleOutput = false
            sendNotification(title: t("otherOutput"), body: t("otherOutputBody"))
            refreshUI()
            return
        }
        eligibleOutput = true
        repairIssue = nil
        // Explicit manual repair is the only way to clear the persistent safety
        // interlock. Automatic cycles cannot treat a temporary mode as baseline.
        prefs.set(false, forKey: "rollbackInterlock")
        beginRecoveryCycle(uid: output.uid)
        fixing = true
        manualFixInFlight = true
        retimeDisplay(reason: "manual fix")
    }

    private func checkPlayback(
        uid: String, mode: PlaybackProbe.Mode = .silent, isCurrent: @escaping () -> Bool
    ) -> PlaybackProbe.Result {
        playbackProbe.check(uid: uid, mode: mode, resolveTarget: {
            guard let output = self.selectedDisplayOutput(), output.uid == uid else { return nil }
            return (output.id, output.outputChannels)
        }, isCurrent: isCurrent)
    }

    @objc private func playTestTone() {
        guard !terminating, !fixing, !repairWorkerBusy, !testingTone,
              let output = selectedDisplayOutput() else { return }
        let uid = output.uid
        let token = testToneEpoch.advance()
        testingTone = true
        recoveryQueue.async { [weak self] in
            guard let self else { return }
            let result = self.checkPlayback(uid: uid, mode: .testTone, isCurrent: {
                self.testToneEpoch.isCurrent(token)
            })
            let reading = result.diagnostic
            DispatchQueue.main.async {
                self.testingTone = false
                self.lastTestTone = (uid, reading)
                awlog("manual test tone: uid=\(uid) \(reading.reportLine)")
                guard !self.terminating, self.testToneEpoch.isCurrent(token),
                      !reading.healthy else { return }
                let alert = NSAlert()
                alert.alertStyle = .warning
                alert.messageText = self.t("testToneFailed")
                alert.informativeText = self.t("testToneFailedBody")
                alert.runModal()
            }
        }
    }

    // One-click display off (pmset displaysleepnow). After the display wakes,
    // the wake observer triggers an audio check — auto fix covers the DP audio
    // loss that this sleep cycle may cause.
    @objc private func turnOffDisplay() {
        awlog("display off requested (pmset displaysleepnow)")
        // Small delay so the menu finishes closing before the screen blanks.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in
            guard let self = self, !self.terminating else { return }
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
        guard !terminating else { return }
        autoFix.toggle()
        prefs.set(autoFix, forKey: "autoFix")
        if !autoFix {
            // Cancel any in-flight recovery so `fixing` can never stay stuck true.
            recoveryEpoch.advance()
            recoveryRetryWorkItem?.cancel()
            recoveryRetryWorkItem = nil
            displayCheckWorkItem?.cancel()
            displayCheckWorkItem = nil
            // Keep ddcResetWorkItem: an in-flight hot-plug DDC re-detect must still finish.
            manualFixInFlight = false
            fixing = false
            recoveryTargetUID = nil
            if !repairWorkerBusy { ignoreTimelineFailuresUntil = Date().addingTimeInterval(2) }
            timelineSignal.clear()
            suppressUntil = Date()
        }
        refreshUI()
    }
    @objc private func quitApp() { NSApp.terminate(nil) }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard !terminating else { return .terminateLater }
        terminating = true
        // Stop admission of all queued/new hardware work. Let admitted helpers
        // complete rollback before replying to AppKit's normal quit request.
        recoveryEpoch.advance()
        testToneEpoch.advance()
        ddcWriteEpoch.advance()
        ddcEpoch.advance()
        recoveryRetryWorkItem?.cancel()
        displayCheckWorkItem?.cancel()
        ddcResetWorkItem?.cancel()
        iconOutputRetry?.cancel()
        volumeSetWork?.cancel()
        timer?.invalidate()
        updateTimer?.invalidate()
        if let observer = outputObserver {
            var address = defaultOutputAddress
            AudioObjectRemovePropertyListenerBlock(AudioObjectID(kAudioObjectSystemObject), &address,
                                                   DispatchQueue.main, observer)
            outputObserver = nil
        }
        stopPreventSleep()
        stopCoreAudioLogMonitor()
        let drained = DispatchGroup()
        drained.enter()
        recoveryQueue.async { drained.leave() }
        drained.enter()
        ddcQueue.async { drained.leave() }
        // Worker completion sends its main-queue result before the queue marker,
        // so an unverified rollback is persisted before the application exits.
        drained.notify(queue: .main) { sender.reply(toApplicationShouldTerminate: true) }
        return .terminateLater
    }
}

let app = NSApplication.shared
let delegate = AppDelegate()
app.delegate = delegate
app.setActivationPolicy(.accessory)
app.run()
