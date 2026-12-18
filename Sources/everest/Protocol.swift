import Foundation

/// Everest Max wire protocol (vendor interface 3, 64-byte packets).
/// Reverse-engineered by the BaseCamp-Linux project and re-verified against
/// this unit. Byte offsets below are documented so the packet dumps in the
/// code stay readable.
enum Proto {
    static let packetSize = 64

    /// How long SDKDLL waits for a command's reply (its callers of
    /// `FUN_1000be60`; 600 ms when they pass none).
    static func replyTimeout(for packet: [UInt8]) -> TimeInterval {
        guard packet.count >= 4 else { return 0.6 }
        switch (packet[0], packet[1]) {
        case (0x14, 0x00): return 0.95          // SwitchProfile
        case (0x13, 0x55): return 1.3           // SaveFlash
        case (0x13, 0x40): return 12            // ResetFlash
        case (0x13, 0x41), (0x13, 0x42): return 5   // ResetMMDockPic / ResetNumpadPic
        case (0x11, 0x14) where packet[3] == 0x01: return 2.8   // SetExtendInfo
        default: return 0.6                     // effects (14 2C, 14 A0…), the rest
        }
    }

    /// SDKDLL SwitchToCustomizeEffect: `14 2C 0A 00 FF <brightness>`, the
    /// rest of the packet 0xFF (memset 0xff), not zeros.
    static func switchToCustomize(brightness: UInt8) -> [UInt8] {
        var p = [UInt8](repeating: 0xFF, count: packetSize)
        p[0] = 0x14; p[1] = 0x2C; p[2] = 0x0A; p[3] = 0x00; p[4] = 0xFF; p[5] = brightness
        return p
    }

    static func packet(_ bytes: [UInt8], at: [Int: [UInt8]] = [:]) -> [UInt8] {
        var p = [UInt8](repeating: 0, count: packetSize)
        for (i, b) in bytes.enumerated() where i < packetSize { p[i] = b }
        for (offset, vals) in at {
            for (i, b) in vals.enumerated() where offset + i < packetSize { p[offset + i] = b }
        }
        return p
    }

    // MARK: - Session

    /// Keepalive / state read. The reply carries button events and the current
    /// display configuration (device bytes at 7..9, dial mode at 10).
    static var keepalive: [UInt8] { packet([0x11, 0x14]) }
    /// Interface re-init.
    static var reinit: [UInt8] { packet([0x11, 0x12]) }

    // MARK: - Clock

    /// 11 80 00 00 01 — announce a time update.
    static var timeAnnounce: [UInt8] { packet([0x11, 0x80, 0x00, 0x00, 0x01]) }
    /// 11 84 00 00 — open the time sync.
    static var timeOpen: [UInt8] { packet([0x11, 0x84, 0x00, 0x00]) }

    /// 11 84 00 01 00 00 MM DD HH MM SS STYLE
    /// SDKDLL SetClockInfo (`FUN_100093c0`): the hour is always 0–23; byte 12
    /// turns the 12-hour display on.
    static func timeSet(month: UInt8, day: UInt8, hour: UInt8, minute: UInt8, second: UInt8, style: UInt8,
                        twelveHour: Bool = false) -> [UInt8] {
        packet([0x11, 0x84, 0x00, 0x01, 0x00, 0x00, month, day, hour, minute, second, style, twelveHour ? 1 : 0])
    }

    // MARK: - Monitor values

    /// 11 81 <index> 00 <value>. index: 0 cpu, 1 gpu, 2 hdd, 3 network MB/s, 4 ram.
    /// SDKDLL SetPCInfo: `11 81 <index> 00 <value lo> <value hi>`; indexes
    /// 0–4 (CPU, GPU, disk, network, RAM) are clamped to 100, 5 (APM) to 999.
    static func metric(index: UInt8, value: Int) -> [UInt8] {
        let v = UInt16(max(0, min(index == 5 ? 999 : 100, value)))
        return packet([0x11, 0x81, index, 0x00, UInt8(v & 0xFF), UInt8(v >> 8)])
    }

    /// 11 83 00 00 <level> — volume readout on the dial.
    static func volume(level: UInt8) -> [UInt8] {
        packet([0x11, 0x83, 0x00, 0x00, level])
    }

