import AppKit
import SwiftUI

// Profiles: switching, editing, linked apps, following the keyboard.
extension EverestModel {
    // MARK: - Profiles


    var profiles: [ProfileConfig] { config.profiles }
    var activeProfile: ProfileConfig? { config.profileIndex(config.selectedProfile).map { config.profiles[$0] } }


    func frontAppChanged(_ bundleID: String?) {
        // The daemon follows the front app itself while it has a keyboard
        // (the app then follows the keyboard); doing both sent every switch
        // twice. Without a keyboard the app does it, and the DisplayPad
        // follows the saved selection. Never in the middle of an upload.
        guard !daemonRunning || !connected, !keysBusy else { return }
        if let target = switcher.update(frontApp: bundleID, current: config.selectedProfile, config: config) {
            switchProfile(to: target, byFrontApp: true)
        }
    }

    /// Show a profile in the app (lighting state, buttons) without touching
    /// the keyboard.
    func load(profile id: Int, startMacPlayer: Bool = true) {
        pendingSave?.cancel()
        // An effect edit sent within 350 ms would otherwise go to the new
        // profile.
        pendingApply?.cancel()
        persistLighting()
        stopPlayer()
        config.selectedProfile = id
        let lighting = config.lighting ?? LightingConfig()
        source = lighting.source
        firmwareLighting = lighting.firmware
        effect = lighting.mac
        painting = false
        persist()
        if startMacPlayer, config.lighting?.source == .mac {
            if NightMode.active { playerPausedForNight = true } else { startPlayer() }
        }
    }

    func switchProfile(to id: Int, byFrontApp: Bool = false) {
        guard let i = config.profileIndex(id) else { return }
        // Leaving a Mac-rendered effect: the keyboard is in custom (frame by
        // frame) mode; the slot switch alone can leave the last frames up.
        let leavingMac = source == .mac
        load(profile: id, startMacPlayer: false)
        let p = config.profiles[i]
        if let raw = p.dialMode { config.mainDisplayMode = raw }
        // The daemon neutralises the key actions when it sees the new profile.
        let neutralise = !config.keepFlashActions && !daemonRunning
        // New profiles are set up by the daemon alone when it runs (two
        // processes at once wiped the keyboard); without it, here.
        let prepare = !daemonRunning
        let night = NightMode.active
        let digital = config.clockStyle == "digital"
        let cfg = config
        device.async { [weak self] in
            LedPlayer.waitForStopped()
            guard let kb = try? Keyboard() else { return }
            defer { kb.close() }
            kb.wake()
            if prepare { ProfileSwitch.prepareProfiles(cfg, keyboard: kb) { _ in } }
            ProfileSwitch.activate(p, keyboard: kb, night: night, digitalClock: digital)
            if !night, leavingMac, p.lighting?.source != .mac { ProfileSwitch.relight(p, keyboard: kb) }
            if neutralise { kb.neutraliseKeyActions() }
            DispatchQueue.main.async {
                guard let self else { return }
                if self.config.selectedProfile == id, p.lighting?.source == .mac {
                    if NightMode.active {
                        self.playerPausedForNight = true
                    } else {
                        self.startPlayer()
                    }
                }
                self.report(tr(byFrontApp ? "status.profileActivatedFrontApp" : "status.profileActivated", p.title))
                self.refreshDevice()
            }
        }
    }

    func newProfile(id: Int) -> ProfileConfig {
        var p = ProfileConfig(id: id, name: tr("profile.defaultName", id))
        p.color = ProfileConfig.palette[(id - 1) % ProfileConfig.palette.count]
        return p
    }

    var canAddProfile: Bool { config.profiles.count < ProfileSwitch.maxProfiles }

    /// The current profile has something on its DisplayPad keys worth copying.
    var hasPadKeys: Bool {
        config.padButtons.contains { $0.action.type != .noAction || $0.iconPath != nil || $0.live != nil }
    }

    /// `copyPad`: start with the DisplayPad keys of the current profile
    /// instead of twelve blank ones.
    func addProfile(copyPad: Bool = false) {
        guard let id = (1...ProfileSwitch.maxProfiles).first(where: { config.profileIndex($0) == nil }) else { return }
        var p = newProfile(id: id)
        if copyPad { p.pad = config.padButtons }
        config.profiles.append(p)
        config.profiles.sort { $0.id < $1.id }
        persist()
        if daemonRunning {
            // The daemon sees the new profile in the config, sets it up on the
            // keyboard (about 15 s) and leaves the keyboard on it.
            load(profile: id)
        } else {
            switchProfile(to: id)
        }
    }

    /// D1–D4 presses ignored on the active profile.
    func setDKeysOff(_ off: Bool) {
        updateProfile(config.selectedProfile) { $0.dKeysOff = off }
    }

