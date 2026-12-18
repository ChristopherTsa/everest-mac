import AppKit
import SwiftUI

enum Section: String, CaseIterable, Identifiable {
    case overview, profiles, lighting, displays, buttons, displaypad, keyboard, system
    var id: String { rawValue }

    var title: String {
        switch self {
        case .overview: return tr("section.overview.title")
        case .profiles: return tr("section.profiles.title")
        case .lighting: return tr("lighting.title")
        case .displays: return tr("section.displays.title")
        case .buttons: return tr("section.buttons.title")
        case .displaypad: return tr("section.displaypad.title")
        case .keyboard: return tr("section.keyboard.title")
        case .system: return tr("section.system.title")
        }
    }

    var subtitle: String {
        switch self {
        case .overview: return tr("section.overview.subtitle")
        case .profiles: return tr("section.profiles.subtitle")
        case .lighting: return tr("section.lighting.subtitle")
        case .displays: return tr("section.displays.subtitle")
        case .buttons: return tr("section.buttons.subtitle")
        case .displaypad: return tr("section.displaypad.subtitle")
        case .keyboard: return tr("section.keyboard.subtitle")
        case .system: return tr("section.system.subtitle")
        }
    }

    var icon: String {
        switch self {
        case .overview: return "sparkles"
        case .profiles: return "square.stack.3d.up.fill"
        case .lighting: return "light.max"
        case .displays: return "circle.circle"
        case .buttons: return "square.grid.2x2.fill"
        case .displaypad: return "rectangle.split.3x1.fill"
        case .keyboard: return "keyboard"
        case .system: return "gearshape.fill"
        }
    }

    var tint: Color {
        switch self {
        case .overview: return Theme.violet
        case .profiles: return Theme.rose
        case .lighting: return Theme.pink
        case .displays: return Theme.cyan
        case .buttons: return Theme.indigo
        case .displaypad: return Theme.sky
        case .keyboard: return Theme.emerald
        case .system: return Theme.amber
        }
    }
}

/// Which colour the shared macOS colour panel is editing.
enum ColorTarget: Equatable {
    case palette(Int)
    case firmware(Int)
    case brush
    case dialMenuColor
}

/// Receives live changes from the shared macOS colour panel.
@MainActor
final class ColorEditTarget: NSObject {
    var onChange: ((NSColor) -> Void)?
    @objc func colorChanged(_ sender: NSColorPanel) { onChange?(sender.color) }
}

enum FirmwareBlock: Equatable {
    case unsupported(String)
    case unreadable

    /// nil when the keyboard runs the tested firmware.
    init?(version: UInt8?) {
        guard let version else { self = .unreadable; return }
        if Keyboard.isSupported(firmware: version) { return nil }
        self = .unsupported(String(format: "%x", version))
    }
}

@MainActor
final class EverestModel: ObservableObject {
    /// App updates (release builds only).
    let updates = UpdateController()
    /// `EVEREST_SNAPSHOT` renders the pages and quits: no daemon, nothing
    /// written to the devices, whatever config it is given.
    static let snapshotMode = ProcessInfo.processInfo.environment["EVEREST_SNAPSHOT"] != nil
        || UpdateController.testMode

