import Foundation
import CoreGraphics

/// 亮度控制通道模式
public enum BrightnessPipelineMode: String, Sendable {
    /// HDR 开启：走 Apple Silicon 原生 DisplayServices (IOMFBBrightnessLevel) 参考白点调节
    case nativeHDRReference
    /// SDR 开启：走外接屏硬件 DDC/CI VCP 0x10 物理背光调节
    case hardwareDDC
    /// MacBook 内置屏（带防黑屏最低亮度保护）
    case builtInSafeNative
}

/// 亮度曲线与防黑屏保护计算
public enum BrightnessCurve {
    /// HDR 原生白点安全区间（0.14 留出暗室清晰余度，1.0 = 全亮，永不黑屏）
    public static let hdrMinDS: Double = 0.14
    public static let hdrMaxDS: Double = 1.00

    /// SDR 硬件背光安全下限（保留 5% 可见余度，避免最低档过暗）
    public static let sdrSafeMinPercent: Double = 5.0

    /// MacBook 内置屏防黑屏余度下限（0.10 = 10% 舒适暗室可见余度，远离 0% 黑屏线）
    public static let builtInSafeMin: Double = 0.10

    public static func sliderToNativeHDR(_ slider: Double) -> Float {
        let s = max(0.0, min(1.0, slider))
        let mapped = hdrMinDS + (hdrMaxDS - hdrMinDS) * pow(s, 0.92)
        return Float(max(0.0, min(1.0, mapped)))
    }

    public static func nativeHDRToSlider(_ dsValue: Float) -> Double {
        let v = max(hdrMinDS, min(hdrMaxDS, Double(dsValue)))
        let norm = (v - hdrMinDS) / (hdrMaxDS - hdrMinDS)
        return max(0.0, min(1.0, pow(norm, 1.0 / 0.92)))
    }

    public static func sliderToHardwareDDC(_ slider: Double, perceptual: Bool = true, preventBlackout: Bool = true) -> Int {
        let s = max(0.0, min(1.0, slider))
        let curved = perceptual ? pow(s, 1.45) : s
        let minPct = preventBlackout ? sdrSafeMinPercent : 0.0
        return Int((minPct + (100.0 - minPct) * curved).rounded())
    }

    public static func hardwareDDCToSlider(_ ddc: Int, perceptual: Bool = true, preventBlackout: Bool = true) -> Double {
        let minPct = preventBlackout ? sdrSafeMinPercent : 0.0
        let v = max(minPct, min(100.0, Double(ddc)))
        let norm = (v - minPct) / (100.0 - minPct)
        return perceptual ? pow(norm, 1.0 / 1.45) : norm
    }

    /// 笔记本屏幕防黑屏映射：滑块到底 0.0 仍停在 builtInSafeMin (10%) 余度，绝不黑屏
    public static func sliderToBuiltIn(_ slider: Double, preventBlackout: Bool) -> Float {
        let s = max(0.0, min(1.0, slider))
        guard preventBlackout else { return Float(s) }
        return Float(builtInSafeMin + (1.0 - builtInSafeMin) * s)
    }

    public static func builtInToSlider(_ raw: Float, preventBlackout: Bool) -> Double {
        let r = max(0.0, min(1.0, Double(raw)))
        guard preventBlackout else { return r }
        if r <= builtInSafeMin + 1e-5 { return 0.0 }
        return max(0.0, min(1.0, (r - builtInSafeMin) / (1.0 - builtInSafeMin)))
    }
}

