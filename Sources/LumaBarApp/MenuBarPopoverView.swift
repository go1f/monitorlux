import SwiftUI
import LumaCore

/// 仿 macOS 原生控制中心风格的极简托盘菜单
public struct MenuBarPopoverView: View {
    @ObservedObject var state: LumaState
    let onOpenSettings: () -> Void
    let onQuit: () -> Void

    public var body: some View {
        VStack(spacing: 10) {
            if state.hasLegacyMonitorControl {
                legacyConflictRow
            } else if state.hasResidualGamma {
                residualGammaRow
            }

            if state.externalDisplays.isEmpty && state.builtInDisplay == nil {
                Text("未检测到显示器")
                    .font(.system(size: 13))
                    .foregroundStyle(.secondary)
                    .padding(.vertical, 20)
            }

            ForEach(state.externalDisplays) { disp in
                externalDisplayCard(disp)
            }

            if state.builtInDisplay != nil {
                builtInDisplayCard
            }

            Divider()
                .padding(.vertical, 2)

            // 标准 macOS 原生菜单栏底部操作行（清晰明了）
            VStack(spacing: 2) {
                NativeMenuActionRow(title: "设置与高级调节…", shortcut: "⌘,", icon: "slider.horizontal.3") {
                    onOpenSettings()
                }
                NativeMenuActionRow(title: "退出 LumaBar", shortcut: "⌘Q", icon: "power", isDestructive: false) {
                    onQuit()
                }
            }
        }
        .padding(.horizontal, 12)
        .padding(.top, 12)
        .padding(.bottom, 8)
        .frame(width: 304)
    }

    // MARK: - 外接显示器原生控制卡

    private func externalDisplayCard(_ disp: ExternalDisplayState) -> some View {
        VStack(alignment: .leading, spacing: 9) {
            // 标题行：仅显示器名 + 极简 HDR 开关
            HStack(spacing: 8) {
                Text(disp.info.friendlyName)
                    .font(.system(size: 13, weight: .semibold))
                    .lineLimit(1)
                Spacer()
                if disp.info.supportsHDR {
                    HStack(spacing: 5) {
                        Text("HDR")
                            .font(.system(size: 11, weight: .medium))
                            .foregroundStyle(.secondary)
                        Toggle("", isOn: Binding(
                            get: { disp.info.isHDREnabled },
                            set: { state.setHDR($0, for: disp.id) }
                        ))
                        .labelsHidden()
                        .toggleStyle(.switch)
                        .controlSize(.mini)
                        .disabled(disp.isSwitchingMode)
                    }
                }
            }

            // Apple Control Center 原生胶囊亮度滑块
            NativeControlCenterSlider(
                value: Binding(
                    get: { disp.sliderBrightness },
                    set: { state.setExternalBrightness(displayID: disp.id, slider: $0) }
                ),
                icon: "sun.max.fill",
                trailingLabel: brightnessCaption(disp)
            )

            // 精简 3 档一键色彩模式（免懂专业术语）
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

            // 音量单行（仅支持时显示，同样保持原生质感）
            if disp.supportsVolume {
                HStack(spacing: 8) {
                    Button {
                        state.toggleMute(displayID: disp.id)
                    } label: {
                        Image(systemName: disp.muted || disp.volume == 0 ? "speaker.slash.fill" : "speaker.wave.2.fill")
                            .font(.system(size: 11.5))
                            .foregroundStyle(.secondary)
                            .frame(width: 18, height: 18)
                    }
                    .buttonStyle(.plain)

                    NativeControlCenterSlider(
                        value: Binding(
                            get: { disp.muted ? 0 : disp.volume / 100.0 },
                            set: { state.setVolume(displayID: disp.id, percent: $0 * 100.0) }
                        ),
                        icon: nil,
                        trailingLabel: disp.muted ? "静音" : "\(Int(disp.volume))%",
                        compact: true
                    )
                }
            }
        }
        .padding(11)
        .background(Color.primary.opacity(0.055), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
    }

    private func brightnessCaption(_ disp: ExternalDisplayState) -> String {
        if disp.pipelineMode == .nativeHDRReference, let nits = disp.nits {
            return String(format: "%.0f nit", nits)
        }
        return "\(Int((disp.sliderBrightness * 100).rounded()))%"
    }

    // MARK: - MacBook 内置屏卡（带同步 & 防黑屏）

    private var builtInDisplayCard: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Text("MacBook 内置屏")
                    .font(.system(size: 13, weight: .semibold))
                Spacer()
                if !state.externalDisplays.isEmpty {
                    HStack(spacing: 5) {
                        Text("同步")
                            .font(.system(size: 11, weight: .medium))
                            .foregroundStyle(.secondary)
                        Toggle("", isOn: $state.syncDisplays)
                            .labelsHidden()
                            .toggleStyle(.switch)
                            .controlSize(.mini)
                    }
                    .help("开启后，拖动滑块或直接按笔记本键盘 F1/F2 亮度键均可同步调节外接屏，且最低亮度不黑屏")
                }
            }