    @Published var config: Config
    @Published var section: Section = .overview
    @Published var status = tr("status.ready")
    @Published var statusIsError = false
    @Published var connected = false
    @Published var attached = "—"
    @Published var dialMode = "—"
    @Published var firmware = "—"
    /// Set when the connected keyboard runs a firmware this app was not
    /// tested with: nothing is written to it and the window says why.
    @Published var firmwareBlock: FirmwareBlock?
    @Published var progress: Double? = nil
    @Published var daemonRunning = false
    /// The DisplayPad is plugged in (USB presence only; the daemon talks to it).
    @Published var padConnected = DisplayPad.isPresent
    /// What the daemon reports about the pad (nil while it is not running).
    @Published var padState: PadState?
    /// Values shown on live pad keys in the app (sampled every 2 s while
    /// a key of the selected profile shows one).
    @Published var liveSample = MetricsSample()
    /// Pad live tiles as last drawn for the window: key index → (what it shows, picture).
    var liveTileCache: [Int: (String, NSImage)] = [:]
    /// Night mode is on (the state file, checked with the device status).
    @Published var nightMode = NightMode.active
    /// Mac-rendered lighting paused for the night, to resume in the morning.
    var playerPausedForNight = false
    /// Whether the app may read CodexBar's data (checked with the live values).
    @Published var codexBarAccess = CodexBarUsage.access
    /// The DisplayPad gets its own queue: a pad that does not answer must not
    /// hold up the keyboard.
    let padQueue = DispatchQueue(label: "everest.pad", qos: .userInitiated)
    /// Layout the keyboard reports (nil until it has been read).
    @Published var detectedLayout: KeyboardLayout?
    /// What the app draws and animates: the manual choice, else the detected
    /// layout, else the last one seen, else US (like Base Camp).
    var layout: KeyboardLayout { config.layoutOverride ?? detectedLayout ?? config.lastLayout ?? .us }
    /// Accessibility is what lets key-combo and typed-text actions reach
    /// other apps; without it macOS drops them silently.
    @Published var accessibilityOK = ActionRunner.accessibilityGranted()

    // Lighting
    @Published var source: LightingConfig.Source
    @Published var firmwareLighting: FirmwareLighting
    @Published var effect: LedEffect
    @Published var playing = false
    @Published var painting = false
    @Published var brush = RGB(r: 255, g: 255, b: 255)
    @Published var previewMain = [RGB](repeating: .black, count: LedLayout.mainLedCount)
    @Published var previewSide = [RGB](repeating: .black, count: LedLayout.sideLedCount)

    let colorTarget = ColorEditTarget()
    var editing: ColorTarget?
    var player: LedPlayer?
    var previewTimer: Timer?
    var daemonProcess: Process?
    var pendingApply: DispatchWorkItem?
    var pendingSave: DispatchWorkItem?
    var pendingTextSave: DispatchWorkItem?
    /// Date of config.json as this process last read or wrote it.
    var configStamp = Config.fileStamp
    let device = DispatchQueue(label: "everest.device", qos: .userInitiated)

    init() {
        let cfg = Config.load()
        config = cfg
        L10n.use(cfg.language.flatMap(Language.init(rawValue:)))
        status = tr("status.ready")
        LedLayout.use(cfg.layoutOverride ?? cfg.lastLayout ?? .us, arrangement: cfg.lastArrangement ?? .standard)
        let lighting = cfg.lighting ?? LightingConfig()
        source = lighting.source
        firmwareLighting = lighting.firmware
        effect = lighting.mac
        colorTarget.onChange = { [weak self] ns in
            guard let self, let target = self.editing else { return }
            let c = ns.usingColorSpace(.sRGB) ?? .white
            let rgb = RGB(r: UInt8(max(0, min(255, c.redComponent * 255))),
                          g: UInt8(max(0, min(255, c.greenComponent * 255))),
                          b: UInt8(max(0, min(255, c.blueComponent * 255))))
            self.setColor(rgb, for: target)
        }
    }


    // State used by the extensions in GuiModel+*.swift (stored properties
    // cannot live in an extension).
    var profileTimer: Timer?
    var followTimer: Timer?
    /// Date of the daemon's `AttachedFile` last followed.
    var attachedStamp: Date?
    /// Date of the daemon's `KeyboardState` last applied.
    var keyboardStateStamp: Date?
    var lastAppliedBoardSettingsAt: TimeInterval?
    var pollingDevice = false
    var refreshingDevice = false
    var playerPausedForSleep = false
    private var lastDaemonProfile: Int?
    let switcher = AutoSwitcher()
    var unreadableStreak = 0
    /// Restarts of the daemon in a row, for the back-off.
    var daemonRestarts = 0
    @Published var keyUpload: KeyUpload?
    @Published var dialUploading = false
    @Published var dialSettings: DialSettings?
    @Published var indicatorLedsOn: Bool?
    @Published var gameModeOptions: GameModeOptions?
    @Published var gameModeActive: Bool?
    @Published var syncBoardAcrossProfiles = false
    var pendingDialSettingsWrite: DispatchWorkItem?
    var quitting = false
    private var checkingAccessibility = false
    private var lastAccessibilityCheck = Date.distantPast
    @Published var launchAtLogin = LoginItem.enabled
    @Published var loginItemNote: String?

