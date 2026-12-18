import AppKit
import SwiftUI

// Talking to the keyboard: sessions, status refresh, layout, language.
extension EverestModel {
    // MARK: - Device access

    func attachedSummary(for arrangement: LedLayout.Arrangement?) -> String {
        guard let a = arrangement else { return tr("device.everestMax") }
        switch (a.dockAttached, a.numpadAttached) {
        case (true, true): return tr("device.full")
        case (true, false): return tr("device.withDock")
        case (false, true): return tr("device.withNumpad")
        case (false, false): return tr("device.core")
        }
    }

    /// Run a short device session on the serial device queue under the
    /// cross-process channel lock, updating dial state on the same handle
    /// instead of opening a second HID session.
    func runDevice(_ label: String, _ body: @escaping (Keyboard) -> String?, onSuccess: (() -> Void)? = nil) {
        report("\(label)…")
        device.async { [weak self] in
            LedPlayer.waitForStopped()
            let acquired = KeyboardLock.withLock(timeout: 15) { () -> Bool in
                guard let kb = try? Keyboard() else {
                    DispatchQueue.main.async {
                        self?.connected = false
                        self?.report(tr("device.keyboardUnavailable"), error: true)
                    }
                    return true
                }
                defer { kb.close() }
                let message = body(kb)
                let state = kb.state()
                let mode = state.map { $0.knownDialMenuName ?? "?" }
                let dialSet = state?.dialSettings
                DispatchQueue.main.async {
                    onSuccess?()
                    if let message { self?.report(message) }
                    self?.update(\.connected, true)
                    if let mode { self?.update(\.dialMode, mode) }
                    if self?.pendingDialSettingsWrite == nil, let dialSet { self?.update(\.dialSettings, dialSet) }
                }
                return true
            }
            if acquired == nil {
                DispatchQueue.main.async {
                    self?.report(tr("device.keyboardUnavailable"), error: true)
                }
            }
        }
    }

    func refreshDevice() {
        guard !refreshingDevice else { return }
        guard Keyboard.isPresent else {
            update(\.connected, false)
            update(\.firmwareBlock, nil)
            update(\.dialSettings, nil)
            update(\.indicatorLedsOn, nil)
            update(\.gameModeOptions, nil)
            update(\.gameModeActive, nil)
            update(\.attached, tr("device.notConnected"))
            return
        }
        refreshingDevice = true
        device.async { [weak self] in
            defer {
                DispatchQueue.main.async { self?.refreshingDevice = false }
            }
            KeyboardLock.withLock(timeout: 10) {
                // Read-only open: the firmware check below decides whether
                // anything else may talk to the keyboard.
                guard let kb = try? Keyboard(allowUnsupported: true) else {
                    DispatchQueue.main.async {
                        self?.connected = false
                        self?.firmwareBlock = nil
                        self?.dialSettings = nil
                        self?.indicatorLedsOn = nil
                        self?.gameModeOptions = nil
                        self?.gameModeActive = nil
                        self?.attached = tr("device.notConnected")
                    }
                    return
                }
                let version = kb.firmwareVersion
                // FWInfo.fwVer is BCD-like: 0x57 is firmware 57, 0x39 is 39.
                let fw = version.map { String(format: "%x", $0) } ?? "—"
                if let block = FirmwareBlock(version: version) {
                    kb.close()
                    DispatchQueue.main.async {
                        guard let self, self.confirmBlock(block) else { return }
                        self.connected = true
                        self.firmware = fw
                        self.attached = tr("device.blocked")
                        self.firmwareBlock = block
                        self.dialSettings = nil
                        self.indicatorLedsOn = nil
                        self.gameModeOptions = nil
                        self.gameModeActive = nil
                        self.enforceFirmwareBlock()
                    }
                    return
                }
                let layoutCode = kb.layoutCode
                let state = kb.state()
                let dialSet = state?.dialSettings
                let indLed = kb.getIndicatorLed()
                let gmOpts = kb.getGameMode()
                let gmStatus = kb.getGameModeStatus()
                kb.close()
                let mode = state.map { $0.knownDialMenuName ?? "?" } ?? "—"
                let arrangement = state?.arrangement
                DispatchQueue.main.async {
                    guard let self else { return }
                    self.connected = true
                    self.attached = self.attachedSummary(for: arrangement)
                    if let code = layoutCode {
                        let detected = KeyboardLayout(firmwareCode: code)
                        if self.detectedLayout != detected {
                            self.detectedLayout = detected
                            self.config.lastLayout = detected
                            self.persist()
                        }
                        self.applyLayout()
                    }
                    // Numpad / dock moved to the other side: draw them there.
                    if let arrangement, self.config.lastArrangement != arrangement {
                        self.config.lastArrangement = arrangement
                        self.persist()
                        self.applyLayout()
                    }
                    self.dialMode = mode
                    if self.pendingDialSettingsWrite == nil, let dialSet { self.dialSettings = dialSet }
                    if let indLed { self.indicatorLedsOn = indLed }
                    if let gmOpts { self.gameModeOptions = gmOpts }
                    if let gmStatus { self.gameModeActive = gmStatus }
                    self.firmware = fw
                    self.firmwareBlock = nil
                }
            }
        }
    }

    // MARK: - Layout

    /// Make the drawing and the effects follow the current layout.
    func applyLayout() {
        objectWillChange.send()
        LedLayout.use(layout, arrangement: config.lastArrangement ?? .standard)
    }

    /// Force a layout, or nil to follow the keyboard.
    func setLayoutOverride(_ l: KeyboardLayout?) {
        config.layoutOverride = l
        persist()
        applyLayout()
        report(l.map { tr("status.layoutForced", $0.title) } ?? tr("status.layoutAuto"))
    }

    // MARK: - Language

    /// The language the user picked, nil = follow the system.
    var language: Language? { config.language.flatMap { Language(rawValue: $0) } }

    /// Switch the interface language now: the views are rebuilt (see
    /// `RootView`), the menu-bar menu is rebuilt each time it opens, and the
    /// status line is reset so no stale message stays in the old language.
    func setLanguage(_ language: Language?) {
        L10n.use(language)
        config.language = language?.rawValue
        persist()
        if firmwareBlock != nil { enforceFirmwareBlock() } else { report(tr("status.ready")) }
        refreshDevice()
    }
}
