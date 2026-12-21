import Testing
import Foundation
@testable import LumaCore

@Suite("LumaCore 协议、并发安全与多屏曲线测试")
struct LumaCoreTests {
    @Test("DDC GET/SET 帧校验和准确")
    func ddcFrameEncoding() {
        #expect(DDCFrameCodec.encodeGet(code: 0x10) == [0x82, 0x01, 0x10, 0xAC])
        #expect(DDCFrameCodec.encodeGet(code: 0x99) == [0x82, 0x01, 0x99, 0x25])
        #expect(DDCFrameCodec.encodeSet(code: 0x47, value: 6) == [0x84, 0x03, 0x47, 0x00, 0x06, 0xF9])
    }

    @Test("准确识别泰坦 P275MV MAX 与 AOC U27U2DP Ultra 驱动档")
    func vendorProfileDetection() {
        let titan = DisplayVendorProfile.detect(name: "P275MV MAX", vendorID: 12547, productID: 37090, isBuiltIn: false)
        #expect(titan == .titanArmyP275MV)
        #expect(titan.usesTitan99Protocol)

        let aoc1 = DisplayVendorProfile.detect(name: "U27U2D", vendorID: 1507, productID: 9987, isBuiltIn: false)
        let aoc2 = DisplayVendorProfile.detect(name: "AOC U27U2DP", vendorID: 1507, productID: 9987, isBuiltIn: false)
        #expect(aoc1 == .aocU27U2DP)
        #expect(aoc2 == .aocU27U2DP)
        #expect(!aoc1.usesTitan99Protocol)

        let builtIn = DisplayVendorProfile.detect(name: "Built-in Retina Display", vendorID: 1552, productID: 41042, isBuiltIn: true)
        #expect(builtIn == .appleBuiltIn)
    }

    @Test("危险寄存器安全护栏")
    func dangerousWriteGuards() {
        #expect(MonitorVCP.validateWrite(code: 0xF0, value: 1, profile: .titanArmyP275MV) != nil)
        #expect(MonitorVCP.validateWrite(code: 0x22, value: 0, profile: .titanArmyP275MV) != nil)
        #expect(MonitorVCP.validateWrite(code: 0xD6, value: 5, profile: .aocU27U2DP) != nil)
        #expect(MonitorVCP.validateWrite(code: 0x10, value: 50, profile: .aocU27U2DP) == nil)
        #expect(MonitorVCP.validateWrite(code: 0x22, value: 0x12, profile: .titanArmyP275MV) == nil)
    }

    @Test("笔记本与外接屏最低亮度防黑屏余度保护")
    func builtInBlackoutPrevention() {
        let minVal = BrightnessCurve.sliderToBuiltIn(0.0, preventBlackout: true)
        #expect(minVal >= 0.099)
        #expect(BrightnessCurve.builtInToSlider(minVal, preventBlackout: true) == 0.0)
        #expect(BrightnessCurve.sliderToBuiltIn(1.0, preventBlackout: true) == 1.0)
        #expect(BrightnessCurve.sliderToBuiltIn(0.0, preventBlackout: false) == 0.0)
        #expect(BrightnessCurve.sliderToHardwareDDC(0.0, preventBlackout: true) == 5)
        #expect(BrightnessCurve.sliderToHardwareDDC(1.0, preventBlackout: true) == 100)
    }

    @Test("HDR 与 SDR 滑块全程有效且双向可逆")
    func hdrAndSdrCurves() {
        for i in 0...10 {
            let s = Double(i) / 10.0
            let ds = BrightnessCurve.sliderToNativeHDR(s)
            let back = BrightnessCurve.nativeHDRToSlider(ds)
            #expect(abs(back - s) < 0.01)
        }
        #expect(BrightnessCurve.sliderToHardwareDDC(0.0, preventBlackout: false) == 0)
        #expect(BrightnessCurve.sliderToHardwareDDC(1.0, preventBlackout: false) == 100)
    }

    @Test("泰坦与 AOC 均有完整的 3 档极简色彩模式")
    func colorPresetsCount() {
        #expect(ColorModePreset.presets(for: .titanArmyP275MV).count == 3)
        #expect(ColorModePreset.presets(for: .aocU27U2DP).count == 3)
        #expect(ColorModePreset.presets(for: .genericExternal).count == 3)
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
            usleep(2_000) // 模拟耗时 I/O
            if recorder.record(value) { sem.signal() }
        }

        // 模拟极速连续拖动 100 帧
        for v in 0...99 {
            worker.submit(key: 1, value: v)
        }

        let waitResult = sem.wait(timeout: .now() + 3.0)
        #expect(waitResult == .success)

        let snap = recorder.snapshot()
        #expect(snap.last == 99)
        // 验证有效合并，不会傻发 100 次 I/O
        #expect(snap.count < 50)
    }
}
