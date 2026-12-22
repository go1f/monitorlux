import Foundation
import IOKit
import CoreGraphics

public enum DDCError: Error, LocalizedError, Equatable {
    case symbolsUnavailable
    case channelNotFound
    case forbiddenWrite(String)
    case ioFailure(Int32)
    case nullReply
    case invalidReply(String)
    case unsupported(UInt8)
    case retriesExhausted

    public var errorDescription: String? {
        switch self {
        case .symbolsUnavailable: return "Apple Silicon IOAVService symbols unavailable"
        case .channelNotFound: return "No external display DDC/CI channel found"
        case .forbiddenWrite(let reason): return reason
        case .ioFailure(let code): return "I2C transfer failed (\(code))"
        case .nullReply: return "Display busy (NULL reply)"
        case .invalidReply(let raw): return "DDC reply checksum failed: \(raw)"
        case .unsupported(let status): return "Unsupported VCP code (status 0x\(String(format: "%02X", status)))"
        case .retriesExhausted: return "DDC/CI retries exhausted"
        }
    }
}

/// DDC/CI 帧编解码器（支持单元测试）
public enum DDCFrameCodec {
    public static let monitorAddr: UInt8 = 0x6E
    public static let hostAddr: UInt8 = 0x51
    public static let replyHostAddr: UInt8 = 0x50

    public static func encodeGet(code: UInt8) -> [UInt8] {
        let len: UInt8 = 0x82
        let op: UInt8 = 0x01
        let chk = monitorAddr ^ hostAddr ^ len ^ op ^ code
        return [len, op, code, chk]
    }

    public static func encodeSet(code: UInt8, value: UInt16) -> [UInt8] {
        let len: UInt8 = 0x84
        let op: UInt8 = 0x03
        let hi = UInt8((value >> 8) & 0xFF)
        let lo = UInt8(value & 0xFF)
        let chk = monitorAddr ^ hostAddr ^ len ^ op ^ code ^ hi ^ lo
        return [len, op, code, hi, lo, chk]
    }

    public static func decodeGetReply(_ bytes: [UInt8], expectedCode: UInt8) throws -> (max: UInt16, current: UInt16) {
        guard bytes.count >= 11 else { throw DDCError.invalidReply("len=\(bytes.count)") }
        if bytes[0] == 0x6E && bytes[1] == 0x80 && bytes[2] == 0xBE {
            throw DDCError.nullReply
        }
        var chk: UInt8 = replyHostAddr
        for i in 0..<11 { chk ^= bytes[i] }
        guard bytes[0] == 0x6E, bytes[1] == 0x88, bytes[2] == 0x02, chk == 0, bytes[4] == expectedCode else {
            let hex = bytes.prefix(11).map { String(format: "%02x", $0) }.joined(separator: " ")
            throw DDCError.invalidReply(hex)
        }
        if bytes[3] != 0 { throw DDCError.unsupported(bytes[3]) }
        let maxVal = (UInt16(bytes[6]) << 8) | UInt16(bytes[7])
        let curVal = (UInt16(bytes[8]) << 8) | UInt16(bytes[9])
        return (maxVal, curVal)
    }
}

/// 单个外接显示器的专属 DDC/CI 硬件通道（由 MonitorQuirkProfile JSON 参数驱动节拍与安全护栏）
public final class DDCChannel: @unchecked Sendable {
    typealias ReadI2CFn = @convention(c) (CFTypeRef, UInt32, UInt32, UnsafeMutableRawPointer, UInt32) -> IOReturn
    typealias WriteI2CFn = @convention(c) (CFTypeRef, UInt32, UInt32, UnsafeRawPointer, UInt32) -> IOReturn

    public let displayID: CGDirectDisplayID
    public private(set) var profile: MonitorQuirkProfile
    public let busKey: String

    private let ioQueue: DispatchQueue
    private let stateLock = NSLock()
    private var avService: CFTypeRef?
    private var _cachedAvailable: Bool = false
    private var lastRequestTime: CFAbsoluteTime = 0

