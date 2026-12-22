import AppKit
import SwiftUI
import CoreGraphics
import MonitorLuxCore

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, NSWindowDelegate {
    private var statusItem: NSStatusItem?
    private let popover = NSPopover()
    private var settingsWindow: NSWindow?
    private let state = MonitorLuxState()
    private var outsideClickMonitor: Any?
    private var localKeyMonitor: Any?
    private var reconfigDebounce: DispatchWorkItem?
    private var sigTermSource: DispatchSourceSignal?
    private var sigIntSource: DispatchSourceSignal?

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.accessory)
        setupSignalHandlers()
        setupStatusItem()
        setupPopover()
        observeSystemEvents()
        state.refreshDisplays(syncDDCIfStale: true)
    }

    private func setupSignalHandlers() {
        signal(SIGTERM, SIG_IGN)
        signal(SIGINT, SIG_IGN)
        let term = DispatchSource.makeSignalSource(signal: SIGTERM, queue: .main)
        term.setEventHandler { NSApp.terminate(nil) }
        term.resume()
        sigTermSource = term

        let intr = DispatchSource.makeSignalSource(signal: SIGINT, queue: .main)
        intr.setEventHandler { NSApp.terminate(nil) }
        intr.resume()
        sigIntSource = intr
    }

    private func setupStatusItem() {
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        if let button = item.button {
            let cfg = NSImage.SymbolConfiguration(pointSize: 15, weight: .regular)
            button.image = NSImage(systemSymbolName: "sun.max", accessibilityDescription: "MonitorLux")?.withSymbolConfiguration(cfg)
            button.image?.isTemplate = true
            button.action = #selector(togglePopover(_:))
            button.target = self
        }
        statusItem = item
    }

    private func setupPopover() {
        popover.behavior = .transient
        popover.animates = true
        let hosting = NSHostingController(
            rootView: MenuBarPopoverView(
                state: state,
                onOpenSettings: { [weak self] in self?.openSettingsWindow() },
                onQuit: { NSApp.terminate(nil) }
            )
        )
        hosting.sizingOptions = .preferredContentSize
        popover.contentViewController = hosting
    }

    @objc private func togglePopover(_ sender: AnyObject?) {
        guard let button = statusItem?.button else { return }
        if popover.isShown {
            closePopover()
        } else {
            state.refreshDisplays(syncDDCIfStale: true)
            popover.show(relativeTo: button.bounds, of: button, preferredEdge: .minY)
            NSApp.activate(ignoringOtherApps: true)
            startPopoverMonitors()
        }
    }

    private func closePopover() {
        popover.performClose(nil)
        stopPopoverMonitors()
    }

    private func startPopoverMonitors() {
        stopPopoverMonitors()
        outsideClickMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown]) { [weak self] _ in
            guard let self, self.popover.isShown else { return }
            self.closePopover()
        }
        localKeyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let self else { return event }
            let mods = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
            if mods == .command {
                if event.charactersIgnoringModifiers == "," {
                    self.openSettingsWindow()
                    return nil
                } else if event.charactersIgnoringModifiers == "q" {
                    NSApp.terminate(nil)
                    return nil
                }
            }
            return event
        }
    }

    private func stopPopoverMonitors() {
        if let monitor = outsideClickMonitor {
            NSEvent.removeMonitor(monitor)
            outsideClickMonitor = nil
        }
        if let keyMon = localKeyMonitor {
            NSEvent.removeMonitor(keyMon)
            localKeyMonitor = nil
        }
    }

    private func openSettingsWindow() {
        closePopover()
        if let existing = settingsWindow {
            NSApp.setActivationPolicy(.regular)
            existing.makeKeyAndOrderFront(nil)
            NSApp.activate(ignoringOtherApps: true)
            return
        }

        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 520, height: 708),
            styleMask: [.titled, .closable, .miniaturizable],
            backing: .buffered,
            defer: false
        )
        window.title = L10n.t("MonitorLux Settings", "MonitorLux 设置")
        window.center()
        window.isReleasedWhenClosed = false
        window.delegate = self
        window.contentView = NSHostingView(rootView: SettingsWindowView(state: state))
        settingsWindow = window

        NSApp.setActivationPolicy(.regular)
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    func windowWillClose(_ notification: Notification) {
        if (notification.object as? NSWindow) == settingsWindow {
            NSApp.setActivationPolicy(.accessory)
        }
    }

    private func observeSystemEvents() {
        NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didWakeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.scheduleRefresh(delay: 1.4, forceDDC: true)
            }
        }

        let userInfo = UnsafeMutableRawPointer(Unmanaged.passUnretained(self).toOpaque())
        CGDisplayRegisterReconfigurationCallback({ _, flags, ptr in
            guard let ptr else { return }
            let relevant: CGDisplayChangeSummaryFlags = [.addFlag, .removeFlag, .setModeFlag, .enabledFlag, .disabledFlag]
            guard !flags.intersection(relevant).isEmpty else { return }
            let delegate = Unmanaged<AppDelegate>.fromOpaque(ptr).takeUnretainedValue()
            DispatchQueue.main.async {
                delegate.scheduleRefresh(delay: 0.9, forceDDC: false)
            }
        }, userInfo)
    }

    private func scheduleRefresh(delay: TimeInterval, forceDDC: Bool) {
        reconfigDebounce?.cancel()
        let work = DispatchWorkItem { [weak self] in
            self?.state.refreshDisplays(syncDDCIfStale: forceDDC)
        }
        reconfigDebounce = work
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
    }

    func applicationWillTerminate(_ notification: Notification) {
        state.audioProxy.shutdown()
        state.hotkeys.stop()
        stopPopoverMonitors()
    }
}