    /// SDKDLL GetEffectContent: `11 01 00 01 <profile 1…5> <slot 0…8>`; the
    /// reply holds that slot's EffData from byte 6.
    static func effectContent(profile: UInt8, slot: UInt8) -> [UInt8] {
        packet([0x11, 0x01, 0x00, 0x01, profile, slot])
    }

    /// The dial's Volume and Brightness menus (`11 14` byMMDockMenuIndex).
    static let volumeMenu: UInt8 = 0x41
    static let brightnessMenu: UInt8 = 0x51

    /// EffData byLightness (reply byte 9) as a percent (0…100). Normal writes
    /// and full firmware 57.24.20 store 0…100 directly; a mismatched older
    /// Media Dock (e.g. 57.22.18) sets bit 7 (`0x80 | percent`), so masking
    /// `& 0x7F` decodes both.
    static func effectLightness(_ reply: [UInt8]) -> Int? {
        guard reply.count > 9, reply[0] == 0x11, reply[1] == 0x01 else { return nil }
        let v = Int(reply[9] & 0x7F)
        return v <= 100 ? v : nil
    }

    // MARK: - Main display mode

    enum MainMode: String, CaseIterable {
        case image, clock, stopwatch, timer, volume, brightness, cpu, gpu, hd, network, ram, apm

        /// Byte 10's display nibble (Base Camp's screensaver types), screensaver
        /// bit on.
        var menuByte: UInt8 {
            switch self {
            case .image: return 0x01
            case .clock: return 0x11
            case .stopwatch: return 0x31
            case .timer: return 0x41
            case .volume: return 0x71
            case .brightness: return 0x81
            case .cpu: return 0x91
            case .gpu: return 0xA1
            case .hd: return 0xB1
            case .network: return 0xC1
            case .ram: return 0xD1
            case .apm: return 0xE1
            }
        }

        func menuByte(digitalClock: Bool) -> UInt8 {
            if self == .clock && digitalClock { return 0x21 }
            return menuByte
        }
    }

    /// Full mode-switch packet (11 14 with the write flag and the device's own
    /// bytes echoed back — the firmware rejects foreign values there).
    static func modeSwitch(deviceBytes: [UInt8], mode: MainMode, digitalClock: Bool = false) -> [UInt8] {
        var p = [UInt8](repeating: 0, count: packetSize)
        p[0] = 0x11; p[1] = 0x14
        p[3] = 0x01; p[4] = 0x02; p[5] = 0xFF
        let db = deviceBytes.count == 3 ? deviceBytes : [0xF3, 0xCC, 0x23]
        p[7] = db[0]; p[8] = db[1]; p[9] = db[2]
        // Low bit: the screensaver (the Mountain logo after 30 s), off.
        p[10] = mode.menuByte(digitalClock: digitalClock) & ~screensaverBit
        p[11] = 0x1E; p[13] = 0x1E; p[15] = 0x01
        p[16] = 0x12; p[17] = 0x13; p[18] = 0x14; p[19] = 0x15
        p[20] = 0x02; p[22] = 0x32
        return p
    }

    /// Byte 10 (FW_EXTEND_INFO byMMDockScreenSetup): high nibble = what the
    /// dial shows, bit 0 = screensaver on, bit 1 = turn-off on
    /// (BaseCamp-Linux, verified there).
    static let screensaverBit: UInt8 = 0x01
    static let turnOffBit: UInt8 = 0x02

