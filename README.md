<img src="docs/icon.png" width="48" align="right" alt="">

# SleepAudioFix

[![Release](https://img.shields.io/github/v/release/yuxi1989/macos-displayport-audio-fix?logo=github)](https://github.com/yuxi1989/macos-displayport-audio-fix/releases/latest)
![Platform](https://img.shields.io/badge/macOS%2027-Apple%20Silicon-black?logo=apple)
[![License](https://img.shields.io/badge/License-MIT--NC-orange.svg)](LICENSE)

[English](#sleepaudiofix) · [简体中文](#中文说明)

A Mac menu bar app that automatically restores sound when your external display wakes up silent.

## Install

```bash
brew tap yuxi1989/tap
brew install --cask macos-displayport-audio-fix
```

Or [download the DMG](https://github.com/yuxi1989/macos-displayport-audio-fix/releases/latest), open it and drag `AudioFix.app` to Applications.

## Get started

1. Open SleepAudioFix (`AudioFix.app`). **Auto fix** is on by default.
2. In **System Settings → Sound → Output**, select your display.
3. **Right-click the menu bar icon** and choose **Play test tone**. If you hear nothing, choose **Fix audio now…** and try the tone again.

<p align="center">
  <img src="docs/menu.png" width="264" alt="SleepAudioFix menu in Chinese showing volume, audio status, manual repair and test tone">
</p>

## Features

- Automatically restore audio when your display wakes or reconnects. Display sleep stays enabled.
- Adjust volume via DDC/CI when macOS can't. The slider is disabled if the app can't tell which display to control.
- Optionally hide the icon when using another audio output. Reopen the app in Finder to reveal it temporarily.
- Launch at login and get optional notifications after repairs.
- Export diagnostics to the Desktop if the display stays silent.

**Compatibility** — Apple silicon, macOS 27. Tested with an M2 Mac mini, macOS 27.2.1 and an ASUS VG2781-5K over DisplayPort. The app recognizes HDMI audio, but HDMI recovery is unverified.

<details>
<summary>How it works and community reports</summary>

If the display is still selected but silent, SleepAudioFix briefly changes its sample rate and restores the original value, for example `48 → 44.1 → 48 kHz`. It never switches outputs. If the device disappears from Sound settings, the app can report the problem but can't bring it back.

If the rate change fails, the app may briefly switch display modes when exactly one external display is connected. If it can't restore the original settings, automatic repairs pause. Check your settings before retrying manually.

See [Apple Developer Forums #845929](https://developer.apple.com/forums/thread/845929) and [#863178](https://developer.apple.com/forums/thread/863178). In the latter report, audio routed to one of two daisy-chained Dell U2724DE displays failed with `1937010544 ('stop')`. Switching the sample rate back and forth restored audio.

</details>

<details>
<summary>Build from source</summary>

Install Xcode Command Line Tools. The repository includes [m1ddc](https://github.com/waydabber/m1ddc).

```bash
./build-app.sh
open AudioFix.app
```

Run `bash tests/run.sh` for hardware-free regression tests and Swift type checking.

</details>

**License** — [MIT-NC](LICENSE), a custom non-commercial license. Commercial use requires prior written permission. Previously MIT-licensed versions and [m1ddc](LICENSE-m1ddc.txt) retain their MIT licenses.

---

## 中文说明

[English](#sleepaudiofix) · [菜单截图](docs/menu.png)

**让 Mac 外接显示器睡醒后，声音也能回来。** SleepAudioFix 在菜单栏运行，无需关闭显示器休眠。

### 安装

```bash
brew tap yuxi1989/tap
brew install --cask macos-displayport-audio-fix
```

也可以[下载 DMG](https://github.com/yuxi1989/macos-displayport-audio-fix/releases/latest)，打开后将 `AudioFix.app` 拖入「应用程序」文件夹。

### 首次使用

1. 打开 SleepAudioFix（`AudioFix.app`），「自动修复」默认开启。
2. 在「系统设置 → 声音 → 输出」中选择外接显示器。
3. **右键点击菜单栏图标**，选择「播放测试音」。如果没听到声音，点击「立即修复音频…」，修复后再试一次。

### 主要功能

- 显示器唤醒或重新连接后，自动修复当前选中的显示器音频。
- 系统音量滑块不可用时，可通过 DDC/CI 调节音量。应用无法确定该控制哪台显示器时，会停用滑块。
- 可在切换到其他音频输出时自动隐藏图标。在 Finder 中重新打开应用即可临时显示图标。
- 可开启「开机自启」和「修复结果通知」。
- 仍然无声时，可将诊断报告导出到桌面。

**兼容性**　适用于搭载 Apple 芯片的 Mac，系统版本为 macOS 27。实测设备为 Mac mini（M2，macOS 27.2.1），通过 DisplayPort 连接 ASUS VG2781-5K。应用也能识别 HDMI 音频，修复效果尚未实测。

<details>
<summary>修复原理与社区复现</summary>

如果系统仍选中显示器但没有声音，应用会短暂切换采样率再恢复原值，例如 `48 → 44.1 → 48 kHz`。应用不会切换默认输出。如果显示器已从声音输出列表消失，应用只能提供诊断信息。

切换采样率失败时，仅在能确定唯一外接显示器的情况下，应用才会尝试临时切换显示模式。若原始设置未能恢复，自动修复会暂停。请先检查系统设置，再手动修复。

参见 Apple 开发者论坛 [#845929](https://developer.apple.com/forums/thread/845929) 和 [#863178](https://developer.apple.com/forums/thread/863178)。后一位用户串联了两台 Dell U2724DE，向其中一台输出音频时遇到 `1937010544 ('stop')` 错误，切换采样率再切回后恢复了声音。

</details>

<details>
<summary>从源码构建</summary>

需安装 Xcode 命令行工具。仓库已包含 [m1ddc](https://github.com/waydabber/m1ddc)。

```bash
./build-app.sh
open AudioFix.app
```

运行 `bash tests/run.sh` 可执行无需外接硬件的回归测试和 Swift 类型检查。

</details>

**许可证**　项目自有代码采用自定义非商业许可证 [MIT-NC](LICENSE)，商业使用须事先取得书面授权。此前按 MIT 授权的版本和内置的 [m1ddc](LICENSE-m1ddc.txt) 仍遵循 MIT 许可证。
