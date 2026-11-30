import AppKit
import ApplicationServices
import CoreGraphics
import Foundation

/// Executes button actions: shell commands, URLs, apps, key combos, text.
enum ActionRunner {
    /// Who switches profiles in this process: the app, or the daemon
    /// (which hands the request to the keyboard session, see `ProfileRequest`).
    nonisolated(unsafe) static var profileHandler: ((String) -> Void)?

    static func run(_ spec: ButtonAction) {
        switch spec.type {
        case .shell: runShell(spec.value)
        case .url: openURL(spec.value)
        case .open: openPath(spec.value)
        case .app: openApp(spec.value)
        case .keypress: sendKeys(spec.value)
        case .hotkeySwitch: switchKeys(spec.value)
        case .multi: MultiStep.run(spec.value)
        case .mouse: MouseAction(rawValue: spec.value)?.post()
        case .text: typeText(spec.value)
        case .profile:
            if let handler = profileHandler { handler(spec.value) } else { stderr("profile action: nobody to switch profiles here") }
        case .night: NightMode.toggle()
        case .spotify: NowPlaying.run(spec.value)
        case .noAction: break
        }
    }

    static func runShell(_ command: String) {
        guard !command.isEmpty else { return }
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/bin/zsh")
        p.arguments = ["-lc", command]
        p.standardOutput = FileHandle.nullDevice
        p.standardError = FileHandle.nullDevice
        do { try p.run() } catch { stderr("shell action failed: \(error)") }
    }

    static func openURL(_ s: String) {
        guard let url = URL(string: s) else { stderr("invalid URL '\(s)'"); return }
        NSWorkspace.shared.open(url)
    }

    static func openPath(_ s: String) {
        let url = URL(fileURLWithPath: (s as NSString).expandingTildeInPath)
        NSWorkspace.shared.open(url)
    }

    /// Launch an app, or bring it to the front with its windows if it is
    /// already running — what `open -a` does, and it works from the
    /// background daemon too (activation goes through LaunchServices).
    static func openApp(_ path: String) {
        let p = (path as NSString).expandingTildeInPath
        guard !p.isEmpty else { return }
        let task = Process()
        task.executableURL = URL(fileURLWithPath: "/usr/bin/open")
        task.arguments = ["-a", p]
        task.standardOutput = FileHandle.nullDevice
        task.standardError = FileHandle.nullDevice
        do { try task.run() } catch { stderr("app action failed: \(error)") }
    }

    // MARK: - Key simulation

    /// True when this process may post synthetic events. Without it macOS
    /// silently drops everything sent by `sendKeys`/`typeText`.
    static func accessibilityGranted(prompt: Bool = false) -> Bool {
        let key = kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String
        let options = [key: prompt] as CFDictionary
        return AXIsProcessTrustedWithOptions(options)
    }

    /// The same, asked by a new process of this binary (`everest ax-check`).
    /// A running app can keep getting the answer it got at launch after the
    /// user grants the permission (seen on macOS 27); a child process, which
    /// macOS attributes to the app as it does the listener, gets the current
    /// one. Blocks for a few milliseconds: call it off the main thread.
    static func accessibilityGrantedFresh() -> Bool {
        guard let exe = Bundle.main.executablePath else { return accessibilityGranted() }
        let p = Process()
        p.executableURL = URL(fileURLWithPath: exe)
        p.arguments = ["ax-check"]
        p.standardOutput = FileHandle.nullDevice
        p.standardError = FileHandle.nullDevice
        guard (try? p.run()) != nil else { return accessibilityGranted() }
        p.waitUntilExit()
        return p.terminationStatus == 0
    }