    private let readI2C: ReadI2CFn?
    private let writeI2C: WriteI2CFn?

    private var minGapSec: Double { Double(max(20, profile.ddc.minGapMs)) / 1000.0 }
    private var replyDelayUsec: useconds_t { useconds_t(max(20, profile.ddc.replyDelayMs) * 1000) }
    private var retryWaitUsec: useconds_t { useconds_t(max(50, profile.ddc.retryWaitMs) * 1000) }

    /// 主线程安全读取：绝不进入 ioQueue.sync，彻底杜绝 UI 卡死
    public var isAvailableFast: Bool {
        stateLock.lock()
        defer { stateLock.unlock() }
        return _cachedAvailable
    }

    init(
        displayID: CGDirectDisplayID,
        profile: MonitorQuirkProfile,
        busKey: String,
        service: CFTypeRef?,
        readFn: ReadI2CFn?,
        writeFn: WriteI2CFn?
    ) {
        self.displayID = displayID
        self.profile = profile
        self.busKey = busKey
        self.avService = service
        self._cachedAvailable = (service != nil && readFn != nil && writeFn != nil)
        self.readI2C = readFn
        self.writeI2C = writeFn
        self.ioQueue = DispatchQueue(label: "io.github.go1f.monitorlux.ddc.\(displayID)", qos: .userInitiated)
    }

    func update(service: CFTypeRef?, profile: MonitorQuirkProfile) {
        stateLock.lock()
        self.avService = service
        self.profile = profile
        self._cachedAvailable = (service != nil && readI2C != nil && writeI2C != nil)
        stateLock.unlock()
    }

    private func currentService() -> CFTypeRef? {
        stateLock.lock()
        defer { stateLock.unlock() }
        return avService
    }

    private func paceLocked() {
        let now = CFAbsoluteTimeGetCurrent()
        let remain = minGapSec - (now - lastRequestTime)
        if remain > 0 { usleep(useconds_t(remain * 1_000_000)) }
        lastRequestTime = CFAbsoluteTimeGetCurrent()
    }

    private func getOnceLocked(_ code: UInt8) throws -> (max: UInt16, current: UInt16) {
        guard let w = writeI2C, let r = readI2C else { throw DDCError.symbolsUnavailable }
        guard let av = currentService() else { throw DDCError.channelNotFound }

        paceLocked()
        var send = DDCFrameCodec.encodeGet(code: code)
        let wr = w(av, 0x37, 0x51, &send, UInt32(send.count))
        guard wr == KERN_SUCCESS else { throw DDCError.ioFailure(wr) }

        usleep(replyDelayUsec)
        var reply = [UInt8](repeating: 0, count: 11)
        let rr = r(av, 0x37, 0x51, &reply, UInt32(reply.count))
        guard rr == KERN_SUCCESS else { throw DDCError.ioFailure(rr) }

        return try DDCFrameCodec.decodeGetReply(reply, expectedCode: code)
    }

    private func setOnceLocked(_ code: UInt8, value: UInt16) throws {
        guard let w = writeI2C else { throw DDCError.symbolsUnavailable }
        guard let av = currentService() else { throw DDCError.channelNotFound }

        paceLocked()
        var send = DDCFrameCodec.encodeSet(code: code, value: value)
        let wr = w(av, 0x37, 0x51, &send, UInt32(send.count))
        guard wr == KERN_SUCCESS else { throw DDCError.ioFailure(wr) }
    }

    @discardableResult
    private func settleLocked(maxTries: Int = 14) -> Bool {
        guard profile.usesMstar99Protocol else { return true }
        var good = 0
        for _ in 0..<maxTries {
            if (try? getOnceLocked(MonitorVCP.vcpVersion)) != nil {
                good += 1
                if good >= 2 { return true }
            } else {
                good = 0
            }
        }
        return false
    }

    public func settleSync() -> Bool {
        ioQueue.sync { settleLocked() }
    }

