import Foundation
import AppKit
import SwiftUI
import CoreGraphics

// MARK: - 原生风格顶部毛玻璃胶囊 HUD（统一亮度 / 音量 / 色彩切换美学）

@MainActor
public final class LuxHUDController {
    private var panel: NSPanel?
    private var dismissWork: DispatchWorkItem?
    private let model = LuxHUDModel()

    public init() {}

    /// 顶部胶囊进度条（音量 / 亮度调节）
    public func showMeter(
        icon: String,
        valueText: String?,
        progress: Double,
        dimmed: Bool = false,
        targetDisplayID: CGDirectDisplayID? = nil
    ) {
        model.style = .meter
        model.icon = icon
        model.title = valueText ?? ""
        model.progress = max(0, min(1, progress))
        model.dimmed = dimmed
        model.isSuccess = false
        present(on: screen(for: targetDisplayID), autoDismissAfter: 1.25)
    }

    /// 顶部胶囊过渡提示（模式 / HDR 握手前后安定反馈）
    public func showTransition(
        text: String,
        completed: Bool,
        targetDisplayID: CGDirectDisplayID? = nil
    ) {
        model.style = .transition
        model.icon = completed ? "checkmark.circle.fill" : "sparkles"
        model.title = text
        model.dimmed = false
        model.isSuccess = completed
        present(on: screen(for: targetDisplayID), autoDismissAfter: completed ? 1.2 : 3.6)
    }

    private func screen(for displayID: CGDirectDisplayID?) -> NSScreen? {
        if let id = displayID,
           let matched = NSScreen.screens.first(where: {
               ($0.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value == id
           }) {
            return matched
        }
        return NSScreen.main ?? NSScreen.screens.first
    }

    private func present(on screen: NSScreen?, autoDismissAfter delay: TimeInterval) {
        guard let screen else { return }
        let panelSize = model.style == .meter ? NSSize(width: 248, height: 48) : NSSize(width: 268, height: 48)

        if panel == nil {
            let p = NSPanel(
                contentRect: NSRect(origin: .zero, size: panelSize),
                styleMask: [.borderless, .nonactivatingPanel],
                backing: .buffered,
                defer: false
            )
            p.isOpaque = false
            p.backgroundColor = .clear
            p.hasShadow = true
            p.level = .statusBar
            p.ignoresMouseEvents = true
            p.collectionBehavior = [.canJoinAllSpaces, .stationary, .ignoresCycle]
            p.contentView = NSHostingView(rootView: LuxPillHUDView(model: model))
            panel = p
        }

        guard let panel else { return }
        panel.setContentSize(panelSize)
        let vf = screen.visibleFrame
        let x = vf.midX - panelSize.width / 2
        let y = vf.maxY - panelSize.height - 14
        panel.setFrameOrigin(NSPoint(x: x.rounded(), y: y.rounded()))
        panel.alphaValue = 1.0
        panel.orderFrontRegardless()

        dismissWork?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self, let p = self.panel else { return }
            NSAnimationContext.runAnimationGroup({ ctx in
                ctx.duration = 0.25
                p.animator().alphaValue = 0.0
            }, completionHandler: {
                Task { @MainActor in
                    if p.alphaValue <= 0.01 { p.orderOut(nil) }
                }
            })
        }
        dismissWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
    }
}

@MainActor
final class LuxHUDModel: ObservableObject {
    enum Style { case meter, transition }
    @Published var style: Style = .meter
    @Published var icon: String = "speaker.wave.2.fill"
    @Published var title: String = ""
    @Published var progress: Double = 0.5
    @Published var dimmed: Bool = false
    @Published var isSuccess: Bool = false
}

struct LuxPillHUDView: View {
    @ObservedObject var model: LuxHUDModel

    var body: some View {
        Group {
            if model.style == .meter {
                HStack(spacing: 12) {
                    Image(systemName: model.icon)
                        .font(.system(size: 18, weight: .semibold))
                        .foregroundStyle(model.dimmed ? .secondary : .primary)
                        .frame(width: 24, alignment: .center)

                    GeometryReader { geo in
                        let w = max(1, geo.size.width)
                        let clamped = max(0, min(1, model.progress))
                        ZStack(alignment: .leading) {
                            Capsule()
                                .fill(Color.primary.opacity(0.18))
                                .frame(height: 5)
                            if clamped > 0.005 {
                                Capsule()
                                    .fill(model.dimmed ? Color.primary.opacity(0.35) : Color.primary.opacity(0.95))
                                    .frame(width: max(5, w * clamped), height: 5)
                            }
                        }
                        .frame(maxHeight: .infinity, alignment: .center)
                    }
                    .frame(height: 16)

                    if !model.title.isEmpty {
                        Text(model.title)
                            .font(.system(size: 11, weight: .medium, design: .monospaced))
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .fixedSize()
                    }
                }
                .padding(.horizontal, 18)
                .frame(width: 248, height: 48)
            } else {
                HStack(spacing: 10) {
                    Image(systemName: model.icon)
                        .font(.system(size: 16, weight: .semibold))
                        .foregroundStyle(model.isSuccess ? Color.green : Color.primary.opacity(0.85))
                    Text(model.title)
                        .font(.system(size: 12.5, weight: .medium))
                        .lineLimit(1)
                }
                .padding(.horizontal, 18)
                .frame(width: 268, height: 48)
            }
        }
        .background(.ultraThinMaterial, in: Capsule())
        .overlay(
            Capsule()
                .strokeBorder(Color.white.opacity(0.18), lineWidth: 0.75)
        )
    }
}

