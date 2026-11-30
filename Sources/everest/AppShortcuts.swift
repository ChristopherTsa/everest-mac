import Foundation

/// Base Camp's ready-made shortcuts for Zoom, Adobe and DaVinci Resolve
/// (`EverestDataHelper`), in their Mac form: ⌘ for Ctrl, ⌥ for Alt, and
/// Zoom's own Mac keys. Picking one fills a key-combo action.
enum AppShortcuts {
    struct Item: Identifiable {
        let key: String
        let combo: String
        var id: String { key }
        var title: String { tr("shortcut.\(key)") }
    }

    struct Section: Identifiable {
        /// Nil for an app with one list.
        let key: String?
        let items: [Item]
        var id: String { key ?? items.first?.key ?? "" }
        var title: String? { key.map { tr("shortcut.section.\($0)") } }
    }

    struct App: Identifiable {
        /// The product name, not translated.
        let name: String
        let sections: [Section]
        var id: String { name }
    }

    static let apps: [App] = [
        App(name: "Zoom", sections: [
            Section(key: nil, items: [
                Item(key: "zoom.view", combo: "cmd+shift+w"),
                Item(key: "zoom.video", combo: "cmd+shift+v"),
                Item(key: "zoom.mute", combo: "cmd+shift+a"),
                Item(key: "zoom.muteAll", combo: "ctrl+cmd+m"),
                Item(key: "zoom.share", combo: "cmd+shift+s"),
                Item(key: "zoom.pauseShare", combo: "cmd+shift+t"),
                Item(key: "zoom.record", combo: "cmd+shift+r"),
                Item(key: "zoom.cloudRecord", combo: "cmd+shift+c"),
                Item(key: "zoom.pauseRecord", combo: "cmd+shift+p"),
                Item(key: "zoom.camera", combo: "cmd+shift+n"),
                Item(key: "zoom.fullScreen", combo: "cmd+shift+f"),
                Item(key: "zoom.chat", combo: "cmd+shift+h"),
                Item(key: "zoom.participants", combo: "cmd+u"),
                Item(key: "zoom.invite", combo: "cmd+i"),
                Item(key: "zoom.hand", combo: "alt+y"),
                Item(key: "zoom.remoteControl", combo: "ctrl+shift+r"),
                Item(key: "zoom.stopRemote", combo: "ctrl+shift+g"),
                Item(key: "zoom.controls", combo: "ctrl+alt+cmd+h"),
                Item(key: "zoom.leave", combo: "cmd+w"),
            ]),
        ]),
        App(name: "Illustrator", sections: [
            Section(key: nil, items: [
                Item(key: "il.pasteFront", combo: "cmd+f"),
                Item(key: "il.pasteBack", combo: "cmd+b"),
                Item(key: "il.pasteInPlace", combo: "cmd+shift+v"),
                Item(key: "il.pasteAll", combo: "cmd+alt+shift+v"),
                Item(key: "il.spelling", combo: "cmd+i"),
                Item(key: "il.colorSettings", combo: "cmd+shift+k"),
                Item(key: "il.keyboardShortcuts", combo: "cmd+alt+shift+k"),
                Item(key: "il.preferences", combo: "cmd+k"),
            ]),
        ]),
        App(name: "Photoshop", sections: [
            Section(key: nil, items: [
                Item(key: "ps.freeTransform", combo: "cmd+t"),
                Item(key: "ps.rotateLeft", combo: "shift+left"),
                Item(key: "ps.rotateRight", combo: "shift+right"),
                Item(key: "ps.layerCopy", combo: "cmd+j"),
                Item(key: "ps.layerCut", combo: "cmd+shift+j"),
                Item(key: "ps.closeOthers", combo: "cmd+alt+p"),
            ]),
        ]),
        App(name: "Premiere Pro", sections: [
            Section(key: nil, items: [
                Item(key: "pr.newProject", combo: "cmd+alt+n"),
                Item(key: "pr.newSequence", combo: "cmd+n"),
                Item(key: "pr.newBin", combo: "cmd+b"),
                Item(key: "pr.openProject", combo: "cmd+o"),
                Item(key: "pr.bridge", combo: "cmd+alt+o"),
                Item(key: "pr.closeProject", combo: "cmd+shift+w"),
                Item(key: "pr.saveCopy", combo: "cmd+alt+s"),
                Item(key: "pr.importBrowser", combo: "cmd+alt+i"),
                Item(key: "pr.import", combo: "cmd+i"),
                Item(key: "pr.export", combo: "cmd+m"),
                Item(key: "pr.pasteInsert", combo: "cmd+shift+v"),
                Item(key: "pr.pasteAttributes", combo: "cmd+alt+v"),
                Item(key: "pr.clearInOut", combo: "alt+x"),
                Item(key: "pr.rippleDelete", combo: "alt+delete"),
                Item(key: "pr.duplicate", combo: "cmd+shift+/"),
                Item(key: "pr.editOriginal", combo: "cmd+e"),
                Item(key: "pr.trackBackward", combo: "shift+a"),
                Item(key: "pr.goIn", combo: "shift+i"),
                Item(key: "pr.goOut", combo: "shift+o"),
                Item(key: "pr.speed", combo: "cmd+r"),
            ]),
        ]),
        App(name: "DaVinci Resolve", sections: [
            Section(key: "dv.file", items: [
                Item(key: "dv.newBin", combo: "cmd+shift+n"),
                Item(key: "dv.newTimeline", combo: "cmd+n"),
                Item(key: "dv.saveAs", combo: "cmd+shift+s"),
                Item(key: "dv.import", combo: "cmd+i"),
                Item(key: "dv.export", combo: "cmd+e"),
            ]),
            Section(key: "dv.marking", items: [
                Item(key: "dv.clearIn", combo: "alt+i"),
                Item(key: "dv.clearOut", combo: "alt+o"),
                Item(key: "dv.addMarker", combo: "cmd+m"),
                Item(key: "dv.deleteMarker", combo: "alt+m"),
                Item(key: "dv.modifyMarker", combo: "shift+m"),
            ]),
            Section(key: "dv.playback", items: [
                Item(key: "dv.fastForward", combo: "shift+l"),
                Item(key: "dv.fastReverse", combo: "shift+j"),
                Item(key: "dv.loop", combo: "cmd+/"),
                Item(key: "dv.playInOut", combo: "alt+/"),
                Item(key: "dv.playToOut", combo: "alt+cmd+/"),
            ]),
            Section(key: "dv.editing", items: [
                Item(key: "dv.razor", combo: "cmd+b"),
                Item(key: "dv.fitToFill", combo: "shift+f11"),
                Item(key: "dv.append", combo: "shift+f12"),
                Item(key: "dv.linkedSelection", combo: "cmd+shift+l"),
                Item(key: "dv.clipLink", combo: "alt+cmd+l"),
                Item(key: "dv.split", combo: "cmd+\\"),
                Item(key: "dv.join", combo: "alt+\\"),
            ]),
            Section(key: "dv.effects", items: [
                Item(key: "dv.transition", combo: "cmd+t"),
                Item(key: "dv.retime", combo: "cmd+r"),
                Item(key: "dv.resetRetime", combo: "alt+cmd+r"),
                Item(key: "dv.pasteAttributes", combo: "alt+v"),
                Item(key: "dv.keyframe", combo: "cmd+["),
                Item(key: "dv.staticKeyframe", combo: "cmd+]"),
                Item(key: "dv.deleteKeyframe", combo: "alt+]"),
            ]),
            Section(key: "dv.general", items: [
                Item(key: "dv.deselect", combo: "cmd+shift+a"),
                Item(key: "dv.rippleDelete", combo: "shift+delete"),
            ]),
        ]),
    ]
}
