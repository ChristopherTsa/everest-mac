import CoreGraphics
import Foundation

/// Key presses on the Everest in the last minute, for the dial's APM screen
/// (Base Camp: the key events of the last minute, `SetPCInfo(5, n)`). Reads
/// the keyboard's own HID interface, which needs Input Monitoring; without
/// it the counter stays at 0. When another program holds that interface
/// (Karabiner-Elements does, to remap keys), key presses are counted from
/// macOS's key events instead, the Mac's other keyboards included.
enum KeyRate {
    private static let lock = NSLock()
    private static var presses: [Date] = []
    private static var generation: UInt64 = 0
    private static var active = false

    static func start(log: @escaping (String) -> Void) {
        let gen: UInt64? = lock.withLock {
            guard !active else { return nil }
            active = true
            generation &+= 1
            return generation
        }
        guard let gen else { return }
        let thread = Thread {
            defer {
                lock.withLock {
                    if generation == gen { active = false }
                }
            }
            let t: Transport
            do {
                t = try Transport(usagePage: 0x01, usage: 0x06)
            } catch {
                // Which of the three: refused, never asked, or allowed but
                // the interface would not open.
                switch Transport.inputMonitoring {
                case "denied":
                    log("APM: Input Monitoring is off for Everest (System Settings › Privacy & Security › Input Monitoring; a ticked entry from an older build counts as off: remove it and add Everest again), counter off")
                case "unknown":
                    log("APM: Everest has not been given Input Monitoring yet (System Settings › Privacy & Security › Input Monitoring), counter off")
                default:
                    if case TransportError.openFailed(let code) = error, code == kIOReturnExclusiveAccessCode {
                        log("APM: another program holds the keyboard (Karabiner-Elements?): counting key presses from macOS's key events")
                        countFromEvents(while: { lock.withLock { generation == gen } }, log: log)
                    } else {
                        log("APM: Input Monitoring is on, but the keyboard's key reports did not open (\(error)), counter off")
                    }
                }
                return
            }
            defer { t.close() }
            var held = Set<UInt8>()
            while lock.withLock({ generation == gen }) {
                autoreleasepool {
                    guard let r = t.read(timeout: 0.5) else { return }
                    // Boot report: modifiers, reserved, six key codes (with or
                    // without a report id in front).
                    let body = r.count >= 9 && r[0] == 0x01 ? Array(r.dropFirst()) : r
                    let keys = Set(body.dropFirst(2).prefix(6).filter { $0 > 3 })
                    let new = keys.subtracting(held).count
                    held = keys
                    guard new > 0 else { return }
                    let now = Date()
                    lock.withLock {
                        presses.append(contentsOf: repeatElement(now, count: new))
                        presses.removeAll { now.timeIntervalSince($0) > 60 }
                    }
                }
            }
        }
        thread.name = "everest.apm"
        thread.start()
    }

    /// `kIOReturnExclusiveAccess`: the device is open exclusively elsewhere.
    private static let kIOReturnExclusiveAccessCode: Int32 = Int32(bitPattern: 0xE000_02C5)

    private static func record(_ n: Int) {
        let now = Date()
        lock.withLock {
            presses.append(contentsOf: repeatElement(now, count: n))
            presses.removeAll { now.timeIntervalSince($0) > 60 }
        }
    }

    nonisolated(unsafe) private static var tapPort: CFMachPort?

    /// A listen-only tap on key-down events (held keys repeating not
    /// counted), on this thread's run loop, while `running` holds.
    private static func countFromEvents(while running: () -> Bool, log: (String) -> Void) {
        let mask = CGEventMask(1) << CGEventType.keyDown.rawValue
        guard let tap = CGEvent.tapCreate(tap: .cgSessionEventTap, place: .tailAppendEventTap, options: .listenOnly,
                                          eventsOfInterest: mask, callback: { _, type, event, _ in
            if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
                if let port = KeyRate.tapPort { CGEvent.tapEnable(tap: port, enable: true) }
            } else if type == .keyDown, event.getIntegerValueField(.keyboardEventAutorepeat) == 0 {
                KeyRate.record(1)
            }
            return Unmanaged.passUnretained(event)
        }, userInfo: nil) else {
            log("APM: macOS's key events could not be read either (Input Monitoring), counter off")
            return
        }
        tapPort = tap
        let source = CFMachPortCreateRunLoopSource(nil, tap, 0)
        CFRunLoopAddSource(CFRunLoopGetCurrent(), source, .commonModes)
        CGEvent.tapEnable(tap: tap, enable: true)
        while running() { _ = CFRunLoopRunInMode(.defaultMode, 0.5, false) }
        CGEvent.tapEnable(tap: tap, enable: false)
        CFRunLoopRemoveSource(CFRunLoopGetCurrent(), source, .commonModes)
        CFMachPortInvalidate(tap)
        tapPort = nil
    }

    static func stop() {
        lock.withLock {
            generation &+= 1
            active = false
        }
    }

    static var perMinute: Int {
        lock.withLock {
            let now = Date()
            presses.removeAll { now.timeIntervalSince($0) > 60 }
            return presses.count
        }
    }
}

