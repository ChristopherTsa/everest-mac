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

/// Thread-safe daemon logger: writes to `stderr` for CLI `everest listen`,
/// or appends to `~/.config/everest-mac/daemon.log` (rotating at 512 KB)
/// when running in-process inside `Everest.app`.
final class DaemonLog {
    static let maxBytes = 512_000
    static var fileURL: URL { Config.directory.appendingPathComponent("daemon.log") }
    static var previousURL: URL { Config.directory.appendingPathComponent("daemon.log.1") }

    private let lock = NSLock()
    private let toFile: Bool
    private let targetURL: URL
    private let rotatedURL: URL
    private let maxBytes: Int
    private var handle: FileHandle?
    private let formatter: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "yyyy-MM-dd HH:mm:ss"
        return f
    }()

    init(toFile: Bool, fileURL: URL? = nil, previousURL: URL? = nil, maxBytes: Int = DaemonLog.maxBytes) {
        self.toFile = toFile
        self.targetURL = fileURL ?? Self.fileURL
        self.rotatedURL = previousURL ?? Self.previousURL
        self.maxBytes = maxBytes
        if toFile { openFile(rotateIfNeeded: true) }
    }

    private func openFile(rotateIfNeeded: Bool) {
        try? FileManager.default.createDirectory(at: targetURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        let url = targetURL
        if rotateIfNeeded,
           let size = (try? FileManager.default.attributesOfItem(atPath: url.path))?[.size] as? Int,
           size > maxBytes {
            try? FileManager.default.removeItem(at: rotatedURL)
            try? FileManager.default.moveItem(at: url, to: rotatedURL)
        }
        if !FileManager.default.fileExists(atPath: url.path) {
            FileManager.default.createFile(atPath: url.path, contents: nil)
        }
        handle = try? FileHandle(forWritingTo: url)
        _ = try? handle?.seekToEnd()
    }

    func write(_ message: String) {
        lock.lock()
        defer { lock.unlock() }
        let line = "\(formatter.string(from: Date())) \(message)\n"
        if !toFile {
            FileHandle.standardError.write(Data(line.utf8))
            return
        }
        if handle == nil { openFile(rotateIfNeeded: false) }
        handle?.write(Data(line.utf8))
    }

    func close() {
        lock.lock()
        try? handle?.close()
        handle = nil
        lock.unlock()
    }

    deinit { close() }
}

/// Single-owner controller for the keyboard vendor HID channel,
/// night-screen watcher, and dial-volume tap.
///
/// Runs in-process inside `Everest.app` (one process, one open `Keyboard`
/// handle on one dedicated thread whose `CFRunLoop` owns IOKit's input
/// callbacks) and is also the engine behind standalone `everest listen`.
final class DaemonController {
    static let shared = DaemonController()

    struct Hooks {
        var onState: ((KeyboardState) -> Void)?
        var onProfile: ((Int) -> Void)?
        var onMetrics: ((MetricsSample) -> Void)?
    }

    struct SessionContext {
        let keyboard: Keyboard
        var profile: Int
        var snapshot: KeyboardState
    }

    private enum Command {
        case session(work: (inout SessionContext) -> Void, onUnavailable: (() -> Void)?)
        case refresh(done: (() -> Void)?)
        case recover(done: (Bool) -> Void)
    }

    private let stateLock = NSLock()
    private var _running = false
    private var generation: UInt64 = 0
    private var hooks = Hooks()
    private var logger: DaemonLog?
    private var monitorModeActive = false
    private var finishedSem: DispatchSemaphore?

    // Command queue drained exclusively on the keyboard worker thread.
    private let cmdLock = NSLock()
    private var pendingCommands: [Command] = []
    private var configDirty = false
    private var retryNow = false

    // Active session tracking for clean sleep handoff.
    private let sessionLock = NSLock()
    private var inSession = false
    private var sleepWaiter: DispatchSemaphore?

    // In-process Mac-rendered RGB effect state (streamed on the single open kb).
    private let ledLock = NSLock()
    private var macEffect: LedEffect?
    private var macEffectStart = Date()
    private var lastLedFrame: LedRenderer.Frame = (
        [RGB](repeating: .black, count: LedLayout.mainLedCount),
        [RGB](repeating: .black, count: LedLayout.sideLedCount)
    )

    var isRunning: Bool { stateLock.withLock { _running } }

    func ledSnapshot() -> LedRenderer.Frame {
        ledLock.withLock { lastLedFrame }
    }

    var hasMacEffect: Bool {
        ledLock.withLock { macEffect != nil }
    }

    func setMacEffect(_ effect: LedEffect?) {
        ledLock.withLock {
            let wasNil = macEffect == nil
            macEffect = effect
            if effect != nil && wasNil { macEffectStart = Date() }
        }
    }

    func updateMacEffect(_ effect: LedEffect) {
        ledLock.withLock {
            if macEffect != nil { macEffect = effect }
        }
    }

    private func currentMacEffect() -> (effect: LedEffect, started: Date)? {
        ledLock.withLock {
            guard let eff = macEffect else { return nil }
            return (eff, macEffectStart)
        }
    }

    private func storeLedFrame(_ frame: LedRenderer.Frame) {
        ledLock.withLock { lastLedFrame = frame }
    }

    func notifyConfigChanged() {
        cmdLock.withLock { configDirty = true }
    }