    /// 同步读取寄存器（仅供后台线程或 CLI 调用，切勿在主线程调用）
    public func readSync(code: UInt8, via99: Bool = false, retries: Int = 4) throws -> (max: UInt16, current: UInt16) {
        let actualVia99 = profile.usesMstar99Protocol && via99 && !MonitorVCP.isTableSelectorCode(code)
        return try ioQueue.sync {
            try readLocked(code: code, via99: actualVia99, retries: retries)
        }
    }

    private func readLocked(code: UInt8, via99: Bool, retries: Int) throws -> (max: UInt16, current: UInt16) {
        var lastErr: Error = DDCError.retriesExhausted
        for _ in 0..<max(1, retries) {
            do {
                if via99 {
                    let r99 = try getOnceLocked(MonitorVCP.mstarPrefix99)
                    guard r99.max == 0xFAFA && r99.current == 0xFAFA else {
                        throw DDCError.invalidReply("99 != FAFA")
                    }
                }
                let res = try getOnceLocked(code)
                if via99 && code == MonitorVCP.mstarPictureMode {
                    _ = try? getOnceLocked(MonitorVCP.vcpVersion)
                }
                return res
            } catch let err as DDCError {
                lastErr = err
                switch err {
                case .channelNotFound, .symbolsUnavailable:
                    throw err
                case .unsupported:
                    usleep(120_000)
                default:
                    usleep(retryWaitUsec)
                    _ = settleLocked(maxTries: 10)
                }
            } catch {
                lastErr = error
                usleep(retryWaitUsec)
                _ = settleLocked(maxTries: 10)
            }
        }
        throw lastErr
    }

    /// 同步写入寄存器（仅供后台线程或 CLI 调用）
    public func writeSync(code: UInt8, value: UInt16, via99: Bool = false, verify: Bool = false) throws {
        if let errMsg = MonitorVCP.validateWrite(code: code, value: value, profile: profile) {
            throw DDCError.forbiddenWrite(errMsg)
        }
        let plainOnly = profile.ddc.parsedPlainOnlyCodes
        let actualVia99 = profile.usesMstar99Protocol && via99 && !plainOnly.contains(code)
        try ioQueue.sync {
            let attempts = verify ? 2 : 1
            for attempt in 0..<attempts {
                if attempt > 0 {
                    usleep(180_000)
                    _ = settleLocked(maxTries: 8)
                }
                if actualVia99 {
                    try setOnceLocked(MonitorVCP.mstarPrefix99, value: value)
                    usleep(60_000)
                }
                try setOnceLocked(code, value: value)

                if verify {
                    usleep(85_000)
                    let rbVia99 = MonitorVCP.isTableSelectorCode(code) ? false : actualVia99
                    if let rb = try? readLocked(code: code, via99: rbVia99, retries: 2) {
                        let actual = (code == MonitorVCP.mstarInput99) ? (rb.current & 0x00FF) : rb.current
                        if actual == value { return }
                    }
                } else {
                    return
                }
            }
        }
    }

    /// 异步写入（主线程安全调用，绝不阻塞 UI）
    public func writeAsync(code: UInt8, value: UInt16, via99: Bool = false, verify: Bool = false) {
        if MonitorVCP.validateWrite(code: code, value: value, profile: profile) != nil { return }
        let plainOnly = profile.ddc.parsedPlainOnlyCodes
        let actualVia99 = profile.usesMstar99Protocol && via99 && !plainOnly.contains(code)
        ioQueue.async { [weak self] in
            guard let self else { return }
            let attempts = verify ? 2 : 1
            for attempt in 0..<attempts {
                if attempt > 0 {
                    usleep(180_000)
                    _ = self.settleLocked(maxTries: 8)
                }
                do {
                    if actualVia99 {
                        try self.setOnceLocked(MonitorVCP.mstarPrefix99, value: value)
                        usleep(60_000)
                    }
                    try self.setOnceLocked(code, value: value)
                    if !verify { return }
                    usleep(85_000)
                    let rbVia99 = MonitorVCP.isTableSelectorCode(code) ? false : actualVia99
                    if let rb = try? self.readLocked(code: code, via99: rbVia99, retries: 2), rb.current == value {
                        return
                    }
                } catch {
                    continue
                }
            }
        }
    }
}

