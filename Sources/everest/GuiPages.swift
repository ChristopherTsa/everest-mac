import AppKit
import SwiftUI
import UniformTypeIdentifiers

// MARK: - Displays

struct DisplaysPage: View {
    @ObservedObject var model: EverestModel
    @State private var pickingDial = false
    @State private var appearance: AppearanceTarget?
    private var tint: Color { Section.displays.tint }

    static var modes: [(Proto.MainMode, String, String)] { [
        (.clock, tr("mode.clock"), "clock.fill"), (.image, tr("mode.image"), "photo.fill"),
        (.volume, tr("mode.volume"), "speaker.wave.2.fill"), (.cpu, "CPU", "cpu"),
        (.gpu, "GPU", "square.stack.3d.up.fill"), (.ram, "RAM", "memorychip.fill"),
        (.hd, tr("mode.disk"), "internaldrive.fill"), (.network, tr("mode.network"), "network"),
        (.apm, "APM", "speedometer"), (.stopwatch, tr("mode.stopwatch"), "stopwatch"),
        (.timer, tr("mode.timer"), "timer"), (.brightness, tr("mode.brightness"), "sun.max.fill"),
    ] }

    static var brightnessItems: [Segmented<Int?>.Item] { [
        .init(value: nil, title: tr("displays.brightness.auto")),
        .init(value: 0, title: tr("fx.off")),
        .init(value: 25, title: "25 %"),
        .init(value: 50, title: "50 %"),
        .init(value: 75, title: "75 %"),
        .init(value: 100, title: "100 %"),
    ] }

    private static func quantizedPercent(_ percent: Int?) -> Int? {
        switch Proto.displayBrightnessByte(percent: percent) {
        case Proto.displaysFollowLighting: return nil
        case Proto.displaysOff: return 0
        case 0x99: return 25
        case 0xB2: return 50
        case 0xCB: return 75
        default: return 100
        }
    }

    static func formatSeconds(_ s: Int) -> String {
        if s < 60 { return "\(s) s" }
        if s % 60 == 0 { return "\(s / 60) min" }
        return "\(s / 60) min \(s % 60) s"
    }

    static func modeTitle(_ raw: String) -> String {
        modes.first { $0.0.rawValue == raw }?.1 ?? raw.capitalized
    }

    var body: some View {
        VStack(spacing: 18) {
            Card(tr("device.dial"), subtitle: tr("displays.dial.subtitle"), icon: "circle.circle", tint: tint) {
                HStack(alignment: .top, spacing: 28) {
                    VStack(spacing: 14) {
                        ZStack {
                            Circle().fill(tint.opacity(0.18)).blur(radius: 40).frame(width: 220, height: 220)
                            DialBezel(size: 210) {
                                DialFace(mode: Proto.MainMode(rawValue: model.config.mainDisplayMode) ?? .clock,
                                         clockStyle: model.config.clockStyle,
                                         twelveHour: model.config.clockFormat == "12h", image: model.dialImage,
                                         sample: model.liveSample, brightness: model.dialBrightnessPreview)
                            }
                        }
                        Text(Self.modeTitle(model.config.mainDisplayMode))
                            .font(.ui(13, .semibold)).foregroundStyle(Theme.textSecondary)
                        // Under the dial it previews, in a space of its own
                        // height whatever the screen: choosing the clock or
                        // the picture neither pushes the page down nor
                        // changes the card's height (a VStack: a Group with
                        // nothing in it would take no room at all).
                        VStack(spacing: 0) {
                            if model.config.mainDisplayMode == "clock" {
                                VStack(spacing: 8) {
                                    Segmented(items: [.init(value: "analog", title: tr("clock.analog"), icon: "clock"),
                                                      .init(value: "digital", title: tr("clock.digital"), icon: "textformat.123")],
                                              selection: Binding(get: { model.config.clockStyle },
                                                                 set: { model.setClock(style: $0) }), tint: tint)
                                    Segmented(items: [.init(value: "24h", title: "24 h"), .init(value: "12h", title: "12 h")],
                                              selection: Binding(get: { model.config.clockFormat },
                                                                 set: { model.setClock(format: $0) }), tint: tint)
                                        // An analog face has no 12 h / 24 h.
                                        .disabled(model.config.clockStyle == "analog")
                                        .opacity(model.config.clockStyle == "analog" ? 0.4 : 1)
                                }
                            } else if model.config.mainDisplayMode == "image" {
                                VStack(spacing: 8) {
                                    HStack(spacing: 8) {
                                        Button { pickingDial = true } label: { Label(tr("displays.chooseImage"), systemImage: "photo") }
                                            .buttonStyle(.primary(tint))
                                            .disabled(model.keysBusy)
                                        IconButton(icon: "arrow.uturn.backward", help: tr("displays.factoryLogo")) {
                                            model.restoreFactoryDialLogo()
                                        }
                                        .disabled(model.keysBusy)
                                    }
                                    Caption(tr("displays.imageCropped"), icon: "crop")
                                }
                            }
                        }
                        .frame(maxWidth: .infinity, minHeight: 72, maxHeight: 72, alignment: .top)
                    }
                    .frame(width: 240)

                    VStack(alignment: .leading, spacing: 18) {
                        VStack(alignment: .leading, spacing: 10) {
                            FieldLabel(tr("displays.display"))
                            LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 10), count: 4), spacing: 10) {
                                ForEach(Self.modes, id: \.0) { m in
                                    ModeTile(title: m.1, icon: m.2, tint: tint,
                                             selected: model.config.mainDisplayMode == m.0.rawValue) {
                                        model.setDialMode(m.0, label: m.1)
                                    }
                                }
                            }
                            Caption(tr("displays.metricsNote"))
                        }


                    }
                }

                Divider().overlay(Theme.stroke)
                brightnessRow(
                    selection: Binding(get: { Self.quantizedPercent(model.activeProfile?.dialBrightness) },
                                       set: { model.setDialBrightness($0) }),
                    tint: tint
                )