    /// Execute `work` synchronously on the worker thread using the single open
    /// `Keyboard` handle. Calls `onUnavailable` if the keyboard is currently
    /// absent, sleeping, unreadable, or the daemon is stopped.
    func perform(_ work: @escaping (inout SessionContext) -> Void, onUnavailable: (() -> Void)? = nil) {
        guard isRunning else {
            onUnavailable?()
            return
        }
        cmdLock.withLock {
            pendingCommands.append(.session(work: work, onUnavailable: onUnavailable))
        }
    }

    /// Re-read state and board settings on the open handle, or wake the
    /// reconnect loop immediately if currently disconnected/unreadable.
    func requestRefresh(completion: (() -> Void)? = nil) {
        guard isRunning else {
            completion?()
            return
        }
        cmdLock.withLock {
            retryNow = true
            pendingCommands.append(.refresh(done: completion))
        }
    }

    /// Run `Keyboard.recover()` on the worker thread (works even when the
    /// keyboard is currently unreadable).
    func requestRecover(completion: @escaping (Bool) -> Void) {
        guard isRunning else {
            completion(false)
            return
        }
        cmdLock.withLock {
            retryNow = true
            pendingCommands.append(.recover(done: completion))
        }
    }

    /// Restart Accessibility-gated event taps in-process once macOS grants the
    /// permission, without dropping the active keyboard HID session.
    func restartAccessibilityTaps() {
        guard isRunning else { return }
        let (logFn, monitor) = stateLock.withLock { (logClosure(), monitorModeActive) }
        DialVolume.stop()
        DialVolume.start(log: logFn)
        if monitor {
            KeyRate.stop()
            KeyRate.start(log: logFn)
        }
    }

    private func logClosure() -> (String) -> Void {
        let current = logger
        return { msg in current?.write(msg) }
    }

    private func log(_ message: String) {
        let current = stateLock.withLock { logger }
        current?.write(message)
    }

    private func takeLock() -> Int32? {
        try? FileManager.default.createDirectory(at: Config.directory, withIntermediateDirectories: true)
        let fd = open(Config.directory.appendingPathComponent("listen.lock").path, O_CREAT | O_RDWR, 0o600)
        guard fd >= 0 else { return nil }
        if flock(fd, LOCK_EX | LOCK_NB) == 0 {
            return fd
        }
        close(fd)
        return nil
    }

    /// Start the daemon in-process on dedicated worker threads. Returns false
    /// if another process already holds `listen.lock`.
    @discardableResult
    func start(logToFile: Bool, verbose: Bool = false,
               promptAccessibility: Bool = false, hooks: Hooks = Hooks()) -> Bool {
        // If a previous in-process stop is still winding down, wait briefly so
        // its worker releases listen.lock cleanly before we re-acquire it.
        let priorSem: DispatchSemaphore? = stateLock.withLock {
            _running ? nil : finishedSem
        }
        if let priorSem {
            _ = priorSem.wait(timeout: .now() + 0.5)
        }

        let started: (gen: UInt64, fd: Int32, daemonLog: DaemonLog, logFn: (String) -> Void, done: DispatchSemaphore)? = stateLock.withLock {
            if _running {
                self.hooks = hooks
                return nil
            }
            guard let fd = takeLock() else { return nil }
            let daemonLog = DaemonLog(toFile: logToFile)
            self.logger = daemonLog
            self.hooks = hooks
            _running = true
            generation &+= 1
            let done = DispatchSemaphore(value: 0)
            self.finishedSem = done
            return (generation, fd, daemonLog, { daemonLog.write($0) }, done)
        }
        guard let info = started else { return isRunning }

        let gen = info.gen
        let logFn = info.logFn

        if !ActionRunner.accessibilityGranted(prompt: promptAccessibility) {
            logFn("""
            warning: Accessibility permission is not granted to this program.
            Key presses and typed text will be silently dropped by macOS.
            Open System Settings > Privacy & Security > Accessibility and add
            Everest (remove a stale entry first), then restart the daemon.
            """)
        }

        // A night begun before a restart is over.
        if NightMode.endIfStale() { logFn("night mode from before the restart: ended") }

        NightScreens.start(log: logFn)
        DialVolume.start(log: logFn)

        PowerMonitor.shared.start(log: logFn) { [weak self] in
            guard let self else { return }
            let sem: DispatchSemaphore? = self.sessionLock.withLock {
                guard self.inSession else { return nil }
                let s = DispatchSemaphore(value: 0)
                self.sleepWaiter = s
                return s
            }
            _ = sem?.wait(timeout: .now() + 0.6)
            self.sessionLock.withLock { self.sleepWaiter = nil }
        }

        let thread = Thread { [weak self] in
            defer {
                self?.finishWorker(gen: gen, fd: info.fd, daemonLog: info.daemonLog)
                info.done.signal()
            }
            self?.keyboardLoop(gen: gen, verbose: verbose)
        }
        thread.name = "everest.keyboard"
        thread.start()
        return true
    }

    func stop(wait: Bool = false) {
        let sem: DispatchSemaphore? = stateLock.withLock {
            guard _running else { return nil }
            _running = false
            generation &+= 1
            return finishedSem
        }
        setMacEffect(nil)
        PowerMonitor.shared.clearSleepHook()
        NightScreens.stop()
        DialVolume.stop()
        KeyRate.stop()
        failPendingCommands()
        if wait, let sem {
            _ = sem.wait(timeout: .now() + 2.5)
        }
    }

    private func finishWorker(gen: UInt64, fd: Int32, daemonLog: DaemonLog) {
        failPendingCommands()
        KeyRate.stop()
        DialVolume.setActive(false)
        flock(fd, LOCK_UN)
        close(fd)
        daemonLog.close()
        stateLock.withLock {
            if generation == gen {
                _running = false
                finishedSem = nil
                logger = nil
            }
        }
    }

