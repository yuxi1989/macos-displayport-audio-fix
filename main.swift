import AppKit
import CoreAudio
import AudioToolbox
import CoreGraphics
import IOKit.pwr_mgt
import Darwin

private let logFile = "/tmp/audiowake.log"
private func awlog(_ msg: String) {
    let s = "\(Date()) \(msg)\n"
    if let h = FileHandle(forWritingAtPath: logFile) {
        h.seekToEndOfFile(); h.write(Data(s.utf8)); h.closeFile()
    } else { try? s.write(toFile: logFile, atomically: false, encoding: .utf8) }
}

// AudioFix — menu bar audio guardian
// Core fix: switch default output sample rate 48k -> 44.1k -> 48k, forcing the DCP
// audio engine to rebuild (workaround for the macOS 27 DP audio loss after display sleep).
//
// Key design decisions:
//   1) Event-driven: probe audio ~2s after display/system wake notifications instead of
//      waiting for the 30s fallback poll. Re-check delay 3s, cooldown 20s.
//   2) Launch at login: menu toggle installs/removes a LaunchAgent.
//   3) Status bar icon styles: selectable from the menu, persisted via UserDefaults.

// Custom slider cell: [small speaker] white-filled track + white round thumb [large speaker].
private final class VolumeSliderCell: NSSliderCell {
    override func knobRect(flipped: Bool) -> NSRect {
        let r = super.knobRect(flipped: flipped)
        let k: CGFloat = 16
        return NSRect(x: r.minX, y: r.midY - k / 2, width: k, height: k)
    }
    override func drawBar(inside rect: NSRect, flipped: Bool) {
        let h: CGFloat = 5
        let track = NSRect(x: rect.minX, y: rect.midY - h / 2, width: rect.width, height: h)
        NSColor.white.withAlphaComponent(0.28).setFill()
        NSBezierPath(roundedRect: track, xRadius: h / 2, yRadius: h / 2).fill()
        // Fill up to the thumb center
        let kr = knobRect(flipped: flipped)
        let fw = max(0, min(track.width, kr.midX - track.minX))
        if fw > 0.5 {
            NSColor.white.setFill()
            NSBezierPath(roundedRect: NSRect(x: track.minX, y: track.minY, width: fw, height: h),
                         xRadius: h / 2, yRadius: h / 2).fill()
        }
    }
    override func drawKnob(_ knobRect: NSRect) {
        NSColor.white.setFill()
        NSBezierPath(ovalIn: knobRect).fill()
    }
}

private final class VolumeView: NSView {
    private let slider = NSSlider()
    private let leftIcon = NSImageView()
    private let rightIcon = NSImageView()
    var onSet: ((Int) -> Void)?
    private var updating = false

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

