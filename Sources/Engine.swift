import Foundation
import MachO

struct Room: Decodable, Identifiable, Equatable {
    var name: String; var volume: Int?; var muted: Bool; var pair: Bool
    var id: String { name }
}
struct Group: Decodable, Identifiable, Equatable {
    var id: String; var lead: String?; var state: String; var source: String; var volume: Int?; var rooms: [Room]
    var title: String { rooms.map(\.name).joined(separator: " + ") }
    var names: [String] { rooms.map(\.name).sorted() }
    var playing: Bool { state == "PLAYING" || state == "TRANSITIONING" }
}
struct Target: Decodable, Identifiable, Equatable {
    enum Kind: String, Decodable { case all, group, room }
    var kind: Kind; var label: String; var rooms: [String]
    var id: String { kind.rawValue + rooms.joined(separator: "\n") }
}
struct Profile: Decodable, Identifiable, Equatable {
    var name: String; var levels: [String: Int]
    var id: String { name + "|" + rooms.joined(separator: ",") }
    var rooms: [String] { levels.keys.sorted() }
}
struct Levels: Decodable {
    var groups: [Group]; var targets: [Target]; var profiles: [Profile]
    var files_error: String
    var stream_note: String?
    var house: String?                                   // "" = this house has no name yet
}
struct Health: Decodable {
    var level: String; var problems: [String]; var warnings: [String]; var rows: [String]
    var running: Bool; var local: Bool; var seen: Int; var members: Int; var stoppable: [[String]]
}

struct EngineError: LocalizedError { var message: String; var errorDescription: String? { message } }

/// Writes to the engine in order, from any thread, and never lets a stuck engine hold up the caller.
final class Line: @unchecked Sendable {
    private let handle: FileHandle
    private let work = DispatchQueue(label: "menubar-for-sonos.engine")
    private let lock = NSLock()
    private var waiting = 0, broken = false
    init(_ h: FileHandle) { handle = h }

    /// False when the engine is gone, or when more than `limit` bytes would wait for it.
    @discardableResult
    func send(_ d: Data, limit: Int = .max) -> Bool {
        lock.lock(); defer { lock.unlock() }
        guard !broken, waiting < limit else { return false }
        waiting += d.count
        work.async { [self] in
            let ok = (try? handle.write(contentsOf: d)) != nil
            lock.lock(); waiting -= d.count; if !ok { broken = true }; lock.unlock()
        }
        return true
    }
    func close() { work.async { [self] in try? handle.close() } }
}

/// Keeps one engine (`engine/engine.py serve`) running and matches its answers to requests by id.
///
/// The engine runs with this app's permissions, so nobody else may choose what runs here. Its source is part of the
/// signed binary (build.sh links it in) and goes to Python through a pipe, never through a file that another program
/// could change. Python comes from Apple's Command Line Tools, a folder only root can write to; it starts isolated (-I)
/// and gets none of our environment.
@MainActor final class Engine {
    private static let python = "/Library/Developer/CommandLineTools/usr/bin/python3"
    private static let source: Data = {
        var size: UInt = 0
        let me = #dsohandle.assumingMemoryBound(to: mach_header_64.self)
        guard let p = getsectiondata(me, "__TEXT", "__engine", &size) else { return Data() }
        return Data(bytes: p, count: Int(size))
    }()
    private var process: Process?
    private var input: Line?
    /// The stream of this name ended without a press here.
    var streamEnded: (String) -> Void = { _ in }
    private var stream = ""
    private var buffer = Data()
    private var waiting: [Int: CheckedContinuation<Data, Error>] = [:]
    private var nextID = 0
    var enabled = true                                   // off: nothing may start the engine again
    var isRunning: Bool { process?.isRunning ?? false }