                Divider().overlay(Theme.stroke)
                if let ds = model.dialSettings {
                    dialSettingsSection(ds)
                } else {
                    Caption(tr("displays.dial.connectToEdit"), icon: "info.circle")
                }
            }

            Card(tr("displays.keys.title"), subtitle: tr("displays.keys.subtitle"),
                 icon: "square.grid.2x2.fill", tint: Section.buttons.tint) {
                HStack(spacing: 14) {
                    ForEach(0..<4, id: \.self) { i in
                        VStack(spacing: 10) {
                            KeyScreen(image: model.displayImages[i], label: "D\(i + 1)", size: 84,
                                      uploading: model.keyUpload?.button == i ? model.keyUpload?.progress : nil)
                            Text(model.config.buttons[i].title ?? "D\(i + 1)")
                                .font(.ui(12, .semibold)).foregroundStyle(Theme.text).lineLimit(1)
                            HStack(spacing: 6) {
                                Button(tr("displays.change")) { appearance = AppearanceTarget(target: .dkey(i)) }.buttonStyle(.compact(.primary))
                                IconButton(icon: "arrow.uturn.backward", help: tr("displays.factoryIcon")) { model.resetButtonIcon(i) }
                                    .disabled(model.keysBusy)
                            }
                        }
                        .padding(14)
                        .frame(maxWidth: .infinity)
                        .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(Theme.surfaceRaised))
                        .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(Theme.stroke))
                    }
                }
                Caption(tr("displays.imagesResized"), icon: "crop")

                Divider().overlay(Theme.stroke)
                brightnessRow(
                    selection: Binding(get: { Self.quantizedPercent(model.activeProfile?.effectiveDScreensBrightness) },
                                       set: { model.setDScreensBrightness($0) }),
                    tint: Section.buttons.tint
                )
            }
        }
        .fileImporter(isPresented: $pickingDial, allowedContentTypes: [.image]) { result in
            if case .success(let url) = result { model.uploadDialImage(url: url) }
        }
        .sheet(item: $appearance) { t in KeyAppearanceSheet(model: model, target: t.target, tab: t.tab) }
    }

    private func brightnessRow(selection: Binding<Int?>, tint: Color) -> some View {
        HStack {
            VStack(alignment: .leading, spacing: 2) {
                FieldLabel(tr("lighting.brightness"))
                Text(tr("displays.brightness.profileNote", model.activeProfile?.title ?? ""))
                    .font(.ui(11)).foregroundStyle(Theme.textTertiary)
            }
            Spacer()
            Segmented(items: Self.brightnessItems, selection: selection, tint: tint)
        }
    }

    @ViewBuilder
    private func dialSettingsSection(_ ds: DialSettings) -> some View {
        VStack(alignment: .leading, spacing: 16) {
            VStack(alignment: .leading, spacing: 10) {
                FieldLabel(tr("displays.dial.menus"))
                LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 8), count: 4), spacing: 8) {
                    ForEach(DialMenu.allCases) { m in
                        let on = ds.isEnabled(m)
                        Button {
                            model.updateDialSettings { $0.menuMask ^= m.bit }
                        } label: {
                            HStack(spacing: 6) {
                                Image(systemName: m.icon).font(.ui(11, .semibold))
                                    .foregroundStyle(on ? tint : Theme.textTertiary)
                                Text(m.title).font(.ui(11.5, .semibold)).lineLimit(1)
                                    .foregroundStyle(on ? Theme.text : Theme.textSecondary)
                                Spacer(minLength: 0)
                                Image(systemName: on ? "checkmark.circle.fill" : "circle")
                                    .font(.ui(11)).foregroundStyle(on ? tint : Theme.textTertiary.opacity(0.6))
                            }
                            .padding(.horizontal, 10)
                            .frame(height: 32)
                            .background(RoundedRectangle(cornerRadius: 8, style: .continuous)
                                .fill(on ? tint.opacity(0.12) : Theme.surfaceRaised))
                            .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous)
                                .strokeBorder(on ? tint.opacity(0.55) : Theme.stroke, lineWidth: 1))
                        }
                        .buttonStyle(.plain)
                    }
                }
            }

            HStack(alignment: .top, spacing: 24) {
                VStack(alignment: .leading, spacing: 8) {
                    FieldLabel(tr("displays.dial.menuColor"))
                    HStack(spacing: 10) {
                        ColorDot(color: ds.menuColor, size: 30) { model.editColor(.dialMenuColor) }
                        Text("#\(ds.menuColor.hex.uppercased())")
                            .font(.system(size: 12, design: .monospaced))
                            .foregroundStyle(Theme.textSecondary)
                        IconButton(icon: "arrow.uturn.backward", help: tr("displays.dial.resetColor")) {
                            model.resetDialMenuColor()
                        }
                    }
                }
                VStack(alignment: .leading, spacing: 8) {
                    FieldLabel(tr("displays.dial.doubleClick"), value: "\(ds.doubleClickSpeed)")
                    GlowSlider(
                        value: Binding(get: { Double(max(10, min(200, ds.doubleClickSpeed))) },
                                       set: { v in model.updateDialSettings(debounce: 0.3) { $0.doubleClickSpeed = Int(v) } }),
                        range: 10...200,
                        step: 5,
                        tint: tint,
                        ticks: [tr("lighting.fast"), "", tr("lighting.slow")]
                    )
                }
                .frame(maxWidth: .infinity)
            }

            HStack(alignment: .top, spacing: 24) {
                dialTimerColumn(
                    title: tr("displays.dial.screensaver"),
                    enabled: Binding(get: { ds.screensaverEnabled },
                                     set: { v in model.updateDialSettings { $0.screensaverEnabled = v } }),
                    secondsValue: ds.screensaverSeconds,
                    secondsBinding: Binding(get: { Double(max(5, min(1800, ds.screensaverSeconds))) },
                                            set: { v in model.updateDialSettings(debounce: 0.35) { $0.screensaverSeconds = Int(v) } })
                )
                dialTimerColumn(
                    title: tr("displays.dial.turnOff"),
                    enabled: Binding(get: { ds.turnOffEnabled },
                                     set: { v in model.updateDialSettings { $0.turnOffEnabled = v } }),
                    secondsValue: ds.turnOffSeconds,
                    secondsBinding: Binding(get: { Double(max(5, min(1800, ds.turnOffSeconds))) },
                                            set: { v in model.updateDialSettings(debounce: 0.35) { $0.turnOffSeconds = Int(v) } })
                )
            }
        }
    }

    private func dialTimerColumn(title: String, enabled: Binding<Bool>, secondsValue: Int, secondsBinding: Binding<Double>) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Toggle(isOn: enabled) {
                Text(title).font(.ui(12.5, .semibold)).foregroundStyle(Theme.text)
            }
            .toggleStyle(.switch)
            .tint(tint)
            VStack(alignment: .leading, spacing: 6) {
                FieldLabel(tr("displays.dial.delay"), value: Self.formatSeconds(secondsValue))
                GlowSlider(value: secondsBinding, range: 5...1800, step: 5, tint: tint)
            }
            .opacity(enabled.wrappedValue ? 1 : 0.45)
            .disabled(!enabled.wrappedValue)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

private extension DialMenu {
    var title: String {
        switch self {
        case .clock: return tr("displays.dial.menu.clock")
        case .profile: return tr("displays.dial.menu.profile")
        case .lighting: return tr("displays.dial.menu.lighting")
        case .volume: return tr("displays.dial.menu.volume")
        case .brightness: return tr("displays.dial.menu.brightness")
        case .pcInfo: return tr("displays.dial.menu.pcInfo")
        case .apm: return tr("displays.dial.menu.apm")
        case .custom: return tr("displays.dial.menu.custom")
        }
    }

    var icon: String {
        switch self {
        case .clock: return "clock.fill"
        case .profile: return "square.stack.3d.up.fill"
        case .lighting: return "light.max"
        case .volume: return "speaker.wave.2.fill"
        case .brightness: return "sun.max.fill"
        case .pcInfo: return "gauge.medium"
        case .apm: return "speedometer"
        case .custom: return "keyboard"
        }
    }
}

struct ModeTile: View {
    let title: String
    let icon: String
    let tint: Color
    let selected: Bool
    let action: () -> Void
    @State private var hovering = false