    private func isActive(_ gen: UInt64) -> Bool {
        stateLock.withLock { _running && generation == gen }
    }

    private func takeCommands() -> [Command] {
        cmdLock.withLock {
            let list = pendingCommands
            pendingCommands.removeAll()
            return list
        }
    }

    private func hasCommands() -> Bool {
        cmdLock.withLock { !pendingCommands.isEmpty || retryNow }
    }

    private func takeRetryNow() -> Bool {
        cmdLock.withLock {
            let v = retryNow
            retryNow = false
            return v
        }
    }

    private func takeConfigDirty() -> Bool {
        cmdLock.withLock {
            let v = configDirty
            configDirty = false
            return v
        }
    }

    private func failPendingCommands() {
        for cmd in takeCommands() {
            switch cmd {
            case .session(_, let onUnavailable): onUnavailable?()
            case .refresh(let done): done?()
            case .recover(let done): done(false)
            }
        }
    }

    private func keyboardLoop(gen: UInt64, verbose: Bool) {
        var waiting: String?
        // Settle once on fresh startup (e.g. launched by Hammerspoon right
        // after USB plug) and again after any unplug/replug, because the
        // Everest Max MCU needs ~4–6 s after USB attach before answering.
        var needsSettle = true
        var unreadableCount = 0
        var unreadableBackoff: TimeInterval = 3
        var lastPublished: KeyboardState?

        func publish(_ state: KeyboardState) {
            if let prev = lastPublished {
                var a = prev; a.updatedAt = 0
                var b = state; b.updatedAt = 0
                if a == b { return }
            }
            lastPublished = state
            state.publish()
            let onState = stateLock.withLock { hooks.onState }
            onState?(state)
        }

        func publishSleeping() {
            if lastPublished?.status == .sleeping { return }
            var s = lastPublished ?? KeyboardState(status: .sleeping)
            s.status = .sleeping
            s.pid = getpid()
            s.updatedAt = Date().timeIntervalSince1970
            publish(s)
        }

        func drainIdleCommands() -> Bool {
            var shouldRetryNow = takeRetryNow()
            for cmd in takeCommands() {
                switch cmd {
                case .session(_, let onUnavailable):
                    onUnavailable?()
                case .refresh(let done):
                    unreadableCount = 0
                    unreadableBackoff = 3
                    waiting = nil
                    shouldRetryNow = true
                    done?()
                case .recover(let done):
                    let ok = KeyboardLock.withLock(timeout: 10) { () -> Bool in
                        guard let kb = try? Keyboard(allowUnsupported: true) else { return false }
                        defer { kb.close() }
                        kb.recover()
                        return true
                    } ?? false
                    unreadableCount = 0
                    unreadableBackoff = 3
                    waiting = nil
                    shouldRetryNow = true
                    done(ok)
                }
            }
            return shouldRetryNow
        }

        // Sleep in small slices so stop, sleep, unplug, or a refresh/recover
        // request wakes the loop promptly.
        func waitIdle(_ seconds: TimeInterval, interruptOnPresenceChange: Bool = false) -> Bool {
            let until = Date().addingTimeInterval(seconds)
            let initialPresent = Keyboard.isPresent
            while Date() < until && isActive(gen) {
                if drainIdleCommands() { return true }
                if PowerMonitor.shared.isPaused { return false }
                if interruptOnPresenceChange && Keyboard.isPresent != initialPresent { return false }
                Thread.sleep(forTimeInterval: min(0.15, max(0.02, until.timeIntervalSinceNow)))
            }
            return isActive(gen) && !PowerMonitor.shared.isPaused
        }

        while isActive(gen) { autoreleasepool {
            _ = drainIdleCommands()
            guard isActive(gen) else { return }

            if PowerMonitor.shared.isPaused {
                publishSleeping()
                unreadableCount = 0
                unreadableBackoff = 3
                Thread.sleep(forTimeInterval: 0.2)
                return
            }
            if FlashBusy.active {
                Thread.sleep(forTimeInterval: 0.3)
                return
            }
            guard Keyboard.isPresent else {
                let why = "keyboard not found — waiting for it"
                if waiting != why { log(why); waiting = why }
                publish(KeyboardState(status: .absent))
                needsSettle = true
                unreadableCount = 0
                unreadableBackoff = 3
                _ = waitIdle(1.0, interruptOnPresenceChange: true)
                return
            }
            // Give a freshly plugged keyboard time to initialise its MCU,
            // magnetic numpad, and media dock before opening the vendor channel.
            if needsSettle {
                needsSettle = false
                if !waitIdle(2.0, interruptOnPresenceChange: true) { return }
                if !Keyboard.isPresent || !isActive(gen) { return }
            }

            let kb: Keyboard
            do {
                kb = try Keyboard()
            } catch {
                switch error {
                case Keyboard.OpenError.unsupportedFirmware(let v):
                    let why = "keyboard left alone — \(error)"
                    if waiting != why { log(why); waiting = why }
                    publish(KeyboardState(status: .unsupported, firmware: String(format: "%x", v)))
                    _ = waitIdle(5.0, interruptOnPresenceChange: true)
                case Keyboard.OpenError.firmwareUnreadable:
                    unreadableCount += 1
                    // One quiet retry covers a keyboard still booting after
                    // USB attach without flashing the "firmware unreadable" screen.
                    if unreadableCount < 2 {
                        _ = waitIdle(2.0, interruptOnPresenceChange: true)
                        return
                    }
                    let why = "keyboard left alone — \(error)"
                    if waiting != why { log(why); waiting = why }
                    publish(KeyboardState(status: .unreadable))
                    _ = waitIdle(unreadableBackoff, interruptOnPresenceChange: true)
                    unreadableBackoff = min(10, unreadableBackoff + 2)
                default:
                    let why = "keyboard not found — waiting for it"
                    if waiting != why { log(why); waiting = why }
                    publish(KeyboardState(status: .absent))
                    _ = waitIdle(1.0, interruptOnPresenceChange: true)
                }
                return
            }
            waiting = nil
            unreadableCount = 0
            unreadableBackoff = 3
            log("keyboard connected")
            sessionLock.withLock { inSession = true }
            let pausedForSleep = runSession(kb, gen: gen, verbose: verbose, publish: publish)
            KeyRate.stop()
            stateLock.withLock { monitorModeActive = false }
            kb.close()
            sessionLock.withLock {
                inSession = false
                sleepWaiter?.signal()
                sleepWaiter = nil
            }
            guard isActive(gen) else { return }
            if pausedForSleep {
                log("keyboard paused for system sleep")
                publishSleeping()
            } else {
                log("keyboard connection lost — reconnecting")
                if !Keyboard.isPresent {
                    publish(KeyboardState(status: .absent))
                    needsSettle = true
                }
                _ = waitIdle(1.0, interruptOnPresenceChange: true)
            }
        } }
    }

