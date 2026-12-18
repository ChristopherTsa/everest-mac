import AppKit
import Foundation

/// The keyboard's active profile as the daemon last saw it, in a file the app
/// watches: the daemon learns of a dial change within a second, the app
/// follows at once instead of opening the keyboard itself every 2 s.
enum ActiveProfileFile {
    static var url: URL { Config.directory.appendingPathComponent("active-profile") }

    static func write(_ profile: Int) {
        try? FileManager.default.createDirectory(at: Config.directory, withIntermediateDirectories: true)
        try? String(profile).write(to: url, atomically: true, encoding: .utf8)
    }

    static func read() -> Int? {
        (try? String(contentsOf: url, encoding: .utf8)).flatMap { Int($0.trimmingCharacters(in: .whitespacesAndNewlines)) }
    }
}

/// The modules the daemon last saw attached (numpad, dock, and their sides).
/// The keyboard reports them in every `11 14` reply, which only the daemon
/// reads continuously; the app follows this file to draw what is plugged in.
enum AttachedFile {
    static var url: URL { Config.directory.appendingPathComponent("attached.json") }

    static func write(_ arrangement: LedLayout.Arrangement) {
        guard let data = try? JSONEncoder().encode(arrangement) else { return }
        try? FileManager.default.createDirectory(at: Config.directory, withIntermediateDirectories: true)
        try? data.write(to: url, options: .atomic)
    }

    static func read() -> LedLayout.Arrangement? {
        (try? Data(contentsOf: url)).flatMap { try? JSONDecoder().decode(LedLayout.Arrangement.self, from: $0) }
    }

    static var stamp: Date? {
        (try? FileManager.default.attributesOfItem(atPath: url.path))?[.modificationDate] as? Date
    }
}

/// Hardware profiles, the way Base Camp drives them.
///
/// The Everest Max has five profiles (the dial's *Profile* menu cycles
/// them). Base Camp's profiles map 1:1 onto them (`Profile.Id` =
/// `FWInfo.currentlyProfileIndex`); switching is `SwitchProfile(id, slot)`
/// with the slot of the profile's active lighting effect, and a profile can be
/// linked to a program that switches to it when it starts (`LaunchPadExe`).
/// On the Mac the trigger is the front app instead of a process start.
enum ProfileSwitch {
    static let maxProfiles = 5

    /// Lighting slot to land on: the built-in effect's slot, or the custom
    /// slot (6) for Mac-rendered effects.
    static func slot(for profile: ProfileConfig) -> UInt8 {
        guard let l = profile.lighting else { return 0 }
        return l.source == .mac ? 6 : l.firmware.effect.slot
    }

    /// Make a profile active on the keyboard and apply its dial mode.
    static func activate(_ profile: ProfileConfig, keyboard kb: Keyboard,
                         night: Bool = false, digitalClock: Bool = false) {
        let wanted = night ? FirmwareLighting.Effect.off.slot : slot(for: profile)
        // Set the dial mode before switching the lighting slot: a `11 14` write
        // wakes key lighting back up when the target profile's slot is Off (8).
        if !night, let raw = profile.dialMode, let mode = Proto.MainMode(rawValue: raw) {
            kb.setMainMode(mode, digitalClock: digitalClock)
        }
        kb.send(FirmwareLighting.switchProfile(UInt8(profile.id), slot: wanted), wait: 0.3)
        // Like Base Camp, the switch alone: an initialised profile has its
        // effect in flash. Sending the effect again made the LEDs blink, so
        // only when the keyboard did not land on the profile's slot.
        if !night, kb.lightingSlot() != wanted { relight(profile, keyboard: kb) }
    }

    /// The dial's Profile-menu bytes for the given active profile ids: visible
    /// profiles (`0n`) compacted first in ascending id order, followed by hidden
    /// profiles (`1n`) in ascending id order (matching Base Camp's compaction,
    /// e.g. `01 03 12 14 15` when profile 2 was deleted). A hidden profile is
    /// not one the keyboard keeps: it drops back to profile 1.
    static func dockProfiles(activeIDs: Set<Int>) -> [UInt8] {
        let visible = (1...maxProfiles).filter { activeIDs.contains($0) }.map { UInt8($0) }
        let hidden = (1...maxProfiles).filter { !activeIDs.contains($0) }.map { UInt8(0x10 | $0) }
        return visible + hidden
    }

