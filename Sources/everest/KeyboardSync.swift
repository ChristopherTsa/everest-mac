import CoreGraphics
import Foundation
import IOKit
import IOKit.pwr_mgt

// MARK: - Cross-process vendor channel lock

/// Advisory file lock (`flock`) serialising all access to the keyboard's
/// single-buffer vendor HID channel (`0xFF00`) across `everest listen`,
/// `Everest.app`, `LedPlayer`, and CLI invocations.
///
/// Re-entrant on the same thread (a caller that wraps a multi-step session
/// does not deadlock on nested `Keyboard` helpers), while distinct threads and
/// processes each open their own file description so BSD `flock` excludes them
/// cleanly and the kernel releases the lock automatically if a process dies.
enum KeyboardLock {
    private static let depthKey = "everest.keyboardLock.depth"
    private static let fdKey = "everest.keyboardLock.fd"

    static var url: URL { Config.directory.appendingPathComponent("channel.lock") }

    final class Token {
        private var released = false
        private let ownedFD: Int32?

        fileprivate init(ownedFD: Int32?) {
            self.ownedFD = ownedFD
        }

        func release() {
            guard !released else { return }
            released = true
            let dict = Thread.current.threadDictionary
            let depth = (dict[KeyboardLock.depthKey] as? Int) ?? 0
            if depth <= 1 {
                dict.removeObject(forKey: KeyboardLock.depthKey)
                if let fd = ownedFD ?? (dict[KeyboardLock.fdKey] as? Int32), fd >= 0 {
                    flock(fd, LOCK_UN)
                    close(fd)
                }
                dict.removeObject(forKey: KeyboardLock.fdKey)
            } else {
                dict[KeyboardLock.depthKey] = depth - 1
            }
        }

        deinit { release() }
    }

    /// True if the current thread already holds the channel lock.
    static var isHeldByCurrentThread: Bool {
        ((Thread.current.threadDictionary[depthKey] as? Int) ?? 0) > 0
    }

    /// Non-blocking acquisition; returns nil when another thread or process
    /// currently owns the vendor channel.
    static func tryLock() -> Token? {
        let dict = Thread.current.threadDictionary
        let depth = (dict[depthKey] as? Int) ?? 0
        if depth > 0 {
            dict[depthKey] = depth + 1
            return Token(ownedFD: nil)
        }
        try? FileManager.default.createDirectory(at: Config.directory, withIntermediateDirectories: true)
        let fd = open(url.path, O_CREAT | O_RDWR, 0o600)
        guard fd >= 0 else { return nil }
        if flock(fd, LOCK_EX | LOCK_NB) == 0 {
            dict[depthKey] = 1
            dict[fdKey] = fd
            return Token(ownedFD: fd)
        }
        close(fd)
        return nil
    }

    /// Acquire the lock, waiting up to `timeout` seconds.
    static func acquire(timeout: TimeInterval = 10) -> Token? {
        if let token = tryLock() { return token }
        let deadline = Date().addingTimeInterval(max(0, timeout))
        while Date() < deadline {
            Thread.sleep(forTimeInterval: 0.015)
            if let token = tryLock() { return token }
        }
        return nil
    }

    /// Run `body` while holding the channel lock, returning nil if the lock
    /// could not be acquired before `timeout`.
    @discardableResult
    static func withLock<T>(timeout: TimeInterval = 10, _ body: () throws -> T) rethrows -> T? {
        guard let token = acquire(timeout: timeout) else { return nil }
        defer { token.release() }
        return try body()
    }
}

// MARK: - Daemon-published keyboard state

/// Snapshot of the keyboard published atomically by `everest listen` so the
/// GUI can follow connection state, firmware, layout, dial mode, attached
/// modules and board settings without opening a competing HID handle.
struct KeyboardState: Codable, Equatable {
    enum Status: String, Codable {
        case absent
        case sleeping
        case unreadable
        case unsupported
        case connected
    }