    private func start() throws {
        guard enabled else { throw EngineError(message: "Menu Bar for Sonos is off") }
        if let process, process.isRunning { return }
        guard FileManager.default.isExecutableFile(atPath: Self.python) else {
            throw EngineError(message: "Python is missing. It comes with Apple's Command Line Tools: open Terminal and run xcode-select --install")
        }
        let p = Process(), stdin = Pipe(), stdout = Pipe()
        p.executableURL = URL(fileURLWithPath: Self.python)
        p.arguments = ["-I", "-B", "-X", "utf8", "-c",
                       "import sys; exec(compile(sys.stdin.buffer.read(\(Self.source.count)), 'engine', 'exec'))", "serve"]
        p.environment = ["HOME": NSHomeDirectory(), "PATH": "/usr/bin:/bin:/usr/sbin:/sbin"]
        _ = fcntl(stdin.fileHandleForWriting.fileDescriptor, F_SETNOSIGPIPE, 1)   // a dead engine is an error, not our end
        p.standardInput = stdin; p.standardOutput = stdout; p.standardError = FileHandle.nullDevice
        buffer = Data()
        stdout.fileHandleForReading.readabilityHandler = { [weak self] h in
            let d = h.availableData
            if d.isEmpty { h.readabilityHandler = nil }
            DispatchQueue.main.async { MainActor.assumeIsolated { self?.received(d, from: p) } }
        }
        do { try p.run() } catch { throw EngineError(message: "The Sonos engine did not start") }
        process = p; input = Line(stdin.fileHandleForWriting)
        input?.send(Self.source)
    }

    private func received(_ d: Data, from p: Process) {
        guard p === process else { return }
        if d.isEmpty {                                   // the engine ended: fail what waits, restart on next use
            process = nil; input = nil
            let all = waiting; waiting = [:]
            all.values.forEach { $0.resume(throwing: EngineError(message: "The Sonos engine stopped")) }
            streamEnded(stream)
            return
        }
        buffer.append(d)
        while let nl = buffer.firstIndex(of: 10) {
            let line = buffer.subdata(in: buffer.startIndex..<nl)
            buffer.removeSubrange(buffer.startIndex...nl)
            guard let o = try? JSONSerialization.jsonObject(with: line) as? [String: Any] else { continue }
            if o["event"] as? String == "stream-ended", let name = o["stream"] as? String { streamEnded(name) }
            guard let id = o["id"] as? Int, let c = waiting.removeValue(forKey: id) else { continue }
            if o["ok"] as? Bool == true, let body = try? JSONSerialization.data(withJSONObject: o["data"] ?? [:]) {
                c.resume(returning: body)
            } else {
                c.resume(throwing: EngineError(message: o["error"] as? String ?? "Unknown error"))
            }
        }
    }

    /// Switched off. The engine ends by itself when its input closes; after 3 s it is told to.
    func stop() async {
        enabled = false
        guard let p = process else { return }
        input?.close()
        for _ in 0..<30 where p.isRunning { try? await Task.sleep(for: .seconds(0.1)) }
        if p.isRunning { p.terminate() }
        for _ in 0..<20 where p.isRunning { try? await Task.sleep(for: .seconds(0.1)) }
    }

    /// Opens a stream and returns its name, and the way in for its sound: false once the engine no longer takes it.
    /// The sound goes through the pipe only the engine reads. A socket or a file would let another program take it,
    /// and macOS lets no program hear the Mac without asking the user.
    func openStream() async throws -> (String, @Sendable (Data) -> Bool) {
        stream = try JSONDecoder().decode([String: String].self, from: try await ask("stream-open"))["stream"] ?? ""
        guard let input else { throw EngineError(message: "The Sonos engine stopped") }
        return (stream, { frame in
            input.send(Data("{\"cmd\":\"audio\",\"data\":\"\(frame.base64EncodedString())\"}\n".utf8), limit: 2_000_000)
        })
    }

    @discardableResult
    func ask(_ cmd: String, _ args: [String: Any] = [:], timeout: Double = 15) async throws -> Data {
        try start()
        nextID += 1
        let id = nextID
        var q = args; q["cmd"] = cmd; q["id"] = id
        var line = try JSONSerialization.data(withJSONObject: q); line.append(10)
        return try await withCheckedThrowingContinuation { c in
            waiting[id] = c
            input?.send(line)
            DispatchQueue.main.asyncAfter(deadline: .now() + timeout) { [weak self] in
                MainActor.assumeIsolated {
                    self?.waiting.removeValue(forKey: id)?.resume(throwing: EngineError(message: "The speakers did not answer in time"))
                }
            }
        }
    }
}
