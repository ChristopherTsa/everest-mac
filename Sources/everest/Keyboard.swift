import Foundation

/// High-level operations on the keyboard. Every method is synchronous and
/// leaves the HID session usable for the next call.
final class Keyboard {
    let transport: Transport
    /// Firmware layout code, read by `wake()`.
    private(set) var layoutCode: Int?
    /// Firmware version byte (BCD-like: 0x57 is firmware 57), read at open.
    private(set) var firmwareVersion: UInt8?

    /// The only firmware this code has been tested on. Anything else — older
    /// *or* newer — is refused: the picture and flash protocol is the same
    /// one the firmware update uses, and a wrong guess could brick a keyboard.
    static let supportedFirmware: UInt8 = 0x57

    static func isSupported(firmware: UInt8) -> Bool { firmware == supportedFirmware }

    /// Why a keyboard was not opened.
    enum OpenError: Error, CustomStringConvertible, LocalizedError {
        case unsupportedFirmware(UInt8)
        /// The keyboard did not say which firmware it runs: not trusted.
        case firmwareUnreadable

        var description: String {
            switch self {
            case .unsupportedFirmware(let v):
                return "firmware \(String(format: "%x", v)) is not supported (tested: \(String(format: "%x", Keyboard.supportedFirmware))) — "
                    + "update the keyboard with Mountain's Base Camp on Windows, then reconnect it"
            case .firmwareUnreadable:
                return "the keyboard did not report its firmware version, so it is left alone"
            }
        }

        var errorDescription: String? { description }
    }

    /// Opens the keyboard **only if it runs the tested firmware**; otherwise
    /// throws without sending anything but read-only queries (`11 12`, `11 00`).
    /// `allowUnsupported` is for read-only callers that must be able to
    /// report the version (the status display, `everest info`).
    init(allowUnsupported: Bool = false) throws {
        transport = try Transport()
        do {
            try verifyFirmware(allowUnsupported: allowUnsupported)
        } catch {
            transport.close()
            throw error
        }
    }

    private func verifyFirmware(allowUnsupported: Bool) throws {
        wake()
        var version: UInt8?
        for _ in 0..<3 where version == nil {
            transport.flush()
            try? transport.write(Proto.packet([0x11, 0x00]))
            if let r = waitReply(0x00, timeout: 0.8), r.count > 4 { version = r[4] }
        }
        firmwareVersion = version
        if allowUnsupported { return }
        guard let version else { throw OpenError.firmwareUnreadable }
        guard Keyboard.isSupported(firmware: version) else { throw OpenError.unsupportedFirmware(version) }
    }

    func close() { transport.close() }

    /// The answer to command `0x11 <cmd>`. The keyboard sends every answer to
    /// every program that has the HID device open (the daemon's keep-alives
    /// included), so the next packet is not necessarily the one asked for.
    /// Key and dial event reports (`01 …`, D1–D4 presses) that arrived
    /// while a command waited for its reply: kept for the daemon's loop
    /// (`takeHeldEvent`) instead of being dropped with the other packets.
    private var heldEvents: [[UInt8]] = []

    /// The next packet that is not an event report, holding events aside.
    func readPacket(timeout: TimeInterval) -> [UInt8]? {
        let deadline = Date().addingTimeInterval(timeout)
        repeat {
            guard let p = transport.read(timeout: max(0.01, deadline.timeIntervalSinceNow)) else { return nil }
            guard p.first == 0x01 else { return p }
            if heldEvents.count < 64 { heldEvents.append(p) }
        } while Date() < deadline
        return nil
    }

    func takeHeldEvent() -> [UInt8]? {
        heldEvents.isEmpty ? nil : heldEvents.removeFirst()
    }

