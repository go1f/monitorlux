<div align="center">

# MonitorLux

**专为 Apple Silicon Mac 打造的原生外接显示器控制工具：无损 HDR 白点控亮、硬件 DDC/CI、智能外屏音量接管、一键色彩/KVM 切换，内置面向 AI 与自动化的 JSON CLI 及开源显示器特调配置库。**

[English](README.md) · [简体中文](README.zh-CN.md)

[![macOS 14+ Apple Silicon](https://img.shields.io/badge/macOS-14%2B%20Apple%20Silicon-000000?logo=apple&logoColor=white)](https://github.com/go1f/monitorlux/releases)
[![Swift 5.9+](https://img.shields.io/badge/Swift-5.9%2B-F05138?logo=swift&logoColor=white)](Package.swift)
[![License: MIT](https://img.shields.io/badge/License-MIT-2ea44f.svg)](LICENSE)
[![Release](https://img.shields.io/github/v/release/go1f/monitorlux?color=2563eb)](https://github.com/go1f/monitorlux/releases/latest)
[![Homebrew](https://img.shields.io/badge/Homebrew-go1f%2Ftap%2Fmonitorlux-FBB040?logo=homebrew&logoColor=white)](#安装方式)

<br />

<img src="docs/assets/hero-zh.png" alt="MonitorLux macOS 原生深浅色菜单栏弹窗与顶部毛玻璃胶囊 HUD" width="760" />

</div>

---

## 为什么做 MonitorLux？

在 Apple Silicon Mac（M1 / M2 / M3 / M4 / M5）上接外接显示器时，常见痛点一直很割裂：

- 许多控屏软件在 **HDR 模式** 下靠软件压暗 Gamma 曲线强行降亮，导致画面发灰、暗部发白，甚至退出后还残留 Gamma 污染；
- 好用的 HDR 控亮、CLI 自动化、软 KVM 切输入源往往被锁在付费 Pro 版本里；
- 不少国产 MiniLED / 高刷 HDR 显示器采用非标固件（如 Mstar 私有前缀、非标静音码、HDR 下写入 `0x10` 破坏局部调光等），通用工具常常失灵或闪烁。

**MonitorLux** 采用 **MIT 协议完全开源免费**，纯原生 Swift + AppKit/SwiftUI 编写，**通用外接显示器开箱即用**，并在 AI 时代建立起两道真正不可替代的护城河：

1. **零 Gamma 污染的真 HDR 白点控亮 + 原生硬件 DDC/CI**
   - **HDR 模式**：直接调用 macOS 原生 HDR 参考白点（`nits`）平滑调光，**绝不叠加软件遮罩或篡改 Gamma 表**，保留完整高动态对比度。
   - **SDR 模式**：直连 Apple Silicon `IOAVService` 发送标准硬件 DDC/CI 指令，并内置防黑屏最低可见余度保护。
   - **纯净色彩护栏**：自动检测其它旧版控屏软件留下的残留软件压暗，一键（或通过 CLI）还原 1:1 纯净 Gamma 曲线。

2. **开放的社区显示器硬件特调库（`profiles/*.json`）**
   - 所有标准 MCCS 外接显示器（Dell、LG、华硕 ProArt、明基 BenQ、三星、联想、小米/红米、KTC、联合创新 INNOCN、HKC 等）默认即可开箱使用。
   - AI 时代人人都能 10 分钟 vibe 出一个基础亮度滑块，但没人想自己反编译显示器固件去查「为什么我的 MiniLED 静音值不是 2 而是 0」。MonitorLux 把踩过坑的硬件协议、时序与防雷护栏沉淀为可热加载的 JSON 社区配置库（`profiles/*.json` 与 `~/.config/monitorlux/profiles/*.json`），无需改 Swift 代码即可贡献新机型。

3. **面向 AI Agent 与极客自动化的 JSON CLI（`monitorlux`）**
   - 界面上的每一项能力都提供同名命令行接口与严格 `--json` 结构化输出。
   - 可无缝接入 **AI Agent**（Claude Code、Codex、Cursor、Antigravity）、**Raycast**、**Apple 快捷指令**、**Alfred**、**Hammerspoon** 或专注模式/日落定时脚本。

---

## 核心能力对比

| 特性 | **MonitorLux** | MonitorControl | BetterDisplay | Lunar |
| --- | :---: | :---: | :---: | :---: |
| **开源协议与价格** | **完全免费 · MIT** | 免费 · MIT | 基础免费（Pro 付费） | 付费 |
| **Apple Silicon 原生 `IOAVService` DDC/CI** | 支持 | 支持 | 支持 | 支持 |
| **真 HDR 原生白点（`nits`）调光** | **支持（零 Gamma 污染）** | 软件压暗 / 受限 | Pro 付费 | Pro 付费 |
| **残留软件压暗检测与一键 1:1 还原** | **支持** | 无 | 需手动 | 无 |
| **外屏播音自动接管音量键** *(切回耳机/内置扬声器自动归还)* | **支持** | 手动切换 | 支持 | Pro 付费 |
| **开源 JSON 社区硬件特调库** | **支持（热加载）** | 硬编码 | 闭源 | 闭源 |
| **内置可脚本化 `--json` CLI** | **免费内置** | 无 | Pro 付费 | Pro 付费 |
| **软 KVM 输入源切换（DP / USB-C / HDMI）** | **支持（界面 + CLI）** | 无 | Pro 付费 | Pro 付费 |
| **原生中英双语自动适配** | **内置** | 社区翻译 | 社区翻译 | 仅英文 |

---

## 安装方式

### Homebrew 一键安装（推荐）

支持 **直接 `brew install`（无需加 `--cask`）** 和 **`brew install --cask`** 两种写法，安装后自动同步配置图形应用与 `monitorlux` 命令行工具：

```bash
brew tap go1f/tap
# Homebrew 7+ 首次安装第三方 Tap 需先信任一次：
brew trust go1f/tap

# 方式一：直接安装 App + `monitorlux` CLI（不加 --cask 即可）
brew install go1f/tap/monitorlux

# 方式二：显式使用 --cask 安装（完全等价）
brew install --cask go1f/tap/monitorlux
```

如果只需要纯命令行版本（终端自动化、SSH、CI 或给 AI Agent 调用）：

```bash
brew install go1f/tap/monitorlux-cli
```

### 手动下载安装包

前往 [GitHub Releases](https://github.com/go1f/monitorlux/releases/latest) 下载 `MonitorLux-v*-arm64.zip`，解压后将 `MonitorLux.app` 拖入「应用程序」文件夹。

> **免高危权限的原生外屏音量（专为 macOS 27 优化）：** MonitorLux 内置开源轻量 CoreAudio 虚拟代理声卡（`MonitorLuxAudio.driver`）。在菜单栏弹窗或设置中点一下「启用」（或执行 `monitorlux audio-driver install`），即可让 macOS 原生解锁系统顶部音量胶囊档位条、控制中心声音滑条与 `F10/F11/F12`，**完全不需要开启 macOS 27 的「系统与 App 保护覆盖 / 控制整台 Mac」权限**。
>
> **首次启动说明（开源自签名版本）：** 本项目为免费开源项目，目前采用本地 Ad-Hoc 签名，未经付费 Apple Developer ID 公证。如首次打开遇到 macOS 安全拦截，在终端执行一次即可：
> ```bash
> xattr -cr /Applications/MonitorLux.app
> ```

---

## 界面与交互体验

- **苹果控制中心级原生美学 + 免权限原生音量**：自动跟随系统深浅色与中英文；内置轻量 CoreAudio 虚拟代理声卡，外接屏播音时直接解锁 macOS 原生顶部音量胶囊档位、控制中心滑条与 `F10–F12`（支持无损硬件 DDC 联动与全屏通用软件增益），切回耳机或本机扬声器自动静默停桥，退出应用自动还原系统音频。
- **一键色域与 HDR 切换**：弹窗内直接切换 `原彩 P3` / `sRGB` / `HDR`，切换过程中自动处理 HDR 握手与 Gamma 表清理。
- **多屏联动与防黑屏**：可选同步外接屏与 MacBook 内置屏亮度，最低档保留安全可见余度，防止误按黑屏。
- **零遥测、零联网、极低功耗**：纯本地事件驱动与并发合并队列（Coalesced DDC Worker），零后台轮询浪费。

<div align="center">
<img src="docs/assets/settings-zh.png" alt="MonitorLux macOS 原生设置窗口" width="490" />
</div>

---

## 命令行（CLI）与 AI 自动化

```bash
# 查看所有显示器状态、HDR 尼特值、DDC 就绪度、外屏音频接管与 Gamma 健康状态
monitorlux status --json

# 调节亮度（HDR 模式走原生参考白点，SDR 模式走硬件 DDC）
monitorlux brightness 65
monitorlux brightness 45 --display "ProArt"
monitorlux brightness 70 --all

# 硬件控制外接显示器音量与静音
monitorlux volume 50
monitorlux volume mute
monitorlux volume unmute

# 一键切换色彩预设与 HDR 开关
monitorlux preset srgb
monitorlux preset native-p3
monitorlux hdr on

# 软 KVM 切换视频输入源
monitorlux input usbc
monitorlux input dp
monitorlux input hdmi1

# 一键清除其它软件残留的 Gamma 压暗曲线
monitorlux restore-gamma

# 10 秒诊断并导出你当前显示器的社区 JSON 配置骨架
monitorlux doctor --export-profile ~/.config/monitorlux/profiles/my-monitor.json
```

---

## 支持的显示器与社区配置库

MonitorLux 坚持 **通用显示器优先（Generic-First）**：任何支持标准 DDC/CI 或 HDR 的外接显示器都会自动使用内置 `generic-external` 配置开箱工作。

同时，[`profiles/`](profiles/) 目录内置了社区验证的可选机型特调配置（泰坦军团与 AOC 仅作为社区特调示例存在）：

| 配置档 ID | 适配型号 | 协议与特调说明 | 配置文件 |
| --- | --- | --- | --- |
| `generic-external` | **所有标准 DDC/CI 与 HDR 外接显示器** *(默认内置)* | 标准 MCCS 协议、原生 HDR 白点、P3 / sRGB / HDR 预设 | 内置默认 |
| `titan-army-p275mv-max` | 泰坦军团 P275MV MAX *(MiniLED)* | Mstar `0x99` 双寄存器前缀、HDR 安全护栏、定制静音值、硬件伽马与 MiniLED HDR 风格 | [`profiles/titan-army-p275mv-max.json`](profiles/titan-army-p275mv-max.json) |
| `aoc-u27u2dp` | AOC U27U2DP Ultra | 标准 MCCS 优化时序与实测预设 | [`profiles/aoc-u27u2dp.json`](profiles/aoc-u27u2dp.json) |

### 60 秒为你的显示器提一个 PR

如果你的显示器（如 Dell、LG、KTC、INNOCN、HKC、红米、华硕、明基、三星等）有特殊的 DDC 寄存器或 MiniLED 固件 quirks：

1. 运行 `monitorlux doctor --export-profile ~/.config/monitorlux/profiles/your-model.json` 自动生成脱敏模板；
2. 调整参数后即可在本机即时生效（自动热加载用户目录）；
3. 提交 PR 将 JSON 放进 `profiles/`，帮助所有同型号 Mac 用户！详见 [`CONTRIBUTING.md`](CONTRIBUTING.md) 与 [`profiles/SCHEMA.md`](profiles/SCHEMA.md)。

---

## 从源码构建

需要 macOS 14+（Apple Silicon）与 Swift 5.9+（仅需 Xcode Command Line Tools，无需安装完整版 Xcode）：

```bash
git clone https://github.com/go1f/monitorlux.git
cd monitorlux

# 运行单元测试
swift test

# 打包 Release 版 MonitorLux.app、CLI 与发布压缩包
bash scripts/build-release.sh 2.0.0
```

## 开源协议

基于 [MIT License](LICENSE) 开源，完全免费，欢迎个人使用、二次开发与商业集成。