    var status: Status
    var firmware: String?
    var layoutCode: Int?
    var dialMode: String?
    var arrangement: LedLayout.Arrangement?
    var dialSettings: DialSettings?
    var indicatorLedsOn: Bool?
    var gameModeOptions: UInt8?
    var gameModeActive: Bool?
    var boardSettingsReadAt: TimeInterval?
    var pid: Int32?
    var updatedAt: TimeInterval

    init(status: Status,
         firmware: String? = nil,
         layoutCode: Int? = nil,
         dialMode: String? = nil,
         arrangement: LedLayout.Arrangement? = nil,
         dialSettings: DialSettings? = nil,
         indicatorLedsOn: Bool? = nil,
         gameModeOptions: UInt8? = nil,
         gameModeActive: Bool? = nil,
         boardSettingsReadAt: TimeInterval? = nil,
         pid: Int32? = getpid(),
         updatedAt: TimeInterval = Date().timeIntervalSince1970) {
        self.status = status
        self.firmware = firmware
        self.layoutCode = layoutCode
        self.dialMode = dialMode
        self.arrangement = arrangement
        self.dialSettings = dialSettings
        self.indicatorLedsOn = indicatorLedsOn
        self.gameModeOptions = gameModeOptions
        self.gameModeActive = gameModeActive
        self.boardSettingsReadAt = boardSettingsReadAt
        self.pid = pid
        self.updatedAt = updatedAt
    }

    static var url: URL { Config.directory.appendingPathComponent(".keyboard-state") }

    static var stamp: Date? {
        (try? FileManager.default.attributesOfItem(atPath: url.path))?[.modificationDate] as? Date
    }

    /// True when the daemon process that wrote this snapshot is still running.
    var isLive: Bool {
        guard let pid, pid > 0 else { return false }
        return kill(pid, 0) == 0 || errno == EPERM
    }

    func publish() {
        guard let data = try? JSONEncoder().encode(self) else { return }
        try? FileManager.default.createDirectory(at: Config.directory, withIntermediateDirectories: true)
        try? data.write(to: KeyboardState.url, options: .atomic)
    }

    static func read() -> KeyboardState? {
        (try? Data(contentsOf: url)).flatMap { try? JSONDecoder().decode(KeyboardState.self, from: $0) }
    }
}

// MARK: - Module arrangement debouncer

/// Filters transient `numpad unplugged, dock unplugged` glitches that the
/// keyboard reports for ~0.5–1 s while waking from USB suspend or booting.
struct ArrangementDebouncer {
    private(set) var published: LedLayout.Arrangement?
    private var candidate: LedLayout.Arrangement?
    private var streak = 0
    let requiredCount: Int

    init(requiredCount: Int = 3) {
        self.requiredCount = max(1, requiredCount)
    }

    /// Feed a newly parsed `11 14` arrangement. Returns the arrangement to
    /// publish when a change is confirmed, or nil when unchanged / still settling.
    mutating func observe(_ value: LedLayout.Arrangement) -> LedLayout.Arrangement? {
        if published == nil {
            // A full board on connect can be published straight away; an
            // initial partial/unplugged reading waits for confirmation so a
            // mid-boot query does not overwrite the saved layout.
            if value.numpadAttached && value.dockAttached {
                published = value
                candidate = nil
                streak = 0
                return value
            }
        }
        if value == published {
            candidate = nil
            streak = 0
            return nil
        }
        if value == candidate {
            streak += 1
        } else {
            candidate = value
            streak = 1
        }
        guard streak >= requiredCount else { return nil }
        published = value
        candidate = nil
        streak = 0
        return value
    }

    mutating func reset() {
        published = nil
        candidate = nil
        streak = 0
    }
}

// MARK: - Persisted neutralised profiles

/// Hardware profiles (1…5) whose D1–D4 flash actions have already been
/// overwritten with the no-op launch action (`17 AA..AD`), so reconnecting or
/// waking from sleep does not rewrite flash every time.
enum NeutralisedProfiles {
    static var url: URL { Config.directory.appendingPathComponent("keys-neutralised.json") }

    static func all() -> Set<Int> {
        guard let data = try? Data(contentsOf: url),
              let ids = try? JSONDecoder().decode([Int].self, from: data) else { return [] }
        return Set(ids)
    }

