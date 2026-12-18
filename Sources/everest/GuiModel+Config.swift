import AppKit

/// How the app draws a D key the active profile switched off.
enum KeyImageStyle {
    static let black: NSImage = {
        let size = NSSize(width: Keyboard.iconW, height: Keyboard.iconH)
        let img = NSImage(size: size)
        img.lockFocus(); NSColor.black.setFill(); NSRect(origin: .zero, size: size).fill(); img.unlockFocus()
        return img
    }()

    /// What D key `i` of `profile` looks like in the app: black with its
    /// screens off, dimmed with the keys off, else its picture (or the
    /// factory one).
    static func image(_ profile: ProfileConfig, _ i: Int) -> NSImage? {
        if profile.areDScreensOff { return black }
        let b = i < profile.buttons.count ? profile.buttons[i] : nil
        let image = b.flatMap(nowPlaying) ?? b?.iconPath.flatMap(ImageFileCache.image) ?? FactoryIcons.image(i)
        if profile.dKeysOff == true { return image.map(dimmed) }
        return image
    }

    /// A key following Spotify: the picture last sent in its style (or the
    /// cover, before the first one).
    static func nowPlaying(_ b: ButtonConfig) -> NSImage? {
        guard b.nowPlaying == true else { return nil }
        let style = b.nowPlayingStyle ?? .cover
        return ImageFileCache.image(NowPlaying.keyImageFile(style).path)
            ?? (style.usesCover ? ImageFileCache.image(NowPlaying.coverFile.path) : nil)
    }

    static func dimmed(_ image: NSImage) -> NSImage {
        let img = NSImage(size: image.size)
        img.lockFocus()
        NSColor.black.setFill(); NSRect(origin: .zero, size: image.size).fill()
        image.draw(in: NSRect(origin: .zero, size: image.size), from: .zero, operation: .sourceOver, fraction: 0.3)
        img.unlockFocus()
        return img
    }
}
import SwiftUI

// Saving the configuration and the D1–D4 / dial pictures.
extension EverestModel {
    // MARK: - Config

    func saveConfig() {
        persist()
        report(tr("status.configSaved"))
    }

    /// Save, and remember the file's date so our own write is not mistaken
    /// for an outside change.
    func persist() {
        pendingTextSave?.cancel()
        pendingTextSave = nil
        config.save()
        configStamp = Config.fileStamp
    }

