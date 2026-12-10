import SwiftUI
import AppKit

/// Routes `ucloud-monitor://select/<job id>` (widget taps) into the model.
/// The popover scene doesn't expose `.onOpenURL`, so we register the classic
/// Apple Event handler for GET URL events.
final class URLEventHub: NSObject {
    static let shared = URLEventHub()
    var handler: ((URL) -> Void)?

    @objc func handleGetURL(_ event: NSAppleEventDescriptor, replyEvent: NSAppleEventDescriptor) {
        guard let string = event.paramDescriptor(forKeyword: keyDirectObject)?.stringValue,
              let url = URL(string: string) else { return }
        DispatchQueue.main.async { self.handler?(url) }
    }
}

@main
struct UCloudMonitorApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate

    var body: some Scene {
        Settings { EmptyView() }
    }
}

/// Owns the status item and the popover — the same `NSStatusItem` +
/// `NSPopover` pair SSHPortBar uses, so the popover carries the system's own
/// arrow, chrome and shadow instead of a hand-built window (the MenuBarExtra
/// window could never get a real arrow).
@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    // Strong ownership for the whole app lifetime — the poll Task's
    // `[weak self]` must never go silent.
    let model = MonitorModel()

    private var statusItem: NSStatusItem!
    private var popover: NSPopover!
    private var isShowingMenu = false

    func applicationDidFinishLaunching(_ notification: Notification) {
        model.start()

        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        if let button = statusItem.button {
            // The hand-drawn template rocket: SF-symbol label paths rendered
            // a blank status item on this macOS build.
            button.image = StatusBarIcon.rocket
            button.setAccessibilityLabel("ucloud-monitor")
            button.target = self
            button.action = #selector(statusItemClicked(_:))
            button.sendAction(on: [.leftMouseUp, .rightMouseUp])
        }

        popover = NSPopover()
        popover.behavior = .transient
        // QA hook, same idea as SSHPortBar's: `--debug-popover` opens the
        // popover by itself a few seconds after launch and keeps it open, so
        // its look can be screenshotted without a click.
        if ProcessInfo.processInfo.arguments.contains("--debug-popover") {
            popover.behavior = .applicationDefined
        }
        // QA hooks: which sheet the popover auto-opens for a screenshot.
        if ProcessInfo.processInfo.arguments.contains("--debug-settings") {
            model.debugOpenSheet = "settings"
        }
        if ProcessInfo.processInfo.arguments.contains("--debug-status") {
            model.debugOpenSheet = "status"
        }
        // QA hook: preselect the popover's chart tab (vizSelectedTab is
        // in-memory only, so a relaunch would otherwise always show the
        // first tab — this pins e.g. the 8-series GPU tab for screenshots).
        // Applied twice: the stream's tab-validity check nils the value
        // until the job's charts have arrived, so a late re-apply sticks.
        if let tab = ProcessInfo.processInfo.arguments.first(where: { $0.hasPrefix("--debug-tab=") })?.dropFirst("--debug-tab=".count) {
            let value = String(tab)
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in self?.model.vizSelectedTab = value }
            DispatchQueue.main.asyncAfter(deadline: .now() + 10) { [weak self] in self?.model.vizSelectedTab = value }
        }
        popover.contentSize = NSSize(width: 530, height: 520)
        popover.contentViewController = NSHostingController(rootView: PopoverView(model: model))

        URLEventHub.shared.handler = { [model] url in
            model.handleWidgetURL(url)
        }
        installURLHandler()
        // SwiftUI installs its own GET-URL Apple Event handler during scene
        // setup, which replaces ours (one handler per event type — last one
        // wins) and then swallows the event. Re-install after the framework
        // has settled.
        NotificationCenter.default.addObserver(
            forName: NSApplication.didFinishLaunchingNotification,
            object: nil, queue: .main) { _ in installURLHandler() }
        DispatchQueue.main.asyncAfter(deadline: .now() + 3) { installURLHandler() }
        // Notification banners, even while our own popover is frontmost.
        Notifier.installDelegate()

        if ProcessInfo.processInfo.arguments.contains("--debug-popover") {
            DispatchQueue.main.asyncAfter(deadline: .now() + 4) { [weak self] in
                guard let self, let button = self.statusItem.button else { return }
                self.popover.show(relativeTo: button.bounds, of: button, preferredEdge: .minY)
                NSApp.activate(ignoringOtherApps: true)
            }
        }
        if ProcessInfo.processInfo.arguments.contains("--debug-extend-feedback") {
            // QA: play the "+ time" success ✓ on the featured job without
            // touching the API (pairs with --debug-popover).
            DispatchQueue.main.asyncAfter(deadline: .now() + 9) { [weak self] in
                guard let self else { return }
                let jobId = self.model.featuredJobId ?? self.model.jobs.first?.id ?? ""
                self.model.extendFeedback = .init(jobId: jobId, hours: 8)
            }
        }
    }

    @objc private func statusItemClicked(_ sender: NSStatusBarButton) {
        if isShowingMenu { return }

        let event = NSApp.currentEvent
        let isControlClick = event?.modifierFlags.contains(.control) ?? false
        let isRightClick = event?.type == .rightMouseUp

        if isControlClick || isRightClick {
            if popover.isShown {
                popover.performClose(sender)
            }
            showMenu(sender)
        } else {
            togglePopover(sender)
        }
    }

    private func showMenu(_ sender: NSStatusBarButton) {
        let menu = NSMenu()
        let open = NSMenuItem(title: "Open UCloud", action: #selector(openWeb(_:)), keyEquivalent: "")
        open.target = self
        menu.addItem(open)
        menu.addItem(.separator())
        menu.addItem(NSMenuItem(title: "Quit ucloud-monitor", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q"))

        isShowingMenu = true
        statusItem.menu = menu
        sender.performClick(nil)
        DispatchQueue.main.async {
            self.statusItem.menu = nil
            self.isShowingMenu = false
        }
    }

    @objc private func openWeb(_ sender: Any) {
        model.openWeb()
    }

    private func togglePopover(_ sender: AnyObject) {
        if popover.isShown {
            popover.performClose(sender)
        } else if let button = statusItem.button {
            popover.show(relativeTo: button.bounds, of: button, preferredEdge: .minY)
            NSApp.activate(ignoringOtherApps: true)
        }
    }
}

/// The status-item rocket, hand-drawn as a template image (black shapes +
/// alpha only, so the system tints it for light and dark menu bars).
/// The SF Symbols catalog on this macOS build has no "rocket" — every
/// symbol-based path resolved to nil/blank — so nothing here depends on
/// symbol lookup.
enum StatusBarIcon {
    static var rocket: NSImage {
        let icon = NSImage(size: NSSize(width: 20, height: 20), flipped: false) { canvas in
            guard let context = NSGraphicsContext.current else { return false }
            context.saveGraphicsState()

            // Tilt 45° toward the upper right and scale so the rotated
            // rocket fills the canvas (max radial extent ≈ 10.2 design units
            // → 0.88 × 10.2 ≈ 9.0 ≤ 10).
            context.cgContext.translateBy(x: canvas.midX, y: canvas.midY)
            context.cgContext.rotate(by: -.pi / 4)
            context.cgContext.scaleBy(x: 0.88, y: 0.88)
            context.cgContext.translateBy(x: -6, y: -11)   // design-space center

            let fill = NSColor.black
            fill.setFill()

            // Body + nose cone (design space: 12 wide, 22 tall, nose up).
            let body = NSBezierPath()
            body.move(to: NSPoint(x: 6, y: 21.2))
            body.curve(to: NSPoint(x: 3.0, y: 13.5),
                       controlPoint1: NSPoint(x: 3.9, y: 18.6),
                       controlPoint2: NSPoint(x: 3.0, y: 16.0))
            body.line(to: NSPoint(x: 3.0, y: 6.0))
            body.line(to: NSPoint(x: 9.0, y: 6.0))
            body.line(to: NSPoint(x: 9.0, y: 13.5))
            body.curve(to: NSPoint(x: 6, y: 21.2),
                       controlPoint1: NSPoint(x: 9.0, y: 16.0),
                       controlPoint2: NSPoint(x: 8.1, y: 18.6))
            body.close()
            body.fill()

            // Fins.
            for mirror in [false, true] {
                let fin = NSBezierPath()
                fin.move(to: NSPoint(x: mirror ? 9.0 : 3.0, y: 9.8))
                fin.line(to: NSPoint(x: mirror ? 11.6 : 0.4, y: 4.4))
                fin.line(to: NSPoint(x: mirror ? 9.0 : 3.0, y: 5.2))
                fin.close()
                fin.fill()
            }

            // Exhaust flame.
            let flame = NSBezierPath()
            flame.move(to: NSPoint(x: 4.6, y: 5.2))
            flame.line(to: NSPoint(x: 7.4, y: 5.2))
            flame.line(to: NSPoint(x: 6, y: 1.2))
            flame.close()
            flame.fill()

            // Porthole punched out of the body (alpha hole — template-safe).
            context.compositingOperation = .destinationOut
            NSBezierPath(ovalIn: NSRect(x: 4.2, y: 12.4, width: 3.6, height: 3.6)).fill()
            context.compositingOperation = .sourceOver

            context.restoreGraphicsState()
            return true
        }
        icon.isTemplate = true
        return icon
    }
}

/// Registers the `ucloud-monitor://` Apple Event handler on the shared hub.
private func installURLHandler() {
    NSAppleEventManager.shared().setEventHandler(
        URLEventHub.shared,
        andSelector: #selector(URLEventHub.handleGetURL(_:replyEvent:)),
        forEventClass: AEEventClass(kInternetEventClass),
        andEventID: AEEventID(kAEGetURL))
}