/// Marker file: a picture transfer is running, the daemon must stay off the
/// vendor channel (keep-alives in the middle of a flash session upset it).
enum FlashBusy {
    static var url: URL { Config.directory.appendingPathComponent(".flash-busy") }

    static func set() {
        try? FileManager.default.createDirectory(at: Config.directory, withIntermediateDirectories: true)
        try? Data().write(to: url)
    }

    static func clear() { try? FileManager.default.removeItem(at: url) }

    /// Busy if the marker is fresh (a crashed upload must not silence the
    /// daemon for ever).
    static var active: Bool {
        guard let d = (try? FileManager.default.attributesOfItem(atPath: url.path))?[.modificationDate] as? Date else { return false }
        return Date().timeIntervalSince(d) < 300
    }
}

/// Button listener: keeps the vendor channel alive, turns display-key presses
/// into actions, keeps the clock in sync and (optionally) pushes monitor
/// values to the dial. It survives the keyboard being unplugged: the HID
/// session is dropped and reopened as soon as the keyboard is back.
enum Daemon {
    private static func log(_ s: String) {
        let f = DateFormatter()
        f.dateFormat = "yyyy-MM-dd HH:mm:ss"
        stderr("\(f.string(from: Date())) \(s)")
    }

    /// Exit status when another listener already runs (the app waits and
    /// tries again rather than restarting at once).
    static let alreadyRunning: Int32 = 75

    /// Held for the life of the process: two listeners would run every
    /// action twice.
    private static var lockFD: Int32 = -1

    private static func takeLock() -> Bool {
        try? FileManager.default.createDirectory(at: Config.directory, withIntermediateDirectories: true)
        lockFD = open(Config.directory.appendingPathComponent("listen.lock").path, O_CREAT | O_RDWR, 0o600)
        return lockFD >= 0 && flock(lockFD, LOCK_EX | LOCK_NB) == 0
    }

    /// Started by the app: stop with it, so a crashed or force-quit app does
    /// not leave an orphan listener behind.
    private static var parentWatch: DispatchSourceProcess?

    private static func exitWithParent(_ args: [String]) {
        guard let i = args.firstIndex(of: "--parent-pid"), i + 1 < args.count,
              let pid = pid_t(args[i + 1]) else { return }
        if kill(pid, 0) != 0 { exit(0) }
        let source = DispatchSource.makeProcessSource(identifier: pid, eventMask: .exit, queue: .global())
        source.setEventHandler { log("the app quit — stopping"); exit(0) }
        source.resume()
        parentWatch = source
    }

