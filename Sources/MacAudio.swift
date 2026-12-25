import AppKit
import AudioToolbox
import CoreAudio

/// Captures what this Mac plays (Core Audio process tap, no driver), encodes it as FLAC and hands it to the sink: the
/// FLAC header first, then one frame at a time. The Mac's own speakers are quiet
/// while the tap is read; macOS gives the sound back by itself when the tap ends, also if this app crashes.
final class MacAudio: @unchecked Sendable {
    /// An app that plays sound. "" = every app.
    struct Source: Identifiable, Equatable { var id: String; var name: String }

    private let work = DispatchQueue(label: "menubar-for-sonos.audio")        // everything below is touched only here
    private let io = DispatchQueue(label: "menubar-for-sonos.audio.io", qos: .userInteractive)
    private var app = ""
    private var sink: ((Data) -> Bool)?
    private var tap = AudioObjectID(kAudioObjectUnknown), device = AudioObjectID(kAudioObjectUnknown)
    private var proc: AudioDeviceIOProcID?
    private var tapped: [AudioObjectID] = []
    private var gain: Float = 1
    private var encoder: FlacEncoder?
    private var timer: DispatchSourceTimer?
    private var lastFeed = Date(), lastSound = Date()
    private var listeners: [(AudioObjectPropertyAddress, AudioObjectPropertyListenerBlock)] = []
    /// Called once on the main queue when the stream ends for any reason other than `stop()`.
    var ended: (String) -> Void = { _ in }
    /// Seconds since the Mac last made a sound.
    var quietFor: Double { work.sync { Date().timeIntervalSince(lastSound) } }

    func start(app: String, sink: @escaping (Data) -> Bool) throws {
        try work.sync {
            self.app = app
            self.sink = sink
            lastFeed = Date(); lastSound = Date()
            do { try attach() } catch { teardown(); throw error }
            listen(kAudioHardwarePropertyDefaultOutputDevice) { [weak self] in self?.reattach(force: true) }
            listen(kAudioHardwarePropertyProcessObjectList) { [weak self] in self?.reattach(force: false) }
            let t = DispatchSource.makeTimerSource(queue: work)
            t.schedule(deadline: .now() + 0.1, repeating: 0.1)
            t.setEventHandler { [weak self] in self?.fillGap() }
            t.resume(); timer = t
        }
    }

    func stop() { work.sync { teardown() } }

    func use(app: String) { work.async { self.app = app; self.reattach(force: true) } }

    // MARK: tap

