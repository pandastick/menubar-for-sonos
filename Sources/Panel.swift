import SwiftUI

/// Small view state. `@State` is a macro in this SDK and its plugin ships only with Xcode, not the command line tools.
final class Flag: ObservableObject { @Published var on = false }
final class Naming: ObservableObject { @Published var on = false; @Published var name = "" }

struct LevelRow: View {
    let name: String; let value: Int?; let muted: Bool; let strong: Bool
    let editing: (Bool) -> Void; let set: (Int) -> Void
    var body: some View {
        HStack(spacing: 10) {
            Text(name).fontWeight(strong ? .semibold : .regular).lineLimit(1).frame(width: 92, alignment: .leading)
            Slider(value: Binding(get: { Double(value ?? 0) }, set: { set(Int($0.rounded())) }), in: 0...100,
                   onEditingChanged: editing)
                .tint(.secondary).disabled(value == nil).accessibilityLabel("\(name) volume")
            Text(muted ? "Mute" : value.map(String.init) ?? "?").monospacedDigit().foregroundStyle(.secondary)
                .frame(width: 34, alignment: .trailing)
        }
        .frame(height: 26)
    }
}

struct GroupSection: View {
    @ObservedObject var model: Model
    let group: Group
    @StateObject private var naming = Naming()
    @FocusState private var focus: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title).font(.headline).lineLimit(2)
            Text(group.playing ? "Playing" + (["", "other"].contains(group.source) ? "" : " " + group.source) : "Not playing")
                .font(.caption).foregroundStyle(.secondary).padding(.bottom, 4)
            if group.rooms.count > 1 {
                LevelRow(name: "Group", value: group.volume, muted: false, strong: true,
                         editing: { model.drag($0, group: group, master: true) }, set: { model.setMaster(group, $0) })
            }
            Rows(count: group.rooms.count) { ForEach(group.rooms) { r in
                LevelRow(name: group.rooms.count > 1 ? r.name : "Volume", value: r.volume, muted: r.muted, strong: false,
                         editing: { model.drag($0, group: group, master: false) }, set: { model.setRoom(group, r, $0) })
            } }
            profiles.padding(.top, 4)
        }
    }

    /// Reads like the button that was pressed.
    private var title: String {
        model.levels?.targets.first { $0.rooms.sorted() == group.names }?.label ?? group.title
    }

    private var profiles: some View {
        let saved = model.profiles(for: group)
        return VStack(alignment: .leading, spacing: 6) {
            if !saved.isEmpty {
                LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 6), count: 3), spacing: 6) {
                    ForEach(saved) { p in
                        Button { model.run("Setting \(p.name)", "profile-apply", ["name": p.name, "rooms": p.rooms]) } label: {
                            HStack(spacing: 4) {
                                if model.isCurrent(p, group) { Image(systemName: "checkmark").font(.caption2) }
                                Text(p.name).lineLimit(1)
                            }.frame(maxWidth: .infinity)
                        }
                        .help(p.rooms.map { "\($0) \(p.levels[$0] ?? 0)" }.joined(separator: ", "))
                    }
                }
            }
            if naming.on {
                HStack(spacing: 6) {
                    TextField("Name", text: $naming.name).textFieldStyle(.roundedBorder).focused($focus).onSubmit(saveNamed)
                    Button("Save", action: saveNamed).disabled(naming.name.trimmingCharacters(in: .whitespaces).isEmpty)
                    Button("Cancel") { naming.on = false }
                }
            } else {
                Menu("Save these levels") {
                    ForEach(choices(saved), id: \.self) { n in
                        Button(saved.contains { $0.name == n } ? "Replace \(n)" : n) { save(n) }
                    }
                    Button("Something else…") { naming.name = ""; naming.on = true; focus = true }
                    if !saved.isEmpty {
                        Divider()
                        Menu("Delete") {
                            ForEach(saved) { p in
                                Button(p.name) { model.run("Deleting \(p.name)", "profile-delete", ["name": p.name, "rooms": p.rooms]) }
                            }
                        }
                    }
                }
                .menuStyle(.borderlessButton).fixedSize().foregroundStyle(.secondary)
            }
        }
        .controlSize(.small)
    }

    private func choices(_ saved: [Profile]) -> [String] {
        let usual = ["Quiet", "Normal", "Loud"]
        return usual + saved.map(\.name).filter { !usual.contains($0) }
    }
    private func saveNamed() {
        let n = naming.name.trimmingCharacters(in: .whitespaces)
        if !n.isEmpty { save(n); naming.on = false }
    }
    private func save(_ n: String) { model.run("Saving \(n)", "profile-save", ["name": n, "rooms": group.names]) }
}

