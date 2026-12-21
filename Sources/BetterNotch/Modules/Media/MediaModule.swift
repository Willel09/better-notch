import SwiftUI
import AppKit

enum MediaPlayerKind: String, CaseIterable {
    case spotify, music
    var bundleID: String { self == .spotify ? "com.spotify.client" : "com.apple.Music" }
    var appName: String { self == .spotify ? "Spotify" : "Music" }
}

struct MediaLyricLine: Equatable { let time: Double; let text: String }

@MainActor
final class MediaModule: NotchModule, ObservableObject {
    let id = "media"
    let title = "Media"
    let symbol = "play.circle.fill"
    let category = ModuleCategory.media
    let summary = "Now playing from Spotify and Apple Music with artwork, controls, lyrics and a live visualizer."
    let hasNotchTab = true
    let preferredHeight: CGFloat = 175

    // MARK: Published state
    @Published var player: MediaPlayerKind?
    @Published var title_ = ""
    @Published var artist = ""
    @Published var album = ""
    @Published var isPlaying = false
    @Published var duration: Double = 0
    @Published var volume: Double = 50
    @Published var shuffle = false
    /// 0 off, 1 all, 2 one
    @Published var repeatMode = 0
    @Published var artwork: NSImage?
    @Published var lyrics: [MediaLyricLine] = []
    @Published var lyricsStatus = ""

    private var position: Double = 0
    private var positionStamp = Date()
    private var trackKey = ""
    private var timer: Timer?
    private var observers: [NSObjectProtocol] = []
    private var distObservers: [NSObjectProtocol] = []
    private var busy = false
    private var generation = 0
    private var lastActive: MediaPlayerKind?
    private let queue = DispatchQueue(label: "betternotch.media.applescript")
    private var lyricsTask: Task<Void, Never>?
    private var artTask: Task<Void, Never>?

    // MARK: Prefs
    private var sourcePref: String { UserDefaults.standard.string(forKey: prefKey("media", "source")) ?? "auto" }
    private var lyricsOn: Bool { UserDefaults.standard.bool(forKey: prefKey("media", "lyrics")) }
    private var liveOn: Bool {
        UserDefaults.standard.object(forKey: prefKey("media", "liveActivity")) as? Bool ?? true
    }

    var hasTrack: Bool { player != nil && !title_.isEmpty }

    func currentPosition() -> Double {
        let p = isPlaying ? position + Date().timeIntervalSince(positionStamp) : position
        return duration > 0 ? min(max(p, 0), duration) : max(p, 0)
    }

    // MARK: Lifecycle
    func start() {
        let generation = self.generation
        let ws = NSWorkspace.shared.notificationCenter
        for n in [NSWorkspace.didLaunchApplicationNotification, NSWorkspace.didTerminateApplicationNotification] {
            observers.append(ws.addObserver(forName: n, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated {
                    guard let self, self.generation == generation else { return }
                    self.evaluateRunning()
                }
            })
        }
        let dc = DistributedNotificationCenter.default()
        for n in ["com.spotify.client.PlaybackStateChanged", "com.apple.Music.playerInfo"] {
            distObservers.append(dc.addObserver(forName: NSNotification.Name(n), object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated {
                    guard let self, self.generation == generation else { return }
                    self.poll()
                }
            })
        }
        evaluateRunning()
    }

    func stop() {
        generation += 1
        busy = false
        timer?.invalidate(); timer = nil
        observers.forEach { NSWorkspace.shared.notificationCenter.removeObserver($0) }
        observers = []
        distObservers.forEach { DistributedNotificationCenter.default().removeObserver($0) }
        distObservers = []
        lyricsTask?.cancel(); artTask?.cancel()
        clearState()
        LiveActivityCenter.shared.remove("media")
        LiveActivityCenter.shared.remove("media.track")
    }