    static func run(_ args: [String]) {
        let verbose = args.contains("--verbose")
        exitWithParent(args)
        guard takeLock() else {
            log("another `everest listen` is already running — not starting a second one")
            exit(alreadyRunning)
        }

        // From the app the permission is shown in its own banner, so don't
        // pop the system dialog again on every start.
        if !ActionRunner.accessibilityGranted(prompt: !args.contains("--no-prompt")) {
            log("""
            warning: Accessibility permission is not granted to this program.
            Key presses and typed text will be silently dropped by macOS.
            Open System Settings > Privacy & Security > Accessibility and add
            Everest (remove a stale entry first), then restart the daemon.
            """)
        }

        signal(SIGINT) { _ in
            stderr("\nStopping.")
            exit(0)
        }

        // Profile keys (D1–D4 or the pad) hand their request to whoever owns
        // the profile: the keyboard session below, or the pad thread.
        ActionRunner.profileHandler = { ProfileRequest.post($0) }

        // A night begun before a restart is over.
        if NightMode.endIfStale() { log("night mode from before the restart: ended") }

        // The DisplayPad is a device of its own, served on its own thread.
        if !args.contains("--no-pad") { PadDaemon.start() }
        // Night mode keeps the Mac's screens dark until the night key.
        NightScreens.start()
        // The dial's Volume menu: 2 % per notch, as the dial counts.
        DialVolume.start(log: log)

        var waiting: String?
        // After a Mac wake the keyboard sometimes stops answering on its
        // vendor channel, `11 00` included, until it is replugged. A run of
        // unanswered attempts gets a USB reset instead, as a replug would;
        // two per run at most, so a keyboard that never answers is not
        // reset again and again.
        var unanswered = 0
        var resets = 0
        // This loop runs on the main thread with no run loop to drain
        // autoreleased objects: each pass has its own pool, or every attempt
        // and every session tick piles up for the life of the process.
        while true { autoreleasepool {
            let kb: Keyboard
            do {
                kb = try Keyboard()
            } catch {
                // Not found, or found but on a firmware this code was not
                // tested with: say which, once, and keep checking so that a
                // replug after a firmware update is picked up.
                let why = error is Keyboard.OpenError ? "keyboard left alone — \(error)" : "keyboard not found — waiting for it"
                if waiting != why { log(why); waiting = why }
                if case Keyboard.OpenError.firmwareUnreadable = error { unanswered += 1 } else { unanswered = 0 }
                if unanswered >= 5, resets < 2, !FlashBusy.active {
                    unanswered = 0
                    resets += 1
                    if let error = Transport.resetUSB(productID: Transport.productID) {
                        log("keyboard USB reset refused — \(error.localizedDescription)")
                    } else {
                        log("keyboard did not answer — USB reset, as a replug would")
                        waiting = nil
                    }
                }
                Thread.sleep(forTimeInterval: error is Keyboard.OpenError ? 3 : 1)
                return
            }
            waiting = nil
            unanswered = 0
            resets = 0
            log("keyboard connected")
            session(kb, verbose: verbose)
            KeyRate.stop()
            ActiveProfile.current = nil
            kb.close()
            log("keyboard connection lost — reconnecting")
            Thread.sleep(forTimeInterval: 1)
        } }
    }

