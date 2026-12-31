import Testing
import Foundation
import MonitorLuxAudioBridgeC
@testable import MonitorLuxCore

@Suite("MonitorLuxCore 协议、社区 JSON 配置库、并发安全与多屏曲线测试")
struct MonitorLuxCoreTests {
    @Test("DDC GET/SET 帧校验和准确")
    func ddcFrameEncoding() {
        #expect(DDCFrameCodec.encodeGet(code: 0x10) == [0x82, 0x01, 0x10, 0xAC])
        #expect(DDCFrameCodec.encodeGet(code: 0x99) == [0x82, 0x01, 0x99, 0x25])
        #expect(DDCFrameCodec.encodeSet(code: 0x47, value: 6) == [0x84, 0x03, 0x47, 0x00, 0x06, 0xF9])
    }

    @Test("通用外接屏优先开箱即用，同时精准匹配社区特调配置档")
    func profileRegistryResolution() {
        let registry = MonitorProfileRegistry()

        // 任意主流外接显示器自动回落标准 DDC/CI 通用配置档
        let dell = registry.resolve(name: "DELL U2723QE", vendorID: 4268, productID: 41502, isBuiltIn: false)
        #expect(dell.id == "generic-external")
        #expect(!dell.usesMstar99Protocol)
        #expect(ColorModePreset.presets(for: dell).count == 3)

        let lg = registry.resolve(name: "LG HDR 4K", vendorID: 7789, productID: 23310, isBuiltIn: false)
        #expect(lg.id == "generic-external")

        // 社区验证特调配置档精准匹配
        let titan = registry.resolve(name: "P275MV MAX", vendorID: 12547, productID: 37090, isBuiltIn: false)
        #expect(titan.id == "titan-army-p275mv-max")
        #expect(titan.usesMstar99Protocol)
        #expect(titan.ddc.muteValue == 0)
        #expect(ColorModePreset.presets(for: titan).count == 3)

        let aoc = registry.resolve(name: "U27U2D", vendorID: 1507, productID: 9987, isBuiltIn: false)
        #expect(aoc.id == "aoc-u27u2dp")
        #expect(!aoc.usesMstar99Protocol)
        #expect(aoc.ddc.muteValue == 2)

        let builtIn = registry.resolve(name: "Built-in Retina Display", vendorID: 1552, productID: 41042, isBuiltIn: true)
        #expect(builtIn.id == "apple-built-in")
    }