    /// One connection's worth of work on the single open `Keyboard` handle;
    /// returns true when paused for system sleep, false when gone or stopped.
    private func runSession(_ kb: Keyboard, gen: UInt64, verbose: Bool, publish: (KeyboardState) -> Void) -> Bool {
        var cfg = Config.load()
        let connectedAt = Date()
        let logFn = stateLock.withLock { logClosure() }

        // The keyboard's own D1–D4 shortcuts would fire next to our actions.
        // Each neutralisation writes flash, so persist which profiles are
        // already neutralised and avoid rewriting flash on every reconnect.
        var neutralised = NeutralisedProfiles.all()
        func neutralise(_ profile: Int) {
            guard !cfg.keepFlashActions, !neutralised.contains(profile) else { return }
            if kb.neutraliseKeyActions() {
                neutralised.insert(profile)
                NeutralisedProfiles.mark(profile)
            }
        }

        func relight(_ profile: Int) {
            guard let i = cfg.profileIndex(profile),
                  ProfileSwitch.relight(cfg.profiles[i], keyboard: kb) else { return }
            log("profile \(profile): lighting re-sent")
        }

        var isDigitalClock: Bool { cfg.clockStyle == "digital" }

        // Read the keyboard's state and board settings once up front.
        let initialState = kb.state()
        let indLed = kb.getIndicatorLed()
        let gmOpts = kb.getGameMode()
        let gmStatus = kb.getGameModeStatus()
        let boardSettingsStamp = Date().timeIntervalSince1970

        var debouncer = ArrangementDebouncer(requiredCount: 3)
        if let initArr = initialState?.arrangement, let confirmed = debouncer.observe(initArr) {
            AttachedFile.write(confirmed)
            func side(_ on: Bool, _ left: Bool) -> String { on ? (left ? "left" : "right") : "unplugged" }
            log("modules: numpad \(side(confirmed.numpadAttached, confirmed.numpadLeft)), dock \(side(confirmed.dockAttached, confirmed.dockLeft))")
        }

        var currentSnapshot = KeyboardState(
            status: .connected,
            firmware: kb.firmwareVersion.map { String(format: "%x", $0) },
            layoutCode: kb.layoutCode,
            dialMode: initialState?.knownDialMenuName,
            arrangement: debouncer.published ?? cfg.lastArrangement,
            dialSettings: initialState?.dialSettings,
            indicatorLedsOn: indLed,
            gameModeOptions: gmOpts?.rawValue,
            gameModeActive: gmStatus,
            boardSettingsReadAt: boardSettingsStamp
        )
        publish(currentSnapshot)

        func notifyProfile(_ p: Int) {
            ActiveProfileFile.write(p)
            let onProfile = stateLock.withLock { hooks.onProfile }
            onProfile?(p)
        }

        var nightApplied: Bool? = false
        var profile = Int(kb.activeProfile ?? kb.currentProfile()) {
            didSet {
                notifyProfile(profile)
                nightApplied = nil
            }
        }
        notifyProfile(profile)

        var wasDarkRecovery = false
        if !NightMode.active {
            let own = cfg.profileIndex(profile).map { ProfileSwitch.slot(for: cfg.profiles[$0]) } ?? 0
            let off = FirmwareLighting.Effect.off.slot
            let currentSlot = kb.activeLightingSlot ?? kb.lightingSlot()
            if initialState.flatMap({ Proto.displayBytes($0.raw) }) == Proto.displaysOff
                || (own != off && currentSlot == off) {
                nightApplied = true
                wasDarkRecovery = true
            }
        }
        var displaysFixes = 0
        var darkened = NightMode.active
        let hadProfilesToSetUp = !ProfileSwitch.profilesNeedingSetUp(cfg, dockList: initialState?.dockProfiles ?? [], ready: ProfileSwitch.readyProfiles()).isEmpty
        var profilesPrepared = ProfileSwitch.prepareProfiles(cfg, keyboard: kb, initialState: initialState, report: logFn)
        if !profilesPrepared || hadProfilesToSetUp {
            if let actual = kb.knownProfile().map(Int.init), actual != profile {
                profile = actual
                if wasDarkRecovery && !NightMode.active { nightApplied = true }
            }
        }
        if !NightMode.active && nightApplied != true {
            let wantedDisplays = Proto.displayBrightnessBytes(for: cfg)
            let currentDisplays = initialState.flatMap { $0.raw.count >= 33 ? Array($0.raw[23...32]) : nil }
            if currentDisplays != wantedDisplays {
                _ = kb.setDisplayBytes(wantedDisplays)
            }
            let startMode = cfg.profileIndex(profile).flatMap { cfg.profiles[$0].dialMode } ?? cfg.mainDisplayMode
            if let mode = Proto.MainMode(rawValue: startMode) {
                let wantedNibble = mode.menuByte(digitalClock: isDigitalClock) & 0xF0
                let currentNibble = initialState.map { $0.modeByte & 0xF0 }
                if currentNibble != wantedNibble {
                    kb.setMainMode(mode, digitalClock: isDigitalClock)
                }
            }
        }
        var lastPrepareTry = Date()
        var lastKeepalive = Date()
        var lastProfileQuery = Date().addingTimeInterval(-0.5)
        var lastFrontCheck = Date.distantPast
        let switcher = AutoSwitcher()
        neutralise(profile)
        log("profile \(profile) active")

        var lastButton: Int? = nil
        var lastAction = Date.distantPast
        // Defer initial clock write briefly after connect (mirroring Base Camp's
        // post-plug grace period), then sync every 10 minutes.
        var pendingInitialClock = cfg.applyClockOnStart
        var lastClock = Date()
        var lastMetrics = Date.distantPast
        var dockMenu: UInt8? = initialState.flatMap { $0.raw.count > 6 ? $0.raw[6] : nil }
        var lastSent: MetricsSample?
        var lastSentWrite = Date.distantPast
        stateLock.withLock { monitorModeActive = cfg.monitorMode }
        if cfg.monitorMode { KeyRate.start(log: logFn) }
        var lastReply = Date()
        var lastDialFix = Date.distantPast
        var lastBrightnessRead = Date.distantPast
        var wasOnBrightnessMenu = false
        var lastDialBrightness: Int?
        var lastNowPlayingPoll = Date.distantPast
        var playing: NowPlaying.Track?
        var playingSince = Date()
        var coverOnKey: [Int: String] = [:]
        var nowPlayingError: Int?
        var exitedForSleep = false

        // Single-handle Mac LED frame streamer (replaces separate LedPlayer HID session).
        var frameStream: FrameStream?
        var lastFramePush = Date.distantPast
        var frameFailures = 0
        let frameInterval = 1.0 / 30.0

        log("listening — \(cfg.buttons(for: profile).enumerated().map { "D\($0.offset + 1): \($0.element.name ?? $0.element.action.type.rawValue)" }.joined(separator: ", "))")

        func configDate() -> Date? {
            (try? FileManager.default.attributesOfItem(atPath: Config.file.path))?[.modificationDate] as? Date
        }
        var configStamp = configDate()
        var lastConfigCheck = Date()

        func drainSessionCommands() {
            _ = takeRetryNow()
            let list = takeCommands()
            guard !list.isEmpty else { return }
            for cmd in list {
                switch cmd {
                case .session(let work, let onUnavailable):
                    // Reset custom stream when a GUI write takes over (it will
                    // re-prepare if a Mac effect is still active afterwards).
                    frameStream = nil
                    let acquired: Bool? = KeyboardLock.withLock(timeout: 30) { () -> Bool in
                        var ctx = SessionContext(keyboard: kb, profile: profile, snapshot: currentSnapshot)
                        work(&ctx)
                        if ctx.profile != profile {
                            profile = ctx.profile
                        }
                        if ctx.snapshot != currentSnapshot {
                            currentSnapshot = ctx.snapshot
                            currentSnapshot.updatedAt = Date().timeIntervalSince1970
                            publish(currentSnapshot)
                        }
                        return true
                    }
                    if acquired == nil {
                        onUnavailable?()
                    } else {
                        lastReply = Date()
                    }
                case .refresh(let done):
                    _ = KeyboardLock.withLock(timeout: 10) { () -> Bool in
                        if let st = kb.state() {
                            if let modeName = st.knownDialMenuName { currentSnapshot.dialMode = modeName }
                            if let ds = st.dialSettings { currentSnapshot.dialSettings = ds }
                            if let arr = st.arrangement, let confirmed = debouncer.observe(arr) {
                                AttachedFile.write(confirmed)
                                currentSnapshot.arrangement = confirmed
                            }
                        }
                        if let ind = kb.getIndicatorLed() { currentSnapshot.indicatorLedsOn = ind }
                        if let gm = kb.getGameMode() { currentSnapshot.gameModeOptions = gm.rawValue }
                        if let gms = kb.getGameModeStatus() { currentSnapshot.gameModeActive = gms }
                        currentSnapshot.boardSettingsReadAt = Date().timeIntervalSince1970
                        currentSnapshot.updatedAt = Date().timeIntervalSince1970
                        publish(currentSnapshot)
                        return true
                    }
                    lastReply = Date()
                    done?()
                case .recover(let done):
                    frameStream = nil
                    let ok = KeyboardLock.withLock(timeout: 10) { () -> Bool in
                        kb.recover()
                        return true
                    } ?? false
                    lastReply = Date()
                    done(ok)
                }
            }
        }

        func handlePacket(_ packet: [UInt8], now: Date) {
            if verbose {
                stderr("rx \(packet.prefix(16).map { String(format: "%02x", $0) }.joined(separator: " "))")
            }
            if packet[0] == 0x11 && packet.count > 1 && (packet[1] == 0x14 || packet[1] == 0x00) { lastReply = now }
            if packet[0] == 0x11, packet.count > 6, packet[1] == 0x14, packet[3] == 0x00 {
                dockMenu = packet[6]
                let st = DeviceState(raw: packet)
                var snapshotChanged = false
                if let modeName = st.knownDialMenuName, currentSnapshot.dialMode != modeName {
                    currentSnapshot.dialMode = modeName
                    snapshotChanged = true
                }
                if let ds = st.dialSettings, currentSnapshot.dialSettings != ds {
                    currentSnapshot.dialSettings = ds
                    snapshotChanged = true
                }
                if let a = st.arrangement, let confirmed = debouncer.observe(a) {
                    AttachedFile.write(confirmed)
                    currentSnapshot.arrangement = confirmed
                    snapshotChanged = true
                    func side(_ on: Bool, _ left: Bool) -> String { on ? (left ? "left" : "right") : "unplugged" }
                    log("modules: numpad \(side(confirmed.numpadAttached, confirmed.numpadLeft)), dock \(side(confirmed.dockAttached, confirmed.dockLeft))")
                }
                if snapshotChanged {
                    currentSnapshot.updatedAt = now.timeIntervalSince1970
                    publish(currentSnapshot)
                }
            }
            if nightApplied == true, packet.count >= 33, packet[0] == 0x11, packet[1] == 0x14,
               Proto.displayBytes(packet) != Proto.displaysOff, displaysFixes < 3, NightMode.active {
                displaysFixes += 1
                log("night mode: the keyboard's screens are on — dark again")
                nightApplied = nil
            }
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
                    let wasStreamingMac = hasMacEffect
                    setMacEffect(nil)
                    frameStream = nil
                    profile = p
                    lastDialBrightness = nil
                    log("profile \(p) active (from the keyboard)")
                    neutralise(p)
                    if !NightMode.active {
                        let reportedSlot = packet.count > 11 ? packet[11] : 0xFF
                        let wantedSlot = cfg.profileIndex(p).map { ProfileSwitch.slot(for: cfg.profiles[$0]) }
                        if let i = cfg.profileIndex(p), let raw = cfg.profiles[i].dialMode,
                           let mode = Proto.MainMode(rawValue: raw) {
                            kb.setMainMode(mode, digitalClock: isDigitalClock)
                        }
                        if wasStreamingMac || reportedSlot != wantedSlot { relight(p) }
                    }
                }
            }
            guard packet[0] == 0x01 else { return }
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