        slider.frame = NSRect(x: pad + 24, y: 4, width: 276 - pad * 2 - 48, height: 22)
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
        onSet?(Int(slider.intValue))
    }

    override func scrollWheel(with event: NSEvent) {
        let dy = event.scrollingDeltaY
        guard dy != 0 else { return }
        let cur = Int(slider.intValue)
        let next = max(0, min(100, cur + (dy > 0 ? 1 : -1)))
        guard next != cur else { return }
        updating = true
        slider.intValue = Int32(next)
        updating = false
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

final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate {
    private let prefs = UserDefaults.standard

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

    // Target display = the widest active display by logical resolution (5K is 2560x1440,
    // the secondary is 1920x1200). Do NOT use CGMainDisplayID(): from a CLI child process
    // spawned by this app it points at the secondary display and the mode cycle hits the wrong screen.
    private var displayID: CGDirectDisplayID {
        var cnt: UInt32 = 0
        CGGetOnlineDisplayList(0, nil, &cnt)
        var ids = [CGDirectDisplayID](repeating: 0, count: Int(cnt))
        CGGetOnlineDisplayList(cnt, &ids, &cnt)
        let candidates = ids.filter { CGDisplayIsActive($0) != 0 }
        let pool = candidates.isEmpty ? ids : candidates
        return pool.max(by: {
            (CGDisplayCopyDisplayMode($0)?.width ?? 0) < (CGDisplayCopyDisplayMode($1)?.width ?? 0)
        }) ?? CGMainDisplayID()
    }

    private var statusItem: NSStatusItem!
    private var statusMenu: NSMenu!
    private var timer: Timer?
    private let pollInterval: TimeInterval = 30    // fallback poll; event-driven path handles fast response
    private let recheckDelay: TimeInterval = 3     // re-check wait: act once the stuck state is confirmed
    private let suppressInterval: TimeInterval = 20 // cooldown after a fix, prevents repeat triggers
    private var autoFix = true
    private var preventSleep = false         // display sleep stays enabled by default; auto-fix covers audio loss
    private var sleepAssertion: IOPMAssertionID = 0
    private var isStuck = false
    private var lastCheck = "--"
    private var fixCount = 0

    private var fixing = false
    private var suppressUntil = Date()
    private var wakeCheckPending = false

    // DDC volume: auto-detect the first external display with a non-empty AN Serial (DDC-capable)
    private var ddcSerial = ""
    private var ddcDetecting = false
    private var ddcVolume: Int = 0
    private var ddcAvailable = false
    private weak var volumeView: VolumeView?

    // Launch-at-login LaunchAgent
    private let agentLabel = "com.local.audiofix"
    private var agentPath: String { NSHomeDirectory() + "/Library/LaunchAgents/com.local.audiofix.plist" }
    private func isLaunchAtLogin() -> Bool { FileManager.default.fileExists(atPath: agentPath) }

    func applicationDidFinishLaunching(_ notification: Notification) {
        iconStyle = prefs.integer(forKey: "iconStyle")
        if iconStyle < 0 || iconStyle >= iconStyles.count { iconStyle = 0 }
        awlog("app started, displayID=\(displayID), preventSleep=\(preventSleep), poll=\(Int(pollInterval))s")
        NSApp.setActivationPolicy(.accessory)
        if preventSleep { startPreventSleep() }
        registerWakeObserver()
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        buildMenu()
        refreshUI()
        refreshVolume()   // read volume once at startup so the badge shows immediately
        check()
        timer = Timer.scheduledTimer(timeInterval: pollInterval, target: self,
                                     selector: #selector(check), userInfo: nil, repeats: true)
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
        m.addItem(menuItem("Check now", action: #selector(check), key: "c"))
        m.addItem(menuItem("Fix audio now…", action: #selector(fixManual), key: "f"))
        m.addItem(menuItem("Turn display off", action: #selector(turnOffDisplay), key: "d"))
        m.addItem(NSMenuItem.separator())

        // ⑤ Toggles (settings, at the bottom)
        let auto = menuItem("Auto fix", action: #selector(toggleAuto), key: "a")
        auto.tag = 4
        m.addItem(auto)
        let ps = menuItem("Prevent display sleep", action: #selector(togglePreventSleep), key: "s")
        ps.tag = 5
        m.addItem(ps)
        let la = menuItem("Launch at login", action: #selector(toggleLaunchAtLogin), key: "l")
        la.tag = 6
        m.addItem(la)
        m.addItem(NSMenuItem.separator())

        m.addItem(menuItem("Quit", action: #selector(quitApp), key: "q"))
        statusMenu = m
        statusMenu.delegate = self
        statusItem.menu = m
    }

    func menuWillOpen(_ menu: NSMenu) { refreshVolume() }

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
        statusMenu.item(withTag: 1)?.attributedTitle = styledTitle(isStuck ? "Status: audio stuck" : "Status: healthy")
        statusMenu.item(withTag: 2)?.attributedTitle = styledTitle("Last check: \(lastCheck)")
        statusMenu.item(withTag: 3)?.attributedTitle = styledTitle("Fixes: \(fixCount)")
        statusMenu.item(withTag: 4)?.state = autoFix ? .on : .off
        statusMenu.item(withTag: 5)?.state = preventSleep ? .on : .off
        statusMenu.item(withTag: 6)?.state = isLaunchAtLogin() ? .on : .off
        (statusMenu.item(withTag: 7)?.view as? IconPickerView)?.setSelected(iconStyle)

        guard let button = statusItem.button else { return }
        button.image = statusImage()
        button.toolTip = isStuck ? "Audio stuck — click to retrain display" : "Audio healthy"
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
        if isLaunchAtLogin() {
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
                awlog("launchAtLogin ON: bootstrap=\(a) load=\(b)")
            } catch {
                awlog("launchAtLogin write error: \(error)")
            }
        }
        refreshUI()
    }

    // true = audio engine healthy
    private func probeAudio() -> Bool {
        var au: AudioUnit?
        var desc = AudioComponentDescription(componentType: kAudioUnitType_Output,
                                             componentSubType: kAudioUnitSubType_DefaultOutput,
                                             componentManufacturer: kAudioUnitManufacturer_Apple,
                                             componentFlags: 0, componentFlagsMask: 0)
        guard let comp = AudioComponentFindNext(nil, &desc) else { return false }
        guard AudioComponentInstanceNew(comp, &au) == noErr, let unit = au else { return false }
        guard AudioUnitInitialize(unit) == noErr else { return false }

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
        if result == noErr { AudioOutputUnitStop(unit) }
        AudioUnitUninitialize(unit)
        AudioComponentInstanceDispose(unit)
        return result == noErr
    }

    @objc private func check() {
        let fmt = DateFormatter()
        fmt.dateFormat = "HH:mm:ss"
        lastCheck = fmt.string(from: Date())

        // Debug trigger: when /tmp/force_retime exists, run one retrain unconditionally (verifies CG permissions)
        if FileManager.default.fileExists(atPath: "/tmp/force_retime") {
            try? FileManager.default.removeItem(atPath: "/tmp/force_retime")
            awlog("force retime triggered (policy=\(NSApp.activationPolicy().rawValue))")
            fixing = true
            retimeDisplay()
            return
        }

        if Date() < suppressUntil { return }

        let stuck = !probeAudio() || FileManager.default.fileExists(atPath: "/tmp/force_stuck")
        isStuck = stuck
        awlog("check: stuck=\(stuck) autoFix=\(autoFix) fixing=\(fixing) suppress=\(Date() < suppressUntil)")
        refreshUI()

        if stuck && autoFix && !fixing {
            fixing = true
            awlog("scheduled recheck in \(Int(recheckDelay))s")
            DispatchQueue.main.asyncAfter(deadline: .now() + recheckDelay) { [weak self] in
                guard let self = self else { return }
                let fs = FileManager.default.fileExists(atPath: "/tmp/force_stuck")
                let still = !self.probeAudio() || fs
                if fs { try? FileManager.default.removeItem(atPath: "/tmp/force_stuck") }
                awlog("recheck: stillStuck=\(still)")
                if still {
                    self.retimeDisplay()
                } else {
                    self.fixing = false
                    awlog("recheck recovered, skip")
                }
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
        if preventSleep { startPreventSleep() } else { stopPreventSleep() }
        refreshUI()
    }

    // Declare user activity to wake the display. While asleep CGDisplayIsActive=false
    // and every CG configuration call gets rejected.
    private func wakeDisplay() {
        var aid: IOPMAssertionID = 0
        IOPMAssertionDeclareUserActivity("AudioFix: wake display for DP retrain" as CFString,
                                         kIOPMUserActiveLocal, &aid)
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

    @discardableResult
    private func applyMode(_ mode: CGDisplayMode) -> Bool {
        var conf: CGDisplayConfigRef?
        guard CGBeginDisplayConfiguration(&conf) == CGError.success, let c = conf else {
            awlog("applyMode: CGBegin FAILED")
            return false
        }
        CGConfigureDisplayWithDisplayMode(c, displayID, mode, nil)
        let err = CGCompleteDisplayConfiguration(c, .permanently)
        awlog("applyMode \(mode.width)x\(mode.height)@\(Int(mode.refreshRate)): complete=\(err.rawValue)")
        return err == CGError.success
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

    // Detection: a display with a non-(null) AN Serial in `m1ddc display list detailed` is DDC-capable
    private func detectDDCSerial(onDone: @escaping () -> Void) {
        if !ddcSerial.isEmpty || ddcDetecting { onDone(); return }
        ddcDetecting = true
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            guard let self = self else { return }
            var found = ""
            let r = self.runCLI("m1ddc", ["display", "list", "detailed"])
            for line in r.1.split(separator: "\n") {
                if let range = line.range(of: "AN Serial:") {
                    let v = line[range.upperBound...].trimmingCharacters(in: .whitespaces)
                    if !v.isEmpty && v != "(null)" { found = v; break }
                }
            }
            awlog("ddc detect serial: exit=\(r.0) found=\(found.isEmpty ? "none" : found)")
            DispatchQueue.main.async {
                self.ddcSerial = found
                self.ddcDetecting = false
                onDone()
            }
        }
    }

    private func applyVolumeResult(_ r: (Int32, String), op: String) {
        let v = Int(r.1.trimmingCharacters(in: CharacterSet.decimalDigits.inverted))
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

    private func retimeDisplay() {
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            guard let self = self else { return }

            // Primary fix: sample-rate switch forces the DCP audio engine rebuild
            // (verified effective for the stuck state after deep sleep wake)
            let sr = self.runCLI("setrate", [])
            awlog("setrate: exit=\(sr.0) out=\(sr.1)")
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
                self.fixCount += 1
                self.suppressUntil = Date().addingTimeInterval(self.suppressInterval)
                self.fixing = false
                self.isStuck = !self.probeAudio()
                awlog("after fix: stuck=\(self.isStuck) fixCount=\(self.fixCount)")
                self.refreshUI()
            }
        }
    }

    @objc private func fixManual() {
        guard !fixing else { return }
        fixing = true
        retimeDisplay()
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
    @objc private func toggleAuto() { autoFix.toggle(); refreshUI() }
    @objc private func quitApp() { stopPreventSleep(); NSApp.terminate(nil) }

    // Self-test: verify that a CLI child process forked from this process / in-process CG
    // can actually change the display mode.
    func selfTest() -> String {
        var report = "policy=\(NSApp.activationPolicy().rawValue)\n"
        if let cur = CGDisplayCopyDisplayMode(displayID),
           let modes = CGDisplayCopyAllDisplayModes(displayID, nil) as? [CGDisplayMode],
           let alt = modes.first(where: { m in
               m.refreshRate == cur.refreshRate && (m.width != cur.width || m.height != cur.height)
           }) {
            let ok1 = applyMode(alt)
            Thread.sleep(forTimeInterval: 2)
            let ok2 = applyMode(cur)
            report += "inprocess: alt=\(ok1) back=\(ok2)\n"
        } else {
            report += "inprocess: no mode/alt\n"
        }
        let exe = Bundle.main.executablePath ?? CommandLine.arguments[0]
        let contents = URL(fileURLWithPath: exe).deletingLastPathComponent().deletingLastPathComponent()
        let cli = contents.appendingPathComponent("Resources/displayretime").path
        let p = Process()
        p.executableURL = URL(fileURLWithPath: cli)
        p.arguments = ["probe", "--id", "\(displayID)"]
        let pipe = Pipe(); p.standardOutput = pipe; p.standardError = pipe
        do { try p.run() } catch { return report + "cli spawn error: \(error)" }
        p.waitUntilExit()
        let out = String(data: pipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
        report += "cli: exit=\(p.terminationStatus) \(out.trimmingCharacters(in: .whitespacesAndNewlines))"
        return report
    }
}

let app = NSApplication.shared
let delegate = AppDelegate()
app.delegate = delegate
app.setActivationPolicy(.accessory)

if CommandLine.arguments.contains("--selftest") {
    let mode = CommandLine.arguments.contains("--regular") ? NSApplication.ActivationPolicy.regular : .accessory
    app.setActivationPolicy(mode)
    Thread.sleep(forTimeInterval: 1)
    let r = delegate.selfTest()
    print(r)
    awlog("selftest:\n\(r)")
    exit(0)
}
app.run()
