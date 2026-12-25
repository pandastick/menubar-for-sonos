import ServiceManagement
import SwiftUI

@MainActor final class Model: ObservableObject {
    @Published var levels: Levels?
    @Published var health: Health?
    @Published var sending: String?          // id of the target under way
    @Published var busy: String?             // a slower menu action under way
    @Published var error: String?            // stays until the next action that works
    @Published var grouping = false          // the rooms of a new group are being ticked
    let engine = Engine()
    var changed: () -> Void = {}
    /// The whole app's switch. Off: no helper process, no timer, no question to the speakers, no sound taken from the Mac.
    @Published private(set) var on: Bool
    @Published private(set) var closing = false
    init(on: Bool? = nil) {
        self.on = on ?? (UserDefaults.standard.object(forKey: "appOn") as? Bool ?? true)
        engine.enabled = self.on
    }

    func power(_ want: Bool) {
        guard want != on, !closing else { return }
        UserDefaults.standard.set(want, forKey: "appOn")
        on = want; error = nil
        if want {
            engine.enabled = true; touched = .distantPast; changed()
            Task { await refresh(); await checkHealth() }
            return
        }
        closing = true; blocked = false; changed()
        Task {
            // a start or a move under way ends first: half done it could leave the Mac's sound on a speaker
            while mac == .starting || sending != nil { try? await Task.sleep(for: .seconds(0.2)) }
            if mac == .on { await stopMac() }
            queued = [:]
            await engine.stop()
            levels = nil; health = nil; offline = ""; grouping = false; error = nil; refused = false; blocked = false; busy = nil
            closing = false; changed()
        }
    }

    private var dragging = false
    private var refreshing = false, again = false, checking = false
    private var touched = Date.distantPast
    private var base: Group?                 // the group as it was when a master drag began
    private var queued: [String: () async throws -> Void] = [:]
    private var writing: Set<String> = []

    private var picked: [String]?            // the rooms of the last "Send to" that worked
    /// What gets sliders: everything that plays, else the group or room used last.
    var active: [Group] {
        guard let groups = levels?.groups else { return [] }
        let playing = groups.filter(\.playing)
        // the rooms picked last come first, also while something else plays: a TV keeps its sound, the next music goes here
        if let g = groups.first(where: { $0.names == picked }) { return [g] + playing.filter { $0.id != g.id } }
        if !playing.isEmpty { return playing }
        if mac != .off, kind == .video, let g = airplay { return [g] }      // paused, but still where the sound goes
        return Array((groups.filter { $0.rooms.count > 1 } + groups.filter { !$0.source.isEmpty } + groups).prefix(1))
    }

    func refresh() async {
        guard on || closing, !dragging, writing.isEmpty else { return }
        if refreshing { again = true; return }               // slow speakers: one question at a time, then the newest
        refreshing = true
        defer { refreshing = false; if again { again = false; Task { await refresh() } } }
        let asked = Date()
        do {
            let new = try JSONDecoder().decode(Levels.self, from: try await engine.ask("levels"))
            // an answer measured before the last touch would make the slider jump back
            guard !dragging, writing.isEmpty, asked > touched.addingTimeInterval(0.6) else { return }
            if levels == nil || !offline.isEmpty { offline = "" }
            levels = new
            noticeAirPlay()
        } catch { if on { offline = error.localizedDescription } }
        changed()
    }
    @Published var offline = ""

    func checkHealth() async {
        guard on, !checking else { return }
        checking = true; defer { checking = false }
        if let d = try? await engine.ask("health", timeout: 25) { health = try? JSONDecoder().decode(Health.self, from: d) }
        changed()
    }

    // MARK: sliders. The screen moves at once; per slider only the newest value is sent, one at a time.

    func drag(_ on: Bool, group: Group, master: Bool) {
        dragging = on; touched = Date()
        guard master else { return }
        if on {
            base = levels?.groups.first { $0.id == group.id }
            write("g" + group.id) { [engine] in try await engine.ask("group-snapshot", ["group": group.id]) }
        } else { base = nil }
    }

    func setMaster(_ group: Group, _ value: Int) {
        guard let g = levels?.groups.firstIndex(where: { $0.id == group.id }), levels?.groups[g].volume != value else { return }
        touched = Date()
        let alone = !dragging                // keyboard or accessibility: no drag began, so keep the balance here
        let base = alone ? levels!.groups[g] : self.base
        levels?.groups[g].volume = value
        if let base, let start = base.volume, start > 0 {
            for (i, r) in base.rooms.enumerated() where i < levels!.groups[g].rooms.count {
                levels!.groups[g].rooms[i].volume = r.volume.map { min(100, Int((Double($0 * value) / Double(start)).rounded())) }
            }
        }
        write("g" + group.id) { [engine] in
            if alone { try await engine.ask("group-snapshot", ["group": group.id]) }
            try await engine.ask("group-volume", ["group": group.id, "value": value])
        }
    }