    var body: some View {
        Button(action: action) {
            VStack(spacing: 8) {
                Image(systemName: icon)
                    .font(.ui(17, .semibold))
                    .foregroundStyle(selected ? .white : tint)
                    .frame(width: 38, height: 38)
                    .background(Circle().fill(selected ? AnyShapeStyle(Theme.gradient(tint)) : AnyShapeStyle(tint.opacity(0.12))))
                Text(title).font(.ui(11.5, .semibold)).foregroundStyle(selected ? Theme.text : Theme.textSecondary)
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 12)
            .background(RoundedRectangle(cornerRadius: 11, style: .continuous)
                .fill(selected ? tint.opacity(0.10) : (hovering ? Color.white.opacity(0.06) : Theme.surfaceRaised)))
            .overlay(RoundedRectangle(cornerRadius: 11, style: .continuous)
                .strokeBorder(selected ? tint.opacity(0.8) : Theme.stroke, lineWidth: selected ? 1.5 : 1))
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
    }
}

// MARK: - Buttons

/// Which key the appearance sheet is open for, and on which tab.
struct AppearanceTarget: Identifiable {
    let target: KeyTarget
    var tab: KeyAppearanceSheet.Tab = .presets
    var id: KeyTarget { target }
}

struct ButtonsPage: View {
    @ObservedObject var model: EverestModel
    @State private var appearance: AppearanceTarget?
    private var tint: Color { Section.buttons.tint }


    var body: some View {
        VStack(spacing: 18) {
            if !model.accessibilityOK {
                AccessibilityBanner(model: model)
            }
            if !model.daemonRunning {
                DaemonStoppedBanner(model: model, note: tr("buttons.daemonStoppedNote"))
            }

            HStack(spacing: 14) {
                IconBadge(icon: "rectangle.split.2x2", tint: tint, size: 28)
                VStack(alignment: .leading, spacing: 1) {
                    Text(tr("buttons.profileKeys")).font(.ui(13, .semibold)).foregroundStyle(Theme.text)
                    Text(tr("buttons.profileKeysNote", model.activeProfile?.title ?? ""))
                        .font(.ui(11)).foregroundStyle(Theme.textSecondary)
                }
                Spacer()
                Toggle(isOn: Binding(get: { model.activeProfile?.dKeysOff == true },
                                     set: { model.setDKeysOff($0) })) {
                    Text(tr("buttons.keysOff")).font(.ui(12.5)).foregroundStyle(Theme.text)
                }
                .toggleStyle(.switch)
                .tint(tint)
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 12)
            .background(SurfaceBackground(radius: 14))

            LazyVGrid(columns: [GridItem(.flexible(), spacing: 18), GridItem(.flexible(), spacing: 18)], spacing: 18) {
                ForEach(0..<4, id: \.self) { i in
                    ButtonEditorCard(model: model, target: .dkey(i), appearance: $appearance)
                }
            }
            .opacity(model.activeProfile?.dKeysOff == true ? 0.55 : 1)

            Card(tr("buttons.flashMemory"), subtitle: tr("buttons.flashMemoryNote"),
                 icon: "memorychip", tint: tint) {
                HStack {
                    Caption(tr("buttons.accessibilityNote"),
                            icon: "hand.raised")
                    Spacer()
                    Button { model.clearFlashActions() } label: { Label(tr("buttons.clearLeftovers"), systemImage: "eraser") }
                        .buttonStyle(.secondary)
                }
            }
        }
        .sheet(item: $appearance) { t in KeyAppearanceSheet(model: model, target: t.target, tab: t.tab) }
    }
}

extension NowPlaying.Command {
    var title: String { tr("spotify.\(rawValue)") }
}

extension NowPlaying.Style {
    var title: String { tr("nowPlaying.style.\(rawValue)") }
}

extension ActionKind {
    var icon: String {
        switch self {
        case .shell: return "terminal.fill"
        case .url: return "link"
        case .app: return "app.dashed"
        case .open: return "folder.fill"
        case .keypress: return "command"
        case .hotkeySwitch: return "arrow.left.arrow.right"
        case .multi: return "list.number"
        case .mouse: return "computermouse.fill"
        case .text: return "text.cursor"
        case .profile: return "square.stack.3d.up.fill"
        case .night: return "moon.fill"
        case .spotify: return "music.note"
        case .noAction: return "nosign"
        }
    }

    var title: String {
        switch self {
        case .shell: return tr("action.shell")
        case .url: return tr("action.url")
        case .app: return tr("action.app")
        case .open: return tr("action.open")
        case .keypress: return tr("action.keypress")
        case .hotkeySwitch: return tr("action.switch")
        case .multi: return tr("action.multi")
        case .mouse: return tr("action.mouse")
        case .text: return tr("action.text")
        case .profile: return tr("action.profile")
        case .night: return tr("action.night")
        case .spotify: return tr("action.spotify")
        case .noAction: return tr("action.none")
        }
    }

    var placeholder: String {
        switch self {
        case .shell: return "open -a Terminal"
        case .url: return "https://…"
        case .open: return "~/Documents"
        case .keypress: return "cmd+shift+4 · mute · playpause"
        case .text: return tr("action.textToType")
        case .app, .profile, .night, .spotify, .hotkeySwitch, .multi, .mouse, .noAction: return ""
        }
    }
}

/// The daemon runs every key action; without it the keys do nothing.
struct DaemonStoppedBanner: View {
    @ObservedObject var model: EverestModel
    let note: String

    var body: some View {
        HStack(spacing: 14) {
            IconBadge(icon: "bolt.fill", tint: Theme.amber, size: 30)
            VStack(alignment: .leading, spacing: 2) {
                Text(tr("buttons.daemonStopped")).font(.ui(13, .semibold)).foregroundStyle(Theme.text)
                Text(note)
                    .font(.ui(11.5)).foregroundStyle(Theme.textSecondary)
            }
            Spacer()
            Button { model.toggleDaemon() } label: { Label(tr("common.start"), systemImage: "play.fill") }
                .buttonStyle(.primary(Theme.amber))
        }
        .padding(14)
        .background(SurfaceBackground(fill: Theme.amber.opacity(0.07)))
    }
}

/// Name, picture and action of one screen key: D1–D4 on the keyboard or one
/// of the DisplayPad's twelve.
struct ButtonEditorCard: View {
    @ObservedObject var model: EverestModel
    let target: KeyTarget
    @Binding var appearance: AppearanceTarget?
    private var tint: Color { target.tint }

