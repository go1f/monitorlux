import Foundation
import CoreGraphics
import MonitorLuxCore

let appVersion = "2.1.3"
let engine = MonitorLuxEngine()
let rawArgs = Array(CommandLine.arguments.dropFirst())

func printUsage() {
    print("""
    monitorlux v\(appVersion) — Native Apple Silicon external monitor brightness, HDR, DDC/CI & KVM CLI

    Usage:
      monitorlux status [--json]                             Show all displays, profiles, HDR/nits, DDC & gamma status
      monitorlux brightness <0-100> [--display <q>] [--all]  Set brightness (native HDR white point or hardware DDC)
      monitorlux volume <0-100|mute|unmute> [--display <q>]  Control external monitor audio via hardware DDC/CI
      monitorlux contrast <0-100> [--display <q>]            Set external monitor hardware contrast
      monitorlux preset <id> [--display <q>]                 Switch color/HDR preset (e.g. native-p3, srgb, hdr)
      monitorlux hdr <on|off> [--display <q>]                Toggle macOS HDR cleanly with gamma restore
      monitorlux input <auto|dp|usbc|hdmi1|hdmi2> [--display <q>]
                                                             Switch video input source (soft KVM)
      monitorlux audio-driver <status|install|uninstall>     Manage zero-permission CoreAudio virtual volume driver
      monitorlux restore-gamma                               Reset ColorSync gamma tables to clean 1:1
      monitorlux profiles [--json]                           List built-in & user (~/.config/monitorlux/profiles) profiles
      monitorlux doctor [--json] [--export-profile <path>]   Diagnose DDC/HDR/audio & export a community profile JSON
      monitorlux --version                                   Print CLI version

    Options:
      --display <id|name>  Target a specific display by CGDirectDisplayID, profile ID, or name substring
      --all                Apply brightness across all connected displays (external + built-in)
      --json               Machine-readable JSON output for scripts, Raycast, Shortcuts, and AI agents
    """)
}

func flagValue(_ name: String, in args: [String]) -> String? {
    guard let idx = args.firstIndex(of: name), idx + 1 < args.count else { return nil }
    return args[idx + 1]
}

func hasFlag(_ name: String, in args: [String]) -> Bool {
    args.contains(name)
}

func positionalArgs(from args: [String]) -> [String] {
    var result: [String] = []
    var skipNext = false
    for arg in args {
        if skipNext {
            skipNext = false
            continue
        }
        if arg == "--display" || arg == "--export-profile" {
            skipNext = true
            continue
        }
        if arg.hasPrefix("--") { continue }
        result.append(arg)
    }
    return result
}

func printJSON<T: Encodable>(_ value: T) {
    let enc = JSONEncoder()
    enc.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
    if let data = try? enc.encode(value), let text = String(data: data, encoding: .utf8) {
        print(text)
    }
}

func resolveTargets(allDisplays: [DisplayInfo], selector: String?, includeAll: Bool) -> [DisplayInfo] {
    if includeAll { return allDisplays }
    let externals = allDisplays.filter { !$0.isBuiltIn }
    guard let q = selector?.trimmingCharacters(in: .whitespacesAndNewlines), !q.isEmpty else {
        return externals.first.map { [$0] } ?? (allDisplays.first.map { [$0] } ?? [])
    }
    if let numericID = UInt32(q), let exact = allDisplays.first(where: { $0.id == numericID }) {
        return [exact]
    }
    let lower = q.lowercased()
    if lower == "builtin" || lower == "internal" {
        return allDisplays.filter(\.isBuiltIn)
    }
    let matched = allDisplays.filter {
        $0.name.lowercased().contains(lower)
            || $0.friendlyName().lowercased().contains(lower)
            || $0.quirkProfile.id.lowercased().contains(lower)
    }
    return matched
}

struct StatusDisplayJSON: Encodable {
    let id: UInt32
    let name: String
    let friendlyName: String
    let isBuiltIn: Bool
    let vendorID: UInt32
    let productID: UInt32
    let profileID: String
    let profileBadge: String
    let protocolKind: String
    let supportsHDR: Bool
    let isHDREnabled: Bool
    let pipeline: String
    let nativeBrightness: Float?
    let nits: Double?
    let ddcReady: Bool
    let busKey: String
    let colorProfile: String
    let gammaScaleMax: Float
    let hasResidualGammaDimming: Bool
    let presets: [String]
}