    private static let keyCodes: [String: CGKeyCode] = [
        "a": 0, "s": 1, "d": 2, "f": 3, "h": 4, "g": 5, "z": 6, "x": 7, "c": 8, "v": 9,
        "b": 11, "q": 12, "w": 13, "e": 14, "r": 15, "y": 16, "t": 17,
        "1": 18, "2": 19, "3": 20, "4": 21, "6": 22, "5": 23, "=": 24, "9": 25, "7": 26,
        "-": 27, "8": 28, "0": 29, "]": 30, "o": 31, "u": 32, "[": 33, "i": 34, "p": 35,
        "return": 36, "enter": 36, "l": 37, "j": 38, "'": 39, "k": 40, ";": 41, "\\": 42,
        ",": 43, "/": 44, "n": 45, "m": 46, ".": 47, "tab": 48, "space": 49, "`": 50,
        "delete": 51, "backspace": 51, "escape": 53, "esc": 53,
        "cmd": 55, "command": 55, "shift": 56, "capslock": 57, "option": 58, "alt": 58,
        "control": 59, "ctrl": 59, "rightshift": 60, "rightoption": 61, "rightcontrol": 62,
        "f1": 122, "f2": 120, "f3": 99, "f4": 118, "f5": 96, "f6": 97, "f7": 98, "f8": 100,
        "f9": 101, "f10": 109, "f11": 103, "f12": 111, "f13": 105, "f14": 107, "f15": 113,
        "f16": 106, "f17": 64, "f18": 79, "f19": 80, "f20": 90,
        "home": 115, "end": 119, "pageup": 116, "pagedown": 121, "forwarddelete": 117,
        "left": 123, "right": 124, "down": 125, "up": 126,
    ]

    /// Consumer-control keys (volume etc.) posted as system-defined events.
    private static let mediaKeys: [String: Int] = [
        "volup": 0, "voldown": 1, "mute": 7,
        "playpause": 16, "play": 16, "next": 17, "nexttrack": 17, "prev": 18, "prevtrack": 18,
    ]

    static func sendKeys(_ combo: String) {
        let parts = combo.lowercased()
            .replacingOccurrences(of: " ", with: "")
            .split(separator: "+")
            .map(String.init)
        guard !parts.isEmpty else { return }

        if parts.count == 1, let id = mediaKeys[parts[0]] {
            postMediaKey(id)
            return
        }

        guard let (code, flags) = keyCombo(parts) else {
            stderr("keypress: unknown key in '\(combo)'")
            return
        }
        guard let src = CGEventSource(stateID: .hidSystemState) else { return }
        let down = CGEvent(keyboardEventSource: src, virtualKey: code, keyDown: true)
        let up = CGEvent(keyboardEventSource: src, virtualKey: code, keyDown: false)
        down?.flags = flags
        up?.flags = flags
        down?.post(tap: .cghidEventTap)
        usleep(30_000)
        up?.post(tap: .cghidEventTap)
    }

    /// The key and modifiers of "cmd+shift+4"-style parts; nil for an
    /// unknown key name.
    static func keyCombo(_ parts: [String]) -> (CGKeyCode, CGEventFlags)? {
        var flags: CGEventFlags = []
        var keyName: String?
        for part in parts {
            switch part {
            case "cmd", "command", "meta": flags.insert(.maskCommand)
            case "shift": flags.insert(.maskShift)
            case "ctrl", "control": flags.insert(.maskControl)
            case "alt", "option", "opt": flags.insert(.maskAlternate)
            case "fn": flags.insert(.maskSecondaryFn)
            default: keyName = part
            }
        }
        guard let name = keyName, let code = keyCodes[name] else { return nil }
        return (code, flags)
    }

    /// An aux-control-button event's `data1` (`NX_SUBTYPE_AUX_CONTROL_BUTTONS`):
    /// key in the high 16 bits, then the state, `0x0A` pressed / `0x0B`
    /// released. The state used to be shifted twice, which turned
    /// play/pause (16) into key 26 and broke every media key.
    static func mediaKeyData(_ id: Int, down: Bool) -> Int {
        (id << 16) | ((down ? 0x0A : 0x0B) << 8)
    }

    static func postMediaKey(_ id: Int) {
        for isDown in [true, false] {
            guard let ev = NSEvent.otherEvent(with: .systemDefined,
                                              location: .zero,
                                              modifierFlags: NSEvent.ModifierFlags(rawValue: UInt(isDown ? 0xA00 : 0xB00)),
                                              timestamp: 0,
                                              windowNumber: 0,
                                              context: nil,
                                              subtype: 8,
                                              data1: mediaKeyData(id, down: isDown),
                                              data2: -1) else { continue }
            ev.cgEvent?.post(tap: .cghidEventTap)
        }
    }

    private static let switchLock = NSLock()
    nonisolated(unsafe) private static var switchSecond: [String: Bool] = [:]

    /// Hotkey Switch: "first|second"; each press sends the other combo
    /// (state per value, in this process).
    static func switchKeys(_ value: String) {
        let combos = HotkeySwitch.combos(value)
        let second = switchLock.withLock {
            let s = switchSecond[value] ?? false
            switchSecond[value] = !s
            return s
        }
        let combo = second ? combos.1 : combos.0
        if !combo.isEmpty { sendKeys(combo) }
    }