    var body: some View {
        let button = model.button(target)
        let action = button.action
        return VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 14) {
                Button { appearance = AppearanceTarget(target: target) } label: {
                    KeyScreen(image: model.image(for: target), label: target.label, size: 64,
                              uploading: model.uploading(target), factory: !target.isPad)
                        .overlay(alignment: .bottomTrailing) {
                            Image(systemName: "photo.badge.plus")
                                .font(.ui(10, .bold)).foregroundStyle(.white)
                                .padding(4).background(Circle().fill(tint))
                                .offset(x: 4, y: 4)
                        }
                }
                .buttonStyle(.plain)
                .help(tr("buttons.pickPresetAppImage", target.label))
                VStack(alignment: .leading, spacing: 6) {
                    Text(tr("buttons.keyHeader", target.label)).font(.ui(10.5, .bold)).tracking(0.8).foregroundStyle(tint)
                    StyledField(placeholder: tr("common.name"), text: Binding(
                        get: { model.button(target).title ?? "" },
                        set: { model.setButton(target, name: $0) }))
                }
            }
            Segmented(items: ActionKind.allCases.map { .init(value: $0, title: "", icon: $0.icon, help: $0.title) },
                      selection: Binding(get: { action.type }, set: { model.setButton(target, type: $0) }),
                      tint: tint, fill: true)
            if model.button(target).live?.needsCodexBar == true, model.codexBarAccess != .noCodexBar {
                CodexBarAccessRow(model: model)
            }
            if action.type == .profile {
                profileRow(value: action.value)
            } else if action.type == .spotify {
                spotifyRow(value: action.value)
            } else if action.type == .app {
                appRow(path: action.value)
            } else if action.type == .mouse {
                mouseRow(value: action.value)
            } else if action.type == .hotkeySwitch {
                switchRow(value: action.value)
            } else if action.type == .multi {
                MultiStepsEditor(model: model, target: target, tint: tint)
            } else if action.type == .night {
                VStack(alignment: .leading, spacing: 8) {
                    Caption(tr("night.note"), icon: "moon.fill")
                    Toggle(isOn: Binding(get: { model.config.nightSleepsDisplays },
                                         set: { model.config.nightSleepsDisplays = $0; model.persist() })) {
                        Text(tr("night.displays")).font(.ui(12)).foregroundStyle(Theme.text)
                    }
                    .toggleStyle(.switch)
                    Caption(tr("night.displaysNote"), icon: "lock")
                }
            } else if action.type != .noAction {
                VStack(alignment: .leading, spacing: 6) {
                    FieldLabel(action.type.title)
                    HStack(spacing: 8) {
                        StyledField(placeholder: action.type.placeholder, text: Binding(
                            get: { model.button(target).action.value },
                            set: { model.setButton(target, value: $0) }), icon: action.type.icon, monospaced: action.type != .text)
                        if action.type == .keypress {
                            AppShortcutsMenu { item in
                                model.setButton(target, name: item.title, value: item.combo)
                            }
                        }
                    }
                }
            } else {
                Caption(tr("buttons.noAction"))
                    .frame(height: 48, alignment: .center)
            }
            HStack {
                Button { appearance = AppearanceTarget(target: target) } label: {
                    Label(tr("buttons.presetsAndIcon"), systemImage: "square.grid.3x3.fill")
                }
                .buttonStyle(.compact())
                Button { model.restoreFactory(target) } label: {
                    Label(tr(target.isPad ? "pad.clearKey" : "buttons.factoryValues"),
                          systemImage: target.isPad ? "eraser" : "arrow.uturn.backward")
                }
                .buttonStyle(.compact(.ghost))
                .disabled(!target.isPad && model.keysBusy)
                .help(tr(target.isPad ? "pad.clearKeyHelp" : "buttons.factoryValuesHelp", target.label))
                Spacer()
                Button {
                    ActionRunner.run(model.button(target).action)
                    model.report(tr("buttons.actionRan", target.label))
                } label: { Label(tr("common.test"), systemImage: "play.fill") }
                    .buttonStyle(.compact(.primary))
                    .disabled(action.type == .noAction)
            }
        }
        .padding(18)
        .background(SurfaceBackground())
    }

    /// Which profile the key switches to: the next or previous one, or a
    /// given profile.
    private func profileRow(value: String) -> some View {
        let options: [(String, String)] = [("next", tr("profileAction.next")), ("previous", tr("profileAction.previous"))]
            + model.profiles.map { ("\($0.id)", $0.title) }
        return HStack(spacing: 10) {
            Image(systemName: ActionKind.profile.icon).font(.system(size: 18)).foregroundStyle(tint)
            Picker("", selection: Binding(get: { options.contains { $0.0 == value } ? value : "next" },
                                          set: { model.setButton(target, value: $0) })) {
                ForEach(options, id: \.0) { Text($0.1).tag($0.0) }
            }
            .labelsHidden()
            .pickerStyle(.menu)
            .frame(maxWidth: 260)
            Spacer()
        }
        .padding(.horizontal, 10)
        .frame(height: 48)
        .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(Theme.surfaceSunken))
        .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous).strokeBorder(Theme.stroke))
    }

    /// Which mouse button or wheel notch the key sends.
    private func mouseRow(value: String) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 10) {
                Image(systemName: ActionKind.mouse.icon).font(.system(size: 18)).foregroundStyle(tint)
                Picker("", selection: Binding(get: { MouseAction(rawValue: value) ?? .left },
                                              set: { model.setButton(target, value: $0.rawValue) })) {
                    ForEach(MouseAction.allCases, id: \.self) { Text($0.title).tag($0) }
                }
                .labelsHidden()
                .pickerStyle(.menu)
                .frame(maxWidth: 260)
                Spacer()
            }
            .padding(.horizontal, 10)
            .frame(height: 48)
            .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(Theme.surfaceSunken))
            .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous).strokeBorder(Theme.stroke))
            Caption(tr("mouse.note"), icon: "info.circle")
        }
    }

    /// Hotkey Switch: the two combos sent in turn.
    private func switchRow(value: String) -> some View {
        let combos = HotkeySwitch.combos(value)
        return VStack(alignment: .leading, spacing: 8) {
            ForEach([0, 1], id: \.self) { i in
                HStack(spacing: 8) {
                    FieldLabel(tr(i == 0 ? "switch.first" : "switch.second"))
                        .frame(width: 96, alignment: .leading)
                    StyledField(placeholder: ActionKind.keypress.placeholder, text: Binding(
                        get: { i == 0 ? HotkeySwitch.combos(model.button(target).action.value).0
                            : HotkeySwitch.combos(model.button(target).action.value).1 },
                        set: { new in
                            let c = HotkeySwitch.combos(model.button(target).action.value)
                            model.setButton(target, value: i == 0 ? HotkeySwitch.value(new, c.1) : HotkeySwitch.value(c.0, new))
                        }), icon: ActionKind.keypress.icon, monospaced: true)
                    AppShortcutsMenu { item in
                        model.setButton(target, value: i == 0 ? HotkeySwitch.value(item.combo, combos.1)
                                        : HotkeySwitch.value(combos.0, item.combo))
                    }
                }
            }
            Caption(tr("switch.note"), icon: "arrow.left.arrow.right")
        }
    }

    /// Which Spotify command the key runs; "play" takes a link or URI.
    private func spotifyRow(value: String) -> some View {
        let parsed = NowPlaying.command(value)
        let command = parsed?.0 ?? value.split(separator: ":").first.flatMap { NowPlaying.Command(rawValue: String($0)) } ?? .playpause
        return VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 10) {
                Image(systemName: ActionKind.spotify.icon).font(.system(size: 18)).foregroundStyle(tint)
                Picker("", selection: Binding(get: { command }, set: { c in
                    model.setButton(target, value: c == .play ? "play:"
                                    : c.takesNumber ? "\(c.rawValue):\(c.defaultNumber)" : c.rawValue)
                })) {
                    ForEach(NowPlaying.Command.allCases, id: \.self) { Text($0.title).tag($0) }
                }
                .labelsHidden()
                .pickerStyle(.menu)
                .frame(maxWidth: 260)
                Spacer()
            }
            .padding(.horizontal, 10)
            .frame(height: 48)
            .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(Theme.surfaceSunken))
            .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous).strokeBorder(Theme.stroke))
            if command == .play {
                StyledField(placeholder: tr("spotify.uriPlaceholder"), text: Binding(
                    get: { String(model.button(target).action.value.dropFirst(5)) },
                    set: { model.setButton(target, value: "play:" + $0) }), icon: "link", monospaced: true)
                if !value.dropFirst(5).isEmpty, parsed == nil {
                    Caption(tr("spotify.badUri"), icon: "exclamationmark.triangle.fill")
                        .foregroundStyle(Theme.danger)
                }
            }
            if command.takesNumber {
                HStack(spacing: 10) {
                    FieldLabel(tr(command == .volumeSet ? "spotify.volumeLevel" : "spotify.volumeStep"))
                    StyledField(placeholder: "\(command.defaultNumber)", text: Binding(
                        get: { String(model.button(target).action.value.split(separator: ":", maxSplits: 1).last ?? "") },
                        set: { model.setButton(target, value: "\(command.rawValue):\($0)") }), icon: "speaker.wave.2", monospaced: true)
                        .frame(maxWidth: 140)
                    Spacer()
                }
                if parsed == nil {
                    Caption(tr("spotify.badVolume"), icon: "exclamationmark.triangle.fill")
                        .foregroundStyle(Theme.danger)
                }
            }
            Caption(tr("spotify.note"), icon: "info.circle")
        }
    }

    private func appRow(path: String) -> some View {
        let exists = !path.isEmpty && FileManager.default.fileExists(atPath: path)
        return HStack(spacing: 10) {
            if exists {
                Image(nsImage: AppIcons.icon(forFile: path)).resizable().frame(width: 30, height: 30)
                VStack(alignment: .leading, spacing: 1) {
                    Text(FileManager.default.displayName(atPath: path).replacingOccurrences(of: ".app", with: ""))
                        .font(.ui(12.5, .semibold)).foregroundStyle(Theme.text)
                    Text(tr("buttons.appHint")).font(.ui(10.5)).foregroundStyle(Theme.textTertiary)
                }
            } else {
                Image(systemName: "app.dashed").font(.system(size: 22)).foregroundStyle(Theme.textTertiary)
                Text(tr("buttons.noApp")).font(.ui(12.5)).foregroundStyle(Theme.textSecondary)
            }
            Spacer()
            Button(tr("common.choose")) { appearance = AppearanceTarget(target: target, tab: .apps) }
                .buttonStyle(.compact())
        }
        .padding(.horizontal, 10)
        .frame(height: 48)
        .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(Theme.surfaceSunken))
        .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous).strokeBorder(Theme.stroke))
    }
}