    /// For text fields: save once typing pauses, not on every keystroke (the
    /// daemon reloads the file each time it changes).
    func persistSoon() {
        pendingTextSave?.cancel()
        let work = DispatchWorkItem { [weak self] in
            Task { @MainActor in self?.persist() }
        }
        pendingTextSave = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.6, execute: work)
    }

    /// The file was changed by someone else (the daemon, `everest`, a text
    /// editor): take their version instead of overwriting it on the next save.
    func reloadConfigIfChanged() {
        let stamp = Config.fileStamp
        guard stamp != configStamp, pendingTextSave == nil, pendingSave == nil else { return }
        configStamp = stamp
        guard stamp != nil else { return }
        let fresh = Config.load()
        let lighting = fresh.lighting ?? LightingConfig()
        let lightingChanged = fresh.selectedProfile != config.selectedProfile
            || lighting.source != source
        config = fresh
        L10n.use(fresh.language.flatMap(Language.init(rawValue:)))
        if lightingChanged {
            stopPlayer()
            source = lighting.source
            firmwareLighting = lighting.firmware
            effect = lighting.mac
            if source == .mac {
                if NightMode.active { playerPausedForNight = true } else { startPlayer() }
            }
        } else if lighting.firmware != firmwareLighting {
            // The daemon saved a brightness set on the dial: show it, and do
            // not write the old one back on the next save.
            firmwareLighting = lighting.firmware
        }
        report(tr("status.configReloaded"))
    }

    func setButton(_ index: Int, name: String? = nil, type: ActionKind? = nil, value: String? = nil, iconPath: String? = nil) {
        guard index < config.buttons.count else { return }
        if let name { config.buttons[index].name = name }
        if let type { config.buttons[index].action.type = type }
        if let value { config.buttons[index].action.value = value }
        if let iconPath { config.buttons[index].iconPath = iconPath }
        if type == nil && iconPath == nil { persistSoon() } else { persist() }
    }

    /// What each display key shows in the app — the image being sent while
    /// an upload runs, so the change is visible straight away.
    var displayImages: [NSImage?] {
        let profile = activeProfile
        return (0..<4).map { i in
            if let u = keyUpload, u.button == i { return u.preview }
            if let profile { return KeyImageStyle.image(profile, i) }
            if let track = KeyImageStyle.nowPlaying(config.buttons[i]) { return track }
            return config.buttons[i].iconPath.flatMap(ImageFileCache.image) ?? FactoryIcons.image(i)
        }
    }

    var dialImage: NSImage? { config.dialImagePath.flatMap { NSImage(contentsOfFile: $0) } }

    // MARK: - Display-key images

    /// A running transfer to one display key.
    struct KeyUpload {
        let button: Int
        let preview: NSImage?
        let started = Date()
        var progress: Double = 0
        var finished = false

        /// Phases match `Keyboard.uploadIcon`'s progress ranges.
        var phase: String {
            if finished { return tr("upload.phase.done") }
            switch Int(progress * 100) {
            case ..<5: return tr("upload.phase.connect")
            case ..<52: return tr("upload.phase.prepare")
            case ..<98: return tr("upload.phase.send")
            default: return tr("upload.phase.finish")
            }
        }
    }

    /// True while any operation on the display keys or dial screen is running.
    /// Also while another process writes a picture (the daemon sending a
    /// Spotify cover sets `FlashBusy`): two transfers at once mix their
    /// chunks and leave a key half written.
    var keysBusy: Bool { keyUpload != nil || dialUploading || FlashBusy.active }

    private var busyTargetLabel: String {
        if let u = keyUpload { return "D\(u.button + 1)" }
        return dialUploading ? tr("device.dial") : "D1–D4"
    }

    func uploadIcon(button: Int, url: URL) {
        guard !keysBusy else {
            report(tr("status.uploadBusyAlready", busyTargetLabel), error: true)
            return
        }
        keyUpload = KeyUpload(button: button, preview: NSImage(contentsOf: url))
        progress = 0
        report(tr("status.uploadStarted", "D\(button + 1)"))
        // Pictures are stored per profile: send to the profile shown in the
        // app. Asking the keyboard races the daemon's own `11 00` polling, and
        // `currentProfile()` falls back to 1 when the reply is lost.
        let slot = config.selectedProfile
        device.async { [weak self] in
            let started = Date()
            do {
                let bytes = try ImageTools.rgb565(path: url.path, width: Keyboard.iconW, height: Keyboard.iconH)
                guard let token = KeyboardLock.acquire(timeout: 30) else {
                    throw NSError(domain: "everest", code: 1, userInfo: [NSLocalizedDescriptionKey: tr("device.keyboardMissing")])
                }
                defer { token.release() }
                FlashBusy.set()
                defer { FlashBusy.clear() }
                guard let kb = try? Keyboard() else {
                    throw NSError(domain: "everest", code: 1, userInfo: [NSLocalizedDescriptionKey: tr("device.keyboardMissing")])
                }
                defer { kb.close() }
                try kb.uploadIcon(button: button, image: bytes, slot: slot) { pct in
                    DispatchQueue.main.async {
                        self?.progress = Double(pct) / 100.0
                        self?.keyUpload?.progress = Double(pct) / 100.0
                    }
                }
                let seconds = Int(Date().timeIntervalSince(started).rounded())
                DispatchQueue.main.async {
                    // The slot is the keyboard profile it went to, even if
                    // another profile was selected meanwhile.
                    if let self, let i = self.config.profileIndex(slot) {
                        self.config.profiles[i].buttons[button].iconPath = url.path
                        // A picture chosen by hand: the key stops following Spotify.
                        self.config.profiles[i].buttons[button].nowPlaying = nil
                        self.persist()
                    }
                    self?.progress = nil
                    self?.keyUpload?.progress = 1
                    self?.keyUpload?.finished = true
                    self?.report(tr("status.iconSent", "D\(button + 1)", seconds))
                    DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) { self?.keyUpload = nil }
                }
            } catch {
                DispatchQueue.main.async {
                    self?.progress = nil
                    self?.keyUpload = nil
                    self?.report(tr("status.uploadFailedKey", "D\(button + 1)", error.localizedDescription), error: true)
                }
            }
        }
    }

    /// Preset: draw its icon, upload it, and (optionally) take its action.
    func applyPreset(_ preset: ButtonPreset, to button: Int, withAction: Bool) {
        guard let url = preset.appURL.flatMap({ IconFactory.render(app: $0) }) ?? IconFactory.render(preset) else {
            report(tr("status.iconDrawFailed"), error: true)
            return
        }
        if withAction, let action = preset.action {
            config.buttons[button].action = action
            config.buttons[button].name = preset.name
        }
        persist()
        uploadIcon(button: button, url: url)
    }

    /// App: its icon on the key, and the key opens / brings it forward.
    func assignApp(_ app: URL, to button: Int) {
        guard let icon = IconFactory.render(app: app) else {
            report(tr("status.appIconUnreadable"), error: true)
            return
        }
        config.buttons[button].action = ButtonAction(type: .app, value: app.path)
        config.buttons[button].name = FileManager.default.displayName(atPath: app.path)
            .replacingOccurrences(of: ".app", with: "")
        persist()
        uploadIcon(button: button, url: icon)
    }

    /// Back to what D1–D4 do out of the box: factory picture on the key, and
    /// the default action, name included.
    func restoreFactory(_ button: Int) {
        config.buttons[button] = FactoryKeys.button(button)
        persist()
        resetButtonIcon(button)
    }

    func resetButtonIcon(_ button: Int) {
        guard !keysBusy else {
            report(tr("status.uploadBusy", busyTargetLabel), error: true)
            return
        }
        let slot = config.selectedProfile
        let neutralise = !config.keepFlashActions
        runDevice(tr("reset.title"), { kb in
            // ResetNumpadPic: up to 5 s for the echo, as SDKDLL.
            NeutralisedProfiles.forget(slot)
            kb.send(Proto.resetNumpadPics(1 << UInt8(button), slot: slot))
            // The reset also brings back the factory action of the key.
            if neutralise, kb.neutraliseKeyActions() { NeutralisedProfiles.mark(slot) }
            return tr("status.factoryIconRestored", "D\(button + 1)")
        }, onSuccess: { [weak self] in
            guard let self, let i = self.config.profileIndex(slot),
                  button < self.config.profiles[i].buttons.count else { return }
            self.config.profiles[i].buttons[button].iconPath = nil
            self.config.profiles[i].buttons[button].nowPlaying = nil
            self.persist()
        })
    }

    /// The key's picture follows the track Spotify plays (the daemon sends
    /// it); `withAction`: the key plays and pauses Spotify.
    func setNowPlaying(_ button: Int, _ on: Bool, withAction: Bool) {
        guard button < config.buttons.count else { return }
        config.buttons[button].nowPlaying = on ? true : nil
        if on, withAction {
            config.buttons[button].action = ButtonAction(type: .spotify, value: NowPlaying.Command.playpause.rawValue)
            config.buttons[button].name = "Spotify"
        }
        persist()
        report(tr(on ? "status.nowPlayingOn" : "status.nowPlayingOff", "D\(button + 1)"))
    }

    /// What a key following Spotify shows; the daemon sends it again.
    func setNowPlayingStyle(_ button: Int, _ style: NowPlaying.Style) {
        guard button < config.buttons.count else { return }
        config.buttons[button].nowPlayingStyle = style == .cover ? nil : style
        persist()
    }

    func uploadDialImage(url: URL) {
        guard !keysBusy else {
            report(tr("status.uploadBusyAlready", busyTargetLabel), error: true)
            return
        }
        dialUploading = true
        progress = 0
        report(tr("status.sendingImage"))
        device.async { [weak self] in
            do {
                let bytes = try ImageTools.rgb565(path: url.path, width: Keyboard.mainW, height: Keyboard.mainH)
                guard let token = KeyboardLock.acquire(timeout: 30) else {
                    throw NSError(domain: "everest", code: 1, userInfo: [NSLocalizedDescriptionKey: tr("device.keyboardMissing")])
                }
                defer { token.release() }
                FlashBusy.set()
                defer { FlashBusy.clear() }
                guard let kb = try? Keyboard() else {
                    throw NSError(domain: "everest", code: 1, userInfo: [NSLocalizedDescriptionKey: tr("device.keyboardMissing")])
                }
                defer { kb.close() }
                try kb.uploadMainDisplay(image: bytes) { pct in
                    DispatchQueue.main.async { self?.progress = Double(pct) / 100.0 }
                }
                DispatchQueue.main.async {
                    self?.dialUploading = false
                    self?.config.dialImagePath = url.path
                    self?.persist()
                    self?.progress = nil
                    self?.report(tr("status.dialImageSent"))
                    if self?.daemonRunning != true { self?.refreshDevice() }
                }
            } catch {
                DispatchQueue.main.async {
                    self?.dialUploading = false
                    self?.progress = nil
                    self?.report(tr("status.uploadFailed", error.localizedDescription), error: true)
                }
            }
        }
    }

    func setDialMode(_ mode: Proto.MainMode, label: String) {
        config.mainDisplayMode = mode.rawValue
        let profileID = config.selectedProfile
        // A profile with a dial mode of its own takes the new one too, or the
        // daemon (which follows the profile's mode) would put the old one
        // back within 10 s.
        if let i = config.profileIndex(profileID), config.profiles[i].dialMode != nil {
            config.profiles[i].dialMode = mode.rawValue
        }
        let digital = config.clockStyle == "digital"
        persist()
        runDevice(tr("status.displayLabel")) { kb in
            kb.setMainMode(mode, digitalClock: digital)
            return tr("status.dialMode", label)
        }
    }

    /// The dial's picture back to the Mountain logo, and forgotten by the
    /// config so it does not come back with a later upload or preview.
    func restoreFactoryDialLogo() {
        guard !keysBusy else {
            report(tr("status.uploadBusy", busyTargetLabel), error: true)
            return
        }
        runDevice(tr("reset.title"), { kb in
            kb.resetDial()
            return tr("displays.logoRestored")
        }, onSuccess: { [weak self] in
            self?.config.dialImagePath = nil
            self?.persist()
        })
    }

    /// Clock type or 12 h / 24 h changed: saved and sent to the keyboard at
    /// once, as Base Camp's SaveDispalyDialClock does (no sync button).
    func setClock(style: String? = nil, format: String? = nil) {
        if let style { config.clockStyle = style }
        if let format { config.clockFormat = format }
        syncClock()
    }

    func syncClock() {
        let style: UInt8 = config.clockStyle == "digital" ? 0x01 : 0x00
        let twelve = config.clockFormat == "12h"
        let syncMode = config.mainDisplayMode == "clock"
        persist()
        runDevice(tr("mode.clock")) { kb in
            kb.setTime(style: style, twelveHour: twelve)
            if syncMode {
                kb.setMainMode(.clock, digitalClock: style == 0x01)
            }
            return tr("status.clockSynced")
        }
    }

    // MARK: - Dial hardware settings & board settings

    func updateDialSettings(debounce: TimeInterval = 0, _ mutate: (inout DialSettings) -> Void) {
        guard var next = dialSettings else { return }
        mutate(&next)
        guard next.menuMask != 0 else {
            report(tr("displays.dial.keepOneMenu"))
            return
        }
        next = next.clamped()
        dialSettings = next
        pendingDialSettingsWrite?.cancel()
        let wanted = next
        var work: DispatchWorkItem!
        work = DispatchWorkItem { [weak self] in
            LedPlayer.waitForStopped()
            let acquired = KeyboardLock.withLock(timeout: 10) { () -> Bool in
                guard let kb = try? Keyboard() else {
                    DispatchQueue.main.async {
                        guard let self, self.pendingDialSettingsWrite === work else { return }
                        self.pendingDialSettingsWrite = nil
                        self.connected = false
                        self.report(tr("device.keyboardUnavailable"), error: true)
                    }
                    return true
                }
                defer { kb.close() }
                let applied = kb.setDialSettings(wanted)
                DispatchQueue.main.async {
                    guard let self, self.pendingDialSettingsWrite === work else { return }
                    self.pendingDialSettingsWrite = nil
                    if let applied {
                        self.dialSettings = applied
                        self.report(tr("displays.dial.settingsSaved"))
                    } else {
                        self.report(tr("displays.dial.settingsFailed"), error: true)
                    }
                }
                return true
            }
            if acquired == nil {
                DispatchQueue.main.async {
                    guard let self, self.pendingDialSettingsWrite === work else { return }
                    self.pendingDialSettingsWrite = nil
                    self.report(tr("displays.dial.settingsFailed"), error: true)
                }
            }
        }
        pendingDialSettingsWrite = work
        device.asyncAfter(deadline: .now() + debounce, execute: work)
    }

    func resetDialMenuColor() {
        updateDialSettings { $0.menuColor = RGB(r: 0xF0, g: 0xCC, b: 0x20) }
    }

    func setIndicatorLeds(_ on: Bool) {
        indicatorLedsOn = on
        let sync = syncBoardAcrossProfiles
        runDevice(tr("keyboard.hardware.title")) { kb in
            let ok = kb.withSyncAcrossProfiles(sync) { kb.setIndicatorLed(on) }
            return ok ? tr("keyboard.hardware.saved") : tr("keyboard.hardware.failed")
        }
    }

    func setGameModeOption(_ option: GameModeOptions, enabled: Bool) {
        var opts = gameModeOptions ?? []
        if enabled { opts.insert(option) } else { opts.remove(option) }
        gameModeOptions = opts
        let sync = syncBoardAcrossProfiles
        runDevice(tr("keyboard.hardware.title")) { kb in
            let ok = kb.withSyncAcrossProfiles(sync) { kb.setGameMode(opts) }
            return ok ? tr("keyboard.hardware.saved") : tr("keyboard.hardware.failed")
        }
    }

    func setGameModeActive(_ on: Bool) {
        gameModeActive = on
        let sync = syncBoardAcrossProfiles
        runDevice(tr("keyboard.gameMode.title")) { kb in
            let ok = kb.withSyncAcrossProfiles(sync) { kb.setGameModeStatus(on) }
            return ok ? tr("keyboard.hardware.saved") : tr("keyboard.hardware.failed")
        }
    }

    // MARK: - Persistence

    func persistLightingSoon() {
        pendingSave?.cancel()
        let work = DispatchWorkItem { [weak self] in
            Task { @MainActor in self?.persistLighting() }
        }
        pendingSave = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.0, execute: work)
    }

    func persistLighting() {
        pendingSave = nil
        config.lighting = LightingConfig(source: source, firmware: firmwareLighting, mac: effect)
        persist()
    }
}
