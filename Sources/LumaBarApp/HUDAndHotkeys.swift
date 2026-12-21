import Foundation
import AppKit
import SwiftUI
import CoreGraphics

// MARK: - 原生毛玻璃风格 HUD（亮度进度 & 模式切换安定过渡提示）

@MainActor
public final class LumaHUDController {
    private var panel: NSPanel?
    private var dismissWork: DispatchWorkItem?
    private let model = LumaHUDModel()

    public init() {}

    /// 显示亮度 / 音量刻度 HUD
    public func showMeter(
        icon: String,
        title: String,
        subtitle: String,
        progress: Double,
        targetDisplayID: CGDirectDisplayID? = nil
    ) {
        model.style = .meter
        model.icon = icon
        model.title = title
        model.subtitle = subtitle
        model.progress = max(0, min(1, progress))
        model.isSuccess = false
        present(on: screen(for: targetDisplayID), autoDismissAfter: 1.25)
    }

    /// 显示模式切换过渡提示（在显示器黑屏握手前后给予清晰安定反馈）
    public func showTransition(
        title: String,
        subtitle: String,
        completed: Bool,
        targetDisplayID: CGDirectDisplayID? = nil
    ) {
        model.style = .transition
        model.icon = completed ? "checkmark.circle.fill" : "sparkles"
        model.title = title
        model.subtitle = subtitle
        model.isSuccess = completed
        present(on: screen(for: targetDisplayID), autoDismissAfter: completed ? 1.15 : 4.0)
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
        let panelSize = model.style == .meter ? NSSize(width: 204, height: 148) : NSSize(width: 248, height: 84)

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
            p.contentView = NSHostingView(rootView: LumaHUDView(model: model))
            panel = p
        }

        guard let panel else { return }
        panel.setContentSize(panelSize)
        let sf = screen.visibleFrame
        let x = sf.midX - panelSize.width / 2
        let y = model.style == .meter
            ? sf.minY + min(145, sf.height * 0.14)
            : sf.midY - panelSize.height / 2
        panel.setFrameOrigin(NSPoint(x: x.rounded(), y: y.rounded()))
        panel.alphaValue = 1.0
        panel.orderFrontRegardless()

        dismissWork?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self, let p = self.panel else { return }
            NSAnimationContext.runAnimationGroup({ ctx in
                ctx.duration = 0.28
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
private final class LumaHUDModel: ObservableObject {
    enum Style { case meter, transition }
    @Published var style: Style = .meter
    @Published var icon: String = "sun.max.fill"
    @Published var title: String = ""
    @Published var subtitle: String = ""
    @Published var progress: Double = 0.5
    @Published var isSuccess: Bool = false
}

private struct LumaHUDView: View {
    @ObservedObject var model: LumaHUDModel

    var body: some View {
        Group {
            if model.style == .meter {
                VStack(spacing: 9) {
                    Image(systemName: model.icon)
                        .font(.system(size: 38, weight: .light))
                        .foregroundStyle(.primary)
                        .frame(height: 42)
                    VStack(spacing: 2) {
                        Text(model.title)
                            .font(.system(size: 12.5, weight: .semibold))
                            .lineLimit(1)
                        Text(model.subtitle)
                            .font(.system(size: 11, design: .monospaced))
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                    HStack(spacing: 2.5) {
                        let filled = Int((model.progress * 16.0).rounded())
                        ForEach(0..<16, id: \.self) { idx in
                            RoundedRectangle(cornerRadius: 1.5)
                                .fill(idx < filled ? Color.primary.opacity(0.9) : Color.primary.opacity(0.16))
                                .frame(height: 5.5)
                        }
                    }
                    .padding(.horizontal, 14)
                }
                .padding(.vertical, 14)
                .frame(width: 204, height: 148)
            } else {
                HStack(spacing: 12) {
                    Image(systemName: model.icon)
                        .font(.system(size: 24, weight: .medium))
                        .foregroundStyle(model.isSuccess ? Color.green : Color.primary.opacity(0.85))
                        .frame(width: 28)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(model.title)
                            .font(.system(size: 13.5, weight: .semibold))
                            .lineLimit(1)
                        Text(model.subtitle)
                            .font(.system(size: 11.5))
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                    Spacer(minLength: 0)
                }
                .padding(.horizontal, 18)
                .frame(width: 248, height: 84)
            }
        }
        .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 18, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 18, style: .continuous)
                .strokeBorder(Color.white.opacity(0.16), lineWidth: 0.75)
        )
    }
}

// MARK: - 键盘亮度 / 音量快捷键监听（CGEventTap）

public enum LumaHotkeyAction {
    case brightnessUp(fine: Bool)
    case brightnessDown(fine: Bool)
    case volumeUp(fine: Bool)
    case volumeDown(fine: Bool)
    case muteToggle
    case toggleHDR
}

public final class HotkeyManager: @unchecked Sendable {
    public var onAction: ((LumaHotkeyAction) -> Void)?
    public var interceptBrightnessKeys: Bool = true
    public var interceptVolumeKeys: Bool = false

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

        let mask: CGEventMask = (1 << 14) | (1 << CGEventType.keyDown.rawValue)
        let refcon = UnsafeMutableRawPointer(Unmanaged.passUnretained(self).toOpaque())
        guard let tap = CGEvent.tapCreate(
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
        ) else {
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

        if type == .keyDown {
            let flags = cgEvent.flags
            let isCtrlOpt = flags.contains(.maskControl) && flags.contains(.maskAlternate) && !flags.contains(.maskCommand)
            if isCtrlOpt {
                let kc = cgEvent.getIntegerValueField(.keyboardEventKeycode)
                let fine = flags.contains(.maskShift)
                switch kc {
                case 126: dispatch(.brightnessUp(fine: fine)); return nil
                case 125: dispatch(.brightnessDown(fine: fine)); return nil
                case 4:   dispatch(.toggleHDR); return nil
                default:  break
                }
            }
            return Unmanaged.passUnretained(cgEvent)
        }

        if type.rawValue == 14, let nsEvent = NSEvent(cgEvent: cgEvent), nsEvent.subtype.rawValue == 8 {
            let data1 = nsEvent.data1
            let keyCode = (data1 & 0xFFFF0000) >> 16
            let keyFlags = (data1 & 0x0000FFFF)
            let isKeyDown = ((keyFlags & 0xFF00) >> 8) == 0x0A
            guard isKeyDown else { return Unmanaged.passUnretained(cgEvent) }

            let mods = nsEvent.modifierFlags
            let fine = mods.contains(.option) && mods.contains(.shift)

            if interceptBrightnessKeys {
                if keyCode == 2 { dispatch(.brightnessUp(fine: fine)); return nil }
                if keyCode == 3 { dispatch(.brightnessDown(fine: fine)); return nil }
            }
            if interceptVolumeKeys {
                if keyCode == 0 { dispatch(.volumeUp(fine: fine)); return nil }
                if keyCode == 1 { dispatch(.volumeDown(fine: fine)); return nil }
                if keyCode == 7 { dispatch(.muteToggle); return nil }
            }
        }
        return Unmanaged.passUnretained(cgEvent)
    }

    private func dispatch(_ action: LumaHotkeyAction) {
        DispatchQueue.main.async { [weak self] in
            self?.onAction?(action)
        }
    }
}