    // MARK: - Lifecycle

    func start() {
        // A profile key tried from the app (Test button) switches here.
        ActionRunner.profileHandler = { [weak self] value in
            DispatchQueue.main.async {
                guard let self, let target = ProfileRequest.resolve(value, current: self.config.selectedProfile, config: self.config)
                else { return }
                self.switchProfile(to: target)
            }
        }
        previewTimer = Timer.scheduledTimer(withTimeInterval: 1.0 / 30.0, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in self?.tickPreview() }
        }
        if config.daemonEnabled {
            startDaemon()
            if let ks = KeyboardState.read(), ks.isLive {
                keyboardStateStamp = KeyboardState.stamp
                applyKeyboardState(ks)
            }
        } else {
            refreshDevice()
            // The daemon neutralises the keys itself when it connects.
            if !config.keepFlashActions && !Self.snapshotMode {
                let slot = config.selectedProfile
                device.async { [weak self] in
                    guard self != nil, !NeutralisedProfiles.contains(slot) else { return }
                    KeyboardLock.withLock(timeout: 15) {
                        guard let kb = try? Keyboard() else { return }
                        defer { kb.close() }
                        if kb.neutraliseKeyActions() { NeutralisedProfiles.mark(slot) }
                    }
                }
            }
        }
        // A profile on a Mac-rendered effect plays it from launch, not only
        // after a profile change.
        if source == .mac, !Self.snapshotMode {
            if NightMode.active { playerPausedForNight = true } else { startPlayer() }
        }
        profileTimer = Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in self?.pollProfile() }
        }
        followTimer = Timer.scheduledTimer(withTimeInterval: 0.25, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in self?.followDaemonProfile() }
        }
        pollProfile()
        NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didActivateApplicationNotification, object: nil, queue: .main
        ) { [weak self] note in
            let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication
            Task { @MainActor [weak self] in self?.frontAppChanged(app?.bundleIdentifier) }
        }
        NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.willSleepNotification, object: nil, queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self, self.player != nil else { return }
                self.stopPlayer()
                self.playerPausedForSleep = true
            }
        }
        NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didWakeNotification, object: nil, queue: .main
        ) { [weak self] _ in
            DispatchQueue.main.asyncAfter(deadline: .now() + 3.0) { [weak self] in
                Task { @MainActor [weak self] in
                    guard let self, self.playerPausedForSleep else { return }
                    self.playerPausedForSleep = false
                    if self.source == .mac, !NightMode.active { self.startPlayer() }
                }
            }
        }
    }

    /// Follow the keyboard: the dial's Profile menu changes it too.
    /// The daemon switches the keyboard and pad off; the app pauses the
    /// lighting it renders itself, and resumes it when night mode ends.
    func followNightMode() {
        let night = NightMode.active
        if night != nightMode { nightMode = night }
        if night, player != nil {
            stopPlayer()
            playerPausedForNight = true
        } else if !night, playerPausedForNight {
            playerPausedForNight = false
            if source == .mac { startPlayer() }
        }
    }

    /// Accessibility, for the banner and the dot on the menu-bar icon. While
    /// it is missing, a child process asks (see `accessibilityGrantedFresh`),
    /// so granting it shows here within a poll. Just granted: the listener
    /// checked at its start and macOS may keep dropping its key events until
    /// it starts again, so it is restarted.
    private func checkAccessibility() {
        if ActionRunner.accessibilityGranted() {
            setAccessibility(true)
            return
        }
        // This process says no, which may be stale: a child decides, each
        // poll while missing, every 30 s once it said yes.
        let now = Date()
        guard !checkingAccessibility, !Self.snapshotMode,
              now.timeIntervalSince(lastAccessibilityCheck) >= (accessibilityOK ? 30 : 0) else { return }
        checkingAccessibility = true
        lastAccessibilityCheck = now
        DispatchQueue.global().async { [weak self] in
            let granted = ActionRunner.accessibilityGrantedFresh()
            DispatchQueue.main.async {
                guard let self else { return }
                self.checkingAccessibility = false
                self.setAccessibility(granted)
            }
        }
    }

    private func setAccessibility(_ granted: Bool) {
        guard granted != accessibilityOK else { return }
        accessibilityOK = granted
        guard granted, let old = daemonProcess else { return }
        stopDaemon()
        // Once the old one has let go of its lock.
        DispatchQueue.global().async { [weak self] in
            old.waitUntilExit()
            DispatchQueue.main.async {
                guard let self, self.config.daemonEnabled, !self.quitting else { return }
                self.startDaemon()
            }
        }
    }

    /// Assign only a new value: every assignment to a `@Published` property
    /// re-evaluates every view of the window, even with the same value.
    /// The dial shows a value read on the Mac (CPU, GPU, RAM, disk, network,
    /// volume, APM): its preview in the app follows it.
    var dialShowsMacValue: Bool {
        guard let mode = Proto.MainMode(rawValue: config.mainDisplayMode) else { return false }
        return [.cpu, .gpu, .ram, .hd, .network, .volume, .apm].contains(mode)
    }

    /// The lighting brightness the dial's Brightness screen shows.
    var dialBrightnessPreview: Double { source == .mac ? effect.brightness : firmwareLighting.brightness }

    func update<T: Equatable>(_ key: ReferenceWritableKeyPath<EverestModel, T>, _ value: T) {
        if self[keyPath: key] != value { self[keyPath: key] = value }
    }

    /// The main window is on screen, with its SwiftUI content (dropped while
    /// it is closed, see `windowWillClose`).
    var windowShown: Bool {
        NSApp.windows.contains { $0.isVisible && $0.occlusionState.contains(.visible) && $0.contentView is NSHostingView<RootView> }
    }

    /// With the daemon running, follow the profile and keyboard state it
    /// publishes (dial menu, app switching, modules) within a quarter of a second.
    func followDaemonProfile() {
        followKeyboardState()
        followAttachedModules()
        guard daemonRunning, let p = ActiveProfileFile.read(), p != lastDaemonProfile else { return }
        lastDaemonProfile = p
        follow(profile: p)
    }

    private func followKeyboardState() {
        guard daemonRunning, let stamp = KeyboardState.stamp, stamp != keyboardStateStamp else { return }
        keyboardStateStamp = stamp
        guard let ks = KeyboardState.read(), ks.isLive else { return }
        applyKeyboardState(ks)
    }

    func applyKeyboardState(_ ks: KeyboardState) {
        switch ks.status {
        case .sleeping:
            // Preserve the last connected state across Sleep/DarkWake so the
            // UI does not flash disconnected or an error while settling.
            return
        case .absent:
            update(\.connected, false)
            update(\.firmwareBlock, nil)
            unreadableStreak = 0
            update(\.dialSettings, nil)
            update(\.indicatorLedsOn, nil)
            update(\.gameModeOptions, nil)
            update(\.gameModeActive, nil)
            update(\.attached, tr("device.notConnected"))
            update(\.firmware, "—")
            update(\.dialMode, "—")
            return
        case .unreadable:
            if player != nil { return }
            update(\.connected, true)
            update(\.firmware, "—")
            update(\.attached, tr("device.blocked"))
            update(\.dialSettings, nil)
            update(\.indicatorLedsOn, nil)
            update(\.gameModeOptions, nil)
            update(\.gameModeActive, nil)
            if firmwareBlock != .unreadable {
                firmwareBlock = .unreadable
                enforceFirmwareBlock()
            }
            return
        case .unsupported:
            let fw = ks.firmware ?? "?"
            let block = FirmwareBlock.unsupported(fw)
            update(\.connected, true)
            update(\.firmware, fw)
            update(\.attached, tr("device.blocked"))
            update(\.dialSettings, nil)
            update(\.indicatorLedsOn, nil)
            update(\.gameModeOptions, nil)
            update(\.gameModeActive, nil)
            if firmwareBlock != block {
                firmwareBlock = block
                enforceFirmwareBlock()
            }
            return
        case .connected:
            update(\.connected, true)
            update(\.firmwareBlock, nil)
            unreadableStreak = 0
            if let fw = ks.firmware { update(\.firmware, fw) }
            if let mode = ks.dialMode { update(\.dialMode, mode) }
            update(\.attached, attachedSummary(for: ks.arrangement))
            if let code = ks.layoutCode {
                let detected = KeyboardLayout(firmwareCode: code)
                if detectedLayout != detected {
                    detectedLayout = detected
                    if config.lastLayout != detected {
                        config.lastLayout = detected
                        persist()
                    }
                    applyLayout()
                }
            }
            if let a = ks.arrangement, config.lastArrangement != a {
                config.lastArrangement = a
                persist()
                applyLayout()
            }
            if pendingDialSettingsWrite == nil, let ds = ks.dialSettings {
                update(\.dialSettings, ds)
            }
            if let readAt = ks.boardSettingsReadAt, readAt != lastAppliedBoardSettingsAt {
                lastAppliedBoardSettingsAt = readAt
                if let v = ks.indicatorLedsOn { update(\.indicatorLedsOn, v) }
                if let raw = ks.gameModeOptions { update(\.gameModeOptions, GameModeOptions(rawValue: raw)) }
                if let v = ks.gameModeActive { update(\.gameModeActive, v) }
            }
        }
    }

    /// The daemon saw a numpad or dock plugged, unplugged or moved to the other
    /// side (`AttachedFile`): draw the board that way without opening a second
    /// HID handle.
    private func followAttachedModules() {
        guard daemonRunning, let stamp = AttachedFile.stamp, stamp != attachedStamp else { return }
        attachedStamp = stamp
        guard let a = AttachedFile.read(), a != config.lastArrangement else { return }
        config.lastArrangement = a
        persist()
        applyLayout()
        update(\.attached, attachedSummary(for: a))
    }

    private func follow(profile p: Int) {
        guard p != config.selectedProfile else { return }
        if config.profileIndex(p) == nil {
            // A hardware profile the app has not named yet.
            config.profiles.append(newProfile(id: p))
            config.profiles.sort { $0.id < $1.id }
        }
        let leavingMac = source == .mac
        load(profile: p)
        report(tr("status.profileFromKeyboard", activeProfile?.title ?? "\(p)"))
        // Frames the Mac effect sent after the dial switched would leave the
        // keyboard in custom mode: put the new profile's own effect back.
        if !NightMode.active, leavingMac, let i = config.profileIndex(p), config.profiles[i].lighting?.source != .mac {
            let profile = config.profiles[i]
            device.async {
                LedPlayer.waitForStopped()
                KeyboardLock.withLock(timeout: 10) {
                    guard let kb = try? Keyboard() else { return }
                    defer { kb.close() }
                    ProfileSwitch.relight(profile, keyboard: kb)
                }
            }
        }
    }

    func pollProfile() {
        checkAccessibility()
        update(\.padConnected, DisplayPad.isPresent)
        update(\.padState, daemonRunning && padConnected ? PadState.read() : nil)
        // Open at login can be switched off in System Settings too: the
        // System page follows it while the window is open.
        if windowShown {
            let status = LoginItem.status
            update(\.launchAtLogin, status == .enabled)
            if status == .enabled, loginItemNote == tr("status.loginApproval") { update(\.loginItemNote, nil) }
        }
        // Live pad keys and the dial's preview of a Mac value are only drawn
        // in the window: no sampling for nothing.
        if windowShown, config.padButtons.contains(where: { $0.live != nil }) || dialShowsMacValue {
            // What the listener sent the dial, when it runs: the same figures.
            update(\.liveSample, (daemonRunning ? SentSample.read() : nil) ?? Metrics.latest(maxAge: 1.5))
        }
        if config.padButtons.contains(where: { $0.live?.needsCodexBar == true }) {
            let access = CodexBarUsage.access
            if access != codexBarAccess { codexBarAccess = access }
        }
        reloadConfigIfChanged()
        followNightMode()

        // While the daemon is running, it owns the vendor channel and publishes
        // `.keyboard-state`: never open a competing HID handle every 2 s.
        if daemonRunning {
            if let ks = KeyboardState.read(), ks.isLive {
                keyboardStateStamp = KeyboardState.stamp
                applyKeyboardState(ks)
            } else if !Keyboard.isPresent {
                update(\.connected, false)
                update(\.firmwareBlock, nil)
                update(\.attached, tr("device.notConnected"))
            }
            return
        }

        // Daemon disabled: stay off the channel during uploads or if a previous
        // poll is still in flight (prevents unbounded queue backlog on timeout).
        guard !keysBusy, !FlashBusy.active, !pollingDevice else { return }
        guard Keyboard.isPresent else {
            update(\.connected, false)
            update(\.firmwareBlock, nil)
            unreadableStreak = 0
            update(\.attached, tr("device.notConnected"))
            return
        }
        let streaming = player != nil
        pollingDevice = true
        device.async { [weak self] in
            defer {
                DispatchQueue.main.async { self?.pollingDevice = false }
            }
            KeyboardLock.withLock(timeout: 5) {
                guard let kb = try? Keyboard(allowUnsupported: true) else {
                    DispatchQueue.main.async {
                        self?.update(\.connected, false)
                        self?.update(\.firmwareBlock, nil)
                        self?.update(\.attached, tr("device.notConnected"))
                    }
                    return
                }
                defer { kb.close() }
                // The periodic check also notices a keyboard swapped or updated
                // while the app runs.
                // While the Mac effect streams 30 frames a second, a lost
                // firmware reply is the busy channel, not a locked keyboard.
                if let block = FirmwareBlock(version: kb.firmwareVersion), !(streaming && block == .unreadable) {
                    let fw = kb.firmwareVersion.map { String(format: "%x", $0) } ?? "—"
                    DispatchQueue.main.async {
                        guard let self, self.confirmBlock(block) else { return }
                        self.connected = true
                        self.firmware = fw
                        self.attached = tr("device.blocked")
                        self.firmwareBlock = block
                        self.enforceFirmwareBlock()
                    }
                    return
                }
                // A lost reply is not "profile 1": keep what the app shows.
                let known = kb.activeProfile.map(Int.init) ?? kb.knownProfile().map(Int.init)
                let mode = kb.state().map { $0.knownDialMenuName ?? "?" }
                DispatchQueue.main.async {
                    guard let self else { return }
                    let wasConnected = self.connected
                    self.update(\.connected, true)
                    if let mode { self.update(\.dialMode, mode) }
                    if self.firmwareBlock != nil || !wasConnected {
                        self.firmwareBlock = nil
                        self.unreadableStreak = 0
                        self.refreshDevice()
                    }
                    if let p = known { self.follow(profile: p) }
                }
            }
        }
    }

    // MARK: - Status

    func report(_ message: String, error: Bool = false) {
        status = message
        statusIsError = error
    }


    /// A wrong version is acted on at once; a *missing* answer only when it
    /// happens twice in a row (one lost reply on a busy channel must not
    /// flash the block screen). Writes stay refused either way.
    func confirmBlock(_ block: FirmwareBlock) -> Bool {
        guard block == .unreadable else { unreadableStreak = 0; return true }
        // The Mac effect streams 30 frames a second: a lost firmware reply
        // is the busy channel, not a keyboard to lock out (every check —
        // polling or refreshDevice — goes through here).
        if player != nil { unreadableStreak = 0; return false }
        unreadableStreak += 1
        return unreadableStreak >= 2 || firmwareBlock != nil
    }

    /// True when the D1–D4 listener is really serving the keys: its process
    /// idles while the keyboard is refused.
    var daemonActive: Bool { daemonRunning && firmwareBlock == nil }

    /// A keyboard on an untested firmware is left strictly alone: the Mac
    /// effects player and the daemon refuse to open it themselves (see
    /// `Keyboard.init`), so all that is left is to say so.
    func enforceFirmwareBlock() {
        guard let block = firmwareBlock else { return }
        switch block {
        case .unsupported(let v):
            report(tr("firmware.status.unsupported", v, String(format: "%x", Keyboard.supportedFirmware)), error: true)
        case .unreadable:
            report(tr("firmware.status.unreadable"), error: true)
        }
    }

}