    static func dockProfiles(for cfg: Config) -> [UInt8] {
        dockProfiles(activeIDs: Set(cfg.profiles.map(\.id)))
    }

    /// List the config's profiles in the dial's Profile menu, when the
    /// keyboard's list differs. Returns true when it wrote. New profiles are
    /// initialised by `setUp` before this is called.
    @discardableResult
    static func syncDockProfiles(_ cfg: Config, keyboard kb: Keyboard, currentList: [UInt8]? = nil) -> Bool {
        let wanted = dockProfiles(for: cfg)
        guard let current = currentList ?? kb.state()?.dockProfiles, current.count == maxProfiles, current != wanted else { return false }
        return kb.setDockProfiles(wanted) == wanted
    }

    /// Set up the config's new profiles on the keyboard, then make the dial
    /// list match the config (removed profiles hidden). `report` gets one
    /// line per thing done.
    /// Returns false when the keyboard did not report its settings (just
    /// after it connects, it sometimes does not): the caller tries again.
    @discardableResult
    static func prepareProfiles(_ cfg: Config, keyboard kb: Keyboard,
                                initialState: DeviceState? = nil,
                                report: (String) -> Void) -> Bool {
        forgetRemoved(cfg)
        NeutralisedProfiles.forgetRemoved(cfg)
        guard let list = (initialState ?? kb.state())?.dockProfiles, list.count == maxProfiles else { return false }
        let needed = profilesNeedingSetUp(cfg, dockList: list, ready: readyProfiles())
        for p in needed {
            let stayed = setUp(p, keyboard: kb)
            report("profile \(p.id) set up on the keyboard\(stayed ? "" : " — but the keyboard did not stay on it")")
        }
        if syncDockProfiles(cfg, keyboard: kb, currentList: needed.isEmpty ? list : nil) {
            report("dial: profile menu set to the app's profiles")
        }
        return true
    }

    /// Profiles of the config (2–5) this app has not set up yet: not listed on
    /// the dial (`0n`, checked by membership since Base Camp compacts the list)
    /// or listed but with effect slots left unwritten (a profile set up before
    /// all slots were written). Profile 1 comes set up from the factory.
    static func profilesNeedingSetUp(_ cfg: Config, dockList: [UInt8], ready: Set<Int>) -> [ProfileConfig] {
        guard dockList.count == maxProfiles else { return [] }
        return cfg.profiles.filter { p in
            p.id > 1 && (!dockList.contains(UInt8(p.id)) || !ready.contains(p.id))
        }
    }

    static func profilesNeedingSetUp(_ cfg: Config, keyboard kb: Keyboard) -> [ProfileConfig] {
        guard let list = kb.state()?.dockProfiles, list.count == maxProfiles else { return [] }
        return profilesNeedingSetUp(cfg, dockList: list, ready: readyProfiles())
    }