    func waitReply(_ cmd: UInt8, timeout: TimeInterval) -> [UInt8]? {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            guard let p = readPacket(timeout: max(0.05, deadline.timeIntervalSinceNow)) else { return nil }
            if p.count > 1, p[0] == 0x11, p[1] == cmd { return p }
        }
        return nil
    }

    // MARK: - Session helpers

    /// Wake the vendor channel: the firmware answers 11 12/11 14 once ready.
    func wake() {
        try? transport.write(Proto.reinit)
        // The `11 12` answer carries the layout code at byte 4 (GetFWLayout).
        if let p = waitReply(0x12, timeout: 0.6), p.count > 4 { layoutCode = Int(p[4]) }
        try? transport.write(Proto.keepalive)
        _ = readPacket(timeout: 0.3)
        transport.flush()
    }

    /// Ask for the current state packet (reply to the keepalive). Button
    /// events (0x01) and display-refresh notifications (ff aa) share the
    /// channel, so skip them until the real answer turns up.
    func state() -> DeviceState? {
        try? transport.write(Proto.keepalive)
        let deadline = Date().addingTimeInterval(1.0)
        while Date() < deadline {
            guard let p = readPacket(timeout: 0.4) else { return nil }
            if p[0] == 0x11 && p.count > 3 && p[1] == 0x14 && p[3] == 0x00 { return DeviceState(raw: p) }
            // 0x01 = button/key event, 0xff 0xaa = display refreshed
        }
        return nil
    }

    // MARK: - Clock

    func setTime(style: UInt8, twelveHour: Bool, date: Date = Date()) {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = TimeZone.current
        let c = cal.dateComponents([.month, .day, .hour, .minute, .second], from: date)
        let hour = c.hour ?? 0
        try? transport.write(Proto.timeAnnounce)
        _ = readPacket(timeout: 0.3)
        try? transport.write(Proto.timeOpen)
        _ = readPacket(timeout: 0.3)
        try? transport.write(Proto.timeSet(month: UInt8(c.month ?? 1), day: UInt8(c.day ?? 1),
                                           hour: UInt8(hour), minute: UInt8(c.minute ?? 0),
                                           second: UInt8(c.second ?? 0), style: style,
                                           twelveHour: twelveHour))
        _ = readPacket(timeout: 0.3)
    }

    // MARK: - Main display

    /// Switch the dial on top of the settings the keyboard reports (profile
    /// list, timers, brightness kept); the fixed template only when the
    /// keyboard does not answer `11 14`.
    func setMainMode(_ mode: Proto.MainMode, digitalClock: Bool = false) {
        let current = state()
        let packet = current.flatMap { Proto.modeWrite(from: $0.raw, mode: mode, digitalClock: digitalClock) }
            ?? Proto.modeSwitch(deviceBytes: current?.deviceBytes ?? [0xF3, 0xCC, 0x23], mode: mode, digitalClock: digitalClock)
        send(packet)   // SetExtendInfo: up to 2.8 s, as SDKDLL
    }

    /// Write the dial's Profile-menu bytes (15–19), everything else as read.
    /// Returns the bytes the keyboard reports afterwards.
    func setDockProfiles(_ bytes: [UInt8]) -> [UInt8]? {
        guard bytes.count == 5, let raw = state()?.raw,
              let p = Proto.settingsWrite(from: raw, { p in
                  for (i, b) in zip(Proto.dockProfilesRange, bytes) { p[i] = b }
              }) else { return nil }
        try? transport.write(p)
        // The keyboard takes up to a few seconds to apply a settings write.
        let deadline = Date().addingTimeInterval(3)
        while Date() < deadline {
            Thread.sleep(forTimeInterval: 0.3)
            if let s = state(), s.dockProfiles == bytes { return s.dockProfiles }
        }
        return state()?.dockProfiles
    }

    /// Write all ten `exBrightness` bytes (`11 14` bytes 23–32) and read back
    /// until the keyboard reports them. Returns whether they matched.
    @discardableResult
    func setDisplayBytes(_ bytes: [UInt8]) -> Bool {
        guard bytes.count == 10, let raw = state()?.raw,
              let p = Proto.displayBrightness(from: raw, bytes: bytes) else { return false }
        if raw.count >= 33, Array(raw[23...32]) == bytes { return true }
        try? transport.write(p)
        // Base Camp gives SetExtendInfo up to 2.8 s; a command sent while
        // the keyboard is still applying it is dropped (a lost read here is
        // simply asked again).
        let deadline = Date().addingTimeInterval(3)
        while Date() < deadline {
            Thread.sleep(forTimeInterval: 0.3)
            if let s = state(), s.raw.count >= 33, Array(s.raw[23...32]) == bytes { return true }
        }
        return false
    }

    /// Dial and D1–D4 screens dark (`off`) or back to following the
    /// lighting: the settings write, then the block read back until the
    /// keyboard reports the new bytes. Returns whether it did.
    @discardableResult
    func setDisplays(off: Bool) -> Bool {
        let byte = off ? Proto.displaysOff : Proto.displaysFollowLighting
        return setDisplayBytes([UInt8](repeating: byte, count: 10))
    }

    /// Set one profile's `(dial, numpad)` display brightness bytes in `11 14`
    /// and read back bytes 23–32 until applied.
    @discardableResult
    func setProfileDisplays(profile: Int, dial: UInt8, numpad: UInt8) -> [UInt8]? {
        guard (1...5).contains(profile), let raw = state()?.raw,
              let p = Proto.profileDisplayBrightness(from: raw, profile: profile, dial: dial, numpad: numpad) else { return nil }
        let base = 23 + (profile - 1) * 2
        if raw.count >= 33 && raw[base] == dial && raw[base + 1] == numpad {
            return Array(raw[23...32])
        }
        try? transport.write(p)
        let deadline = Date().addingTimeInterval(3)
        while Date() < deadline {
            Thread.sleep(forTimeInterval: 0.3)
            if let s = state(), s.raw.count >= 33, s.raw[base] == dial, s.raw[base + 1] == numpad {
                return Array(s.raw[23...32])
            }
        }
        return state().flatMap { $0.raw.count >= 33 ? Array($0.raw[23...32]) : nil }
    }

    /// Write dial hardware settings (`11 14`) and read back until confirmed.
    @discardableResult
    func setDialSettings(_ dial: DialSettings) -> DialSettings? {
        let wanted = dial.clamped()
        guard let raw = state()?.raw,
              let p = Proto.dialSettingsWrite(from: raw, wanted) else { return nil }
        if raw.count >= 33, DeviceState(raw: raw).dialSettings == wanted,
           raw[5] == p[5], Array(raw[7...14]) == Array(p[7...14]), raw[22] == p[22] {
            return wanted
        }
        try? transport.write(p)
        let deadline = Date().addingTimeInterval(3)
        while Date() < deadline {
            Thread.sleep(forTimeInterval: 0.3)
            if let s = state(), let current = s.dialSettings, current == wanted {
                return current
            }
        }
        return state()?.dialSettings
    }

    // MARK: - Board settings (`12 06`–`12 09`)

    func readSetting(_ sub: UInt8) -> UInt8? {
        transport.flush()
        try? transport.write(Proto.settingRead(sub))
        let deadline = Date().addingTimeInterval(0.8)
        while Date() < deadline {
            guard let r = readPacket(timeout: max(0.05, deadline.timeIntervalSinceNow)) else { return nil }
            if let val = Proto.settingReplyValue(in: r, sub: sub) { return val }
        }
        return nil
    }

    @discardableResult
    func writeSetting(_ sub: UInt8, value: UInt8) -> Bool {
        send(Proto.settingWrite(sub, value: value)) != nil
    }

    func getIndicatorLed() -> Bool? {
        readSetting(Proto.settingIndicatorLed).map { $0 != 0 }
    }

    @discardableResult
    func setIndicatorLed(_ on: Bool) -> Bool {
        writeSetting(Proto.settingIndicatorLed, value: on ? 1 : 0)
    }

    func getGameMode() -> GameModeOptions? {
        readSetting(Proto.settingGameMode).map { GameModeOptions(rawValue: $0 & 0x0F) }
    }

    @discardableResult
    func setGameMode(_ opts: GameModeOptions) -> Bool {
        writeSetting(Proto.settingGameMode, value: opts.rawValue & 0x0F)
    }

    func getGameModeStatus() -> Bool? {
        readSetting(Proto.settingGameModeStatus).map { $0 != 0 }
    }

    @discardableResult
    func setGameModeStatus(_ on: Bool) -> Bool {
        writeSetting(Proto.settingGameModeStatus, value: on ? 1 : 0)
    }

    @discardableResult
    func setSyncAcrossProfiles(_ on: Bool) -> Bool {
        writeSetting(Proto.settingSyncAcrossProfiles, value: on ? 1 : 0)
    }

    /// Run `body` with `SetSyncAcrossProfiles` temporarily enabled when requested,
    /// always clearing `12 08` back to `0` afterwards just like Base Camp.
    func withSyncAcrossProfiles<T>(_ enabled: Bool, _ body: () -> T) -> T {
        guard enabled else { return body() }
        _ = setSyncAcrossProfiles(true)
        defer { _ = setSyncAcrossProfiles(false) }
        return body()
    }

    /// Lighting slot of the active profile, then check the keyboard is on
    /// it (`11 00` byte 11) and send it again if not. Returns the slot the
    /// keyboard reports.
    @discardableResult
    func switchLighting(profile: UInt8, slot: UInt8) -> UInt8? {
        var reported: UInt8?
        for _ in 0..<3 {
            send(FirmwareLighting.switchProfile(profile, slot: slot), wait: 0.3)
            transport.flush()
            try? transport.write(Proto.packet([0x11, 0x00]))
            let reply = waitReply(0x00, timeout: 1)
            reported = reply.flatMap { $0.count > 11 ? $0[11] : nil }
            if reported == slot { break }
            // The dial moved to another profile meanwhile: do not pull the
            // keyboard back to this one.
            if let r = reply, r.count > 10, (1...5).contains(r[10]), r[10] != profile { break }
            Thread.sleep(forTimeInterval: 0.5)
        }
        return reported
    }

    func resetDial() {
        send(Proto.resetDial)   // ResetMMDockPic: up to 5 s, as SDKDLL
    }

    func sendMetric(index: UInt8, value: Int) {
        send(Proto.metric(index: index, value: value))
    }

    /// The lighting brightness (0…100) a profile's slot holds — what the
    /// dial's Brightness menu changes.
    func effectLightness(profile: UInt8, slot: UInt8) -> Int? {
        send(Proto.effectContent(profile: profile, slot: slot), wait: 1).flatMap(Proto.effectLightness)
    }

    func sendVolume(_ level: UInt8) {
        try? transport.write(Proto.volume(level: level))
        _ = readPacket(timeout: 0.15)
    }

    // MARK: - Built-in icons / flash actions


    /// Store a host action in the keyboard flash slots. `command` is what the
    /// Windows software would run when the button is pressed; the flash write
    /// also arms the button's event reporting (byte 42), which the daemon
    /// relies on.
    func writeAction(button: Int, command: String, type: UInt8 = 0x04) {
        send(Proto.actionData(button: button, command, type: type))
    }

    /// Replace the keyboard's own D1–D4 actions with a no-op. Without this the
    /// firmware also sends its stored shortcut when a key is pressed (factory
    /// values come back after a picture reset, `13 42`), on top of whatever the
    /// app or the daemon runs. Writing also arms the key-event reports the
    /// daemon relies on.
    func neutraliseKeyActions() {
        for i in 0..<4 { writeAction(button: i, command: ":") }
    }

    // MARK: - Image upload

    static let iconW = 72, iconH = 72
    static let mainW = 240, mainH = 204

    /// `aa 55 21 <target>` then `aa 55 22 00`, as SDKDLL's `StartPicUpdate`
    /// does (`FUN_1000bf30` + `FUN_1000c100`, target 0x03 = dial, 0x04 =
    /// display keys). `21` must answer `fa`; `22` must answer `fa` and echo
    /// `target` at byte 4.
    private func selectTarget(_ target: UInt8) -> Bool {
        for attempt in 0..<2 {
            var selectOk = false
            for _ in 0..<200 {
                guard (try? transport.setFeature(Proto.destSelect(dest: target))) != nil else { return false }
                usleep(1_000)
                let r = transport.getFeature()
                usleep(1_000)
                if r.count >= 4, r[0] == 0xAA, r[1] == 0x55, r[2] == 0x21 {
                    if r[3] == 0xFA { selectOk = true; break }
                    if r[3] == 0xFE { break }
                }
                usleep(10_000)
            }
            guard selectOk else { continue }

            var queryOk = false
            for _ in 0..<200 {
                guard (try? transport.setFeature(Proto.destQuery)) != nil else { return false }
                usleep(1_000)
                let r = transport.getFeature()
                usleep(1_000)
                if r.count >= 5, r[0] == 0xAA, r[1] == 0x55, r[2] == 0x22 {
                    if r[3] == 0xFA, r[4] == target { queryOk = true; break }
                    if r[3] == 0xFE { break }
                }
                usleep(10_000)
            }
            if queryOk { return true }
            if attempt == 0 { usleep(20_000) }
        }
        return false
    }

    /// Send the upload descriptor until the keyboard accepts it (`FUN_1000c2a0`).
    ///
    /// SDKDLL re-sends the descriptor on every `fb` ("busy") reply (~230 ms
    /// cycle: 110 ms before read, 120 ms before retry) while the keyboard
    /// erases the old picture, until `fa` (accepted) or `fe` (rejected).
    private func descriptorAccepted(_ descriptor: [UInt8], timeout: Double,
                                    progress: ((Double) -> Void)?) -> Bool {
        let start = Date()
        while Date().timeIntervalSince(start) < timeout {
            // A failed write means the keyboard is gone: nothing to wait for.
            guard (try? transport.setFeature(descriptor)) != nil else { return false }
            usleep(110_000)
            let r = transport.getFeature()
            if r.count >= 4, r[0] == 0xAA, r[1] == 0x55, r[2] == 0x10 {
                if r[3] == 0xFA { return true }
                if r[3] == 0xFE { return false }
            }
            progress?(Date().timeIntervalSince(start))
            usleep(120_000)
        }
        return false
    }

    /// Stream 64-byte image chunks mirroring SDKDLL (`FUN_1000c710` +
    /// `FUN_1000cad0`): 1 ms before `getFeature` and 2 ms after (skipped on
    /// fast-ACK `0xFC`), adaptive backoff on `0xFB`, and a commit wait on the
    /// final chunk where the keyboard echoes the 16-bit checksum (bytes 7–8)
    /// and `0xFA` at byte 9.
    private func streamChunks(_ image: [UInt8], expectedChecksum: UInt16,
                              range: ClosedRange<Int> = 52...97,
                              progress: ((Int) -> Void)?) -> Bool {
        let total = image.count
        let chunkCount = (total + 63) / 64
        guard chunkCount > 0 else { return false }
        let span = Double(range.upperBound - range.lowerBound)

        for chunkIndex in 0..<chunkCount {
            let offset = chunkIndex * 64
            let end = min(offset + 64, total)
            var chunk = Array(image[offset..<end])
            if chunk.count < 64 { chunk.append(contentsOf: [UInt8](repeating: 0, count: 64 - chunk.count)) }

            let isFirst = chunkIndex == 0
            let isLast = chunkIndex == chunkCount - 1
            let maxAttempts = (isFirst || isLast) ? 800 : 600
            var backoffUs: useconds_t = 1_000
            var feRetries = 0
            var attempts = 0
            var accepted = false

            while attempts < maxAttempts {
                let preUs: useconds_t
                let postUs: useconds_t
                if isFirst {
                    preUs = backoffUs
                    postUs = backoffUs
                } else if isLast {
                    if attempts == 0 {
                        let commitUs = useconds_t((total >> 16) * 600_000 + 610_000)
                        preUs = commitUs
                        postUs = commitUs
                    } else {
                        preUs = backoffUs + 4_000
                        postUs = preUs
                    }
                } else {
                    preUs = 1_000
                    postUs = 2_000
                }

                guard (try? transport.setFeature(chunk)) != nil else { return false }
                usleep(preUs)
                let r = transport.getFeature()

                guard let ack = Proto.parseTransferAck(r) else {
                    usleep(postUs)
                    attempts += 1
                    continue
                }

                if ack.isFastOk {
                    // 0xFC: fast ACK — SDKDLL skips the post-read sleep.
                    accepted = true
                    break
                } else if ack.isBusy {
                    if backoffUs < 200_000 { backoffUs += 1_000 }
                    usleep(postUs)
                    attempts += 1
                } else if ack.isError {
                    if !isLast { return false }
                    feRetries += 1
                    if feRetries > 10 {
                        try? transport.setFeature(Proto.deviceReset())
                        return false
                    }
                    usleep(50_000)
                    attempts += 1
                } else if ack.isOk {
                    if ack.received > end { return false }
                    if ack.received == end {
                        if isLast {
                            usleep(postUs)
                            return ack.isCommitted(expectedChecksum: expectedChecksum)
                        }
                        usleep(postUs)
                        accepted = true
                        break
                    }
                    // Device has not advanced past this chunk yet: resend.
                    usleep(postUs)
                    attempts += 2
                } else {
                    usleep(postUs)
                    attempts += 1
                }
            }

            guard accepted else { return false }
            progress?(range.lowerBound + Int(Double(end) * span / Double(total)))
        }

        return true
    }

    /// Run SDKDLL's `StartPicUpdate` sequence (`FUN_1000cfc0`): select target,
    /// send descriptor until accepted, stream chunks; if the chunk transfer
    /// fails, send `1d 00` (`FUN_1000a1c0`) and retry once.
    private func runPicUpdate(target: UInt8, image: [UInt8], profile: UInt8, ledno: UInt8,
                              descriptorRange: ClosedRange<Int>, chunkRange: ClosedRange<Int>,
                              selectError: String, refusedError: String, interruptedError: String,
                              progress: ((Int) -> Void)?) throws {
        let (payload, checksum) = Proto.prepareImagePayload(image)
        let descriptor = Proto.uploadDescriptor(size: payload.count, checksum: checksum,
                                                profile: profile, ledno: ledno)
        let descStart = descriptorRange.lowerBound
        let descSpan = Double(descriptorRange.upperBound - descStart)

        for attempt in 0..<2 {
            guard selectTarget(target) else {
                if attempt > 0 { try? transport.write(Proto.picCancel); _ = readPacket(timeout: 0.6) }
                throw NSError(domain: "everest", code: 2, userInfo: [NSLocalizedDescriptionKey: selectError])
            }
            if attempt == 0 { progress?(descStart) }

            let accepted = descriptorAccepted(descriptor, timeout: 90) { t in
                progress?(descStart + Int(descSpan * (1 - exp(-t / 8))))
            }
            guard accepted else {
                throw NSError(domain: "everest", code: 2, userInfo: [NSLocalizedDescriptionKey: refusedError])
            }
            progress?(chunkRange.lowerBound)

            if streamChunks(payload, expectedChecksum: checksum, range: chunkRange, progress: progress) {
                return
            }

            // Failed transfer: send `1d 00` and retry once (SDKDLL `FUN_1000cfc0`).
            try? transport.write(Proto.picCancel)
            _ = readPacket(timeout: 0.6)
            if attempt == 1 {
                throw NSError(domain: "everest", code: 2, userInfo: [NSLocalizedDescriptionKey: interruptedError])
            }
        }
    }

    /// Upload a 72×72 image to a display key (D1…D4 = 0…3).
    ///
    /// Mirrors SDKDLL's `StartPicUpdate` (`FUN_1000cfc0`): select target 0x04,
    /// confirm it, patch checksum 0 if needed, send the descriptor until `fa`,
    /// stream the 64-byte chunks, and verify the final commit ACK (`r[9] == fa`
    /// and checksum match).
    func uploadIcon(button: Int, image: [UInt8], slot: Int = 1, progress: ((Int) -> Void)? = nil) throws {
        let expected = Keyboard.iconW * Keyboard.iconH * 2
        guard image.count == expected else {
            throw NSError(domain: "everest", code: 1,
                          userInfo: [NSLocalizedDescriptionKey: "icon payload must be \(expected) bytes"])
        }
        guard (0...3).contains(button) else {
            throw NSError(domain: "everest", code: 1, userInfo: [NSLocalizedDescriptionKey: "button must be 0…3"])
        }
        guard (1...5).contains(slot) else {
            throw NSError(domain: "everest", code: 3, userInfo: [NSLocalizedDescriptionKey: "profile must be 1…5"])
        }
        // Keep the daemon off the vendor channel for the whole transfer.
        FlashBusy.set()
        defer { FlashBusy.clear() }

        progress?(2)
        try runPicUpdate(
            target: 0x04,
            image: image,
            profile: UInt8(slot),
            ledno: UInt8(button),
            descriptorRange: 5...50,
            chunkRange: 52...97,
            selectError: tr("keyboardError.selectTarget"),
            refusedError: tr("keyboardError.refused"),
            interruptedError: tr("keyboardError.interrupted"),
            progress: progress
        )
        progress?(100)
    }

    /// Upload a 240×204 image to the main dial display.
    func uploadMainDisplay(image: [UInt8], progress: ((Int) -> Void)? = nil) throws {
        let expected = Keyboard.mainW * Keyboard.mainH * 2
        guard image.count == expected else {
            throw NSError(domain: "everest", code: 1,
                          userInfo: [NSLocalizedDescriptionKey: "main display payload must be \(expected) bytes"])
        }
        FlashBusy.set()
        defer { FlashBusy.clear() }
        setMainMode(.image)
        try runPicUpdate(
            target: 0x03,
            image: image,
            profile: 1,
            ledno: 0,
            descriptorRange: 2...15,
            chunkRange: 16...98,
            selectError: tr("keyboardError.dialRefused"),
            refusedError: tr("keyboardError.dialRefused"),
            interruptedError: tr("keyboardError.dialIncomplete"),
            progress: progress
        )
        progress?(100)
    }

    // MARK: - Recovery

    /// Clear a wedged flash session: the SDK's device reset (`aa 55 7f`),
    /// then bring the vendor channel back up. Nothing is erased: this used to
    /// add ResetFlash(bAll: true) — the factory reset of all five profiles —
    /// and a picture reset of profile 1, each with 0.5 s where SDKDLL allows
    /// 12 s and 5 s.
    func recover() {
        try? transport.setFeature(Proto.deviceReset())
        usleep(500_000)
        transport.flush()
        try? transport.write(Proto.reinit)
        _ = readPacket(timeout: 0.5)
    }

    // MARK: - Firmware key remap

    /// Redefine a physical key on the current profile (§4). `key` and `to`
    /// are matrix codes from KeyCodes.
    func remapKey(_ key: UInt8, to newKey: UInt8, modifiers: UInt8? = nil) {
        if let modifiers {
            try? transport.write(Proto.remapKeyWithModifiers(key, to: newKey, modifiers: modifiers))
        } else {
            try? transport.write(Proto.remapKey(key, to: newKey))
        }
        _ = readPacket(timeout: 0.5)
    }

}