    private func attach() throws {
        let d: CATapDescription
        if app.isEmpty {
            d = CATapDescription(stereoGlobalTapButExcludeProcesses: [])
        } else {
            tapped = Self.objects(of: app)
            d = CATapDescription(stereoMixdownOfProcesses: tapped)
        }
        d.name = "Menu Bar for Sonos"; d.isPrivate = true; d.muteBehavior = .mutedWhenTapped
        try check(AudioHardwareCreateProcessTap(d, &tap), "macOS refused the audio tap")
        let agg: [String: Any] = [
            kAudioAggregateDeviceNameKey: "Menu Bar for Sonos", kAudioAggregateDeviceUIDKey: UUID().uuidString,
            kAudioAggregateDeviceIsPrivateKey: true, kAudioAggregateDeviceTapAutoStartKey: false,
            kAudioAggregateDeviceTapListKey: [[kAudioSubTapUIDKey: d.uuid.uuidString, kAudioSubTapDriftCompensationKey: true]],
        ]
        try check(AudioHardwareCreateAggregateDevice(agg as CFDictionary, &device), "macOS refused the capture device")
        gain = Float(Self.stereoPairs())
        var f = AudioStreamBasicDescription(), size = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
        var a = Self.address(kAudioTapPropertyFormat)
        try check(AudioObjectGetPropertyData(tap, &a, 0, nil, &size, &f), "The audio format is unknown")
        if encoder == nil {
            let e = try FlacEncoder(input: f)
            encoder = e
            guard sink?(e.header) == true else { throw EngineError(message: "The Sonos engine stopped") }
        } else { try encoder!.setInput(f) }
        try check(AudioDeviceCreateIOProcIDWithBlock(&proc, device, io) { [weak self] _, input, _, _, _ in
            let b = UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: input))
            guard let self, let first = b.first, let p = first.mData else { return }
            let n = Int(first.mDataByteSize) / 4
            let samples = Array(UnsafeBufferPointer(start: p.assumingMemoryBound(to: Float.self), count: n))
            self.work.async { self.feed(self.gain == 1 ? samples : samples.map { $0 * self.gain }) }
        }, "macOS refused the capture")
        try check(AudioDeviceStart(device, proc), "The capture did not start")
    }

    private func detach() {
        if let proc { AudioDeviceStop(device, proc); AudioDeviceDestroyIOProcID(device, proc) }
        if device != kAudioObjectUnknown { AudioHardwareDestroyAggregateDevice(device) }
        if tap != kAudioObjectUnknown { AudioHardwareDestroyProcessTap(tap) }
        proc = nil; device = AudioObjectID(kAudioObjectUnknown); tap = AudioObjectID(kAudioObjectUnknown)
    }

    /// Output device or source changed. The stream itself goes on: `fillGap` sends silence over the seam.
    private func reattach(force: Bool) {
        guard sink != nil, force || (!app.isEmpty && Self.objects(of: app) != tapped) else { return }
        detach()
        do { try attach() } catch { fail(error.localizedDescription) }
    }

    private func teardown() {
        timer?.cancel(); timer = nil
        for (a, b) in listeners { var a = a; AudioObjectRemovePropertyListenerBlock(AudioObjectID(kAudioObjectSystemObject), &a, work, b) }
        listeners = []
        detach()
        encoder = nil
        sink = nil
    }

    private func fail(_ why: String) {
        guard sink != nil else { return }
        teardown()
        DispatchQueue.main.async { self.ended(why) }
    }

    // MARK: samples

    private func feed(_ s: [Float]) {
        guard let sink, let encoder else { return }
        lastFeed = Date()
        if s.contains(where: { abs($0) > 0.0001 }) { lastSound = lastFeed }
        for frame in encoder.encode(s) where !sink(frame) { fail(""); return }
    }

    /// The speakers need a steady stream. If macOS delivers nothing, send silence for the time that passed.
    private func fillGap() {
        guard let sink, let encoder else { return }
        let gap = Date().timeIntervalSince(lastFeed)
        guard gap > 0.3 else { return }
        lastFeed = Date()
        let frames = Int(min(gap, 2) * encoder.inputRate)           // after a sleep: no burst of old silence
        for f in encoder.encode([Float](repeating: 0, count: frames * encoder.channels)) where !sink(f) { fail(""); return }
    }

    // MARK: helpers

    private func listen(_ sel: AudioObjectPropertySelector, _ f: @escaping () -> Void) {
        var a = Self.address(sel)
        let b: AudioObjectPropertyListenerBlock = { _, _ in f() }
        if AudioObjectAddPropertyListenerBlock(AudioObjectID(kAudioObjectSystemObject), &a, work, b) == noErr { listeners.append((a, b)) }
    }

    static func address(_ s: AudioObjectPropertySelector) -> AudioObjectPropertyAddress {
        .init(mSelector: s, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
    }

    /// A stereo tap divides the level by the number of stereo pairs of the output device: exactly 12.04 dB too quiet on
    /// the 8-channel Studio Display (measured 2026-12-17, also developer.apple.com/forums/thread/806799).
    /// Taken from the default output: an app that plays to another device than that one comes out at the wrong level.
    private static func stereoPairs() -> Int {
        var a = address(kAudioHardwarePropertyDefaultOutputDevice), dev = AudioObjectID(0), size: UInt32 = 4
        AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &a, 0, nil, &size, &dev)
        a = .init(mSelector: kAudioDevicePropertyStreams, mScope: kAudioObjectPropertyScopeOutput, mElement: kAudioObjectPropertyElementMain)
        guard AudioObjectGetPropertyDataSize(dev, &a, 0, nil, &size) == noErr, size > 0 else { return 1 }
        var streams = [AudioObjectID](repeating: 0, count: Int(size) / 4)
        guard AudioObjectGetPropertyData(dev, &a, 0, nil, &size, &streams) == noErr else { return 1 }
        let channels = streams.reduce(0) { sum, s in
            var f = AudioStreamBasicDescription(), n = UInt32(MemoryLayout<AudioStreamBasicDescription>.size), v = address(kAudioStreamPropertyVirtualFormat)
            return sum + (AudioObjectGetPropertyData(s, &v, 0, nil, &n, &f) == noErr ? Int(f.mChannelsPerFrame) : 0)
        }
        return max(1, channels / 2)
    }

    private static func processes() -> [AudioObjectID] {
        var a = address(kAudioHardwarePropertyProcessObjectList), size: UInt32 = 0
        let sys = AudioObjectID(kAudioObjectSystemObject)
        guard AudioObjectGetPropertyDataSize(sys, &a, 0, nil, &size) == noErr, size > 0 else { return [] }
        var ids = [AudioObjectID](repeating: 0, count: Int(size) / MemoryLayout<AudioObjectID>.size)
        guard AudioObjectGetPropertyData(sys, &a, 0, nil, &size, &ids) == noErr else { return [] }
        return ids
    }

    private static func number(_ o: AudioObjectID, _ s: AudioObjectPropertySelector) -> UInt32 {
        var a = address(s), v: UInt32 = 0, size: UInt32 = 4
        return AudioObjectGetPropertyData(o, &a, 0, nil, &size, &v) == noErr ? v : 0
    }

    /// Browsers play through helper processes; macOS knows which app each helper works for.
    private static let responsible: (pid_t) -> pid_t = {
        typealias F = @convention(c) (pid_t) -> pid_t
        guard let s = dlsym(UnsafeMutableRawPointer(bitPattern: -2), "responsibility_get_pid_responsible_for_pid") else { return { $0 } }
        return unsafeBitCast(s, to: F.self)
    }()

    private static func owner(_ o: AudioObjectID) -> NSRunningApplication? {
        let pid = pid_t(bitPattern: number(o, kAudioProcessPropertyPID))
        return pid > 0 ? NSRunningApplication(processIdentifier: responsible(pid)) : nil
    }

    static func objects(of app: String) -> [AudioObjectID] { processes().filter { owner($0)?.bundleIdentifier == app }.sorted() }

    /// Apps playing sound right now, by name.
    static func playing() -> [Source] {
        var out: [Source] = []
        for o in processes() where number(o, kAudioProcessPropertyIsRunningOutput) == 1 {
            guard let a = owner(o), a.activationPolicy == .regular, let id = a.bundleIdentifier, !out.contains(where: { $0.id == id }) else { continue }
            out.append(Source(id: id, name: a.localizedName ?? id))
        }
        return out.sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
    }
}

