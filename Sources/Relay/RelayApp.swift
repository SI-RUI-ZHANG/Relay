import AppKit
import SwiftUI

@main @MainActor struct RelayApp {
    nonisolated static let version =
        Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "0.0.0"

    static func main() {
        let app = NSApplication.shared
        let delegate = Delegate()
        app.setActivationPolicy(.accessory)
        app.delegate = delegate
        withExtendedLifetime(delegate) { app.run() }
    }
}

@MainActor private final class Delegate: NSObject, NSApplicationDelegate {
    private var outsideClick: Any?
    private var timer: Timer?
    private var quitting = false
    private var stopped = false
    private var signalSource: DispatchSourceSignal?
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        if model.demo || stopped { return .terminateNow }
        guard !quitting else { return .terminateCancel }
        quitting = true
        // A deferred AppKit quit can starve MainActor work in its modal run loop.
        Task {
            if await model.prepareToQuit() {
                stopped = true
                sender.terminate(nil)
            } else {
                quitting = false; show()
            }
        }
        return .terminateCancel
    }

    let args = Array(CommandLine.arguments.dropFirst())
    lazy var model = MenuModel(
        demo: args.contains("--demo"), english: args.contains("--en") ? true : args.contains("--zh") ? false : nil)
    lazy var window = MenuWindow(RelayPanel(model: model))
    lazy var item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)

    func applicationDidFinishLaunching(_ notification: Notification) {
        if model.demo && args.contains("--login-on") { model.setLoginItem(true) }
        if model.demo && args.contains("--auto-resume") { model.autoResume = true }
        if model.demo && args.contains("--single") { model.rows = [model.rows[1]] }
        if model.demo && args.contains("--one-meter") {
            for index in model.rows.indices {
                guard let usage = model.rows[index].usage else { continue }
                model.rows[index].usage = Usage(
                    fetched: model.now, windows: Array(usage.windows.suffix(1)), resets: usage.resets)
            }
        }
        if model.demo && args.contains("--restart") {
            model.restartPhase = args.contains("--busy") ? .blocked : args.contains("--closed") ? .open : .ready
            if model.restartPhase == .open { model.selected = nil }
        } else if model.demo && args.contains("--switching") {
            model.previewSwitch()
        }
        if model.demo && args.contains("--coupons"), let usage = model.rows[0].usage {
            let coupons = (1...7).map { day in
                ResetCredit(id: String(day), expires: day < 7 ? model.now.addingTimeInterval(Double(day) * 82000) : nil)
            }
            model.rows[0].usage = Usage(
                fetched: model.now, windows: usage.windows, resets: Inventory(count: coupons.count, credits: coupons))
        }
        if model.demo && (args.contains("--failed") || args.contains("--loading")) {
            model.rows[0].usage = nil
            model.rows[0].loading = args.contains("--loading")
            model.rows[0].usageFailed = !model.rows[0].loading
        }
        if model.demo && args.contains("--welcome") { model.rows = []; model.selected = nil }
        if model.demo && args.contains("--waiting") { model.reopen = {}; model.working = true }
        if let i = args.firstIndex(of: "--snapshot"), args.indices.contains(i + 1) {
            do { try Snapshot.write(model: model, dark: args.contains("--dark"), to: args[i + 1]); exit(0) } catch {
                exit(1)
            }
        }
        if !model.demo {
            signal(SIGTERM, SIG_IGN)
            let source = DispatchSource.makeSignalSource(signal: SIGTERM, queue: .main)
            source.setEventHandler { NSApp.terminate(nil) }
            source.resume(); signalSource = source
        }
        model.showPanel = { [weak self] in self?.show() }
        guard let button = item.button else { NSApp.terminate(nil); return }
        button.image = NSImage(systemSymbolName: "arrow.triangle.2.circlepath", accessibilityDescription: "Relay")
        button.toolTip = "Relay"
        button.target = self; button.action = #selector(toggle)
        button.imagePosition = .imageLeading
        button.font = .systemFont(ofSize: 12, weight: .medium)
        window.onClose = { [weak self] in
            guard let self else { return }
            if let outsideClick { NSEvent.removeMonitor(outsideClick); self.outsideClick = nil }
            self.item.button?.highlight(false)
            self.model.panelOpen = false
        }
        timer = Timer.scheduledTimer(withTimeInterval: MenuModel.refreshInterval, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.model.refresh(onlyStale: true) }
        }
        model.onChange = { [weak self] in
            guard let self, let button = self.item.button else { return }
            let remaining = self.model.remaining
            let title = remaining.map { " " + String($0) + "%" } ?? ""
            guard remaining == nil || button.title != title else { return }
            button.title = title
            button.image = Self.symbol(remaining)
        }
        let center = NSWorkspace.shared.notificationCenter
        for event in [NSWorkspace.didLaunchApplicationNotification, NSWorkspace.didTerminateApplicationNotification] {
            center.addObserver(self, selector: #selector(desktopChanged(_:)), name: event, object: nil)
        }
        Task {
            await model.start()
            model.onChange()
            if model.selected == nil || !model.enabled || model.notice != nil
                || args.contains("--open")
            {
                show()
            }
        }
    }
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        show(); return true
    }
    @objc private func desktopChanged(_ note: Notification) {
        guard let application = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication,
            application.bundleIdentifier == Installation.bundleID
        else { return }
        model.desktopChanged()
    }
    @objc func toggle() { if window.isOpen { window.close() } else { show() } }
    private static func symbol(_ remaining: Int?) -> NSImage {
        let image = NSImage(size: NSSize(width: 16, height: 16), flipped: false) { _ in
            let center = NSPoint(x: 8, y: 8)
            let ring = NSBezierPath(ovalIn: NSRect(x: 1.75, y: 1.75, width: 12.5, height: 12.5))
            ring.lineWidth = 2.25
            NSColor.black.withAlphaComponent(0.26).setStroke(); ring.stroke()
            NSColor.black.setStroke()
            if let remaining, remaining > 0 {
                let arc = NSBezierPath()
                arc.appendArc(
                    withCenter: center, radius: 6.25, startAngle: 90,
                    endAngle: 90 - 3.6 * Double(remaining), clockwise: true)
                arc.lineWidth = ring.lineWidth; arc.lineCapStyle = .round; arc.stroke()
            } else {
                let mark = NSBezierPath()
                mark.move(to: .init(x: 5.75, y: 8)); mark.line(to: .init(x: 10.25, y: 8))
                mark.lineWidth = 1.6; mark.lineCapStyle = .round; mark.stroke()
            }
            return true
        }
        image.isTemplate = true
        return image
    }

    func show() {
        guard model.ready || model.setupFailure != nil, !window.isOpen,
            let frame = item.button?.window?.frame
        else { return }
        model.panelOpen = true
        outsideClick = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown, .otherMouseDown]) {
            [weak self] _ in self?.window.close()
        }
        window.open(under: frame); item.button?.highlight(true)
    }
}