        func tick() -> Bool {
            guard isActive(gen) else { return false }
            if PowerMonitor.shared.isPaused {
                exitedForSleep = true
                return false
            }
            if !Keyboard.isPresent { return false }

            // Execute any queued in-process GUI commands immediately on the
            // single open handle.
            drainSessionCommands()
            guard isActive(gen) else { return false }
            if PowerMonitor.shared.isPaused {
                exitedForSleep = true
                return false
            }

            let now = Date()

            // An external CLI picture upload owns the channel: stay quiet.
            if FlashBusy.active {
                lastReply = now
                Thread.sleep(forTimeInterval: 0.3)
                return true
            }

            // One command at a time on the keyboard's single command buffer,
            // alternating `11 14` (1 Hz) and `11 00` (1 Hz, 0.5 s offset),
            // always waiting for the reply before releasing the channel lock.
            if now.timeIntervalSince(lastKeepalive) >= 1.0 {
                if let token = KeyboardLock.tryLock() {
                    defer { token.release() }
                    lastKeepalive = now
                    while let queued = kb.takeHeldEvent() ?? kb.transport.read(timeout: 0) {
                        handlePacket(queued, now: now)
                    }
                    do {
                        try kb.transport.write(Proto.keepalive)
                    } catch {
                        return false
                    }
                    if let r = kb.waitReply(0x14, timeout: 0.5) {
                        handlePacket(r, now: Date())
                    }
                } else {
                    lastReply = now
                }
            } else if now.timeIntervalSince(lastProfileQuery) >= 1.0,
                      now.timeIntervalSince(lastKeepalive) >= 0.45 {
                if let token = KeyboardLock.tryLock() {
                    defer { token.release() }
                    lastProfileQuery = now
                    while let queued = kb.takeHeldEvent() ?? kb.transport.read(timeout: 0) {
                        handlePacket(queued, now: now)
                    }
                    do {
                        try kb.transport.write(Proto.packet([0x11, 0x00]))
                    } catch {
                        return false
                    }
                    if let r = kb.waitReply(0x00, timeout: 0.5) {
                        handlePacket(r, now: Date())
                    }
                } else {
                    lastReply = now
                }
            }

            guard isActive(gen) else { return false }
            if PowerMonitor.shared.isPaused {
                exitedForSleep = true
                return false
            }

            // Profiles linked to apps.
            if now.timeIntervalSince(lastFrontCheck) >= 0.5 {
                lastFrontCheck = now
                if let target = switcher.update(frontApp: AutoSwitcher.frontmostBundleID, current: profile, config: cfg),
                   let i = cfg.profileIndex(target) {
                    setMacEffect(nil)
                    frameStream = nil
                    ProfileSwitch.activate(cfg.profiles[i], keyboard: kb,
                                           night: NightMode.active, digitalClock: isDigitalClock)
                    profile = target
                    neutralise(target)
                    log("profile \(target) « \(cfg.profiles[i].name) » (front app)")
                }
            }

            // A profile key was pressed (D1–D4, DisplayPad, or UI Test button).
            if let request = ProfileRequest.take(),
               let target = ProfileRequest.resolve(request, current: profile, config: cfg),
               let i = cfg.profileIndex(target), target != profile {
                setMacEffect(nil)
                frameStream = nil
                ProfileSwitch.activate(cfg.profiles[i], keyboard: kb,
                                       night: NightMode.active, digitalClock: isDigitalClock)
                profile = target
                neutralise(target)
                log("profile \(target) « \(cfg.profiles[i].name) » (profile key)")
            }

            // The keyboard did not answer at connection: set profiles up now.
            if !profilesPrepared, now.timeIntervalSince(lastPrepareTry) >= 10 {
                lastPrepareTry = now
                profilesPrepared = ProfileSwitch.prepareProfiles(cfg, keyboard: kb, report: logFn)
                lastReply = Date()
            }

            // Pick up config changes (immediately when notified by the GUI, or
            // once a second for external edits) and Night Mode transitions.
            let configWasDirty = takeConfigDirty()
            if configWasDirty || now.timeIntervalSince(lastConfigCheck) >= 1 {
                lastConfigCheck = now
                let night = NightMode.active
                if !night, nightApplied == nil, !darkened {
                    nightApplied = false
                }
                if !night, darkened, nightApplied != nil, nightApplied == false {
                    if kb.setDisplayBytes(Proto.displayBrightnessBytes(for: cfg)) {
                        darkened = false
                    } else {
                        log("night mode: screens still off, trying again")
                    }
                }
                if night != nightApplied {
                    frameStream = nil
                    let own = cfg.profileIndex(profile).map { ProfileSwitch.slot(for: cfg.profiles[$0]) } ?? 0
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
                if configWasDirty || stamp != configStamp {
                    configStamp = stamp
                    let before = ProfileSwitch.dockProfiles(for: cfg)
                    let beforeDisplays = Proto.displayBrightnessBytes(for: cfg)
                    let beforeMonitor = cfg.monitorMode
                    cfg = Config.load()
                    log("config reloaded")
                    if ProfileSwitch.dockProfiles(for: cfg) != before {
                        profilesPrepared = ProfileSwitch.prepareProfiles(cfg, keyboard: kb, report: logFn)
                        lastReply = Date()
                    }
                    let wantedDisplays = Proto.displayBrightnessBytes(for: cfg)
                    if !NightMode.active && !darkened && wantedDisplays != beforeDisplays {
                        if !kb.setDisplayBytes(wantedDisplays) {
                            log("displays: the keyboard did not take the screen brightness change")
                        }
                    }
                    if cfg.monitorMode != beforeMonitor {
                        stateLock.withLock { monitorModeActive = cfg.monitorMode }
                        if cfg.monitorMode { KeyRate.start(log: logFn) } else { KeyRate.stop() }
                    }
                }
            }

            // Stream Mac-rendered RGB frames on the exact same handle when active.
            var streamingMac = false
            if let active = currentMacEffect(), !NightMode.active, !FlashBusy.active {
                streamingMac = true
                if frameStream == nil {
                    let s = FrameStream(keyboard: kb)
                    KeyboardLock.withLock(timeout: 5) {
                        s.prepare()
                        if let p = s.profile, Slot6Frame.needsSave(profile: Int(p), effect: active.effect) {
                            s.push(LedRenderer.render(active.effect, time: 0))
                            kb.send(FirmwareLighting.saveFlash(slot: 6), wait: 1.3)
                            Slot6Frame.saved(profile: Int(p), effect: active.effect)
                        }
                    }
                    frameStream = s
                    frameFailures = 0
                    lastReply = Date()
                }
                if let s = frameStream, Date().timeIntervalSince(lastFramePush) >= frameInterval {
                    let frameNow = Date()
                    lastFramePush = frameNow
                    let frame = LedRenderer.render(active.effect, time: frameNow.timeIntervalSince(active.started))
                    storeLedFrame(frame)
                    if let ok = KeyboardLock.withLock(timeout: 0.25, { s.push(frame) }) {
                        frameFailures = ok ? 0 : frameFailures + 1
                        if frameFailures >= 5 { return false }
                    }
                }
            } else if frameStream != nil {
                frameStream = nil
                frameFailures = 0
            }

            // Passively drain any incoming events (D1–D4 `0x01` reports arrive
            // asynchronously on interrupt IN without sending any query).
            let idleReadTimeout: TimeInterval = streamingMac ? 0.01 : 0.05
            var drained = false
            while let packet = kb.takeHeldEvent() ?? kb.transport.read(timeout: drained ? 0.005 : idleReadTimeout) {
                drained = true
                handlePacket(packet, now: Date())
                if hasCommands() { break }
            }

            // The keyboard answers the 1 Hz keep-alive; silence for 6 s while
            // awake and unlocked means the handle is stale.
            if now.timeIntervalSince(lastReply) > 6 { return false }

            if cfg.monitorMode, now.timeIntervalSince(lastMetrics) >= 1.0 {
                lastMetrics = now
                let m = Metrics.latest()
                if let menu = dockMenu {
                    let values: [(menu: UInt8, index: UInt8, value: () -> Int)] = [
                        (0x61, 0, { Int(m.cpu) }), (0x62, 1, { Int(m.gpu) }), (0x63, 2, { Int(m.disk) }),
                        (0x64, 3, { Int(m.networkMBs) }), (0x65, 4, { Int(m.ram) }), (0x71, 5, { KeyRate.perMinute }),
                    ]
                    for v in values where menu == v.menu {
                        kb.sendMetric(index: v.index, value: v.value())
                    }
                    if menu == Proto.volumeMenu, let v = m.volumeLevel { kb.sendVolume(v) }
                }
                var sent = m
                sent.apm = KeyRate.perMinute
                let onMetrics = stateLock.withLock { hooks.onMetrics }
                onMetrics?(sent)
                if sent != lastSent || now.timeIntervalSince(lastSentWrite) >= 10 {
                    SentSample.publish(sent)
                    lastSent = sent
                    lastSentWrite = now
                }
            }

            DialVolume.setActive(dockMenu == Proto.volumeMenu && !NightMode.active)
            let onBrightness = dockMenu == Proto.brightnessMenu
            if (onBrightness && now.timeIntervalSince(lastBrightnessRead) >= 1) || (wasOnBrightnessMenu && !onBrightness),
               !NightMode.active, let i = cfg.profileIndex(profile),
               let lighting = cfg.profiles[i].lighting, lighting.source == .firmware,
               lighting.firmware.effect != .off {
                lastBrightnessRead = now
                let read = kb.effectLightness(profile: UInt8(profile), slot: lighting.firmware.effect.slot)
                let settled = read != nil && (read == lastDialBrightness || !onBrightness)
                lastDialBrightness = read
                if settled, let v = read, v != Int(lighting.firmware.brightness.rounded()) {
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
                func shown(_ track: NowPlaying.Track, _ style: NowPlaying.Style) -> String {
                    let withCover = style.usesCover && NowPlaying.coverTrack == track.id
                    return "\(track.id)|\(style.rawValue)|\(withCover ? 1 : 0)"
                }
                if let track = playing, now.timeIntervalSince(playingSince) >= 4 {
                    let pending = keys.filter { coverOnKey[profile * 10 + $0.index] != shown(track, $0.style) }
                    if !pending.isEmpty, pending.contains(where: { $0.style.usesCover }), !NowPlaying.coverSettled(track) {
                        NowPlaying.fetchCover(track, log: logFn)
                    } else if !pending.isEmpty {
                        let cover = NowPlaying.cover(of: track)
                        for key in pending {
                            coverOnKey[profile * 10 + key.index] = shown(track, key.style)
                            guard let image = NowPlaying.render(key.style, track: track, cover: cover),
                                  let bytes = try? ImageTools.rgb565(image: image, width: Keyboard.iconW, height: Keyboard.iconH) else {
                                log("D\(key.index + 1): track picture not drawn")
                                continue
                            }
                            NowPlaying.savePreview(image, style: key.style)
                            _ = KeyboardLock.withLock(timeout: 30) { () -> Bool in
                                FlashBusy.set()
                                defer { FlashBusy.clear() }
                                do {
                                    try kb.uploadIcon(button: key.index, image: bytes, slot: profile)
                                    log("D\(key.index + 1): \(key.style.rawValue) of the track Spotify plays")
                                } catch {
                                    log("D\(key.index + 1): track picture not sent — \(error.localizedDescription)")
                                }
                                return true
                            }
                        }
                        lastReply = Date()
                    }
                }
            }

            if pendingInitialClock, now.timeIntervalSince(connectedAt) >= 5 {
                pendingInitialClock = false
                lastClock = now
                kb.setTime(style: isDigitalClock ? 0x01 : 0x00,
                           twelveHour: cfg.clockFormat == "12h")
            } else if !pendingInitialClock, now.timeIntervalSince(lastClock) >= 600 {
                lastClock = now
                kb.setTime(style: isDigitalClock ? 0x01 : 0x00,
                           twelveHour: cfg.clockFormat == "12h")
            }

            return true
        }
        while autoreleasepool(invoking: tick) {}
        DialVolume.setActive(false)
        return exitedForSleep
    }
}

/// CLI entrypoint (`everest listen`) and `everest sniff`.
enum Daemon {
    private static func log(_ s: String) {
        let f = DateFormatter()
        f.dateFormat = "yyyy-MM-dd HH:mm:ss"
        stderr("\(f.string(from: Date())) \(s)")
    }

