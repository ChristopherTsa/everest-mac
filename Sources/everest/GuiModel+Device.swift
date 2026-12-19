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

    /// Execute `body` on the single open `Keyboard` handle owned by
    /// `DaemonController`.
    func runDevice(_ label: String, _ body: @escaping (Keyboard) -> String?, onSuccess: (() -> Void)? = nil) {
        report("\(label)…")
        DaemonController.shared.perform({ [weak self] ctx in
            let message = body(ctx.keyboard)
            let state = ctx.keyboard.state()
            let mode = state.map { $0.knownDialMenuName ?? "?" }
            let dialSet = state?.dialSettings
            if let modeName = state?.knownDialMenuName { ctx.snapshot.dialMode = modeName }
            if let dialSet { ctx.snapshot.dialSettings = dialSet }
            DispatchQueue.main.async {
                onSuccess?()
                if let message { self?.report(message) }
                self?.update(\.connected, true)
                if let mode { self?.update(\.dialMode, mode) }
                if self?.pendingDialSettingsWrite == nil, let dialSet { self?.update(\.dialSettings, dialSet) }
            }
        }, onUnavailable: { [weak self] in
            DispatchQueue.main.async {
                self?.report(tr("device.keyboardUnavailable"), error: true)
            }
        })
    }

    func refreshDevice() {
        DaemonController.shared.requestRefresh()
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
        update(\.attached, connected ? attachedSummary(for: config.lastArrangement) : tr("device.notConnected"))
        refreshDevice()
    }
}
