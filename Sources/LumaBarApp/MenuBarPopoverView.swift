import SwiftUI
import LumaCore

/// 极致精简、高呼吸感的仿 macOS 控制中心菜单栏弹窗
public struct MenuBarPopoverView: View {
    @ObservedObject var state: LumaState
    let onOpenSettings: () -> Void
    let onQuit: () -> Void

    public var body: some View {
        VStack(spacing: 10) {
            if state.hasLegacyMonitorControl {
                legacyConflictBanner
            } else if state.hasResidualGamma {
                residualGammaBanner
            }

            if !state.externalDisplays.isEmpty {
                ForEach(state.externalDisplays) { disp in
                    externalDisplayCard(disp)
                }
            } else if state.builtInDisplay != nil {
                // 仅在外出单用 MacBook（未接外接屏）时展示内置屏卡片
                builtInFallbackCard
            } else {
                Text("未检测到显示器")
                    .font(.system(size: 13))
                    .foregroundStyle(.secondary)
                    .padding(.vertical, 16)
            }

            // 仅在尚未授辅助功能权限时温和提示（授权完毕自动消失，零常驻噪音）
            if !state.accessibilityGranted {
                permissionTipRow
            }

            Divider()
                .padding(.vertical, 2)

            VStack(spacing: 2) {
                NativeMenuActionRow(title: "设置…", shortcut: "⌘,", icon: "gearshape") {
                    onOpenSettings()
                }
                NativeMenuActionRow(title: "退出 LumaBar", shortcut: "⌘Q", icon: "power") {
                    onQuit()
                }
            }
        }
        .padding(.horizontal, 12)
        .padding(.top, 12)
        .padding(.bottom, 8)
        .frame(width: 292)
    }

    // MARK: - 外接屏主卡片（通栏对齐 · 无折行 · 无重复开关 · 无音量条）

    private func externalDisplayCard(_ disp: ExternalDisplayState) -> some View {
        VStack(alignment: .leading, spacing: 11) {
            // 标题行：显示器名与亮度数值左右齐平，永不折行
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Text(disp.info.friendlyName)
                    .font(.system(size: 13, weight: .semibold))
                    .lineLimit(1)
                Spacer(minLength: 6)
                Text(brightnessReadout(disp))
                    .font(.system(size: 11.5, weight: .medium, design: .monospaced))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .fixedSize()
            }

            // 通栏 Apple Control Center 纯白滑块（左右与下方分段条严丝合缝对齐）
            NativeControlCenterSlider(
                value: Binding(
                    get: { disp.sliderBrightness },
                    set: { state.setExternalBrightness(displayID: disp.id, slider: $0) }
                ),
                icon: disp.sliderBrightness <= 0.01 ? "sun.min.fill" : "sun.max.fill"
            )

            // 极简 3 档原生分段控制（单一模式入口，零视觉冗余）
            let presets = ColorModePreset.presets(for: disp.info.vendorProfile)
            Picker("", selection: Binding(
                get: { disp.activePresetID },
                set: { newID in
                    if let target = presets.first(where: { $0.id == newID }) {
                        state.applyPreset(target, for: disp.id)
                    }
                }
            )) {
                ForEach(presets) { p in
                    Text(p.shortTitle).tag(p.id)
                }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .controlSize(.regular)
            .disabled(disp.isSwitchingMode)
        }
        .padding(12)
        .background(Color.primary.opacity(0.055), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(Color.primary.opacity(0.06), lineWidth: 0.5)
        )
    }

    private func brightnessReadout(_ disp: ExternalDisplayState) -> String {
        if disp.pipelineMode == .nativeHDRReference, let nits = disp.nits {
            return String(format: "%.0f nits", nits)
        }
        return "\(Int((disp.sliderBrightness * 100).rounded()))%"
    }

    // MARK: - 纯笔记本模式兜底卡

    private var builtInFallbackCard: some View {
        VStack(alignment: .leading, spacing: 11) {
            HStack(alignment: .firstTextBaseline) {
                Text("MacBook 内置屏")
                    .font(.system(size: 13, weight: .semibold))
                Spacer()
                Text("\(Int((state.builtInSlider * 100).rounded()))%")
                    .font(.system(size: 11.5, weight: .medium, design: .monospaced))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .fixedSize()
            }

            NativeControlCenterSlider(
                value: Binding(
                    get: { state.builtInSlider },
                    set: { state.setBuiltInBrightness(slider: $0) }
                ),
                icon: state.builtInSlider <= 0.01 ? "sun.min.fill" : "sun.max.fill"
            )
        }
        .padding(12)
        .background(Color.primary.opacity(0.055), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(Color.primary.opacity(0.06), lineWidth: 0.5)
        )
    }