/// 多显示器 IOAVService 自动发现与 dispextN 总线精确配对管理器
public final class DDCChannelPool: @unchecked Sendable {
    private typealias CreateWithServiceFn = @convention(c) (CFAllocator?, io_service_t) -> Unmanaged<CFTypeRef>?
    private typealias ReadI2CFn = @convention(c) (CFTypeRef, UInt32, UInt32, UnsafeMutableRawPointer, UInt32) -> IOReturn
    private typealias WriteI2CFn = @convention(c) (CFTypeRef, UInt32, UInt32, UnsafeRawPointer, UInt32) -> IOReturn

    private let createWithService: CreateWithServiceFn?
    private let readI2C: ReadI2CFn?
    private let writeI2C: WriteI2CFn?

    private let lock = NSLock()
    private var channels: [CGDirectDisplayID: DDCChannel] = [:]

    public init() {
        _ = dlopen("/System/Library/PrivateFrameworks/IOAVService.framework/IOAVService", RTLD_NOW)
        _ = dlopen("/System/Library/Frameworks/IOKit.framework/IOKit", RTLD_NOW)
        func load<T>(_ name: String, as type: T.Type) -> T? {
            dlsym(UnsafeMutableRawPointer(bitPattern: -2), name).map { unsafeBitCast($0, to: T.self) }
        }
        createWithService = load("IOAVServiceCreateWithService", as: CreateWithServiceFn.self)
        readI2C = load("IOAVServiceReadI2C", as: ReadI2CFn.self)
        writeI2C = load("IOAVServiceWriteI2C", as: WriteI2CFn.self)
    }

    /// 扫描 IORegistry，把每个外部显示器的 CGDirectDisplayID 与对应的 DCPAVServiceProxy 一对一绑定
    public func refreshChannels(for displays: [DisplayInfo]) {
        let externalDisplays = displays.filter { !$0.isBuiltIn }
        let discovered = discoverExternalAVServices()

        lock.lock()
        defer { lock.unlock() }

        var usedIndices = Set<Int>()
        for disp in externalDisplays {
            var matchedService: CFTypeRef?
            var matchedBusKey = ""

            // 1. 优先按 dispext 节点上的 ProductID + VendorID 精准配对
            if let idx = discovered.firstIndex(where: { item in
                !usedIndices.contains(item.index)
                    && item.productID != 0
                    && item.productID == disp.productID
                    && item.vendorID == disp.vendorID
            }) {
                usedIndices.insert(discovered[idx].index)
                matchedService = discovered[idx].service
                matchedBusKey = discovered[idx].dispExtPrefix
            }
            // 2. 次选按产品名称模糊匹配
            else if let idx = discovered.firstIndex(where: { item in
                !usedIndices.contains(item.index)
                    && !item.productName.isEmpty
                    && disp.name.localizedCaseInsensitiveContains(item.productName)
            }) {
                usedIndices.insert(discovered[idx].index)
                matchedService = discovered[idx].service
                matchedBusKey = discovered[idx].dispExtPrefix
            }
            // 3. 兜底按顺序分配第一个未绑定的外部 IOAVService
            else if let idx = discovered.firstIndex(where: { !usedIndices.contains($0.index) }) {
                usedIndices.insert(discovered[idx].index)
                matchedService = discovered[idx].service
                matchedBusKey = discovered[idx].dispExtPrefix
            }

            if let existing = channels[disp.id] {
                existing.update(service: matchedService, profile: disp.quirkProfile)
            } else {
                channels[disp.id] = DDCChannel(
                    displayID: disp.id,
                    profile: disp.quirkProfile,
                    busKey: matchedBusKey,
                    service: matchedService,
                    readFn: readI2C,
                    writeFn: writeI2C
                )
            }
        }
    }