struct TargetRow: View {
    @ObservedObject var model: Model
    let target: Target
    @StateObject private var hover = Flag()
    var body: some View {
        let here = model.active.first?.names == target.rooms.sorted()      // what plays, or was used last, is here
        Button { model.send(target) } label: {
            HStack {
                Text(target.label)
                Spacer()
                if model.sending == target.id { ProgressView().controlSize(.mini) }
                else if here && model.sending == nil { Image(systemName: "checkmark").font(.caption) }
            }
            .padding(.horizontal, 8).frame(height: 26).contentShape(Rectangle())
            .background(hover.on && model.sending == nil ? Color.primary.opacity(0.08) : .clear, in: RoundedRectangle(cornerRadius: 6))
        }
        .buttonStyle(.plain).onHover { hover.on = $0 }.disabled(model.sending != nil).padding(.horizontal, -8)
            .accessibilityAddTraits(here ? .isSelected : [])
    }
}

/// Something is wrong: the sign carries the colour, the words stay readable on light and dark.
struct Notice: View {
    let text: String; var color = Color.orange
    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 6) {
            Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(color).accessibilityHidden(true)
            Text(text).fixedSize(horizontal: false, vertical: true)
        }.font(.caption)
    }
}

/// The user's own room groups: tick two or more rooms, Save.
struct GroupEditor: View {
    @ObservedObject var model: Model
    let targets: [Target]
    @StateObject private var picked = Picked()
    final class Picked: ObservableObject { @Published var rooms: Set<String> = [] }

    private var made: [Target] { targets.filter { $0.kind == .group } }
    private var known: Bool { targets.contains { Set($0.rooms) == picked.rooms } }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            if model.grouping {
                let rooms = targets.filter { $0.kind == .room }
                Rows(count: rooms.count) { ForEach(rooms) { r in
                    Toggle(r.label, isOn: Binding(get: { picked.rooms.contains(r.label) },
                                                  set: { if $0 { picked.rooms.insert(r.label) } else { picked.rooms.remove(r.label) } }))
                        .toggleStyle(.checkbox).controlSize(.regular).lineLimit(1).frame(height: 26)
                } }
                HStack(spacing: 6) {
                    Button("Save group") {
                        model.run("Saving the group", "group-save", ["rooms": picked.rooms.sorted()]); model.grouping = false
                    }.disabled(picked.rooms.count < 2 || known)
                    Button("Cancel") { model.grouping = false }
                    if known { Text("Already in the list").font(.caption).foregroundStyle(.secondary) }
                }
            } else if made.isEmpty {
                Button("New group…", action: start).buttonStyle(.plain).foregroundStyle(.secondary)
            } else {
                Menu("Edit groups") {
                    Button("New group…", action: start)
                    Divider()
                    Menu("Delete") {
                        ForEach(made) { g in
                            Button(g.label) { model.run("Deleting \(g.label)", "group-delete", ["rooms": g.rooms]) }
                        }
                    }
                }
                .menuStyle(.borderlessButton).fixedSize().foregroundStyle(.secondary)
            }
        }
        .controlSize(.small).padding(.top, 4)
    }
    private func start() { picked.rooms = []; model.grouping = true }
}

/// A list that scrolls once it is longer than fits: a big house has more rooms than a laptop has screen.
struct Rows<Content: View>: View {
    let count: Int
    @ViewBuilder let content: Content
    var body: some View {
        if count > 10 { ScrollView { VStack(alignment: .leading, spacing: 0) { content } }.frame(height: 10.5 * 26) }
        else { VStack(alignment: .leading, spacing: 0) { content } }
    }
}