    private static func save(_ ids: Set<Int>) {
        try? FileManager.default.createDirectory(at: Config.directory, withIntermediateDirectories: true)
        try? JSONEncoder().encode(ids.sorted()).write(to: url, options: .atomic)
    }

    static func contains(_ profile: Int) -> Bool { all().contains(profile) }
    static func mark(_ profile: Int) { save(all().union([profile])) }
    static func forget(_ profile: Int) {
        let current = all()
        guard current.contains(profile) else { return }
        save(current.subtracting([profile]))
    }

    static func forgetRemoved(_ cfg: Config) {
        let current = all()
        let kept = current.filter { cfg.profileIndex($0) != nil }
        if kept != current { save(kept) }
    }
}

// MARK: - System power (Sleep / DarkWake / FullWake)

/// Pure state machine tracking macOS Sleep, DarkWake, and FullWake so USB HID
/// stays completely silent while sleeping or in DarkWake and waits for USB
/// ports and magnetic modules to settle after FullWake.
struct PowerStateMachine: Equatable {
    enum State: Equatable {
        case awake
        case sleeping
        case waitingForDisplayWake
        case settling(until: Date)
    }

    private(set) var state: State = .awake
    private var sleepingSince: Date?
    private var sawDisplayAsleep = false
    let settleDuration: TimeInterval

    init(settleDuration: TimeInterval = 3.0) {
        self.settleDuration = settleDuration
    }

    var isPaused: Bool { state != .awake }

    mutating func handleWillSleep(now: Date, displayAwake: Bool, hasDisplays: Bool) {
        state = .sleeping
        sleepingSince = now
        sawDisplayAsleep = hasDisplays && !displayAwake
    }

    mutating func handleWillNotSleep() {
        if state == .sleeping {
            state = .awake
            sleepingSince = nil
            sawDisplayAsleep = false
        }
    }

    mutating func handleWillPowerOn() {
        state = .sleeping
    }

    mutating func handleHasPoweredOn(now: Date, displayAwake: Bool, hasDisplays: Bool) {
        sleepingSince = nil
        sawDisplayAsleep = false
        if !hasDisplays || displayAwake {
            state = .settling(until: now.addingTimeInterval(settleDuration))
        } else {
            // System woke with all displays still asleep (DarkWake): stay
            // quiet until a display actually turns on for FullWake.
            state = .waitingForDisplayWake
        }
    }

    @discardableResult
    mutating func poll(now: Date, displayAwake: Bool, hasDisplays: Bool) -> State {
        switch state {
        case .awake:
            return .awake
        case .sleeping:
            if hasDisplays {
                if !displayAwake {
                    sawDisplayAsleep = true
                } else if sawDisplayAsleep {
                    // Display went asleep and is now back on: FullWake
                    // occurred even if HasPoweredOn was not delivered.
                    sawDisplayAsleep = false
                    sleepingSince = nil
                    state = .settling(until: now.addingTimeInterval(settleDuration))
                } else if let since = sleepingSince, now.timeIntervalSince(since) >= 15 {
                    // Sleep never happened and WillNotSleep was missed.
                    sleepingSince = nil
                    state = .awake
                }
            }
            return state
        case .waitingForDisplayWake:
            if !hasDisplays || displayAwake {
                state = .settling(until: now.addingTimeInterval(settleDuration))
            }
            return state
        case .settling(let until):
            if now >= until {
                state = .awake
            }
            return state
        }
    }
}

/// Bridges IOKit `IORegisterForSystemPower` into `PowerStateMachine`.
final class PowerMonitor {
    static let shared = PowerMonitor()

    // IOKit power messages (`sys_iokit | sub_iokit_common | code` from IOMessage.h).
    private static let msgCanSystemSleep: UInt32 = 0xE000_0270
    private static let msgSystemWillSleep: UInt32 = 0xE000_0280
    private static let msgSystemWillNotSleep: UInt32 = 0xE000_0290
    private static let msgSystemHasPoweredOn: UInt32 = 0xE000_0300
    private static let msgSystemWillPowerOn: UInt32 = 0xE000_0320

