# SleepAudioFix

![Release](https://img.shields.io/github/v/release/yuxi1989/macos-displayport-audio-fix?logo=github)
[![License](https://img.shields.io/badge/License-MIT--NC-orange.svg)](LICENSE)
![Platform](https://img.shields.io/badge/platform-macOS%2027%20·%20Apple%20Silicon-black?logo=apple)
![Homebrew Cask](https://img.shields.io/badge/brew%20tap-yuxi1989%2Ftap-orange?logo=homebrew)

A macOS menu bar app that automatically restores audio on external displays when it silently dies after the display goes to sleep — plus a DDC volume slider for displays whose system volume control is unavailable.

## Install

### Homebrew (recommended)

```bash
brew tap yuxi1989/tap
brew install --cask macos-displayport-audio-fix
```

### Manual

Download the notarized DMG from [Releases](https://github.com/yuxi1989/macos-displayport-audio-fix/releases/latest),
open it, and drag `AudioFix.app` to `/Applications`. The DMG is Developer ID
signed and notarized — it opens directly with no Gatekeeper warning.

## The problem

On macOS 27 (Apple Silicon), audio devices routed through DisplayPort can stop working after the display enters deep sleep (DPMS). After waking the display:

- `afplay` / any CoreAudio playback fails with error `1937010544 ('stop')`
- The device shows up in Sound settings but produces no sound
- Only power-cycling the display (or replugging the cable) restores audio

This is an Apple bug in the DCP audio clock/timeline handling (also reported on the
[Apple Developer Forums, thread #845929](https://developer.apple.com/forums/thread/845929)).

## The fix

Switching the default output device's nominal sample rate `48000 → 44100 → 48000`
forces macOS to tear down and rebuild the DCP audio engine. This reliably restores
audio without power-cycling the display.

SleepAudioFix automates this:

1. **Event-driven detection** — listens for wake and display hot-plug notifications
   (light 30 s polling otherwise, near-zero resource use)
2. **Auto fix** — retrains after wake; after display reconfiguration, waits for the
   topology to settle and retrains only the currently selected DisplayPort/HDMI audio output.
   It never changes your default output to a previous monitor.
3. **Retry and fallback** — retries failed recovery twice; if the sample-rate switch
   fails and exactly one external display can be identified, attempts a temporary
   display mode cycle and verifies restoration. With multiple external displays the
   mode-cycle fallback is skipped rather than guessing. A rollback failure is reported
   and blocks further automatic retries (including after relaunch) until you explicitly request a new repair.

   Turning auto-fix off cancels future work; a helper already changing a setting is
   allowed to finish restoring it before another recovery can start. Normal quit waits for
   the active helper to finish; force quit cannot guarantee rollback. The DDC slider
   is disabled if more than one eligible monitor is detected.

Typical recovery time after waking: **under 40 seconds**, no manual intervention.

## Features

- 🔇 **Auto-fix after sleep** — hands-free audio recovery, display sleep stays enabled
- 🔊 **DDC volume slider** — for displays that don't expose a volume control to macOS
  (common on DisplayPort), adjusts volume via DDC/CI directly on the monitor
- 🫘 **Status bar volume badge** — current volume shown as a colored badge on the
  menu bar icon
- 🎨 **8 status bar icon styles** — mono SF Symbols or colorful emoji
- **Optional menu bar auto-hide** — the icon is always shown by default. Enable
  “Show icon only for display audio” to show it when the default sound output is
  DisplayPort or HDMI. If it is hidden, open SleepAudioFix again from Finder to
  reveal it temporarily and access the menu.
- 🚀 **Launch at login** — optional LaunchAgent
- ⚙️ **Manual recovery** — "Fix audio now" from the menu
- 🌙 **Turn display off** — one-click display sleep (`pmset displaysleepnow`);
  on wake, auto fix restores DP audio automatically
- 🌐 **Bilingual menu** — switch English / 中文 from the menu; preference persists
- 🏷️ **Version display** — current version shown at the bottom of the menu; click it to open the GitHub project
- 🔔 **Fix notifications** — optional macOS notification on every completed recovery (success or failure); permission is requested only when you first click the menu item, never on launch; toggle from the menu
- 📤 **Diagnostics export** — one menu click saves a report (system version, display modes, audio devices, last 200 log lines) to the Desktop
- ⬆️ **Auto update check** — silently checks GitHub Releases on launch and every 6 h; a menu item appears when a newer version is available
- 🖱️ **Right-click menu bar icon** to open the menu; left-click does nothing; double-click triggers a small Bilibili easter egg; triple-click fires a random fullscreen easter egg (10 effects, click-through overlay, auto-dismiss)

## Requirements

- Apple Silicon Mac
- macOS 27.x (tested on 26B131; the underlying bug may not exist on older versions)
- External display connected via DisplayPort (audio through DP)

## Build

Requires Xcode Command Line Tools. The DDC helper
[m1ddc](https://github.com/waydabber/m1ddc) is vendored in `vendor/m1ddc` (MIT-licensed,
see `LICENSE-m1ddc.txt`) and bundled into the app at build time — no Homebrew install needed.
If you want to use a newer system version instead, install m1ddc via brew; the build
prefers the vendored copy but falls back to a system install.

```bash
./build-app.sh
open AudioFix.app
```

For hardware-free regression tests and Swift typechecking: `bash tests/run.sh`.
This does not launch the app or change audio/display settings.

## Verified environment

- Mac mini (M2), macOS 27.2.1 (26B131)
- ASUS VG2781-5K (5K DisplayPort, speakers over DP audio)

Other Mac/display combinations should work — the fix targets macOS itself, not a
specific monitor. If it works (or doesn't) for you, please open an issue.

## Community reproductions

Independent report in [Apple Developer Forums, thread #863178](https://developer.apple.com/forums/thread/863178) (macOS 27.2.1, 26B131):

- **Setup**: MacBook Pro (Late 2021, M1 Max) → Thunderbolt → Dell U2724DE → Thunderbolt → Dell U2724DE → 3.5 mm line-out → speakers. Two daisy-chained Thunderbolt displays, but audio output to only one display, without a Multi-Output Device (not yet tested with only one display connected).
- **Symptoms**: display audio fails intermittently, mostly after waking from sleep; YouTube and Spotify appear to load forever, initially looking like a network problem.
- **Test** (`time afplay /System/Library/Sounds/Glass.aiff`, changing only the output device):
  - Dell display: `Error: AudioQueueStart failed ('stop') 10.206 s`
  - Built-in speakers: plays normally `1.938 s`
  - Dell display: `Error: AudioQueueStart failed ('stop') 10.197 s`
- `1937010544 ('stop')` and the ~10 s timeout match the DCP audio timeline failure described above.
- **Workaround**: changing the display's sample rate in Audio MIDI Setup and switching it back restores audio without a restart or replugging; switching output devices back and forth does not.
- Filed as `FB26154145`, referencing `FB25041393`.

## License

SleepAudioFix's copyright-holder-owned code is licensed under a custom
**MIT-style Non-Commercial License (MIT-NC)**. See [LICENSE](LICENSE) for the
full terms.

- Free to use, modify and redistribute for non-commercial purposes, with the
  copyright and license notices retained.
- Commercial use, resale, paid redistribution, or integration into a commercial
  product or service requires prior written permission from the copyright holder.
  For commercial licensing, contact the [maintainer](https://github.com/yuxi1989).
- Previously MIT-licensed versions, including [v1.2.6](https://github.com/yuxi1989/macos-displayport-audio-fix/tree/v1.2.6),
  retain their original license. This change is not retroactive.
- Bundled `m1ddc` remains under its own [MIT license](LICENSE-m1ddc.txt). Other
  third-party components remain subject to their respective terms.

MIT-NC is a custom source-available license, not the standard MIT License or an
OSI-approved open source license.

---

## 中文说明

**问题**：macOS 27（Apple Silicon）下，DisplayPort 显示器的音频在显示器深度睡眠唤醒后失声，播放报错 `1937010544 ('stop')`，只有关掉显示器电源再开才能恢复。这是 Apple DCP 音频时钟/timeline 的 bug（[Apple 开发者论坛 #845929](https://developer.apple.com/forums/thread/845929)）。

**修复原理**：把默认输出设备的采样率在 48000 → 44100 → 48000 之间切换一次，强制 macOS 重建 DCP 音频引擎，无需断电重启显示器。

**功能**：唤醒事件驱动自动检测（约 2 秒内）→ 自动切采样率修复（实测唤醒后约 36 秒恢复）；显示器热插拔后仅修复当前所选 DP/HDMI 音频，不主动切回旧输出；失败重试 2 次。仅在唯一外接显示器明确时执行分辨率降级重训，无法恢复原设置时停止自动重试（重启仍保留）并显示错误，直到用户明确手动修复；关闭自动修复后不再启动新操作，已启动的辅助程序会先完成原设置回滚，正常退出会等待辅助程序结束。多个 DDC 目标有歧义时禁用音量控制。附带 DDC 音量滑块（针对系统音量条无效的 DP 显示器）、状态栏音量角标、开机自启、图标样式切换、菜单中英切换、版本号显示（点击打开 GitHub）。修复结果系统通知（可开关）、一键导出诊断报告到桌面、自动检查更新（启动及每 6 小时，发现新版显示提示）。右键菜单栏图标展开菜单，左键单击无响应，双击触发小彩蛋，三击随机触发 10 种满屏彩蛋之一（全屏覆盖不挡操作，2.8 秒自动消失）。

**安装**：`brew tap yuxi1989/tap && brew install --cask macos-displayport-audio-fix`，或从 [Releases](https://github.com/yuxi1989/macos-displayport-audio-fix/releases/latest) 下载已公证的 DMG 直接安装。

菜单栏图标默认常显。勾选「仅在使用显示器音频时显示图标」后，图标会在默认声音输出为 DP 或 HDMI 时显示。图标隐藏后，可在 Finder 中重新打开应用，临时显示图标并使用右键菜单。

**构建**：`./build-app.sh && open AudioFix.app`（m1ddc 已内置于 `vendor/`，无需 brew 安装）

**社区复现**：[Apple 开发者论坛 #863178](https://developer.apple.com/forums/thread/863178) 有一条独立复现（macOS 27.2.1，M1 Max MacBook Pro → 菊花链双 Dell U2724DE → 3.5mm 音箱，仅输出到一台显示器、无 Multi-Output Device）：睡眠唤醒后间歇失声，`afplay` 报 `1937010544 ('stop')` 约 10.2 秒，内置扬声器正常 1.94 秒；Audio MIDI Setup 切采样率再切回可恢复，来回切输出设备无效。已提交 `FB26154145` 引用 `FB25041393`。

**许可证**：SleepAudioFix 自有代码采用自定义 **MIT-NC（MIT 风格非商业许可证）**，允许免费用于非商业用途、修改与再分发，须保留版权及许可声明。商业使用（含商业运营、转售、收费分发或集成到商业产品/服务）须事先取得版权方书面授权。详见 [LICENSE](LICENSE)。此前按 MIT 授权发布的版本（包括 v1.2.6）继续适用原许可证；内置 m1ddc 仍保留其 [MIT 许可证](LICENSE-m1ddc.txt)，其他第三方组件适用各自许可。MIT-NC 不是标准 MIT 开源许可证。