// MARK: - 极简原生媒体键接管（仅接管亮度键 F1/F2 与外接屏音量键 F10/F11/F12）

public enum MediaKeyAction {
    case brightnessUp(fine: Bool)
    case brightnessDown(fine: Bool)
    case volumeUp(fine: Bool)
    case volumeDown(fine: Bool)
    case muteToggle
}

public final class HotkeyManager: @unchecked Sendable {
    public var onAction: ((MediaKeyAction) -> Void)?
    public var shouldInterceptVolume: (() -> Bool)?

    public var interceptBrightnessKeys: Bool = true
    public var interceptVolumeKeys: Bool = true

    private var eventTap: CFMachPort?
    private var runLoopSource: CFRunLoopSource?
    public private(set) var isListening: Bool = false

    public init() {}

    public static func isAccessibilityTrusted(prompt: Bool = false) -> Bool {
        let key = kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String
        return AXIsProcessTrustedWithOptions([key: prompt] as CFDictionary)
    }

    @discardableResult
    public func start(promptPermission: Bool = false) -> Bool {
        stop()
        guard Self.isAccessibilityTrusted(prompt: promptPermission) else {
            isListening = false
            return false
        }

        // 优先同时监听 NX_SYSDEFINED (14, 媒体功能键) 与 keyDown/keyUp (拦截部分键盘的硬件亮度虚拟键码 144/145)；
        // 若系统策略拒绝附带 keyDown/keyUp，则自动降级为纯 NX_SYSDEFINED 媒体键监听，确保 F1/F2/F10/F11/F12 永不失效。
        let primaryMask: CGEventMask = (1 << 14)
            | (1 << CGEventType.keyDown.rawValue)
            | (1 << CGEventType.keyUp.rawValue)
        let fallbackMask: CGEventMask = (1 << 14)
        let refcon = UnsafeMutableRawPointer(Unmanaged.passUnretained(self).toOpaque())

        func createTap(mask: CGEventMask) -> CFMachPort? {
            CGEvent.tapCreate(
                tap: .cgSessionEventTap,
                place: .headInsertEventTap,
                options: .defaultTap,
                eventsOfInterest: mask,
                callback: { _, type, cgEvent, refcon in
                    guard let refcon else { return Unmanaged.passUnretained(cgEvent) }
                    let mgr = Unmanaged<HotkeyManager>.fromOpaque(refcon).takeUnretainedValue()
                    return mgr.handleEvent(type: type, cgEvent: cgEvent)
                },
                userInfo: refcon
            )
        }

        guard let tap = createTap(mask: primaryMask) ?? createTap(mask: fallbackMask) else {
            isListening = false
            return false
        }

        eventTap = tap
        let source = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, tap, 0)
        runLoopSource = source
        CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
        CGEvent.tapEnable(tap: tap, enable: true)
        isListening = true
        return true
    }

    public func stop() {
        if let tap = eventTap { CGEvent.tapEnable(tap: tap, enable: false) }
        if let src = runLoopSource { CFRunLoopRemoveSource(CFRunLoopGetMain(), src, .commonModes) }
        eventTap = nil
        runLoopSource = nil
        isListening = false
    }

    private func handleEvent(type: CGEventType, cgEvent: CGEvent) -> Unmanaged<CGEvent>? {
        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
            if let tap = eventTap { CGEvent.tapEnable(tap: tap, enable: true) }
            return Unmanaged.passUnretained(cgEvent)
        }

        // 兜底拦截直接发送 Apple 亮度虚拟键码 (144=亮, 145=暗) 的键位事件，彻底防止透传给系统闪黑
        if type == .keyDown || type == .keyUp {
            if interceptBrightnessKeys {
                let kc = cgEvent.getIntegerValueField(.keyboardEventKeycode)
                if kc == 144 || kc == 145 {
                    if type == .keyDown {
                        let flags = cgEvent.flags
                        let fine = flags.contains(.maskAlternate) && flags.contains(.maskShift)
                        dispatch(kc == 144 ? .brightnessUp(fine: fine) : .brightnessDown(fine: fine))
                    }
                    return nil
                }
            }
            return Unmanaged.passUnretained(cgEvent)
        }

        guard type.rawValue == 14, let nsEvent = NSEvent(cgEvent: cgEvent), nsEvent.subtype.rawValue == 8 else {
            return Unmanaged.passUnretained(cgEvent)
        }

        let data1 = nsEvent.data1
        let keyCode = (data1 & 0xFFFF0000) >> 16
        let keyFlags = (data1 & 0x0000FFFF)
        let isKeyDown = ((keyFlags & 0xFF00) >> 8) == 0x0A
        let mods = nsEvent.modifierFlags
        let fine = mods.contains(.option) && mods.contains(.shift)

        if interceptBrightnessKeys && (keyCode == 2 || keyCode == 3) {
            if isKeyDown {
                dispatch(keyCode == 2 ? .brightnessUp(fine: fine) : .brightnessDown(fine: fine))
            }
            return nil
        }

        if interceptVolumeKeys && (keyCode == 0 || keyCode == 1 || keyCode == 7) {
            if shouldInterceptVolume?() == true {
                if isKeyDown {
                    switch keyCode {
                    case 0: dispatch(.volumeUp(fine: fine))
                    case 1: dispatch(.volumeDown(fine: fine))
                    default: dispatch(.muteToggle)
                    }
                }
                return nil
            }
        }

        return Unmanaged.passUnretained(cgEvent)
    }

    private func dispatch(_ action: MediaKeyAction) {
        DispatchQueue.main.async { [weak self] in
            self?.onAction?(action)
        }
    }
}