    /// Base Camp's set-up of a new profile (decompiled ProfileOperations,
    /// checked on an Everest Max, firmware 57, 2026-11-29): list it on the
    /// dial, SwitchProfile(id, its effect slot), ResetFlash(false), then
    /// write and save its effect. Without the effect the keyboard drops the
    /// profile (back to 1) and keeps its factory D1–D4 pictures. Leaves the
    /// keyboard on the profile; returns whether it stayed there. Run it from
    /// one process only: two at once wiped every profile.
    @discardableResult
    static func setUp(_ profile: ProfileConfig, keyboard kb: Keyboard) -> Bool {
        KeyboardLock.withLock(timeout: 30) { () -> Bool in
            let id = profile.id
            guard (2...maxProfiles).contains(id), let current = kb.state()?.dockProfiles, current.count == maxProfiles else { return false }
            // Other processes (the app's LED player, uploads) stay off the
            // keyboard for the ~20 s this takes.
            FlashBusy.set()
            defer { FlashBusy.clear() }
            NeutralisedProfiles.forget(id)
            // Compacted list (`0n` visible first, then `1n` hidden): avoids
            // duplicating a low nibble if the keyboard holds Base Camp's compacted
            // order (e.g. `01 03 14 15 12`), which `SetExtendInfo` rejects.
            let activeIDs = Set((1...maxProfiles).filter { current.contains(UInt8($0)) }).union([id])
            let list = dockProfiles(activeIDs: activeIDs)
            _ = kb.setDockProfiles(list)
            // A Mac-rendered profile still needs a built-in effect in its flash.
            var fw = profile.lighting?.firmware ?? FirmwareLighting()
            if profile.lighting?.source == .mac { fw = FirmwareLighting() }
            let effectSlot = fw.effect.slot
            kb.send(FirmwareLighting.switchProfile(UInt8(id), slot: effectSlot), wait: 0.5)
            try? kb.transport.write(Proto.resetFlash(0x00))
            // SDKDLL gives the reset 12 s; the keyboard echoes it when done.
            let deadline = Date().addingTimeInterval(13)
            while Date() < deadline {
                if let p = kb.transport.read(timeout: 0.5), p.count >= 5, p[0] == 0x13, p[1] == 0x40 { break }
            }
            Thread.sleep(forTimeInterval: 1)
            kb.wake()
            // Base Camp then writes every effect of the profile (SetEverestLighting
            // per menu slot: SwitchProfile(id, slot), the effect, SaveFlash(slot)).
            // A slot left unwritten is refused later: switching to it drops the
            // keyboard back to profile 1 (seen with Off, slot 8, on 2026-11-29).
            // Waits as SDKDLL gives them: SwitchProfile 950 ms, an effect 600 ms,
            // SaveFlash 1.3 s.
            for e in FirmwareLighting.Effect.allCases where e != fw.effect {
                var other = FirmwareLighting()
                other.effect = e
                kb.send(FirmwareLighting.switchProfile(UInt8(id), slot: e.slot), wait: 0.95)
                kb.send(other.packet(), wait: 0.6)
                kb.send(FirmwareLighting.saveFlash(slot: e.slot), wait: 1.3)
            }
            // Slot 6 (Custom, Mac-rendered effects) too, as Base Camp does for its
            // Custom lighting: a profile switched to an unwritten slot 6 drops back.
            kb.send(FirmwareLighting.switchProfile(UInt8(id), slot: 6), wait: 0.95)
            kb.send(Proto.switchToCustomize(brightness: 100), wait: 0.6)
            kb.send(FirmwareLighting.saveFlash(slot: 6), wait: 1.3)
            // The profile's own built-in effect last, so every slot is written;
            // a Mac-rendered profile then goes back to slot 6.
            kb.send(FirmwareLighting.switchProfile(UInt8(id), slot: effectSlot), wait: 0.95)
            kb.send(fw.packet(), wait: 0.6)
            kb.send(FirmwareLighting.saveFlash(slot: effectSlot), wait: 1.3)
            if profile.lighting?.source == .mac {
                kb.send(FirmwareLighting.switchProfile(UInt8(id), slot: 6), wait: 0.95)
            }
            savedLock.lock(); saved.insert(id); savedLock.unlock()
            Thread.sleep(forTimeInterval: 1)
            let stayed = kb.knownProfile() == UInt8(id)
            if stayed { markReady(id) }
            return stayed
        } ?? false
    }

    // MARK: Profiles set up by this app

    /// Ids of the profiles this app set up on the keyboard (all effect slots
    /// written), kept next to the config so it is done once.
    private static var readyURL: URL { Config.directory.appendingPathComponent("profiles-ready.json") }

    static func readyProfiles() -> Set<Int> {
        guard let data = try? Data(contentsOf: readyURL),
              let ids = try? JSONDecoder().decode([Int].self, from: data) else { return [] }
        return Set(ids)
    }

    private static func writeReady(_ ids: Set<Int>) {
        try? FileManager.default.createDirectory(at: Config.directory, withIntermediateDirectories: true)
        try? JSONEncoder().encode(ids.sorted()).write(to: readyURL, options: .atomic)
    }

    static func markReady(_ id: Int) { writeReady(readyProfiles().union([id])) }

    /// A profile removed from the app is set up again if it comes back.
    static func forgetRemoved(_ cfg: Config) {
        let ready = readyProfiles()
        let kept = ready.filter { cfg.profileIndex($0) != nil }
        if kept != ready { writeReady(kept) }
    }