    func setRoom(_ group: Group, _ room: Room, _ value: Int) {
        guard let g = levels?.groups.firstIndex(where: { $0.id == group.id }),
              let r = levels?.groups[g].rooms.firstIndex(where: { $0.name == room.name }),
              levels?.groups[g].rooms[r].volume != value else { return }
        touched = Date()
        levels?.groups[g].rooms[r].volume = value
        levels?.groups[g].rooms[r].muted = false
        let all = levels!.groups[g].rooms.compactMap(\.volume)
        levels?.groups[g].volume = all.reduce(0, +) / max(1, all.count)
        write("r" + room.name) { [engine] in
            try await engine.ask("volume", ["room": room.name, "value": value, "unmute": room.muted])
        }
    }

    private func write(_ key: String, _ job: @escaping () async throws -> Void) {
        if writing.contains(key) {
            queued[key] = job                // replaces an older value that was never sent
            return
        }
        writing.insert(key)
        Task {
            var next: (() async throws -> Void)? = job
            while let now = next {
                do { try await now(); error = nil } catch { if on { self.error = error.localizedDescription } }
                next = queued.removeValue(forKey: key)
            }
            writing.remove(key); touched = Date()
            try? await Task.sleep(for: .seconds(0.8))
            await refresh()                  // the speakers' own numbers have the last word
        }
    }

    // MARK: this Mac's own sound

    enum Mac { case off, starting, on }
    @Published var mac = Mac.off
    @Published var quiet = false             // streaming, but the Mac has made no sound for a while
    @Published var refused = false           // macOS permission is missing
    @Published var sources: [MacAudio.Source] = []
    @Published var source = MacAudio.Source(id: UserDefaults.standard.string(forKey: "streamApp") ?? "",
                                            name: UserDefaults.standard.string(forKey: "streamAppName") ?? "All apps")
    /// Music: our own stream, about 1 s behind, one app or all. Video: AirPlay, the picture waits for the sound.
    enum Kind: String { case music, video }
    @Published var kind = Kind(rawValue: UserDefaults.standard.string(forKey: "macKind") ?? "") ?? .music
    @Published var blocked = false           // Accessibility is missing, so Video cannot pick the speaker
    private let audio = MacAudio()
    private var awake: NSObjectProtocol?

    func startMac() {
        guard on, mac == .off, sending == nil, let group = active.first else { return }
        mac = .starting; error = nil; refused = false; blocked = false; quiet = false; changed()
        if kind == .video { startVideo(group.names); return }
        audio.ended = { [weak self] why in MainActor.assumeIsolated { self?.macEnded(why) } }
        Task {
            do {
                if airplay != nil { releaseAirPlay() }
                var allowed = AudioPermission.granted
                if allowed == nil { allowed = await AudioPermission.ask() }
                guard allowed == true else { refused = true; throw CancellationError() }
                let (name, sink) = try await engine.openStream()
                follow(name)
                try audio.start(app: source.id, sink: sink)
                try await engine.ask("stream-start", ["group": group.id], timeout: 60)
                guard mac == .starting else { return }       // it ended while the speakers were starting
                mac = .on
                awake = ProcessInfo.processInfo.beginActivity(options: [.userInitiated, .idleSystemSleepDisabled], reason: "Playing on Sonos")
            } catch {
                if !(error is CancellationError) { self.error = error.localizedDescription }
                await stopMac()
            }
            touched = .distantPast
            await refresh()
        }
    }

    /// The engine says when this stream ends without a press here.
    private func follow(_ name: String) {
        engine.streamEnded = { [weak self] in if $0 == name { self?.macEnded("") } }
    }

    func stopMac() async {
        if kind == .video { releaseAirPlay() }
        macOff()
        if kind == .music { _ = try? await engine.ask("stream-stop") }
        touched = .distantPast
        await refresh()
    }

    private func macOff() {
        audio.stop()                                         // the Mac's own speakers are back from here
        if let awake { ProcessInfo.processInfo.endActivity(awake) }
        awake = nil; mac = .off; quiet = false; changed()
    }

    func use(_ k: Kind) {
        guard k != kind, mac != .starting, sending == nil else { return }
        let again = mac == .on
        Task {
            if again { await stopMac() }
            kind = k; blocked = false; refused = false; error = nil
            UserDefaults.standard.set(k.rawValue, forKey: "macKind")
            if again { startMac() }
        }
    }

    // MARK: video

    private var airplay: Group? { levels?.groups.first { $0.source == "AirPlay" } }

    private func startVideo(_ rooms: [String]) {
        Task {
            do {
                guard AirPlay.allowed(ask: true) else { blocked = true; throw CancellationError() }
                try await pickAirPlay(rooms)
                mac = .on
            } catch {
                if !(error is CancellationError) { self.error = error.localizedDescription; releaseAirPlay() }
                macOff()
            }
            touched = .distantPast
            await refresh(); changed()
        }
    }