private func check(_ s: OSStatus, _ what: String) throws {
    if s != noErr { throw EngineError(message: "\(what) (\(s))") }
}

/// Float stereo in, FLAC frames out: 16 bit, lossless and on purpose uncompressed ("verbatim" frames). The speakers
/// start only once enough bytes have arrived, and compressed silence is almost nothing: they refused to start before the
/// music did. Uncompressed they start in about 1 s, also in silence, and play on through a pause (measured 2026-12-17).
final class FlacEncoder {
    let header: Data
    let channels = 2
    private(set) var inputRate: Double
    private let rate: Double
    private var resampler: AudioConverterRef?
    private var waiting: [Float] = []                                // input the resampler has not taken yet
    private var lent: UnsafeMutablePointer<Float>?
    private var pending: [Float] = []                                // samples at the stream's rate
    private var number: UInt32 = 0
    private static let block = 4096

    init(input f: AudioStreamBasicDescription) throws {
        rate = [44100, 48000].contains(f.mSampleRate) ? f.mSampleRate : 48000    // the most a Sonos speaker takes
        inputRate = rate
        var h = Data("fLaC".utf8) + Data([0x80, 0, 0, 34, 0x10, 0, 0x10, 0, 0, 0, 0, 0, 0, 0])   // frame sizes unknown
        let r = UInt32(rate)
        h += Data([UInt8(r >> 12 & 255), UInt8(r >> 4 & 255), UInt8(r & 15) << 4 | 0b0010, 0b1111_0000])   // 2 channels, 16 bit
        header = h + Data(count: 20)                                 // length and checksum unknown: a live stream
        try setInput(f)
    }

    deinit { if let resampler { AudioConverterDispose(resampler) }; lent?.deallocate() }

    /// Also when the Mac switches to a device with another sample rate: the stream itself goes on unchanged.
    func setInput(_ f: AudioStreamBasicDescription) throws {
        guard f.mChannelsPerFrame == 2, f.mFormatID == kAudioFormatLinearPCM, f.mFormatFlags & kAudioFormatFlagIsFloat != 0,
              f.mBitsPerChannel == 32, f.mBytesPerFrame == 8 else { throw EngineError(message: "Unexpected audio format") }
        guard f.mSampleRate != inputRate else { return }
        if let resampler { AudioConverterDispose(resampler) }
        resampler = nil; waiting = []; inputRate = f.mSampleRate
        guard inputRate != rate else { return }
        var i = f, o = f
        o.mSampleRate = rate
        try check(AudioConverterNew(&i, &o, &resampler), "The sample rate converter did not start")
    }

    func encode(_ s: [Float]) -> [Data] {
        pending += resampler == nil ? s : resample(s)
        var out: [Data] = []
        while pending.count >= Self.block * 2 {
            out.append(frame(pending.prefix(Self.block * 2)))
            pending.removeFirst(Self.block * 2)
        }
        return out
    }

