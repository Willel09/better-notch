import Combine
import SwiftUI
import AppKit
import ImageIO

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
    var preferredHeight: CGFloat { hasTrack ? 190 : (automationDenied ? 116 : 100) }
    private var heightWatch: AnyCancellable?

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
    /// Vivid average color of the artwork (drives the ambient animation and glow).
    @Published var tint: NSColor?
    @Published var lyrics: [MediaLyricLine] = []
    @Published var lyricsStatus = ""
    /// True when macOS refused Apple Events to a running player (Automation permission denied).
    @Published var automationDenied = false

    private var position: Double = 0
    private var positionStamp = Date()
    private var trackKey = ""
    private var timer: Timer?
    private var observers: [NSObjectProtocol] = []
    private var distObservers: [NSObjectProtocol] = []
    private var busy = false
    private var pollRequested = false
    private var discardPollResult = false
    private var generation = 0
    private var lastActive: MediaPlayerKind?
    private let queue = DispatchQueue(label: "betternotch.media.applescript")
    private var lyricsTask: Task<Void, Never>?
    private var artTask: Task<Void, Never>?
    private var activityTrack: String?
    private var activityArtwork: NSImage?
    private var lyricsKey = ""
    private var pendingVolume: Double?
    private var volumeInFlight = false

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
    var tabIsEmpty: Bool { player == nil && title_.isEmpty && !automationDenied }
    private var tabWatch: AnyCancellable?

    func start() {
        tabWatch = NotchTabEmptyWatch.make(moduleID: "media", isEmpty: { [weak self] in self?.tabIsEmpty ?? false }, publishers: [objectWillChange.map { _ in () }.eraseToAnyPublisher()])
        heightWatch = NotchHeightWatch.make(moduleID: "media", height: { [weak self] in self?.preferredHeight ?? 100 }, publishers: [objectWillChange.map { _ in () }.eraseToAnyPublisher()])
        guard observers.isEmpty else { return }
        let generation = self.generation
        let ws = NSWorkspace.shared.notificationCenter
        for n in [NSWorkspace.didLaunchApplicationNotification, NSWorkspace.didTerminateApplicationNotification] {
            observers.append(ws.addObserver(forName: n, object: nil, queue: .main) { [weak self] notice in
                guard let app = notice.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication,
                      MediaPlayerKind.allCases.contains(where: { $0.bundleID == app.bundleIdentifier }) else { return }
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
                    self.schedulePoll(after: 0.15)
                }
            })
        }
        evaluateRunning()
    }

    func stop() {
        tabWatch = nil
        heightWatch = nil
        generation += 1
        busy = false
        pollRequested = false
        timer?.invalidate(); timer = nil
        observers.forEach { NSWorkspace.shared.notificationCenter.removeObserver($0) }
        observers = []
        distObservers.forEach { DistributedNotificationCenter.default().removeObserver($0) }
        distObservers = []
        lyricsTask?.cancel(); artTask?.cancel()
        clearState()
        automationDenied = false
        pendingVolume = nil
        volumeInFlight = false
        activityTrack = nil
        activityArtwork = nil
        LiveActivityCenter.shared.remove("media")
        LiveActivityCenter.shared.remove("media.track")
    }

    private func evaluateRunning() {
        if MediaPlayerKind.allCases.contains(where: { AppleScript.isRunning($0.bundleID) }) {
            schedulePoll(after: 0)
        } else if player != nil || busy || timer != nil {
            discardPollResult = busy
            pollRequested = false
            timer?.invalidate()
            timer = nil
            clearState()
            updateActivity()
        }
    }

    private func clearState() {
        lyricsTask?.cancel(); lyricsTask = nil
        artTask?.cancel(); artTask = nil
        player = nil; title_ = ""; artist = ""; album = ""; isPlaying = false
        duration = 0; position = 0; trackKey = ""; lyricsKey = ""; artwork = nil; tint = nil; lyrics = []; lyricsStatus = ""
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

    private func schedulePoll(after delay: TimeInterval) {
        if busy {
            pollRequested = true
            return
        }
        let deadline = Date().addingTimeInterval(delay)
        if let timer, timer.fireDate <= deadline { return }
        timer?.invalidate()
        let generation = self.generation
        let timer = Timer(fire: deadline, interval: 0, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, self.generation == generation else { return }
                self.timer = nil
                self.poll()
            }
        }
        timer.tolerance = delay >= 1 ? delay * 0.1 : 0
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
    }

    private func poll() {
        if busy {
            pollRequested = true
            return
        }
        let running = MediaPlayerKind.allCases.filter { AppleScript.isRunning($0.bundleID) }
        guard !running.isEmpty else { evaluateRunning(); return }
        let source = MediaPlayerKind(rawValue: sourcePref)
        let kinds = running.filter { source == nil || $0 == source }
        guard !kinds.isEmpty else {
            apply([])
            schedulePoll(after: 5)
            return
        }
        timer?.invalidate()
        timer = nil
        busy = true
        discardPollResult = false
        let generation = self.generation
        queue.async { [weak self] in
            var infos: [Info] = []
            var denied = false
            for k in kinds {
                autoreleasepool {
                    let r = MediaModule.query(k)
                    if let i = r.info { infos.append(i) }
                    if r.denied { denied = true }
                }
            }
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    guard let self, self.generation == generation else { return }
                    self.busy = false
                    let isDenied = denied && infos.isEmpty
                    if self.automationDenied != isDenied { self.automationDenied = isDenied }
                    if !self.discardPollResult { self.apply(infos) }
                    guard !self.discardPollResult || self.pollRequested else { return }
                    let delay: TimeInterval = self.pollRequested ? 0.15 : self.isPlaying ? 2 : (self.automationDenied ? 15 : 8)
                    self.pollRequested = false
                    self.schedulePoll(after: delay)
                }
            }
        }
    }

    nonisolated private static func query(_ k: MediaPlayerKind) -> (info: Info?, denied: Bool) {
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
        let run = runScript(script)
        guard let out = run.value, !out.isEmpty else { return (nil, run.errorNumber == -1743) }
        let f = out.components(separatedBy: "|~|")
        if f.count < 10 { return (Info(kind: k, playing: false, title: "", artist: "", album: "", position: 0, duration: 0, artURL: "", volume: 50, shuffle: false, repeatMode: 0), false) }
        func num(_ s: String) -> Double { Double(s.replacingOccurrences(of: ",", with: ".")) ?? 0 }
        var dur = num(f[5])
        if k == .spotify { dur /= 1000 }
        let rep: Int
        if k == .spotify { rep = f[9] == "true" ? 1 : 0 } else { rep = f[9] == "all" ? 1 : (f[9] == "one" ? 2 : 0) }
        let info = Info(kind: k, playing: f[0].lowercased().contains("play"), title: f[1], artist: f[2], album: f[3],
                        position: num(f[4]), duration: dur, artURL: f[6], volume: min(max(num(f[7]), 0), 100),
                        shuffle: f[8] == "true", repeatMode: rep)
        return (info, false)
    }

    /// Like `AppleScript.run`, but keeps the error number so a denied Automation prompt (-1743) can be explained.
    nonisolated private static func runScript(_ source: String) -> (value: String?, errorNumber: Int?) {
        var err: NSDictionary?
        guard let script = NSAppleScript(source: source) else { return (nil, nil) }
        let result = script.executeAndReturnError(&err)
        if let err { return (nil, err[NSAppleScript.errorNumber] as? Int) }
        return (result.stringValue, nil)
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
        if !isPlaying, !i.playing, position != i.position { objectWillChange.send() }
        if player != i.kind { player = i.kind }
        if title_ != i.title { title_ = i.title }
        if artist != i.artist { artist = i.artist }
        if album != i.album { album = i.album }
        if isPlaying != i.playing { isPlaying = i.playing }
        if duration != i.duration { duration = i.duration }
        position = i.position; positionStamp = Date()
        if !volumeInFlight, pendingVolume == nil, volume != i.volume { volume = i.volume }
        if shuffle != i.shuffle { shuffle = i.shuffle }
        if repeatMode != i.repeatMode { repeatMode = i.repeatMode }
        if changed {
            trackKey = key
            artwork = nil; tint = nil
            lyrics = []; lyricsStatus = ""
            loadArtwork(i)
            loadLyrics(i)
        } else if lyricsOn, lyricsKey != trackKey {
            loadLyrics(i)   // lyrics were switched on while this track was already playing
        }
        updateActivity(announce: changed && i.playing)
    }

    // MARK: Artwork
    private func loadArtwork(_ i: Info) {
        artTask?.cancel()
        let key = trackKey
        artTask = Task { [weak self] in
            var image: NSImage?
            if i.kind == .spotify, let url = URL(string: i.artURL), !i.artURL.isEmpty {
                if let (data, _) = try? await URLSession.shared.data(from: url) {
                    image = await Task.detached(priority: .utility) {
                        MediaModule.thumbnail(CGImageSourceCreateWithData(data as CFData, nil))
                    }.value
                }
            } else if i.kind == .music {
                image = await Task.detached { MediaModule.musicArtwork() }.value
            }
            guard !Task.isCancelled, let image, let self, self.trackKey == key else { return }
            self.artwork = image
            self.tint = Self.averageColor(image)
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
        guard AppleScript.run(script) == "ok" else { return nil }
        return thumbnail(CGImageSourceCreateWithURL(URL(fileURLWithPath: path) as CFURL, nil))
    }

    /// 1x1 downsample of the artwork, nudged toward a saturated, bright tone so it reads on black.
    nonisolated private static func averageColor(_ image: NSImage) -> NSColor? {
        guard let cg = image.cgImage(forProposedRect: nil, context: nil, hints: nil) else { return nil }
        var px = [UInt8](repeating: 0, count: 4)
        let drawn: Bool = px.withUnsafeMutableBytes { buf in
            guard let ctx = CGContext(data: buf.baseAddress, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 4,
                                      space: CGColorSpaceCreateDeviceRGB(),
                                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return false }
            ctx.interpolationQuality = .medium
            ctx.draw(cg, in: CGRect(x: 0, y: 0, width: 1, height: 1))
            return true
        }
        guard drawn else { return nil }
        let base = NSColor(srgbRed: CGFloat(px[0]) / 255, green: CGFloat(px[1]) / 255, blue: CGFloat(px[2]) / 255, alpha: 1)
        var h: CGFloat = 0, s: CGFloat = 0, b: CGFloat = 0, a: CGFloat = 0
        base.getHue(&h, saturation: &s, brightness: &b, alpha: &a)
        return NSColor(hue: h, saturation: max(s, 0.45), brightness: max(b, 0.8), alpha: 1)
    }

    nonisolated private static func thumbnail(_ source: CGImageSource?) -> NSImage? {
        guard let source, let image = CGImageSourceCreateThumbnailAtIndex(source, 0, [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceThumbnailMaxPixelSize: 384
        ] as CFDictionary) else { return nil }
        return NSImage(cgImage: image, size: .zero)
    }

    // MARK: Lyrics (lrclib.net, optional, cached)
    private func loadLyrics(_ i: Info) {
        lyricsTask?.cancel()
        guard lyricsOn else { return }
        let key = trackKey
        lyricsKey = key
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

    /// Re-polls the player right away (also loads lyrics after they were switched on).
    func refresh() { schedulePoll(after: 0) }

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

    /// Latest value wins: dragging the slider sends at most one script at a time.
    func setVolume(_ v: Double) {
        volume = min(max(v, 0), 100)
        pendingVolume = volume
        sendPendingVolume()
    }

    private func sendPendingVolume() {
        guard !volumeInFlight, let v = pendingVolume, let p = player, AppleScript.isRunning(p.bundleID) else { return }
        pendingVolume = nil
        volumeInFlight = true
        let src = """
        if application id "\(p.bundleID)" is running then
          tell application id "\(p.bundleID)" to set sound volume to \(Int(v))
        end if
        """
        let generation = self.generation
        queue.async { [weak self] in
            _ = AppleScript.run(src)
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    guard let self, self.generation == generation else { return }
                    self.volumeInFlight = false
                    self.sendPendingVolume()
                }
            }
        }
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

    func isInstalled(_ kind: MediaPlayerKind) -> Bool {
        NSWorkspace.shared.urlForApplication(withBundleIdentifier: kind.bundleID) != nil
    }

    /// Explicit user action only; the module itself never launches a player.
    func launch(_ kind: MediaPlayerKind) {
        guard let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: kind.bundleID) else { return }
        NSWorkspace.shared.openApplication(at: url, configuration: NSWorkspace.OpenConfiguration())
    }

    func openPlayerApp() {
        guard let p = player,
              let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: p.bundleID) else { return }
        NSWorkspace.shared.openApplication(at: url, configuration: NSWorkspace.OpenConfiguration())
    }

    // MARK: Live activity
    private func updateActivity(announce: Bool = false) {
        let center = LiveActivityCenter.shared
        let enabled = liveOn && hasTrack
        if !enabled, center.activities["media.track"] != nil { center.remove("media.track") }
        guard enabled, isPlaying else {
            if activityTrack != nil { center.remove("media") }
            activityTrack = nil
            activityArtwork = nil
            return
        }
        if activityTrack != trackKey || activityArtwork !== artwork {
            activityTrack = trackKey
            activityArtwork = artwork
            center.set(LiveActivity(id: "media", priority: 10,
                                    leading: AnyView(MediaArtworkThumb(image: artwork)),
                                    trailing: AnyView(MediaBars(playing: true, tint: Theme.orange)),
                                    hoverTrailing: AnyView(MediaHoverControls(module: self)),
                                    title: title_, subtitle: artist, symbol: "play.circle.fill"))
        }
        if announce {
            let line = artist.isEmpty ? title_ : "\(title_) – \(artist)"
            center.flash(LiveActivity(id: "media.track", priority: 110,
                                      leading: AnyView(MediaArtworkThumb(image: artwork)),
                                      trailing: AnyView(MediaBars(playing: true, tint: Theme.orange)),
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
            QuickAction(id: "media.shuffle", title: "Shuffle", symbol: "shuffle", keywords: ["random"],
                        isOn: { [weak self] in self?.shuffle ?? false }) { [weak self] in self?.toggleShuffle() },
            QuickAction(id: "media.open", title: "Open Player App", symbol: "arrow.up.forward.app", keywords: ["spotify", "music"]) { [weak self] in self?.openPlayerApp() },
        ]
    }
}

// MARK: - Lyrics store

enum MediaLyricsStore {
    @MainActor private static let memory: NSCache<NSString, NSString> = {
        let cache = NSCache<NSString, NSString>()
        cache.countLimit = 64
        return cache
    }()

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
        if let m = await MainActor.run(body: { memory.object(forKey: key as NSString).map { $0 as String } }) {
            return m.isEmpty ? nil : m
        }
        let file = dir.appendingPathComponent(fileName(key))
        if let s = try? String(contentsOf: file, encoding: .utf8) {
            await MainActor.run { memory.setObject(s as NSString, forKey: key as NSString) }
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
            await MainActor.run { memory.setObject(r as NSString, forKey: key as NSString) }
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
