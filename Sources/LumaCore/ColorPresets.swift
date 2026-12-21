import Foundation

/// 精简的三档一键色彩场景（自动适配泰坦 P275MV MAX、AOC U27U2DP Ultra 与通用屏）
public struct ColorModePreset: Identifiable, Equatable, Sendable {
    public let id: String
    public let shortTitle: String
    public let fullTitle: String
    public let description: String

    // macOS 联动
    public let macHDREnabled: Bool
    public let colorProfile: ColorProfileChoice
    public let suggestedSlider: Double?

    // 泰坦 P275MV MAX 专属私有硬件联动（非泰坦屏自动忽略）
    public let titanPictureMode: TitanPictureMode?
    public let titanLocalDimming: TitanLocalDimming?
    public let titanGamma: TitanGamma?
    public let titanHDRMode: TitanHDRMode?

    // AOC / 标准 MCCS 硬件联动（可选）
    public let mccsColorTemp: UInt16?

    /// 针对每款显示器精选 3 个最常用且彼此定位清晰的模式
    public static func presets(for profile: DisplayVendorProfile) -> [ColorModePreset] {
        switch profile {
        case .titanArmyP275MV:
            return [
                ColorModePreset(
                    id: "titan-mac",
                    shortTitle: "日常原彩",
                    fullTitle: "日常原彩（MacView + P3）",
                    description: "最接近 MacBook 屏幕观感，关闭分区光晕并解锁物理背光调暗",
                    macHDREnabled: false,
                    colorProfile: .displayP3,
                    suggestedSlider: 0.48,
                    titanPictureMode: .macViewCustom,
                    titanLocalDimming: .off,
                    titanGamma: .g22,
                    titanHDRMode: .off,
                    mccsColorTemp: 5
                ),
                ColorModePreset(
                    id: "titan-srgb",
                    shortTitle: "精准 sRGB",
                    fullTitle: "精准 sRGB 校色",
                    description: "色准 ΔE≈0.85，消除网页与文档过饱和，物理背光细腻调暗",
                    macHDREnabled: false,
                    colorProfile: .sRGB,
                    suggestedSlider: 0.48,
                    titanPictureMode: .sRGBCustom,
                    titanLocalDimming: .off,
                    titanGamma: .g22,
                    titanHDRMode: .off,
                    mccsColorTemp: 5
                ),
                ColorModePreset(
                    id: "titan-hdr",
                    shortTitle: "HDR",
                    fullTitle: "HDR 原生通透",
                    description: "2304 分区高动态范围 + Apple 原生白点调暗，选字框同步变暗不刺眼",
                    macHDREnabled: true,
                    colorProfile: .factory,
                    suggestedSlider: 0.62,
                    titanPictureMode: nil,
                    titanLocalDimming: .high,
                    titanGamma: nil,
                    titanHDRMode: .auto,
                    mccsColorTemp: nil
                )
            ]

        case .aocU27U2DP:
            return [
                ColorModePreset(
                    id: "aoc-p3",
                    shortTitle: "原彩 P3",
                    fullTitle: "Nano IPS Black · 原彩 P3",
                    description: "释放 98% DCI-P3 广色域与 2000:1 黑位，贴合 MacBook 色彩",
                    macHDREnabled: false,
                    colorProfile: .displayP3,
                    suggestedSlider: 0.55,
                    titanPictureMode: nil,
                    titanLocalDimming: nil,
                    titanGamma: nil,
                    titanHDRMode: nil,
                    mccsColorTemp: nil
                ),
                ColorModePreset(
                    id: "aoc-srgb",
                    shortTitle: "精准 sRGB",
                    fullTitle: "AOC 精准 sRGB",
                    description: "匹配标准 sRGB 色彩管理，适合文档阅读与前端/网页校色",
                    macHDREnabled: false,
                    colorProfile: .sRGB,
                    suggestedSlider: 0.55,
                    titanPictureMode: nil,
                    titanLocalDimming: nil,
                    titanGamma: nil,
                    titanHDRMode: nil,
                    mccsColorTemp: nil
                ),
                ColorModePreset(
                    id: "aoc-hdr",
                    shortTitle: "HDR400",
                    fullTitle: "DisplayHDR 400",
                    description: "开启 HDR400 并改用 Apple 原生白点调暗，无视硬件亮度锁定",
                    macHDREnabled: true,
                    colorProfile: .factory,
                    suggestedSlider: 0.65,
                    titanPictureMode: nil,
                    titanLocalDimming: nil,
                    titanGamma: nil,
                    titanHDRMode: nil,
                    mccsColorTemp: nil
                )
            ]

        case .genericExternal, .appleBuiltIn:
            return [
                ColorModePreset(
                    id: "gen-p3",
                    shortTitle: "Display P3",
                    fullTitle: "Display P3 原彩",
                    description: "关闭 HDR，使用 Display P3 色彩配置与物理背光调暗",
                    macHDREnabled: false,
                    colorProfile: .displayP3,
                    suggestedSlider: nil,
                    titanPictureMode: nil,
                    titanLocalDimming: nil,
                    titanGamma: nil,
                    titanHDRMode: nil,
                    mccsColorTemp: nil
                ),
                ColorModePreset(
                    id: "gen-srgb",
                    shortTitle: "sRGB",
                    fullTitle: "sRGB 标准",
                    description: "关闭 HDR，使用标准 sRGB 色彩配置",
                    macHDREnabled: false,
                    colorProfile: .sRGB,
                    suggestedSlider: nil,
                    titanPictureMode: nil,
                    titanLocalDimming: nil,
                    titanGamma: nil,
                    titanHDRMode: nil,
                    mccsColorTemp: nil
                ),
                ColorModePreset(
                    id: "gen-hdr",
                    shortTitle: "HDR",
                    fullTitle: "HDR 模式",
                    description: "开启系统 HDR 并采用 macOS 原生参考白点调暗",
                    macHDREnabled: true,
                    colorProfile: .factory,
                    suggestedSlider: 0.65,
                    titanPictureMode: nil,
                    titanLocalDimming: nil,
                    titanGamma: nil,
                    titanHDRMode: nil,
                    mccsColorTemp: nil
                )
            ]
        }
    }

    /// 根据当前显示器状态反推激活的三档预设 ID
    public static func matchActivePresetID(for display: DisplayInfo) -> String {
        let list = presets(for: display.vendorProfile)
        if display.isHDREnabled {
            return list.first(where: { $0.macHDREnabled })?.id ?? list.last?.id ?? ""
        }
        if display.currentProfileChoice == .sRGB {
            return list.first(where: { !$0.macHDREnabled && $0.colorProfile == .sRGB })?.id ?? list.first?.id ?? ""
        }
        return list.first(where: { !$0.macHDREnabled })?.id ?? ""
    }
}