// MARK: - Layout

struct KeyboardLayoutPage: View {
    @ObservedObject var model: EverestModel
    @State private var currentLayout = "…"
    @State private var installed: [Layout.InputSource] = []
    private var tint: Color { Section.keyboard.tint }
    private var kbLayout: KeyboardLayout { model.layout }

    /// The macOS input source that matches the keycaps, if installed.
    private var suggestion: Layout.InputSource? {
        for want in kbLayout.macInputSources {
            if let s = installed.first(where: { $0.id == want || $0.id == "com.apple.keylayout.\(want)" }) { return s }
        }
        return nil
    }

    var body: some View {
        VStack(spacing: 18) {
            Card(tr("keyboard.title"), subtitle: tr("keyboard.titleNote"),
                 icon: "keyboard", tint: tint) {
                HStack(spacing: 14) {
                    VStack(alignment: .leading, spacing: 3) {
                        Text(model.config.layoutOverride == nil ? tr("keyboard.detected") : tr("keyboard.chosen"))
                            .font(.ui(10, .bold)).tracking(0.8).foregroundStyle(Theme.textTertiary)
                        Text(kbLayout.title).font(.ui(17, .semibold)).foregroundStyle(Theme.text)
                        Text(kbLayout.family == .iso
                             ? tr("keyboard.isoShape")
                             : tr("keyboard.ansiShape"))
                            .font(.ui(11.5)).foregroundStyle(Theme.textSecondary)
                    }
                    Spacer()
                    Picker("", selection: Binding(
                        get: { model.config.layoutOverride?.rawValue ?? "auto" },
                        set: { model.setLayoutOverride($0 == "auto" ? nil : KeyboardLayout(rawValue: $0)) })) {
                        Text(tr("keyboard.automatic")).tag("auto")
                        Divider()
                        ForEach(KeyboardLayout.allCases) { l in Text(l.title).tag(l.rawValue) }
                    }
                    .labelsHidden()
                    .frame(width: 210)
                }
                .padding(14)
                .background(RoundedRectangle(cornerRadius: 11, style: .continuous).fill(Theme.surfaceRaised))
                if let d = model.detectedLayout, let o = model.config.layoutOverride, d != o {
                    Caption(tr("keyboard.reportsLayout", d.title),
                            icon: "info.circle")
                }
                if kbLayout != .uk {
                    Caption(kbLayout == .us
                            ? tr("keyboard.verifiedNote1")
                            : tr("keyboard.verifiedNote2"),
                            icon: "checkmark.seal")
                }
            }

            Card(tr("keyboard.macLayout"), subtitle: tr("keyboard.macLayoutNote"),
                 icon: "globe", tint: tint) {
                HStack(spacing: 12) {
                    VStack(alignment: .leading, spacing: 3) {
                        Text(tr("keyboard.activeBadge")).font(.ui(10, .bold)).tracking(0.8).foregroundStyle(Theme.textTertiary)
                        Text(currentLayout).font(.ui(17, .semibold)).foregroundStyle(Theme.text)
                    }
                    Spacer()
                    IconButton(icon: "arrow.clockwise", help: tr("common.refresh")) { refresh() }
                    if let s = suggestion {
                        Button {
                            Layout.selectInputSource(named: s.id)
                            refresh()
                            model.report(tr("keyboard.switchedTo", s.name))
                        } label: { Label(tr("keyboard.use", s.name), systemImage: "checkmark") }
                            .buttonStyle(.primary(tint))
                    }
                }
                .padding(14)
                .background(RoundedRectangle(cornerRadius: 11, style: .continuous).fill(Theme.surfaceRaised))
                if suggestion == nil {
                    Caption(tr("keyboard.noMacLayout", kbLayout.title),
                            icon: "exclamationmark.triangle")
                }
                if kbLayout == .uk {
                    HStack(spacing: 22) {
                        legend(tr("keyboard.legend.quote"), tr("keyboard.asPrinted"))
                        legend(tr("keyboard.legend.at"), tr("keyboard.legend.rightOfSemicolon"))
                        legend(tr("keyboard.legend.backslash"), tr("keyboard.isoKeyLabel"))
                    }
                }
            }

            Card(tr("keyboard.hardware.title"), subtitle: tr("keyboard.hardware.subtitle"),
                 icon: "slider.horizontal.3", tint: tint) {
                if !model.connected || (model.indicatorLedsOn == nil && model.gameModeOptions == nil) {
                    Caption(tr("displays.dial.connectToEdit"), icon: "info.circle")
                } else {
                    VStack(alignment: .leading, spacing: 14) {
                        HStack(alignment: .center, spacing: 12) {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(tr("keyboard.syncAcrossProfiles"))
                                    .font(.ui(12.5, .semibold)).foregroundStyle(Theme.text)
                                Text(tr("keyboard.syncAcrossProfilesNote"))
                                    .font(.ui(11)).foregroundStyle(Theme.textSecondary)
                            }
                            Spacer()
                            Toggle("", isOn: $model.syncBoardAcrossProfiles)
                                .labelsHidden()
                                .toggleStyle(.switch)
                                .tint(tint)
                        }

                        Divider().overlay(Theme.stroke)

                        VStack(alignment: .leading, spacing: 6) {
                            Toggle(isOn: Binding(get: { model.indicatorLedsOn == true },
                                                 set: { model.setIndicatorLeds($0) })) {
                                Text(tr("keyboard.indicatorLeds"))
                                    .font(.ui(12.5, .semibold)).foregroundStyle(Theme.text)
                            }
                            .toggleStyle(.switch)
                            .tint(tint)
                            Caption(tr("keyboard.indicatorLedsNote"), icon: "lightbulb")
                        }

                        Divider().overlay(Theme.stroke)

                        VStack(alignment: .leading, spacing: 10) {
                            HStack {
                                FieldLabel(tr("keyboard.gameMode.title"))
                                Spacer()
                                Toggle(isOn: Binding(get: { model.gameModeActive == true },
                                                     set: { model.setGameModeActive($0) })) {
                                    Text(tr("keyboard.gameMode.active"))
                                        .font(.ui(12)).foregroundStyle(Theme.text)
                                }
                                .toggleStyle(.switch)
                                .tint(tint)
                            }
                            LazyVGrid(columns: [GridItem(.flexible(), spacing: 12), GridItem(.flexible(), spacing: 12)], spacing: 8) {
                                gameModeOptionToggle(tr("keyboard.gameMode.shiftTab"), .shiftTab)
                                gameModeOptionToggle(tr("keyboard.gameMode.altF4"), .altF4)
                                gameModeOptionToggle(tr("keyboard.gameMode.winKey"), .winKey)
                                gameModeOptionToggle(tr("keyboard.gameMode.altTab"), .altTab)
                            }
                            Caption(tr("keyboard.hudLegend"), icon: "info.circle")
                        }
                    }
                }
            }

            if kbLayout.family == .iso {
                Card(tr("keyboard.isoMuteTitle"), subtitle: tr("keyboard.isoMuteNote"),
                     icon: "wrench.and.screwdriver.fill", tint: Theme.orange) {
                    HStack(spacing: 10) {
                        Button {
                            Layout.runHidutil(mapping: [["HIDKeyboardModifierMappingSrc": 0x700000064,
                                                        "HIDKeyboardModifierMappingDst": 0x700000031]])
                            model.report(tr("keyboard.remapApplied"))
                        } label: { Label(tr("keyboard.remapIso"), systemImage: "arrow.left.arrow.right") }
                            .buttonStyle(.primary(Theme.orange))
                        Button {
                            Layout.runHidutil(mapping: [])
                            model.report(tr("keyboard.remapsCleared"))
                        } label: { Label(tr("keyboard.clearRemaps"), systemImage: "trash") }
                            .buttonStyle(.danger)
                        Spacer()
                    }
                    Caption(tr("keyboard.hidutilNote"),
                            icon: "terminal")
                }
            }
        }
        .onAppear { refresh() }
    }

    private func legend(_ title: String, _ sub: String) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(title).font(.ui(12.5, .semibold)).foregroundStyle(Theme.text)
            Text(sub).font(.ui(11)).foregroundStyle(Theme.textTertiary)
        }
    }

    private func gameModeOptionToggle(_ label: String, _ option: GameModeOptions) -> some View {
        let on = model.gameModeOptions?.contains(option) == true
        return Toggle(isOn: Binding(get: { on },
                                    set: { model.setGameModeOption(option, enabled: $0) })) {
            Text(label).font(.ui(12)).foregroundStyle(Theme.text)
        }
        .toggleStyle(.switch)
        .tint(tint)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func refresh() {
        currentLayout = (Layout.currentLayoutID() ?? tr("keyboard.unknown")).replacingOccurrences(of: "com.apple.keylayout.", with: "")
        installed = Layout.inputSources()
    }
}

