import AppKit

MainActor.assumeIsolated {
    let args = CommandLine.arguments
    if let idx = args.firstIndex(of: "--render-screenshots"), idx + 1 < args.count {
        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)
        ScreenshotRenderer.renderAll(to: args[idx + 1])
        exit(0)
    }

    let myBundleID = Bundle.main.bundleIdentifier ?? "io.github.go1f.monitorlux"
    let others = NSRunningApplication.runningApplications(withBundleIdentifier: myBundleID)
        .filter { $0.processIdentifier != ProcessInfo.processInfo.processIdentifier }
    if !others.isEmpty {
        others.first?.activate()
        exit(0)
    }

    let app = NSApplication.shared
    let delegate = AppDelegate()
    app.delegate = delegate
    app.run()
}
