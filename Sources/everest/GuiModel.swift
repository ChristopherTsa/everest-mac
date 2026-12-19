import AppKit
import SwiftUI

enum Section: String, CaseIterable, Identifiable {
    case overview, profiles, lighting, displays, buttons, keyboard, system
    var id: String { rawValue }

    var title: String {
        switch self {
        case .overview: return tr("section.overview.title")
        case .profiles: return tr("section.profiles.title")
        case .lighting: return tr("lighting.title")
        case .displays: return tr("section.displays.title")
        case .buttons: return tr("section.buttons.title")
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
    /// Values shown in the dial preview (pushed by `DaemonController` in
    /// monitor mode, or sampled locally when monitor mode is off).
    @Published var liveSample = MetricsSample()
    /// Night mode is on (the state file, checked with the device status).
    @Published var nightMode = NightMode.active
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
    var previewTimer: Timer?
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
    var lastAppliedBoardSettingsAt: TimeInterval?
    let switcher = AutoSwitcher()
    /// Consecutive retries when `listen.lock` is held by another listener.
    var daemonStartRetries = 0
    /// Monotonic counter so debounced dial-settings writes ignore stale replies.
    var dialSettingsGen: UInt64 = 0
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
        // Profile actions (from D1–D4, DisplayPad, or UI Test button) route
        // through the in-process controller when the keyboard is connected, or
        // switch locally when offline.
        ActionRunner.profileHandler = { [weak self] value in
            DispatchQueue.main.async {
                guard let self else { return }
                if self.daemonRunning && self.connected {
                    ProfileRequest.post(value)
                } else if let target = ProfileRequest.resolve(value, current: self.config.selectedProfile, config: self.config) {
                    self.switchProfile(to: target)
                }
            }
        }
        previewTimer = Timer.scheduledTimer(withTimeInterval: 1.0 / 30.0, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in self?.tickPreview() }
        }
        startDaemon()
        // A profile on a Mac-rendered effect plays it from launch, not only
        // after a profile change.
        if source == .mac, !Self.snapshotMode {
            startPlayer()
        }
        profileTimer = Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in self?.pollProfile() }
        }
        pollProfile()
        NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didActivateApplicationNotification, object: nil, queue: .main
        ) { [weak self] note in
            let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication
            Task { @MainActor [weak self] in self?.frontAppChanged(app?.bundleIdentifier) }
        }
    }

    /// Follow Night Mode state for the UI (`DaemonController` suspends and
    /// resumes Mac-rendered lighting automatically on the worker thread).
    func followNightMode() {
        let night = NightMode.active
        if night != nightMode { nightMode = night }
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
        guard granted, daemonRunning else { return }
        // Restart Accessibility-gated event taps in-process without dropping
        // the active keyboard HID session.
        DaemonController.shared.restartAccessibilityTaps()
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

    func applyKeyboardState(_ ks: KeyboardState) {
        switch ks.status {
        case .sleeping:
            // Preserve the last connected state across Sleep/DarkWake so the
            // UI does not flash disconnected or an error while settling.
            return
        case .absent:
            update(\.connected, false)
            update(\.firmwareBlock, nil)
            update(\.dialSettings, nil)
            update(\.indicatorLedsOn, nil)
            update(\.gameModeOptions, nil)
            update(\.gameModeActive, nil)
            update(\.attached, tr("device.notConnected"))
            update(\.firmware, "—")
            update(\.dialMode, "—")
            return
        case .unreadable:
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

    func follow(profile p: Int) {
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
            DaemonController.shared.perform { ctx in
                ProfileSwitch.relight(profile, keyboard: ctx.keyboard)
            }
        }
    }

    func pollProfile() {
        checkAccessibility()
        // Open at login can be switched off in System Settings too: the
        // System page follows it while the window is open.
        if windowShown {
            let status = LoginItem.status
            update(\.launchAtLogin, status == .enabled)
            if status == .enabled, loginItemNote == tr("status.loginApproval") { update(\.loginItemNote, nil) }
        }
        // The dial's preview of a Mac value is only drawn while the window is
        // visible. While monitor mode is on, `DaemonController` pushes samples
        // directly via `onMetrics`.
        if windowShown, dialShowsMacValue, !config.monitorMode {
            update(\.liveSample, Metrics.latest(maxAge: 1.5))
        }
        reloadConfigIfChanged()
        followNightMode()
    }

    // MARK: - Status

    func report(_ message: String, error: Bool = false) {
        status = message
        statusIsError = error
    }

    /// True when the keyboard is connected, supported, and actively served by
    /// the in-process `DaemonController`.
    var daemonActive: Bool { daemonRunning && connected && firmwareBlock == nil }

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