/// This Mac's own sound on the speakers: one switch, and which app's sound.
struct MacRow: View {
    @ObservedObject var model: Model
    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 8) {
                Text("Play this Mac's sound").fontWeight(.semibold)
                Spacer()
                if model.mac == .starting { ProgressView().controlSize(.mini) }
                Toggle("Play this Mac's sound", isOn: Binding(get: { model.mac != .off },
                                                              set: { on in if on { model.startMac() } else { Task { await model.stopMac() } } }))
                    .toggleStyle(.switch).labelsHidden().controlSize(.small).disabled(model.sending != nil || model.mac == .starting)
            }
            Picker("For", selection: Binding(get: { model.kind }, set: { model.use($0) })) {
                Text("Music").tag(Model.Kind.music)
                Text("Video").tag(Model.Kind.video)
            }
            .pickerStyle(.segmented).labelsHidden().controlSize(.small).disabled(model.sending != nil || model.mac == .starting)
            if model.kind == .music { HStack(spacing: 4) {
                Text("From")
                Menu(model.source.name) {
                    Button("All apps") { model.use(.init(id: "", name: "All apps")) }
                    if !others.isEmpty { Divider() }
                    ForEach(others) { s in Button(s.name) { model.use(s) } }
                }
                .menuStyle(.borderlessButton).fixedSize()
            }
            .font(.caption).foregroundStyle(.secondary) }
            if let note { Text(note).font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true) }
            if model.refused {
                VStack(alignment: .leading, spacing: 6) {
                    Notice(text: "macOS does not let Menu Bar for Sonos hear this Mac. Open Settings and switch it on under “System Audio Recording Only”, below the list for screen recording.")
                    Button("Open Settings") {
                        NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_AudioCapture")!)
                    }.controlSize(.small)
                }
            }
            if model.blocked {
                VStack(alignment: .leading, spacing: 6) {
                    Notice(text: "Video presses the speaker in Control Centre for you, and macOS has to allow that. Open Settings, find Menu Bar for Sonos under “\(Self.control)” and switch it on. Video then starts by itself.")
                    Button("Open Settings") {
                        NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility")!)
                    }.controlSize(.small)
                }
            }
        }
    }

    /// What macOS calls the permission to press buttons. Seen in 27.3.1: "Accessibility" is now a list for screen readers only.
    private static var control: String {
        if #available(macOS 27.3, *) { return "System & App Protection Override" }
        return "Accessibility"
    }

    /// Apps playing now, plus the chosen one even while it is paused.
    private var others: [MacAudio.Source] {
        var all = model.sources
        if !model.source.id.isEmpty, !all.contains(where: { $0.id == model.source.id }) { all.append(model.source) }
        return all
    }

    private var note: String? {
        switch model.mac {
        case .off where model.kind == .video: return nil
        case .off: let n = model.levels?.stream_note ?? ""; return n.isEmpty ? nil : n
        case .starting: return "Starting the speakers"
        case .on where model.kind == .video: return "Sound matches the picture. Play and pause react after 2 seconds."
        case .on:
            if model.quiet { return "No sound from \(model.source.id.isEmpty ? "this Mac" : model.source.name) right now. Press play there." }
            return "About 1 second behind. " + (model.source.id.isEmpty ? "The Mac itself is quiet." : "\(model.source.name) is quiet on the Mac itself.")
        }
    }
}

