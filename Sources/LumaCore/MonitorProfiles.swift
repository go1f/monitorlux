import Foundation

/// 外接显示器厂商与特调配置档
public enum DisplayVendorProfile: String, Codable, Sendable, Equatable {
    /// 泰坦军团 P275MV MAX / P275MV PLUS (QD-MiniLED, Mstar [99] 私有双寄存器协议)
    case titanArmyP275MV
    /// AOC U27U2DP Ultra / U27U2D (Nano IPS Black, DisplayHDR 400, 标准 MCCS 协议)
    case aocU27U2DP
    /// 其他通用 DDC/CI 外接显示器
    case genericExternal
    /// MacBook 内置 Retina 屏幕
    case appleBuiltIn

    public var displayTag: String {
        switch self {
        case .titanArmyP275MV: return "泰坦 MiniLED 特调"
        case .aocU27U2DP: return "AOC Nano IPS Black 特调"
        case .genericExternal: return "标准 DDC/CI"
        case .appleBuiltIn: return "内置显示屏"
        }
    }

    public var usesTitan99Protocol: Bool {
        self == .titanArmyP275MV
    }

    public static func detect(name: String, vendorID: UInt32, productID: UInt32, isBuiltIn: Bool) -> DisplayVendorProfile {
        if isBuiltIn { return .appleBuiltIn }
        let upper = name.uppercased()
        // 泰坦军团 P275MV MAX / PLUS: VendorID 12547 ("LHC") 或型号匹配
        if vendorID == 12547 || upper.contains("P275MV") || upper.contains("TITAN") {
            return .titanArmyP275MV
        }
        // AOC U27U2DP Ultra: EDID 实测名为 "U27U2D", VendorID 1507 (AOC), ProductID 9987
        if upper.contains("U27U2D") || upper.contains("U27U2DP") || (vendorID == 1507 && productID == 9987) || upper.contains("AOC") {
            return .aocU27U2DP
        }
        return .genericExternal
    }
}

/// 标准 MCCS + 泰坦军团私有 [99] VCP 寄存器定义
public enum MonitorVCP {
    // 协议控制码
    public static let titanPrefix99: UInt8 = 0x99
    public static let vcpVersion: UInt8 = 0xDF

    // 标准 MCCS（通用 + AOC + 泰坦读取）
    public static let brightness: UInt8 = 0x10          // 0-100
    public static let contrast: UInt8 = 0x12            // 0-100
    public static let colorTemp: UInt8 = 0x14           // 5=6500K/Warm, 6=7500K/Natural, 8=9300K/Cool, 11-13=User
    public static let redGain: UInt8 = 0x16
    public static let greenGain: UInt8 = 0x18
    public static let blueGain: UInt8 = 0x1A
    public static let inputSourcePlain: UInt8 = 0x60    // MCCS: 0x0F DP1, 0x10 DP2/USB-C, 0x11 HDMI1, 0x12 HDMI2
    public static let volumePlain: UInt8 = 0x62         // 0-100
    public static let audioMutePlain: UInt8 = 0x8D      // 1=声音, 2=静音 (泰坦: 1=声音, 0=静音)
    public static let displayModePlain: UInt8 = 0xDC    // AOC / MCCS 显示模式

    // 泰坦军团 P275MV MAX 私有 [99] 寄存器
    public static let titanPictureMode: UInt8 = 0x22    // 0x02 标准自定义, 0x12 MacView自定义, 0x16 sRGB自定义, 0x1A DCI-P3自定义
    public static let titanGamma: UInt8 = 0x26          // 2=1.8, 4=2.0, 6=2.2, 8=2.4, 10=2.6, 12=S-Curve
    public static let titanHaloControl: UInt8 = 0x46    // 0-100 (只写)
    public static let titanLocalDimming: UInt8 = 0x47   // 2=Off, 3=Low, 4=Smooth, 5=Medium, 6=High
    public static let titanHDRMode: UInt8 = 0x4A        // 0=Off, 1=Auto, 2=Game, 3=Movie
    public static let titanInput99: UInt8 = 0x57        // 0=Auto, 1=DP, 3=USB-C, 4=HDMI1, 5=HDMI2
    public static let titanUSBUpstream: UInt8 = 0x5F    // 0=USB-C, 1=USB-B
    public static let titanLowBlueLight: UInt8 = 0xD8   // 0-4
    public static let titanAdaptiveSync: UInt8 = 0xE2   // plain: 0/1
    public static let titanLEDEnable: UInt8 = 0x39      // plain: 0=开, 1=关
    public static let titanUsageMinutes: UInt8 = 0xF3   // plain
    public static let titanFirmware: UInt8 = 0xFE       // plain

