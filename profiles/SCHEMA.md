# Community Monitor Quirks Profiles (`profiles/*.json`)

MonitorLux works out of the box with **any** standard MCCS DDC/CI external monitor (Dell, LG, BenQ, ASUS, Samsung, Lenovo, HP, Apple, Xiaomi/Redmi, KTC, INNOCN, HKC, etc.).

For monitors with **custom scaler firmware** (MiniLED local dimming, Mstar/Novatek proprietary VCP prefixes, custom mute codes, or specific DDC pacing), MonitorLux loads hardware quirk profiles from JSON—no recompilation required.

## Load Order (Highest Priority First)

1. **User local overrides**: `~/.config/monitorlux/profiles/*.json`
2. **App bundle profiles**: `MonitorLux.app/Contents/Resources/Profiles/*.json`
3. **Built-in verified defaults**: Embedded in `MonitorLuxCore`

## Generate a Profile Skeleton in 10 Seconds

```bash
monitorlux doctor --export-profile ~/.config/monitorlux/profiles/my-monitor.json
```

This creates a sanitized JSON file pre-filled with your monitor's `vendorID`, `productID`, EDID `name`, and safe MCCS defaults. Edit it, test locally (`monitorlux profiles` and `monitorlux preset <id>`), and open a PR adding your file under `profiles/`!

## Field Reference

| Field | Type | Description |
| --- | --- | --- |
| `schema` | `Int` | Must be `1`. |
| `id` | `String` | Unique kebab-case identifier (e.g. `ktc-m27p20-pro`). |
| `displayName` | `String` | Friendly name shown in the menu bar & CLI. |
| `badge` / `badgeZh` | `String` | Short hardware tag shown in Settings → Advanced. |
| `vendor` | `String` | Manufacturer name. |
| `match.vendorIDs` | `[UInt32]` | EDID `CGDisplayVendorNumber` list (optional). |
| `match.productIDs` | `[UInt32]` | EDID `CGDisplayModelNumber` list (optional; paired with `vendorIDs` when both provided). |
| `match.nameContains` | `[String]` | Case-insensitive EDID name substrings. |
| `ddc.protocol` | `String` | `"standard-mccs"` (default) or `"mstar99"` (Mstar `0x99` dual-register prefix). |
| `ddc.minGapMs` | `Int` | Minimum milliseconds between I2C writes (`45` for standard MCCS, `105` for slower Mstar firmwares). |
| `ddc.replyDelayMs` | `Int` | Delay before reading DDC reply (`38`–`45` ms). |
| `ddc.retryWaitMs` | `Int` | Backoff delay on retry (`120`–`324` ms). |
| `ddc.muteValue` / `unmuteValue` | `UInt16` | VCP `0x8D` mute/unmute values (MCCS default `2`/`1`, Titan Mstar `0`/`1`). |
| `ddc.forbiddenWriteCodes` | `[String]` | Hex VCP codes blocked from writing for firmware safety (e.g. `["0xF0"]`). |
| `presets` | `[Preset]` | Up to 3 one-click color/HDR presets (`display-p3`, `srgb`, `factory`, `adobe-rgb`) with optional `vcpWrites`. |