struct StatusOutputJSON: Encodable {
    let version: String
    let activeExternalAudio: String?
    let virtualAudioDriverInstalled: Bool
    let virtualAudioDriverLoaded: Bool
    let virtualAudioDriverUpToDate: Bool
    let conflictingController: String?
    let displays: [StatusDisplayJSON]
}

struct ProfileSummaryJSON: Encodable {
    let id: String
    let displayName: String
    let vendor: String
    let badge: String
    let protocolKind: String
    let presets: [String]
}

guard let cmd = rawArgs.first else {
    printUsage()
    exit(0)
}

if cmd == "--version" || cmd == "-v" || cmd == "version" {
    print("monitorlux \(appVersion)")
    exit(0)
}
if cmd == "--help" || cmd == "-h" || cmd == "help" {
    printUsage()
    exit(0)
}

let rest = Array(rawArgs.dropFirst())
let asJSON = hasFlag("--json", in: rest)
let displaySelector = flagValue("--display", in: rest)
let applyAll = hasFlag("--all", in: rest)
let pos = positionalArgs(from: rest)

if cmd == "profiles" {
    let profiles = MonitorProfileRegistry.shared.allProfiles + [.genericExternal]
    if asJSON {
        let out = profiles.map {
            ProfileSummaryJSON(
                id: $0.id,
                displayName: $0.displayName,
                vendor: $0.vendor,
                badge: $0.badge,
                protocolKind: $0.ddc.`protocol`.rawValue,
                presets: $0.presets.map(\.id)
            )
        }
        printJSON(out)
    } else {
        print("Loaded MonitorLux profiles (user override dir: \(MonitorProfileRegistry.userProfilesDirectory.path)):")
        for p in profiles {
            print("• \(p.id) — \(p.displayName) [\(p.badge)] protocol=\(p.ddc.`protocol`.rawValue) presets=[\(p.presets.map(\.id).joined(separator: ", "))]")
        }
    }
    exit(0)
}

let displays = engine.bridge.listDisplays(includeNits: true)
engine.ddcPool.refreshChannels(for: displays)

func buildStatusOutput() -> StatusOutputJSON {
    let audio = AudioOutputDetector.currentDefaultOutput()
    let extAudio: String?
    if let audio, audio.isMonitorLuxVirtualDevice || audio.isExternalDisplayWithoutNativeVolume {
        extAudio = audio.name
    } else {
        extAudio = nil
    }
    let conflict = DisplayBridge.runningConflictingDisplayController()?.localizedName
    let items = displays.map { d -> StatusDisplayJSON in
        let ch = engine.ddcPool.channel(for: d.id)
        let pipe = engine.activePipeline(for: d)
        return StatusDisplayJSON(
            id: d.id,
            name: d.name,
            friendlyName: d.friendlyName(),
            isBuiltIn: d.isBuiltIn,
            vendorID: d.vendorID,
            productID: d.productID,
            profileID: d.quirkProfile.id,
            profileBadge: d.quirkProfile.badge,
            protocolKind: d.quirkProfile.ddc.`protocol`.rawValue,
            supportsHDR: d.supportsHDR,
            isHDREnabled: d.isHDREnabled,
            pipeline: pipe.rawValue,
            nativeBrightness: d.currentNativeBrightness,
            nits: d.currentNits,
            ddcReady: d.isBuiltIn ? false : (ch?.isAvailableFast ?? false),
            busKey: ch?.busKey ?? "",
            colorProfile: d.currentProfileName,
            gammaScaleMax: d.gammaScaleMax,
            hasResidualGammaDimming: d.hasResidualGammaDimming,
            presets: ColorModePreset.presets(for: d.quirkProfile).map(\.id)
        )
    }
    return StatusOutputJSON(
        version: appVersion,
        activeExternalAudio: extAudio,
        virtualAudioDriverInstalled: AudioProxyBridge.isDriverInstalled(),
        virtualAudioDriverLoaded: AudioProxyBridge.hasDriverProtocolSupport(),
        virtualAudioDriverUpToDate: AudioProxyBridge.isDriverUpToDate(),
        conflictingController: conflict,
        displays: items
    )
}