    /// `11 14 00 01 <29 bytes>` (SDKDLL `SetExtendInfo`) built from the block
    /// the keyboard reported, so only what `change` touches differs. Bytes 4
    /// (`byMMDockPlug`) and 20 (`byNumpadPlug`) are attached-side bitmasks
    /// (`0x01` right, `0x02` left) and are echoed verbatim as reported:
    /// forcing byte 4 to `0x02` on a right-side dial broke `byMMDockBrightness`.
    static func settingsWrite(from settings: [UInt8], _ change: (inout [UInt8]) -> Void) -> [UInt8]? {
        guard settings.count >= 33, settings[0] == 0x11, settings[1] == 0x14 else { return nil }
        var p = [UInt8](repeating: 0, count: packetSize)
        p[0] = 0x11; p[1] = 0x14; p[3] = 0x01
        for i in 4..<33 { p[i] = settings[i] }
        change(&p)
        // SDKDLL SetExtendInfo's checks (FUN at 0x4913): the screensaver and
        // turn-off delays (bytes 11–12, 13–14, LE) at most 1800 s, the
        // double-click time (byte 22) at most 200, a menu (byte 5) and a
        // profile list (15–19) without a zero or two bytes on the same
        // profile (low nibble): those it refuses.
        func clampLE(_ i: Int, _ maxValue: Int) {
            let v = Int(p[i]) | (Int(p[i + 1]) << 8)
            if v > maxValue { p[i] = UInt8(maxValue & 0xFF); p[i + 1] = UInt8(maxValue >> 8) }
        }
        clampLE(11, 1800)
        clampLE(13, 1800)
        p[22] = min(p[22], 200)
        guard p[5] != 0 else { return nil }
        let list = Array(p[15...19])
        guard !list.contains(0), Set(list.map { $0 & 0x0F }).count == list.count else { return nil }
        return p
    }

    /// The dial switched to `mode` on top of what the keyboard reported:
    /// the display nibble changes while the low bits (screensaver, turn-off)
    /// and every other byte stay.
    static func modeWrite(from settings: [UInt8], mode: MainMode, digitalClock: Bool = false) -> [UInt8]? {
        settingsWrite(from: settings) { p in
            p[10] = (mode.menuByte(digitalClock: digitalClock) & 0xF0) | (p[10] & 0x0F)
        }
    }

    /// Dial hardware settings write (`11 14 00 01`) preserving plugged flags,
    /// current dial display nibble, dock profile list, and per-profile display
    /// brightness bytes. Returns nil when `menuMask` is 0 (rejected by SDKDLL).
    static func dialSettingsWrite(from settings: [UInt8], _ dial: DialSettings) -> [UInt8]? {
        guard dial.menuMask != 0 else { return nil }
        return settingsWrite(from: settings) { p in
            p[5] = dial.menuMask
            p[7] = dial.menuColor.r
            p[8] = dial.menuColor.g
            p[9] = dial.menuColor.b
            var low = p[10] & 0x0F
            if dial.screensaverEnabled { low |= screensaverBit } else { low &= ~screensaverBit }
            if dial.turnOffEnabled { low |= turnOffBit } else { low &= ~turnOffBit }
            p[10] = (p[10] & 0xF0) | low
            let ss = max(1, min(1800, dial.screensaverSeconds))
            p[11] = UInt8(ss & 0xFF)
            p[12] = UInt8(ss >> 8)
            let to = max(1, min(1800, dial.turnOffSeconds))
            p[13] = UInt8(to & 0xFF)
            p[14] = UInt8(to >> 8)
            p[22] = UInt8(max(0, min(200, dial.doubleClickSpeed)))
        }
    }

    /// Bytes 15–19 (byMMDockShowProfile): one byte per profile, what the
    /// dial's Profile menu lists. Factory value `01 12 13 14 15`.
    static let dockProfilesRange = 15...19

    /// The `11 14` settings write with new display brightness bytes (SDKDLL
    /// `SetExtendInfo`): built from the block the keyboard reported, with bytes
    /// 23–32 set. They are five `(dial, numpad)` pairs, one per hardware profile
    /// (1–5): `00` = follow the lighting brightness, `80 | v` = fixed `v` %
    /// (`0`/`25`/`50`/`75`/`100`, quantised to `0x80`/`0x99`/`0xB2`/`0xCB`/`0xE4`).
    /// Base Camp writes `80 80` when a profile's lighting is Off. Bytes 4 and 20
    /// (`byMMDockPlug` / `byNumpadPlug` side bitmasks: `0x01` right, `0x02` left)
    /// must be kept verbatim as reported by the keyboard. A settings write, not
    /// a picture or sector write; no SaveFlash follows it.
    static func displayBrightness(from settings: [UInt8], bytes: [UInt8]) -> [UInt8]? {
        // Any dial mode: the write keeps byte 10 as read.
        guard bytes.count == 10 else { return nil }
        return settingsWrite(from: settings) { p in
            for i in 0..<10 { p[23 + i] = bytes[i] }
        }
    }

    static func displayBrightness(from settings: [UInt8], byte: UInt8) -> [UInt8]? {
        displayBrightness(from: settings, bytes: [UInt8](repeating: byte, count: 10))
    }

