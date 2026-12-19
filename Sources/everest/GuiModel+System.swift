import AppKit
import SwiftUI

// The button daemon, recovery and launch at login.
extension EverestModel {
    // MARK: - In-process device controller & recovery

    func startDaemon() {
        guard !daemonRunning, !Self.snapshotMode else { return }
        let hooks = DaemonController.Hooks(
            onState: { [weak self] state in
                DispatchQueue.main.async {
                    self?.applyKeyboardState(state)
                }
            },
            onProfile: { [weak self] profile in
                DispatchQueue.main.async {
                    self?.follow(profile: profile)
                }
            },
            onMetrics: { [weak self] sample in
                DispatchQueue.main.async {
                    guard let self, self.windowShown, self.dialShowsMacValue else { return }
                    self.update(\.liveSample, sample)
                }
            }
        )
        guard DaemonController.shared.start(
            logToFile: true,
            verbose: false,
            promptAccessibility: false,
            hooks: hooks
        ) else {
            // Another process (e.g. CLI `everest listen` or a previous instance
            // still exiting) currently holds `listen.lock`. Retry with back-off.
            daemonStartRetries += 1
            let delay = min(30.0, pow(2.0, Double(min(daemonStartRetries, 5) - 1)))
            report(tr("status.daemonStartFailed", "everest listen"), error: true)
            if !quitting {
                DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
                    guard let self, !self.daemonRunning, !self.quitting else { return }
                    self.startDaemon()
                }
            }
            return
        }
        let recoveredFromConflict = daemonStartRetries > 0
        daemonStartRetries = 0
        daemonRunning = true
        if recoveredFromConflict { report(tr("status.ready")) }
    }

    // MARK: - Application preferences

    func setHideDockIcon(_ hidden: Bool) {
        config.hideDockIcon = hidden
        persist()
    }


    func setLaunchAtLogin(_ on: Bool) {
        do {
            try LoginItem.set(on)
            loginItemNote = LoginItem.status == .requiresApproval
                ? tr("status.loginApproval") : nil
        } catch {
            loginItemNote = tr("status.changeFailed", error.localizedDescription)
        }
        launchAtLogin = LoginItem.enabled
    }

    func openAccessibilitySettings() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility") {
            NSWorkspace.shared.open(url)
        }
    }

    /// The fix for a ticked entry that no longer matches this copy of the
    /// app (macOS keeps the signature it saw when the box was ticked: a
    /// build signed differently, or the same name pointing at another copy,
    /// shows ticked and gets nothing). `tccutil` forgets Everest's entry,
    /// then asking again makes macOS add a fresh one and show its own
    /// dialog. If the reset fails, the list opens for the manual steps.
    func repairAccessibility() {
        let id = Bundle.main.bundleIdentifier ?? "com.mrrcalendar.everest"
        DispatchQueue.global().async { [weak self] in
            let p = Process()
            p.executableURL = URL(fileURLWithPath: "/usr/bin/tccutil")
            p.arguments = ["reset", "Accessibility", id]
            p.standardOutput = FileHandle.nullDevice
            p.standardError = FileHandle.nullDevice
            let reset = (try? p.run()) != nil && { p.waitUntilExit(); return p.terminationStatus == 0 }()
            DispatchQueue.main.async {
                guard let self else { return }
                if reset {
                    _ = ActionRunner.accessibilityGranted(prompt: true)
                } else {
                    self.openAccessibilitySettings()
                }
            }
        }
    }

    /// The USB session reset (nothing erased). Runs on the worker thread
    /// without the firmware check: it is meant for a keyboard that stopped
    /// answering it.
    func recover() {
        report("\(tr("status.recovering"))…")
        DaemonController.shared.requestRecover { [weak self] ok in
            DispatchQueue.main.async {
                guard let self else { return }
                if ok {
                    self.firmwareBlock = nil
                    self.report(tr("status.recoverySent"))
                } else {
                    self.report(tr("device.keyboardUnavailable"), error: true)
                }
            }
        }
    }

    func clearFlashActions() {
        let slot = config.selectedProfile
        runDevice(tr("status.cleaning")) { kb in
            if kb.neutraliseKeyActions() { NeutralisedProfiles.mark(slot) }
            return tr("status.leftoversCleared")
        }
    }
}