    /// Dial screen fixed brightness on the active profile (`nil` = follow lighting).
    func setDialBrightness(_ percent: Int?) {
        let id = config.selectedProfile
        updateProfile(id) { $0.dialBrightness = percent }
        applyProfileDisplays(id: id, okMessage: tr("displays.brightness.saved"), failMessage: tr("displays.brightness.failed"))
    }

    /// D1–D4 screens fixed brightness on the active profile (`nil` = follow lighting).
    func setDScreensBrightness(_ percent: Int?) {
        let id = config.selectedProfile
        updateProfile(id) {
            $0.dScreensBrightness = percent
            $0.dScreensOff = (percent == 0) ? true : nil
        }
        applyProfileDisplays(id: id, okMessage: tr("displays.brightness.saved"), failMessage: tr("displays.brightness.failed"))
    }

    /// D1–D4 screens dark on the active profile: its numpad display byte in
    /// the keyboard's settings, fixed 0 % (`0x80`) or following the lighting
    /// (`0x00`); the dial's byte stays as the profile specifies it.
    func setDScreensOff(_ off: Bool) {
        let id = config.selectedProfile
        updateProfile(id) {
            $0.dScreensBrightness = off ? 0 : nil
            $0.dScreensOff = off ? true : nil
        }
        applyProfileDisplays(id: id, okMessage: tr(off ? "status.dScreensOff" : "status.dScreensOn"), failMessage: tr("status.dScreensFailed"))
    }

    private func applyProfileDisplays(id: Int, okMessage: String, failMessage: String) {
        guard let i = config.profileIndex(id) else { return }
        let profile = config.profiles[i]
        // At night or while the daemon owns the vendor channel, let the daemon
        // apply the reloaded config instead of sending competing `11 14` writes.
        if NightMode.active || daemonActive {
            report(okMessage)
            return
        }
        let dial = profile.dialDisplayByte
        let numpad = profile.numpadDisplayByte
        runDevice(tr("status.applying")) { kb in
            let read = kb.setProfileDisplays(profile: id, dial: dial, numpad: numpad)
            return read == nil ? failMessage : okMessage
        }
    }

    func updateProfile(_ id: Int, _ mutate: (inout ProfileConfig) -> Void) {
        guard let i = config.profileIndex(id) else { return }
        mutate(&config.profiles[i])
        persist()
    }

    func deleteProfile(_ id: Int) {
        // Profile 1 is the keyboard's factory profile: like Base Camp, it
        // cannot be removed (the keyboard falls back to it anyway).
        guard id != 1, config.profiles.count > 1, let i = config.profileIndex(id) else { return }
        let wasActive = id == config.selectedProfile
        config.profiles.remove(at: i)
        if config.defaultProfile == id { config.defaultProfile = config.profiles[0].id }
        persist()
        if wasActive { switchProfile(to: config.defaultProfile) }
        // As Base Camp (ResetProfileWiseNumpadPic(id, 15)): that profile's
        // D1–D4 pictures back to the factory ones in the keyboard; the
        // daemon hides it on the dial when it reloads the config.
        device.async {
            LedPlayer.waitForStopped()
            guard let kb = try? Keyboard() else { return }
            defer { kb.close() }
            kb.send(Proto.resetNumpadPics(0x0F, slot: id))
        }
        report(tr("status.profileRemoved", id))
    }

    func linkApp(_ url: URL, to id: Int) {
        guard let bundleID = Bundle(url: url)?.bundleIdentifier else {
            report(tr("status.appNoId"), error: true)
            return
        }
        let name = FileManager.default.displayName(atPath: url.path).replacingOccurrences(of: ".app", with: "")
        // An app belongs to one profile at a time.
        for i in config.profiles.indices { config.profiles[i].apps.removeAll { $0.bundleID == bundleID } }
        updateProfile(id) { $0.apps.append(LinkedApp(bundleID: bundleID, name: name, path: url.path)) }
    }

    func unlinkApp(_ bundleID: String, from id: Int) {
        updateProfile(id) { $0.apps.removeAll { $0.bundleID == bundleID } }
    }

    func tickPreview() {
        // Nothing to draw into: the window is closed (menu-bar only) or
        // hidden behind others.
        guard windowShown else { return }
        let frame: LedRenderer.Frame
        let t = Date().timeIntervalSinceReferenceDate
        if let player {
            frame = player.snapshot()
        } else if source == .firmware {
            frame = LedRenderer.render(firmwareLighting, time: t)
        } else {
            frame = LedRenderer.render(effect, time: t)
        }
        // A still effect gives the same frame every time: publishing it would
        // still re-evaluate every view that watches the model.
        if frame.main != previewMain { previewMain = frame.main }
        if frame.side != previewSide { previewSide = frame.side }
    }

    func stopEverything() {
        quitting = true
        player?.stop()
        player = nil
        playing = false
        daemonProcess?.terminate()
        daemonProcess = nil
        persistLighting()
    }
}