// MARK: - System

struct SystemPage: View {
    @ObservedObject var model: EverestModel
    private var tint: Color { Section.system.tint }

    @State private var showTroubleshooting = false

    private var inApplications: Bool { Bundle.main.bundlePath.hasPrefix("/Applications/") }

    var body: some View {
        VStack(spacing: 18) {
            if !model.accessibilityOK {
                AccessibilityBanner(model: model)
            }
            Card(tr("settings.language.title"), subtitle: tr("settings.language.note"),
                 icon: "globe", tint: Theme.sky) {
                HStack {
                    LanguagePicker(model: model).frame(width: 240)
                    Spacer()
                }
            }

            MRRCalendarCard(model: model)

            if model.updates.isEnabled {
                UpdatesCard(updates: model.updates)
            }

            Card(tr("action.app"), subtitle: tr("system.background"),
                 icon: "menubar.rectangle", tint: Theme.violet) {
                VStack(alignment: .leading, spacing: 14) {
                    settingRow(tr("system.launchAtLogin"),
                               tr("system.launchAtLoginNote"),
                               Binding(get: { model.launchAtLogin }, set: { model.setLaunchAtLogin($0) }))
                    if let note = model.loginItemNote {
                        Caption(note, icon: "exclamationmark.triangle")
                    } else if !inApplications {
                        Caption(tr("system.launchedFrom", Bundle.main.bundlePath),
                                icon: "info.circle")
                    }
                    Divider().overlay(Theme.stroke)
                    settingRow(tr("system.hideDockIcon"),
                               tr("system.hideDockIconNote"),
                               Binding(get: { model.config.hideDockIcon },
                                       set: { model.setHideDockIcon($0) }))
                    Divider().overlay(Theme.stroke)
                    settingRow(tr("system.keepRunning"),
                               tr("system.keepRunningNote"),
                               Binding(get: { model.config.keepRunning },
                                       set: { model.config.keepRunning = $0; model.persist() }))
                    Divider().overlay(Theme.stroke)
                    settingRow(tr("system.autoDaemon"),
                               tr("system.autoDaemonNote"),
                               Binding(get: { model.config.daemonEnabled },
                                       set: { _ in model.toggleDaemon() }))
                }
            }

            HStack(alignment: .top, spacing: 18) {
                Card(tr("system.daemonTitle"), subtitle: tr("system.daemonSubtitle"),
                     icon: "bolt.fill", tint: Section.buttons.tint) {
                    HStack(spacing: 10) {
                        StatusDot(on: model.daemonActive, color: Theme.indigo)
                        Text(model.daemonActive ? tr("system.listening") : tr("system.stoppedState"))
                            .font(.ui(14, .semibold)).foregroundStyle(Theme.text)
                        Spacer()
                        Button { model.toggleDaemon() } label: {
                            Label(model.daemonRunning ? tr("common.stop") : tr("common.start"),
                                  systemImage: model.daemonRunning ? "stop.fill" : "play.fill")
                        }
                        .buttonStyle(model.daemonRunning ? .secondary : .primary(Theme.indigo))
                    }
                }
                Card(tr("system.monitoring"), subtitle: tr("system.monitoringNote"),
                     icon: "chart.xyaxis.line", tint: Theme.emerald) {
                    Toggle(isOn: Binding(get: { model.config.monitorMode },
                                         set: { model.config.monitorMode = $0; model.persist() })) {
                        Text(tr("system.sendMetrics"))
                            .font(.ui(12.5)).foregroundStyle(Theme.text)
                    }
                    .toggleStyle(.switch)
                    .tint(Theme.emerald)
                    Caption(tr("system.metricsEvery"))
                }
            }
            .fixedSize(horizontal: false, vertical: true)

            Card(tr("system.keyboardCard"), subtitle: tr("system.keyboardCardNote"), icon: "keyboard", tint: tint) {
                HStack(spacing: 12) {
                    stat(tr("system.modules"), model.attached)
                    stat(tr("device.firmware"), model.firmware)
                    stat(tr("device.dial"), DisplaysPage.modeTitle(model.dialMode))
                    stat(tr("system.lightProfile"), model.source == .firmware ? model.firmwareLighting.effect.title : "Custom (Mac)")
                }
                HStack(spacing: 10) {
                    Button { model.refreshDevice() } label: { Label(tr("common.refresh"), systemImage: "arrow.clockwise") }
                        .buttonStyle(.secondary)
                    Spacer()
                }
            }

            Card(tint: Theme.amber) {
                DisclosureGroup(isExpanded: $showTroubleshooting) {
                    VStack(alignment: .leading, spacing: 12) {
                        Caption(tr("system.unlockNote"), icon: "info.circle")
                        Button { model.recover() } label: {
                            Label(tr("system.unlock"), systemImage: "arrow.counterclockwise")
                        }
                        .buttonStyle(.secondary)
                        // Usable when the keyboard stopped answering (the one
                        // case it is for); only a real other firmware or an
                        // upload in progress keeps it off.
                        .disabled(!model.connected || model.keyUpload != nil || {
                            if case .unsupported = model.firmwareBlock { return true }
                            return false
                        }())
                    }
                    .padding(.top, 10)
                } label: {
                    Label(tr("system.troubleshooting"), systemImage: "lifepreserver")
                }
                .font(.ui(13, .medium))
                .tint(Theme.textSecondary)
            }
        }
    }

