import AppKit
import SwiftUI

// Profiles: switching, editing, linked apps, following the keyboard.
extension EverestModel {
    // MARK: - Profiles


    var profiles: [ProfileConfig] { config.profiles }
    var activeProfile: ProfileConfig? { config.profileIndex(config.selectedProfile).map { config.profiles[$0] } }


    func frontAppChanged(_ bundleID: String?) {
        // When the keyboard is connected, the worker thread handles front-app
        // switching directly. Without a keyboard, switch locally so the
        // DisplayPad follows the saved selection.
        guard !connected, !keysBusy else { return }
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
            startPlayer()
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
        let neutralise = !config.keepFlashActions
        let night = NightMode.active
        let digital = config.clockStyle == "digital"
        DaemonController.shared.perform({ [weak self] ctx in
            ProfileSwitch.activate(p, keyboard: ctx.keyboard, night: night, digitalClock: digital)
            if !night, leavingMac, p.lighting?.source != .mac {
                ProfileSwitch.relight(p, keyboard: ctx.keyboard)
            }
            if neutralise, !NeutralisedProfiles.contains(id), ctx.keyboard.neutraliseKeyActions() {
                NeutralisedProfiles.mark(id)
            }
            ctx.profile = id
            DispatchQueue.main.async {
                guard let self else { return }
                if self.config.selectedProfile == id, p.lighting?.source == .mac {
                    self.startPlayer()
                }
                self.report(tr(byFrontApp ? "status.profileActivatedFrontApp" : "status.profileActivated", p.title))
            }
        }, onUnavailable: { [weak self] in
            DispatchQueue.main.async {
                guard let self else { return }
                if self.config.selectedProfile == id, p.lighting?.source == .mac {
                    self.startPlayer()
                }
                self.report(tr(byFrontApp ? "status.profileActivatedFrontApp" : "status.profileActivated", p.title))
            }
        })
    }

    func newProfile(id: Int) -> ProfileConfig {
        var p = ProfileConfig(id: id, name: tr("profile.defaultName", id))
        p.color = ProfileConfig.palette[(id - 1) % ProfileConfig.palette.count]
        return p
    }

    var canAddProfile: Bool { config.profiles.count < ProfileSwitch.maxProfiles }

    func addProfile() {
        guard let id = (1...ProfileSwitch.maxProfiles).first(where: { config.profileIndex($0) == nil }) else { return }
        let p = newProfile(id: id)
        config.profiles.append(p)
        config.profiles.sort { $0.id < $1.id }
        persist()
        // The worker sees the new profile in the config, sets it up on the
        // keyboard (about 15 s) and leaves the keyboard on it.
        load(profile: id)
    }

    /// D1–D4 presses ignored on the active profile.
    func setDKeysOff(_ off: Bool) {
        updateProfile(config.selectedProfile) { $0.dKeysOff = off }
    }

    /// Dial screen fixed brightness on the active profile (`nil` = follow lighting).
    func setDialBrightness(_ percent: Int?) {
        let id = config.selectedProfile
        updateProfile(id) { $0.dialBrightness = percent }
        report(tr("displays.brightness.saved"))
    }

    /// D1–D4 screens fixed brightness on the active profile (`nil` = follow lighting).
    func setDScreensBrightness(_ percent: Int?) {
        let id = config.selectedProfile
        updateProfile(id) {
            $0.dScreensBrightness = percent
            $0.dScreensOff = (percent == 0) ? true : nil
        }
        report(tr("displays.brightness.saved"))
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
        // worker hides it on the dial when it reloads the config.
        DaemonController.shared.perform { ctx in
            NeutralisedProfiles.forget(id)
            ctx.keyboard.send(Proto.resetNumpadPics(0x0F, slot: id))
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
        if source == .mac && playing && !NightMode.active && connected {
            frame = DaemonController.shared.ledSnapshot()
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
        playing = false
        daemonRunning = false
        DaemonController.shared.stop(wait: true)
        persistLighting()
    }
}
