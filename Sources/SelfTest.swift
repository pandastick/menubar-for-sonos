#if DEVTOOLS                                                 // build.sh --devtools
import Foundation

/// `MenuBarForSonos --enginetest`: the engine inside this binary starts, answers, and ends. Asks no speaker anything.
@MainActor func engineTest() async -> Int32 {
    let e = Engine()
    do {
        try await e.ask("stream-stop")
        print("PASS the engine answers")
        do { try await e.ask("stream-start", ["group": "x"]); print("FAIL no error"); return 1 }
        catch { print("PASS an error arrives:", error.localizedDescription) }
        await e.stop()
        print(e.isRunning ? "FAIL still running" : "PASS it ends")
        return e.isRunning ? 1 : 0
    } catch { print("FAIL", error.localizedDescription); return 1 }
}

/// `MenuBarForSonos --selftest`: drives the model as the panel does, against the live speakers, then restores the levels.
/// Audible: the group dips by up to 8 points for a few seconds.
@MainActor func selfTest() async -> Int32 {
    let m = Model(on: true)
    var failed: Int32 = 0
    func check(_ name: String, _ ok: Bool, _ note: String = "") { print(ok ? "PASS" : "FAIL", name, note); if !ok { failed = 1 } }
    func pause(_ s: Double) async { try? await Task.sleep(for: .seconds(s)) }
    func speakers(_ id: String) async -> Group? {            // asked fresh, not the model's own picture
        guard let d = try? await m.engine.ask("levels") else { return nil }
        return try? JSONDecoder().decode(Levels.self, from: d).groups.first { $0.id == id }
    }
    await m.refresh()
    guard let g = m.active.first, let start = g.volume, start > 12 else { print("FAIL no group, or too quiet to test"); return 1 }
    print("group", g.title, start, g.rooms.map { "\($0.name) \($0.volume ?? -1)" })
    let name = "zz selftest"
    m.run("save", "profile-save", ["name": name, "rooms": g.names]); await pause(4)
    let p = m.profiles(for: g).first { $0.name == name }
    check("profile saved and shown as current", p.map { m.isCurrent($0, g) } ?? false)

    m.drag(true, group: g, master: true)
    for v in stride(from: start, through: start - 8, by: -1) { m.setMaster(g, v); await pause(0.03) }
    m.drag(false, group: g, master: true); await pause(5)
    var now = await speakers(g.id)
    check("fast master drag lands on the last value", abs((now?.volume ?? -99) - (start - 8)) <= 1, "\(now?.volume ?? -1)")
    check("panel agrees with the speakers", m.active.first?.rooms == now?.rooms)
    if let p { check("profile no longer current", !m.isCurrent(p, now ?? g)) }

    if let r = now?.rooms.last, let v = r.volume {
        m.drag(true, group: g, master: false)
        for k in 1...4 { m.setRoom(g, r, v - k); await pause(0.03) }
        m.drag(false, group: g, master: false); await pause(4)
        let after = await speakers(g.id)
        check("room slider moves only its room", after?.rooms.last?.volume == v - 4
              && after?.rooms.dropLast().map(\.volume) == now?.rooms.dropLast().map(\.volume))
    }
    m.run("apply", "profile-apply", ["name": name, "rooms": g.names]); await pause(5)
    now = await speakers(g.id)
    check("applying the profile restores every room", now?.rooms.map(\.volume) == g.rooms.map(\.volume), "\(now?.rooms.map { $0.volume ?? -1 } ?? [])")
    m.run("delete", "profile-delete", ["name": name, "rooms": g.names]); await pause(4)
    check("profile deleted", !m.profiles(for: g).contains { $0.name == name })
    check("no error left", m.error == nil && m.offline.isEmpty, m.error ?? m.offline)
    return failed
}