    public static let forbiddenWriteCodes: Set<UInt8> = [0xF0]
    public static let titanPlainOnlyCodes: Set<UInt8> = [0x02, 0x39, 0x62, 0x8D, 0xE2, 0xCA, 0xDC, 0x04, 0x05, 0x06, 0x08, 0x0A, 0xB0]

    public static func isTableSelectorCode(_ code: UInt8) -> Bool {
        code <= 0x1E
    }

    /// 危险写入护栏（防止固件异常、黑屏断电、锁死按键）
    public static func validateWrite(code: UInt8, value: UInt16, profile: DisplayVendorProfile) -> String? {
        if forbiddenWriteCodes.contains(code) {
            return "出于安全保护，禁止写入寄存器 0x\(String(format: "%02X", code))"
        }
        if code == 0xD6 && (value == 3 || value == 5) {
            return "出于安全保护，禁止写入电源关闭值 D6=\(value)"
        }
        if profile.usesTitan99Protocol {
            if code == titanPictureMode && value == 0 {
                return "泰坦固件禁止写入 PictureMode=0"
            }
            if code == titanLocalDimming && (value < 2 || value > 6) {
                return "泰坦 Local Dimming 仅接受 2–6"
            }
        }
        return nil
    }
}

// MARK: - 语义化枚举

public enum TitanPictureMode: UInt16, CaseIterable, Identifiable, Sendable {
    case standardCustom = 0x02
    case movieCustom = 0x0A
    case eyeCareCustom = 0x10
    case macViewCustom = 0x12
    case sRGBCustom = 0x16
    case adobeRGBCustom = 0x18
    case dciP3Custom = 0x1A

    public var id: UInt16 { rawValue }
    public var displayName: String {
        switch self {
        case .standardCustom: return "标准 (原生广色域)"
        case .movieCustom: return "电影"
        case .eyeCareCustom: return "护眼"
        case .macViewCustom: return "MacView"
        case .sRGBCustom: return "sRGB"
        case .adobeRGBCustom: return "AdobeRGB"
        case .dciP3Custom: return "DCI-P3"
        }
    }
}

public enum TitanLocalDimming: UInt16, CaseIterable, Identifiable, Sendable {
    case off = 2
    case low = 3
    case smooth = 4
    case medium = 5
    case high = 6

    public var id: UInt16 { rawValue }
    public var displayName: String {
        switch self {
        case .off: return "关闭"
        case .low: return "低"
        case .smooth: return "平滑"
        case .medium: return "中"
        case .high: return "高"
        }
    }
}

public enum TitanGamma: UInt16, CaseIterable, Identifiable, Sendable {
    case g18 = 2
    case g20 = 4
    case g22 = 6
    case g24 = 8
    case g26 = 10
    case sCurve = 12

    public var id: UInt16 { rawValue }
    public var displayName: String {
        switch self {
        case .g18: return "1.8"
        case .g20: return "2.0"
        case .g22: return "2.2 (标准)"
        case .g24: return "2.4"
        case .g26: return "2.6"
        case .sCurve: return "S-Curve"
        }
    }
}

public enum TitanHDRMode: UInt16, CaseIterable, Identifiable, Sendable {
    case off = 0
    case auto = 1
    case game = 2
    case movie = 3

    public var id: UInt16 { rawValue }
    public var displayName: String {
        switch self {
        case .off: return "关闭"
        case .auto: return "HDR 自动"
        case .game: return "HDR 电竞"
        case .movie: return "HDR 电影"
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
    public var displayName: String {
        switch self {
        case .auto: return "自动"
        case .dp: return "DisplayPort"
        case .usbc: return "USB-C"
        case .hdmi1: return "HDMI 1"
        case .hdmi2: return "HDMI 2"
        }
    }

    public var titan99Value: UInt16 {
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
