import Foundation

/// 一键色彩与 HDR 场景预设（由 MonitorQuirkProfile JSON 数据驱动，兼容任意通用与社区特调屏）
public struct ColorModePreset: Identifiable, Equatable, Sendable {
    public let id: String
    public let shortTitle: String
    public let shortTitleZh: String?
    public let fullTitle: String
    public let fullTitleZh: String?
    public let description: String
    public let descriptionZh: String?
    public let macHDREnabled: Bool
    public let colorProfile: ColorProfileChoice
    public let suggestedSlider: Double?
    public let vcpWrites: [VCPWriteStep]

    public init(from def: MonitorQuirkProfile.PresetDefinition) {
        self.id = def.id
        self.shortTitle = def.shortTitle
        self.shortTitleZh = def.shortTitleZh
        self.fullTitle = def.fullTitle
        self.fullTitleZh = def.fullTitleZh
        self.description = def.description
        self.descriptionZh = def.descriptionZh
        self.macHDREnabled = def.macHDREnabled
        self.colorProfile = def.colorProfile
        self.suggestedSlider = def.suggestedSlider
        self.vcpWrites = def.vcpWrites
    }

    public func localizedShortTitle(preferChinese: Bool) -> String {
        if preferChinese, let zh = shortTitleZh, !zh.isEmpty { return zh }
        return shortTitle
    }

    public func localizedFullTitle(preferChinese: Bool) -> String {
        if preferChinese, let zh = fullTitleZh, !zh.isEmpty { return zh }
        return fullTitle
    }

    public func localizedDescription(preferChinese: Bool) -> String {
        if preferChinese, let zh = descriptionZh, !zh.isEmpty { return zh }
        return description
    }

    /// 获取该显示器配置档下的全部色彩预设（若配置未定义则自动回退通用 3 档 P3 / sRGB / HDR）
    public static func presets(for profile: MonitorQuirkProfile) -> [ColorModePreset] {
        let defs = profile.presets.isEmpty ? MonitorQuirkProfile.genericExternal.presets : profile.presets
        return defs.map(ColorModePreset.init(from:))
    }

    /// 根据当前显示器 HDR 与 ICC 状态反推激活预设 ID
    public static func matchActivePresetID(for display: DisplayInfo) -> String {
        let list = presets(for: display.quirkProfile)
        if display.isHDREnabled {
            return list.first(where: { $0.macHDREnabled })?.id ?? list.last?.id ?? ""
        }
        if display.currentProfileChoice == .sRGB {
            return list.first(where: { !$0.macHDREnabled && $0.colorProfile == .sRGB })?.id ?? list.first?.id ?? ""
        }
        return list.first(where: { !$0.macHDREnabled })?.id ?? ""
    }
}
