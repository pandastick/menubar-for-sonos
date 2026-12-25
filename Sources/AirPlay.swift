import AppKit
import ApplicationServices
import AVFoundation
import CoreAudio

/// For video: the Mac's whole sound goes out by AirPlay, whose delay (2 s) players know, so the picture waits for it.
/// macOS lets no app choose an AirPlay speaker: the private API needs Apple's entitlement, and the Shortcuts action
/// "Change Playback Destination" is not supported on a Mac (both tried 2026-12-17). So this presses the speaker in
/// Control Centre's own Sound list, which needs the Accessibility permission. Going back is ordinary Core Audio.
enum AirPlay {
    /// The Mac plays through AirPlay now. Also true when it was picked by hand.
    static var isOn: Bool { number(output, kAudioDevicePropertyTransportType) == kAudioDeviceTransportTypeAirPlay }

    static var output: AudioObjectID { number(AudioObjectID(kAudioObjectSystemObject), kAudioHardwarePropertyDefaultOutputDevice) }

    static var outputUID: String {
        var a = MacAudio.address(kAudioDevicePropertyDeviceUID), size = UInt32(MemoryLayout<CFString?>.size), v: Unmanaged<CFString>?
        return AudioObjectGetPropertyData(output, &a, 0, nil, &size, &v) == noErr ? (v?.takeRetainedValue() as String? ?? "") : ""
    }

    /// Back to the Mac's own sound: the device used before, else the built-in speakers, else any that is not AirPlay.
    static func off(to uid: String?) -> Bool {
        let all = devices().filter { number($0, kAudioDevicePropertyTransportType) != kAudioDeviceTransportTypeAirPlay }
        let pick = all.first { uid != nil && text($0, kAudioDevicePropertyDeviceUID) == uid }
            ?? all.first { number($0, kAudioDevicePropertyTransportType) == kAudioDeviceTransportTypeBuiltIn } ?? all.first
        guard var d = pick else { return false }
        var a = MacAudio.address(kAudioHardwarePropertyDefaultOutputDevice)
        return AudioObjectSetPropertyData(AudioObjectID(kAudioObjectSystemObject), &a, 0, nil, 4, &d) == noErr
    }

    /// Accessibility. `ask` shows macOS's own question once.
    static func allowed(ask: Bool) -> Bool {
        AXIsProcessTrustedWithOptions(["AXTrustedCheckOptionPrompt": ask] as CFDictionary)
    }

    /// Presses one of these speakers in Control Centre, Sound, and says which. Just after a regroup a speaker can be
    /// missing from the list for a while, so the first that shows will do. Blocks for seconds: not on the main thread.
    static func pick(_ rooms: [String]) throws -> String {
        let names = rooms.joined(separator: " or ")
        guard let bar = element("com.apple.MenuBarAgent") ?? element("com.apple.controlcenter"), let centre = element("com.apple.controlcenter"),
              let icon = find(bar, test: { string($0, kAXIdentifierAttribute) == "com.apple.menuextra.controlcenter" })
        else { throw EngineError(message: "Control Centre was not found. Pick \(names) there by hand, under Sound") }
        func window() -> AXUIElement? { (value(centre, kAXWindowsAttribute) as? [AXUIElement])?.first }
        func wait(_ s: Double, _ ids: [String]) -> AXUIElement? {
            let end = Date() + s
            repeat {
                if let w = window(), let e = find(w, test: { ids.contains(string($0, kAXIdentifierAttribute)) }) { return e }
                usleep(80_000)
            } while Date() < end
            return nil
        }
        if window() == nil { AXUIElementPerformAction(icon, kAXPressAction as CFString) }
        defer { if window() != nil { AXUIElementPerformAction(icon, kAXPressAction as CFString) } }
        guard let tile = wait(3, ["controlcenter-airplay"]), let open = actions(tile).first(where: { $0.hasPrefix("Name:show details") })
        else { throw EngineError(message: "Control Centre has no Sound list. Add Sound to it, or pick \(names) by hand") }
        AXUIElementPerformAction(tile, open as CFString)
        guard let row = wait(12, rooms.map { "sound-device-" + $0 }) else { throw EngineError(message: "\(names) is not in the Mac's AirPlay list") }
        if (value(row, kAXValueAttribute) as? Int) != 1 { AXUIElementPerformAction(row, kAXPressAction as CFString) }
        usleep(400_000)
        return String(string(row, kAXIdentifierAttribute).dropFirst("sound-device-".count))
    }

