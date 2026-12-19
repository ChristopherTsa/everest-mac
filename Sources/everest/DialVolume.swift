import AppKit
import AudioToolbox
import CoreAudio

/// The dial's Volume menu counts in steps of 2 (Windows' volume-key step) and
/// sends a plain volume key per notch; macOS moves 1/16 (6.25 %) per key, so
/// the dial showed +2 and then jumped to the Mac's real level. While the dial
/// is on its Volume menu, the daemon takes the volume keys (an event tap,
/// which needs the Accessibility access the D1–D4 shortcuts already use) and
/// moves the volume by 2 % itself. Shift-Option volume keys (macOS's fine
/// steps), mute and every other key go through untouched.
enum DialVolume {
    /// One notch: what the dial adds to its own readout.
    static let stepPercent = 2

    private static let lock = NSLock()
    private static var onVolumeMenu = false
    private static var running = false
    private static var generation: UInt64 = 0
    nonisolated(unsafe) private static var runLoop: CFRunLoop?
    nonisolated(unsafe) private static var port: CFMachPort?

    /// The daemon's keyboard session: true while the dial shows its Volume
    /// menu, false otherwise and when the keyboard goes away.
    static func setActive(_ on: Bool) { lock.withLock { onVolumeMenu = on } }
    static var isActive: Bool { lock.withLock { onVolumeMenu } }

    /// Start the event tap on its own thread. Safe to call again after `stop()`
    /// (for example once Accessibility permission has been granted).
    static func start(log: @escaping (String) -> Void) {
        let gen: UInt64? = lock.withLock {
            guard !running else { return nil }
            running = true
            generation &+= 1
            return generation
        }
        guard let gen else { return }
        let thread = Thread {
            defer {
                lock.withLock {
                    if generation == gen {
                        running = false
                        runLoop = nil
                        port = nil
                    }
                }
            }
            // NX_SYSDEFINED (14): media keys arrive as system-defined events.
            let mask = CGEventMask(1) << 14
            guard let tap = CGEvent.tapCreate(tap: .cgSessionEventTap, place: .headInsertEventTap,
                                              options: .defaultTap, eventsOfInterest: mask,
                                              callback: callback, userInfo: nil) else {
                log("dial volume: no Accessibility access, the volume keys keep macOS's steps")
                return
            }
            let rl = CFRunLoopGetCurrent()
            let stillActive: Bool = lock.withLock {
                guard running && generation == gen else { return false }
                port = tap
                runLoop = rl
                return true
            }
            guard stillActive else {
                CFMachPortInvalidate(tap)
                return
            }
            let source = CFMachPortCreateRunLoopSource(nil, tap, 0)
            CFRunLoopAddSource(rl, source, .commonModes)
            CGEvent.tapEnable(tap: tap, enable: true)
            CFRunLoopRun()
            CGEvent.tapEnable(tap: tap, enable: false)
            CFRunLoopRemoveSource(rl, source, .commonModes)
            CFMachPortInvalidate(tap)
        }
        thread.name = "everest.dial-volume"
        thread.start()
    }

    static func stop() {
        let rl: CFRunLoop? = lock.withLock {
            onVolumeMenu = false
            running = false
            generation &+= 1
            let current = runLoop
            runLoop = nil
            return current
        }
        if let rl { CFRunLoopStop(rl) }
    }

    /// `NX_KEYTYPE_SOUND_UP` / `NX_KEYTYPE_SOUND_DOWN` (IOKit ev_keymap.h).
    enum Key: Int { case up = 0, down = 1 }

    /// The volume key in an aux-control-button event's `data1`, and whether it
    /// is the press (`0x0A`) rather than the release (`0x0B`).
    static func volumeKey(data1: Int) -> (key: Key, pressed: Bool)? {
        guard let key = Key(rawValue: (data1 & 0xFFFF_0000) >> 16) else { return nil }
        return (key, (data1 & 0xFF00) >> 8 == 0x0A)
    }

    /// The level one notch moves to, in whole percent like the dial.
    static func nextLevel(from level: Int, up: Bool) -> Int {
        max(0, min(100, level + (up ? stepPercent : -stepPercent)))
    }

