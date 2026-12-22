import Foundation

/// 硬件 DDC/CI 通信协议类型
public enum DDCProtocolKind: String, Codable, Sendable, Equatable {
    /// 标准 VESA MCCS（兼容绝大多数 Dell / LG / BenQ / ASUS / AOC / Apple 等外接屏）
    case standardMCCS = "standard-mccs"
    /// Mstar [0x99] 私有双寄存器协议（常见于部分国产 MiniLED / 电竞屏固件，如 Titan Army P275MV MAX）
    case mstar99 = "mstar99"
}

/// 预设切换时附带的硬件 VCP 写入步骤
public struct VCPWriteStep: Codable, Equatable, Sendable {
    /// 十六进制字符串（如 `"0x47"`）或十进制字符串
    public let code: String
    public let value: UInt16
    public let via99: Bool
    public let verify: Bool
    public let delayMs: Int

    public init(code: String, value: UInt16, via99: Bool = false, verify: Bool = false, delayMs: Int = 0) {
        self.code = code
        self.value = value
        self.via99 = via99
        self.verify = verify
        self.delayMs = delayMs
    }

    public var parsedCode: UInt8? {
        MonitorProfileRegistry.parseHexByte(code)
    }
}

/// 社区 JSON 显示器特调配置档（支持零编译扩展 `~/.config/monitorlux/profiles/*.json`）
public struct MonitorQuirkProfile: Codable, Equatable, Sendable, Identifiable {
    public struct MatchRule: Codable, Equatable, Sendable {
        public let vendorIDs: [UInt32]
        public let productIDs: [UInt32]
        public let nameContains: [String]

        public init(vendorIDs: [UInt32] = [], productIDs: [UInt32] = [], nameContains: [String] = []) {
            self.vendorIDs = vendorIDs
            self.productIDs = productIDs
            self.nameContains = nameContains
        }
    }

    public struct DDCTimingAndQuirks: Codable, Equatable, Sendable {
        public let `protocol`: DDCProtocolKind
        public let minGapMs: Int
        public let replyDelayMs: Int
        public let retryWaitMs: Int
        public let muteValue: UInt16
        public let unmuteValue: UInt16
        public let forbiddenWriteCodes: [String]
        public let plainOnlyCodes: [String]

        public init(
            protocol: DDCProtocolKind = .standardMCCS,
            minGapMs: Int = 45,
            replyDelayMs: Int = 38,
            retryWaitMs: Int = 120,
            muteValue: UInt16 = 2,
            unmuteValue: UInt16 = 1,
            forbiddenWriteCodes: [String] = ["0xF0"],
            plainOnlyCodes: [String] = []
        ) {
            self.`protocol` = `protocol`
            self.minGapMs = minGapMs
            self.replyDelayMs = replyDelayMs
            self.retryWaitMs = retryWaitMs
            self.muteValue = muteValue
            self.unmuteValue = unmuteValue
            self.forbiddenWriteCodes = forbiddenWriteCodes
            self.plainOnlyCodes = plainOnlyCodes
        }

        public var parsedForbiddenCodes: Set<UInt8> {
            Set(forbiddenWriteCodes.compactMap(MonitorProfileRegistry.parseHexByte))
        }

        public var parsedPlainOnlyCodes: Set<UInt8> {
            Set(plainOnlyCodes.compactMap(MonitorProfileRegistry.parseHexByte))
        }
    }

    public struct PresetDefinition: Codable, Equatable, Sendable, Identifiable {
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

        public init(
            id: String,
            shortTitle: String,
            shortTitleZh: String? = nil,
            fullTitle: String,
            fullTitleZh: String? = nil,
            description: String,
            descriptionZh: String? = nil,
            macHDREnabled: Bool,
            colorProfile: ColorProfileChoice,
            suggestedSlider: Double? = nil,
            vcpWrites: [VCPWriteStep] = []
        ) {
            self.id = id
            self.shortTitle = shortTitle
            self.shortTitleZh = shortTitleZh
            self.fullTitle = fullTitle
            self.fullTitleZh = fullTitleZh
            self.description = description
            self.descriptionZh = descriptionZh
            self.macHDREnabled = macHDREnabled
            self.colorProfile = colorProfile
            self.suggestedSlider = suggestedSlider
            self.vcpWrites = vcpWrites
        }
    }

