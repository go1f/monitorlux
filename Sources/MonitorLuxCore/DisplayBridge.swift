import Foundation
import AppKit
import CoreGraphics
import ColorSync
import IOKit

/// ColorSync ICC 色彩配置文件选项
public enum ColorProfileChoice: String, CaseIterable, Identifiable, Codable, Sendable {
    case factory = "factory"
    case displayP3 = "display-p3"
    case sRGB = "srgb"
    case adobeRGB = "adobe-rgb"

    public var id: String { rawValue }
    public func localizedName(preferChinese: Bool) -> String {
        switch self {
        case .factory: return preferChinese ? "出厂默认" : "Factory Default"
        case .displayP3: return "Display P3"
        case .sRGB: return "sRGB"
        case .adobeRGB: return "Adobe RGB"
        }
    }

    public var systemICCPath: String? {
        switch self {
        case .factory: return nil
        case .displayP3: return "/System/Library/ColorSync/Profiles/Display P3.icc"
        case .sRGB: return "/System/Library/ColorSync/Profiles/sRGB Profile.icc"
        case .adobeRGB: return "/System/Library/ColorSync/Profiles/AdobeRGB1998.icc"
        }
    }
}

/// 在线显示器完整信息快照
public struct DisplayInfo: Identifiable, Equatable, Sendable {
    public let id: CGDirectDisplayID
    public let name: String
    public let vendorID: UInt32
    public let productID: UInt32
    public let isBuiltIn: Bool
    public let quirkProfile: MonitorQuirkProfile
    public let supportsHDR: Bool
    public let isHDREnabled: Bool
    public let canUseNativeBrightness: Bool
    public let currentNativeBrightness: Float?
    public let currentNits: Double?
    public let edrPotentialMax: Double
    public let gammaScaleMax: Float
    public let currentProfileChoice: ColorProfileChoice
    public let currentProfileName: String

    public init(
        id: CGDirectDisplayID,
        name: String,
        vendorID: UInt32,
        productID: UInt32,
        isBuiltIn: Bool,
        quirkProfile: MonitorQuirkProfile,
        supportsHDR: Bool,
        isHDREnabled: Bool,
        canUseNativeBrightness: Bool,
        currentNativeBrightness: Float?,
        currentNits: Double?,
        edrPotentialMax: Double,
        gammaScaleMax: Float,
        currentProfileChoice: ColorProfileChoice,
        currentProfileName: String
    ) {
        self.id = id
        self.name = name
        self.vendorID = vendorID
        self.productID = productID
        self.isBuiltIn = isBuiltIn
        self.quirkProfile = quirkProfile
        self.supportsHDR = supportsHDR
        self.isHDREnabled = isHDREnabled
        self.canUseNativeBrightness = canUseNativeBrightness
        self.currentNativeBrightness = currentNativeBrightness
        self.currentNits = currentNits
        self.edrPotentialMax = edrPotentialMax
        self.gammaScaleMax = gammaScaleMax
        self.currentProfileChoice = currentProfileChoice
        self.currentProfileName = currentProfileName
    }

    public var hasResidualGammaDimming: Bool {
        gammaScaleMax < 0.985
    }

    public func friendlyName(preferChinese: Bool = false) -> String {
        if isBuiltIn {
            return preferChinese ? "MacBook 内置屏" : "Built-in Display"
        }
        if quirkProfile.id != MonitorQuirkProfile.genericExternal.id && !quirkProfile.displayName.isEmpty {
            return quirkProfile.displayName
        }
        return name.isEmpty ? (preferChinese ? "外接显示器" : "External Display") : name
    }
}

/// macOS 原生显示 API 桥接：DisplayServices / CoreDisplay / IOMFB / ColorSync
public final class DisplayBridge: @unchecked Sendable {
    private typealias DSCanChangeFn = @convention(c) (CGDirectDisplayID) -> Bool
    private typealias DSGetBrightnessFn = @convention(c) (CGDirectDisplayID, UnsafeMutablePointer<Float>) -> Int32
    private typealias DSSetBrightnessFn = @convention(c) (CGDirectDisplayID, Float) -> Int32
    private typealias CDSupportsHDRFn = @convention(c) (CGDirectDisplayID) -> Bool
    private typealias CDIsHDRFn = @convention(c) (CGDirectDisplayID) -> Bool
    private typealias CDSetHDRFn = @convention(c) (CGDirectDisplayID, Bool) -> Void

    private let dsCanChange: DSCanChangeFn?
    private let dsGetBrightness: DSGetBrightnessFn?
    private let dsSetBrightness: DSSetBrightnessFn?
    private let cdSupportsHDR: CDSupportsHDRFn?
    private let cdIsHDR: CDIsHDRFn?
    private let cdSetHDR: CDSetHDRFn?
    public let registry: MonitorProfileRegistry