/// 线程安全、零死锁的高频写入合并器（专治滑块快速拖动 I2C 积压与重入崩溃）
/// 设计保证：stateLock 仅用于微秒级读写 pending 字典，绝对不在持锁期间执行任何 I/O 或同步派发
public final class CoalescedWorker<Key: Hashable & Sendable, Value: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private let ioQueue: DispatchQueue
    private var pending: [Key: Value] = [:]
    private var isDraining = false
    private let handler: @Sendable (Key, Value) -> Void

    public init(label: String, handler: @escaping @Sendable (Key, Value) -> Void) {
        self.ioQueue = DispatchQueue(label: label, qos: .userInitiated)
        self.handler = handler
    }

    public func submit(key: Key, value: Value) {
        lock.lock()
        pending[key] = value
        let shouldStart = !isDraining
        if shouldStart { isDraining = true }
        lock.unlock()

        if shouldStart {
            ioQueue.async { [weak self] in
                self?.drainLoop()
            }
        }
    }

    private func drainLoop() {
        while true {
            lock.lock()
            let nextPair = pending.first
            if let (k, _) = nextPair {
                pending.removeValue(forKey: k)
            } else {
                isDraining = false
            }
            lock.unlock()

            guard let (key, value) = nextPair else { return }
            handler(key, value)
        }
    }
}

/// 多屏统一亮度、色彩与场景核心引擎
public final class LumaEngine: @unchecked Sendable {
    public let bridge: DisplayBridge
    public let ddcPool: DDCChannelPool

    public var usePerceptualSDRCurve: Bool = true
    public var preventBuiltInBlackout: Bool = true

    private struct WriteKey: Hashable, Sendable {
        let displayID: CGDirectDisplayID
        let kind: Int // 0 = brightness, 1 = volume
    }

    private lazy var ddcWriter: CoalescedWorker<WriteKey, Int> = CoalescedWorker(
        label: "com.lumabar.coalesced.ddc"
    ) { [weak self] key, value in
        guard let self, let channel = self.ddcPool.channel(for: key.displayID) else { return }
        if key.kind == 0 {
            let via99 = channel.profile.usesTitan99Protocol
            try? channel.writeSync(code: MonitorVCP.brightness, value: UInt16(max(0, min(100, value))), via99: via99, verify: false)
        } else if key.kind == 1 {
            try? channel.writeSync(code: MonitorVCP.volumePlain, value: UInt16(max(0, min(100, value))), via99: false, verify: false)
        }
    }

    public init(bridge: DisplayBridge = DisplayBridge(), ddcPool: DDCChannelPool = DDCChannelPool()) {
        self.bridge = bridge
        self.ddcPool = ddcPool
    }

    public func activePipeline(for display: DisplayInfo) -> BrightnessPipelineMode {
        if display.isBuiltIn {
            return .builtInSafeNative
        }
        if display.isHDREnabled && display.canUseNativeBrightness {
            return .nativeHDRReference
        }
        if let ch = ddcPool.channel(for: display.id), ch.isAvailableFast {
            return .hardwareDDC
        }
        return .nativeHDRReference
    }

    /// 零阻塞设置任意显示器亮度（主线程安全，绝不卡顿不死锁）
    @discardableResult
    public func setBrightness(for display: DisplayInfo, slider: Double, clearGammaIfNeeded: Bool = false) -> (mode: BrightnessPipelineMode, hardwarePercent: Int?) {
        let clamped = max(0.0, min(1.0, slider))
        let mode = activePipeline(for: display)

        switch mode {
        case .builtInSafeNative:
            let safeVal = BrightnessCurve.sliderToBuiltIn(clamped, preventBlackout: preventBuiltInBlackout)
            bridge.setNativeBrightness(displayID: display.id, value: safeVal)
            return (.builtInSafeNative, nil)

        case .nativeHDRReference:
            if clearGammaIfNeeded {
                bridge.restoreCleanGamma()
            }
            let ds = BrightnessCurve.sliderToNativeHDR(clamped)
            bridge.setNativeBrightness(displayID: display.id, value: ds)
            return (.nativeHDRReference, nil)

        case .hardwareDDC:
            if clearGammaIfNeeded {
                bridge.restoreCleanGamma()
            }
            let hw = BrightnessCurve.sliderToHardwareDDC(clamped, perceptual: usePerceptualSDRCurve, preventBlackout: preventBuiltInBlackout)
            ddcWriter.submit(key: WriteKey(displayID: display.id, kind: 0), value: hw)
            return (.hardwareDDC, hw)
        }
    }

