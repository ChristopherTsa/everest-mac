import AppKit

/// The track Spotify is playing, for D keys that show it (Base Camp's Spotify
/// "Display on key" option: cover, title, artist…), and Spotify's own
/// commands for key actions.
///
/// Everything goes through Spotify's AppleScript dictionary, so no Spotify
/// account is involved; macOS asks once to let Everest control Spotify. The
/// track is only asked while Spotify is open (it is never launched for that);
/// a Spotify key action does launch it. "Like" and "add to queue" exist only
/// in Spotify's web API, which needs an account sign-in: not offered.
enum NowPlaying {
    static let spotifyID = "com.spotify.client"

    struct Track: Equatable {
        /// `spotify:track:<id>` (or `spotify:episode:` / `spotify:local:`).
        let id: String
        /// Nil for local files.
        let artworkURL: URL?
        let name: String
        let artist: String
    }

    /// What a key following Spotify shows (`ButtonConfig.nowPlayingStyle`).
    enum Style: String, Codable, CaseIterable {
        case cover, title, artist, artistTitle, titleArtist

        var usesCover: Bool { self == .cover }

        /// A style this version does not know (written by another one)
        /// shows the cover rather than making the config unreadable.
        init(from decoder: Decoder) throws {
            self = Style(rawValue: try decoder.singleValueContainer().decode(String.self)) ?? .cover
        }
    }

    /// The cover last downloaded.
    static var coverFile: URL { Config.directory.appendingPathComponent("now-playing.jpg") }

    /// The picture last sent to keys in `style`; the app shows it.
    static func keyImageFile(_ style: Style) -> URL {
        Config.directory.appendingPathComponent("now-playing-\(style.rawValue).png")
    }

    static var spotifyRunning: Bool {
        !NSRunningApplication.runningApplications(withBundleIdentifier: spotifyID).isEmpty
    }

    /// `errAEEventNotPermitted`: Automation access to Spotify refused.
    static let notPermitted = -1743

    private static let source = """
        if application id "com.spotify.client" is running then
            tell application id "com.spotify.client"
                if player state is stopped then return ""
                set t to current track
                return (id of t) & linefeed & (artwork url of t) & linefeed & (name of t) & linefeed & (artist of t)
            end tell
        end if
        return ""
        """

    /// The track Spotify reports, or nil: not running, stopped, or an ad.
    /// `error` is the AppleScript error number when the question failed
    /// (`notPermitted` without Automation access).
    static func current() -> (track: Track?, error: Int?) {
        guard spotifyRunning, let script = NSAppleScript(source: source) else { return (nil, nil) }
        var info: NSDictionary?
        let out = script.executeAndReturnError(&info)
        if let info { return (nil, info[NSAppleScript.errorNumber] as? Int ?? 0) }
        return (parse(out.stringValue ?? ""), nil)
    }

    /// The script's answer: id, cover URL, name and artist, one per line.
    static func parse(_ answer: String) -> Track? {
        let parts = answer.components(separatedBy: "\n")
        let id = parts[0]
        guard parts.count >= 2,
              ["spotify:track:", "spotify:episode:", "spotify:local:"].contains(where: id.hasPrefix) else { return nil }
        let url = URL(string: parts[1].trimmingCharacters(in: .whitespaces)).flatMap { $0.scheme == "https" ? $0 : nil }
        func field(_ i: Int) -> String { i < parts.count ? parts[i].trimmingCharacters(in: .whitespaces) : "" }
        return Track(id: id, artworkURL: url, name: field(2), artist: field(3))
    }

    // MARK: - Cover download

    private static let lock = NSLock()
    private static var fetched: String?
    private static var fetching: String?
    /// A cover whose download failed, and when: tried again after
    /// `retryAfter` (a short network drop must not cost the whole track).
    private static var failed: (id: String, at: Date)?
    static let retryAfter: TimeInterval = 30