struct Panel: View {
    @ObservedObject var model: Model
    @StateObject private var details = Flag()
    @StateObject private var naming = Naming()
    @FocusState private var focus: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            VStack(alignment: .leading, spacing: 4) {
                power
                if model.on, let house = model.levels?.house { houseRow(house) }
            }
            if model.on { content } else { resting }
        }
        .padding(14).frame(width: 300).fixedSize(horizontal: false, vertical: true)
    }

    private var power: some View {
        HStack(spacing: 8) {
            Text("Menu Bar for Sonos").font(.headline)
            Spacer()
            if model.closing { ProgressView().controlSize(.mini) }
            Toggle("Menu Bar for Sonos", isOn: Binding(get: { model.on }, set: { model.power($0) }))
                .toggleStyle(.switch).labelsHidden().controlSize(.small).disabled(model.closing)
        }
    }

    /// Which house this is. The speakers on the network decide; the name is the user's, a click changes it.
    @ViewBuilder private func houseRow(_ house: String) -> some View {
        if naming.on {
            HStack(spacing: 6) {
                TextField("House name", text: $naming.name).textFieldStyle(.roundedBorder).focused($focus).onSubmit(saveHouse)
                Button("Save", action: saveHouse).disabled(naming.name.trimmingCharacters(in: .whitespaces).isEmpty)
                Button("Cancel") { naming.on = false }
            }
            .controlSize(.small)
        } else {
            Button { naming.name = house; naming.on = true; focus = true } label: {
                Label(house.isEmpty ? "Name this house" : house, systemImage: "house").contentShape(Rectangle())
            }
            .buttonStyle(.plain).font(.caption).foregroundStyle(.secondary)
            .help(house.isEmpty ? "The app will know this house by its speakers" : "Rename this house")
        }
    }
    private func saveHouse() {
        let n = naming.name.trimmingCharacters(in: .whitespaces)
        if !n.isEmpty { model.run("Naming this house \(n)", "house-name", ["name": n]); naming.on = false }
    }

    private var resting: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(model.closing ? "Switching off" : "Off. Nothing runs in the background. Music on the speakers is not touched.")
                .fixedSize(horizontal: false, vertical: true)
            if !model.closing { Button("Quit Menu Bar for Sonos") { NSApp.terminate(nil) }.controlSize(.small) }
        }
        .font(.caption).foregroundStyle(.secondary)
    }

    private var content: some View {
        VStack(alignment: .leading, spacing: 10) {
            Divider()
            notices
            if let l = model.levels {
                ForEach(model.active) { g in GroupSection(model: model, group: g).id(g.id); Divider() }
                MacRow(model: model)
                if l.targets.count > 1 { Divider(); VStack(alignment: .leading, spacing: 0) {
                    Text(model.active.contains(where: \.playing) ? "Send to" : "Group speakers")
                        .font(.caption).foregroundStyle(.secondary).padding(.bottom, 2)
                    let single = l.targets.filter { $0.kind == .room }
                    ForEach(l.targets.filter { $0.kind != .room }) { TargetRow(model: model, target: $0) }
                    Divider().padding(.vertical, 4)
                    if !model.grouping { Rows(count: single.count) { ForEach(single) { TargetRow(model: model, target: $0) } } }
                    if single.count > 2 { GroupEditor(model: model, targets: l.targets) }
                } }
            } else if model.offline.isEmpty {
                HStack { ProgressView().controlSize(.small); Text("Finding the speakers") }
            }
            Divider()
            footer
        }
    }

    @ViewBuilder private var notices: some View {
        if let b = model.busy { HStack { ProgressView().controlSize(.mini); Text(b).font(.caption) } }
        ForEach(lines, id: \.0) { text, color in
            Notice(text: text, color: color)
        }
    }
    private var lines: [(String, Color)] {
        var out: [(String, Color)] = []
        if !model.offline.isEmpty {
            out.append((model.offline.prefix(1).uppercased() + model.offline.dropFirst() + ". Check that Menu Bar for Sonos is on under System Settings, Privacy & Security, Local Network.", .red))
        }
        if let e = model.error { out.append((e, .orange)) }
        if let e = model.levels?.files_error, !e.isEmpty { out.append((e, .orange)) }
        if model.offline.isEmpty { out += (model.health?.problems ?? []).map { ($0, .red) } }   // one message per fault
        out += (model.health?.warnings ?? []).map { ($0, .orange) }
        return out
    }

    private var footer: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Button { details.on.toggle() } label: {
                    HStack(spacing: 4) {
                        Image(systemName: details.on ? "chevron.down" : "chevron.right").font(.caption2)
                        Text(model.health.map { $0.level == "ok" ? "Connection OK" : "Connection" } ?? "Checking connection")
                    }.contentShape(Rectangle())
                }.buttonStyle(.plain)
                Spacer()
                Menu {
                    ForEach(model.health?.stoppable ?? [], id: \.self) { s in
                        Button("Stop the music on \(s[0])") { model.run("Stopping", "stop", ["ip": s[1]]) }
                    }
                    if model.health?.running == true {
                        Button("Restart Spotify on this Mac") { model.run("Restarting Spotify", "restart-spotify") }
                    }
                    Button("Open the log") {
                        NSWorkspace.shared.open(URL(fileURLWithPath: NSHomeDirectory() + "/Library/Logs/Menu Bar for Sonos.log"))
                    }
                    Divider()
                    Toggle("Start at login", isOn: Binding(get: { model.atLogin }, set: { model.atLogin = $0 }))
                    Button("Quit Menu Bar for Sonos") { NSApp.terminate(nil) }
                } label: { Image(systemName: "ellipsis") }
                .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize().accessibilityLabel("More")
            }
            if details.on, let h = model.health {
                ForEach(h.rows, id: \.self) { Text($0) }
                Text("Spotify on this Mac: " + (!h.running ? "not running" : h.local ? "playing on the Mac itself" : "open, not playing on the Mac"))
                Text("\(h.members) speakers answer, \(h.seen) seen by name")
            }
        }
        .font(.caption).foregroundStyle(.secondary)
    }
}