    // MARK: - 轻量按需提示条

    private var permissionTipRow: some View {
        HStack(spacing: 8) {
            Image(systemName: "keyboard")
                .font(.system(size: 11.5))
                .foregroundStyle(.secondary)
            Text("开启外屏音量键与防黑屏接管")
                .font(.system(size: 11.5))
                .foregroundStyle(.secondary)
                .lineLimit(1)
            Spacer(minLength: 4)
            Button("授权") {
                state.requestAccessibilityPermission()
            }
            .buttonStyle(.bordered)
            .controlSize(.mini)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 7)
        .background(Color.primary.opacity(0.045), in: RoundedRectangle(cornerRadius: 9, style: .continuous))
    }

    private var legacyConflictBanner: some View {
        HStack(spacing: 8) {
            Image(systemName: "exclamationmark.circle.fill")
                .foregroundStyle(.orange)
                .font(.system(size: 12.5))
            Text("旧版控屏软件正在运行")
                .font(.system(size: 11.5))
                .lineLimit(1)
            Spacer()
            Button("退出并还原") {
                state.quitLegacyMonitorControlAndRestore()
            }
            .buttonStyle(.bordered)
            .controlSize(.mini)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 7)
        .background(Color.orange.opacity(0.12), in: RoundedRectangle(cornerRadius: 9, style: .continuous))
    }

    private var residualGammaBanner: some View {
        HStack(spacing: 8) {
            Image(systemName: "wand.and.stars")
                .foregroundStyle(.secondary)
                .font(.system(size: 12))
            Text("检测到残留软件压暗曲线")
                .font(.system(size: 11.5))
            Spacer()
            Button("还原") {
                state.restoreCleanGamma()
            }
            .buttonStyle(.bordered)
            .controlSize(.mini)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 7)
        .background(Color.primary.opacity(0.055), in: RoundedRectangle(cornerRadius: 9, style: .continuous))
    }
}

// MARK: - 通栏 Apple Control Center 原生纯白滑块

public struct NativeControlCenterSlider: View {
    @Binding var value: Double
    let icon: String

    public var body: some View {
        let height: CGFloat = 24
        GeometryReader { geo in
            let w = max(1, geo.size.width)
            let clamped = max(0, min(1, value))
            let knob = height - 2
            let fillW = max(height, w * clamped)

            ZStack(alignment: .leading) {
                Capsule()
                    .fill(Color.primary.opacity(0.12))
                    .overlay(
                        Capsule()
                            .strokeBorder(Color.primary.opacity(0.08), lineWidth: 0.5)
                    )

                Capsule()
                    .fill(Color.white.opacity(0.94))
                    .frame(width: fillW)

                Image(systemName: icon)
                    .font(.system(size: 11.5, weight: .semibold))
                    .foregroundStyle(Color.black.opacity(0.50))
                    .frame(width: height, height: height)

                Circle()
                    .fill(Color.white)
                    .shadow(color: Color.black.opacity(0.18), radius: 1.5, y: 0.5)
                    .frame(width: knob, height: knob)
                    .offset(x: max(1, min(w - knob - 1, fillW - knob - 1)))
            }
            .contentShape(Rectangle())
            .gesture(
                DragGesture(minimumDistance: 0)
                    .onChanged { drag in
                        let ratio = max(0, min(1, drag.location.x / w))
                        value = ratio
                    }
            )
        }
        .frame(height: height)
    }
}

// MARK: - 原生菜单栏底部高亮操作行

private struct NativeMenuActionRow: View {
    let title: String
    let shortcut: String
    let icon: String
    let action: () -> Void

    @ObservedObject private var hoverModel = HoverFlag()

    var body: some View {
        Button(action: action) {
            HStack(spacing: 8) {
                Image(systemName: icon)
                    .font(.system(size: 12))
                    .frame(width: 16)
                Text(title)
                    .font(.system(size: 13))
                Spacer()
                Text(shortcut)
                    .font(.system(size: 11.5))
                    .foregroundStyle(hoverModel.isHovered ? Color.white.opacity(0.85) : .secondary)
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
            .frame(maxWidth: .infinity)
            .foregroundStyle(hoverModel.isHovered ? .white : .primary)
            .background(
                hoverModel.isHovered ? Color.accentColor : Color.clear,
                in: RoundedRectangle(cornerRadius: 6, style: .continuous)
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hoverModel.isHovered = $0 }
    }
}

private final class HoverFlag: ObservableObject {
    @Published var isHovered: Bool = false
}