    private static func failedRecently(_ id: String) -> Bool {
        guard let failed, failed.id == id else { return false }
        return Date().timeIntervalSince(failed.at) < retryAfter
    }

    /// The track whose cover `coverFile` holds.
    static var coverTrack: String? { lock.withLock { fetched } }

    /// Whether the cover of `track` is in `coverFile`, or will not be for
    /// now (no cover, or its download just failed: the key then shows the
    /// title, and the cover once a later try gets it).
    static func coverSettled(_ track: Track) -> Bool {
        track.artworkURL == nil || lock.withLock { fetched == track.id || failedRecently(track.id) }
    }

    /// Download the track's cover to `coverFile` in the background, once.
    static func fetchCover(_ track: Track, log: @escaping (String) -> Void) {
        guard let url = track.artworkURL else { return }
        let start = lock.withLock { () -> Bool in
            guard fetched != track.id, fetching != track.id, !failedRecently(track.id) else { return false }
            fetching = track.id
            return true
        }
        guard start else { return }
        var request = URLRequest(url: url, timeoutInterval: 15)
        request.cachePolicy = .reloadIgnoringLocalCacheData
        URLSession.shared.dataTask(with: request) { data, response, error in
            var ok = false
            if let data, (response as? HTTPURLResponse)?.statusCode == 200, NSImage(data: data) != nil {
                try? FileManager.default.createDirectory(at: Config.directory, withIntermediateDirectories: true)
                ok = (try? data.write(to: coverFile, options: .atomic)) != nil
            }
            if !ok { log("now playing: cover not downloaded (\(error?.localizedDescription ?? "bad answer"))") }
            lock.withLock {
                if ok { fetched = track.id } else { failed = (track.id, Date()) }
                if fetching == track.id { fetching = nil }
            }
        }.resume()
    }

    // MARK: - Key picture

    /// The downloaded cover, if it is this track's.
    static func cover(of track: Track) -> CGImage? {
        guard coverTrack == track.id else { return nil }
        return NSImage(contentsOf: coverFile)?.cgImage(forProposedRect: nil, context: nil, hints: nil)
    }