    private func settingRow(_ title: String, _ detail: String, _ binding: Binding<Bool>) -> some View {
        HStack(alignment: .center, spacing: 14) {
            VStack(alignment: .leading, spacing: 3) {
                Text(title).font(.ui(13, .medium)).foregroundStyle(Theme.text)
                Text(detail).font(.ui(11.5)).foregroundStyle(Theme.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 12)
            Toggle("", isOn: binding).toggleStyle(.switch).labelsHidden().tint(Theme.violet)
        }
    }

    private func stat(_ title: String, _ value: String) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title.uppercased()).font(.ui(9.5, .bold)).tracking(0.8).foregroundStyle(Theme.textTertiary)
            Text(value).font(.ui(13, .semibold)).foregroundStyle(Theme.text).lineLimit(1)
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(Theme.surfaceRaised))
        .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).strokeBorder(Theme.stroke))
    }
}

/// Numbered steps of a fix, from the keys `<key>1` … `<key><count>`.
struct NumberedSteps: View {
    let key: String
    let count: Int
    let tint: Color

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            ForEach(1...count, id: \.self) { n in
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Text("\(n)").font(.ui(11, .bold)).foregroundStyle(tint)
                        .frame(width: 18, height: 18)
                        .background(Circle().fill(tint.opacity(0.14)))
                    Text(tr("\(key)\(n)"))
                        .font(.ui(11.5)).foregroundStyle(Theme.text)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
    }
}

/// Shown when macOS has not (or no longer) granted Accessibility to Everest:
/// shortcut and typed-text actions are then dropped without any error. The
/// menu-bar icon shows a dot meanwhile, and its first item leads here. It
/// walks through the fix, including the stale entry a new build leaves
/// ticked; once granted, the app restarts the listener and this goes away.
struct AccessibilityBanner: View {
    @ObservedObject var model: EverestModel

    var body: some View {
        HStack(alignment: .top, spacing: 14) {
            IconBadge(icon: "hand.raised.fill", tint: Theme.rose, size: 30)
            VStack(alignment: .leading, spacing: 8) {
                VStack(alignment: .leading, spacing: 4) {
                    Text(tr("system.noAccessibility")).font(.ui(13, .semibold)).foregroundStyle(Theme.text)
                    Text(tr("system.noAccessibilityNote"))
                        .font(.ui(11.5)).foregroundStyle(Theme.textSecondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Text(tr("system.repairNote"))
                    .font(.ui(11.5, .medium)).foregroundStyle(Theme.text)
                    .fixedSize(horizontal: false, vertical: true)
                NumberedSteps(key: "system.accessStep", count: 4, tint: Theme.rose)
            }
            Spacer(minLength: 8)
            VStack(alignment: .trailing, spacing: 6) {
                Button { model.repairAccessibility() } label: { Label(tr("system.repair"), systemImage: "wrench.and.screwdriver") }
                    .buttonStyle(.primary(Theme.rose))
                Button { model.openAccessibilitySettings() } label: { Label(tr("system.openSettings"), systemImage: "gearshape") }
                    .buttonStyle(.compact())
                Button { NSWorkspace.shared.activateFileViewerSelecting([Bundle.main.bundleURL]) } label: {
                    Label(tr("system.revealApp"), systemImage: "folder")
                }
                .buttonStyle(.compact())
            }
        }
        .padding(14)
        .background(SurfaceBackground(fill: Theme.rose.opacity(0.07)))
    }
}

/// MRRCalendar connection, in two states: not connected (paste a personal
/// access token, Connect checks it before keeping it) and connected (the
/// numbers it reads, and Disconnect).
/// System › Updates. Only in release builds (see UpdateController).
struct UpdatesCard: View {
    @ObservedObject var updates: UpdateController

    private var status: String {
        switch updates.phase {
        case .ready(let version): return tr("updates.restart", version)
        case .available(let version): return tr("updates.available", version)
        case .idle:
            guard let last = updates.lastCheck else { return tr("updates.never") }
            return tr("updates.lastCheck", last.formatted(date: .abbreviated, time: .shortened))
        }
    }

    var body: some View {
        Card(tr("updates.title"), subtitle: tr("updates.subtitle"),
             icon: "arrow.down.circle", tint: Theme.indigo) {
            VStack(alignment: .leading, spacing: 14) {
                HStack(spacing: 10) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(tr("updates.current", AppVersion.display))
                            .font(.ui(13, .semibold).monospacedDigit()).foregroundStyle(Theme.text)
                        Text(status).font(.ui(12)).foregroundStyle(Theme.textSecondary)
                    }
                    Spacer()
                    Button { updates.performPrimaryAction() } label: {
                        Text(updates.phase == .idle ? tr("updates.check") : status)
                    }
                    .buttonStyle(.primary(Theme.indigo))
                    .disabled(updates.phase == .idle && !updates.canCheck)
                }
                Divider().overlay(Theme.stroke)
                updateToggle(tr("updates.autoCheck"), tr("updates.autoCheckNote"),
                             Binding(get: { updates.automaticChecks }, set: { updates.setAutomaticChecks($0) }))
                Divider().overlay(Theme.stroke)
                updateToggle(tr("updates.autoInstall"), tr("updates.autoInstallNote"),
                             Binding(get: { updates.automaticInstall }, set: { updates.setAutomaticInstall($0) }))
                    .disabled(!updates.automaticChecks)
            }
        }
    }

    private func updateToggle(_ title: String, _ note: String, _ value: Binding<Bool>) -> some View {
        HStack(alignment: .center, spacing: 14) {
            VStack(alignment: .leading, spacing: 3) {
                Text(title).font(.ui(13, .medium)).foregroundStyle(Theme.text)
                Text(note).font(.ui(11.5)).foregroundStyle(Theme.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 12)
            Toggle("", isOn: value).toggleStyle(.switch).labelsHidden().tint(Theme.indigo)
        }
    }
}

struct MRRCalendarCard: View {
    @ObservedObject var model: EverestModel
    @State private var token = ""
    @State private var connected = MRRCalendar.isConfigured
    @State private var metrics = MRRCalendar.latest()
    @State private var connecting = false
    @State private var error: String?

    var body: some View {
        Card("MRRCalendar", subtitle: tr("mrr.subtitle"), icon: "chart.line.uptrend.xyaxis", tint: Theme.emerald,
             trailing: { if connected { Pill(text: tr("mrr.connected"), icon: "checkmark.circle.fill", tint: Theme.success) } }) {
            if connected { connectedView } else { connectView }
        }
    }

