import Foundation
import AppKit

public enum AudioDriverInstallError: Error, LocalizedError {
    case driverBundleNotFound
    case userCancelled
    case executionFailed(String)

    public var errorDescription: String? {
        switch self {
        case .driverBundleNotFound:
            return "MonitorLuxAudio.driver bundle not found inside application resources."
        case .userCancelled:
            return "Administrator authorization cancelled."
        case .executionFailed(let msg):
            return msg
        }
    }
}

/// CoreAudio HAL 虚拟音频驱动安全安装/卸载器（标准 `/Library/Audio/Plug-Ins/HAL/` 路径，不触碰任何隐私覆盖权限）
public enum AudioDriverInstaller {
    private static func shellSingleQuote(_ path: String) -> String {
        "'" + path.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    public static func installShellCommand(sourceURL: URL) -> String {
        let src = shellSingleQuote(sourceURL.path)
        let dst = shellSingleQuote(AudioProxyBridge.driverInstallPath)
        return [
            "mkdir -p /Library/Audio/Plug-Ins/HAL",
            "rm -rf \(dst)",
            "cp -R \(src) \(dst)",
            "chown -R root:wheel \(dst)",
            "chmod -R u+rwX,go+rX,go-w \(dst)",
            "xattr -cr \(dst)",
            "killall coreaudiod || true"
        ].joined(separator: " && ")
    }

    public static func uninstallShellCommand() -> String {
        let dst = shellSingleQuote(AudioProxyBridge.driverInstallPath)
        return "rm -rf \(dst) && (killall coreaudiod || true)"
    }

    /// 通过 macOS 原生管理员授权窗口安装（供 GUI 按钮调用）
    public static func installWithAdminPrompt() throws {
        guard let src = AudioProxyBridge.bundledDriverURL() else {
            throw AudioDriverInstallError.driverBundleNotFound
        }
        try runPrivilegedShell(installShellCommand(sourceURL: src))
    }

    /// 通过 macOS 原生管理员授权窗口卸载（供 GUI 按钮调用）
    public static func uninstallWithAdminPrompt() throws {
        try runPrivilegedShell(uninstallShellCommand())
    }

    private static func runPrivilegedShell(_ command: String) throws {
        let escaped = command
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
        let source = "do shell script \"\(escaped)\" with administrator privileges"
        guard let script = NSAppleScript(source: source) else {
            throw AudioDriverInstallError.executionFailed("Unable to create authorization script.")
        }
        var errInfo: NSDictionary?
        _ = script.executeAndReturnError(&errInfo)
        if let errInfo {
            let errNum = (errInfo[NSAppleScript.errorNumber] as? Int) ?? 0
            if errNum == -128 {
                throw AudioDriverInstallError.userCancelled
            }
            let msg = (errInfo[NSAppleScript.errorMessage] as? String) ?? "Authorization failed (\(errNum))"
            throw AudioDriverInstallError.executionFailed(msg)
        }
    }
}