    public let schema: Int
    public let id: String
    public let displayName: String
    public let badge: String
    public let badgeZh: String?
    public let vendor: String
    public let match: MatchRule
    public let ddc: DDCTimingAndQuirks
    public let presets: [PresetDefinition]

    public var usesMstar99Protocol: Bool {
        ddc.`protocol` == .mstar99
    }

    public func localizedBadge(preferChinese: Bool) -> String {
        if preferChinese, let zh = badgeZh, !zh.isEmpty { return zh }
        return badge
    }

    /// 通用标准外接显示器配置档（一等公民：开箱支持所有标准 DDC/CI 显示器）
    public static let genericExternal = MonitorQuirkProfile(
        schema: 1,
        id: "generic-external",
        displayName: "External Display",
        badge: "Standard DDC/CI",
        badgeZh: "标准 DDC/CI",
        vendor: "Generic",
        match: MatchRule(),
        ddc: DDCTimingAndQuirks(),
        presets: [
            PresetDefinition(
                id: "native-p3",
                shortTitle: "P3",
                shortTitleZh: "原彩 P3",
                fullTitle: "Display P3",
                fullTitleZh: "Display P3 原彩",
                description: "Standard SDR with Display P3 color profile and hardware DDC backlight dimming",
                descriptionZh: "关闭 HDR，使用 Display P3 色彩配置与硬件物理背光调暗",
                macHDREnabled: false,
                colorProfile: .displayP3,
                suggestedSlider: nil,
                vcpWrites: []
            ),
            PresetDefinition(
                id: "srgb",
                shortTitle: "sRGB",
                shortTitleZh: "sRGB",
                fullTitle: "sRGB Standard",
                fullTitleZh: "sRGB 标准",
                description: "Standard SDR with sRGB ColorSync profile for accurate web and UI color",
                descriptionZh: "关闭 HDR，使用标准 sRGB 色彩配置，适合网页与文档工作",
                macHDREnabled: false,
                colorProfile: .sRGB,
                suggestedSlider: nil,
                vcpWrites: []
            ),
            PresetDefinition(
                id: "hdr",
                shortTitle: "HDR",
                shortTitleZh: "HDR",
                fullTitle: "HDR Mode",
                fullTitleZh: "HDR 模式",
                description: "Enables macOS HDR with native Apple Silicon reference-white dimming",
                descriptionZh: "开启系统 HDR 并采用 Apple Silicon 原生参考白点调暗",
                macHDREnabled: true,
                colorProfile: .factory,
                suggestedSlider: 0.65,
                vcpWrites: []
            )
        ]
    )

    /// MacBook 内置 Retina 屏配置档
    public static let appleBuiltIn = MonitorQuirkProfile(
        schema: 1,
        id: "apple-built-in",
        displayName: "Built-in Display",
        badge: "Apple Built-in",
        badgeZh: "内置显示屏",
        vendor: "Apple",
        match: MatchRule(),
        ddc: DDCTimingAndQuirks(),
        presets: genericExternal.presets
    )
}

/// 分层显示器配置注册表（用户目录 `~/.config/monitorlux/profiles` > App Bundle > 内置默认）
public final class MonitorProfileRegistry: @unchecked Sendable {
    public static let shared = MonitorProfileRegistry()