    public func channel(for displayID: CGDirectDisplayID) -> DDCChannel? {
        lock.lock()
        defer { lock.unlock() }
        return channels[displayID]
    }

    private struct DiscoveredAV {
        let index: Int
        let service: CFTypeRef
        let dispExtPrefix: String
        let vendorID: UInt32
        let productID: UInt32
        let productName: String
    }

    private func discoverExternalAVServices() -> [DiscoveredAV] {
        guard let create = createWithService else { return [] }

        var dispMetaByBus: [String: (vendor: UInt32, product: UInt32, name: String)] = [:]
        var clcdIter: io_iterator_t = 0
        if IOServiceGetMatchingServices(kIOMainPortDefault, IOServiceMatching("AppleCLCD2"), &clcdIter) == KERN_SUCCESS {
            defer { IOObjectRelease(clcdIter) }
            while case let svc = IOIteratorNext(clcdIter), svc != 0 {
                defer { IOObjectRelease(svc) }
                let busKey = findDispExtKey(for: svc)
                if let attrs = IORegistryEntryCreateCFProperty(svc, "DisplayAttributes" as CFString, kCFAllocatorDefault, 0)?.takeRetainedValue() as? [String: Any],
                   let prod = attrs["ProductAttributes"] as? [String: Any] {
                    let v = (prod["LegacyManufacturerID"] as? NSNumber)?.uint32Value ?? 0
                    let p = (prod["ProductID"] as? NSNumber)?.uint32Value ?? 0
                    let n = (prod["ProductName"] as? String) ?? ""
                    if !busKey.isEmpty {
                        dispMetaByBus[busKey] = (v, p, n)
                    }
                }
            }
        }

        var result: [DiscoveredAV] = []
        var iter: io_iterator_t = 0
        guard IOServiceGetMatchingServices(kIOMainPortDefault, IOServiceMatching("DCPAVServiceProxy"), &iter) == KERN_SUCCESS else {
            return []
        }
        defer { IOObjectRelease(iter) }

        var idx = 0
        while case let svc = IOIteratorNext(iter), svc != 0 {
            defer { IOObjectRelease(svc) }
            var props: Unmanaged<CFMutableDictionary>?
            IORegistryEntryCreateCFProperties(svc, &props, kCFAllocatorDefault, 0)
            let dict = props?.takeRetainedValue() as? [String: Any] ?? [:]
            guard (dict["Location"] as? String) == "External" else { continue }
            guard let av = create(kCFAllocatorDefault, svc)?.takeRetainedValue() else { continue }

            let busKey = findDispExtKey(for: svc)
            let meta = dispMetaByBus[busKey]
            result.append(DiscoveredAV(
                index: idx,
                service: av,
                dispExtPrefix: busKey,
                vendorID: meta?.vendor ?? 0,
                productID: meta?.product ?? 0,
                productName: meta?.name ?? ""
            ))
            idx += 1
        }
        return result
    }

    private func findDispExtKey(for entry: io_registry_entry_t) -> String {
        var current = entry
        IOObjectRetain(current)
        defer { IOObjectRelease(current) }

        for _ in 0..<8 {
            var nameBuf = [CChar](repeating: 0, count: 128)
            if IORegistryEntryGetName(current, &nameBuf) == KERN_SUCCESS {
                let name = String(cString: nameBuf)
                if let range = name.range(of: #"dispext\d+"#, options: .regularExpression) {
                    return String(name[range])
                }
            }
            if let iface = IORegistryEntryCreateCFProperty(current, "interface-name" as CFString, kCFAllocatorDefault, 0)?.takeRetainedValue() as? String,
               let range = iface.range(of: #"dispext\d+"#, options: .regularExpression) {
                return String(iface[range])
            }
            var parent: io_registry_entry_t = 0
            guard IORegistryEntryGetParentEntry(current, kIOServicePlane, &parent) == KERN_SUCCESS, parent != 0 else {
                break
            }
            IOObjectRelease(current)
            current = parent
        }
        return ""
    }
}