    private static let callback: CGEventTapCallBack = { _, type, event, _ in
        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
            if let port { CGEvent.tapEnable(tap: port, enable: true) }
            return Unmanaged.passUnretained(event)
        }
        guard type.rawValue == 14, DialVolume.isActive,
              let ns = NSEvent(cgEvent: event), ns.subtype.rawValue == 8,
              let (key, pressed) = volumeKey(data1: ns.data1),
              ns.modifierFlags.intersection([.shift, .option, .command, .control]).isEmpty else {
            return Unmanaged.passUnretained(event)
        }
        // Off the tap's thread: a slow tap callback delays every media key.
        if pressed { queue.async { nudge(up: key == .up) } }
        // Press and release both swallowed: macOS must not move it too.
        return nil
    }

    /// One notch at a time, in order.
    private static let queue = DispatchQueue(label: "everest.dial-volume.nudge")

    /// macOS's fine step (Shift-Option volume key): 1/64.
    static let fineStep: Float32 = 1.0 / 64

    /// Where to put the volume before macOS's own fine step, so that the
    /// step lands on `target` (0…1).
    static func preset(for target: Float32, up: Bool) -> Float32 {
        max(0, min(1, up ? target - fineStep : target + fineStep))
    }

    /// Setting the volume through Core Audio shows no on-screen volume. So
    /// the volume goes one fine step short of the target, and a Shift-Option
    /// volume key (which the tap lets through) makes macOS take the last step
    /// and show its own volume HUD. If macOS did not land on the target, the
    /// target is set directly.
    private static func nudge(up: Bool) {
        guard let device = outputDevice(), let current = mainVolume(device) else { return }
        let target = Float32(nextLevel(from: Int((current * 100).rounded()), up: up)) / 100
        setMainVolume(device, preset(for: target, up: up))
        postFineKey(up: up)
        let deadline = Date().addingTimeInterval(0.15)
        var landed = false
        while Date() < deadline {
            if let v = mainVolume(device), abs(v - target) < 0.004 { landed = true; break }
            usleep(10_000)
        }
        if !landed { setMainVolume(device, target) }
        // As macOS's own volume-up key: turning it up unmutes.
        if up { setMuted(device, false) }
    }

    /// A Shift-Option volume key press and release, as the HID would send.
    private static func postFineKey(up: Bool) {
        let key = up ? Key.up.rawValue : Key.down.rawValue
        for state in [0x0A, 0x0B] {
            let flags = NSEvent.ModifierFlags(rawValue: UInt(state << 8))
                .union([.shift, .option])
            NSEvent.otherEvent(with: .systemDefined, location: .zero, modifierFlags: flags,
                               timestamp: 0, windowNumber: 0, context: nil, subtype: 8,
                               data1: (key << 16) | (state << 8), data2: -1)?
                .cgEvent?.post(tap: .cghidEventTap)
        }
    }

    // MARK: - Core Audio

    private static func outputDevice() -> AudioDeviceID? {
        var id = AudioDeviceID(0)
        var size = UInt32(MemoryLayout<AudioDeviceID>.size)
        var addr = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyDefaultOutputDevice,
                                              mScope: kAudioObjectPropertyScopeGlobal,
                                              mElement: kAudioObjectPropertyElementMain)
        guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &addr, 0, nil, &size, &id) == noErr,
              id != kAudioObjectUnknown else { return nil }
        return id
    }

    /// The volume the menu-bar slider and the volume keys use (the "virtual
    /// main volume", which handles devices without a main channel).
    private static var virtualMain: AudioObjectPropertyAddress {
        AudioObjectPropertyAddress(mSelector: kAudioHardwareServiceDeviceProperty_VirtualMainVolume,
                                   mScope: kAudioDevicePropertyScopeOutput,
                                   mElement: kAudioObjectPropertyElementMain)
    }

    private static func mainVolume(_ device: AudioDeviceID) -> Float32? {
        var addr = virtualMain
        var value = Float32(0)
        var size = UInt32(MemoryLayout<Float32>.size)
        guard AudioObjectGetPropertyData(device, &addr, 0, nil, &size, &value) == noErr else { return nil }
        return value
    }

    private static func setMainVolume(_ device: AudioDeviceID, _ value: Float32) {
        var addr = virtualMain
        var v = max(0, min(1, value))
        _ = AudioObjectSetPropertyData(device, &addr, 0, nil, UInt32(MemoryLayout<Float32>.size), &v)
    }

    private static func setMuted(_ device: AudioDeviceID, _ muted: Bool) {
        var addr = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyMute,
                                              mScope: kAudioDevicePropertyScopeOutput,
                                              mElement: kAudioObjectPropertyElementMain)
        guard AudioObjectHasProperty(device, &addr) else { return }
        var value = UInt32(muted ? 1 : 0)
        _ = AudioObjectSetPropertyData(device, &addr, 0, nil, UInt32(MemoryLayout<UInt32>.size), &value)
    }
}