    private func evaluateRunning() {
        let any = MediaPlayerKind.allCases.contains { AppleScript.isRunning($0.bundleID) }
        if any {
            if timer == nil {
                let generation = self.generation
                timer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
                    MainActor.assumeIsolated {
                        guard let self, self.generation == generation else { return }
                        self.poll()
                    }
                }
            }
            poll()
        } else {
            timer?.invalidate(); timer = nil
            clearState()
            updateActivity()
        }
    }

    private func clearState() {
        player = nil; title_ = ""; artist = ""; album = ""; isPlaying = false
        duration = 0; position = 0; trackKey = ""; artwork = nil; lyrics = []; lyricsStatus = ""
    }

    // MARK: Polling
    private struct Info {
        var kind: MediaPlayerKind
        var playing: Bool
        var title: String, artist: String, album: String
        var position: Double, duration: Double
        var artURL: String
        var volume: Double
        var shuffle: Bool
        var repeatMode: Int
    }

    private func poll() {
        guard !busy else { return }
        let kinds = MediaPlayerKind.allCases.filter { AppleScript.isRunning($0.bundleID) }
        guard !kinds.isEmpty else { evaluateRunning(); return }
        busy = true
        let generation = self.generation
        queue.async { [weak self] in
            var infos: [Info] = []
            for k in kinds { if let i = MediaModule.query(k) { infos.append(i) } }
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    guard let self, self.generation == generation else { return }
                    self.busy = false
                    self.apply(infos)
                }
            }
        }
    }

    nonisolated private static func query(_ k: MediaPlayerKind) -> Info? {
        let script: String
        switch k {
        case .spotify:
            script = """
            if application id "com.spotify.client" is running then
              tell application id "com.spotify.client"
                set st to player state as text
                if st is "stopped" then return "stopped"
                set t to current track
                return st & "|~|" & (name of t) & "|~|" & (artist of t) & "|~|" & (album of t) & "|~|" & (player position as text) & "|~|" & ((duration of t) as text) & "|~|" & (artwork url of t) & "|~|" & (sound volume as text) & "|~|" & (shuffling as text) & "|~|" & (repeating as text)
              end tell
            end if
            return ""
            """
        case .music:
            script = """
            if application id "com.apple.Music" is running then
              tell application id "com.apple.Music"
                set st to player state as text
                if st is "stopped" then return "stopped"
                try
                  set t to current track
                  return st & "|~|" & (name of t) & "|~|" & (artist of t) & "|~|" & (album of t) & "|~|" & (player position as text) & "|~|" & ((duration of t) as text) & "|~||~|" & (sound volume as text) & "|~|" & (shuffle enabled as text) & "|~|" & (song repeat as text)
                on error
                  return "stopped"
                end try
              end tell
            end if
            return ""
            """
        }
        guard let out = AppleScript.run(script), !out.isEmpty else { return nil }
        let f = out.components(separatedBy: "|~|")
        if f.count < 10 { return Info(kind: k, playing: false, title: "", artist: "", album: "", position: 0, duration: 0, artURL: "", volume: 50, shuffle: false, repeatMode: 0) }
        func num(_ s: String) -> Double { Double(s.replacingOccurrences(of: ",", with: ".")) ?? 0 }
        var dur = num(f[5])
        if k == .spotify { dur /= 1000 }
        let rep: Int
        if k == .spotify { rep = f[9] == "true" ? 1 : 0 } else { rep = f[9] == "all" ? 1 : (f[9] == "one" ? 2 : 0) }
        return Info(kind: k, playing: f[0].lowercased().contains("play"), title: f[1], artist: f[2], album: f[3],
                    position: num(f[4]), duration: dur, artURL: f[6], volume: num(f[7]),
                    shuffle: f[8] == "true", repeatMode: rep)
    }

    private func apply(_ infos: [Info]) {
        let live = infos.filter { !$0.title.isEmpty }
        var chosen: Info?
        switch sourcePref {
        case "spotify": chosen = live.first { $0.kind == .spotify }
        case "music": chosen = live.first { $0.kind == .music }
        default:
            chosen = live.first { $0.playing } ?? live.first { $0.kind == lastActive } ?? live.first
        }
        guard let i = chosen else {
            if player != nil { clearState(); updateActivity() }
            return
        }
        lastActive = i.kind
        let key = "\(i.kind.rawValue)|\(i.title)|\(i.artist)|\(i.album)"
        let changed = key != trackKey
        let wasPlaying = isPlaying
        player = i.kind
        title_ = i.title; artist = i.artist; album = i.album
        isPlaying = i.playing
        duration = i.duration
        position = i.position; positionStamp = Date()
        volume = i.volume; shuffle = i.shuffle; repeatMode = i.repeatMode
        if changed {
            trackKey = key
            artwork = nil
            lyrics = []; lyricsStatus = ""
            loadArtwork(i)
            loadLyrics(i)
        }
        updateActivity(announce: changed && i.playing)
        if changed == false && wasPlaying != i.playing { updateActivity() }
    }

    // MARK: Artwork
    private func loadArtwork(_ i: Info) {
        artTask?.cancel()
        let key = trackKey
        artTask = Task { [weak self] in
            var image: NSImage?
            if i.kind == .spotify, let url = URL(string: i.artURL), !i.artURL.isEmpty {
                if let (data, _) = try? await URLSession.shared.data(from: url) { image = NSImage(data: data) }
            } else if i.kind == .music {
                image = await Task.detached { MediaModule.musicArtwork() }.value
            }
            guard !Task.isCancelled, let image, let self, self.trackKey == key else { return }
            self.artwork = image
            self.updateActivity()
        }
    }

    nonisolated private static func musicArtwork() -> NSImage? {
        guard AppleScript.isRunning("com.apple.Music") else { return nil }
        let path = NSTemporaryDirectory() + "betternotch-art-\(UUID().uuidString)"
        defer { try? FileManager.default.removeItem(atPath: path) }
        let script = """
        if application id "com.apple.Music" is running then
          tell application id "com.apple.Music"
            try
              set d to raw data of artwork 1 of current track
            on error
              return "none"
            end try
          end tell
          set f to open for access POSIX file "\(path)" with write permission
          set eof f to 0
          write d to f
          close access f
          return "ok"
        end if
        return "none"
        """
        guard AppleScript.run(script) == "ok", let img = NSImage(contentsOfFile: path) else { return nil }
        // Force decode into memory before the temp file is removed.
        guard let tiff = img.tiffRepresentation else { return nil }
        return NSImage(data: tiff)
    }

    // MARK: Lyrics (lrclib.net, optional, cached)
    private func loadLyrics(_ i: Info) {
        lyricsTask?.cancel()
        guard lyricsOn else { return }
        let key = trackKey
        lyricsStatus = "Looking for lyrics…"
        lyricsTask = Task { [weak self] in
            let synced = await MediaLyricsStore.fetch(title: i.title, artist: i.artist, album: i.album, duration: i.duration)
            guard !Task.isCancelled, let self, self.trackKey == key else { return }
            self.lyrics = synced.map(MediaLyricsStore.parse) ?? []
            self.lyricsStatus = self.lyrics.isEmpty ? "No synced lyrics" : ""
        }
    }

    func currentLyricIndex(at t: Double) -> Int? {
        guard !lyrics.isEmpty else { return nil }
        var idx: Int?
        for (n, l) in lyrics.enumerated() { if l.time <= t + 0.2 { idx = n } else { break } }
        return idx
    }

    // MARK: Commands (every script is guarded by isRunning)
    private func command(_ body: String, then refresh: Bool = true) {
        guard let p = player, AppleScript.isRunning(p.bundleID) else { return }
        let src = """
        if application id "\(p.bundleID)" is running then
          tell application id "\(p.bundleID)" to \(body)
        end if
        """
        let generation = self.generation
        queue.async { [weak self] in
            _ = AppleScript.run(src)
            if refresh {
                DispatchQueue.main.async {
                    guard let self, self.generation == generation else { return }
                    self.poll()
                }
            }
        }
    }

    func togglePlay() { isPlaying.toggle(); position = currentPositionFrozen(); positionStamp = Date(); command("playpause") }
    func next() { command("next track") }
    func previous() { command("previous track") }
    private func currentPositionFrozen() -> Double { position }

    func seek(toFraction f: Double) {
        guard duration > 0 else { return }
        let s = max(0, min(duration, f * duration))
        position = s; positionStamp = Date()
        objectWillChange.send()
        command("set player position to \(String(format: "%.2f", s))")
    }

    func setVolume(_ v: Double) {
        volume = v
        command("set sound volume to \(Int(v))", then: false)
    }

    func toggleShuffle() {
        guard let p = player else { return }
        shuffle.toggle()
        command(p == .spotify ? "set shuffling to \(shuffle)" : "set shuffle enabled to \(shuffle)")
    }

    func cycleRepeat() {
        guard let p = player else { return }
        if p == .spotify {
            repeatMode = repeatMode == 0 ? 1 : 0
            command("set repeating to \(repeatMode == 1)")
        } else {
            repeatMode = (repeatMode + 1) % 3
            command("set song repeat to \(["off", "all", "one"][repeatMode])")
        }
    }

    func openPlayerApp() {
        guard let p = player,
              let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: p.bundleID) else { return }
        NSWorkspace.shared.openApplication(at: url, configuration: NSWorkspace.OpenConfiguration())
    }

    // MARK: Live activity
    private func updateActivity(announce: Bool = false) {
        let center = LiveActivityCenter.shared
        guard liveOn, hasTrack else {
            center.remove("media"); center.remove("media.track")
            return
        }
        if isPlaying {
            center.set(LiveActivity(id: "media", priority: 10,
                                    leading: AnyView(MediaArtworkThumb(image: artwork)),
                                    trailing: AnyView(MediaBars(playing: true, tint: Theme.accent))))
        } else {
            center.remove("media")
        }
        if announce {
            let line = artist.isEmpty ? title_ : "\(title_) – \(artist)"
            center.flash(LiveActivity(id: "media.track", priority: 110,
                                      leading: AnyView(MediaArtworkThumb(image: artwork)),
                                      trailing: AnyView(MediaBars(playing: true, tint: Theme.accent)),
                                      below: AnyView(Text(line).font(.system(size: 11, weight: .medium)).lineLimit(1)
                                        .foregroundStyle(.white).padding(.horizontal, 10))),
                         seconds: 3)
        }
    }

    // MARK: Views
    func notchView() -> AnyView { AnyView(MediaNotchView(module: self)) }
    func widgetView() -> AnyView? { AnyView(MediaWidgetView(module: self)) }
    func settingsView() -> AnyView? { AnyView(MediaSettingsView()) }

    func quickActions() -> [QuickAction] {
        [
            QuickAction(id: "media.playpause", title: "Play / Pause", symbol: "playpause.fill", keywords: ["music", "spotify"]) { [weak self] in self?.togglePlay() },
            QuickAction(id: "media.next", title: "Next Track", symbol: "forward.fill", keywords: ["skip"]) { [weak self] in self?.next() },
            QuickAction(id: "media.prev", title: "Previous Track", symbol: "backward.fill", keywords: ["back"]) { [weak self] in self?.previous() },
        ]
    }
}