    public init(registry: MonitorProfileRegistry = .shared) {
        self.registry = registry
        _ = dlopen("/System/Library/PrivateFrameworks/DisplayServices.framework/DisplayServices", RTLD_LAZY)
        _ = dlopen("/System/Library/Frameworks/CoreDisplay.framework/CoreDisplay", RTLD_LAZY)
        func load<T>(_ name: String, as type: T.Type) -> T? {
            dlsym(UnsafeMutableRawPointer(bitPattern: -2), name).map { unsafeBitCast($0, to: T.self) }
        }
        dsCanChange = load("DisplayServicesCanChangeBrightness", as: DSCanChangeFn.self)
        dsGetBrightness = load("DisplayServicesGetBrightness", as: DSGetBrightnessFn.self)
        dsSetBrightness = load("DisplayServicesSetBrightness", as: DSSetBrightnessFn.self)
        cdSupportsHDR = load("CoreDisplay_Display_SupportsHDRMode", as: CDSupportsHDRFn.self)
        cdIsHDR = load("CoreDisplay_Display_IsHDRModeEnabled", as: CDIsHDRFn.self)
        cdSetHDR = load("CoreDisplay_Display_SetHDRModeEnabled", as: CDSetHDRFn.self)
    }

    public func listDisplays(includeNits: Bool = true) -> [DisplayInfo] {
        let nitsMap = includeNits ? readIOMFBNitsByProduct() : [:]
        return NSScreen.screens.compactMap { screen in
            guard let num = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber else {
                return nil
            }
            let id = CGDirectDisplayID(num.uint32Value)
            let name = screen.localizedName
            let isBuiltIn = CGDisplayIsBuiltin(id) != 0
            let vendorID = CGDisplayVendorNumber(id)
            let productID = CGDisplayModelNumber(id)
            let profile = registry.resolve(name: name, vendorID: vendorID, productID: productID, isBuiltIn: isBuiltIn)

            let supportsHDR = cdSupportsHDR?(id) ?? false
            let isHDR = cdIsHDR?(id) ?? false
            let canNative = dsCanChange?(id) ?? isBuiltIn
            let nativeVal = getNativeBrightness(displayID: id)
            let gammaMax = readGammaMax(displayID: id)
            let (profName, profChoice) = readColorProfile(displayID: id)

            let nits: Double?
            if isBuiltIn {
                nits = nitsMap["builtin"]
            } else {
                nits = nitsMap["\(vendorID):\(productID)"] ?? nitsMap["external_first"]
            }

            return DisplayInfo(
                id: id,
                name: name,
                vendorID: vendorID,
                productID: productID,
                isBuiltIn: isBuiltIn,
                quirkProfile: profile,
                supportsHDR: supportsHDR,
                isHDREnabled: isHDR,
                canUseNativeBrightness: canNative,
                currentNativeBrightness: nativeVal,
                currentNits: nits,
                edrPotentialMax: Double(screen.maximumPotentialExtendedDynamicRangeColorComponentValue),
                gammaScaleMax: gammaMax,
                currentProfileChoice: profChoice,
                currentProfileName: profName
            )
        }
    }

    public func getNativeBrightness(displayID: CGDirectDisplayID) -> Float? {
        guard let fn = dsGetBrightness else { return nil }
        var val: Float = -1
        return fn(displayID, &val) == 0 ? val : nil
    }

    @discardableResult
    public func setNativeBrightness(displayID: CGDirectDisplayID, value: Float) -> Bool {
        guard let fn = dsSetBrightness else { return false }
        return fn(displayID, max(0.0, min(1.0, value))) == 0
    }

    public func isHDREnabled(displayID: CGDirectDisplayID) -> Bool {
        cdIsHDR?(displayID) ?? false
    }

    @discardableResult
    public func setHDREnabled(displayID: CGDirectDisplayID, enabled: Bool) -> Bool {
        guard let fn = cdSetHDR else { return false }
        fn(displayID, enabled)
        return true
    }

    public func readGammaMax(displayID: CGDirectDisplayID) -> Float {
        var r = [CGGammaValue](repeating: 1, count: 256)
        var g = [CGGammaValue](repeating: 1, count: 256)
        var b = [CGGammaValue](repeating: 1, count: 256)
        var count: UInt32 = 0
        guard CGGetDisplayTransferByTable(displayID, 256, &r, &g, &b, &count) == .success, count > 0 else {
            return 1.0
        }
        let last = Int(count - 1)
        return max(r[last], max(g[last], b[last]))
    }

    public func restoreCleanGamma() {
        CGDisplayRestoreColorSyncSettings()
    }

    /// 逐屏精准设置 1D 硬件 Gamma LUT 缩放因子（仅用于 SDR 外接屏低于硬件 0% 背光时的暗室延伸，绝不影响其他屏幕）
    /// - factor == 1.0: 还原该屏幕的纯正 1:1 线性表
    /// - factor < 1.0: 仅压暗该目标屏幕输出（例如 AOC Nano IPS Black 硬件 0% 仍 ~70 nits 时可压低至 ~14 nits）
    public func setDisplayLuminanceScale(displayID: CGDirectDisplayID, factor: Float) {
        let clamped = max(0.18, min(1.0, factor))
        let count = 256
        var table = [CGGammaValue](repeating: 0, count: count)
        for i in 0..<count {
            let linear = Float(i) / Float(count - 1)
            table[i] = linear * clamped
        }
        CGSetDisplayTransferByTable(displayID, UInt32(count), table, table, table)
    }