    @Test("仓库 profiles/*.json 全部合法可解码且支持用户目录热加载")
    func repoAndUserProfileJSONValidation() throws {
        let root = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let profilesDir = root.appendingPathComponent("profiles", isDirectory: true)
        let loaded = MonitorProfileRegistry.loadProfiles(in: profilesDir)
        #expect(loaded.count >= 2)
        #expect(loaded.contains(where: { $0.id == "titan-army-p275mv-max" }))
        #expect(loaded.contains(where: { $0.id == "aoc-u27u2dp" }))

        // 验证自定义社区 JSON 文件可无编译加载并匹配
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("monitorlux-test-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmp) }

        let customJSON = """
        {
          "schema": 1,
          "id": "ktc-m27p20-pro",
          "displayName": "KTC M27P20 Pro",
          "badge": "MiniLED",
          "vendor": "KTC",
          "match": { "vendorIDs": [11875], "productIDs": [2720], "nameContains": ["M27P20"] },
          "ddc": { "protocol": "standard-mccs", "minGapMs": 60, "replyDelayMs": 40, "retryWaitMs": 150, "muteValue": 2, "unmuteValue": 1, "forbiddenWriteCodes": ["0xF0"], "plainOnlyCodes": [] },
          "presets": []
        }
        """
        try Data(customJSON.utf8).write(to: tmp.appendingPathComponent("ktc.json"))
        let customRegistry = MonitorProfileRegistry(extraDirectories: [tmp])
        let ktc = customRegistry.resolve(name: "M27P20 Pro", vendorID: 11875, productID: 2720, isBuiltIn: false)
        #expect(ktc.id == "ktc-m27p20-pro")
        // 预设留空时自动回退标准 3 档 P3 / sRGB / HDR
        #expect(ColorModePreset.presets(for: ktc).count == 3)
    }

    @Test("doctor 导出模板合法且可直接回读")
    func doctorExportTemplateRoundtrip() throws {
        let info = DisplayInfo(
            id: 42,
            name: "ASUS ProArt PA279CRV",
            vendorID: 1555,
            productID: 9999,
            isBuiltIn: false,
            quirkProfile: .genericExternal,
            supportsHDR: true,
            isHDREnabled: false,
            canUseNativeBrightness: true,
            currentNativeBrightness: nil,
            currentNits: nil,
            edrPotentialMax: 2.0,
            gammaScaleMax: 1.0,
            currentProfileChoice: .displayP3,
            currentProfileName: "Display P3"
        )
        let data = MonitorProfileRegistry.exportProfileTemplate(for: info)
        let decoded = try MonitorProfileRegistry.decodeProfile(from: data)
        #expect(decoded.id == "asus-proart-pa279crv")
        #expect(decoded.match.vendorIDs == [1555])
        #expect(decoded.match.productIDs == [9999])
    }

    @Test("危险寄存器安全护栏")
    func dangerousWriteGuards() {
        let registry = MonitorProfileRegistry()
        let titan = registry.resolve(name: "P275MV MAX", vendorID: 12547, productID: 0, isBuiltIn: false)
        let generic = MonitorQuirkProfile.genericExternal

        #expect(MonitorVCP.validateWrite(code: 0xF0, value: 1, profile: titan) != nil)
        #expect(MonitorVCP.validateWrite(code: 0x22, value: 0, profile: titan) != nil)
        #expect(MonitorVCP.validateWrite(code: 0xD6, value: 5, profile: generic) != nil)
        #expect(MonitorVCP.validateWrite(code: 0x10, value: 50, profile: generic) == nil)
        #expect(MonitorVCP.validateWrite(code: 0x22, value: 0x12, profile: titan) == nil)
    }

    @Test("笔记本最低亮度防黑屏余度与 SDR 暗室深度延伸曲线")
    func builtInBlackoutPreventionAndSDRDeepDimming() {
        // MacBook 内置屏防黑屏余度 (0.08 ≈ 2.84 nits，绝不黑屏)
        let minVal = BrightnessCurve.sliderToBuiltIn(0.0, preventBlackout: true)
        #expect(minVal >= 0.079 && minVal <= 0.085)
        #expect(BrightnessCurve.builtInToSlider(minVal, preventBlackout: true) == 0.0)
        #expect(BrightnessCurve.sliderToBuiltIn(1.0, preventBlackout: true) == 1.0)
        #expect(BrightnessCurve.sliderToBuiltIn(0.0, preventBlackout: false) == 0.0)

        // SDR 外接屏两段式无缝深度调暗（解决 AOC Nano IPS Black 硬件 0% 仍刺眼）
        let low = BrightnessCurve.sliderToSDRCombined(0.0, perceptual: true, deepDimming: true)
        #expect(low.hardwareDDC == 0)
        #expect(abs(Double(low.lutScale) - BrightnessCurve.sdrMinLUTScale) < 0.01)

        let split = BrightnessCurve.sliderToSDRCombined(BrightnessCurve.sdrHardwareSplit, perceptual: true, deepDimming: true)
        #expect(split.hardwareDDC == 0)
        #expect(abs(split.lutScale - 1.0) < 0.001)

        let high = BrightnessCurve.sliderToSDRCombined(1.0, perceptual: true, deepDimming: true)
        #expect(high.hardwareDDC == 100)
        #expect(high.lutScale == 1.0)

        // 暗室区和硬件区全段双向可逆
        for i in 0...20 {
            let s = Double(i) / 20.0
            let c = BrightnessCurve.sliderToSDRCombined(s, perceptual: true, deepDimming: true)
            let back = BrightnessCurve.sdrCombinedToSlider(hardwareDDC: c.hardwareDDC, lutScale: c.lutScale, perceptual: true, deepDimming: true)
            #expect(abs(back - s) < 0.03)
        }
    }

    @Test("HDR 与 SDR 滑块全程有效且超低暗室白点可逆")
    func hdrAndSdrCurves() {
        #expect(BrightnessCurve.sliderToNativeHDR(0.0) <= 0.025)
        for i in 0...10 {
            let s = Double(i) / 10.0
            let ds = BrightnessCurve.sliderToNativeHDR(s)
            let back = BrightnessCurve.nativeHDRToSlider(ds)
            #expect(abs(back - s) < 0.01)
        }
        #expect(BrightnessCurve.sliderToHardwareDDC(0.0, deepDimming: false) == 0)
        #expect(BrightnessCurve.sliderToHardwareDDC(1.0, deepDimming: false) == 100)
    }

    private final class StressRecorder: @unchecked Sendable {
        private let lock = NSLock()
        private var _lastWritten = -1
        private var _callCount = 0

        func record(_ value: Int) -> Bool {
            lock.lock()
            defer { lock.unlock() }
            _lastWritten = value
            _callCount += 1
            return value == 99
        }

        func snapshot() -> (last: Int, count: Int) {
            lock.lock()
            defer { lock.unlock() }
            return (_lastWritten, _callCount)
        }
    }

    @Test("高频滑块并发拖动 CoalescedWorker 零死锁不闪退且收敛到最终值")
    func coalescedWorkerStressNoDeadlock() {
        let recorder = StressRecorder()
        let sem = DispatchSemaphore(value: 0)

        let worker = CoalescedWorker<Int, Int>(label: "test.stress.worker") { _, value in
            usleep(2_000)
            if recorder.record(value) { sem.signal() }
        }

        for v in 0...99 {
            worker.submit(key: 1, value: v)
        }

        let waitResult = sem.wait(timeout: .now() + 3.0)
        #expect(waitResult == .success)

        let snap = recorder.snapshot()
        #expect(snap.last == 99)
        #expect(snap.count < 50)
    }

    @Test("虚拟代理声卡听感增益曲线与外接屏音频匹配过滤")
    func virtualAudioGainAndDeviceMatching() {
        #expect(AudioProxyBridge.perceptualGain(forScalar: 0.0, muted: false) == 0.0)
        #expect(AudioProxyBridge.perceptualGain(forScalar: 0.5, muted: true) == 0.0)
        #expect(AudioProxyBridge.perceptualGain(forScalar: 1.0, muted: false) == 1.0)
        let mid = AudioProxyBridge.perceptualGain(forScalar: 0.5, muted: false)
        #expect(mid > 0.20 && mid < 0.30)

        let ext = DisplayInfo(
            id: 2,
            name: "P275MV MAX",
            vendorID: 12547,
            productID: 37090,
            isBuiltIn: false,
            quirkProfile: .genericExternal,
            supportsHDR: true,
            isHDREnabled: true,
            canUseNativeBrightness: true,
            currentNativeBrightness: 0.7,
            currentNits: 160,
            edrPotentialMax: 4.0,
            gammaScaleMax: 1.0,
            currentProfileChoice: .displayP3,
            currentProfileName: "Factory Default"
        )

        // 物理 DP 外接屏（无原生音量）应命中
        let dpMon = AudioOutputDeviceInfo(deviceID: 83, uid: "DP-1", name: "P275MV MAX", transportType: 0x64707274, nativeVolumeSettable: false)
        #expect(AudioOutputDetector.matchExternalDisplayID(for: dpMon, among: [ext]) == 2)

        // MonitorLux 虚拟声卡自身绝不重复匹配为物理外接屏（防死循环）
        let virtualDev = AudioOutputDeviceInfo(deviceID: 99, uid: AudioProxyBridge.virtualDeviceUID, name: "P275MV MAX (MonitorLux)", transportType: 0x76697274, nativeVolumeSettable: true)
        #expect(AudioOutputDetector.matchExternalDisplayID(for: virtualDev, among: [ext]) == nil)

        // 内置扬声器 / 蓝牙耳机绝不误拦截
        let builtIn = AudioOutputDeviceInfo(deviceID: 71, uid: "BuiltInSpeakerDevice", name: "MacBook Air扬声器", transportType: 0x626C746E, nativeVolumeSettable: true)
        #expect(AudioOutputDetector.matchExternalDisplayID(for: builtIn, among: [ext]) == nil)
    }

    @Test("DSP 死区内 1:1 整数位精确无损透传（最大误差 == 0.0）")
    func dspBitPerfectPassthrough() {
        let dsp = UnsafeMutablePointer<MLXBridgeDSPState>.allocate(capacity: 1)
        defer { dsp.deallocate() }
        mlx_bridge_dsp_init(dsp, 48_000.0)

        let totalFrames = 4096
        var input = [Float](repeating: 0, count: totalFrames * 2)
        for i in 0..<totalFrames {
            let s = sinf(2.0 * .pi * 1000.0 * Float(i) / 48_000.0)
            let impulse: Float = (i % 257 == 0) ? 0.5 : 0.0
            input[i * 2] = max(-1.0, min(1.0, s * 0.6 + impulse))
            input[i * 2 + 1] = max(-1.0, min(1.0, -s * 0.4 + impulse * 0.5))
        }

        // 先灌入 1536 帧达到目标水位，然后按 512 帧分块一边供数一边渲染
        let block = 512
        var out = [Float](repeating: 0, count: block * 2)
        var pushed = 0
        var rendered = 0

        input.withUnsafeBufferPointer { buf in
            let initPush = 1536
            mlx_bridge_dsp_push(dsp, buf.baseAddress!, UInt32(initPush))
            pushed = initPush

            // 先消耗 1 个块走完 128 采样淡入包络，后续块应严格 bit-exact
            mlx_bridge_dsp_render(dsp, &out, UInt32(block), false)
            rendered += block

            var maxErr: Float = 0.0
            while rendered + block <= totalFrames - 16 {
                let toPush = min(block, totalFrames - pushed)
                if toPush > 0 {
                    mlx_bridge_dsp_push(dsp, buf.baseAddress! + pushed * 2, UInt32(toPush))
                    pushed += toPush
                }
                mlx_bridge_dsp_render(dsp, &out, UInt32(block), false)
                for i in 0..<(block * 2) {
                    let expected = input[rendered * 2 + i]
                    let err = fabsf(out[i] - expected)
                    if err > maxErr { maxErr = err }
                }
                rendered += block
            }
            #expect(maxErr == 0.0)
            #expect(mlx_bridge_dsp_underrun_count(dsp) == 0)
            #expect(dsp.pointee.bitPerfectBlocks > 0)
            #expect(dsp.pointee.interpolatedBlocks == 0)
        }
    }

    @Test("DSP 死区抵御 10ms 批拉锯齿波动，倍速始终锁定 1.0")
    func dspDeadbandRejectsSawtoothJitter() {
        let dsp = UnsafeMutablePointer<MLXBridgeDSPState>.allocate(capacity: 1)
        defer { dsp.deallocate() }
        mlx_bridge_dsp_init(dsp, 48_000.0)

        let block = 512
        let zeros = [Float](repeating: 0.25, count: 1600 * 2)
        var out = [Float](repeating: 0, count: block * 2)

        zeros.withUnsafeBufferPointer { buf in
            // 初始灌入 1536 帧
            mlx_bridge_dsp_push(dsp, buf.baseAddress!, 1536)
            for cycle in 0..<20 {
                // 模拟 ±300 帧锯齿水位波动（保持在 ±384 帧死区内）
                if cycle % 2 == 0 {
                    mlx_bridge_dsp_push(dsp, buf.baseAddress!, 768)
                } else {
                    mlx_bridge_dsp_push(dsp, buf.baseAddress!, 256)
                }
                mlx_bridge_dsp_render(dsp, &out, UInt32(block), false)
                #expect(dsp.pointee.lastRate == 1.0)
            }
        }
        #expect(dsp.pointee.interpolatedBlocks == 0)
    }

    @Test("DSP 8 抽头 Blackman-Sinc 插值在 12 kHz 高频远优于线性插值且直流单位增益准确")
    func dspBlackmanSincPreservesHighFrequencies() {
        let dsp = UnsafeMutablePointer<MLXBridgeDSPState>.allocate(capacity: 1)
        defer { dsp.deallocate() }
        mlx_bridge_dsp_init(dsp, 48_000.0)

        let freq: Double = 12_000.0
        let sr: Double = 48_000.0
        let totalFrames = 4096
        var input = [Float](repeating: 0, count: totalFrames * 2)
        for i in 0..<totalFrames {
            let v = Float(sin(2.0 * .pi * freq * Double(i) / sr))
            input[i * 2] = v
            input[i * 2 + 1] = v
        }

        let block = 512
        var out = [Float](repeating: 0, count: block * 2)
        input.withUnsafeBufferPointer { buf in
            mlx_bridge_dsp_push(dsp, buf.baseAddress!, UInt32(totalFrames))
            // 跳过淡入
            mlx_bridge_dsp_render(dsp, &out, UInt32(block), false)
            // 强制半采样小数偏移并保持 rate == 1.0 验证 8-tap Blackman-Sinc 精度
            let baseOffset = 520.5
            dsp.pointee.readPos = baseOffset
            dsp.pointee.forceReadOffsetForTest = true
            mlx_bridge_dsp_render(dsp, &out, UInt32(block), false)

            var sincMSE: Double = 0.0
            var linearMSE: Double = 0.0
            for i in 0..<block {
                let exactPos = baseOffset + Double(i)
                let expected = sin(2.0 * .pi * freq * exactPos / sr)
                let sincErr = Double(out[i * 2]) - expected
                sincMSE += sincErr * sincErr

                let i0 = Int(floor(exactPos))
                let frac = exactPos - Double(i0)
                let lin = Double(input[i0 * 2]) * (1.0 - frac) + Double(input[(i0 + 1) * 2]) * frac
                let linErr = lin - expected
                linearMSE += linErr * linErr
            }
            sincMSE /= Double(block)
            linearMSE /= Double(block)

            #expect(dsp.pointee.interpolatedBlocks > 0)
            #expect(sincMSE < linearMSE * 0.05)
        }

        // 校验直流单位增益（归一化误差 < 1e-5）
        mlx_bridge_dsp_init(dsp, 48_000.0)
        let dc = [Float](repeating: 0.75, count: 4096 * 2)
        dc.withUnsafeBufferPointer { buf in
            mlx_bridge_dsp_push(dsp, buf.baseAddress!, 4096)
            mlx_bridge_dsp_render(dsp, &out, UInt32(block), false)
            dsp.pointee.readPos = 520.37
            dsp.pointee.forceReadOffsetForTest = true
            mlx_bridge_dsp_render(dsp, &out, UInt32(block), false)
            for i in 0..<(block * 2) {
                #expect(fabsf(out[i] - 0.75) < 1e-5)
            }
        }
    }

    @Test("DSP 死区内精准整数着陆消除 47 Hz FM 抖动极限环并保持 6 kHz 严格无损")
    func dspDeadbandExactIntegerLandingNoFlutter() {
        let initialFracs: [Double] = [0.05, 0.37, 0.93]
        let block = 512
        let sr = 48_000.0
        let totalFrames = 24_576
        var input = [Float](repeating: 0, count: totalFrames * 2)
        for i in 0..<totalFrames {
            let v = Float(0.5 * sin(2.0 * .pi * 6_000.0 * Double(i) / sr))
            input[i * 2] = v
            input[i * 2 + 1] = -v
        }

        for initFrac in initialFracs {
            let dsp = UnsafeMutablePointer<MLXBridgeDSPState>.allocate(capacity: 1)
            defer { dsp.deallocate() }
            mlx_bridge_dsp_init(dsp, sr)

            var out = [Float](repeating: 0, count: block * 2)
            input.withUnsafeBufferPointer { buf in
                let initPush = 1536
                mlx_bridge_dsp_push(dsp, buf.baseAddress!, UInt32(initPush))
                var pushed = initPush

                // 跳过淡入
                mlx_bridge_dsp_render(dsp, &out, UInt32(block), false)
                pushed += block
                mlx_bridge_dsp_push(dsp, buf.baseAddress! + (pushed - block) * 2, UInt32(block))

                // 模拟带着小数相位重新进入死区
                dsp.pointee.readPos = floor(dsp.pointee.readPos) + initFrac
                dsp.pointee.smoothedFill = dsp.pointee.targetFill
                dsp.pointee.isCorrectingDrift = false

                var signFlips = 0
                var prevSign = 0
                var convergedAt = -1
                for step in 1...8 {
                    mlx_bridge_dsp_render(dsp, &out, UInt32(block), false)
                    let diff = dsp.pointee.lastRate - 1.0
                    let sign = diff > 1e-12 ? 1 : (diff < -1e-12 ? -1 : 0)
                    if sign != 0 && prevSign != 0 && sign != prevSign {
                        signFlips += 1
                    }
                    if sign != 0 { prevSign = sign }

                    let remFrac = dsp.pointee.readPos - floor(dsp.pointee.readPos)
                    if remFrac == 0.0 && dsp.pointee.lastRate == 1.0 && convergedAt < 0 {
                        convergedAt = step
                    }
                    mlx_bridge_dsp_push(dsp, buf.baseAddress! + pushed * 2, UInt32(block))
                    pushed += block
                }

                #expect(convergedAt > 0 && convergedAt <= 6)
                #expect(signFlips == 0)

                // 收敛后连续渲染 32 块 6 kHz 信号，必须全程 1:1 位精确无损
                let interpBefore = dsp.pointee.interpolatedBlocks
                var maxErr: Float = 0.0
                for _ in 0..<32 {
                    let expectedIdx = Int(dsp.pointee.readPos)
                    mlx_bridge_dsp_render(dsp, &out, UInt32(block), false)
                    for i in 0..<(block * 2) {
                        let e = fabsf(out[i] - input[expectedIdx * 2 + i])
                        if e > maxErr { maxErr = e }
                    }
                    if pushed + block <= totalFrames {
                        mlx_bridge_dsp_push(dsp, buf.baseAddress! + pushed * 2, UInt32(block))
                        pushed += block
                    }
                }
                #expect(dsp.pointee.interpolatedBlocks == interpBefore)
                #expect(maxErr == 0.0)
            }
        }
    }

    @Test("DSP 施密特触发迟滞死区在 600 秒 +50 ppm 时钟漂移下保持 >90% 位精确")
    func dspHysteresisHighBitPerfectRatioUnderClockDrift() {
        let dsp = UnsafeMutablePointer<MLXBridgeDSPState>.allocate(capacity: 1)
        defer { dsp.deallocate() }
        mlx_bridge_dsp_init(dsp, 48_000.0)

        let block = 512
        let totalBlocks = 56_250 // 600 seconds @ 48 kHz
        let silence = [Float](repeating: 0.125, count: 1600 * 2)
        var out = [Float](repeating: 0, count: block * 2)
        var fractionalAccum = 0.0
        let driftPerBlock = Double(block) * 50e-6 // +50 ppm

        silence.withUnsafeBufferPointer { buf in
            mlx_bridge_dsp_push(dsp, buf.baseAddress!, 1536)
            for _ in 0..<totalBlocks {
                fractionalAccum += Double(block) + driftPerBlock
                let pushFrames = Int(floor(fractionalAccum))
                fractionalAccum -= Double(pushFrames)
                if pushFrames > 0 {
                    mlx_bridge_dsp_push(dsp, buf.baseAddress!, UInt32(pushFrames))
                }
                mlx_bridge_dsp_render(dsp, &out, UInt32(block), false)
            }
        }

        let bp = Double(dsp.pointee.bitPerfectBlocks)
        let interp = Double(dsp.pointee.interpolatedBlocks)
        let total = bp + interp
        let ratio = (total > 0) ? (bp / total) : 0.0

        #expect(mlx_bridge_dsp_underrun_count(dsp) == 0)
        #expect(ratio > 0.90)
    }

    @Test("DSP Blackman-Sinc 输出限幅消除满幅瞬态过冲削波")
    func dspSincClampPreventsFullScaleTransientClipping() {
        let dsp = UnsafeMutablePointer<MLXBridgeDSPState>.allocate(capacity: 1)
        defer { dsp.deallocate() }
        mlx_bridge_dsp_init(dsp, 48_000.0)

        let block = 512
        let totalFrames = 4096
        var input = [Float](repeating: 0, count: totalFrames * 2)
        for i in 0..<totalFrames {
            // 经典满幅阶跃方波 (-0.99, -0.99, +0.99, +0.99)，未限幅的 Catmull-Rom 会过冲至 1.2375
            let v: Float = ((i / 2) % 2 == 0) ? -0.99 : 0.99
            input[i * 2] = v
            input[i * 2 + 1] = v
        }

        var out = [Float](repeating: 0, count: block * 2)
        input.withUnsafeBufferPointer { buf in
            mlx_bridge_dsp_push(dsp, buf.baseAddress!, UInt32(totalFrames))
            // 跳过淡入
            mlx_bridge_dsp_render(dsp, &out, UInt32(block), false)
            dsp.pointee.readPos = 520.5
            dsp.pointee.forceReadOffsetForTest = true
            mlx_bridge_dsp_render(dsp, &out, UInt32(block), false)
        }

        var maxAbs: Float = 0.0
        var clipped = 0
        for s in out {
            let a = fabsf(s)
            if a > maxAbs { maxAbs = a }
            if a > 1.0 { clipped += 1 }
        }
        #expect(clipped == 0)
        #expect(maxAbs <= 1.0)
    }

    @Test("DSP 欠载平滑淡出无咔哒跳变且准确统计欠载次数")
    func dspUnderrunFadeOutNoClick() {
        let dsp = UnsafeMutablePointer<MLXBridgeDSPState>.allocate(capacity: 1)
        defer { dsp.deallocate() }
        mlx_bridge_dsp_init(dsp, 48_000.0)

        let block = 512
        let dc = [Float](repeating: 0.8, count: 1536 * 2)
        var out = [Float](repeating: 0, count: block * 2)

        dc.withUnsafeBufferPointer { buf in
            mlx_bridge_dsp_push(dsp, buf.baseAddress!, 1536)
            // 正常播放 2 块（跳过淡入，lastOut 稳定在 0.8）
            mlx_bridge_dsp_render(dsp, &out, UInt32(block), false)
            mlx_bridge_dsp_render(dsp, &out, UInt32(block), false)
            #expect(abs(out[(block - 1) * 2] - 0.8) < 0.01)

            // 停止供数后，剩余帧数 < 512 + 4，应触发平滑欠载淡出
            mlx_bridge_dsp_render(dsp, &out, UInt32(block), false)
            #expect(out[0] > 0.7 && out[0] < 0.8)
            var maxStep: Float = 0.0
            for i in 1..<block {
                let step = fabsf(out[i * 2] - out[(i - 1) * 2])
                if step > maxStep { maxStep = step }
            }
            #expect(maxStep < 0.05)
            #expect(out[(block - 1) * 2] == 0.0)
            #expect(mlx_bridge_dsp_push(dsp, buf.baseAddress!, 1) == 1)
            #expect(mlx_bridge_dsp_underrun_count(dsp) == 1)
        }
    }
}
