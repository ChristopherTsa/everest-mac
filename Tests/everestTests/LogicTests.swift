import AppKit
import XCTest
@testable import everest

/// Configuration, profiles and rendering — everything that needs no keyboard.
final class LogicTests: XCTestCase {
    private var dir: URL!

    override func setUp() {
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("everest-tests-\(UUID().uuidString)")
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        setenv("EVEREST_CONFIG_DIR", dir.path, 1)
    }

    override func tearDown() {
        unsetenv("EVEREST_CONFIG_DIR")
        try? FileManager.default.removeItem(at: dir)
        LedLayout.use(.uk)
    }

    func testMenuKeepsQuickActionsAndAbout() async {
        await MainActor.run {
            _ = NSApplication.shared
            let model = EverestModel()
            var opened = false
            var about = false
            var quit = false
            var section: Section?
            let controller = StatusBarController(model: model, openWindow: { opened = true; section = $0 },
                                                 about: { about = true }, quit: { quit = true })

            // A missing permission comes first, in its own group, and leads
            // to the page that explains it.
            model.accessibilityOK = false
            let warned = NSMenu()
            controller.menuNeedsUpdate(warned)
            XCTAssertEqual(warned.items.first?.title, tr("menu.allowAccessibility"))
            XCTAssertEqual(warned.items.dropFirst().first?.isSeparatorItem, true)
            let warning = warned.items[0]
            XCTAssertTrue(NSApp.sendAction(warning.action!, to: warning.target, from: warning))
            XCTAssertEqual(section, .system)
            opened = false

            model.accessibilityOK = true
            let menu = NSMenu()
            controller.menuNeedsUpdate(menu)
            let actions = menu.items.filter { !$0.isSeparatorItem }
            XCTAssertEqual(actions.map(\.title), [
                tr("menu.about"),
                tr("menu.profile", model.activeProfile?.title ?? "—"), tr("lighting.title"),
                tr("menu.open"), tr("menu.quit"),
            ])
            XCTAssertEqual(menu.items.map(\.isSeparatorItem), [false, true, false, false, true, false, true, false])
            XCTAssertNotNil(actions[1].submenu)
            XCTAssertNotNil(actions[2].submenu)
            for item in actions.prefix(4) { XCTAssertNotNil(item.image) }
            for item in actions where item.submenu == nil {
                XCTAssertTrue(NSApp.sendAction(item.action!, to: item.target, from: item))
            }
            XCTAssertTrue(opened)
            XCTAssertTrue(about)
            XCTAssertTrue(quit)
        }
    }

    // MARK: Config file

    func testSaveIsPrivateAndReadable() throws {
        var cfg = Config()
        cfg.clockFormat = "12h"
        cfg.save()
        let attrs = try FileManager.default.attributesOfItem(atPath: Config.file.path)
        XCTAssertEqual((attrs[.posixPermissions] as? NSNumber)?.intValue, 0o600)
        XCTAssertEqual(Config.load().clockFormat, "12h")
        XCTAssertNotNil(Config.fileStamp)
    }