    // MARK: helpers

    private static func number(_ o: AudioObjectID, _ s: AudioObjectPropertySelector) -> UInt32 {
        var a = MacAudio.address(s), v: UInt32 = 0, size: UInt32 = 4
        return AudioObjectGetPropertyData(o, &a, 0, nil, &size, &v) == noErr ? v : 0
    }

    private static func text(_ o: AudioObjectID, _ s: AudioObjectPropertySelector) -> String {
        var a = MacAudio.address(s), size = UInt32(MemoryLayout<CFString?>.size), v: Unmanaged<CFString>?
        return AudioObjectGetPropertyData(o, &a, 0, nil, &size, &v) == noErr ? (v?.takeRetainedValue() as String? ?? "") : ""
    }

    /// Devices with an output.
    private static func devices() -> [AudioObjectID] {
        var a = MacAudio.address(kAudioHardwarePropertyDevices), size: UInt32 = 0
        let sys = AudioObjectID(kAudioObjectSystemObject)
        guard AudioObjectGetPropertyDataSize(sys, &a, 0, nil, &size) == noErr, size > 0 else { return [] }
        var ids = [AudioObjectID](repeating: 0, count: Int(size) / 4)
        guard AudioObjectGetPropertyData(sys, &a, 0, nil, &size, &ids) == noErr else { return [] }
        return ids.filter { d in
            var s = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyStreams, mScope: kAudioObjectPropertyScopeOutput, mElement: 0), n: UInt32 = 0
            return AudioObjectGetPropertyDataSize(d, &s, 0, nil, &n) == noErr && n > 0
        }
    }

    private static func element(_ bundle: String) -> AXUIElement? {
        guard let app = NSRunningApplication.runningApplications(withBundleIdentifier: bundle).first else { return nil }
        let e = AXUIElementCreateApplication(app.processIdentifier)
        AXUIElementSetMessagingTimeout(e, 3)
        return e
    }

    private static func value(_ e: AXUIElement, _ k: String) -> AnyObject? {
        var v: AnyObject?
        return AXUIElementCopyAttributeValue(e, k as CFString, &v) == .success ? v : nil
    }

    private static func string(_ e: AXUIElement, _ k: String) -> String { value(e, k) as? String ?? "" }

    private static func actions(_ e: AXUIElement) -> [String] {
        var a: CFArray?
        AXUIElementCopyActionNames(e, &a)
        return a as? [String] ?? []
    }

    private static func find(_ e: AXUIElement, _ depth: Int = 0, test: (AXUIElement) -> Bool) -> AXUIElement? {
        if test(e) { return e }
        guard depth < 12 else { return nil }
        for c in value(e, kAXChildrenAttribute) as? [AXUIElement] ?? [] { if let x = find(c, depth + 1, test: test) { return x } }
        return nil
    }
}

/// Plays nothing on the Mac's output, which keeps an AirPlay connection open. macOS stops an audio engine when the
/// output changes, and a new AirPlay output still changes just after it was picked: build it again then.
final class Silence {
    private var engine: AVAudioEngine?
    private var watch: NSObjectProtocol?

    func start() {
        stop()
        let e = AVAudioEngine()
        let n = AVAudioSourceNode { silent, _, _, list in
            silent.pointee = true
            for b in UnsafeMutableAudioBufferListPointer(list) { memset(b.mData, 0, Int(b.mDataByteSize)) }
            return noErr
        }
        e.attach(n); e.connect(n, to: e.mainMixerNode, format: nil)
        engine = e
        watch = NotificationCenter.default.addObserver(forName: .AVAudioEngineConfigurationChange, object: e, queue: .main) { [weak self] _ in self?.start() }
        try? e.start()
    }

    func stop() {
        if let watch { NotificationCenter.default.removeObserver(watch) }
        watch = nil; engine?.stop(); engine = nil
    }
}