    private func frame(_ s: ArraySlice<Float>) -> Data {
        var b: [UInt8] = [0xFF, 0xF8, 0xC0 | (rate == 44100 ? 9 : 10), 0x18]      // 4096 samples, rate, left + right, 16 bit
        b.reserveCapacity(Self.block * 4 + 20)
        if number < 0x80 { b.append(UInt8(number)) } else {                        // the frame number, coded like UTF-8
            var tail: [UInt8] = [], n = number, room: UInt32 = 0x20
            repeat { tail.insert(0x80 | UInt8(n & 0x3F), at: 0); n >>= 6; if n >= room { room >>= 1 } else { break } } while true
            b.append(UInt8(truncatingIfNeeded: ~(room * 2 - 1)) | UInt8(n)); b += tail
        }
        number = (number + 1) & 0x7FFF_FFFF
        b.append(b.reduce(0) { Self.crc8[Int($0 ^ $1)] })
        for c in 0..<2 {
            b.append(0x02)                                                         // verbatim samples follow
            for i in stride(from: s.startIndex + c, to: s.endIndex, by: 2) {
                let v = UInt16(bitPattern: Int16(max(-32768, min(32767, (s[i] * 32768).rounded()))))
                b.append(UInt8(v >> 8)); b.append(UInt8(v & 255))
            }
        }
        let crc = b.reduce(UInt16(0)) { $0 << 8 ^ Self.crc16[Int(UInt8($0 >> 8) ^ $1)] }
        b.append(UInt8(crc >> 8)); b.append(UInt8(crc & 255))
        return Data(b)
    }

    private static let crc8: [UInt8] = (0..<256).map { i in
        (0..<8).reduce(UInt8(i)) { c, _ in c & 0x80 != 0 ? c << 1 ^ 0x07 : c << 1 } }
    private static let crc16: [UInt16] = (0..<256).map { i in
        (0..<8).reduce(UInt16(i) << 8) { c, _ in c & 0x8000 != 0 ? c << 1 ^ 0x8005 : c << 1 } }

    private func resample(_ s: [Float]) -> [Float] {
        waiting += s
        var out = [Float](repeating: 0, count: (Int(Double(waiting.count / 2) * rate / inputRate) + 64) * 2)
        var frames = UInt32(out.count / 2)
        _ = out.withUnsafeMutableBytes { raw in
            var list = AudioBufferList(mNumberBuffers: 1, mBuffers: .init(mNumberChannels: 2, mDataByteSize: UInt32(raw.count), mData: raw.baseAddress))
            return AudioConverterFillComplexBuffer(resampler!, { _, n, data, _, me in
                Unmanaged<FlacEncoder>.fromOpaque(me!).takeUnretainedValue().lend(n, data)
            }, Unmanaged.passUnretained(self).toOpaque(), &frames, &list, nil)       // ends with "dry", by design
        }
        return Array(out.prefix(Int(frames) * 2))
    }

    private func lend(_ n: UnsafeMutablePointer<UInt32>, _ data: UnsafeMutablePointer<AudioBufferList>) -> OSStatus {
        let frames = min(Int(n.pointee), waiting.count / 2)
        guard frames > 0 else { n.pointee = 0; return 1 }                          // dry: no more input for now
        lent?.deallocate()
        lent = .allocate(capacity: frames * 2)
        waiting.withUnsafeBufferPointer { lent!.initialize(from: $0.baseAddress!, count: frames * 2) }
        waiting.removeFirst(frames * 2)
        data.pointee.mBuffers = .init(mNumberChannels: 2, mDataByteSize: UInt32(frames * 8), mData: UnsafeMutableRawPointer(lent!))
        n.pointee = UInt32(frames)
        return noErr
    }
}

/// macOS asks once for "System Audio Recording". A refused tap stays silent without an error, so ask macOS first.
enum AudioPermission {
    private static let tcc = dlopen("/System/Library/PrivateFrameworks/TCC.framework/Versions/A/TCC", RTLD_NOW)
    private static let service = "kTCCServiceAudioCapture" as CFString

    /// true, false, or nil when macOS has not asked yet (or no longer answers this question).
    static var granted: Bool? {
        typealias F = @convention(c) (CFString, CFDictionary?) -> Int
        guard let s = dlsym(tcc, "TCCAccessPreflight") else { return nil }
        return [0: true, 1: false][unsafeBitCast(s, to: F.self)(service, nil)]
    }

    static func ask() async -> Bool {
        typealias F = @convention(c) (CFString, CFDictionary?, @escaping @convention(block) (Bool) -> Void) -> Void
        guard let s = dlsym(tcc, "TCCAccessRequest") else { return true }          // then the tap itself asks
        return await withCheckedContinuation { c in unsafeBitCast(s, to: F.self)(service, nil) { c.resume(returning: $0) } }
    }
}
