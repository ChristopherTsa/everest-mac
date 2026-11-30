import XCTest
@testable import everest

/// Byte-exact checks of what is sent to the keyboard. The expected bytes come
/// from Base Camp's SDK (disassembly) and from packets verified on hardware,
/// so a refactor that changes one of them fails here before it reaches a
/// keyboard.
final class ProtocolTests: XCTestCase {
    private func hex(_ p: [UInt8], _ n: Int = 26) -> String {
        p.prefix(n).map { String(format: "%02x", $0) }.joined(separator: " ")
    }

    private func fw(_ effect: FirmwareLighting.Effect, _ mode: FirmwareLighting.ColorMode = .single) -> FirmwareLighting {
        var l = FirmwareLighting()
        l.effect = effect
        l.mode = mode
        l.speed = 50          // level 3 of 5
        l.brightness = 80     // 0x50
        l.colors = [RGB(r: 255, g: 0, b: 0), RGB(r: 0, g: 255, b: 0), RGB(r: 0, g: 0, b: 255), RGB(r: 255, g: 255, b: 255)]
        return l
    }

    // MARK: Built-in lighting

    func testStaticAndOff() {
        XCTAssertEqual(hex(fw(.staticColor).packet()), "14 2c 00 00 ff 50 00 ff ff ff 00 00 00 00 00 00 00 00 00 00 00 00 00 00 00 00")
        XCTAssertEqual(hex(fw(.off).packet(), 9), "14 2c 0c 00 ff 50 ff ff ff")
    }

    func testBreathing() {
        XCTAssertEqual(hex(fw(.breathing).packet(), 12), "14 2c 01 00 03 50 00 ff ff ff 00 00")
        XCTAssertEqual(hex(fw(.breathing, .rainbow).packet(), 9), "14 2c 01 00 03 50 02 ff ff")
        XCTAssertEqual(hex(fw(.breathing, .dual).packet(), 15), "14 2c 01 00 03 50 10 ff ff ff 00 00 00 ff 00")
    }

    func testWave() {
        XCTAssertEqual(hex(fw(.wave).packet(), 15), "14 2c 04 00 08 50 00 00 00 01 64 ff 00 00 ff")
        XCTAssertEqual(hex(fw(.wave, .rainbow).packet(), 15), "14 2c 04 00 08 50 02 00 02 00 ff 00 00 00 ff")
        // Two colours are sent as four gradient stops: c1 c2 c1 c2.
        XCTAssertEqual(hex(fw(.wave, .dual).packet()),
                       "14 2c 04 00 08 50 00 00 02 04 19 ff 00 00 32 00 ff 00 4b ff 00 00 64 00 ff 00")
        XCTAssertEqual(hex(fw(.wave, .quad).packet()),
                       "14 2c 04 00 08 50 00 00 02 04 19 ff 00 00 32 00 ff 00 4b 00 00 ff 64 ff ff ff")
    }

    func testWaveDirections() {
        for (dir, byte) in [(FirmwareLighting.Direction.right, 0), (.down, 2), (.left, 4), (.up, 6)] {
            var l = fw(.wave); l.direction = dir
            XCTAssertEqual(Int(l.packet()[7]), byte)
        }
    }

    func testTornado() {
        XCTAssertEqual(hex(fw(.tornado).packet(), 15), "14 2c 07 00 08 50 00 09 00 01 64 ff 00 00 ff")
        var ccw = fw(.tornado); ccw.clockwise = false
        XCTAssertEqual(ccw.packet()[7], 10)
        XCTAssertEqual(hex(fw(.tornado, .rainbow).packet(), 15), "14 2c 07 00 08 50 02 09 02 00 ff 00 00 00 ff")
    }

    func testTwoColourEffects() {
        // key colour at 9…11, background colour at 18…20
        let reactive = fw(.reactive, .withBackground).packet()
        XCTAssertEqual(reactive[2], 0x03)
        XCTAssertEqual(Array(reactive[9...11]), [255, 0, 0])
        XCTAssertEqual(Array(reactive[18...20]), [0, 255, 0])
        XCTAssertEqual(fw(.yeti, .withBackground).packet()[2], 0x06)
        XCTAssertEqual(fw(.matrix, .withBackground).packet()[2], 0x09)
    }

    func testSpeedSteps() {
        var l = fw(.wave)
        let expected: [(Double, Int)] = [(0, 0), (12, 0), (13, 1), (37, 1), (38, 2), (62, 2), (63, 3), (87, 3), (88, 4), (100, 4)]
        for (speed, level) in expected {
            l.speed = speed
            XCTAssertEqual(l.speedLevel, level, "speed \(speed)")
        }
        // Per-effect hardware tables (smaller = faster).
        func hw(_ e: FirmwareLighting.Effect, _ level: Int) -> UInt8 {
            var x = fw(e); x.speed = [0, 25, 50, 75, 100][level]; return x.hardwareSpeed
        }
        XCTAssertEqual((0..<5).map { hw(.wave, $0) }, [10, 9, 8, 7, 6])
        XCTAssertEqual((0..<5).map { hw(.breathing, $0) }, [5, 4, 3, 1, 0])
        XCTAssertEqual((0..<5).map { hw(.matrix, $0) }, [20, 15, 10, 5, 0])
        XCTAssertEqual((0..<5).map { hw(.yeti, $0) }, [10, 7, 5, 3, 0])
        XCTAssertEqual(hw(.staticColor, 2), 0xFF)
    }