    /// Ten `exBrightness` bytes (23–32): five `(dial, numpad)` pairs for
    /// hardware profiles 1–5.
    static func displayBrightnessBytes(for cfg: Config) -> [UInt8] {
        (1...5).flatMap { id -> [UInt8] in
            guard let i = cfg.profileIndex(id) else {
                return [displaysFollowLighting, displaysFollowLighting]
            }
            let p = cfg.profiles[i]
            return [p.dialDisplayByte, p.numpadDisplayByte]
        }
    }

    /// The display brightness byte a settings block holds, when all ten are
    /// the same.
    static func displayBytes(_ settings: [UInt8]) -> UInt8? {
        guard settings.count >= 33, settings[0] == 0x11, settings[1] == 0x14 else { return nil }
        let b = settings[23]
        return settings[23...32].allSatisfy { $0 == b } ? b : nil
    }

    /// The `11 14` settings write setting one profile's `(dial, numpad)` display
    /// brightness pair in `exBrightness` (bytes 23–32, two bytes per profile 1–5):
    /// `0x00` follows keyboard lighting; `0x80` = 0 % (physically off);
    /// `0x99`/`0xB2`/`0xCB`/`0xE4` = fixed 25/50/75/100 %.
    static func profileDisplayBrightness(from settings: [UInt8], profile: Int,
                                         dial: UInt8, numpad: UInt8) -> [UInt8]? {
        guard (1...5).contains(profile) else { return nil }
        let base = 23 + (profile - 1) * 2
        return settingsWrite(from: settings) { p in
            p[base] = dial
            p[base + 1] = numpad
        }
    }

    /// Quantise a fixed display brightness percent (0…100) to SDKDLL's steps
    /// (`SetExtendInfo`, `0x80`/`0x99`/`0xB2`/`0xCB`/`0xE4`), or `0x00` when nil.
    static func displayBrightnessByte(percent: Int?) -> UInt8 {
        guard let percent else { return displaysFollowLighting }
        let p = max(0, min(100, percent))
        if p < 12 { return 0x80 }
        if p < 37 { return 0x99 }
        if p < 62 { return 0xB2 }
        if p < 87 { return 0xCB }
        return 0xE4
    }

    /// Display brightness bytes: dark (fixed 0 %), or following the lighting
    /// as the mode switch above leaves them.
    static let displaysOff: UInt8 = 0x80
    static let displaysFollowLighting: UInt8 = 0x00

    /// 13 41 00 00 01 — reset the dial picture to the factory logo.
    static var resetDial: [UInt8] { packet([0x13, 0x41, 0x00, 0x00, 0x01]) }

    // MARK: - Button icons and flash actions

    /// SDKDLL `SetLaunchContent` (`FUN_1000bd30`): `17 <key id> <total_len>
    /// 00 <type> <command>`. The key id is Base Camp's DLLKeyId: D1 0xAA,
    /// D2 0xAB, D3 0xAC, D4 0xAD (EverestDataHelper key table). A key keeps
    /// its factory function — and shows that function's factory icon instead
    /// of an uploaded picture — until it gets launch content of its own.
    /// (This used to write 0xAA for every key, after `12 08 00 <key+1>`,
    /// which is SetSyncAcrossProfiles, not a slot select: D2–D4 never got
    /// theirs.) type: 0x02 url/browser, 0x04 shell.
    static func dKeyID(button: Int) -> UInt8 { 0xAA + UInt8(button) }

    static func actionData(button: Int = 0, _ command: String, type: UInt8) -> [UInt8] {
        let bytes = Array(command.utf8.prefix(55))
        var p = [UInt8](repeating: 0, count: packetSize)
        p[0] = 0x17; p[1] = dKeyID(button: button)
        p[2] = UInt8(1 + bytes.count)
        p[3] = 0x00
        p[4] = type
        for (i, b) in bytes.enumerated() { p[5 + i] = b }
        return p
    }

    // MARK: - RGB

    /// 13 55 00 00 06 — commit custom lighting to flash slot 6.
    static var rgbPersist: [UInt8] { packet([0x13, 0x55, 0x00, 0x00, 0x06]) }

    // MARK: - Recovery (SDKDLL exports)