    static func typeText(_ text: String) {
        guard let src = CGEventSource(stateID: .hidSystemState) else { return }
        for scalar in text.unicodeScalars {
            var utf16 = Array(String(scalar).utf16)
            if let down = CGEvent(keyboardEventSource: src, virtualKey: 0, keyDown: true) {
                down.keyboardSetUnicodeString(stringLength: utf16.count, unicodeString: &utf16)
                down.post(tap: .cghidEventTap)
            }
            if let up = CGEvent(keyboardEventSource: src, virtualKey: 0, keyDown: false) {
                up.keyboardSetUnicodeString(stringLength: utf16.count, unicodeString: &utf16)
                up.post(tap: .cghidEventTap)
            }
        }
    }
}

/// The two combos of a Hotkey Switch value, "first|second".
enum HotkeySwitch {
    static func combos(_ value: String) -> (String, String) {
        let parts = value.split(separator: "|", maxSplits: 1, omittingEmptySubsequences: false).map {
            $0.trimmingCharacters(in: .whitespaces)
        }
        return (parts.first ?? "", parts.count > 1 ? parts[1] : "")
    }

    static func value(_ first: String, _ second: String) -> String { first + "|" + second }
}

/// Base Camp's mouse functions, at the pointer's position.
enum MouseAction: String, CaseIterable {
    case left, right, middle, back, forward, scrollUp = "scrollup", scrollDown = "scrolldown"

    var title: String { tr("mouse.\(rawValue)") }

    func post() {
        let at = CGEvent(source: nil)?.location ?? .zero
        let src = CGEventSource(stateID: .hidSystemState)
        switch self {
        case .scrollUp, .scrollDown:
            CGEvent(scrollWheelEvent2Source: src, units: .line, wheelCount: 1,
                    wheel1: self == .scrollUp ? 3 : -3, wheel2: 0, wheel3: 0)?.post(tap: .cghidEventTap)
        default:
            let (down, up, button): (CGEventType, CGEventType, CGMouseButton) = switch self {
            case .left: (.leftMouseDown, .leftMouseUp, .left)
            case .right: (.rightMouseDown, .rightMouseUp, .right)
            default: (.otherMouseDown, .otherMouseUp, .center)
            }
            // Other buttons by number: 2 middle, 3 back, 4 forward.
            let number: Int64 = switch self { case .back: 3; case .forward: 4; case .middle: 2; default: 0 }
            for type in [down, up] {
                guard let e = CGEvent(mouseEventSource: src, mouseType: type, mouseCursorPosition: at, mouseButton: button) else { continue }
                if number > 1 { e.setIntegerValueField(.mouseEventButtonNumber, value: number) }
                e.post(tap: .cghidEventTap)
                usleep(20_000)
            }
        }
    }
}

/// One step of a Multi Action: an action, or a pause ("delay", value in ms).
struct MultiStep: Codable, Equatable, Identifiable {
    var type: String
    var value: String
    var id = UUID()

    enum CodingKeys: String, CodingKey { case type, value }

    static let delay = "delay"

    init(type: String, value: String) {
        self.type = type
        self.value = value
    }

    var action: ButtonAction? {
        guard type != Self.delay, let kind = ActionKind(rawValue: type), kind != .multi, kind != .noAction else { return nil }
        return ButtonAction(type: kind, value: value)
    }

    static func steps(_ value: String) -> [MultiStep] {
        (value.data(using: .utf8)).flatMap { try? JSONDecoder().decode([MultiStep].self, from: $0) } ?? []
    }

    static func value(_ steps: [MultiStep]) -> String {
        (try? JSONEncoder().encode(steps)).flatMap { String(data: $0, encoding: .utf8) } ?? "[]"
    }

    private static let queue = DispatchQueue(label: "everest.multi-action")

    /// The steps in order, off the caller's thread (a long pause must not
    /// hold the keyboard loop), 80 ms apart so each lands before the next.
    static func run(_ value: String) {
        let steps = steps(value)
        queue.async {
            for step in steps {
                if step.type == delay {
                    usleep(useconds_t(min(60_000, max(0, Int(step.value) ?? 0))) * 1000)
                } else if let a = step.action {
                    ActionRunner.run(a)
                    usleep(80_000)
                }
            }
        }
    }
}