    func testEffectSlotsAndIds() {
        let slots = FirmwareLighting.Effect.allCases.map { ($0, $0.slot) }
        XCTAssertEqual(slots.first { $0.0 == .staticColor }?.1, 0)
        XCTAssertEqual(slots.first { $0.0 == .wave }?.1, 1)
        XCTAssertEqual(slots.first { $0.0 == .tornado }?.1, 2)
        XCTAssertEqual(slots.first { $0.0 == .breathing }?.1, 3)
        XCTAssertEqual(slots.first { $0.0 == .reactive }?.1, 4)
        XCTAssertEqual(slots.first { $0.0 == .matrix }?.1, 5)
        XCTAssertEqual(slots.first { $0.0 == .yeti }?.1, 7)
        XCTAssertEqual(slots.first { $0.0 == .off }?.1, 8)
        XCTAssertEqual(Set(slots.map { $0.1 }).count, slots.count, "slots are unique")
        XCTAssertEqual(FirmwareLighting.switchProfile(2, slot: 1), Proto.packet([0x14, 0x00, 0x00, 0x00, 2, 1]))
        XCTAssertEqual(FirmwareLighting.saveFlash(slot: 6), Proto.packet([0x13, 0x55, 0x00, 0x00, 6]))
    }

    // MARK: Pictures

    func testUploadDescriptor() {
        // 72×72 RGB565 = 10,368 bytes = 0x002880; key index is 0-based.
        XCTAssertEqual(Proto.uploadDescriptor(size: 10368, checksum: 0x3717, profile: 1, ledno: 2),
                       [0xAA, 0x55, 0x10, 0x80, 0x28, 0x00, 0x17, 0x37, 0x00, 0x00, 0x02, 0x01, 0x02])
        // dial: 240×204×2 = 97,920 = 0x017E80
        XCTAssertEqual(Array(Proto.uploadDescriptor(size: 97_920, checksum: 0, profile: 1, ledno: 0)[3...5]), [0x80, 0x7E, 0x01])
    }

    func testTargetSelection() {
        XCTAssertEqual(Proto.destSelect(dest: 0x04), [0xAA, 0x55, 0x21, 0x04])
        XCTAssertEqual(Proto.destSelect(dest: 0x03), [0xAA, 0x55, 0x21, 0x03])
        XCTAssertEqual(Proto.destQuery, [0xAA, 0x55, 0x22, 0x00])
    }

    func testPictureReset() {
        // one key bitmap per profile slot: D3 of profile 1, all keys of profile 2
        XCTAssertEqual(Proto.resetNumpadPics(0x04, slot: 1), Proto.packet([0x13, 0x42, 0x00, 0x00, 0x04]))
        XCTAssertEqual(Proto.resetNumpadPics(0x0F, slot: 2), Proto.packet([0x13, 0x42, 0x00, 0x00, 0x00, 0x0F]))
    }

