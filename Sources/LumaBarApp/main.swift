import AppKit

MainActor.assumeIsolated {
    let myBundleID = Bundle.main.bundleIdentifier ?? "io.github.go1f.lumabar"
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
