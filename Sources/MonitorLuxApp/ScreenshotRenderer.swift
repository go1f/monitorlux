import AppKit
import SwiftUI
import MonitorLuxCore

/// 离线生成 README 展示用高分辨率原生截图（支持浅色/深色对比与胶囊 HUD，绝不触碰真实显示器）
@MainActor
enum ScreenshotRenderer {
    static func renderAll(to directoryPath: String) {
        let dir = URL(fileURLWithPath: directoryPath, isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)

        let mockState = makeMockState()
        let suffix = L10n.preferChinese ? "zh" : "en"

        // 先通过真实离屏 NSWindow 渲染深浅色原生弹窗（确保 AppKit NSSegmentedControl 完整渲染）
        let darkPopoverCard = PopoverCardChrome(scheme: .dark) {
            MenuBarPopoverView(state: mockState, onOpenSettings: {}, onQuit: {})
        }
        let lightPopoverCard = PopoverCardChrome(scheme: .light) {
            MenuBarPopoverView(state: mockState, onOpenSettings: {}, onQuit: {})
        }

        let darkImg = renderOffscreenImage(darkPopoverCard, width: 296, appearance: .darkAqua)
        let lightImg = renderOffscreenImage(lightPopoverCard, width: 296, appearance: .aqua)

        // 1. Hero 展示图：深浅色双模式菜单栏弹窗 + 顶部原生胶囊 HUD（HDR 白点 + 智能外接音量）
        if let darkImg, let lightImg {
            let hero = HeroShowcaseView(darkPopover: darkImg, lightPopover: lightImg)
            let heroHeight = max(400, ceil(max(darkImg.size.height, lightImg.size.height)) + 132)
            renderSwiftUIPNG(
                hero,
                size: CGSize(width: 760, height: heroHeight),
                to: dir.appendingPathComponent("hero-\(suffix).png")
            )
        }

        // 2. 原生设置窗口截图（2x Retina）
        if let settingsImg = renderOffscreenImage(
            SettingsWindowView(state: mockState),
            width: 520,
            height: 708,
            appearance: .darkAqua
        ) {
            saveNSImageAsPNG(settingsImg, to: dir.appendingPathComponent("settings-\(suffix).png"))
        }
    }

    private static func makeMockState() -> MonitorLuxState {
        let state = MonitorLuxState(forPreview: true)
        state.accessibilityGranted = false
        state.virtualAudioStatus = VirtualAudioStatus(
            driverInstalled: true,
            driverLoaded: true,
            isBridging: true,
            targetDisplayID: 1001,
            targetDeviceName: "ProArt 4K HDR",
            effectiveMode: .hardwareDDC,
            volumePercent: 68,
            isMuted: false
        )
        state.activeExternalAudioDisplayID = 1001
        state.activeExternalAudioName = "ProArt 4K HDR"
        let info = DisplayInfo(
            id: 1001,
            name: "ProArt 4K HDR",
            vendorID: 1507,
            productID: 1,
            isBuiltIn: false,
            quirkProfile: .genericExternal,
            supportsHDR: true,
            isHDREnabled: true,
            canUseNativeBrightness: true,
            currentNativeBrightness: 0.64,
            currentNits: 260,
            edrPotentialMax: 4.0,
            gammaScaleMax: 1.0,
            currentProfileChoice: .displayP3,
            currentProfileName: "Display P3"
        )
        state.externalDisplays = [
            ExternalDisplayState(
                info: info,
                sliderBrightness: 0.68,
                pipelineMode: .nativeHDRReference,
                nits: 260,
                activePresetID: "hdr",
                volume: 68,
                muted: false,
                hardwareContrast: 50
            )
        ]
        state.selectedAdvancedDisplayID = info.id
        return state
    }

