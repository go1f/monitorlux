import Foundation
import ServiceManagement

/// 开机自启管理器：优先使用 macOS 原生 SMAppService.mainApp，若受签名限制则自动回退到自明 LaunchAgent
public enum LaunchAtLoginManager {
    public static let agentLabel = "io.github.go1f.lumabar-display-control"

    public static var launchAgentURL: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/LaunchAgents")
            .appendingPathComponent("\(agentLabel).plist")
    }

    public static var isEnabled: Bool {
        if SMAppService.mainApp.status == .enabled {
            return true
        }
        return FileManager.default.fileExists(atPath: launchAgentURL.path)
    }

    /// 首次启动自动开启开机自启；之后尊重用户在设置中的手动开关
    @discardableResult
    public static func ensureDefaultEnabledIfFirstLaunch() -> Bool {
        let key = "launchAtLoginInitializedV1"
        let ud = UserDefaults.standard
        if !ud.bool(forKey: key) {
            ud.set(true, forKey: key)
            return setEnabled(true)
        }
        return isEnabled
    }

    @discardableResult
    public static func setEnabled(_ enabled: Bool) -> Bool {
        if enabled {
            return enable()
        } else {
            return disable()
        }
    }

    private static func enable() -> Bool {
        // 1. 优先尝试 macOS 原生 SMAppService.mainApp（仅当已安装在 /Applications 或标准 .app 包内）
        let appPath = Bundle.main.bundlePath
        if appPath.hasSuffix(".app") {
            do {
                if SMAppService.mainApp.status != .enabled {
                    try SMAppService.mainApp.register()
                }
                if SMAppService.mainApp.status == .enabled {
                    removeLaunchAgentPlist()
                    return true
                }
            } catch {
                // ad-hoc 签名或受限时无缝回退到自明 LaunchAgent
            }
        }

        // 2. 兜底自明 LaunchAgent（ProgramArguments[0] 直接指向 LumaBar 可执行文件，无 shell 包装）
        return installLaunchAgentPlist()
    }

    private static func disable() -> Bool {
        try? SMAppService.mainApp.unregister()
        removeLaunchAgentPlist()
        return !isEnabled
    }

    private static func preferredExecutablePath() -> String {
        let installedExec = "/Applications/LumaBar.app/Contents/MacOS/LumaBar"
        if FileManager.default.isExecutableFile(atPath: installedExec) {
            return installedExec
        }
        return Bundle.main.executablePath ?? ProcessInfo.processInfo.arguments[0]
    }

    private static func installLaunchAgentPlist() -> Bool {
        let execPath = preferredExecutablePath()
        let dir = launchAgentURL.deletingLastPathComponent()
        do {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            let plist: [String: Any] = [
                "Label": agentLabel,
                "ProgramArguments": [execPath],
                "RunAtLoad": true,
                "ProcessType": "Interactive",
                "LimitLoadToSessionType": "Aqua"
            ]
            let data = try PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0)
            try data.write(to: launchAgentURL, options: .atomic)
            // 先清理旧注册（若有），但不立即 kickstart 避免与当前进程冲突
            let uid = getuid()
            _ = runLaunchctl(["bootout", "gui/\(uid)/\(agentLabel)"])
            _ = runLaunchctl(["bootstrap", "gui/\(uid)", launchAgentURL.path])
            return FileManager.default.fileExists(atPath: launchAgentURL.path)
        } catch {
            return false
        }
    }

    private static func removeLaunchAgentPlist() {
        let uid = getuid()
        if FileManager.default.fileExists(atPath: launchAgentURL.path) {
            _ = runLaunchctl(["bootout", "gui/\(uid)/\(agentLabel)"])
            try? FileManager.default.removeItem(at: launchAgentURL)
        }
    }

    @discardableResult
    private static func runLaunchctl(_ args: [String]) -> Int32 {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/bin/launchctl")
        p.arguments = args
        p.standardOutput = Pipe()
        p.standardError = Pipe()
        do {
            try p.run()
            p.waitUntilExit()
            return p.terminationStatus
        } catch {
            return -1
        }
    }
}