    private var connectedView: some View {
        HStack(spacing: 12) {
            if let m = metrics {
                HStack(spacing: 8) {
                    Pill(text: "MRR \(MRRCalendar.compactMoney(m.mrr, currency: m.currency))", icon: "chart.line.uptrend.xyaxis", tint: Theme.textSecondary)
                    Pill(text: "\(tr("live.revenueToday")) \(MRRCalendar.compactMoney(m.revenue.today, currency: m.currency))", icon: "banknote", tint: Theme.textSecondary)
                    if m.commits.available {
                        Pill(text: "\(tr("live.commitsToday")) \(m.commits.today)", icon: "arrow.triangle.branch", tint: Theme.textSecondary)
                    }
                }
            } else {
                Caption(tr("mrr.loading"), icon: "hourglass")
            }
            Spacer()
            Button(tr("mrr.disconnect")) {
                MRRCalendar.setToken(nil)
                connected = false
                metrics = nil
                error = nil
            }
            .buttonStyle(.compact(.ghost))
        }
        .task {
            if metrics == nil, case .success(let m) = await MRRCalendar.refresh() { metrics = m }
        }
    }

    private var connectView: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 10) {
                SecureField("mrrc_…", text: $token)
                    .textFieldStyle(.roundedBorder)
                    .frame(maxWidth: 360)
                    .onSubmit { connect() }
                Button(tr("mrr.connect")) { connect() }
                    .buttonStyle(.compact(.primary))
                    .disabled(connecting || token.trimmingCharacters(in: .whitespaces).isEmpty)
                if connecting { ProgressView().controlSize(.small) }
            }
            if let error {
                Caption(error, icon: "exclamationmark.triangle.fill").foregroundStyle(Theme.amber)
            }
            Caption(tr("mrr.note"), icon: "key")
            Link(tr("mrr.guide"), destination: AppVersion.mrrCalendarGuideURL)
                .font(.ui(12, .medium))
                .tint(Theme.emerald)
        }
    }

    /// Keep the token only if MRRCalendar accepts it.
    private func connect() {
        let value = token.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !value.isEmpty else { return }
        connecting = true
        error = nil
        MRRCalendar.setToken(value)
        Task {
            let result = await MRRCalendar.refresh()
            await MainActor.run {
                connecting = false
                switch result {
                case .success(let m):
                    token = ""
                    metrics = m
                    connected = true
                case .failure(let failure):
                    MRRCalendar.setToken(nil)
                    if case .unauthorized = failure {
                        error = tr("mrr.unauthorized")
                    } else {
                        error = tr("mrr.failed", "\(failure)")
                    }
                }
            }
        }
    }
}

/// Base Camp's Zoom, Adobe and DaVinci Resolve shortcuts (`AppShortcuts`),
/// one menu per app.
struct AppShortcutsMenu: View {
    let pick: (AppShortcuts.Item) -> Void

    var body: some View {
        Menu {
            ForEach(AppShortcuts.apps) { app in
                Menu(app.name) {
                    ForEach(app.sections) { section in
                        if let title = section.title {
                            SwiftUI.Section(title) { items(section) }
                        } else {
                            items(section)
                        }
                    }
                }
            }
        } label: {
            Image(systemName: "square.grid.2x2")
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .fixedSize()
        .help(tr("shortcuts.note"))
    }

    private func items(_ section: AppShortcuts.Section) -> some View {
        ForEach(section.items) { item in
            Button("\(item.title)    \(item.combo)") { pick(item) }
        }
    }
}

/// The steps of a Multi Action key, in order: actions and pauses.
struct MultiStepsEditor: View {
    @ObservedObject var model: EverestModel
    let target: KeyTarget
    let tint: Color

    private var steps: [MultiStep] { MultiStep.steps(model.button(target).action.value) }

    private func save(_ steps: [MultiStep]) { model.setButton(target, value: MultiStep.value(steps)) }

    private func edit(_ i: Int, _ change: (inout MultiStep) -> Void) {
        var all = steps
        guard all.indices.contains(i) else { return }
        change(&all[i])
        save(all)
    }

    /// Every action a step can run, and the pause.
    private static let kinds: [String] = ActionKind.allCases.filter { $0 != .multi && $0 != .noAction }.map(\.rawValue)
        + [MultiStep.delay]

    private static func title(_ kind: String) -> String {
        kind == MultiStep.delay ? tr("multi.delay") : ActionKind(rawValue: kind)?.title ?? kind
    }

    private static func icon(_ kind: String) -> String {
        kind == MultiStep.delay ? "hourglass" : ActionKind(rawValue: kind)?.icon ?? "questionmark"
    }

    /// What a new step of that kind starts with.
    private static func start(_ kind: String) -> String {
        if kind == MultiStep.delay { return "500" }
        return ActionKind(rawValue: kind).flatMap(ActionKind.startValue) ?? ""
    }

    var body: some View {
        let steps = steps
        VStack(alignment: .leading, spacing: 8) {
            if steps.isEmpty {
                Caption(tr("multi.empty"))
            }
            ForEach(Array(steps.enumerated()), id: \.offset) { i, step in
                HStack(spacing: 8) {
                    Text("\(i + 1)").font(.ui(11, .bold)).foregroundStyle(tint).frame(width: 16)
                    Picker("", selection: Binding(get: { step.type }, set: { k in
                        edit(i) { $0.type = k; $0.value = Self.start(k) }
                    })) {
                        ForEach(Self.kinds, id: \.self) { k in
                            Label(Self.title(k), systemImage: Self.icon(k)).tag(k)
                        }
                    }
                    .labelsHidden()
                    .pickerStyle(.menu)
                    .frame(width: 150)
                    value(i, step)
                    IconButton(icon: "minus.circle", help: tr("multi.remove")) {
                        var all = self.steps
                        if all.indices.contains(i) { all.remove(at: i) }
                        save(all)
                    }
                }
            }
            HStack {
                Button {
                    save(self.steps + [MultiStep(type: ActionKind.keypress.rawValue, value: "")])
                } label: { Label(tr("multi.add"), systemImage: "plus") }
                    .buttonStyle(.compact())
                Spacer()
            }
            Caption(tr("multi.note"), icon: "list.number")
        }
    }

    @ViewBuilder
    private func value(_ i: Int, _ step: MultiStep) -> some View {
        let text = Binding(get: { self.steps.indices.contains(i) ? self.steps[i].value : "" },
                           set: { v in edit(i) { $0.value = v } })
        if step.type == MultiStep.delay {
            HStack(spacing: 6) {
                StyledField(placeholder: "500", text: text, icon: "hourglass", monospaced: true)
                Text(tr("multi.ms")).font(.ui(11)).foregroundStyle(Theme.textSecondary)
            }
        } else if step.type == ActionKind.mouse.rawValue {
            Picker("", selection: Binding(get: { MouseAction(rawValue: step.value) ?? .left },
                                          set: { m in edit(i) { $0.value = m.rawValue } })) {
                ForEach(MouseAction.allCases, id: \.self) { Text($0.title).tag($0) }
            }
            .labelsHidden()
            .pickerStyle(.menu)
        } else if step.type == ActionKind.night.rawValue {
            Spacer()
        } else {
            let kind = ActionKind(rawValue: step.type)
            StyledField(placeholder: kind?.placeholder ?? "", text: text, icon: kind?.icon ?? "questionmark",
                        monospaced: kind != .text)
            if kind == .keypress {
                AppShortcutsMenu { item in edit(i) { $0.value = item.combo } }
            }
        }
    }
}