    private let lock = NSLock()
    private var machine = PowerStateMachine(settleDuration: 3.0)
    private var started = false
    private var rootPort: io_connect_t = 0
    private var notifyPort: IONotificationPortRef?
    private var notifier: io_object_t = 0
    private let queue = DispatchQueue(label: "everest.power")
    private var logger: ((String) -> Void)?
    /// Optional hook run synchronously (bounded) before acknowledging sleep,
    /// so an active HID session can close its handle before USB suspends.
    private var sleepHook: (() -> Void)?

    private init() {}

    func start(log: ((String) -> Void)? = nil, onWillSleep: (() -> Void)? = nil) {
        lock.lock()
        if let log { logger = log }
        if let onWillSleep { sleepHook = onWillSleep }
        guard !started else { lock.unlock(); return }
        started = true
        lock.unlock()

        var port: IONotificationPortRef?
        var n: io_object_t = 0
        let refcon = Unmanaged.passUnretained(self).toOpaque()
        let root = IORegisterForSystemPower(refcon, &port, { refcon, _, messageType, messageArgument in
            guard let refcon else { return }
            let monitor = Unmanaged<PowerMonitor>.fromOpaque(refcon).takeUnretainedValue()
            monitor.handleMessage(messageType, argument: messageArgument)
        }, &n)
        guard root != 0, let port else {
            lock.lock(); started = false; lock.unlock()
            return
        }
        lock.lock()
        rootPort = root
        notifyPort = port
        notifier = n
        lock.unlock()
        IONotificationPortSetDispatchQueue(port, queue)
    }

    func clearSleepHook() {
        lock.lock()
        sleepHook = nil
        lock.unlock()
    }

    var state: PowerStateMachine.State {
        let (hasDisplays, displayAwake) = Self.displayStatus()
        lock.lock()
        defer { lock.unlock() }
        return machine.poll(now: Date(), displayAwake: displayAwake, hasDisplays: hasDisplays)
    }

    var isPaused: Bool { state != .awake }

    private func handleMessage(_ messageType: UInt32, argument: UnsafeMutableRawPointer?) {
        let (hasDisplays, displayAwake) = Self.displayStatus()
        let now = Date()
        switch messageType {
        case Self.msgCanSystemSleep:
            allowPowerChange(argument)
        case Self.msgSystemWillSleep:
            lock.lock()
            let wasPaused = machine.isPaused
            machine.handleWillSleep(now: now, displayAwake: displayAwake, hasDisplays: hasDisplays)
            let log = logger
            let hook = sleepHook
            lock.unlock()
            if !wasPaused { log?("system going to sleep — pausing keyboard") }
            hook?()
            allowPowerChange(argument)
        case Self.msgSystemWillNotSleep:
            lock.lock()
            machine.handleWillNotSleep()
            lock.unlock()
        case Self.msgSystemWillPowerOn:
            lock.lock()
            machine.handleWillPowerOn()
            lock.unlock()
        case Self.msgSystemHasPoweredOn:
            lock.lock()
            machine.handleHasPoweredOn(now: now, displayAwake: displayAwake, hasDisplays: hasDisplays)
            let newState = machine.state
            let log = logger
            lock.unlock()
            if case .settling = newState {
                log?("system woke — waiting for USB to settle")
            }
        default:
            break
        }
    }

    private func allowPowerChange(_ argument: UnsafeMutableRawPointer?) {
        lock.lock()
        let root = rootPort
        lock.unlock()
        guard root != 0 else { return }
        IOAllowPowerChange(root, Int(bitPattern: argument))
    }

    private static func displayStatus() -> (hasDisplays: Bool, anyAwake: Bool) {
        var ids = [CGDirectDisplayID](repeating: 0, count: 16)
        var n: UInt32 = 0
        guard CGGetOnlineDisplayList(16, &ids, &n) == .success, n > 0 else {
            return (false, true)
        }
        let online = ids.prefix(Int(n))
        return (true, online.contains { CGDisplayIsAsleep($0) == 0 })
    }
}