    /// One connection's worth of work; returns when the keyboard is gone.
    private static func session(_ kb: Keyboard, verbose: Bool) {
        var cfg = Config.load()
        kb.wake()

        // The keyboard's own D1–D4 shortcuts would fire next to our actions.
        // Each neutralisation writes the key-action flash, so once per
        // profile and connection is enough.
        var neutralised = Set<Int>()
        func neutralise(_ profile: Int) {
            guard !cfg.keepFlashActions, !neutralised.contains(profile) else { return }
            kb.neutraliseKeyActions()
            neutralised.insert(profile)
        }

        // A switch made on the keyboard (dial menu, profile key) lands on the
        // slot saved in that profile's flash, which can be empty (255) or out
        // of step with the app: the LEDs go dark until an effect is re-sent.
        // Re-send the profile's built-in effect (see ProfileSwitch.relight).
        func relight(_ profile: Int) {
            guard let i = cfg.profileIndex(profile),
                  ProfileSwitch.relight(cfg.profiles[i], keyboard: kb) else { return }
            log("profile \(profile): lighting re-sent")
        }

        var isDigitalClock: Bool { cfg.clockStyle == "digital" }

        if cfg.applyClockOnStart {
            kb.setTime(style: isDigitalClock ? 0x01 : 0x00,
                       twelveHour: cfg.clockFormat == "12h")
        }

        // The keyboard's active profile — changed from the dial or by us.
        // Night mode as last applied to the keyboard's lighting; nil after a
        // profile change (switching profile restores the profile's lighting).
        var nightApplied: Bool? = false
        var profile = Int(kb.currentProfile()) {
            didSet { ActiveProfile.current = profile; ActiveProfileFile.write(profile); nightApplied = nil }
        }
        ActiveProfile.current = profile
        ActiveProfileFile.write(profile)
        // A night that ended with no session to see it (a restart, a crash)
        // may have left the keyboard dark: run the morning steps. Checked
        // before the dial mode and display writes below, which rewrite bytes.
        var wasDarkRecovery = false
        if !NightMode.active {
            let own = cfg.profileIndex(profile).map { ProfileSwitch.slot(for: cfg.profiles[$0]) } ?? 0
            let off = FirmwareLighting.Effect.off.slot
            if kb.state().flatMap({ Proto.displayBytes($0.raw) }) == Proto.displaysOff
                || (own != off && kb.lightingSlot() == off) {
                nightApplied = true
                wasDarkRecovery = true
            }
        }
        // Night screens put back on (a dial mode switch from the app
        // rewrites their bytes) are switched off again, three times a night.
        var displaysFixes = 0
        // The dial and D1–D4 screens were darkened by a night and not put
        // back on yet.
        var darkened = NightMode.active
        // The daemon is the one process that sets profiles up (two at once
        // wiped the keyboard). It may leave the keyboard on a new profile;
        // sync `profile` before neutralising or applying display settings.
        var profilesPrepared = ProfileSwitch.prepareProfiles(cfg, keyboard: kb, report: log)
        if let actual = kb.knownProfile().map(Int.init), actual != profile {
            profile = actual
            if wasDarkRecovery && !NightMode.active { nightApplied = true }
        }
        if !NightMode.active && nightApplied != true {
            _ = kb.setDisplayBytes(Proto.displayBrightnessBytes(for: cfg))
            let startMode = cfg.profileIndex(profile).flatMap { cfg.profiles[$0].dialMode } ?? cfg.mainDisplayMode
            if let mode = Proto.MainMode(rawValue: startMode) {
                kb.setMainMode(mode, digitalClock: isDigitalClock)
            }
        }
        var lastPrepareTry = Date()
        var lastProfileQuery = Date()
        var lastFrontCheck = Date.distantPast
        let switcher = AutoSwitcher()
        neutralise(profile)
        log("profile \(profile) active")

        var lastButton: Int? = nil
        var lastAction = Date.distantPast
        var lastClock = Date()
        var lastMetrics = Date.distantPast
        // What the dial shows (FW_EXTEND_INFO byMMDockMenuIndex, `11 14` byte 6).
        var dockMenu: UInt8?
        var lastSent: MetricsSample?
        var lastSentWrite = Date.distantPast
        if cfg.monitorMode { KeyRate.start(log: log) }
        var lastReply = Date()
        var lastDialFix = Date.distantPast
        var lastBrightnessRead = Date.distantPast
        var wasOnBrightnessMenu = false
        var lastDialBrightness: Int?
        // Modules attached and their sides, as last published for the app.
        var attached: LedLayout.Arrangement?
        // D keys showing the cover of the track Spotify plays.
        var lastNowPlayingPoll = Date.distantPast
        var playing: NowPlaying.Track?
        var playingSince = Date()
        var coverOnKey: [Int: String] = [:]   // profile * 10 + key → track id
        var nowPlayingError: Int?

        log("listening — \(cfg.buttons(for: profile).enumerated().map { "D\($0.offset + 1): \($0.element.name ?? $0.element.action.type.rawValue)" }.joined(separator: ", "))")

        func configDate() -> Date? {
            (try? FileManager.default.attributesOfItem(atPath: Config.file.path))?[.modificationDate] as? Date
        }
        var configStamp = configDate()
        var lastConfigCheck = Date()

        // One pass of the session; false once the keyboard is gone. Each pass
        // drains its own autorelease pool (see `listen`): the front-app
        // query, the marker and config stat calls all autorelease objects.
        func tick() -> Bool {
            let now = Date()

            // A picture upload owns the channel: stay quiet until it is done.
            if FlashBusy.active {
                lastReply = now
                Thread.sleep(forTimeInterval: 0.3)
                return true
            }

            // A failed write means the device is gone (unplugged, or the
            // USB port reset): drop the session and reconnect.
            do {
                try kb.transport.write(Proto.keepalive)

                // Follow the dial's Profile menu.
                if now.timeIntervalSince(lastProfileQuery) >= 0.25 {
                    lastProfileQuery = now
                    try kb.transport.write(Proto.packet([0x11, 0x00]))
                }
            } catch {
                return false
            }

            // Profiles linked to apps.
            if now.timeIntervalSince(lastFrontCheck) >= 0.5 {
                lastFrontCheck = now
                if let target = switcher.update(frontApp: AutoSwitcher.frontmostBundleID, current: profile, config: cfg),
                   let i = cfg.profileIndex(target) {
                    ProfileSwitch.activate(cfg.profiles[i], keyboard: kb,
                                           night: NightMode.active, digitalClock: isDigitalClock)
                    profile = target
                    neutralise(target)
                    log("profile \(target) « \(cfg.profiles[i].name) » (front app)")
                }
            }

            // A profile key was pressed (D1–D4 or the DisplayPad).
            if let request = ProfileRequest.take(),
               let target = ProfileRequest.resolve(request, current: profile, config: cfg),
               let i = cfg.profileIndex(target), target != profile {
                ProfileSwitch.activate(cfg.profiles[i], keyboard: kb,
                                       night: NightMode.active, digitalClock: isDigitalClock)
                profile = target
                neutralise(target)
                log("profile \(target) « \(cfg.profiles[i].name) » (profile key)")
            }

            // The keyboard did not answer at connection: set profiles up now.
            if !profilesPrepared, now.timeIntervalSince(lastPrepareTry) >= 10 {
                lastPrepareTry = now
                profilesPrepared = ProfileSwitch.prepareProfiles(cfg, keyboard: kb, report: log)
                lastReply = Date()   // a ~20 s set-up is not a silent keyboard
            }

            // Pick up button changes made in the app without a restart.
            if now.timeIntervalSince(lastConfigCheck) >= 1 {
                lastConfigCheck = now
                // Night mode: the built-in "Off" lighting slot, then back to the
                // profile's own slot. A slot switch only; nothing is saved.
                let night = NightMode.active
                // A plain profile change (not a night/morning transition) with
                // a built-in effect: the switch above already put the
                // profile's effect on. Switching the slot again here made the
                // LEDs blink a second time.
                // Mac-rendered profiles too: the app's LED player switches to
                // slot 6 itself, and switching it here (3 tries of ~1.5 s)
                // pulled the keyboard back when the dial had moved on.
                if !night, nightApplied == nil, !darkened {
                    nightApplied = false
                }
                // Morning: the screens back on, retried until the keyboard
                // takes it (nightApplied may have gone nil during the night on
                // a profile change, which skipped this before).
                if !night, darkened, nightApplied != nil, nightApplied == false {
                    if kb.setDisplayBytes(Proto.displayBrightnessBytes(for: cfg)) {
                        darkened = false
                    } else {
                        log("night mode: screens still off, trying again")
                    }
                }
                if night != nightApplied {
                    let own = cfg.profileIndex(profile).map { ProfileSwitch.slot(for: cfg.profiles[$0]) } ?? 0
                    // At night the screens go dark, then the Off slot; in the
                    // morning the screens come back, then the profile's slot.
                    let slot = night ? FirmwareLighting.Effect.off.slot : own
                    if night {
                        if !kb.setDisplays(off: true) { log("night mode: the keyboard did not switch its screens off") }
                        darkened = true
                    } else if darkened || nightApplied != nil {
                        if kb.setDisplayBytes(Proto.displayBrightnessBytes(for: cfg)) {
                            darkened = false
                        } else {
                            log("night mode: the keyboard did not switch its screens back on")
                        }
                    }
                    let reported = kb.switchLighting(profile: UInt8(profile), slot: slot)
                    if reported != slot { log("night mode: the keyboard reports lighting slot \(reported.map(String.init) ?? "?"), not \(slot)") }
                    if !night { displaysFixes = 0 }
                    if nightApplied != nil || night { log(night ? "night mode: lights off" : "night mode: lights back on") }
                    nightApplied = night
                }
                let stamp = configDate()
                if stamp != configStamp {
                    configStamp = stamp
                    let before = ProfileSwitch.dockProfiles(for: cfg)
                    let beforeDisplays = Proto.displayBrightnessBytes(for: cfg)
                    let beforeMonitor = cfg.monitorMode
                    cfg = Config.load()
                    log("config reloaded")
                    // A profile added or removed in the app.
                    if ProfileSwitch.dockProfiles(for: cfg) != before {
                        profilesPrepared = ProfileSwitch.prepareProfiles(cfg, keyboard: kb, report: log)
                        lastReply = Date()
                    }
                    let wantedDisplays = Proto.displayBrightnessBytes(for: cfg)
                    if !NightMode.active && !darkened && wantedDisplays != beforeDisplays {
                        if !kb.setDisplayBytes(wantedDisplays) {
                            log("displays: the keyboard did not take the screen brightness change")
                        }
                    }
                    if cfg.monitorMode != beforeMonitor {
                        if cfg.monitorMode { KeyRate.start(log: log) } else { KeyRate.stop() }
                    }
                }
            }

            // Drain everything the keyboard has to say, key presses that
            // came in while a command waited for its reply first.
            while let packet = kb.takeHeldEvent() ?? kb.transport.read(timeout: 0.05) {
                if verbose {
                    stderr("rx \(packet.prefix(16).map { String(format: "%02x", $0) }.joined(separator: " "))")
                }
                if packet[0] == 0x11 && packet.count > 1 && (packet[1] == 0x14 || packet[1] == 0x00) { lastReply = now }
                if packet[0] == 0x11, packet.count > 6, packet[1] == 0x14, packet[3] == 0x00 { dockMenu = packet[6] }
                // A numpad or dock plugged, unplugged or moved to the other
                // side: tell the app, which draws the board as it is.
                if packet[0] == 0x11, packet.count > 20, packet[1] == 0x14, packet[3] == 0x00,
                   let a = DeviceState(raw: packet).arrangement, a != attached {
                    attached = a
                    AttachedFile.write(a)
                    func side(_ on: Bool, _ left: Bool) -> String { on ? (left ? "left" : "right") : "unplugged" }
                    log("modules: numpad \(side(a.numpadAttached, a.numpadLeft)), dock \(side(a.dockAttached, a.dockLeft))")
                }
                // Only in an actual night: at start, `nightApplied` is also
                // true for a keyboard left dark by an ended night, so that the
                // next check runs the morning steps.
                if nightApplied == true, packet.count >= 33, packet[0] == 0x11, packet[1] == 0x14,
                   Proto.displayBytes(packet) != Proto.displaysOff, displaysFixes < 3, NightMode.active {
                    displaysFixes += 1
                    log("night mode: the keyboard's screens are on — dark again")
                    nightApplied = nil   // the night steps again, at the next check
                }
                // The dial falls back to the picture (the Mountain logo) after
                // a power-up or its own screensaver. When the screensaver is off
                // and the chosen mode is not the picture, put it back, at most
                // every 10 s. Other modes picked on the dial itself are left alone.
                if packet[0] == 0x11, packet.count > 10, packet[1] == 0x14, !NightMode.active,
                   (packet[10] & Proto.screensaverBit) == 0,
                   DeviceState(raw: packet).mainMode == .image,
                   now.timeIntervalSince(lastDialFix) >= 10 {
                    let wanted = cfg.profileIndex(profile).flatMap { cfg.profiles[$0].dialMode } ?? cfg.mainDisplayMode
                    if let mode = Proto.MainMode(rawValue: wanted), mode != .image {
                        lastDialFix = now
                        kb.setMainMode(mode, digitalClock: isDigitalClock)
                        log("dial: back to \(mode.rawValue) (the keyboard showed the picture)")
                    }
                }
                if packet[0] == 0x11 && packet.count > 10 && packet[1] == 0x00, (1...5).contains(packet[10]) {
                    let p = Int(packet[10])
                    if p != profile {
                        profile = p
                        lastDialBrightness = nil
                        log("profile \(p) active (from the keyboard)")
                        neutralise(p)
                        if !NightMode.active {
                            // Byte 11 is the active lighting slot. When it is
                            // already the profile's (the app switched and sent the
                            // effect), sending it again only makes the LEDs blink.
                            let reportedSlot = packet.count > 11 ? packet[11] : 0xFF
                            let wantedSlot = cfg.profileIndex(p).map { ProfileSwitch.slot(for: cfg.profiles[$0]) }
                            if let i = cfg.profileIndex(p), let raw = cfg.profiles[i].dialMode,
                               let mode = Proto.MainMode(rawValue: raw) {
                                kb.setMainMode(mode, digitalClock: isDigitalClock)
                            }
                            if reportedSlot != wantedSlot { relight(p) }
                        }
                    }
                }
                guard packet[0] == 0x01 else { continue }
                let pressed = DeviceState.pressedButton(in: packet)
                if let p = pressed, p != lastButton, now.timeIntervalSince(lastAction) >= 0.8 {
                    lastAction = now
                    let btn = cfg.buttons(for: profile)[p]
                    if let i = cfg.profileIndex(profile), cfg.profiles[i].dKeysOff == true {
                        log("D\(p + 1) pressed — ignored (D1–D4 off on this profile)")
                    } else {
                        log("D\(p + 1) pressed — \(btn.name ?? btn.action.type.rawValue): \(btn.action.value)")
                        ActionRunner.run(btn.action)
                    }
                }
                lastButton = pressed
            }

            // The keyboard answers the keep-alive every second; silence for
            // 6 s means the handle is stale (e.g. replugged on another port).
            if now.timeIntervalSince(lastReply) > 6 { return false }

            if cfg.monitorMode, now.timeIntervalSince(lastMetrics) >= 0.5 {
                lastMetrics = now
                let m = Metrics.latest()
                // As Base Camp: only the value the dial shows (CPU 0x61, GPU
                // 0x62, disk 0x63, network 0x64, RAM 0x65, APM 0x71); all of
                // them while the menu is not known yet.
                let values: [(menu: UInt8, index: UInt8, value: () -> Int)] = [
                    (0x61, 0, { Int(m.cpu) }), (0x62, 1, { Int(m.gpu) }), (0x63, 2, { Int(m.disk) }),
                    (0x64, 3, { Int(m.networkMBs) }), (0x65, 4, { Int(m.ram) }), (0x71, 5, { KeyRate.perMinute }),
                ]
                for v in values where dockMenu == nil ? v.index < 5 : dockMenu == v.menu {
                    kb.sendMetric(index: v.index, value: v.value())
                }
                // The app previews these, not values of its own sampling.
                var sent = m
                sent.apm = KeyRate.perMinute
                if sent != lastSent || now.timeIntervalSince(lastSentWrite) >= 10 {
                    SentSample.publish(sent)
                    lastSent = sent
                    lastSentWrite = now
                }
                // As Base Camp: the volume only while the dial is on its
                // Volume menu (0x41).
                if dockMenu == Proto.volumeMenu, let v = m.volumeLevel { kb.sendVolume(v) }
            }

            // The dial's Brightness menu changes the active effect's brightness
            // in the keyboard itself. As Base Camp (ChangeEverestBrightness):
            // read it back and keep it in the profile, or the next effect
            // write or relight would put the old value back. Every second
            // while on that menu, and once on leaving it.
            DialVolume.setActive(dockMenu == Proto.volumeMenu && !NightMode.active)
            let onBrightness = dockMenu == Proto.brightnessMenu
            if (onBrightness && now.timeIntervalSince(lastBrightnessRead) >= 1) || (wasOnBrightnessMenu && !onBrightness),
               !NightMode.active, let i = cfg.profileIndex(profile),
               let lighting = cfg.profiles[i].lighting, lighting.source == .firmware,
               lighting.firmware.effect != .off {
                lastBrightnessRead = now
                let read = kb.effectLightness(profile: UInt8(profile), slot: lighting.firmware.effect.slot)
                // Kept once it holds still for a read (about 1 s): one
                // config write per setting, not one per notch. The keyboard
                // keeps the level itself (firmware 57.24.20), as with Base
                // Camp, which only updates its own copy.
                let settled = read != nil && (read == lastDialBrightness || !onBrightness)
                lastDialBrightness = read
                if settled, let v = read, v != Int(lighting.firmware.brightness.rounded()) {
                    // Saved into a fresh copy of the file, not this one
                    // (reloaded once a second): saving this copy would undo
                    // an edit the app made since. The usual reload then picks
                    // the file up, with its own steps for whatever changed.
                    var fresh = Config.load()
                    if let j = fresh.profileIndex(profile), fresh.profiles[j].lighting?.source == .firmware,
                       var fw = fresh.profiles[j].lighting?.firmware {
                        fw.brightness = Double(v)
                        fresh.profiles[j].lighting?.firmware = fw
                        fresh.save()
                        cfg.profiles[i].lighting?.firmware.brightness = Double(v)
                        log("profile \(profile): lighting brightness \(v) % (set on the dial)")
                    }
                }
            }
            wasOnBrightnessMenu = onBrightness

            // As Base Camp's Spotify "Display on key" option: the key's
            // picture follows the track (cover, title, artist…). It is
            // written to the key's flash, so only once the track has played
            // 4 s (skipping through tracks writes nothing), once per track,
            // style and key, and only on the active profile (another
            // profile's keys follow when it becomes active).
            // A key that stopped following Spotify (option off, another
            // picture chosen) has to be sent the track again when it follows
            // it once more, even during the same track.
            coverOnKey = coverOnKey.filter { slot, _ in
                cfg.profileIndex(slot / 10).map { i in
                    let k = slot % 10
                    return k < cfg.profiles[i].buttons.count && cfg.profiles[i].buttons[k].nowPlaying == true
                } ?? false
            }
            if !NightMode.active, cfg.profiles.contains(where: { $0.buttons.contains { $0.nowPlaying == true } }) {
                if now.timeIntervalSince(lastNowPlayingPoll) >= 3 {
                    lastNowPlayingPoll = now
                    let (track, error) = NowPlaying.current()
                    if error != nowPlayingError {
                        nowPlayingError = error
                        if error == NowPlaying.notPermitted {
                            log("now playing: Everest may not ask Spotify (System Settings › Privacy & Security › Automation)")
                        } else if let error {
                            log("now playing: Spotify did not answer (error \(error))")
                        }
                    }
                    if error == nil, track != playing {
                        playing = track
                        playingSince = now
                    }
                }
                let keys: [(index: Int, style: NowPlaying.Style)] = cfg.profileIndex(profile).map { i in
                    cfg.profiles[i].buttons.enumerated().compactMap { k, b in
                        k < 4 && b.nowPlaying == true ? (k, b.nowPlayingStyle ?? .cover) : nil
                    }
                } ?? []
                // With or without its cover: a title shown after a failed
                // download is replaced once a later try gets the cover.
                func shown(_ track: NowPlaying.Track, _ style: NowPlaying.Style) -> String {
                    let withCover = style.usesCover && NowPlaying.coverTrack == track.id
                    return "\(track.id)|\(style.rawValue)|\(withCover ? 1 : 0)"
                }
                if let track = playing, now.timeIntervalSince(playingSince) >= 4 {
                    let pending = keys.filter { coverOnKey[profile * 10 + $0.index] != shown(track, $0.style) }
                    if !pending.isEmpty, pending.contains(where: { $0.style.usesCover }), !NowPlaying.coverSettled(track) {
                        NowPlaying.fetchCover(track, log: log)
                    } else if !pending.isEmpty {
                        let cover = NowPlaying.cover(of: track)
                        for key in pending {
                            // Not tried again for this track if it fails: the
                            // next track (or a reconnect) has another go.
                            coverOnKey[profile * 10 + key.index] = shown(track, key.style)
                            guard let image = NowPlaying.render(key.style, track: track, cover: cover),
                                  let bytes = try? ImageTools.rgb565(image: image, width: Keyboard.iconW, height: Keyboard.iconH) else {
                                log("D\(key.index + 1): track picture not drawn")
                                continue
                            }
                            NowPlaying.savePreview(image, style: key.style)
                            do {
                                try kb.uploadIcon(button: key.index, image: bytes, slot: profile)
                                log("D\(key.index + 1): \(key.style.rawValue) of the track Spotify plays")
                            } catch {
                                log("D\(key.index + 1): track picture not sent — \(error.localizedDescription)")
                            }
                        }
                        lastReply = Date()
                    }
                }
            }

            if now.timeIntervalSince(lastClock) >= 60 {
                lastClock = now
                kb.setTime(style: cfg.clockStyle == "digital" ? 0x01 : 0x00,
                           twelveHour: cfg.clockFormat == "12h")
            }

            Thread.sleep(forTimeInterval: 0.15)
            return true
        }
        while autoreleasepool(invoking: tick) {}
        DialVolume.setActive(false)
    }

    /// `everest sniff [seconds]` — raw packet dump, for reverse engineering
    /// and debugging.
    static func sniff(_ args: [String]) {
        let seconds = args.first.flatMap(Double.init) ?? 10
        let kb: Keyboard
        do { kb = try Keyboard(allowUnsupported: true) } catch { fail("Error: \(error)") }
        defer { kb.close() }
        stderr("Sniffing vendor packets for \(Int(seconds))s — press numpad buttons, turn the dial…")
        let deadline = Date().addingTimeInterval(seconds)
        var last = Date.distantPast
        while Date() < deadline {
            if Date().timeIntervalSince(last) > 1.0 {
                try? kb.transport.write(Proto.keepalive)
                last = Date()
            }
            if let p = kb.transport.read(timeout: 0.1) {
                let hex = p.map { String(format: "%02x", $0) }.joined(separator: " ")
                print("[\(String(format: "%8.3f", Date().timeIntervalSince1970))] \(hex)")
            }
        }
    }
}