            NativeControlCenterSlider(
                value: Binding(
                    get: { state.builtInSlider },
                    set: { state.setBuiltInBrightness(slider: $0) }
                ),
                icon: "sun.min.fill",
                trailingLabel: "\(Int((state.builtInSlider * 100).rounded()))%"
            )
        }
        .padding(11)
        .background(Color.primary.opacity(0.055), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
    }

    // MARK: - 冲突轻提示（平时不出现）

    private var legacyConflictRow: some View {
        HStack(spacing: 8) {
            Image(systemName: "exclamationmark.circle.fill")
                .foregroundStyle(.orange)
                .font(.system(size: 13))
            Text("检测到旧版控屏软件正在运行")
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
        .background(Color.orange.opacity(0.12), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
    }

    private var residualGammaRow: some View {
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
        .background(Color.primary.opacity(0.06), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
    }
}

// MARK: - Apple Control Center 原生纯白圆润滑块

public struct NativeControlCenterSlider: View {
    @Binding var value: Double
    let icon: String?
    let trailingLabel: String
    var compact: Bool = false

    public var body: some View {
        let height: CGFloat = compact ? 18 : 22
        HStack(spacing: 8) {
            GeometryReader { geo in
                let w = max(1, geo.size.width)
                let clamped = max(0, min(1, value))
                let knob = height - 2
                let fillW = max(height, w * clamped)

                ZStack(alignment: .leading) {
                    // 轨道底色
                    Capsule()
                        .fill(Color.primary.opacity(0.12))

                    // 原生纯白高亮填充条（高还原 macOS Control Center）
                    Capsule()
                        .fill(Color.white.opacity(0.92))
                        .frame(width: fillW)
                        .shadow(color: Color.black.opacity(0.08), radius: 1, y: 0.5)

                    // 左侧内嵌太阳图标
                    if let icon {
                        Image(systemName: icon)
                            .font(.system(size: compact ? 10 : 11, weight: .semibold))
                            .foregroundStyle(Color.black.opacity(0.52))
                            .frame(width: height, height: height)
                    }

                    // 末端柔滑圆形推钮
                    Circle()
                        .fill(Color.white)
                        .shadow(color: Color.black.opacity(0.22), radius: 2, y: 0.5)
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

            Text(trailingLabel)
                .font(.system(size: 11, weight: .medium, design: .monospaced))
                .foregroundStyle(.secondary)
                .frame(width: 46, alignment: .trailing)
        }
    }
}

// MARK: - 原生菜单栏底部高亮行（解决退出按钮不明显）

private struct NativeMenuActionRow: View {
    let title: String
    let shortcut: String
    let icon: String
    var isDestructive: Bool = false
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
            .foregroundStyle(hoverModel.isHovered ? .white : (isDestructive ? .red : .primary))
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
