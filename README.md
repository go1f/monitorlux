<div align="center">

# MonitorLux

**Native Apple Silicon macOS external monitor brightness, HDR white-point, volume, ColorSync & KVM control — with an AI-ready JSON CLI and an open Community Monitor Quirks Registry.**

[English](README.md) · [简体中文](README.zh-CN.md)

[![macOS 14+ Apple Silicon](https://img.shields.io/badge/macOS-14%2B%20Apple%20Silicon-000000?logo=apple&logoColor=white)](https://github.com/go1f/monitorlux/releases)
[![Swift 5.9+](https://img.shields.io/badge/Swift-5.9%2B-F05138?logo=swift&logoColor=white)](Package.swift)
[![License: MIT](https://img.shields.io/badge/License-MIT-2ea44f.svg)](LICENSE)
[![Release](https://img.shields.io/github/v/release/go1f/monitorlux?color=2563eb)](https://github.com/go1f/monitorlux/releases/latest)
[![Homebrew](https://img.shields.io/badge/Homebrew-go1f%2Ftap%2Fmonitorlux-FBB040?logo=homebrew&logoColor=white)](#installation)

<br />

<img src="docs/assets/hero-en.png" alt="MonitorLux native macOS menu bar popover in dark and light mode with floating HDR brightness and volume pill HUDs" width="760" />

</div>

---

## Why MonitorLux?

Most macOS monitor utilities either **break HDR** by stacking fake software gamma dimming on top of your display (leaving gray, washed-out blacks), **paywall** basic HDR/CLI features, or choke on quirky MiniLED / high-refresh monitors with non-standard DDC/CI firmware.

**MonitorLux** is a lightweight, 100% free & MIT-licensed Swift + AppKit/SwiftUI utility built specifically for **Apple Silicon Macs (M1 / M2 / M3 / M4 / M5+)** and **any generic external monitor** — with two unique edges designed for modern and AI-assisted workflows:

1. **Zero-Gamma-Pollution True HDR & Hardware DDC/CI**
   - In **HDR mode**, MonitorLux adjusts macOS's native HDR reference white-point (`nits`) cleanly — zero software overlay, zero color shift, zero washed-out dark scenes.
   - In **SDR mode**, it drives real hardware backlight over Apple Silicon `IOAVService` DDC/CI (`VCP 0x10`) with a configurable anti-blackout floor so your screen never goes pitch black by accident.
   - Detects & cleans residual software gamma dimming left behind by legacy monitor tools (`Reset Gamma to 1:1` / `monitorlux restore-gamma`).

2. **Open Community Monitor Quirks Registry (`profiles/*.json`)**
   - Works out of the box with **every standard MCCS DDC/CI monitor** (Dell, LG, ASUS ProArt, BenQ, Samsung, Lenovo, HP, Xiaomi/Redmi, KTC, INNOCN, HKC, etc.).
   - Anyone can vibe-code a basic DDC slider in 10 minutes — the hard part is **real hardware quirks** (MiniLED local dimming locks, Mstar/Novatek proprietary prefixes, non-standard mute codes, unsafe VCP registers). MonitorLux turns verified hardware knowledge into hot-reloadable JSON profiles in `profiles/` and `~/.config/monitorlux/profiles/` — no Swift compilation needed.

3. **AI-Ready & Automation-Native JSON CLI (`monitorlux`)**
   - Every display control is exposed via a fast, zero-dependency `arm64` CLI with strict `--json` output and deterministic exit codes.
   - Plug directly into **AI coding agents** (Claude Code, Codex, Cursor, Antigravity), **Raycast**, **Apple Shortcuts**, **Alfred**, **Hammerspoon**, or macOS Focus Mode / sunset scripts.

---

## Feature Comparison

| Feature | **MonitorLux** | MonitorControl | BetterDisplay | Lunar |
| --- | :---: | :---: | :---: | :---: |
| **License & Price** | **Free · MIT** | Free · MIT | Freemium (Pro paid) | Paid |
| **Native Apple Silicon `IOAVService` DDC/CI** | Yes | Yes | Yes | Yes |
| **Native HDR Reference White-Point (`nits`)** | **Yes (Zero Gamma)** | Software / Limited | Pro | Pro |
| **Zero-Gamma-Pollution Guard & 1-Click Reset** | **Yes** | No | Manual | No |
| **Smart External Audio Key Takeover** *(auto-yields to AirPods/MacBook)* | **Yes** | Manual toggle | Yes | Pro |
| **Open JSON Monitor Quirks Registry** | **Yes (`profiles/*.json`)** | Hardcoded | Closed | Closed |
| **Scriptable `--json` CLI Included** | **Yes (Free)** | No | Pro CLI | Pro CLI |
| **Soft KVM Input Switching (`DP` / `USB-C` / `HDMI`)** | **Yes (GUI + CLI)** | No | Pro | Pro |
| **Bilingual Auto-Localized UI (`EN` / `简体中文`)** | **Yes** | Community | Community | English |

---

## Installation

### Homebrew (Recommended)

MonitorLux installs cleanly **both with and without `--cask`** — and automatically links the `monitorlux` CLI into your `PATH`:

```bash
brew tap go1f/tap
# On Homebrew 7+, trust the tap once:
brew trust go1f/tap

# Install MonitorLux.app + `monitorlux` CLI (no --cask flag required)
brew install go1f/tap/monitorlux

# Or explicitly as a Cask (identical result)
brew install --cask go1f/tap/monitorlux
```

Need **CLI-only** (headless scripts, SSH, CI, or pure terminal workflows)?

```bash
brew install go1f/tap/monitorlux-cli
```

### Direct Download

Grab the latest universal-ready Apple Silicon `.zip` from [GitHub Releases](https://github.com/go1f/monitorlux/releases/latest), unzip, and drag `MonitorLux.app` into `/Applications`.

> **Zero-Accessibility Native Volume (macOS 27 Friendly):** MonitorLux ships with an optional open-source CoreAudio virtual audio driver (`MonitorLuxAudio.driver`). Click **Enable** in the menu bar popover (or run `monitorlux audio-driver install`) to unlock native macOS Control Center sliders, the native volume pill HUD, and `F10/F11/F12` keys **without** granting macOS 27's scary *System & App Protection Override* (Accessibility) permission.
>
> **Note on Ad-Hoc Signing (Open Source Build):** MonitorLux is currently ad-hoc signed without a paid Apple Developer ID certificate. If macOS Gatekeeper warns on first launch, run:
> ```bash
> xattr -cr /Applications/MonitorLux.app
> ```

---

## Key Capabilities

- **Apple Control Center Aesthetics**: Crisp light & dark menu bar popover with real-time `nits` / `%` readout, smooth brightness slider, and 1-click ColorSync + HDR preset switcher (`P3` / `sRGB` / `HDR`).
- **Native Frosted Pill HUD**: Clean top-center macOS capsule HUD for brightness, external volume, mute, and HDR mode handshake — never steals keyboard focus.
- **Zero-Permission Native External Volume (CoreAudio HAL Proxy)**: Ships with a tiny lock-free `MonitorLuxAudio.driver` plug-in that makes macOS natively unlock Control Center sliders, the native top-pill volume HUD, and `F10`/`F11`/`F12` — **without** requiring Accessibility / System & App Protection Override. Supports both bit-perfect hardware DDC volume sync and universal software gain, and automatically yields to AirPods or built-in speakers.
- **Multi-Display Brightness Sync + Anti-Blackout Floor**: Optionally syncs MacBook and external display brightness with a safe minimum visible floor.
- **Zero Telemetry & Tiny Footprint**: Pure Swift, zero third-party runtime dependencies, zero network calls, zero background polling waste (event-driven coalesced DDC queue).

<div align="center">
<img src="docs/assets/settings-en.png" alt="MonitorLux native macOS Settings window" width="490" />
</div>

---

## CLI & AI-Era Automation

Whether you are wiring up an AI agent tool, a Raycast script, or an automated evening workflow, `monitorlux` gives you complete, machine-readable hardware display control:

```bash
# Inspect all displays, HDR/nits, DDC readiness, active audio & gamma state
monitorlux status --json

# Adjust brightness (HDR native nits or SDR hardware DDC)
monitorlux brightness 65
monitorlux brightness 45 --display "ProArt"
monitorlux brightness 70 --all

# Control external monitor audio via hardware DDC/CI
monitorlux volume 50
monitorlux volume mute
monitorlux volume unmute

# Switch ColorSync + HDR presets & toggle HDR cleanly
monitorlux preset srgb
monitorlux preset native-p3
monitorlux hdr on

# Soft KVM video input switching
monitorlux input usbc
monitorlux input dp
monitorlux input hdmi1

# Clean up residual gamma dimming from other tools
monitorlux restore-gamma

# Diagnose hardware & generate a Community Quirk Profile JSON in 10 seconds
monitorlux doctor --export-profile ~/.config/monitorlux/profiles/my-monitor.json
```

<details>
<summary><strong>Sample <code>monitorlux status --json</code> output</strong></summary>

```json
{
  "activeExternalAudio" : "P275MV MAX",
  "conflictingController" : null,
  "displays" : [
    {
      "busKey" : "dispext0",
      "colorProfile" : "Display P3",
      "ddcReady" : true,
      "friendlyName" : "Titan Army P275MV MAX",
      "gammaScaleMax" : 1,
      "hasResidualGammaDimming" : false,
      "id" : 2,
      "isBuiltIn" : false,
      "isHDREnabled" : true,
      "name" : "P275MV MAX",
      "nativeBrightness" : 0.42,
      "nits" : 165.4,
      "pipeline" : "nativeHDRReference",
      "presets" : [
        "native-p3",
        "srgb",
        "hdr"
      ],
      "productID" : 37090,
      "profileBadge" : "QD-MiniLED · Mstar99",
      "profileID" : "titan-army-p275mv-max",
      "protocolKind" : "mstar99",
      "supportsHDR" : true,
      "vendorID" : 12547
    }
  ],
  "version" : "2.0.0"
}
```

</details>

---

## Supported Monitors & Community Quirks Registry

MonitorLux is **generic-first**: every standard DDC/CI & HDR monitor works automatically via `generic-external` with zero setup.

Optional community profiles in [`profiles/`](profiles/) add tuned timing, custom mute values, MiniLED/Mstar protocol support, and firmware safety guards for specific monitors:

| Profile ID | Monitor | Protocol & Highlights | File |
| --- | --- | --- | --- |
| `generic-external` | **All standard DDC/CI & HDR monitors** *(built-in default)* | Standard MCCS, native HDR white-point, P3 / sRGB / HDR presets | Built-in |
| `titan-army-p275mv-max` | Titan Army P275MV MAX *(MiniLED)* | Mstar `0x99` dual-register protocol, HDR `0x10` guard, custom mute (`0`/`1`), hardware gamma & MiniLED HDR styles | [`profiles/titan-army-p275mv-max.json`](profiles/titan-army-p275mv-max.json) |
| `aoc-u27u2dp` | AOC U27U2DP Ultra | Standard MCCS with tuned timing & verified VCP presets | [`profiles/aoc-u27u2dp.json`](profiles/aoc-u27u2dp.json) |

### Add Your Monitor in 60 Seconds

Have a Dell, LG, KTC, INNOCN, HKC, Xiaomi/Redmi, ASUS, BenQ, or Samsung monitor with DDC/HDR quirks?

```bash
monitorlux doctor --export-profile ~/.config/monitorlux/profiles/my-monitor.json
```

Test it live (MonitorLux hot-loads `~/.config/monitorlux/profiles/*.json` automatically), then open a Pull Request adding your JSON under `profiles/`. See [`CONTRIBUTING.md`](CONTRIBUTING.md) and [`profiles/SCHEMA.md`](profiles/SCHEMA.md).

---

## Build from Source

Requires macOS 14+ on Apple Silicon and Swift 5.9+ (Xcode Command Line Tools is sufficient — full Xcode is not required):

```bash
git clone https://github.com/go1f/monitorlux.git
cd monitorlux

# Run unit tests
swift test

# Build release MonitorLux.app + monitorlux CLI + release archives
bash scripts/build-release.sh 2.0.0
```

## License

Released under the [MIT License](LICENSE). Free for personal, commercial, and open-source use.