switch cmd {
case "status":
    let report = buildStatusOutput()
    if asJSON {
        printJSON(report)
    } else {
        for d in report.displays {
            let nitsStr = d.nits.map { String(format: "%.1f nits", $0) } ?? "--"
            let ddcStr = d.isBuiltIn ? "Apple Native" : (d.ddcReady ? "DDC Ready (\(d.busKey.isEmpty ? "bus" : d.busKey))" : "DDC Unavailable")
            print("• \(d.friendlyName) [\(d.profileID) · \(d.profileBadge)] (ID=\(d.id), Vendor=\(d.vendorID), Product=\(d.productID))")
            print("  HDR: \(d.isHDREnabled ? "On" : "Off") | Pipeline: \(d.pipeline) | White Point: \(nitsStr) | \(ddcStr)")
            print("  ICC: \(d.colorProfile) | Gamma Max: \(String(format: "%.3f", d.gammaScaleMax))\(d.hasResidualGammaDimming ? " [!] residual dimming" : " (clean)")")
        }
        if let audio = report.activeExternalAudio {
            print("External audio active: \(audio)")
        }
        let drvStr = report.virtualAudioDriverLoaded
            ? "Loaded (native macOS volume HUD & F10-F12 unlocked)"
            : (report.virtualAudioDriverInstalled ? "Installed (restart coreaudiod)" : "Not installed")
        print("Virtual audio driver: \(drvStr)")
    }

case "brightness":
    guard let raw = pos.first, let pct = Double(raw) else {
        fputs("Usage: monitorlux brightness <0-100> [--display <id|name>] [--all]\n", stderr)
        exit(1)
    }
    let targets = resolveTargets(allDisplays: displays, selector: displaySelector, includeAll: applyAll)
    guard !targets.isEmpty else {
        fputs("No matching display found.\n", stderr)
        exit(1)
    }
    let slider = max(0.0, min(1.0, pct / 100.0))
    for target in targets {
        let res = engine.setBrightness(for: target, slider: slider, clearGammaIfNeeded: true)
        if res.mode == .hardwareDDC, let hw = res.hardwarePercent, let ch = engine.ddcPool.channel(for: target.id) {
            try? ch.writeSync(code: MonitorVCP.brightness, value: UInt16(hw), via99: ch.profile.usesMstar99Protocol, verify: true)
            if res.lutScale < 0.99 {
                print("\(target.friendlyName()): hardware DDC brightness 0% + deep-dim LUT \(Int((res.lutScale * 100).rounded()))%")
            } else {
                print("\(target.friendlyName()): hardware DDC brightness set to \(hw)%")
            }
        } else if res.mode == .builtInSafeNative {
            print("\(target.friendlyName()): built-in safe brightness set to \(Int(pct.rounded()))%")
        } else {
            print("\(target.friendlyName()): native HDR reference white set to \(Int(pct.rounded()))%")
        }
    }

case "volume":
    guard let raw = pos.first else {
        fputs("Usage: monitorlux volume <0-100|mute|unmute> [--display <id|name>]\n", stderr)
        exit(1)
    }
    let targets = resolveTargets(allDisplays: displays, selector: displaySelector, includeAll: false).filter { !$0.isBuiltIn }
    guard let target = targets.first, let ch = engine.ddcPool.channel(for: target.id), ch.isAvailableFast else {
        fputs("No DDC-capable external display found.\n", stderr)
        exit(1)
    }
    let lower = raw.lowercased()
    if lower == "mute" {
        try? ch.writeSync(code: MonitorVCP.audioMutePlain, value: ch.profile.ddc.muteValue, via99: false, verify: false)
        print("\(target.friendlyName()): muted via DDC")
    } else if lower == "unmute" {
        try? ch.writeSync(code: MonitorVCP.audioMutePlain, value: ch.profile.ddc.unmuteValue, via99: false, verify: false)
        print("\(target.friendlyName()): unmuted via DDC")
    } else if let vol = Int(lower) {
        let clamped = max(0, min(100, vol))
        try? ch.writeSync(code: MonitorVCP.volumePlain, value: UInt16(clamped), via99: false, verify: false)
        print("\(target.friendlyName()): DDC volume set to \(clamped)%")
    } else {
        fputs("Invalid volume argument: \(raw)\n", stderr)
        exit(1)
    }

case "contrast":
    guard let raw = pos.first, let val = Int(raw) else {
        fputs("Usage: monitorlux contrast <0-100> [--display <id|name>]\n", stderr)
        exit(1)
    }
    let targets = resolveTargets(allDisplays: displays, selector: displaySelector, includeAll: false).filter { !$0.isBuiltIn }
    guard let target = targets.first, let ch = engine.ddcPool.channel(for: target.id), ch.isAvailableFast else {
        fputs("No DDC-capable external display found.\n", stderr)
        exit(1)
    }
    let clamped = max(0, min(100, val))
    try? ch.writeSync(code: MonitorVCP.contrast, value: UInt16(clamped), via99: ch.profile.usesMstar99Protocol, verify: false)
    print("\(target.friendlyName()): hardware contrast set to \(clamped)")

case "input":
    guard let raw = pos.first?.lowercased(), let source = MonitorInputSource(rawValue: raw) else {
        fputs("Usage: monitorlux input <auto|dp|usbc|hdmi1|hdmi2> [--display <id|name>]\n", stderr)
        exit(1)
    }
    let targets = resolveTargets(allDisplays: displays, selector: displaySelector, includeAll: false).filter { !$0.isBuiltIn }
    guard let target = targets.first else {
        fputs("No external display found.\n", stderr)
        exit(1)
    }
    engine.setInputSource(source, for: target.id, sync: true)
    print("\(target.friendlyName()): switched input to \(source.localizedName(preferChinese: false))")

case "preset":
    guard let wanted = pos.first else {
        fputs("Usage: monitorlux preset <id> [--display <id|name>]\n", stderr)
        exit(1)
    }
    let targets = resolveTargets(allDisplays: displays, selector: displaySelector, includeAll: false).filter { !$0.isBuiltIn }
    guard let target = targets.first else {
        fputs("No external display found.\n", stderr)
        exit(1)
    }
    let allPresets = ColorModePreset.presets(for: target.quirkProfile)
    guard let match = allPresets.first(where: {
        $0.id.lowercased() == wanted.lowercased()
            || $0.shortTitle.lowercased() == wanted.lowercased()
            || ($0.shortTitleZh?.lowercased() == wanted.lowercased())
    }) else {
        fputs("Unknown preset '\(wanted)'. Available: \(allPresets.map(\.id).joined(separator: ", "))\n", stderr)
        exit(1)
    }
    engine.applyPreset(match, on: target)
    print("\(target.friendlyName()): applied preset '\(match.fullTitle)'")

case "hdr":
    guard let raw = pos.first?.lowercased() else {
        fputs("Usage: monitorlux hdr <on|off> [--display <id|name>]\n", stderr)
        exit(1)
    }
    let targets = resolveTargets(allDisplays: displays, selector: displaySelector, includeAll: false).filter { !$0.isBuiltIn }
    guard let target = targets.first else {
        fputs("No external display found.\n", stderr)
        exit(1)
    }
    let on = (raw == "on" || raw == "1" || raw == "true")
    engine.bridge.restoreCleanGamma()
    engine.bridge.setHDREnabled(displayID: target.id, enabled: on)
    print("\(target.friendlyName()): HDR \(on ? "enabled" : "disabled")")

case "audio-driver":
    let sub = pos.first?.lowercased() ?? "status"
    switch sub {
    case "status":
        let installed = AudioProxyBridge.isDriverInstalled()
        let loaded = AudioProxyBridge.isDriverLoaded()
        let hasProtocol = AudioProxyBridge.hasDriverProtocolSupport()
        let upToDate = AudioProxyBridge.isDriverUpToDate()
        let installedVer = AudioProxyBridge.installedDriverBundleVersion().map { "build \($0)" } ?? "unknown"
        let bundledVer = AudioProxyBridge.bundledDriverBundleVersion().map { "build \($0)" } ?? "unknown"
        let bundled = AudioProxyBridge.bundledDriverURL()?.path ?? "not found"
        print("MonitorLuxAudio.driver installed: \(installed ? "yes" : "no") (\(installedVer), \(AudioProxyBridge.driverInstallPath))")
        print("CoreAudio HAL driver loaded:      \(loaded ? "yes" : "no") (MLXP zero-mic pull: \(hasProtocol ? "yes" : "no"), up-to-date: \(upToDate ? "yes" : "no"))")
        print("Bundled driver version/source:    \(bundledVer) (\(bundled))")
    case "install":
        do {
            try AudioDriverInstaller.installWithAdminPrompt()
            print("Installed MonitorLuxAudio.driver and restarted coreaudiod.")
        } catch {
            fputs("Install failed: \(error.localizedDescription)\n", stderr)
            if let src = AudioProxyBridge.bundledDriverURL() {
                fputs("Manual command:\n  sudo bash -c \"\(AudioDriverInstaller.installShellCommand(sourceURL: src))\"\n", stderr)
            }
            exit(1)
        }
    case "uninstall":
        do {
            try AudioDriverInstaller.uninstallWithAdminPrompt()
            print("Uninstalled MonitorLuxAudio.driver and restarted coreaudiod.")
        } catch {
            fputs("Uninstall failed: \(error.localizedDescription)\n", stderr)
            fputs("Manual command:\n  sudo bash -c \"\(AudioDriverInstaller.uninstallShellCommand())\"\n", stderr)
            exit(1)
        }
    default:
        fputs("Usage: monitorlux audio-driver <status|install|uninstall>\n", stderr)
        exit(1)
    }

case "restore-gamma":
    engine.bridge.restoreCleanGamma()
    print("Restored clean 1:1 ColorSync gamma tables.")

case "doctor":
    let report = buildStatusOutput()
    if let exportPath = flagValue("--export-profile", in: rest) {
        let targets = resolveTargets(allDisplays: displays, selector: displaySelector, includeAll: false).filter { !$0.isBuiltIn }
        guard let target = targets.first else {
            fputs("No external display connected to export profile from.\n", stderr)
            exit(1)
        }
        let data = MonitorProfileRegistry.exportProfileTemplate(for: target)
        let url = URL(fileURLWithPath: (exportPath as NSString).expandingTildeInPath)
        do {
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try data.write(to: url, options: .atomic)
            print("Exported sanitized monitor profile template for '\(target.name)' to: \(url.path)")
            print("Edit timing/VCP presets, test via `monitorlux profiles`, and open a PR to go1f/monitorlux/profiles/!")
        } catch {
            fputs("Failed to write profile template: \(error.localizedDescription)\n", stderr)
            exit(1)
        }
        exit(0)
    }

    if asJSON {
        printJSON(report)
    } else {
        print("MonitorLux Doctor v\(appVersion)")
        print("User profiles dir: \(MonitorProfileRegistry.userProfilesDirectory.path)")
        print("Loaded profiles:   \(MonitorProfileRegistry.shared.allProfiles.map(\.id).joined(separator: ", "))")
        if let conflict = report.conflictingController {
            print("[!] Conflicting display controller running: \(conflict)")
        } else {
            print("[OK] No conflicting legacy controller detected")
        }
        for d in report.displays {
            let status = d.isBuiltIn ? "Built-in" : (d.ddcReady ? "DDC OK (\(d.busKey))" : "DDC unavailable (fallback to native/HDR)")
            print("• \(d.friendlyName) [id=\(d.id) vendor=\(d.vendorID) product=\(d.productID) profile=\(d.profileID)]")
            print("  \(status) | HDR=\(d.isHDREnabled ? "On" : "Off") (supported=\(d.supportsHDR)) | Gamma=\(String(format: "%.3f", d.gammaScaleMax))")
        }
        print("\nTip: Run `monitorlux doctor --export-profile ~/.config/monitorlux/profiles/my-monitor.json` to contribute a profile PR.")
    }

default:
    printUsage()
    exit(1)
}