// MARK: - Lyrics store

enum MediaLyricsStore {
    private static var memory: [String: String] = [:]

    private static var dir: URL {
        let d = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("BetterNotch/lyrics", isDirectory: true)
        try? FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
        return d
    }

    private static func fileName(_ key: String) -> String {
        String(key.unicodeScalars.map { $0.properties.isAlphabetic || $0.properties.numericType != nil ? Character($0) : "_" }).prefix(120) + ".lrc"
    }

    /// Returns raw synced LRC text or nil. Only called when the user enabled lyrics.
    static func fetch(title: String, artist: String, album: String, duration: Double) async -> String? {
        let key = "\(artist)-\(title)-\(Int(duration))".lowercased()
        if let m = await MainActor.run(body: { memory[key] }) { return m.isEmpty ? nil : m }
        let file = dir.appendingPathComponent(fileName(key))
        if let s = try? String(contentsOf: file, encoding: .utf8) {
            await MainActor.run { memory[key] = s }
            return s.isEmpty ? nil : s
        }
        var c = URLComponents(string: "https://lrclib.net/api/get")!
        c.queryItems = [
            .init(name: "track_name", value: title), .init(name: "artist_name", value: artist),
            .init(name: "album_name", value: album), .init(name: "duration", value: String(Int(duration.rounded()))),
        ]
        guard let url = c.url else { return nil }
        var req = URLRequest(url: url, timeoutInterval: 10)
        req.setValue("BetterNotch/1.0", forHTTPHeaderField: "User-Agent")
        guard let (data, resp) = try? await URLSession.shared.data(for: req),
              let http = resp as? HTTPURLResponse else { return nil }
        var result = ""
        if http.statusCode == 200,
           let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
           let s = obj["syncedLyrics"] as? String { result = s }
        // Cache hits and definite misses (404); not transient errors.
        if http.statusCode == 200 || http.statusCode == 404 {
            try? result.write(to: file, atomically: true, encoding: .utf8)
            let r = result
            await MainActor.run { memory[key] = r }
        }
        return result.isEmpty ? nil : result
    }

    static func parse(_ lrc: String) -> [MediaLyricLine] {
        var out: [MediaLyricLine] = []
        for raw in lrc.split(separator: "\n") {
            let line = String(raw)
            guard line.hasPrefix("["), let close = line.firstIndex(of: "]") else { continue }
            let stamp = line[line.index(after: line.startIndex)..<close]
            let parts = stamp.split(separator: ":")
            guard parts.count == 2, let m = Double(parts[0]), let s = Double(parts[1]) else { continue }
            let text = line[line.index(after: close)...].trimmingCharacters(in: .whitespaces)
            out.append(MediaLyricLine(time: m * 60 + s, text: text))
        }
        return out.sorted { $0.time < $1.time }
    }
}
