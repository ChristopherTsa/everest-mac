import CoreAudio
import Foundation

/// Night mode: one key turns everything dark and silent, the same key brings
/// it all back as it was. The state is a small file in the config directory,
/// so the app, the daemon (keyboard and DisplayPad threads) and the CLI all
/// see it. A restart ends it (`endIfStale`, run by the daemon as it starts).
/// Each part reacts on its own:
/// - the keyboard goes to its built-in "Off" lighting slot (a slot switch,
///   nothing is saved to flash) with its dial and D1–D4 screens dark, then
///   back to the profile's slot;
/// - the DisplayPad backlight goes to 0 (the screen really switches off),
///   then back to the chosen brightness;
/// - the app pauses Mac-rendered lighting;
/// - the Mac's screens sleep, and stay dark until the key (`NightScreens`);
/// - the Mac's sound is muted here, and unmuted only if we muted it.
enum NightMode {
    struct State: Codable, Equatable {
        var active: Bool
        /// We muted the output (it was not muted already).
        var mutedByUs = false
        /// Output without a mute control: the volume we set to 0.
        var savedVolume: Float32?
        /// The boot it began in: a restart ends it.
        var bootTime: Int?
    }

    static var url: URL { Config.directory.appendingPathComponent(".night.json") }

    static func read() -> State? {
        (try? Data(contentsOf: url)).flatMap { try? JSONDecoder().decode(State.self, from: $0) }
    }

    static var active: Bool { read()?.active ?? false }

    static func write(_ state: State) {
        try? FileManager.default.createDirectory(at: Config.directory, withIntermediateDirectories: true)
        try? JSONEncoder().encode(state).write(to: url, options: .atomic)
    }

    /// The night-mode key.
    static func toggle() {
        if read()?.active == true { end() } else { begin() }
    }

    static func begin() {
        var state = State(active: true, bootTime: NightScreens.bootTime())
        if let muted = Audio.isMuted() {
            if !muted { state.mutedByUs = Audio.setMuted(true) }
        } else if let v = Audio.volume(), v > 0, Audio.setVolume(0) {
            state.savedVolume = v
        }
        write(state)
        // The Mac's screens, asleep once the keyboard and pad have gone dark
        // (the daemon applies them within a few seconds). Display sleep, not
        // system sleep; macOS may lock the session depending on its "require
        // password" setting. Asleep, a remote session's picture would go
        // black: `NightScreens` blacks the screens out instead.
        if Config.load().nightSleepsDisplays, NightScreens.remoteSession() == nil {
            // Not if the night was cancelled within those 4 s.
            DispatchQueue.global().asyncAfter(deadline: .now() + 4) {
                if NightMode.active { run("/usr/bin/pmset", ["displaysleepnow"], after: 0) }
            }
        }
    }

    /// Everything back as it was: sound here, the keyboard and the pad
    /// through the state file, the screens woken.
    static func end() {
        guard let state = read(), state.active else { return }
        if state.mutedByUs { Audio.setMuted(false) }
        if let v = state.savedVolume { Audio.setVolume(v) }
        write(State(active: false))
        if Config.load().nightSleepsDisplays { run("/usr/bin/caffeinate", ["-u", "-t", "2"], after: 0) }
    }

    /// A night begun before the last restart is over: a reboot brings
    /// everything back. Returns whether there was one to end.
    @discardableResult
    static func endIfStale() -> Bool {
        guard let state = read(), state.active, let boot = state.bootTime,
              boot != NightScreens.bootTime() else { return false }
        end()
        return true
    }

    private static func run(_ tool: String, _ args: [String], after delay: TimeInterval) {
        let start = {
            let p = Process()
            p.executableURL = URL(fileURLWithPath: tool)
            p.arguments = args
            p.standardOutput = FileHandle.nullDevice
            p.standardError = FileHandle.nullDevice
            try? p.run()
        }
        if delay > 0 {
            DispatchQueue.global().asyncAfter(deadline: .now() + delay, execute: start)
        } else {
            start()
        }
    }

    /// The default output device: mute where it has a mute control, the
    /// volume scalar otherwise.
    enum Audio {
        private static func device() -> AudioDeviceID? {
            var id = AudioDeviceID(0)
            var size = UInt32(MemoryLayout<AudioDeviceID>.size)
            var addr = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyDefaultOutputDevice,
                                                  mScope: kAudioObjectPropertyScopeGlobal,
                                                  mElement: kAudioObjectPropertyElementMain)
            guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &addr, 0, nil, &size, &id) == noErr else { return nil }
            return id
        }

        private static func address(_ selector: AudioObjectPropertySelector) -> AudioObjectPropertyAddress {
            AudioObjectPropertyAddress(mSelector: selector, mScope: kAudioDevicePropertyScopeOutput,
                                       mElement: kAudioObjectPropertyElementMain)
        }

        static func isMuted() -> Bool? {
            guard let dev = device() else { return nil }
            var addr = address(kAudioDevicePropertyMute)
            guard AudioObjectHasProperty(dev, &addr) else { return nil }
            var value = UInt32(0)
            var size = UInt32(MemoryLayout<UInt32>.size)
            guard AudioObjectGetPropertyData(dev, &addr, 0, nil, &size, &value) == noErr else { return nil }
            return value != 0
        }

        @discardableResult
        static func setMuted(_ muted: Bool) -> Bool {
            guard let dev = device() else { return false }
            var addr = address(kAudioDevicePropertyMute)
            var value = UInt32(muted ? 1 : 0)
            return AudioObjectSetPropertyData(dev, &addr, 0, nil, UInt32(MemoryLayout<UInt32>.size), &value) == noErr
        }

        static func volume() -> Float32? {
            guard let dev = device() else { return nil }
            var addr = address(kAudioDevicePropertyVolumeScalar)
            guard AudioObjectHasProperty(dev, &addr) else { return nil }
            var value = Float32(0)
            var size = UInt32(MemoryLayout<Float32>.size)
            guard AudioObjectGetPropertyData(dev, &addr, 0, nil, &size, &value) == noErr else { return nil }
            return value
        }

        @discardableResult
        static func setVolume(_ v: Float32) -> Bool {
            guard let dev = device() else { return false }
            var addr = address(kAudioDevicePropertyVolumeScalar)
            var value = v
            return AudioObjectSetPropertyData(dev, &addr, 0, nil, UInt32(MemoryLayout<Float32>.size), &value) == noErr
        }
    }
}
