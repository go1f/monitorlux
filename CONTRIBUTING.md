# Contributing to MonitorLux

Thank you for helping make external monitor control on Apple Silicon Macs better for everyone!

The single highest-impact contribution you can make takes **less than 60 seconds** and requires **zero Swift code**: adding a verified JSON profile for your monitor to [`profiles/`](profiles/).

---

## Adding a Community Monitor Profile (No Code Required)

### 1. Generate a sanitized skeleton from your connected monitor

```bash
monitorlux doctor --export-profile ~/.config/monitorlux/profiles/brand-model.json
```

This writes a clean JSON file pre-populated with your monitor's `vendorID`, `productID`, and EDID name (no serial numbers or personal data).

### 2. Tune & test locally (hot-reloaded automatically)

MonitorLux loads `~/.config/monitorlux/profiles/*.json` with higher priority than built-in profiles, so you can test edits immediately:

```bash
# Confirm your profile is detected and matched
monitorlux profiles
monitorlux status --json

# Test brightness, volume, mute, presets, and input switching
monitorlux brightness 60
monitorlux volume mute
monitorlux volume unmute
monitorlux preset srgb
monitorlux preset native-p3
```

Refer to [`profiles/SCHEMA.md`](profiles/SCHEMA.md) for all supported fields (`protocol`, `minGapMs`, `muteValue`, `forbiddenWriteCodes`, `presets`, etc.).

### 3. Open a Pull Request

1. Copy your verified JSON into `profiles/<brand>-<model>.json` (lowercase kebab-case).
2. Run `swift test` — the test suite automatically validates every `profiles/*.json` file against the schema!
3. Add a row to the Supported Monitors table in [`README.md`](README.md) and [`README.zh-CN.md`](README.zh-CN.md).
4. Submit your PR mentioning your Mac chip, macOS version, connection type (USB-C / DP / HDMI), and monitor firmware version.

---

## Contributing Code

```bash
# Run the full test suite
swift test

# Build the release app & CLI locally
bash scripts/build-release.sh 2.0.0
```

### Guidelines

- Keep `MonitorLuxCore` strictly generic-first — never hardcode vendor/model branches in Swift when a JSON field in `MonitorQuirkProfile` can express it cleanly.
- Maintain zero third-party runtime dependencies and full compatibility with Xcode Command Line Tools (`swift build` / `swift test` without requiring full Xcode).
- Include unit tests in `Tests/MonitorLuxCoreTests/` for protocol, matching, or curve changes.
- Keep user-facing strings localized via `L10n.t("English", "中文")`.