    /// 13 40 00 00 <arg> — ResetFlash.
    static func resetFlash(_ arg: UInt8) -> [UInt8] { packet([0x13, 0x40, 0x00, 0x00, arg]) }
    /// 13 41 00 00 <arg> — ResetMMDockPic (dial picture).
    static func resetDockPic(_ arg: UInt8) -> [UInt8] { packet([0x13, 0x41, 0x00, 0x00, arg]) }
    /// 13 42 00 00 <slot1> … <slot5> — ResetNumpadPic: one key bitmap per
    /// image slot (bit n = Dn+1; 0x0f = all four keys).
    static func resetNumpadPics(_ bitmap: UInt8, slot: Int = 1) -> [UInt8] {
        var p = packet([0x13, 0x42, 0x00, 0x00])
        p[4 + max(0, min(4, slot - 1))] = bitmap
        return p
    }

    // MARK: - Key remapping (protocol doc §4)

    /// 14 20 <key> 00 <newkey> — redefine a key on the current profile.
    /// Key codes are physical matrix positions (see KeyCodes).
    static func remapKey(_ key: UInt8, to newKey: UInt8) -> [UInt8] {
        packet([0x14, 0x20, key, 0x00, newKey])
    }

    /// 14 21 <key> 00 <newkey> <modifiers> — remap with modifier bitmask.
    static func remapKeyWithModifiers(_ key: UInt8, to newKey: UInt8, modifiers: UInt8) -> [UInt8] {
        packet([0x14, 0x21, key, 0x00, newKey, modifiers])
    }

    // MARK: - Board settings (`12 06`–`12 09`)

    static let settingGameMode: UInt8 = 0x06
    static let settingIndicatorLed: UInt8 = 0x07
    static let settingSyncAcrossProfiles: UInt8 = 0x08
    static let settingGameModeStatus: UInt8 = 0x09

    /// `12 <sub> 00 00` — read a persistent keyboard setting.
    static func settingRead(_ sub: UInt8) -> [UInt8] {
        packet([0x12, sub, 0x00, 0x00])
    }

    /// `12 <sub> 00 01 <value>` — write a persistent keyboard setting.
    static func settingWrite(_ sub: UInt8, value: UInt8) -> [UInt8] {
        packet([0x12, sub, 0x00, 0x01, value])
    }

    /// Reply value byte from `12 <sub> 00 00 <value>`, ignoring write echoes (`00 01`).
    static func settingReplyValue(in packet: [UInt8], sub: UInt8) -> UInt8? {
        guard packet.count >= 5, packet[0] == 0x12, packet[1] == sub,
              packet[2] == 0x00, packet[3] == 0x00 else { return nil }
        return packet[4]
    }

    // MARK: - Image upload (feature reports)

    /// `aa 55 21 <dest>` — set the image destination. 0x03 dial, 0x04 display keys.
    static func destSelect(dest: UInt8) -> [UInt8] { [0xAA, 0x55, 0x21, dest] }
    /// `aa 55 22 00` — confirm/query the current destination.
    static let destQuery: [UInt8] = [0xAA, 0x55, 0x22, 0x00]
    /// `aa 55 7f` — the SDK's device reset (SDKDLL ResetDevice).
    static func deviceReset() -> [UInt8] { [0xAA, 0x55, 0x7F] }
    /// `1d 00` — abort / reset a failed picture transfer (SDKDLL `FUN_1000a1c0`).
    static var picCancel: [UInt8] { packet([0x1D, 0x00]) }

    /// Compute the 16-bit wrapping checksum for a picture upload, mirroring
    /// SDKDLL (`FUN_1000cfc0`): if the sum is 0 (e.g. a solid black image),
    /// increment a byte by 1 so the checksum becomes 1. The firmware treats
    /// checksum 0 as "no custom image" and keeps showing the factory icon.
    static func prepareImagePayload(_ image: [UInt8]) -> (data: [UInt8], checksum: UInt16) {
        var data = image
        var chk: UInt16 = 0
        for b in data { chk &+= UInt16(b) }
        if chk == 0, let i = data.firstIndex(where: { $0 < 0xFF }) {
            data[i] &+= 1
            chk = 1
        }
        return (data, chk)
    }

