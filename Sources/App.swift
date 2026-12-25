import SwiftUI
import ServiceManagement

@main @MainActor final class AppMain: NSObject, NSApplicationDelegate, NSPopoverDelegate {
    private let model = Model()
    private var item: NSStatusItem!
    private let popover = NSPopover()
    private var ticks = 0
    private var timer: Timer?

    static func main() {
        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)
        #if DEVTOOLS                                         // never in a normal build: they record sound and write files
        let args = CommandLine.arguments
        if args.count >= 5, args[1] == "--render" { render(Array(args.dropFirst(2))); return }
        if args.contains("--selftest") { Task { exit(await selfTest()) }; RunLoop.main.run(); return }
        if args.count >= 3, args[1] == "--capturetest" {
            Task { exit(await captureTest(args[2], app: args.count > 3 ? args[3] : "")) }; RunLoop.main.run(); return
        }
        if args.count >= 3, args[1] == "--streamtest" { Task { exit(await streamTest(args[2], app: args.count > 3 ? args[3] : nil, hold: args.count > 4 ? Double(args[4]) ?? 0 : 0)) }; RunLoop.main.run(); return }
        if args.count >= 3, args[1] == "--videotest" { Task { exit(await videoTest(args[2])) }; RunLoop.main.run(); return }
        if args.contains("--enginetest") { Task { exit(await engineTest()) }; RunLoop.main.run(); return }
        if args.contains("--powertest") { Task { exit(await powerTest()) }; RunLoop.main.run(); return }
        #endif
        let d = AppMain()
        app.delegate = d
        withExtendedLifetime(d) { app.run() }
    }

    func applicationDidFinishLaunching(_ n: Notification) {
        item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        item.autosaveName = "menubar-for-sonos"
        item.button?.target = self
        item.button?.action = #selector(toggle)
        let host = NSHostingController(rootView: Panel(model: model))
        host.sizingOptions = .preferredContentSize
        popover.contentViewController = host
        popover.behavior = .transient
        popover.delegate = self
        model.changed = { [weak self] in self?.drawIcon(); self?.setTimer() }
        drawIcon(); setTimer()
        Task { await model.refresh(); await model.checkHealth() }
        if CommandLine.arguments.contains("--open") {
            DispatchQueue.main.asyncAfter(deadline: .now() + 2) { MainActor.assumeIsolated { self.toggle() } }
        }
    }

    /// Runs only while the app is switched on.
    private func setTimer() {
        guard model.on != (timer != nil) else { return }
        timer?.invalidate(); timer = nil
        guard model.on else { return }
        let t = Timer(timeInterval: 2, repeats: true) { [weak self] _ in MainActor.assumeIsolated { self?.tick() } }
        RunLoop.main.add(t, forMode: .common)
        timer = t
    }

    /// Open: levels every 2 s, so a change made on the phone shows. Closed: every 30 s. Connection checks every 30 s.
    private func tick() {
        ticks += 1
        model.checkMac(open: popover.isShown)
        if popover.isShown || ticks % 15 == 0 { Task { await model.refresh() } }
        if ticks % 15 == 0, model.sending == nil { Task { await model.checkHealth() } }
    }

    @objc private func toggle() {
        guard let b = item.button else { return }
        if popover.isShown { popover.performClose(nil); return }
        model.checkMac(open: true)
        Task { await model.refresh() }
        NSApp.activate()
        popover.show(relativeTo: b.bounds, of: b, preferredEdge: .minY)
        popover.contentViewController?.view.window?.makeKey()
    }

    private func drawIcon() {
        let level = model.health?.level ?? "ok"
        let bad = level == "red" || !model.offline.isEmpty
        let warn = level == "amber" || model.error != nil
        let img = NSImage(systemSymbolName: "hifispeaker.2.fill", accessibilityDescription: !model.on ? "Sonos, off" : bad ? "Sonos, not connected" : warn ? "Sonos, check this" : "Sonos")
        img?.isTemplate = true
        item.button?.image = img
        item.button?.appearsDisabled = !model.on             // dimmed while off
        item.button?.contentTintColor = bad ? .systemRed : warn ? .systemOrange : nil
        item.button?.title = model.sending == nil && model.mac != .starting ? "" : " …"
        item.button?.imagePosition = .imageLeading
        #if DEVTOOLS
        report()
        #endif
    }

    #if DEVTOOLS
    /// What the app itself sees: app-state.json next to the settings.
    private func report() {
        let f = item.button?.window?.frame ?? .zero
        let d: [String: Any] = ["at": ISO8601DateFormatter().string(from: Date()), "groups": model.levels?.groups.map(\.title) ?? [],
                                "offline": model.offline, "error": model.error ?? "", "health": model.health?.level ?? "unknown",
                                "on": model.on, "engine_running": model.engine.isRunning, "icon_visible": item.isVisible, "icon_frame": NSStringFromRect(f), "panel_open": popover.isShown,
                                "login_item": SMAppService.mainApp.status == .enabled, "mac_stream": "\(model.mac)", "mac_kind": model.kind.rawValue,
                                "mac_quiet": model.quiet, "mac_source": model.source.name]
        let dir = URL.applicationSupportDirectory.appending(path: "Menu Bar for Sonos")
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try? JSONSerialization.data(withJSONObject: d, options: [.prettyPrinted, .sortedKeys]).write(to: dir.appendingPathComponent("app-state.json"), options: .atomic)
    }

    /// Draws the panel from saved answers into a PNG, for checking the look without clicking.
    private static func render(_ a: [String]) {
        let m = Model(on: !a.contains("off"))
        m.levels = try! JSONDecoder().decode(Levels.self, from: Data(contentsOf: URL(fileURLWithPath: a[0])))
        m.health = try! JSONDecoder().decode(Health.self, from: Data(contentsOf: URL(fileURLWithPath: a[1])))
        if a.contains("streaming") { m.mac = .on }
        m.kind = a.contains("video") ? .video : .music
        if a.contains("blocked") { m.blocked = true }
        if a.contains("quiet") { m.quiet = true }
        if a.contains("refused") { m.refused = true }
        m.grouping = a.contains("grouping")
        let v = NSHostingView(rootView: Panel(model: m).background(Color(nsColor: .windowBackgroundColor)))
        let w = NSWindow(contentRect: .init(x: -3000, y: -3000, width: 300, height: 100), styleMask: .borderless, backing: .buffered, defer: false)
        w.appearance = NSAppearance(named: a.contains("dark") ? .darkAqua : .aqua)
        w.contentView = v
        w.setContentSize(v.fittingSize)
        w.orderFrontRegardless()
        RunLoop.main.run(until: Date().addingTimeInterval(0.6))
        let rep = v.bitmapImageRepForCachingDisplay(in: v.bounds)!
        v.cacheDisplay(in: v.bounds, to: rep)
        try! rep.representation(using: .png, properties: [:])!.write(to: URL(fileURLWithPath: a[2]))
    }
    #endif
}