/// `MenuBarForSonos --capturetest out.flac [bundle id]`: 6 seconds of this Mac's sound into a file, no speakers involved.
/// Start it with `open -n -a "Menu Bar for Sonos" --args …`, so macOS sees the app and not the terminal as the one listening.
@MainActor func captureTest(_ out: String, app: String) async -> Int32 {
    func say(_ s: String) { try? s.write(toFile: out + ".txt", atomically: true, encoding: .utf8) }
    if AudioPermission.granted == nil { say("waiting for the permission question"); _ = await AudioPermission.ask() }
    guard AudioPermission.granted == true else { say("FAIL no permission"); return 1 }
    final class Tape: @unchecked Sendable { var frames: [Data] = [] }      // written on one queue, read after stop()
    let tape = Tape()
    let audio = MacAudio()
    do { try audio.start(app: app) { tape.frames.append($0); return true } } catch { say("FAIL " + error.localizedDescription); return 1 }
    try? await Task.sleep(for: .seconds(6))
    let quiet = audio.quietFor, playing = MacAudio.playing().map(\.name)
    audio.stop()
    try? Data(tape.frames.joined()).write(to: URL(fileURLWithPath: out))
    say("frames \(tape.frames.count - 1), last sound \(Int(quiet)) s ago, playing: \(playing.joined(separator: ", "))")
    return 0
}

/// `MenuBarForSonos --streamtest out.txt`: the panel's switch from start to stop on the live speakers, without a sound: it
/// streams an app that does not exist, unless you name one. `hold` keeps it on that many seconds first. Refuses to run while Sonos plays. Start it with `open -n`, as above.
@MainActor func streamTest(_ out: String, app: String? = nil, hold: Double = 0) async -> Int32 {
    var lines: [String] = [], failed: Int32 = 0
    func check(_ name: String, _ ok: Bool, _ note: String = "") {
        lines.append((ok ? "PASS " : "FAIL ") + name + " " + note); if !ok { failed = 1 }
        try? lines.joined(separator: "\n").write(toFile: out, atomically: true, encoding: .utf8)
    }
    func until(_ s: Double, _ f: () -> Bool) async { let end = Date() + s; while !f(), Date() < end { try? await Task.sleep(for: .seconds(0.2)) } }
    let m = Model(on: true)
    m.source = .init(id: app ?? "com.example.none", name: "Test")
    await m.refresh()
    guard let first = m.active.first, !first.playing else { check("speakers idle", false, "playing or unreachable, not touched"); return 1 }
    var t = Date(); m.startMac()
    await until(40) { m.mac != .starting }
    check("switch on", m.mac == .on, String(format: "%.1f s ", Date().timeIntervalSince(t)) + (m.error ?? ""))
    await m.refresh()
    check("panel names the source", m.active.first.map { $0.playing && $0.source == "from this Mac" } ?? false)
    if app == nil {
        try? await Task.sleep(for: .seconds(9)); m.checkMac(open: false)
        check("says that nothing plays", m.quiet)
    }
    let end = Date() + hold; var bad = 0
    while Date() < end, m.mac == .on {
        try? await Task.sleep(for: .seconds(5)); await m.refresh()
        if m.active.first?.playing != true { bad += 1 }
    }
    if hold > 0 { check("holds \(Int(hold)) s", m.mac == .on && bad == 0, "\(bad) bad polls") }
    if let one = m.levels?.targets.last(where: { $0.rooms.count == 1 && !first.names.elementsEqual($0.rooms) }),
       let home = m.levels?.targets.first(where: { $0.rooms.sorted() == first.names }) {
        for target in [one, home] {
            t = Date(); m.send(target); await until(75) { m.sending == nil }
            await m.refresh()
            check("moves to \(target.label)", m.error == nil && m.mac == .on && m.active.first?.names == target.rooms.sorted() && m.active.first?.playing == true,
                  String(format: "%.1f s ", Date().timeIntervalSince(t)) + (m.error ?? ""))
        }
    }
    await m.stopMac(); try? await Task.sleep(for: .seconds(1)); await m.refresh()
    check("switch off stops the speakers", m.mac == .off && !(m.levels?.groups.contains(where: \.playing) ?? true))
    check("no error left", m.error == nil && m.offline.isEmpty, m.error ?? m.offline)
    lines.append("END"); check("done", true)
    return failed
}