    /// Parsed feature-report reply to a picture chunk (`aa 55 10 <status>
    /// <received:3 LE> <chk:2 LE> <commit>`). Per SDKDLL `FUN_1000c710`:
    /// status `0xFA` = OK, `0xFB` = busy, `0xFC` = fast-OK, `0xFE` = error;
    /// on the last chunk bytes 7–8 echo the 16-bit checksum and byte 9 is
    /// `0xFA` when the flash commit succeeded.
    struct TransferAck: Equatable {
        let status: UInt8
        let received: Int
        let checksum: UInt16
        let commit: UInt8

        var isOk: Bool { status == 0xFA }
        var isBusy: Bool { status == 0xFB }
        var isFastOk: Bool { status == 0xFC }
        var isError: Bool { status == 0xFE }

        func isCommitted(expectedChecksum: UInt16) -> Bool {
            status == 0xFA && checksum == expectedChecksum && commit == 0xFA
        }
    }

    static func parseTransferAck(_ r: [UInt8]) -> TransferAck? {
        guard r.count >= 10, r[0] == 0xAA, r[1] == 0x55, r[2] == 0x10 else { return nil }
        let received = Int(r[4]) | (Int(r[5]) << 8) | (Int(r[6]) << 16)
        let checksum = UInt16(r[7]) | (UInt16(r[8]) << 8)
        return TransferAck(status: r[3], received: received, checksum: checksum, commit: r[9])
    }

    /// `aa 55 10 sl sm sh clow chigh 00 00 02 profile ledno` (§6.4).
    /// size is little-endian 3 bytes; `ledno` is the 0-based target (D1 = 0;
    /// the dial uses 0) and `profile` the image slot — per the Windows capture.
    static func uploadDescriptor(size: Int, checksum: UInt16, profile: UInt8, ledno: UInt8) -> [UInt8] {
        [0xAA, 0x55, 0x10,
         UInt8(size & 0xFF), UInt8((size >> 8) & 0xFF), UInt8((size >> 16) & 0xFF),
         UInt8(checksum & 0xFF), UInt8(checksum >> 8),
         0x00, 0x00, 0x02, profile, ledno]
    }
}

/// Top-level dial menus controlled by `FW_EXTEND_INFO.byMMDockShowMenu` (bit `0..7`).
enum DialMenu: UInt8, CaseIterable, Identifiable {
    case clock = 0
    case profile = 1
    case lighting = 2
    case volume = 3
    case brightness = 4
    case pcInfo = 5
    case apm = 6
    case custom = 7

    var id: UInt8 { rawValue }
    var bit: UInt8 { 1 << rawValue }
}

/// Dial hardware configuration decoded from / written to `11 14` (`FW_EXTEND_INFO`).
struct DialSettings: Equatable, Codable {
    var menuMask: UInt8
    var menuColor: RGB
    var screensaverEnabled: Bool
    var turnOffEnabled: Bool
    var screensaverSeconds: Int
    var turnOffSeconds: Int
    var doubleClickSpeed: Int

    func isEnabled(_ menu: DialMenu) -> Bool {
        menuMask & menu.bit != 0
    }

    func clamped() -> DialSettings {
        var copy = self
        if copy.menuMask == 0 { copy.menuMask = 0x01 }
        copy.screensaverSeconds = max(1, min(1800, copy.screensaverSeconds))
        copy.turnOffSeconds = max(1, min(1800, copy.turnOffSeconds))
        copy.doubleClickSpeed = max(0, min(200, copy.doubleClickSpeed))
        return copy
    }
}

/// Key combinations blocked while Game Mode (`Fn + Pause` / `12 09`) is active (`12 06`).
struct GameModeOptions: OptionSet, Equatable {
    let rawValue: UInt8

    static let shiftTab = GameModeOptions(rawValue: 1 << 0)
    static let altF4 = GameModeOptions(rawValue: 1 << 1)
    static let winKey = GameModeOptions(rawValue: 1 << 2)
    static let altTab = GameModeOptions(rawValue: 1 << 3)
}

/// The keyboard's current report (reply to the 0x11 0x14 keepalive).
struct DeviceState {
    let raw: [UInt8]

    init(raw: [UInt8]) {
        self.raw = raw
    }

    /// Bytes 7..9 — the firmware's own configuration cipher, echoed back when
    /// switching display modes.
    var deviceBytes: [UInt8] {
        let b = Array(raw[7..<10])
        return b.contains(where: { $0 != 0 }) ? b : [0xF3, 0xCC, 0x23]
    }