    /// A typo in a hand-edited file must not be replaced by the defaults.
    func testInvalidFileIsKeptAside() throws {
        try FileManager.default.createDirectory(at: Config.directory, withIntermediateDirectories: true)
        try Data(#"{"clockFormat": 12h}"#.utf8).write(to: Config.file)
        XCTAssertEqual(Config.load().clockFormat, "24h", "defaults")
        let kept = try FileManager.default.contentsOfDirectory(atPath: dir.path).filter { $0.hasPrefix("config.json.bad-") }
        XCTAssertEqual(kept.count, 1)
        XCTAssertFalse(FileManager.default.fileExists(atPath: Config.file.path))
    }

    /// The JSON keeps the plain strings; an unknown type does not make the
    /// file unreadable.
    func testActionKindsInJSON() throws {
        let data = try JSONEncoder().encode(ButtonAction(type: .noAction, value: ""))
        XCTAssertTrue(String(decoding: data, as: UTF8.self).contains(#""type":"none""#))
        let odd = try JSONDecoder().decode(ButtonAction.self, from: Data(#"{"type":"teleport","value":"x"}"#.utf8))
        XCTAssertEqual(odd.type, .noAction)
        let app = try JSONDecoder().decode(ButtonAction.self, from: Data(#"{"type":"app","value":"/A.app"}"#.utf8))
        XCTAssertEqual(app.type, .app)
    }

    /// Profile keys: next / previous wrap around the configured profiles
    /// (in id order, gaps allowed), an id must exist.
    func testProfileRequests() {
        var cfg = Config()
        cfg.profiles = [1, 2, 4].map { ProfileConfig(id: $0, name: "P\($0)") }
        XCTAssertEqual(ProfileRequest.resolve("next", current: 1, config: cfg), 2)
        XCTAssertEqual(ProfileRequest.resolve("next", current: 2, config: cfg), 4)
        XCTAssertEqual(ProfileRequest.resolve("next", current: 4, config: cfg), 1)
        XCTAssertEqual(ProfileRequest.resolve("previous", current: 1, config: cfg), 4)
        XCTAssertEqual(ProfileRequest.resolve("4", current: 1, config: cfg), 4)
        XCTAssertNil(ProfileRequest.resolve("3", current: 1, config: cfg), "no profile 3")
        XCTAssertNil(ProfileRequest.resolve("teleport", current: 1, config: cfg))
        ProfileRequest.post("next")
        XCTAssertEqual(ProfileRequest.take(), "next")
        XCTAssertNil(ProfileRequest.take(), "taken once")
        let json = try? JSONEncoder().encode(ButtonAction(type: .profile, value: "next"))
        XCTAssertTrue(json.map { String(decoding: $0, as: UTF8.self).contains(#""type":"profile""#) } ?? false)
    }

    /// Night mode state: written atomically, read back by every process.
    func testNightModeState() {
        XCTAssertFalse(NightMode.active, "no file: day")
        NightMode.write(NightMode.State(active: true, mutedByUs: true, savedVolume: nil))
        XCTAssertEqual(NightMode.read(), NightMode.State(active: true, mutedByUs: true, savedVolume: nil))
        XCTAssertTrue(NightMode.active)
        XCTAssertEqual(ActionKind(rawValue: "night"), .night)
    }

    /// Night screens: a wake on the desk ends the night (on trial), a
    /// remote session gets them black (not asleep), back to sleep when it
    /// lets go.
    func testNightScreensSteps() {
        typealias S = NightScreens
        XCTAssertEqual(S.step(enforce: true, awakeFor: 1.5, remote: false, blackedOut: false), .wake)
        XCTAssertEqual(S.step(enforce: true, awakeFor: 0.5, remote: false, blackedOut: false), .none, "a remote session may still show up")
        XCTAssertEqual(S.step(enforce: true, awakeFor: nil, remote: false, blackedOut: false), .none)
        XCTAssertEqual(S.step(enforce: true, awakeFor: 0, remote: true, blackedOut: false), .blackOut)
        XCTAssertEqual(S.step(enforce: true, awakeFor: nil, remote: true, blackedOut: false), .none, "asleep: left asleep")
        XCTAssertEqual(S.step(enforce: true, awakeFor: 5, remote: true, blackedOut: true), .none)
        XCTAssertEqual(S.step(enforce: true, awakeFor: 5, remote: false, blackedOut: true), .restoreAndSleep)
        XCTAssertEqual(S.step(enforce: false, awakeFor: 5, remote: true, blackedOut: true), .restore, "night key")
        XCTAssertEqual(S.step(enforce: false, awakeFor: 5, remote: false, blackedOut: false), .none)
        XCTAssertNotNil(S.bootTime())

        XCTAssertEqual(S.trial(elapsed: 5, locked: true, remote: false), .wait)
        XCTAssertEqual(S.trial(elapsed: 5, locked: false, remote: false), .over, "unlocked: someone is there")
        XCTAssertEqual(S.trial(elapsed: 20, locked: true, remote: false), .nightAgain)
        XCTAssertEqual(S.trial(elapsed: 5, locked: false, remote: true), .nightAgain, "a remote session: dark on the desk")
    }

    /// After the night, the screens stay held on while the session is locked,
    /// and a few seconds after it is unlocked and used; never beyond a minute.
    func testNightWakeHold() {
        typealias S = NightScreens
        XCTAssertTrue(S.wakeHold(heldFor: 11, unlockedFor: nil, inputSinceEnd: true), "typing the password")
        XCTAssertTrue(S.wakeHold(heldFor: 12, unlockedFor: 1, inputSinceEnd: true), "just unlocked")
        XCTAssertFalse(S.wakeHold(heldFor: 16, unlockedFor: 5, inputSinceEnd: true))
        XCTAssertTrue(S.wakeHold(heldFor: 16, unlockedFor: 5, inputSinceEnd: false), "no password asked, nobody touched anything yet")
        XCTAssertFalse(S.wakeHold(heldFor: 16, unlockedFor: 5, inputSinceEnd: nil))
        XCTAssertFalse(S.wakeHold(heldFor: 60, unlockedFor: nil, inputSinceEnd: true), "nobody unlocked it")
    }

    /// A night from before the restart ends; one from this boot, or an old
    /// file without a boot time, stays.
    func testNightEndsAfterRestart() {
        var cfg = Config()
        cfg.nightSleepsDisplays = false   // ending it would wake the real screens
        cfg.save()
        NightMode.write(NightMode.State(active: true, bootTime: 1))
        XCTAssertTrue(NightMode.endIfStale())
        XCTAssertFalse(NightMode.active)
        NightMode.write(NightMode.State(active: true, bootTime: NightScreens.bootTime()))
        XCTAssertFalse(NightMode.endIfStale())
        XCTAssertTrue(NightMode.active)
        NightMode.write(NightMode.State(active: true))
        XCTAssertFalse(NightMode.endIfStale())
    }

    // MARK: Factory defaults

    func testFactoryKeys() {
        let keys = FactoryKeys.buttons
        XCTAssertEqual(keys.count, 4)
        XCTAssertEqual(keys[0].action.type, .shell)
        XCTAssertEqual(keys[0].action.value, "open -b com.mrrcalendar.everest")
        XCTAssertEqual(keys[1].action.value, "/System/Library/CoreServices/Finder.app")
        XCTAssertEqual(keys[2].action.value, "pmset sleepnow")
        XCTAssertEqual(keys[3].action.value, "/System/Applications/Utilities/Activity Monitor.app")
        XCTAssertTrue(keys.allSatisfy { $0.iconPath == nil }, "a factory key has no custom picture")
        XCTAssertEqual(Config().buttons.map(\.action.value), keys.map(\.action.value))
    }

    func testFactoryPicturesAreDrawn() {
        for i in 0..<4 {
            let img = FactoryIcons.image(i)
            XCTAssertNotNil(img, "D\(i + 1)")
            XCTAssertEqual(img?.size.width, 256)
        }
        XCTAssertNil(FactoryIcons.image(4))
        XCTAssertGreaterThan(BrandMark.image.size.width, 100, "the mark is drawn")
    }

    // MARK: Config

    func testOldOpenAppActionFollowsTheNewIdentifier() throws {
        var old = Config()
        old.profiles[0].buttons[0].action.value = "open -b local.everest-mac"
        let data = try JSONEncoder().encode(old)
        let decoded = try JSONDecoder().decode(Config.self, from: data)
        XCTAssertEqual(decoded.profiles[0].buttons[0].action.value, "open -b com.mrrcalendar.everest")
    }

    func testRoundTrip() throws {
        var cfg = Config()
        cfg.profiles[0].name = "Coding"
        cfg.profiles.append(ProfileConfig(id: 2, name: "Music"))
        cfg.profiles[1].apps = [LinkedApp(bundleID: "com.apple.logic10", name: "Logic Pro", path: "/Applications/Logic Pro.app")]
        cfg.layoutOverride = .french
        cfg.daemonEnabled = false
        cfg.hideDockIcon = true
        cfg.save()
        let back = Config.load()
        XCTAssertEqual(back.profiles.map(\.name), ["Coding", "Music"])
        XCTAssertEqual(back.profiles[1].apps.first?.bundleID, "com.apple.logic10")
        XCTAssertEqual(back.layoutOverride, .french)
        XCTAssertFalse(back.daemonEnabled)
        XCTAssertTrue(back.hideDockIcon)
        XCTAssertTrue(back.keepRunning, "defaults survive")
    }

    func testProfileDisplayBrightnessConfigRoundTrip() throws {
        var cfg = Config()
        var p2 = ProfileConfig(id: 2, name: "Idle")
        p2.dialBrightness = 100
        p2.dScreensBrightness = 0
        p2.dScreensOff = true
        cfg.profiles.append(p2)
        cfg.save()
        let back = Config.load()
        XCTAssertEqual(back.profiles[1].dialBrightness, 100)
        XCTAssertEqual(back.profiles[1].dScreensBrightness, 0)
        XCTAssertTrue(back.profiles[1].areDScreensOff)
        XCTAssertEqual(back.profiles[1].dialDisplayByte, 0xE4)
        XCTAssertEqual(back.profiles[1].numpadDisplayByte, 0x80)

        // Legacy profile without `dialBrightness` / `dScreensBrightness` and only `dScreensOff: true`.
        var legacySrc = ProfileConfig(id: 3, name: "Legacy")
        legacySrc.dScreensOff = true
        let legacyData = try JSONEncoder().encode(legacySrc)
        XCTAssertFalse(String(decoding: legacyData, as: UTF8.self).contains("dialBrightness"))
        XCTAssertFalse(String(decoding: legacyData, as: UTF8.self).contains("dScreensBrightness"))
        let legacy = try JSONDecoder().decode(ProfileConfig.self, from: legacyData)
        XCTAssertEqual(legacy.effectiveDScreensBrightness, 0)
        XCTAssertTrue(legacy.areDScreensOff)
        XCTAssertEqual(legacy.numpadDisplayByte, 0x80)
        XCTAssertEqual(legacy.dialDisplayByte, 0x00)
    }

    func testDockPreferenceDefaultsAndCanBeDisabled() throws {
        let legacy = try JSONDecoder().decode(Config.self, from: Data("{}".utf8))
        XCTAssertFalse(legacy.hideDockIcon, "old configurations keep the Dock icon")
        var cfg = Config()
        cfg.hideDockIcon = true
        cfg.save()
        cfg = Config.load()
        cfg.hideDockIcon = false
        cfg.save()
        XCTAssertFalse(Config.load().hideDockIcon, "turning the option off is saved too")
    }

    func testMigrationFromSingleProfileFile() throws {
        // The format before profiles existed: buttons and lighting at the top.
        let legacy = """
        {"clockStyle":"digital","clockFormat":"12h","monitorMode":false,"mainDisplayMode":"cpu",
         "applyClockOnStart":true,"clearFlashActions":false,
         "buttons":[
          {"name":"One","action":{"type":"url","value":"https://example.com"}},
          {"name":"Two","action":{"type":"none","value":""}},
          {"name":"Three","action":{"type":"none","value":""}},
          {"name":"Four","action":{"type":"keypress","value":"cmd+shift+4"}}]}
        """
        try legacy.write(to: Config.file, atomically: true, encoding: .utf8)
        let cfg = Config.load()
        XCTAssertEqual(cfg.profiles.count, 1)
        XCTAssertEqual(cfg.profiles[0].id, 1)
        XCTAssertEqual(cfg.buttons.map { $0.name ?? "" }, ["One", "Two", "Three", "Four"])
        XCTAssertEqual(cfg.buttons[3].action.value, "cmd+shift+4")
        XCTAssertEqual(cfg.clockStyle, "digital")
        XCTAssertEqual(cfg.mainDisplayMode, "cpu")
        XCTAssertFalse(cfg.monitorMode)
    }

    func testMissingOrBrokenFile() throws {
        XCTAssertEqual(Config.load().profiles.count, 1)
        try "{ not json".write(to: Config.file, atomically: true, encoding: .utf8)
        XCTAssertEqual(Config.load().buttons.count, 4, "a broken file falls back to defaults")
    }

    func testButtonsFollowTheSelectedProfile() {
        var cfg = Config()
        var coding = ProfileConfig(id: 3, name: "Coding")
        coding.buttons[0].name = "Build"
        cfg.profiles.append(coding)
        cfg.selectedProfile = 3
        XCTAssertEqual(cfg.buttons[0].name, "Build")
        XCTAssertEqual(cfg.buttons(for: 1)[0].name, "Everest")
        XCTAssertEqual(cfg.buttons(for: 5)[0].name, "Build", "an unknown profile uses the selected one")
    }

    // MARK: Profile switching

    private func linkedConfig() -> Config {
        var cfg = Config()
        var music = ProfileConfig(id: 2, name: "Music")
        music.apps = [LinkedApp(bundleID: "com.example.logic", name: "Logic", path: "/x")]
        cfg.profiles.append(music)
        cfg.defaultProfile = 1
        return cfg
    }

    func testAutoSwitch() {
        let cfg = linkedConfig()
        let sw = AutoSwitcher()
        XCTAssertEqual(sw.update(frontApp: "com.example.logic", current: 1, config: cfg), 2, "linked app → its profile")
        XCTAssertNil(sw.update(frontApp: "com.example.logic", current: 2, config: cfg), "no repeat")
        XCTAssertEqual(sw.update(frontApp: "com.apple.finder", current: 2, config: cfg), 1, "leaving it → default profile")
        XCTAssertNil(sw.update(frontApp: "com.apple.mail", current: 1, config: cfg))
    }

    func testAutoSwitchLeavesManualChoicesAlone() {
        let cfg = linkedConfig()
        let sw = AutoSwitcher()
        // the profile was picked on the dial: an unrelated app must not undo it
        XCTAssertNil(sw.update(frontApp: "com.apple.finder", current: 3, config: cfg))
    }

    func testAutoSwitchOffAndSelf() {
        var cfg = linkedConfig()
        let sw = AutoSwitcher()
        XCTAssertNil(sw.update(frontApp: AppVersion.bundleIdentifier, current: 1, config: cfg), "our own window is ignored")
        cfg.autoSwitch = false
        XCTAssertNil(AutoSwitcher().update(frontApp: "com.example.logic", current: 1, config: cfg))
    }

    func testProfileSlotAfterSwitch() {
        var p = ProfileConfig(id: 2, name: "x")
        XCTAssertEqual(ProfileSwitch.slot(for: p), 0)
        var l = LightingConfig(); l.source = .firmware; l.firmware.effect = .tornado
        p.lighting = l
        XCTAssertEqual(ProfileSwitch.slot(for: p), 2)
        l.source = .mac
        p.lighting = l
        XCTAssertEqual(ProfileSwitch.slot(for: p), 6, "Mac effects live in the custom slot")
    }

    // MARK: Colour

    func testRGB() {
        XCTAssertEqual(RGB(hex: "#ff8000"), RGB(r: 255, g: 128, b: 0))
        XCTAssertNil(RGB(hex: "xyz"))
        XCTAssertEqual(RGB(r: 1, g: 2, b: 255).hex, "0102ff")
        XCTAssertEqual(RGB.mix(.black, .white, 0), .black)
        XCTAssertEqual(RGB.mix(.black, .white, 1), .white)
        XCTAssertEqual(RGB.scale(.white, 0), .black)
        XCTAssertEqual(RGB.scale(.white, 1), .white)
        XCTAssertEqual(RGB.add(RGB(r: 200, g: 200, b: 200), RGB(r: 200, g: 200, b: 200)), .white, "clips")
        XCTAssertEqual(RGB.hsv(0), RGB(r: 255, g: 0, b: 0))
    }

    // MARK: Rendering

    func testEveryEffectRendersInRange() {
        for layout in [KeyboardLayout.us, .uk] {
            LedLayout.use(layout)
            let used = Set(LedLayout.usedIndices)
            for kind in LedEffect.Kind.allCases {
                for t in [0.0, 1.3, 7.9] {
                    var e = LedEffect(); e.kind = kind
                    let f = LedRenderer.render(e, time: t)
                    XCTAssertEqual(f.main.count, LedLayout.mainLedCount)
                    XCTAssertEqual(f.side.count, LedLayout.sideLedCount)
                    // LEDs without a key (e.g. 111 on an ANSI board) stay dark
                    for i in 0..<LedLayout.mainLedCount where !used.contains(i) {
                        XCTAssertEqual(f.main[i], .black, "\(layout) \(kind): LED \(i) has no key")
                    }
                }
            }
        }
    }

    func testBrightnessAndOff() {
        for kind in LedEffect.Kind.allCases {
            var e = LedEffect(); e.kind = kind; e.brightness = 0
            let f = LedRenderer.render(e, time: 2)
            XCTAssertTrue((f.main + f.side).allSatisfy { $0 == .black }, "\(kind) at brightness 0")
        }
        var off = LedEffect(); off.kind = .off
        XCTAssertTrue(LedRenderer.render(off, time: 1).main.allSatisfy { $0 == .black })
    }

    func testSolidAndPainting() {
        var e = LedEffect(); e.kind = .solid; e.palette = [RGB(r: 10, g: 20, b: 30)]
        let f = LedRenderer.render(e, time: 0)
        XCTAssertEqual(f.main[LedLayout.usedIndices[0]], RGB(r: 10, g: 20, b: 30))
        e.perKey = [41: RGB(r: 255, g: 0, b: 0)]
        let g = LedRenderer.render(e, time: 0)
        XCTAssertEqual(g.main[41], RGB(r: 255, g: 0, b: 0))
        XCTAssertEqual(g.main[0], .black, "unpainted keys stay dark")
    }

    func testFirmwareSimulationRenders() {
        for effect in FirmwareLighting.Effect.allCases {
            var fw = FirmwareLighting(); fw.effect = effect
            let f = LedRenderer.render(fw, time: 1.5)
            XCTAssertEqual(f.main.count, LedLayout.mainLedCount)
            if effect == .off { XCTAssertTrue(f.main.allSatisfy { $0 == .black }) }
        }
    }

    func testDeterministicFrames() {
        var e = LedEffect(); e.kind = .aurora
        XCTAssertEqual(LedRenderer.render(e, time: 3.2).main, LedRenderer.render(e, time: 3.2).main)
    }

    // MARK: Misc

    func testFlashBusyMarker() {
        XCTAssertFalse(FlashBusy.active)
        FlashBusy.set()
        XCTAssertTrue(FlashBusy.active)
        FlashBusy.clear()
        XCTAssertFalse(FlashBusy.active)
    }

    func testPresets() {
        XCTAssertEqual(Set(ButtonPreset.all.map(\.id)).count, ButtonPreset.all.count, "preset ids are unique")
        for p in ButtonPreset.all {
            guard let action = p.action, action.type != .night else { continue }   // night mode takes no value
            XCTAssertFalse(action.value.isEmpty, "\(p.id) has an action value")
            XCTAssertTrue([ActionKind.keypress, .shell, .app].contains(action.type), "\(p.id): \(action.type)")
        }
    }

    func testDialVolumeKeysAndSteps() {
        // data1 of an aux-control-button event: key << 16 | state << 8.
        XCTAssertEqual(DialVolume.volumeKey(data1: 0x0000_0A00)?.key, .up)
        XCTAssertEqual(DialVolume.volumeKey(data1: 0x0000_0A00)?.pressed, true)
        XCTAssertEqual(DialVolume.volumeKey(data1: 0x0001_0B00)?.key, .down)
        XCTAssertEqual(DialVolume.volumeKey(data1: 0x0001_0B00)?.pressed, false)
        XCTAssertNil(DialVolume.volumeKey(data1: 0x0007_0A00), "mute goes through")
        XCTAssertNil(DialVolume.volumeKey(data1: 0x0010_0A00), "play/pause goes through")
        XCTAssertEqual(DialVolume.nextLevel(from: 44, up: true), 46)
        XCTAssertEqual(DialVolume.nextLevel(from: 45, up: false), 43)
        XCTAssertEqual(DialVolume.nextLevel(from: 99, up: true), 100)
        XCTAssertEqual(DialVolume.nextLevel(from: 1, up: false), 0)
        // One fine step (1/64) short of the target, on the side macOS steps from.
        XCTAssertEqual(DialVolume.preset(for: 0.33, up: true), 0.33 - 1.0 / 64, accuracy: 1e-6)
        XCTAssertEqual(DialVolume.preset(for: 0.29, up: false), 0.29 + 1.0 / 64, accuracy: 1e-6)
        XCTAssertEqual(DialVolume.preset(for: 0, up: true), 0, "never below 0")
        XCTAssertEqual(DialVolume.preset(for: 1, up: false), 1, "never above 1")
    }

    func testNowPlayingAnswer() {
        let t = NowPlaying.parse("spotify:track:4uLU6hMCjMI75M1A2tKUQC\nhttps://i.scdn.co/image/ab67616d0000b273abc")
        XCTAssertEqual(t?.id, "spotify:track:4uLU6hMCjMI75M1A2tKUQC")
        XCTAssertEqual(t?.artworkURL?.host, "i.scdn.co")
        XCTAssertNil(NowPlaying.parse(""), "stopped or not running")
        XCTAssertNil(NowPlaying.parse("spotify:ad:000\nhttps://i.scdn.co/image/x"), "ads keep the picture")
        let local = NowPlaying.parse("spotify:local:Artist:Album:Song:200\n\nSong\nArtist")
        XCTAssertNil(local?.artworkURL, "local file: no cover, its title is shown")
        XCTAssertEqual(local?.name, "Song")
        XCTAssertEqual(local?.artist, "Artist")
        XCTAssertNil(NowPlaying.parse("spotify:track:1\nhttp://example.com/a.jpg")?.artworkURL, "https only")
        let full = NowPlaying.parse("spotify:track:1\nhttps://i.scdn.co/image/a\nBlinding Lights\nThe Weeknd")
        XCTAssertEqual(full?.name, "Blinding Lights")
        XCTAssertEqual(full?.artist, "The Weeknd")
    }

    func testSpotifyCommands() {
        XCTAssertEqual(NowPlaying.spotifyURI("https://open.spotify.com/playlist/37i9dQZF1DXcBWIGoYBM5M?si=abc"),
                       "spotify:playlist:37i9dQZF1DXcBWIGoYBM5M")
        XCTAssertEqual(NowPlaying.spotifyURI("https://open.spotify.com/intl-fr/album/4aawyAB9vmqN3uQ7FjRGTy"),
                       "spotify:album:4aawyAB9vmqN3uQ7FjRGTy")
        XCTAssertEqual(NowPlaying.spotifyURI(" spotify:track:4uLU6hMCjMI75M1A2tKUQC "), "spotify:track:4uLU6hMCjMI75M1A2tKUQC")
        XCTAssertNil(NowPlaying.spotifyURI("spotify:track:x\" to quit"), "nothing that could leave the AppleScript string")
        XCTAssertNil(NowPlaying.spotifyURI("https://example.com/playlist/1"))
        XCTAssertEqual(NowPlaying.script(for: "playpause"), "tell application id \"com.spotify.client\" to playpause")
        XCTAssertEqual(NowPlaying.script(for: "shuffle"),
                       "tell application id \"com.spotify.client\" to set shuffling to not shuffling")
        XCTAssertEqual(NowPlaying.script(for: "play:spotify:playlist:abc"),
                       "tell application id \"com.spotify.client\" to play track \"spotify:playlist:abc\"")
        XCTAssertNil(NowPlaying.script(for: "play:"), "play needs a URI")
        XCTAssertNil(NowPlaying.script(for: "bogus"))
        // Volume, as Base Camp's Spotify volume commands.
        XCTAssertEqual(NowPlaying.command("volumeup")?.1, "10", "default step")
        XCTAssertEqual(NowPlaying.command("volumedown:5")?.1, "5")
        XCTAssertEqual(NowPlaying.command("volume:0")?.1, "0")
        XCTAssertNil(NowPlaying.command("volumeup:0"), "a step of 0 does nothing")
        XCTAssertNil(NowPlaying.command("volume:101"))
        XCTAssertNil(NowPlaying.command("volume:abc"))
        XCTAssertNil(NowPlaying.command("mute:3"))
        XCTAssertEqual(NowPlaying.script(for: "volume:40"),
                       "tell application id \"com.spotify.client\" to set sound volume to 40")
        XCTAssertEqual(NowPlaying.script(for: "mute", muteTo: 35),
                       "tell application id \"com.spotify.client\" to set sound volume to 35")
        XCTAssertTrue(NowPlaying.script(for: "volumeup:15")?.contains("(sound volume) + 15") == true)
        XCTAssertTrue(NowPlaying.script(for: "volumedown")?.contains("(sound volume) - 10") == true)
    }

    func testUnknownNowPlayingStyleShowsTheCover() throws {
        let b = try JSONDecoder().decode(ButtonConfig.self, from: Data(#"""
            {"action":{"type":"spotify","value":"playpause"},"nowPlaying":true,"nowPlayingStyle":"somethingElse"}
            """#.utf8))
        XCTAssertEqual(b.nowPlayingStyle, .cover)
    }

    func testNowPlayingPicturesDraw() {
        let t = NowPlaying.Track(id: "spotify:track:1", artworkURL: nil, name: "Bohemian Rhapsody", artist: "Queen")
        for style in NowPlaying.Style.allCases {
            let image = NowPlaying.render(style, track: t, cover: nil)
            XCTAssertEqual(image?.width, NowPlaying.side, style.rawValue)
            XCTAssertNotNil(image.flatMap { try? ImageTools.rgb565(image: $0, width: Keyboard.iconW, height: Keyboard.iconH) })
        }
    }

    func testMediaKeyEventData() {
        // NX_KEYTYPE_PLAY = 16: what the DialVolume tap decodes back.
        XCTAssertEqual(ActionRunner.mediaKeyData(16, down: true), 0x0010_0A00)
        XCTAssertEqual(ActionRunner.mediaKeyData(16, down: false), 0x0010_0B00)
        XCTAssertEqual(DialVolume.volumeKey(data1: ActionRunner.mediaKeyData(0, down: true))?.key, .up)
        XCTAssertEqual(DialVolume.volumeKey(data1: ActionRunner.mediaKeyData(1, down: false))?.pressed, false)
    }

    func testDigitalClockFollowsTheAppSetting() {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = TimeZone(identifier: "UTC")!
        let date = cal.date(from: DateComponents(year: 2026, month: 11, day: 30, hour: 20, minute: 5))!
        XCTAssertEqual(DigitalClock.timeText(date, twelveHour: false, calendar: cal), "20:05")
        XCTAssertEqual(DigitalClock.timeText(date, twelveHour: true, calendar: cal), "8:05")
        let midnight = cal.date(from: DateComponents(year: 2026, month: 11, day: 30, hour: 0, minute: 7))!
        XCTAssertEqual(DigitalClock.timeText(midnight, twelveHour: true, calendar: cal), "12:07")
        XCTAssertEqual(DigitalClock.timeText(midnight, twelveHour: false, calendar: cal), "00:07")
    }

    // MARK: D-key actions from Base Camp

    func testEveryAppShortcutIsAKnownCombo() {
        let items = AppShortcuts.apps.flatMap { $0.sections.flatMap(\.items) }
        XCTAssertGreaterThan(items.count, 70)
        XCTAssertEqual(Set(items.map(\.key)).count, items.count, "duplicate key")
        for item in items {
            let parts = item.combo.split(separator: "+").map(String.init)
            XCTAssertNotNil(ActionRunner.keyCombo(parts), item.combo)
        }
    }

    func testHotkeySwitchKeepsBothCombos() {
        XCTAssertTrue(HotkeySwitch.combos("cmd+c|cmd+v") == ("cmd+c", "cmd+v"))
        XCTAssertTrue(HotkeySwitch.combos(" cmd+c | ") == ("cmd+c", ""))
        XCTAssertTrue(HotkeySwitch.combos("") == ("", ""))
        XCTAssertEqual(HotkeySwitch.value("a", "b"), "a|b")
    }

    func testMultiStepsRoundTripAndSkipWhatCannotRun() {
        let steps = [MultiStep(type: "keypress", value: "cmd+c"), MultiStep(type: MultiStep.delay, value: "200"),
                     MultiStep(type: "mouse", value: "right")]
        let back = MultiStep.steps(MultiStep.value(steps))
        XCTAssertEqual(back.map(\.type), steps.map(\.type))
        XCTAssertEqual(back.map(\.value), steps.map(\.value))
        XCTAssertNil(back[1].action)
        XCTAssertNil(MultiStep(type: "multi", value: "[]").action, "no nesting")
        XCTAssertTrue(MultiStep.steps("not json").isEmpty)
    }

    func testNewActionKindsDecodeByName() throws {
        for (raw, kind) in [("switch", ActionKind.hotkeySwitch), ("multi", .multi), ("mouse", .mouse)] {
            let a = try JSONDecoder().decode(ButtonAction.self, from: Data(#"{"type":"\#(raw)","value":""}"#.utf8))
            XCTAssertEqual(a.type, kind)
        }
        XCTAssertEqual(ActionKind.startValue(.mouse), "left")
        XCTAssertEqual(ActionKind.startValue(.multi), "[]")
    }

    func testLegacyDisplayPadFieldsAreIgnoredOnDecode() throws {
        let json = #"{"name":"MRR","action":{"type":"url","value":"https://example.com"},"live":"mrr"}"#
        let b = try JSONDecoder().decode(ButtonConfig.self, from: Data(json.utf8))
        XCTAssertEqual(b.name, "MRR")
        XCTAssertEqual(b.action.type, .url)

        var raw = try JSONSerialization.jsonObject(with: JSONEncoder().encode(Config())) as! [String: Any]
        raw["padBrightness"] = 80
        var profiles = raw["profiles"] as! [[String: Any]]
        profiles[0]["pad"] = [["action": ["type": "none", "value": ""], "live": "cpu"]]
        raw["profiles"] = profiles
        let data = try JSONSerialization.data(withJSONObject: raw)
        let cfg = try JSONDecoder().decode(Config.self, from: data)
        XCTAssertEqual(cfg.profiles.count, 1)
        XCTAssertEqual(cfg.profiles[0].id, 1)
    }

    // MARK: Connection stability (power, debounce, channel lock, state)

    func testPowerStateMachineSleepDarkWakeFullWake() {
        var pm = PowerStateMachine(settleDuration: 3.0)
        let t0 = Date(timeIntervalSince1970: 1_000)
        XCTAssertEqual(pm.state, .awake)
        XCTAssertFalse(pm.isPaused)

        // Sleep begins while display is off.
        pm.handleWillSleep(now: t0, displayAwake: false, hasDisplays: true)
        XCTAssertEqual(pm.state, .sleeping)
        XCTAssertTrue(pm.isPaused)

        // DarkWake: HasPoweredOn with all displays still asleep must stay paused.
        let t1 = t0.addingTimeInterval(60)
        pm.handleHasPoweredOn(now: t1, displayAwake: false, hasDisplays: true)
        XCTAssertEqual(pm.state, .waitingForDisplayWake)
        XCTAssertTrue(pm.isPaused)
        XCTAssertEqual(pm.poll(now: t1.addingTimeInterval(20), displayAwake: false, hasDisplays: true), .waitingForDisplayWake)

        // DarkWake returns to sleep.
        pm.handleWillSleep(now: t1.addingTimeInterval(45), displayAwake: false, hasDisplays: true)
        XCTAssertEqual(pm.state, .sleeping)

        // FullWake: display wakes -> 3 s settle -> awake.
        let t2 = t1.addingTimeInterval(300)
        pm.handleHasPoweredOn(now: t2, displayAwake: true, hasDisplays: true)
        XCTAssertEqual(pm.state, .settling(until: t2.addingTimeInterval(3.0)))
        XCTAssertTrue(pm.isPaused)
        XCTAssertEqual(pm.poll(now: t2.addingTimeInterval(2.9), displayAwake: true, hasDisplays: true), .settling(until: t2.addingTimeInterval(3.0)))
        XCTAssertEqual(pm.poll(now: t2.addingTimeInterval(3.0), displayAwake: true, hasDisplays: true), .awake)
        XCTAssertFalse(pm.isPaused)
    }

    func testPowerStateMachineFallbacksAndHeadless() {
        var pm = PowerStateMachine(settleDuration: 3.0)
        let t0 = Date(timeIntervalSince1970: 2_000)

        // Vetoed sleep returns to awake immediately.
        pm.handleWillSleep(now: t0, displayAwake: true, hasDisplays: true)
        pm.handleWillNotSleep()
        XCTAssertEqual(pm.state, .awake)

        // Missed HasPoweredOn: display turns off then turns back on -> settles and wakes.
        pm.handleWillSleep(now: t0, displayAwake: true, hasDisplays: true)
        _ = pm.poll(now: t0.addingTimeInterval(2), displayAwake: false, hasDisplays: true)
        XCTAssertEqual(pm.state, .sleeping)
        let wakeAt = t0.addingTimeInterval(30)
        XCTAssertEqual(pm.poll(now: wakeAt, displayAwake: true, hasDisplays: true), .settling(until: wakeAt.addingTimeInterval(3.0)))
        XCTAssertEqual(pm.poll(now: wakeAt.addingTimeInterval(3.0), displayAwake: true, hasDisplays: true), .awake)

        // Headless Mac (no displays): HasPoweredOn settles directly instead of waiting on displays.
        pm.handleWillSleep(now: t0, displayAwake: true, hasDisplays: false)
        pm.handleHasPoweredOn(now: t0.addingTimeInterval(10), displayAwake: true, hasDisplays: false)
        XCTAssertEqual(pm.state, .settling(until: t0.addingTimeInterval(13.0)))
    }

    func testArrangementDebouncerFiltersTransientUnplugGlitches() {
        let full = LedLayout.Arrangement(numpadLeft: true, dockLeft: false, numpadAttached: true, dockAttached: true)
        let unplugged = LedLayout.Arrangement(numpadLeft: false, dockLeft: false, numpadAttached: false, dockAttached: false)
        let dockOnly = LedLayout.Arrangement(numpadLeft: false, dockLeft: false, numpadAttached: false, dockAttached: true)

        var d = ArrangementDebouncer(requiredCount: 3)
        // Full board on initial connect is published immediately.
        XCTAssertEqual(d.observe(full), full)
        XCTAssertNil(d.observe(full))

        // Transient 1–2 tick unplugged glitch (e.g. during wake) is ignored and resets on recovery.
        XCTAssertNil(d.observe(unplugged))
        XCTAssertNil(d.observe(unplugged))
        XCTAssertNil(d.observe(full))
        XCTAssertEqual(d.published, full)

        // Three consecutive readings of a genuine detach confirm the change.
        XCTAssertNil(d.observe(dockOnly))
        XCTAssertNil(d.observe(dockOnly))
        XCTAssertEqual(d.observe(dockOnly), dockOnly)
        XCTAssertEqual(d.published, dockOnly)

        // An initial partial/unplugged reading at boot waits for confirmation too.
        var boot = ArrangementDebouncer(requiredCount: 3)
        XCTAssertNil(boot.observe(unplugged))
        XCTAssertNil(boot.observe(unplugged))
        XCTAssertEqual(boot.observe(full), full)
    }

    func testKeyboardLockReentrancyAndThreadExclusion() {
        // Same-thread re-entrancy must not deadlock.
        let inner = KeyboardLock.withLock(timeout: 1) {
            XCTAssertTrue(KeyboardLock.isHeldByCurrentThread)
            return KeyboardLock.withLock(timeout: 1) { 42 }
        }
        XCTAssertEqual(inner, 42)
        XCTAssertFalse(KeyboardLock.isHeldByCurrentThread)

        // Distinct threads mutually exclude via distinct flock file descriptions.
        let held = DispatchSemaphore(value: 0)
        let release = DispatchSemaphore(value: 0)
        let done = DispatchSemaphore(value: 0)
        var tryLockWhileHeldSucceeded = true

        DispatchQueue.global().async {
            let token = KeyboardLock.acquire(timeout: 2)
            XCTAssertNotNil(token)
            held.signal()
            _ = release.wait(timeout: .now() + 2)
            token?.release()
            done.signal()
        }

        XCTAssertEqual(held.wait(timeout: .now() + 2), .success)
        tryLockWhileHeldSucceeded = KeyboardLock.tryLock() != nil
        XCTAssertFalse(tryLockWhileHeldSucceeded, "second thread must not acquire while first holds the lock")
        release.signal()
        XCTAssertEqual(done.wait(timeout: .now() + 2), .success)

        // Lock is free again after release.
        let after = KeyboardLock.tryLock()
        XCTAssertNotNil(after)
        after?.release()
    }

    func testKeyboardStateRoundTripAndLiveness() {
        let ds = DialSettings(menuMask: 0xFF, menuColor: RGB(r: 0xF0, g: 0xCC, b: 0x20),
                              screensaverEnabled: true, turnOffEnabled: true,
                              screensaverSeconds: 30, turnOffSeconds: 300, doubleClickSpeed: 50)
        let arr = LedLayout.Arrangement(numpadLeft: true, dockLeft: false, numpadAttached: true, dockAttached: true)
        let state = KeyboardState(status: .connected, firmware: "57", layoutCode: 11, dialMode: "clock",
                                  arrangement: arr, dialSettings: ds, indicatorLedsOn: true,
                                  gameModeOptions: 0x05, gameModeActive: false, boardSettingsReadAt: 1234)
        state.publish()
        let read = KeyboardState.read()
        XCTAssertEqual(read, state)
        XCTAssertTrue(read?.isLive == true)

        let dead = KeyboardState(status: .connected, pid: 999_999)
        XCTAssertFalse(dead.isLive)
    }

    func testNeutralisedProfilesPersistence() {
        XCTAssertFalse(NeutralisedProfiles.contains(1))
        NeutralisedProfiles.mark(1)
        NeutralisedProfiles.mark(2)
        XCTAssertTrue(NeutralisedProfiles.contains(1))
        XCTAssertTrue(NeutralisedProfiles.contains(2))
        NeutralisedProfiles.forget(2)
        XCTAssertFalse(NeutralisedProfiles.contains(2))
        NeutralisedProfiles.mark(3)
        var cfg = Config()
        cfg.profiles = [ProfileConfig(id: 1, name: "Main")]
        NeutralisedProfiles.forgetRemoved(cfg)
        XCTAssertTrue(NeutralisedProfiles.contains(1))
        XCTAssertFalse(NeutralisedProfiles.contains(3))
    }

    func testDaemonLogWritesAndRotates() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("everest-log-test-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        let file = dir.appendingPathComponent("daemon.log")
        let prev = dir.appendingPathComponent("daemon.log.1")

        let log1 = DaemonLog(toFile: true, fileURL: file, previousURL: prev, maxBytes: 40)
        log1.write("first line that exceeds forty bytes easily for rotation")
        log1.close()

        let content1 = try String(contentsOf: file, encoding: .utf8)
        XCTAssertTrue(content1.contains("first line that exceeds forty bytes"))
        XCTAssertFalse(FileManager.default.fileExists(atPath: prev.path))

        // Re-opening when file > maxBytes rotates current log to daemon.log.1.
        let log2 = DaemonLog(toFile: true, fileURL: file, previousURL: prev, maxBytes: 40)
        log2.write("second run")
        log2.close()

        XCTAssertTrue(FileManager.default.fileExists(atPath: prev.path))
        let prevContent = try String(contentsOf: prev, encoding: .utf8)
        let curContent = try String(contentsOf: file, encoding: .utf8)
        XCTAssertTrue(prevContent.contains("first line"))
        XCTAssertTrue(curContent.contains("second run"))
        XCTAssertFalse(curContent.contains("first line"))
    }

    func testDaemonControllerStoppedCallbacksAndMacEffectState() {
        let controller = DaemonController()
        XCTAssertFalse(controller.isRunning)
        XCTAssertFalse(controller.hasMacEffect)

        var unavailableCalled = false
        var workCalled = false
        controller.perform({ _ in workCalled = true }, onUnavailable: { unavailableCalled = true })
        XCTAssertFalse(workCalled)
        XCTAssertTrue(unavailableCalled)

        var refreshDone = false
        controller.requestRefresh { refreshDone = true }
        XCTAssertTrue(refreshDone)

        var recoverResult: Bool?
        controller.requestRecover { recoverResult = $0 }
        XCTAssertEqual(recoverResult, false)

        // Mac effect state transitions without touching HID.
        let fx1 = LedEffect(kind: .rainbow)
        var fx2 = LedEffect(kind: .aurora)
        fx2.brightness = 75
        // updateMacEffect is a no-op when no effect is active.
        controller.updateMacEffect(fx2)
        XCTAssertFalse(controller.hasMacEffect)

        controller.setMacEffect(fx1)
        XCTAssertTrue(controller.hasMacEffect)
        controller.updateMacEffect(fx2)
        XCTAssertTrue(controller.hasMacEffect)
        controller.setMacEffect(nil)
        XCTAssertFalse(controller.hasMacEffect)

        let snap = controller.ledSnapshot()
        XCTAssertEqual(snap.main.count, LedLayout.mainLedCount)
        XCTAssertEqual(snap.side.count, LedLayout.sideLedCount)
    }
}