    /// Exit status when another listener already runs.
    static let alreadyRunning: Int32 = 75

    private static var parentWatch: DispatchSourceProcess?

    private static func exitWithParent(_ args: [String]) {
        guard let i = args.firstIndex(of: "--parent-pid"), i + 1 < args.count,
              let pid = pid_t(args[i + 1]) else { return }
        if kill(pid, 0) != 0 { exit(0) }
        let source = DispatchSource.makeProcessSource(identifier: pid, eventMask: .exit, queue: .global())
        source.setEventHandler {
            log("the app quit — stopping")
            DaemonController.shared.stop(wait: true)
            exit(0)
        }
        source.resume()
        parentWatch = source
    }

    static func run(_ args: [String]) {
        exitWithParent(args)
        ActionRunner.profileHandler = { ProfileRequest.post($0) }

        guard DaemonController.shared.start(
            logToFile: false,
            verbose: args.contains("--verbose"),
            promptAccessibility: !args.contains("--no-prompt")
        ) else {
            log("another `everest listen` is already running — not starting a second one")
            exit(alreadyRunning)
        }

        signal(SIGINT) { _ in
            stderr("\nStopping.")
            DaemonController.shared.stop(wait: true)
            exit(0)
        }
        signal(SIGTERM) { _ in
            DaemonController.shared.stop(wait: true)
            exit(0)
        }

        // Keep the CLI process alive while DaemonController runs its workers.
        while DaemonController.shared.isRunning {
            Thread.sleep(forTimeInterval: 0.5)
        }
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