    private static func renderOffscreenImage<V: View>(
        _ view: V,
        width: CGFloat,
        height: CGFloat? = nil,
        appearance: NSAppearance.Name,
        scale: CGFloat = 2.0
    ) -> NSImage? {
        let nsAppearance = NSAppearance(named: appearance)
        let host = NSHostingView(rootView: view.environment(\.colorScheme, appearance == .darkAqua ? .dark : .light))
        host.appearance = nsAppearance

        let initialSize = CGSize(width: width, height: height ?? 520)
        let win = NSWindow(
            contentRect: NSRect(origin: NSPoint(x: -5000, y: -5000), size: initialSize),
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        win.isOpaque = false
        win.backgroundColor = .clear
        win.appearance = nsAppearance
        win.contentView = host
        win.orderFront(nil)
        host.layoutSubtreeIfNeeded()
        RunLoop.main.run(until: Date().addingTimeInterval(0.10))

        let resolvedHeight = height ?? ceil(host.fittingSize.height)
        let finalSize = CGSize(width: width, height: max(1, resolvedHeight))
        win.setContentSize(finalSize)
        host.frame = NSRect(origin: .zero, size: finalSize)
        host.layoutSubtreeIfNeeded()
        RunLoop.main.run(until: Date().addingTimeInterval(0.12))

        let pxW = Int((finalSize.width * scale).rounded())
        let pxH = Int((finalSize.height * scale).rounded())
        guard let rep = NSBitmapImageRep(
            bitmapDataPlanes: nil,
            pixelsWide: pxW,
            pixelsHigh: pxH,
            bitsPerSample: 8,
            samplesPerPixel: 4,
            hasAlpha: true,
            isPlanar: false,
            colorSpaceName: .deviceRGB,
            bytesPerRow: 0,
            bitsPerPixel: 0
        ) else {
            win.orderOut(nil)
            return nil
        }
        rep.size = finalSize
        host.cacheDisplay(in: host.bounds, to: rep)
        win.orderOut(nil)

        let image = NSImage(size: finalSize)
        image.addRepresentation(rep)
        return image
    }

    private static func saveNSImageAsPNG(_ image: NSImage, to url: URL) {
        guard let rep = image.representations.compactMap({ $0 as? NSBitmapImageRep }).first,
              let png = rep.representation(using: .png, properties: [:]) else {
            return
        }
        try? png.write(to: url, options: .atomic)
    }

    private static func renderSwiftUIPNG<V: View>(_ view: V, size: CGSize, to url: URL) {
        let renderer = ImageRenderer(content: view.frame(width: size.width, height: size.height))
        renderer.scale = 2.0
        guard let cgImage = renderer.cgImage else { return }
        let rep = NSBitmapImageRep(cgImage: cgImage)
        if let png = rep.representation(using: .png, properties: [:]) {
            try? png.write(to: url, options: .atomic)
        }
    }
}

private struct PopoverCardChrome<Content: View>: View {
    let scheme: ColorScheme
    @ViewBuilder let content: () -> Content

    var body: some View {
        content()
            .background(
                scheme == .dark
                    ? Color(red: 0.145, green: 0.15, blue: 0.175)
                    : Color(red: 0.965, green: 0.968, blue: 0.978),
                in: RoundedRectangle(cornerRadius: 16, style: .continuous)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 16, style: .continuous)
                    .strokeBorder(
                        scheme == .dark ? Color.white.opacity(0.14) : Color.black.opacity(0.09),
                        lineWidth: 0.8
                    )
            )
            .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
    }
}

private struct HeroShowcaseView: View {
    let darkPopover: NSImage
    let lightPopover: NSImage

    private var brightnessHUD: LuxHUDModel {
        let m = LuxHUDModel()
        m.style = .meter
        m.icon = "sun.max.fill"
        m.title = "260 nit"
        m.progress = 0.68
        return m
    }

    private var volumeHUD: LuxHUDModel {
        let m = LuxHUDModel()
        m.style = .meter
        m.icon = "speaker.wave.2.fill"
        m.title = "68%"
        m.progress = 0.68
        return m
    }

    var body: some View {
        ZStack {
            LinearGradient(
                colors: [
                    Color(red: 0.075, green: 0.095, blue: 0.155),
                    Color(red: 0.125, green: 0.155, blue: 0.245),
                    Color(red: 0.085, green: 0.105, blue: 0.165)
                ],
                startPoint: .topLeading,
                endPoint: .bottomTrailing
            )

            RadialGradient(
                colors: [Color.blue.opacity(0.18), Color.clear],
                center: .top,
                startRadius: 20,
                endRadius: 360
            )

            VStack(spacing: 24) {
                // 顶部双原生胶囊 HUD 预览
                HStack(spacing: 22) {
                    LuxPillHUDView(model: brightnessHUD)
                        .environment(\.colorScheme, .dark)
                        .shadow(color: .black.opacity(0.38), radius: 14, y: 6)

                    LuxPillHUDView(model: volumeHUD)
                        .environment(\.colorScheme, .dark)
                        .shadow(color: .black.opacity(0.38), radius: 14, y: 6)
                }

                // 中央深浅色菜单栏弹窗对照（真实 AppKit 渲染）
                HStack(alignment: .top, spacing: 28) {
                    Image(nsImage: darkPopover)
                        .resizable()
                        .interpolation(.high)
                        .frame(width: darkPopover.size.width, height: darkPopover.size.height)
                        .shadow(color: .black.opacity(0.45), radius: 22, y: 12)

                    Image(nsImage: lightPopover)
                        .resizable()
                        .interpolation(.high)
                        .frame(width: lightPopover.size.width, height: lightPopover.size.height)
                        .shadow(color: .black.opacity(0.28), radius: 22, y: 12)
                }
            }
            .padding(28)
        }
    }
}