    /// Puts the Mac on one of these rooms by AirPlay, then joins the others. Sonos regroups only around a speaker that
    /// plays, so silence goes out meanwhile. A room that is picked leaves its old group; the others join it again here.
    private func pickAirPlay(_ rooms: [String]) async throws {
        if !AirPlay.isOn { UserDefaults.standard.set(AirPlay.outputUID, forKey: "outputBefore") }
        let hum = Silence()
        defer { hum.stop() }
        func lead() async -> String? {
            guard let d = try? await engine.ask("levels"), let l = try? JSONDecoder().decode(Levels.self, from: d) else { return nil }
            return l.groups.first { $0.source == "AirPlay" && $0.playing }?.lead
        }
        if AirPlay.isOn { hum.start() }
        if !AirPlay.isOn || !rooms.contains(airplay?.lead ?? "") {
            hum.stop()
            let old = AirPlay.outputUID
            let room = try await Task.detached { try AirPlay.pick(rooms) }.value
            try? await until(4, "") { AirPlay.outputUID != old }      // each pick gets a new one; not if it was picked already
            try await until(10, "The Mac did not switch to \(room)") { AirPlay.isOn }
            hum.start()
            var again = Date() + 4
            try await until(18, "\(room) did not start by AirPlay") {
                if Date() > again { hum.start(); again = Date() + 4 }
                return await lead() == room
            }
        } else {
            try await until(15, "The speakers did not answer by AirPlay") { await lead() != nil }
        }
        try await engine.ask("send", ["rooms": rooms], timeout: 75)
    }

    private func until(_ s: Double, _ why: String, _ test: () async -> Bool) async throws {
        let end = Date() + s
        while !(await test()) {
            guard Date() < end else { throw EngineError(message: why) }
            try await Task.sleep(for: .seconds(0.3))
        }
    }

    private func releaseAirPlay() {
        if AirPlay.isOn { _ = AirPlay.off(to: UserDefaults.standard.string(forKey: "outputBefore")) }
    }

    /// Picked or left by hand in Control Centre: the switch follows.
    private func noticeAirPlay() {
        guard on, sending == nil else { return }             // moving: the output changes for a moment
        if mac == .off, AirPlay.isOn, airplay?.playing == true { kind = .video; mac = .on }
        if mac == .on, kind == .video, !AirPlay.isOn { macOff() }
    }

    /// The speakers or macOS ended it, not a press here. The engine's note says why.
    private func macEnded(_ why: String) {
        guard mac != .off else { return }
        macOff()
        if !why.isEmpty { error = why }
        Task { touched = .distantPast; await refresh() }
    }

    func use(_ s: MacAudio.Source) {
        source = s
        UserDefaults.standard.set(s.id, forKey: "streamApp"); UserDefaults.standard.set(s.name, forKey: "streamAppName")
        if mac != .off { audio.use(app: s.id) }
    }

    /// Every 2 s from the app's timer.
    func checkMac(open: Bool) {
        guard on else { return }
        if open {
            let now = MacAudio.playing()
            if now != sources { sources = now }
        }
        if blocked, AirPlay.allowed(ask: false) { blocked = false; startMac() }   // just allowed: go on
        if kind == .video { noticeAirPlay(); return }
        guard mac == .on else { return }
        let silence = audio.quietFor
        if (silence > 8) != quiet { quiet = silence > 8 }
        if silence > 1800 { Task { await stopMac() } }       // forgotten: let the Mac sleep and the speakers rest
    }

    // MARK: buttons

    /// Start at login. Off until the user switches it on here or in System Settings; macOS keeps the answer.
    var atLogin: Bool {
        get { SMAppService.mainApp.status == .enabled }
        set {
            do { if newValue { try SMAppService.mainApp.register() } else { try SMAppService.mainApp.unregister() } }
            catch { self.error = "Start at login could not be changed: \(error.localizedDescription)" }
            objectWillChange.send()
        }
    }

    func send(_ t: Target) {
        guard on, sending == nil else { return }
        sending = t.id; error = nil; changed()
        Task {
            do {
                if mac == .on, kind == .video { try await pickAirPlay(t.rooms) }
                else { try await engine.ask("send", ["rooms": t.rooms], timeout: 75) }
                picked = t.rooms.sorted()
            } catch { self.error = error.localizedDescription }
            sending = nil
            await refresh(); changed()
        }
    }

    func run(_ label: String, _ cmd: String, _ args: [String: Any] = [:]) {
        guard on, busy == nil else { return }
        busy = label; error = nil
        Task {
            do { try await engine.ask(cmd, args, timeout: 25) } catch { if on { self.error = error.localizedDescription } }
            busy = nil; touched = .distantPast
            await refresh()
        }
    }

    func profiles(for g: Group) -> [Profile] { (levels?.profiles ?? []).filter { $0.rooms == g.names } }

    func isCurrent(_ p: Profile, _ g: Group) -> Bool {
        g.rooms.allSatisfy { r in r.volume.map { abs($0 - (p.levels[r.name] ?? -9)) <= 1 } ?? false }
    }
}