    /// Byte 10 — current dial menu (0x01 image, 0x11 clock, ...).
    var modeByte: UInt8 { raw.count > 10 ? raw[10] : 0x00 }
    /// The dial mode the keyboard is on, nil for a byte this code does not know.
    /// Matched on the high nibble: the low bits are the screensaver and
    /// turn-off switches, not the mode.
    /// Base Camp's display nibbles: 0 image, 1 and 2 clock, 3 stopwatch,
    /// 4 timer, 7 volume, 8 brightness, 9–D PC info, E APM.
    var mainMode: Proto.MainMode? {
        if modeByte & 0xF0 == 0x20 { return .clock }
        return Proto.MainMode.allCases.first { $0.menuByte & 0xF0 == modeByte & 0xF0 }
    }

    /// Name of the dial's display, nil for a nibble this code does not know.
    var knownDialMenuName: String? { mainMode?.rawValue }
    /// What the dial's Profile menu lists (bytes 15–19).
    var dockProfiles: [UInt8] { raw.count > 19 ? Array(raw[Proto.dockProfilesRange]) : [] }

    /// FW_EXTEND_INFO (from the Windows SDK, offsets documented by the
    /// BaseCamp-Linux probe): the keyboard's own account of what is attached.
    /// The 29-byte body starts at byte 4.
    private var body: ArraySlice<UInt8> { raw.count >= 33 ? raw[4..<33] : raw[0..<0] }

    var mmDockPlugged: Bool { body.count > 0 && body[body.startIndex] != 0 }
    var numpadPlugged: Bool { body.count > 16 && body[body.startIndex + 16] != 0 }

    /// The sides the numpad and the dock are attached to (`byNumpadPlug`,
    /// `byMMDockPlug`: bit 0 right, bit 1 left, as Base Camp reads them).
    /// A module that is not attached (`00`) is marked so, and not drawn.
    var arrangement: LedLayout.Arrangement? {
        guard raw.count >= 33, raw[0] == 0x11, raw[1] == 0x14 else { return nil }
        func left(_ b: UInt8) -> Bool { b & 0x02 != 0 && b & 0x01 == 0 }
        return LedLayout.Arrangement(numpadLeft: left(body[body.startIndex + 16]),
                                     dockLeft: left(body[body.startIndex]),
                                     numpadAttached: numpadPlugged, dockAttached: mmDockPlugged)
    }
    /// body[7..9] as little-endian u16.
    var screensaverSeconds: Int {
        guard body.count > 9 else { return 0 }
        return Int(body[body.startIndex + 7]) | (Int(body[body.startIndex + 8]) << 8)
    }
    var turnOffSeconds: Int {
        guard body.count > 11 else { return 0 }
        return Int(body[body.startIndex + 9]) | (Int(body[body.startIndex + 10]) << 8)
    }

    var dialSettings: DialSettings? {
        guard raw.count >= 33, raw[0] == 0x11, raw[1] == 0x14 else { return nil }
        return DialSettings(
            menuMask: raw[5],
            menuColor: RGB(r: raw[7], g: raw[8], b: raw[9]),
            screensaverEnabled: (raw[10] & Proto.screensaverBit) != 0,
            turnOffEnabled: (raw[10] & Proto.turnOffBit) != 0,
            screensaverSeconds: screensaverSeconds,
            turnOffSeconds: turnOffSeconds,
            doubleClickSpeed: Int(raw[22])
        ).clamped()
    }

    var attachedSummary: String {
        let dock = mmDockPlugged, numpad = numpadPlugged
        switch (dock, numpad) {
        case (true, true): return "numpad + media dock (full Everest Max)"
        case (true, false): return "media dock only"
        case (false, true): return "numpad only"
        case (false, false): return "base only (Everest Core)"
        }
    }

    /// Button byte in a 0x01 event report: bits for D1..D4 on offset 42.
    static func pressedButton(in packet: [UInt8]) -> Int? {
        guard packet.count > 42, packet[0] == 0x01 else { return nil }
        // A bit per key (D1 0x02 … D4 0x10); two pressed at once used to
        // give nil. The lowest key wins.
        let bits = packet[42]
        return (0..<4).first { bits & (0x02 << UInt8($0)) != 0 }
    }
}