/// `MenuBarForSonos --videotest out.txt`: Video on, to a room outside the group, back, off. Silent if nothing plays on the
/// Mac. Needs Accessibility. Ends on the output and the rooms it found. Start it with `open -n`, as above.
@MainActor func videoTest(_ out: String) async -> Int32 {
    var lines: [String] = [], failed: Int32 = 0
    func check(_ name: String, _ ok: Bool, _ note: String = "") {
        lines.append((ok ? "PASS " : "FAIL ") + name + " " + note); if !ok { failed = 1 }
        try? lines.joined(separator: "\n").write(toFile: out, atomically: true, encoding: .utf8)
    }
    let m = Model(on: true), before = AirPlay.outputUID, mode = m.kind
    await m.refresh()
    guard m.mac == .off, !AirPlay.isOn, let first = m.active.first, !first.playing else { check("Mac and speakers idle", false, "not touched"); return 1 }
    func volumes() -> [String: Int] { Dictionary(uniqueKeysWithValues: (m.levels?.groups ?? []).flatMap(\.rooms).map { ($0.name, $0.volume ?? -1) }) }
    let loud = volumes()
    m.kind = .video
    func step(_ name: String, _ rooms: [String], _ go: () -> Void, _ busy: () -> Bool) async {
        let t = Date(); go()
        while busy(), Date().timeIntervalSince(t) < 100 { try? await Task.sleep(for: .seconds(0.2)) }
        let took = Date().timeIntervalSince(t)
        try? await Task.sleep(for: .seconds(1)); await m.refresh()
        let g = m.levels?.groups.first { $0.source == "AirPlay" }
        check(name, m.mac == .on && AirPlay.isOn && m.error == nil && g?.names == rooms.sorted(), String(format: "%.1f s ", took) + (m.error ?? "") + (m.blocked ? "Accessibility is missing" : ""))
    }
    await step("video on " + first.title, first.names, { m.startMac() }, { m.mac == .starting })
    guard m.mac == .on else { return 1 }
    if let one = m.levels?.targets.last(where: { $0.rooms.count == 1 && $0.rooms != [first.names[0]] }),
       let home = m.levels?.targets.first(where: { $0.rooms.sorted() == first.names }) {
        for t in [one, home] { await step("moves to " + t.label, t.rooms, { m.send(t) }, { m.sending != nil }) }
    }
    check("volumes unchanged", volumes() == loud, "\(volumes())")
    await m.stopMac(); try? await Task.sleep(for: .seconds(1)); await m.refresh()
    check("off: the Mac's own output is back", m.mac == .off && AirPlay.outputUID == before, AirPlay.outputUID)
    UserDefaults.standard.set(mode.rawValue, forKey: "macKind")
    lines.append("END"); check("done", true)
    return failed
}

/// `MenuBarForSonos --powertest`: off ends the helper and keeps it off, on brings everything back. Changes nothing on the speakers.
@MainActor func powerTest() async -> Int32 {
    let saved = UserDefaults.standard.object(forKey: "appOn")
    defer { UserDefaults.standard.set(saved, forKey: "appOn") }
    var failed: Int32 = 0
    func check(_ name: String, _ ok: Bool, _ note: String = "") { print(ok ? "PASS" : "FAIL", name, note); if !ok { failed = 1 } }
    func settled(_ m: Model) async { for _ in 0..<100 where m.closing { try? await Task.sleep(for: .seconds(0.1)) } }
    let m = Model(on: true)
    await m.refresh()
    check("on: speakers answer, helper runs", m.levels != nil && m.engine.isRunning, m.offline)
    let start = Date()
    m.power(false); await settled(m)
    check("off: helper ended", !m.engine.isRunning && !m.closing, String(format: "%.1f s", Date().timeIntervalSince(start)))
    await m.refresh(); await m.checkHealth(); m.checkMac(open: true); m.startMac()
    if let t = m.levels?.targets.first { m.send(t) }
    try? await Task.sleep(for: .seconds(3))
    check("off: nothing starts it again, no error shown", !m.engine.isRunning && m.levels == nil && m.mac == .off && m.offline.isEmpty && m.error == nil)
    check("off is remembered", !Model().on)
    m.power(true)
    for _ in 0..<100 where m.levels == nil { try? await Task.sleep(for: .seconds(0.1)) }
    check("on again: speakers answer", m.levels != nil && m.engine.isRunning, m.offline)
    check("on is remembered", Model().on)
    // switched off in the middle of a question to the speakers
    async let late: Void = m.refresh()
    m.power(false); await late; await settled(m)
    check("off during a question: clean", !m.engine.isRunning && m.levels == nil && m.offline.isEmpty && m.error == nil, m.error ?? m.offline)
    return failed
}
#endif
