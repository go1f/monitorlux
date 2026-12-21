import Foundation
import LumaCore

let engine = LumaEngine()
let args = Array(CommandLine.arguments.dropFirst())

func printUsage() {
    print("""
    luma-cli — LumaBar 多品牌显示器特调命令行工具 (Titan Army P275MV MAX · AOC U27U2DP Ultra)

    用法:
      luma-cli status                    查看所有显示器、驱动档、HDR/尼特、ICC 与 Gamma 状态
      luma-cli brightness <0-100>        调节主外接屏亮度（HDR 走原生白点，SDR 走物理背光）
      luma-cli preset <id>               应用色彩模式（如 titan-mac / titan-srgb / titan-hdr / aoc-p3 / aoc-srgb / aoc-hdr）
      luma-cli hdr <on|off>              开关主外接屏 HDR
      luma-cli restore-gamma             还原纯净 1:1 Gamma 表
    """)
}

guard let cmd = args.first else {
    printUsage()
    exit(0)
}

let displays = engine.bridge.listDisplays(includeNits: true)
engine.ddcPool.refreshChannels(for: displays)
let externals = displays.filter { !$0.isBuiltIn }

switch cmd {
case "status":
    for d in displays {
        let nitsStr = d.currentNits.map { String(format: "%.1f nits", $0) } ?? "--"
        let ddcStr: String
        if d.isBuiltIn {
            ddcStr = "Apple 原生"
        } else {
            let ok = engine.ddcPool.channel(for: d.id)?.isAvailableFast ?? false
            ddcStr = ok ? "DDC 通道就绪" : "DDC 未就绪"
        }
        print("• \(d.friendlyName) [\(d.vendorProfile.displayTag)] (ID=\(d.id), Vendor=\(d.vendorID), Product=\(d.productID))")
        print("  HDR: \(d.isHDREnabled ? "开" : "关") | 原生亮度: \(d.currentNativeBrightness.map { String(format: "%.3f", $0) } ?? "--") | 参考白点: \(nitsStr) | \(ddcStr)")
        print("  ICC: \(d.currentProfileName) | Gamma 上限: \(String(format: "%.3f", d.gammaScaleMax))\(d.hasResidualGammaDimming ? " ⚠️ 残留压暗" : " ✓ 纯净")")
    }

case "brightness":
    guard args.count >= 2, let pct = Double(args[1]), let target = externals.first else {
        print("参数错误或未检测到外接显示器")
        exit(1)
    }
    let res = engine.setBrightness(for: target, slider: pct / 100.0, clearGammaIfNeeded: true)
    if res.mode == .hardwareDDC, let hw = res.hardwarePercent, let ch = engine.ddcPool.channel(for: target.id) {
        try? ch.writeSync(code: MonitorVCP.brightness, value: UInt16(hw), via99: ch.profile.usesTitan99Protocol, verify: true)
        print("\(target.friendlyName) 硬件背光已设置为 \(hw)%")
    } else {
        print("\(target.friendlyName) 原生 HDR 白点已设置为 \(Int(pct))%")
    }

case "preset":
    guard args.count >= 2, let target = externals.first else { exit(1) }
    let allPresets = ColorModePreset.presets(for: target.vendorProfile)
    guard let p = allPresets.first(where: { $0.id == args[1] || $0.shortTitle == args[1] }) else {
        print("可选模式: \(allPresets.map(\.id).joined(separator: ", "))")
        exit(1)
    }
    engine.applyPreset(p, on: target)
    print("已将 \(target.friendlyName) 切换至「\(p.fullTitle)」")

case "hdr":
    guard args.count >= 2, let target = externals.first else { exit(1) }
    let on = (args[1].lowercased() == "on" || args[1] == "1")
    engine.bridge.restoreCleanGamma()
    engine.bridge.setHDREnabled(displayID: target.id, enabled: on)
    print("已将 \(target.friendlyName) HDR 设为: \(on ? "开" : "关")")

case "restore-gamma":
    engine.bridge.restoreCleanGamma()
    print("已还原纯净 Gamma 表")

default:
    printUsage()
}