    func testRGB565Conversion() throws {
        let srgb = CGColorSpace(name: CGColorSpace.sRGB)!
        func solid(_ r: CGFloat, _ g: CGFloat, _ b: CGFloat) -> CGImage {
            let ctx = CGContext(data: nil, width: 8, height: 8, bitsPerComponent: 8, bytesPerRow: 0,
                                space: srgb, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
            ctx.setFillColor(CGColor(colorSpace: srgb, components: [r, g, b, 1])!)
            ctx.fill(CGRect(x: 0, y: 0, width: 8, height: 8))
            return ctx.makeImage()!
        }
        func first(_ r: CGFloat, _ g: CGFloat, _ b: CGFloat) throws -> Int {
            // Same size in and out, so nothing is resampled at the edges.
            let bytes = try ImageTools.rgb565(image: solid(r, g, b), width: 8, height: 8)
            return Int(bytes[0]) | Int(bytes[1]) << 8      // little-endian
        }
        XCTAssertEqual(try first(1, 0, 0), 0xF800)
        XCTAssertEqual(try first(0, 1, 0), 0x07E0)
        XCTAssertEqual(try first(0, 0, 1), 0x001F)
        XCTAssertEqual(try first(1, 1, 1), 0xFFFF)
        // The factory blue #0044FF must reach the LCD unchanged (r 0, g 17, b 31).
        XCTAssertEqual(try first(0, 68.0 / 255, 1), 0x023F)
        // The sizes the keyboard expects: 72×72 key picture, 240×204 dial picture.
        XCTAssertEqual(try ImageTools.rgb565(image: solid(0, 0, 0), width: 72, height: 72).count, 10_368)
        XCTAssertEqual(try ImageTools.rgb565(image: solid(0, 0, 0), width: 240, height: 204).count, 97_920)
    }

    func testImageAspectFillCrop() throws {
        let srgb = CGColorSpace(name: CGColorSpace.sRGB)!
        // 200×100 with red 50 px side bands and a 100×100 green centre: 72×72 keeps pure green.
        let wideCtx = CGContext(data: nil, width: 200, height: 100, bitsPerComponent: 8, bytesPerRow: 0,
                                space: srgb, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
        wideCtx.setFillColor(CGColor(colorSpace: srgb, components: [1, 0, 0, 1])!)
        wideCtx.fill(CGRect(x: 0, y: 0, width: 200, height: 100))
        wideCtx.setFillColor(CGColor(colorSpace: srgb, components: [0, 1, 0, 1])!)
        wideCtx.fill(CGRect(x: 50, y: 0, width: 100, height: 100))
        let wideBytes = try ImageTools.rgb565(image: wideCtx.makeImage()!, width: 72, height: 72)
        for i in stride(from: 0, to: wideBytes.count, by: 2) {
            let px = UInt16(wideBytes[i]) | (UInt16(wideBytes[i + 1]) << 8)
            XCTAssertEqual(px, 0x07E0)
        }

        // 100×200 with blue top/bottom 50 px bands and a 100×100 red centre: 240×204 keeps pure red.
        let tallCtx = CGContext(data: nil, width: 100, height: 200, bitsPerComponent: 8, bytesPerRow: 0,
                                space: srgb, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
        tallCtx.setFillColor(CGColor(colorSpace: srgb, components: [0, 0, 1, 1])!)
        tallCtx.fill(CGRect(x: 0, y: 0, width: 100, height: 200))
        tallCtx.setFillColor(CGColor(colorSpace: srgb, components: [1, 0, 0, 1])!)
        tallCtx.fill(CGRect(x: 0, y: 50, width: 100, height: 100))
        let tallBytes = try ImageTools.rgb565(image: tallCtx.makeImage()!, width: 240, height: 204)
        for i in stride(from: 0, to: tallBytes.count, by: 2) {
            let px = UInt16(tallBytes[i]) | (UInt16(tallBytes[i + 1]) << 8)
            XCTAssertEqual(px, 0xF800)
        }
    }

    func testImageExifOrientation() throws {
        let srgb = CGColorSpace(name: CGColorSpace.sRGB)!
        let info = CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue
        // 4×2 bitmap with pure red at raw top-left (memory row 0, col 0 → CG y = 1, x = 0).
        let srcCtx = CGContext(data: nil, width: 4, height: 2, bitsPerComponent: 8, bytesPerRow: 16,
                               space: srgb, bitmapInfo: info)!
        srcCtx.setFillColor(CGColor(colorSpace: srgb, components: [0, 0, 0, 1])!)
        srcCtx.fill(CGRect(x: 0, y: 0, width: 4, height: 2))
        srcCtx.setFillColor(CGColor(colorSpace: srgb, components: [1, 0, 0, 1])!)
        srcCtx.fill(CGRect(x: 0, y: 1, width: 1, height: 1))
        let src = srcCtx.makeImage()!

        func markerCorner(_ img: CGImage) -> (x: Int, y: Int)? {
            let w = img.width, h = img.height
            var rgba = [UInt8](repeating: 0, count: w * h * 4)
            let ok = rgba.withUnsafeMutableBytes { raw -> Bool in
                guard let ctx = CGContext(data: raw.baseAddress, width: w, height: h, bitsPerComponent: 8,
                                          bytesPerRow: w * 4, space: srgb, bitmapInfo: info) else { return false }
                ctx.draw(img, in: CGRect(x: 0, y: 0, width: w, height: h))
                return true
            }
            guard ok else { return nil }
            for y in 0..<h {
                for x in 0..<w {
                    let i = (y * w + x) * 4
                    if rgba[i] > 200 && rgba[i + 1] < 50 && rgba[i + 2] < 50 { return (x, y) }
                }
            }
            return nil
        }

        let expected: [(UInt32, Int, Int, Int, Int)] = [
            // orientation, width, height, visual-top-based x, y
            (1, 4, 2, 0, 0),
            (2, 4, 2, 3, 0),
            (3, 4, 2, 3, 1),
            (4, 4, 2, 0, 1),
            (5, 2, 4, 0, 0),
            (6, 2, 4, 1, 0),
            (7, 2, 4, 1, 3),
            (8, 2, 4, 0, 3),
        ]
        for (o, ew, eh, ex, ey) in expected {
            let oriented = ImageTools.orient(src, orientation: o)
            XCTAssertEqual(oriented.width, ew, "orientation \(o) width")
            XCTAssertEqual(oriented.height, eh, "orientation \(o) height")
            let pos = try XCTUnwrap(markerCorner(oriented), "orientation \(o) marker missing")
            XCTAssertEqual(pos.x, ex, "orientation \(o) x")
            XCTAssertEqual(pos.y, ey, "orientation \(o) y")
        }
    }

    // MARK: Queries, dial, actions

    func testQueriesAndDial() {
        XCTAssertEqual(Proto.keepalive, Proto.packet([0x11, 0x14]))
        XCTAssertEqual(Proto.reinit, Proto.packet([0x11, 0x12]))
        XCTAssertEqual(Proto.metric(index: 3, value: 42), Proto.packet([0x11, 0x81, 3, 0, 42, 0]))
        XCTAssertEqual(Proto.metric(index: 0, value: 250), Proto.packet([0x11, 0x81, 0, 0, 100, 0]), "PC info clamped to 100")
        XCTAssertEqual(Proto.metric(index: 5, value: 1200), Proto.packet([0x11, 0x81, 5, 0, 0xE7, 0x03]), "APM: 16 bits, clamped to 999")
        XCTAssertEqual(Proto.volume(level: 7), Proto.packet([0x11, 0x83, 0, 0, 7]))
        let sw = Proto.modeSwitch(deviceBytes: [0xF3, 0xCC, 0x23], mode: .cpu)
        XCTAssertEqual(Array(sw[0...5]), [0x11, 0x14, 0, 1, 2, 0xFF])
        XCTAssertEqual(Array(sw[7...10]), [0xF3, 0xCC, 0x23, 0x90], "CPU, screensaver bit off")
        // Base Camp's screensaver types: image, clock, stopwatch, timer, volume,
        // brightness, CPU, GPU, disk, network, RAM, APM.
        XCTAssertEqual(Proto.MainMode.allCases.map(\.menuByte),
                       [0x01, 0x11, 0x31, 0x41, 0x71, 0x81, 0x91, 0xA1, 0xB1, 0xC1, 0xD1, 0xE1])
    }

    func testActionWrites() {
        XCTAssertEqual(Array(Proto.actionData(":", type: 0x04).prefix(6)), [0x17, 0xAA, 0x02, 0x00, 0x04, 0x3A])
        // One key id per display key (Base Camp DLLKeyId 170–173).
        XCTAssertEqual((0..<4).map { Proto.actionData(button: $0, ":", type: 0x04)[1] }, [0xAA, 0xAB, 0xAC, 0xAD])
    }

    func testButtonEvents() {
        func event(_ b42: UInt8) -> [UInt8] { var p = [UInt8](repeating: 0, count: 64); p[0] = 1; p[42] = b42; return p }
        XCTAssertEqual(DeviceState.pressedButton(in: event(0x02)), 0)
        XCTAssertEqual(DeviceState.pressedButton(in: event(0x04)), 1)
        XCTAssertEqual(DeviceState.pressedButton(in: event(0x08)), 2)
        XCTAssertEqual(DeviceState.pressedButton(in: event(0x10)), 3)
        XCTAssertNil(DeviceState.pressedButton(in: event(0)))
        XCTAssertNil(DeviceState.pressedButton(in: event(0x20)))
        var notAnEvent = event(0x02); notAnEvent[0] = 0x11
        XCTAssertNil(DeviceState.pressedButton(in: notAnEvent))
    }

    func testStateParsing() {
        // A real `11 14` reply from an Everest Max with numpad and dock.
        let raw: [UInt8] = [0x11, 0x14, 0, 0, 1, 0xFF, 0x15, 0xF3, 0xCC, 0x23, 0x11, 0x1E, 0, 0x1E, 0, 1] +
            [UInt8](repeating: 0, count: 48)
        let s = DeviceState(raw: raw)
        XCTAssertEqual(s.deviceBytes, [0xF3, 0xCC, 0x23])
        XCTAssertEqual(s.modeByte, 0x11)
    }

    /// Night mode: the settings block echoed with the write flag, only the
    /// ten display brightness bytes changed.
    func testDisplayBrightness() throws {
        // A reply read from the keyboard: dock and numpad attached (01 at
        // bytes 4 and 20), dial on volume (71).
        var reply = Proto.packet([0x11, 0x14, 0x00, 0x00, 0x01, 0xFF, 0x41, 0x00, 0x76, 0xCC, 0x71, 0x1E, 0x00, 0x1E, 0x00, 0x01,
                                  0x12, 0x13, 0x14, 0x15, 0x01, 0x00, 0x32])
        XCTAssertEqual(Proto.displayBytes(reply), 0x00)
        let off = try XCTUnwrap(Proto.displayBrightness(from: reply, byte: Proto.displaysOff))
        var expected = reply
        expected[3] = 0x01
        for i in 23...32 { expected[i] = 0x80 }
        XCTAssertEqual(off, expected, "the reply with the write flag and plugged flags kept verbatim, only the brightness bytes changed")
        XCTAssertEqual(Array(off[0...5]), [0x11, 0x14, 0x00, 0x01, 0x01, 0xFF])
        XCTAssertEqual(off[20], 0x01)
        var asymmetric = reply
        asymmetric[4] = 0x01
        asymmetric[20] = 0x02
        let asymWrite = try XCTUnwrap(Proto.displayBrightness(from: asymmetric, byte: Proto.displaysOff))
        XCTAssertEqual(asymWrite[4], 0x01, "dock-right flag preserved verbatim")
        XCTAssertEqual(asymWrite[20], 0x02, "numpad-left flag preserved verbatim")
        XCTAssertEqual(Proto.displayBytes(off), 0x80)
        let back = try XCTUnwrap(Proto.displayBrightness(from: reply, byte: Proto.displaysFollowLighting))
        XCTAssertTrue(back[23...32].allSatisfy { $0 == 0x00 })
        reply[10] = 0x31
        XCTAssertEqual(DeviceState(raw: reply).mainMode, .stopwatch)
        XCTAssertEqual(Proto.modeWrite(from: reply, mode: .brightness)?[10], 0x81, "brightness, screensaver bit kept")
        XCTAssertEqual(try XCTUnwrap(Proto.displayBrightness(from: reply, byte: 0x80))[10], 0x31,
                       "the stopwatch screen still gets its brightness, dial byte kept")
        reply[10] = 0x21
        XCTAssertEqual(DeviceState(raw: reply).mainMode, .clock, "the other clock nibble")
        reply[24] = 0x80
        XCTAssertNil(Proto.displayBytes(reply), "mixed bytes")
        XCTAssertNil(Proto.displayBrightness(from: Proto.packet([0x11, 0x00]), byte: 0x80), "not a settings reply")
    }

    func testDockProfilesForConfig() {
        var cfg = Config()
        cfg.profiles = [ProfileConfig(id: 1, name: "Main"), ProfileConfig(id: 2, name: "Two")]
        XCTAssertEqual(ProfileSwitch.dockProfiles(for: cfg), [0x01, 0x02, 0x13, 0x14, 0x15])
        cfg.profiles = [ProfileConfig(id: 1, name: "Main")]
        XCTAssertEqual(ProfileSwitch.dockProfiles(for: cfg), [0x01, 0x12, 0x13, 0x14, 0x15], "the factory list")
        cfg.profiles = [ProfileConfig(id: 1, name: "Main"), ProfileConfig(id: 3, name: "Three")]
        XCTAssertEqual(ProfileSwitch.dockProfiles(for: cfg), [0x01, 0x03, 0x12, 0x14, 0x15], "gaps compacted first")
        cfg.profiles = [ProfileConfig(id: 1, name: "Main"), ProfileConfig(id: 3, name: "Three"), ProfileConfig(id: 5, name: "Five")]
        XCTAssertEqual(ProfileSwitch.dockProfiles(for: cfg), [0x01, 0x03, 0x05, 0x12, 0x14])
    }

    func testProfilesNeedingSetUpWithCompactedList() {
        var cfg = Config()
        cfg.profiles = [
            ProfileConfig(id: 1, name: "Main"),
            ProfileConfig(id: 2, name: "Two"),
            ProfileConfig(id: 3, name: "Three"),
        ]
        // Base Camp's compacted list when profile 2 was deleted: 3 is listed at index 1, 2 is hidden at index 4.
        let compacted: [UInt8] = [0x01, 0x03, 0x14, 0x15, 0x12]
        let needing = ProfileSwitch.profilesNeedingSetUp(cfg, dockList: compacted, ready: [2, 3])
        XCTAssertEqual(needing.map(\.id), [2], "checks dial list membership regardless of slot position")
        XCTAssertTrue(ProfileSwitch.profilesNeedingSetUp(cfg, dockList: [0x01, 0x02, 0x03, 0x14, 0x15], ready: [2, 3]).isEmpty)
        XCTAssertEqual(ProfileSwitch.profilesNeedingSetUp(cfg, dockList: [0x01, 0x02, 0x03, 0x14, 0x15], ready: [2]).map(\.id), [3])
    }

    /// A mode switch keeps what the keyboard reported (the dial's profile
    /// list and screensaver / turn-off switches) while changing the mode nibble.
    func testModeWriteKeepsSettings() throws {
        // Profile list with profile 2 listed (02), clock with screensaver on.
        let reply = Proto.packet([0x11, 0x14, 0x00, 0x00, 0x01, 0xFF, 0x00, 0xF0, 0xCC, 0x20, 0x11, 0x2C, 0x01, 0x1E, 0x00,
                                  0x01, 0x02, 0x13, 0x14, 0x15, 0x02, 0x00, 0x32])
        XCTAssertEqual(DeviceState(raw: reply).mainMode, .clock)
        XCTAssertEqual(DeviceState(raw: reply).dockProfiles, [0x01, 0x02, 0x13, 0x14, 0x15])
        let p = try XCTUnwrap(Proto.modeWrite(from: reply, mode: .cpu))
        XCTAssertEqual(p[10], 0x91, "CPU, screensaver bit kept")
        XCTAssertEqual(Array(p[11...19]), Array(reply[11...19]), "timers and profile list as read")
        XCTAssertEqual(Array(p[0...4]), [0x11, 0x14, 0x00, 0x01, 0x01])
        XCTAssertEqual(p[20], 0x02)
        XCTAssertEqual(DeviceState(raw: p).mainMode, .cpu)
        var turnOff = reply
        turnOff[10] = 0x13
        XCTAssertEqual(try XCTUnwrap(Proto.modeWrite(from: turnOff, mode: .clock))[10], 0x13, "screensaver and turn-off bits kept")
        XCTAssertNil(Proto.modeWrite(from: Proto.packet([0x11, 0x00]), mode: .clock))
    }

    func testPrepareImagePayloadPatchesZeroChecksum() {
        // Pure black 72×72 RGB565 payload: checksum 0 must be bumped to 1
        // (SDKDLL FUN_1000cfc0), or the firmware keeps the factory picture.
        let black = [UInt8](repeating: 0, count: 10_368)
        let prepared = Proto.prepareImagePayload(black)
        XCTAssertEqual(prepared.checksum, 1)
        XCTAssertEqual(prepared.data[0], 1)
        XCTAssertTrue(prepared.data.dropFirst().allSatisfy { $0 == 0 })

        // Non-zero checksum is left untouched.
        let sample: [UInt8] = [0x12, 0x34, 0x56]
        let kept = Proto.prepareImagePayload(sample)
        XCTAssertEqual(kept.data, sample)
        XCTAssertEqual(kept.checksum, 0x9C)

        // Wrap-around checksum 0 starting with 0xFF bumps the first byte < 0xFF
        // so the real byte sum still matches checksum == 1.
        var wrap = [UInt8](repeating: 0xFF, count: 256)
        wrap.append(0x00)
        wrap.append(0x00)
        // 256 * 0xFF = 0xFF00; add 0x80 + 0x80 -> 0x10000 & 0xFFFF == 0.
        wrap[256] = 0x80
        wrap[257] = 0x80
        let fixed = Proto.prepareImagePayload(wrap)
        XCTAssertEqual(fixed.checksum, 1)
        let recomputed = fixed.data.reduce(UInt16(0)) { $0 &+ UInt16($1) }
        XCTAssertEqual(recomputed, 1)
    }

    func testParseTransferAckAndPicCancel() throws {
        // Final commit OK: aa 55 10 fa <10368 LE> <0x0001 LE> fa
        let ok = Proto.packet([0xAA, 0x55, 0x10, 0xFA, 0x80, 0x28, 0x00, 0x01, 0x00, 0xFA])
        let ack = try XCTUnwrap(Proto.parseTransferAck(ok))
        XCTAssertTrue(ack.isOk)
        XCTAssertEqual(ack.received, 10_368)
        XCTAssertEqual(ack.checksum, 1)
        XCTAssertTrue(ack.isCommitted(expectedChecksum: 1))
        XCTAssertFalse(ack.isCommitted(expectedChecksum: 2), "checksum mismatch must fail")

        // Rejected commit: byte 9 == 0xFE (not 0xFA)
        let rejected = Proto.packet([0xAA, 0x55, 0x10, 0xFA, 0x80, 0x28, 0x00, 0x01, 0x00, 0xFE])
        XCTAssertFalse(try XCTUnwrap(Proto.parseTransferAck(rejected)).isCommitted(expectedChecksum: 1))

        // Fast-OK (0xFC) and busy (0xFB)
        let fast = Proto.packet([0xAA, 0x55, 0x10, 0xFC, 0x40, 0x00, 0x00, 0x00, 0x00, 0x00])
        XCTAssertTrue(try XCTUnwrap(Proto.parseTransferAck(fast)).isFastOk)
        let busy = Proto.packet([0xAA, 0x55, 0x10, 0xFB, 0x40, 0x00, 0x00, 0x00, 0x00, 0x00])
        XCTAssertTrue(try XCTUnwrap(Proto.parseTransferAck(busy)).isBusy)

        XCTAssertEqual(Array(Proto.picCancel.prefix(4)), [0x1D, 0x00, 0x00, 0x00])
    }

    func testProfileDisplayBrightness() throws {
        let reply = Proto.packet([0x11, 0x14, 0x00, 0x00, 0x01, 0xFF, 0x00, 0xF0, 0xCC, 0x20, 0x10, 0x2C, 0x01, 0x1E, 0x00,
                                  0x01, 0x02, 0x13, 0x14, 0x15, 0x02, 0x00, 0x32])
        let p = try XCTUnwrap(Proto.profileDisplayBrightness(from: reply, profile: 2, dial: 0xE4, numpad: 0x80))
        XCTAssertEqual(Array(p[23...24]), [0x00, 0x00], "profile 1 untouched")
        XCTAssertEqual(Array(p[25...26]), [0xE4, 0x80], "profile 2 dial 100%, numpad 0% off")
        XCTAssertTrue(p[27...32].allSatisfy { $0 == 0x00 }, "profiles 3–5 untouched")

        XCTAssertNil(Proto.profileDisplayBrightness(from: reply, profile: 0, dial: 0xE4, numpad: 0x80))
        XCTAssertNil(Proto.profileDisplayBrightness(from: reply, profile: 6, dial: 0xE4, numpad: 0x80))

        XCTAssertEqual(Proto.displayBrightnessByte(percent: nil), 0x00)
        XCTAssertEqual(Proto.displayBrightnessByte(percent: 0), 0x80)
        XCTAssertEqual(Proto.displayBrightnessByte(percent: 25), 0x99)
        XCTAssertEqual(Proto.displayBrightnessByte(percent: 50), 0xB2)
        XCTAssertEqual(Proto.displayBrightnessByte(percent: 75), 0xCB)
        XCTAssertEqual(Proto.displayBrightnessByte(percent: 100), 0xE4)

        let bulk: [UInt8] = [0x00, 0x00, 0xE4, 0x80, 0x99, 0xB2, 0xCB, 0x00, 0x80, 0x80]
        let packet = try XCTUnwrap(Proto.displayBrightness(from: reply, bytes: bulk))
        XCTAssertEqual(Array(packet[23...32]), bulk)
        XCTAssertNil(Proto.displayBrightness(from: reply, bytes: [0x00, 0x80]))

        var cfg = Config()
        var p2 = ProfileConfig(id: 2, name: "Idle")
        p2.dialBrightness = 100
        p2.dScreensOff = true
        cfg.profiles.append(p2)
        var p3 = ProfileConfig(id: 3, name: "Dim")
        p3.dialBrightness = 50
        p3.dScreensBrightness = 25
        cfg.profiles.append(p3)
        XCTAssertEqual(Proto.displayBrightnessBytes(for: cfg), [0x00, 0x00, 0xE4, 0x80, 0xB2, 0x99, 0x00, 0x00, 0x00, 0x00])
    }

    func testDigitalClockNibbleAndKnownDialMenus() throws {
        let reply = Proto.packet([0x11, 0x14, 0x00, 0x00, 0x01, 0xFF, 0x00, 0xF0, 0xCC, 0x20, 0x11, 0x2C, 0x01, 0x1E, 0x00,
                                  0x01, 0x02, 0x13, 0x14, 0x15, 0x02, 0x00, 0x32])
        let digital = try XCTUnwrap(Proto.modeWrite(from: reply, mode: .clock, digitalClock: true))
        XCTAssertEqual(digital[10], 0x21, "digital clock high nibble 0x20 with screensaver bit kept")
        XCTAssertEqual(DeviceState(raw: digital).mainMode, .clock)
        XCTAssertEqual(Proto.modeSwitch(deviceBytes: [0xF0, 0xCC, 0x20], mode: .clock, digitalClock: true)[10], 0x20)

        var probe = reply
        probe[10] = 0x31
        XCTAssertEqual(DeviceState(raw: probe).knownDialMenuName, "stopwatch")
        probe[10] = 0x41
        XCTAssertEqual(DeviceState(raw: probe).knownDialMenuName, "timer")
        probe[10] = 0x81
        XCTAssertEqual(DeviceState(raw: probe).knownDialMenuName, "brightness")
        probe[10] = 0x51
        XCTAssertNil(DeviceState(raw: probe).knownDialMenuName)
    }

    func testDialSettingsRoundTripAndValidation() throws {
        var reply = Proto.packet([0x11, 0x14, 0x00, 0x00, 0x01, 0xDF, 0x14, 0xF0, 0xCC, 0x20, 0x93, 0x2C, 0x01, 0x78, 0x00,
                                  0x01, 0x02, 0x13, 0x14, 0x15, 0x02, 0x00, 0x32,
                                  0xE4, 0xCB, 0x00, 0x80, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00])
        let ds = try XCTUnwrap(DeviceState(raw: reply).dialSettings)
        XCTAssertEqual(ds.menuMask, 0xDF)
        XCTAssertFalse(ds.isEnabled(.pcInfo))
        XCTAssertTrue(ds.isEnabled(.clock))
        XCTAssertEqual(ds.menuColor, RGB(r: 0xF0, g: 0xCC, b: 0x20))
        XCTAssertTrue(ds.screensaverEnabled)
        XCTAssertTrue(ds.turnOffEnabled)
        XCTAssertEqual(ds.screensaverSeconds, 300)
        XCTAssertEqual(ds.turnOffSeconds, 120)
        XCTAssertEqual(ds.doubleClickSpeed, 50)

        var zeroMenus = ds
        zeroMenus.menuMask = 0
        XCTAssertNil(Proto.dialSettingsWrite(from: reply, zeroMenus), "menuMask 0 must be refused")

        let updated = DialSettings(menuMask: 0xAB, menuColor: RGB(r: 0x10, g: 0x20, b: 0x30),
                                   screensaverEnabled: false, turnOffEnabled: true,
                                   screensaverSeconds: 5000, turnOffSeconds: 0, doubleClickSpeed: 250)
        let pkt = try XCTUnwrap(Proto.dialSettingsWrite(from: reply, updated))
        XCTAssertEqual(pkt[4], 0x01, "byMMDockPlug preserved")
        XCTAssertEqual(pkt[20], 0x02, "byNumpadPlug preserved")
        XCTAssertEqual(pkt[6], 0x14, "menu index preserved")
        XCTAssertEqual(Array(pkt[15...19]), [0x01, 0x02, 0x13, 0x14, 0x15], "dock profiles preserved")
        XCTAssertEqual(Array(pkt[23...32]), Array(reply[23...32]), "exBrightness preserved")
        XCTAssertEqual(pkt[5], 0xAB)
        XCTAssertEqual(Array(pkt[7...9]), [0x10, 0x20, 0x30])
        XCTAssertEqual(pkt[10], 0x92, "high nibble 0x90 kept; screensaver off, turn-off on")
        XCTAssertEqual(Int(pkt[11]) | (Int(pkt[12]) << 8), 1800, "screensaver clamped to 1800 s")
        XCTAssertEqual(Int(pkt[13]) | (Int(pkt[14]) << 8), 1, "turn-off clamped to at least 1 s")
        XCTAssertEqual(pkt[22], 200, "double-click speed clamped to 200")

        reply[10] = 0x21
        var onlyFlipTurnOff = try XCTUnwrap(DeviceState(raw: reply).dialSettings)
        onlyFlipTurnOff.screensaverEnabled = true
        onlyFlipTurnOff.turnOffEnabled = false
        let pkt2 = try XCTUnwrap(Proto.dialSettingsWrite(from: reply, onlyFlipTurnOff))
        XCTAssertEqual(pkt2[10] & 0xF0, 0x20)
        XCTAssertEqual(pkt2[10] & 0x03, 0x01)
    }

    func testBoardSettings12Commands() {
        XCTAssertEqual(Array(Proto.settingRead(Proto.settingIndicatorLed).prefix(5)), [0x12, 0x07, 0x00, 0x00, 0x00])
        XCTAssertEqual(Array(Proto.settingWrite(Proto.settingIndicatorLed, value: 1).prefix(5)), [0x12, 0x07, 0x00, 0x01, 0x01])
        XCTAssertEqual(Array(Proto.settingWrite(Proto.settingSyncAcrossProfiles, value: 1).prefix(5)), [0x12, 0x08, 0x00, 0x01, 0x01])
        XCTAssertEqual(Array(Proto.settingWrite(Proto.settingGameModeStatus, value: 1).prefix(5)), [0x12, 0x09, 0x00, 0x01, 0x01])

        let opts: GameModeOptions = [.shiftTab, .winKey, .altTab]
        XCTAssertEqual(opts.rawValue, 0x0D)
        XCTAssertEqual(Array(Proto.settingWrite(Proto.settingGameMode, value: opts.rawValue).prefix(5)),
                       [0x12, 0x06, 0x00, 0x01, 0x0D])

        let readReply = Proto.packet([0x12, 0x06, 0x00, 0x00, 0x04])
        XCTAssertEqual(Proto.settingReplyValue(in: readReply, sub: Proto.settingGameMode), 0x04)
        let writeEcho = Proto.packet([0x12, 0x06, 0x00, 0x01, 0x0F])
        XCTAssertNil(Proto.settingReplyValue(in: writeEcho, sub: Proto.settingGameMode), "write echoes must be ignored")
    }

    func testEffectContentAndDialLightness() {
        XCTAssertEqual(Array(Proto.effectContent(profile: 1, slot: 4).prefix(6)), [0x11, 0x01, 0x00, 0x01, 0x01, 0x04])
        func reply(_ b: UInt8) -> [UInt8] { Proto.packet([0x11, 0x01, 0x00, 0x01, 0x01, 0x04, 0x03, 0x00, 0x00, b]) }
        // Plain 0…100 values (app writes and firmware 57.24.20).
        XCTAssertEqual(Proto.effectLightness(reply(0x00)), 0)
        XCTAssertEqual(Proto.effectLightness(reply(0x19)), 25)
        XCTAssertEqual(Proto.effectLightness(reply(0x32)), 50)
        XCTAssertEqual(Proto.effectLightness(reply(0x4B)), 75)
        XCTAssertEqual(Proto.effectLightness(reply(0x64)), 100)
        // Bit-7 form (`0x80 | percent`) seen on mismatched older Media Dock (57.22.18).
        XCTAssertEqual(Proto.effectLightness(reply(0xE4)), 100)
        XCTAssertEqual(Proto.effectLightness(reply(0x99)), 25)
        XCTAssertEqual(Proto.effectLightness(reply(0x80)), 0)
        XCTAssertNil(Proto.effectLightness(reply(0x65)))
        XCTAssertNil(Proto.effectLightness(reply(0xFF)))
        XCTAssertNil(Proto.effectLightness(Proto.packet([0x11, 0x14])))
    }
}