    /// 零阻塞设置外接屏音量
    public func setVolume(for displayID: CGDirectDisplayID, percent: Int) {
        ddcWriter.submit(key: WriteKey(displayID: displayID, kind: 1), value: max(0, min(100, percent)))
    }

    /// 后台执行一键色彩场景切换（联动 HDR + ColorSync ICC + 硬件私有/标准 OSD + 舒适亮度）
    public func applyPreset(_ preset: ColorModePreset, on display: DisplayInfo) {
        bridge.restoreCleanGamma()

        let currentHDR = bridge.isHDREnabled(displayID: display.id)
        if currentHDR != preset.macHDREnabled {
            bridge.setHDREnabled(displayID: display.id, enabled: preset.macHDREnabled)
            // 等待显示器信号完成 SDR/HDR 握手
            Thread.sleep(forTimeInterval: 1.35)
            let updatedDisplays = bridge.listDisplays(includeNits: false)
            ddcPool.refreshChannels(for: updatedDisplays)
        }

        bridge.setColorProfile(displayID: display.id, choice: preset.colorProfile)

        if let ch = ddcPool.channel(for: display.id), ch.isAvailableFast {
            _ = ch.settleSync()
            if ch.profile.usesTitan99Protocol {
                applyTitanHardwarePreset(preset, channel: ch)
            } else if let ct = preset.mccsColorTemp, !preset.macHDREnabled {
                try? ch.writeSync(code: MonitorVCP.colorTemp, value: ct, via99: false, verify: false)
            }
        }

        if let targetSlider = preset.suggestedSlider {
            if preset.macHDREnabled {
                bridge.restoreCleanGamma()
                let ds = BrightnessCurve.sliderToNativeHDR(targetSlider)
                bridge.setNativeBrightness(displayID: display.id, value: ds)
            } else if let ch = ddcPool.channel(for: display.id), ch.isAvailableFast {
                let hw = BrightnessCurve.sliderToHardwareDDC(targetSlider, perceptual: usePerceptualSDRCurve)
                try? ch.writeSync(code: MonitorVCP.brightness, value: UInt16(hw), via99: ch.profile.usesTitan99Protocol, verify: true)
            }
        }
        bridge.restoreCleanGamma()
    }

    private func applyTitanHardwarePreset(_ preset: ColorModePreset, channel: DDCChannel) {
        if preset.macHDREnabled {
            if let hdr = preset.titanHDRMode {
                try? channel.writeSync(code: MonitorVCP.titanHDRMode, value: hdr.rawValue, via99: true, verify: true)
                Thread.sleep(forTimeInterval: 0.2)
            }
            if let ld = preset.titanLocalDimming {
                try? channel.writeSync(code: MonitorVCP.titanLocalDimming, value: ld.rawValue, via99: true, verify: true)
            }
        } else {
            if let hdr = preset.titanHDRMode {
                try? channel.writeSync(code: MonitorVCP.titanHDRMode, value: hdr.rawValue, via99: true, verify: false)
                Thread.sleep(forTimeInterval: 0.15)
            }
            if let pm = preset.titanPictureMode {
                try? channel.writeSync(code: MonitorVCP.titanPictureMode, value: pm.rawValue, via99: true, verify: true)
                Thread.sleep(forTimeInterval: 0.3)
            }
            if let ld = preset.titanLocalDimming {
                try? channel.writeSync(code: MonitorVCP.titanLocalDimming, value: ld.rawValue, via99: true, verify: true)
            }
            if let g = preset.titanGamma {
                try? channel.writeSync(code: MonitorVCP.titanGamma, value: g.rawValue, via99: true, verify: true)
            }
            if let ct = preset.mccsColorTemp {
                try? channel.writeSync(code: MonitorVCP.colorTemp, value: ct, via99: true, verify: false)
            }
        }
    }
}
