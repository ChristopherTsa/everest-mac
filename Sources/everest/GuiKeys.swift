import AppKit
import SwiftUI

/// A screen key the app can edit: D1–D4 on the keyboard.
enum KeyTarget: Hashable {
    case dkey(Int)

    var index: Int {
        switch self {
        case .dkey(let i): return i
        }
    }

    var label: String { "D\(index + 1)" }
    var tint: Color { Section.buttons.tint }
}

/// Key pictures, decoded once per file version rather than on every redraw
/// (the keyboard preview redraws up to 30 times a second).
enum ImageFileCache {
    private static let cache = NSCache<NSString, NSImage>()

    static func image(_ path: String) -> NSImage? {
        let date = (try? FileManager.default.attributesOfItem(atPath: path))?[.modificationDate] as? Date
        let key = "\(path)|\(date?.timeIntervalSince1970 ?? 0)" as NSString
        if let hit = cache.object(forKey: key) { return hit }
        guard let img = NSImage(contentsOfFile: path) else { return nil }
        cache.setObject(img, forKey: key)
        return img
    }
}

extension EverestModel {
    func button(_ t: KeyTarget) -> ButtonConfig {
        config.buttons[t.index]
    }

    func setButton(_ t: KeyTarget, name: String? = nil, type: ActionKind? = nil, value: String? = nil) {
        // A new kind starts with a value of its own rather than keep, say,
        // an app path (`ActionKind.startValue`).
        let value = value ?? type.flatMap(ActionKind.startValue)
        setButton(t.index, name: name, type: type, value: value)
    }

    func image(for t: KeyTarget) -> NSImage? {
        displayImages[t.index]
    }

    /// 0…1 while a picture is being sent to this key.
    func uploading(_ t: KeyTarget) -> Double? {
        keyUpload?.button == t.index ? keyUpload?.progress : nil
    }

    func setIcon(_ t: KeyTarget, url: URL) {
        uploadIcon(button: t.index, url: url)
    }

    func applyPreset(_ preset: ButtonPreset, to t: KeyTarget, withAction: Bool) {
        applyPreset(preset, to: t.index, withAction: withAction)
    }

    func assignApp(_ app: URL, to t: KeyTarget) {
        assignApp(app, to: t.index)
    }

    /// D1–D4: factory picture and action.
    func restoreFactory(_ t: KeyTarget) {
        restoreFactory(t.index)
    }

    func resetButtonIcon(_ t: KeyTarget) {
        resetButtonIcon(t.index)
    }
}

extension ActionKind {
    /// What a key switched to this kind starts with; nil keeps the value.
    static func startValue(_ kind: ActionKind) -> String? {
        switch kind {
        case .profile: return "next"
        case .spotify: return NowPlaying.Command.playpause.rawValue
        case .mouse: return MouseAction.left.rawValue
        case .hotkeySwitch: return HotkeySwitch.value("", "")
        case .multi: return MultiStep.value([])
        default: return nil
        }
    }
}