    /// Profiles whose built-in effect this process already saved to flash.
    private static var saved = Set<Int>()
    private static let savedLock = NSLock()

    /// A slot switch alone leaves the LEDs dark when that profile's flash has
    /// nothing in the slot (the keyboard then reports slot 255). Send the
    /// profile's built-in effect itself, and save it once per profile and
    /// process so later switches made on the keyboard find it in flash.
    /// Returns true when an effect was sent.
    @discardableResult
    static func relight(_ profile: ProfileConfig, keyboard kb: Keyboard) -> Bool {
        // "Off" too: until its slot (8) is written in a profile's flash, the
        // keyboard refuses the switch to it (reports slot 255) and keeps the
        // previous lighting.
        guard let lighting = profile.lighting, lighting.source == .firmware else { return false }
        let fw = lighting.firmware
        kb.send(FirmwareLighting.switchProfile(UInt8(profile.id), slot: fw.effect.slot), wait: 0.3)
        // A refused switch leaves the keyboard on another profile: writing
        // now would change that profile's effect, so stop.
        guard kb.knownProfile() == UInt8(profile.id) else { return false }
        kb.send(fw.packet())
        savedLock.lock()
        let first = saved.insert(profile.id).inserted
        savedLock.unlock()
        if first { kb.send(FirmwareLighting.saveFlash(slot: fw.effect.slot)) }
        return true
    }

    /// The profile linked to an app, if any.
    static func profile(forApp bundleID: String?, in cfg: Config) -> ProfileConfig? {
        guard let bundleID else { return nil }
        return cfg.profiles.first { p in p.apps.contains { $0.bundleID == bundleID } }
    }
}

/// Follows the front app and decides when to switch. Pure logic: the caller
/// performs the switch, so the daemon and the app share the same rules.
final class AutoSwitcher {
    private var lastApp: String?
    /// Set when we switched because of an app, so leaving it returns to the
    /// default profile; a profile picked by hand on the dial is left alone.
    private var autoSwitched = false

    /// Returns the profile to switch to, or nil to stay.
    func update(frontApp: String?, current: Int, config cfg: Config) -> Int? {
        guard cfg.autoSwitch, frontApp != lastApp else { return nil }
        lastApp = frontApp
        // Our own windows (the app itself) don't count.
        if frontApp == Bundle.main.bundleIdentifier || frontApp == AppVersion.bundleIdentifier { return nil }
        if let p = ProfileSwitch.profile(forApp: frontApp, in: cfg) {
            autoSwitched = true
            return p.id == current ? nil : p.id
        }
        if autoSwitched {
            autoSwitched = false
            let back = cfg.profileIndex(cfg.defaultProfile) != nil ? cfg.defaultProfile : 1
            return back == current ? nil : back
        }
        return nil
    }

    static var frontmostBundleID: String? {
        NSWorkspace.shared.frontmostApplication?.bundleIdentifier
    }
}

/// A profile switch asked for by a key ("next", "previous" or an id). Keys
/// fire on the keyboard and DisplayPad threads of the daemon; the switch is
/// done by whoever owns the profile: the keyboard session when a keyboard is
/// there, otherwise the DisplayPad thread, which saves it in the config.
enum ProfileRequest {
    private static let lock = NSLock()
    private static var pending: String?

    static func post(_ value: String) {
        lock.lock(); pending = value; lock.unlock()
    }

    static func take() -> String? {
        lock.lock(); defer { lock.unlock() }
        let v = pending
        pending = nil
        return v
    }

    /// The profile a request leads to, among the configured ones (in id
    /// order, wrapping around), or nil if it names no such profile.
    static func resolve(_ value: String, current: Int, config: Config) -> Int? {
        let ids = config.profiles.map(\.id).sorted()
        guard !ids.isEmpty else { return nil }
        let at = ids.firstIndex(of: current) ?? 0
        switch value {
        case "next": return ids[(at + 1) % ids.count]
        case "previous": return ids[(at + ids.count - 1) % ids.count]
        default: return Int(value).flatMap { ids.contains($0) ? $0 : nil }
        }
    }
}