    /// 仅恢复单块屏幕为纯净 1:1 恒等表（不干扰其他屏幕）
    public func restoreIdentityGamma(displayID: CGDirectDisplayID) {
        setDisplayLuminanceScale(displayID: displayID, factor: 1.0)
    }

    public func readColorProfile(displayID: CGDirectDisplayID) -> (name: String, choice: ColorProfileChoice) {
        guard let uuid = CGDisplayCreateUUIDFromDisplayID(displayID)?.takeRetainedValue(),
              let info = ColorSyncDeviceCopyDeviceInfo(kColorSyncDisplayDeviceClass.takeUnretainedValue(), uuid)?.takeRetainedValue() as? [String: Any] else {
            return ("Factory Default", .factory)
        }
        var activeURL: URL?
        if let custom = info["CustomProfiles"] as? [String: Any], let url = custom["1"] as? URL {
            activeURL = url
        } else if let factory = info["FactoryProfiles"] as? [String: Any],
                  let entry = factory["1"] as? [String: Any],
                  let url = entry["DeviceProfileURL"] as? URL {
            activeURL = url
        }
        guard let url = activeURL else { return ("Factory Default", .factory) }
        let path = url.path
        if path == ColorProfileChoice.displayP3.systemICCPath { return ("Display P3", .displayP3) }
        if path == ColorProfileChoice.sRGB.systemICCPath { return ("sRGB", .sRGB) }
        if path == ColorProfileChoice.adobeRGB.systemICCPath { return ("Adobe RGB", .adobeRGB) }
        return ("Factory Default", .factory)
    }

    @discardableResult
    public func setColorProfile(displayID: CGDirectDisplayID, choice: ColorProfileChoice) -> Bool {
        guard let uuid = CGDisplayCreateUUIDFromDisplayID(displayID)?.takeRetainedValue() else { return false }
        let profileValue: Any
        if let iccPath = choice.systemICCPath {
            guard FileManager.default.fileExists(atPath: iccPath) else { return false }
            profileValue = URL(fileURLWithPath: iccPath) as CFURL
        } else {
            profileValue = kCFNull as Any
        }
        let dict: [CFString: Any] = [
            kColorSyncDeviceDefaultProfileID.takeUnretainedValue(): profileValue,
            kColorSyncProfileUserScope.takeUnretainedValue(): kCFPreferencesCurrentUser,
            kColorSyncProfileHostScope.takeUnretainedValue(): kCFPreferencesCurrentHost
        ]
        return ColorSyncDeviceSetCustomProfiles(
            kColorSyncDisplayDeviceClass.takeUnretainedValue(),
            uuid,
            dict as CFDictionary
        )
    }

    /// 按 vendor:product 读取 Apple Silicon IOMFB 实时尼特参考白点（应在后台节流调用）
    public func readIOMFBNitsByProduct() -> [String: Double] {
        var map: [String: Double] = [:]
        var iter: io_iterator_t = 0
        guard IOServiceGetMatchingServices(kIOMainPortDefault, IOServiceMatching("AppleCLCD2"), &iter) == KERN_SUCCESS else {
            return map
        }
        defer { IOObjectRelease(iter) }

        while case let svc = IOIteratorNext(iter), svc != 0 {
            defer { IOObjectRelease(svc) }
            guard let levelNum = IORegistryEntryCreateCFProperty(svc, "IOMFBBrightnessLevel" as CFString, kCFAllocatorDefault, 0)?.takeRetainedValue() as? NSNumber else {
                continue
            }
            let nits = Double(levelNum.int64Value) / 65536.0
            let attrs = IORegistryEntryCreateCFProperty(svc, "DisplayAttributes" as CFString, kCFAllocatorDefault, 0)?.takeRetainedValue() as? [String: Any]
            let prod = attrs?["ProductAttributes"] as? [String: Any]
            let mfg = prod?["ManufacturerID"] as? String ?? ""
            if mfg == "00-10-fa" {
                map["builtin"] = nits
            } else {
                let v = (prod?["LegacyManufacturerID"] as? NSNumber)?.uint32Value ?? 0
                let p = (prod?["ProductID"] as? NSNumber)?.uint32Value ?? 0
                if v != 0 {
                    map["\(v):\(p)"] = nits
                }
                if map["external_first"] == nil {
                    map["external_first"] = nits
                }
            }
        }
        return map
    }

    /// 检测可能产生 Gamma 压暗/键位冲突的旧控屏软件（含旧版 MonitorControl 与旧版 LumaBar）
    public static func runningConflictingDisplayController() -> NSRunningApplication? {
        NSWorkspace.shared.runningApplications.first {
            $0.bundleIdentifier == "me.guillaumeb.MonitorControl"
            || $0.bundleIdentifier == "app.monitorcontrol.MonitorControl"
            || $0.localizedName == "MonitorControl"
            || $0.bundleIdentifier == "io.github.go1f.lumabar"
            || $0.bundleIdentifier == "com.titancontrol.app"
        }
    }
}