    /// Keep what was sent to keys in `style`, for the app to show.
    static func savePreview(_ image: CGImage, style: Style) {
        guard let png = NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:]) else { return }
        try? png.write(to: keyImageFile(style), options: .atomic)
    }

    /// Drawn at twice the key's 72 px, scaled down when sent.
    static let side = 144

    /// The key's picture for `style`. `cover`: the track's cover, nil when it
    /// has none (a cover style then shows the title instead).
    static func render(_ style: Style, track: Track, cover: CGImage?) -> CGImage? {
        let s = CGFloat(side)
        guard let ctx = CGContext(data: nil, width: side, height: side, bitsPerComponent: 8, bytesPerRow: 0,
                                  space: CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB(),
                                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        ctx.setFillColor(NSColor.black.cgColor)
        ctx.fill(CGRect(x: 0, y: 0, width: s, height: s))
        let ns = NSGraphicsContext(cgContext: ctx, flipped: false)
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = ns
        defer { NSGraphicsContext.restoreGraphicsState() }

        let title = track.name.isEmpty ? "Spotify" : track.name
        switch (style, cover) {
        case (.cover, let cover?):
            ctx.draw(cover, in: CGRect(x: 0, y: 0, width: s, height: s))
        case (.artist, _):
            drawText([(track.artist.isEmpty ? title : track.artist, .bold, .white)],
                     in: CGRect(x: 0, y: 0, width: s, height: s).insetBy(dx: 10, dy: 10), maxSize: 34)
        case (.artistTitle, _):
            drawText([(track.artist, .semibold, NSColor(white: 0.7, alpha: 1)), (title, .bold, .white)],
                     in: CGRect(x: 0, y: 0, width: s, height: s).insetBy(dx: 10, dy: 10), maxSize: 30)
        case (.titleArtist, _):
            drawText([(title, .bold, .white), (track.artist, .semibold, NSColor(white: 0.7, alpha: 1))],
                     in: CGRect(x: 0, y: 0, width: s, height: s).insetBy(dx: 10, dy: 10), maxSize: 30, small: 1)
        default:
            // .title, or a cover style for a track without a cover.
            drawText([(title, .bold, .white)],
                     in: CGRect(x: 0, y: 0, width: s, height: s).insetBy(dx: 10, dy: 10), maxSize: 34)
        }
        return ctx.makeImage()
    }

    /// Lines of text, word-wrapped, the largest size (down to 14 px, the
    /// smallest that reads on the key) that fits; cut with "…" below that.
    /// `small`: the part drawn smaller (the artist beside a title).
    private static func drawText(_ parts: [(String, NSFont.Weight, NSColor)], in rect: CGRect,
                                 maxSize: CGFloat, small: Int = 0) {
        let parts = parts.filter { !$0.0.isEmpty }
        guard !parts.isEmpty else { return }
        let para = NSMutableParagraphStyle()
        para.alignment = .center
        para.lineBreakMode = .byWordWrapping
        func text(_ size: CGFloat) -> NSAttributedString {
            let out = NSMutableAttributedString()
            for (i, p) in parts.enumerated() {
                let scale: CGFloat = parts.count > 1 && i == small ? 0.78 : 1
                out.append(NSAttributedString(string: (i > 0 ? "\n" : "") + p.0, attributes: [
                    .font: NSFont.systemFont(ofSize: (size * scale).rounded(), weight: p.1),
                    .foregroundColor: p.2,
                    .paragraphStyle: para,
                ]))
            }
            return out
        }
        // Wider than the key, a word would be cut in the middle ("Blindin g").
        func widestWord(_ size: CGFloat) -> CGFloat {
            parts.enumerated().flatMap { i, p -> [CGFloat] in
                let scale: CGFloat = parts.count > 1 && i == small ? 0.78 : 1
                let font = NSFont.systemFont(ofSize: (size * scale).rounded(), weight: p.1)
                return p.0.split(separator: " ").map { NSAttributedString(string: String($0), attributes: [.font: font]).size().width }
            }.max() ?? 0
        }
        var size = maxSize
        var t = text(size)
        let options: NSString.DrawingOptions = [.usesLineFragmentOrigin, .truncatesLastVisibleLine]
        while size > 14, widestWord(size) > rect.width
            || t.boundingRect(with: CGSize(width: rect.width, height: .greatestFiniteMagnitude),
                              options: .usesLineFragmentOrigin).height > rect.height {
            size -= 2
            t = text(size)
        }
        let h = min(rect.height, t.boundingRect(with: CGSize(width: rect.width, height: .greatestFiniteMagnitude),
                                                options: .usesLineFragmentOrigin).height.rounded(.up))
        // Not flipped: y grows upwards.
        let y = rect.midY - h / 2
        t.draw(with: CGRect(x: rect.minX, y: y, width: rect.width, height: h), options: options)
    }

    // MARK: - Spotify commands (key actions)

    /// `ActionKind.spotify` values: a command, `play:` and a Spotify URI,
    /// `volumeup:` / `volumedown:` and a step, or `volume:` and a level (%).
    enum Command: String, CaseIterable {
        case playpause, next, previous, shuffle, `repeat`, play
        case volumeUp = "volumeup", volumeDown = "volumedown", volumeSet = "volume", mute

        /// What its value carries after the `:`.
        var takesNumber: Bool { self == .volumeUp || self == .volumeDown || self == .volumeSet }
        /// The number a new key starts with (Base Camp asks for it too).
        var defaultNumber: Int { self == .volumeSet ? 50 : 10 }
    }

    /// The command and its argument: the URI for `play`, the step or level
    /// for the volume commands (as text).
    static func command(_ value: String) -> (Command, String?)? {
        let parts = value.split(separator: ":", maxSplits: 1).map(String.init)
        guard let first = parts.first, let command = Command(rawValue: first) else { return nil }
        let arg = parts.count > 1 ? parts[1] : nil
        switch command {
        case .play:
            return arg.flatMap(spotifyURI).map { (.play, $0) }
        case .volumeUp, .volumeDown, .volumeSet:
            let n = arg.map { Int($0.trimmingCharacters(in: .whitespaces)) } ?? command.defaultNumber
            guard let n, (command == .volumeSet ? 0...100 : 1...100).contains(n) else { return nil }
            return (command, String(n))
        default:
            return arg == nil ? (command, nil) : nil
        }
    }

    /// `spotify:playlist:<id>` from a URI or an `open.spotify.com` link
    /// (what Spotify's "Share › Copy link" gives). Only letters, digits and
    /// colons: the URI goes into an AppleScript string.
    static func spotifyURI(_ text: String) -> String? {
        var s = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if let url = URL(string: s), url.host == "open.spotify.com" {
            let path = url.path.split(separator: "/").filter { !$0.hasPrefix("intl-") }
            guard path.count >= 2 else { return nil }
            s = "spotify:" + path.prefix(2).joined(separator: ":")
        }
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: ":"))
        guard s.hasPrefix("spotify:"), s.split(separator: ":").count >= 3,
              s.unicodeScalars.allSatisfy(allowed.contains) else { return nil }
        return s
    }

    /// The AppleScript for a key action's value, nil if it is not one.
    /// `mute` toggles: its script sets the level `run` decides.
    static func script(for value: String, muteTo level: Int = 0) -> String? {
        guard let (command, arg) = command(value) else { return nil }
        let tell = "tell application id \"\(spotifyID)\""
        let n = arg.flatMap(Int.init) ?? 0
        switch command {
        case .playpause: return "\(tell) to playpause"
        case .next: return "\(tell) to next track"
        case .previous: return "\(tell) to previous track"
        case .shuffle: return "\(tell) to set shuffling to not shuffling"
        case .repeat: return "\(tell) to set repeating to not repeating"
        case .play: return "\(tell) to play track \"\(arg ?? "")\""
        case .volumeSet: return "\(tell) to set sound volume to \(n)"
        case .mute: return "\(tell) to set sound volume to \(level)"
        case .volumeUp, .volumeDown:
            // Spotify's level, kept within 0…100.
            let delta = command == .volumeUp ? "+ \(n)" : "- \(n)"
            return """
                \(tell)
                    set v to (sound volume) \(delta)
                    if v > 100 then set v to 100
                    if v < 0 then set v to 0
                    set sound volume to v
                end tell
                """
        }
    }

    /// One command at a time, off the caller's thread: launching Spotify for
    /// the first command can take seconds.
    private static let commands = DispatchQueue(label: "everest.spotify")

    /// The level `mute` took the volume down from, for unmuting (as Base
    /// Camp's "volume mute/unmute"); 50 when it was never muted here.
    private static var unmuteLevel = 50

    static func run(_ value: String) {
        guard let (command, _) = command(value) else { stderr("spotify action: unknown '\(value)'"); return }
        commands.async {
            var level = 0
            if command == .mute {
                let current = execute("tell application id \"\(spotifyID)\" to get sound volume")?.int32Value ?? 0
                if current > 0 { unmuteLevel = Int(current) } else { level = unmuteLevel }
            }
            if let source = script(for: value, muteTo: level) { _ = execute(source) }
        }
    }

    private static func execute(_ source: String) -> NSAppleEventDescriptor? {
        var info: NSDictionary?
        let result = NSAppleScript(source: source)?.executeAndReturnError(&info)
        if let info { stderr("spotify action failed: \(info[NSAppleScript.errorMessage] ?? info)") }
        return info == nil ? result : nil
    }
}