    public static var userProfilesDirectory: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".config/monitorlux/profiles", isDirectory: true)
    }

    private let lock = NSLock()
    private var cachedProfiles: [MonitorQuirkProfile] = []

    public init(extraDirectories: [URL] = []) {
        reload(extraDirectories: extraDirectories)
    }

    public func reload(extraDirectories: [URL] = []) {
        var byID: [String: MonitorQuirkProfile] = [:]

        // 1. 内置已验证社区配置（单文件 CLI 与 App 零外部依赖也能开箱即用）
        for raw in Self.embeddedBuiltInJSONs {
            if let p = try? Self.decodeProfile(from: Data(raw.utf8)) {
                byID[p.id] = p
            }
        }

        // 2. App Bundle Resources/Profiles/*.json
        if let bundleDir = Bundle.main.resourceURL?.appendingPathComponent("Profiles", isDirectory: true) {
            for p in Self.loadProfiles(in: bundleDir) {
                byID[p.id] = p
            }
        }

        // 3. 额外目录（测试/CLI 注入）
        for dir in extraDirectories {
            for p in Self.loadProfiles(in: dir) {
                byID[p.id] = p
            }
        }

        // 4. 用户自定义配置目录（最高优先级，免编译热生效）
        for p in Self.loadProfiles(in: Self.userProfilesDirectory) {
            byID[p.id] = p
        }

        let sorted = byID.values.sorted { $0.id < $1.id }
        lock.lock()
        cachedProfiles = sorted
        lock.unlock()
    }

    public var allProfiles: [MonitorQuirkProfile] {
        lock.lock()
        defer { lock.unlock() }
        return cachedProfiles
    }

    /// 精确解析显示器配置档；未命中任何特调时自动归落到通用标准 `genericExternal`
    public func resolve(name: String, vendorID: UInt32, productID: UInt32, isBuiltIn: Bool) -> MonitorQuirkProfile {
        if isBuiltIn { return .appleBuiltIn }
        let list = allProfiles
        let upperName = name.uppercased()

        // 1. 最高优先级：vendorID + productID 双精准命中
        if let exact = list.first(where: { p in
            !p.match.vendorIDs.isEmpty && !p.match.productIDs.isEmpty
                && p.match.vendorIDs.contains(vendorID)
                && p.match.productIDs.contains(productID)
        }) {
            return exact
        }

        // 2. 次优先级：EDID 名称关键词命中
        if let byName = list.first(where: { p in
            p.match.nameContains.contains { kw in
                !kw.isEmpty && upperName.contains(kw.uppercased())
            }
        }) {
            return byName
        }

        // 3. 兜底：仅按 vendorID 匹配（当该配置未限定特定 productID 时）
        if let byVendor = list.first(where: { p in
            p.match.productIDs.isEmpty && p.match.vendorIDs.contains(vendorID)
        }) {
            return byVendor
        }

        return .genericExternal
    }

    public static func decodeProfile(from data: Data) throws -> MonitorQuirkProfile {
        let profile = try JSONDecoder().decode(MonitorQuirkProfile.self, from: data)
        guard profile.schema == 1, !profile.id.isEmpty else {
            throw NSError(domain: "MonitorProfileRegistry", code: 1, userInfo: [
                NSLocalizedDescriptionKey: "Invalid profile schema or empty id"
            ])
        }
        return profile
    }

    public static func loadProfiles(in directory: URL) -> [MonitorQuirkProfile] {
        guard let urls = try? FileManager.default.contentsOfDirectory(
            at: directory,
            includingPropertiesForKeys: nil,
            options: [.skipsHiddenFiles]
        ) else {
            return []
        }
        return urls
            .filter { $0.pathExtension.lowercased() == "json" }
            .sorted { $0.lastPathComponent < $1.lastPathComponent }
            .compactMap { url in
                guard let data = try? Data(contentsOf: url) else { return nil }
                return try? decodeProfile(from: data)
            }
    }

    /// 供 `monitorlux doctor --export-profile` 生成一键可提交社区 PR 的脱敏 JSON 配置模板
    public static func exportProfileTemplate(for display: DisplayInfo) -> Data {
        let slug = display.name
            .lowercased()
            .replacingOccurrences(of: #"[^a-z0-9]+"#, with: "-", options: .regularExpression)
            .trimmingCharacters(in: CharacterSet(charactersIn: "-"))
        let id = slug.isEmpty ? "monitor-\(display.vendorID)-\(display.productID)" : slug
        let template = MonitorQuirkProfile(
            schema: 1,
            id: id,
            displayName: display.name,
            badge: display.supportsHDR ? "External HDR" : "Standard DDC/CI",
            badgeZh: display.supportsHDR ? "外接 HDR 显示器" : "标准 DDC/CI",
            vendor: "Vendor-\(display.vendorID)",
            match: MonitorQuirkProfile.MatchRule(
                vendorIDs: display.vendorID > 0 ? [display.vendorID] : [],
                productIDs: display.productID > 0 ? [display.productID] : [],
                nameContains: display.name.isEmpty ? [] : [display.name]
            ),
            ddc: display.quirkProfile.ddc,
            presets: MonitorQuirkProfile.genericExternal.presets
        )
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        return (try? encoder.encode(template)) ?? Data()
    }

    public static func parseHexByte(_ raw: String) -> UInt8? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if trimmed.hasPrefix("0x") {
            return UInt8(trimmed.dropFirst(2), radix: 16)
        }
        return UInt8(trimmed)
    }

    // MARK: - 内置社区验证配置（与仓库 profiles/*.json 保持一一对应）

    private static let embeddedBuiltInJSONs: [String] = [
        #"""
        {
          "schema": 1,
          "id": "titan-army-p275mv-max",
          "displayName": "Titan Army P275MV MAX",
          "badge": "QD-MiniLED · Mstar99",
          "badgeZh": "泰坦 MiniLED 特调",
          "vendor": "Titan Army",
          "match": {
            "vendorIDs": [12547],
            "productIDs": [],
            "nameContains": ["P275MV", "TITAN"]
          },
          "ddc": {
            "protocol": "mstar99",
            "minGapMs": 105,
            "replyDelayMs": 42,
            "retryWaitMs": 324,
            "muteValue": 0,
            "unmuteValue": 1,
            "forbiddenWriteCodes": ["0xF0"],
            "plainOnlyCodes": ["0x02", "0x39", "0x62", "0x8D", "0xE2", "0xCA", "0xDC", "0x04", "0x05", "0x06", "0x08", "0x0A", "0xB0"]
          },
          "presets": [
            {
              "id": "native-p3",
              "shortTitle": "P3",
              "shortTitleZh": "原彩",
              "fullTitle": "Native P3 (MacView)",
              "fullTitleZh": "日常原彩（MacView + P3）",
              "description": "Balanced wide gamut close to MacBook Retina, disables local dimming halo and unlocks hardware dimming",
              "descriptionZh": "接近 MacBook 观感，关闭分区光晕并解锁物理背光调暗",
              "macHDREnabled": false,
              "colorProfile": "display-p3",
              "suggestedSlider": 0.48,
              "vcpWrites": [
                { "code": "0x4A", "value": 0, "via99": true, "verify": false, "delayMs": 150 },
                { "code": "0x22", "value": 18, "via99": true, "verify": true, "delayMs": 300 },
                { "code": "0x47", "value": 2, "via99": true, "verify": true, "delayMs": 0 },
                { "code": "0x26", "value": 6, "via99": true, "verify": true, "delayMs": 0 },
                { "code": "0x14", "value": 5, "via99": true, "verify": false, "delayMs": 0 }
              ]
            },
            {
              "id": "srgb",
              "shortTitle": "sRGB",
              "shortTitleZh": "sRGB",
              "fullTitle": "Accurate sRGB",
              "fullTitleZh": "精准 sRGB",
              "description": "Calibrated sRGB clamp (~ΔE 0.85) without web/UI oversaturation",
              "descriptionZh": "色准 ΔE≈0.85，消除网页与文档过饱和",
              "macHDREnabled": false,
              "colorProfile": "srgb",
              "suggestedSlider": 0.48,
              "vcpWrites": [
                { "code": "0x4A", "value": 0, "via99": true, "verify": false, "delayMs": 150 },
                { "code": "0x22", "value": 22, "via99": true, "verify": true, "delayMs": 300 },
                { "code": "0x47", "value": 2, "via99": true, "verify": true, "delayMs": 0 },
                { "code": "0x26", "value": 6, "via99": true, "verify": true, "delayMs": 0 },
                { "code": "0x14", "value": 5, "via99": true, "verify": false, "delayMs": 0 }
              ]
            },
            {
              "id": "hdr",
              "shortTitle": "HDR",
              "shortTitleZh": "HDR",
              "fullTitle": "HDR (2304-Zone MiniLED)",
              "fullTitleZh": "HDR 模式",
              "description": "Enables macOS HDR + 2304-zone local dimming with native Apple reference-white dimming",
              "descriptionZh": "2304 分区高动态范围 + Apple 原生参考白点调暗，输入法不刺眼",
              "macHDREnabled": true,
              "colorProfile": "factory",
              "suggestedSlider": 0.62,
              "vcpWrites": [
                { "code": "0x4A", "value": 1, "via99": true, "verify": true, "delayMs": 200 },
                { "code": "0x47", "value": 6, "via99": true, "verify": true, "delayMs": 0 }
              ]
            }
          ]
        }
        """#,
        #"""
        {
          "schema": 1,
          "id": "aoc-u27u2dp",
          "displayName": "AOC U27U2DP Ultra",
          "badge": "Nano IPS Black · HDR400",
          "badgeZh": "AOC Nano IPS Black 特调",
          "vendor": "AOC",
          "match": {
            "vendorIDs": [1507],
            "productIDs": [9987],
            "nameContains": ["U27U2D", "U27U2DP"]
          },
          "ddc": {
            "protocol": "standard-mccs",
            "minGapMs": 45,
            "replyDelayMs": 38,
            "retryWaitMs": 120,
            "muteValue": 2,
            "unmuteValue": 1,
            "forbiddenWriteCodes": ["0xF0"],
            "plainOnlyCodes": []
          },
          "presets": [
            {
              "id": "native-p3",
              "shortTitle": "P3",
              "shortTitleZh": "原彩 P3",
              "fullTitle": "Nano IPS Black · Display P3",
              "fullTitleZh": "Nano IPS Black · 原彩 P3",
              "description": "Full 98% DCI-P3 gamut and 2000:1 contrast tuned to match MacBook Retina",
              "descriptionZh": "释放 98% DCI-P3 广色域与 2000:1 黑位，贴合 MacBook 色彩",
              "macHDREnabled": false,
              "colorProfile": "display-p3",
              "suggestedSlider": 0.55,
              "vcpWrites": []
            },
            {
              "id": "srgb",
              "shortTitle": "sRGB",
              "shortTitleZh": "精准 sRGB",
              "fullTitle": "Accurate sRGB",
              "fullTitleZh": "AOC 精准 sRGB",
              "description": "Standard sRGB ColorSync profile for web, UI design and document clarity",
              "descriptionZh": "匹配标准 sRGB 色彩管理，适合文档阅读与前端/网页校色",
              "macHDREnabled": false,
              "colorProfile": "srgb",
              "suggestedSlider": 0.55,
              "vcpWrites": []
            },
            {
              "id": "hdr",
              "shortTitle": "HDR400",
              "shortTitleZh": "HDR400",
              "fullTitle": "DisplayHDR 400",
              "fullTitleZh": "DisplayHDR 400",
              "description": "Enables HDR400 with native Apple reference-white dimming, bypassing locked OSD brightness",
              "descriptionZh": "开启 HDR400 并改用 Apple 原生白点调暗，无视硬件亮度锁定",
              "macHDREnabled": true,
              "colorProfile": "factory",
              "suggestedSlider": 0.65,
              "vcpWrites": []
            }
          ]
        }
        """#
    ]
}
