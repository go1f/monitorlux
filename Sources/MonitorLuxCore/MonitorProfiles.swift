import Foundation

/// 标准 VESA MCCS + 可选厂商扩展（如 Mstar 0x99）VCP 寄存器定义与安全护栏
public enum MonitorVCP {
    // 协议控制码
    public static let mstarPrefix99: UInt8 = 0x99
    public static let vcpVersion: UInt8 = 0xDF

    // 标准 VESA MCCS 寄存器（通用外接屏开箱即用）
    public static let brightness: UInt8 = 0x10          // 0-100
    public static let contrast: UInt8 = 0x12            // 0-100
    public static let colorTemp: UInt8 = 0x14           // 5=6500K/Warm, 6=7500K/Natural, 8=9300K/Cool
    public static let redGain: UInt8 = 0x16
    public static let greenGain: UInt8 = 0x18
    public static let blueGain: UInt8 = 0x1A
    public static let inputSourcePlain: UInt8 = 0x60    // MCCS: 0x0F DP1, 0x10 DP2/USB-C, 0x11 HDMI1, 0x12 HDMI2
    public static let volumePlain: UInt8 = 0x62         // 0-100
    public static let audioMutePlain: UInt8 = 0x8D      // MCCS: 1=unmute, 2=mute (部分固件 0=mute)
    public static let displayModePlain: UInt8 = 0xDC    // 标准显示模式
    public static let powerMode: UInt8 = 0xD6

    // Mstar 0x99 扩展寄存器（用于支持该协议的社区配置档，如 Titan Army P275MV MAX）
    public static let mstarPictureMode: UInt8 = 0x22
    public static let mstarGamma: UInt8 = 0x26
    public static let mstarHaloControl: UInt8 = 0x46
    public static let mstarLocalDimming: UInt8 = 0x47
    public static let mstarHDRMode: UInt8 = 0x4A
    public static let mstarInput99: UInt8 = 0x57
    public static let mstarFirmware: UInt8 = 0xFE

    public static let defaultForbiddenWriteCodes: Set<UInt8> = [0xF0]

    public static func isTableSelectorCode(_ code: UInt8) -> Bool {
        code <= 0x1E
    }

    /// 危险写入护栏：防止固件异常、意外断电或锁死 OSD 按键
    public static func validateWrite(code: UInt8, value: UInt16, profile: MonitorQuirkProfile) -> String? {
        let forbidden = defaultForbiddenWriteCodes.union(profile.ddc.parsedForbiddenCodes)
        if forbidden.contains(code) {
            return "Blocked unsafe VCP write to 0x\(String(format: "%02X", code)) for firmware safety"
        }
        if code == powerMode && (value == 3 || value == 5) {
            return "Blocked unsafe power-off write D6=\(value)"
        }
        if profile.usesMstar99Protocol {
            if code == mstarPictureMode && value == 0 {
                return "Mstar firmware forbids PictureMode=0"
            }
            if code == mstarLocalDimming && (value < 2 || value > 6) {
                return "Local Dimming accepts 2..6 only on Mstar99 displays"
            }
        }
        return nil
    }
}

// MARK: - Mstar99 高级调节枚举（仅当显示器命中 mstar99 协议配置档时在高级设置显现）

public enum MstarGamma: UInt16, CaseIterable, Identifiable, Sendable {
    case g18 = 2
    case g20 = 4
    case g22 = 6
    case g24 = 8
    case g26 = 10
    case sCurve = 12

    public var id: UInt16 { rawValue }
    public func localizedName(preferChinese: Bool) -> String {
        switch self {
        case .g18: return "1.8"
        case .g20: return "2.0"
        case .g22: return preferChinese ? "2.2 (标准)" : "2.2 (Standard)"
        case .g24: return "2.4"
        case .g26: return "2.6"
        case .sCurve: return "S-Curve"
        }
    }
}

public enum MstarHDRMode: UInt16, CaseIterable, Identifiable, Sendable {
    case off = 0
    case auto = 1
    case game = 2
    case movie = 3

    public var id: UInt16 { rawValue }
    public func localizedName(preferChinese: Bool) -> String {
        switch self {
        case .off: return preferChinese ? "关闭" : "Off"
        case .auto: return preferChinese ? "HDR 自动" : "HDR Auto"
        case .game: return preferChinese ? "HDR 电竞" : "HDR Game"
        case .movie: return preferChinese ? "HDR 电影" : "HDR Movie"
        }
    }
}

public enum MonitorInputSource: String, CaseIterable, Identifiable, Sendable {
    case auto = "auto"
    case dp = "dp"
    case usbc = "usbc"
    case hdmi1 = "hdmi1"
    case hdmi2 = "hdmi2"

    public var id: String { rawValue }
    public func localizedName(preferChinese: Bool) -> String {
        switch self {
        case .auto: return preferChinese ? "自动" : "Auto"
        case .dp: return "DisplayPort"
        case .usbc: return "USB-C"
        case .hdmi1: return "HDMI 1"
        case .hdmi2: return "HDMI 2"
        }
    }

    public var mstar99Value: UInt16 {
        switch self {
        case .auto: return 0
        case .dp: return 1
        case .usbc: return 3
        case .hdmi1: return 4
        case .hdmi2: return 5
        }
    }

    public var mccsValue: UInt16? {
        switch self {
        case .auto: return nil
        case .dp: return 0x0F
        case .usbc: return 0x10
        case .hdmi1: return 0x11
        case .hdmi2: return 0x12
        }
    }
}
