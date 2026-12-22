import SwiftUI
import AppKit

/// Decorative bar animation: not driven by real audio levels, it only animates while playing.
struct MediaBars: View {
    var playing: Bool
    var tint: Color
    var count = 5
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    var body: some View {
        TimelineView(.animation(minimumInterval: 1.0 / 24, paused: !playing || reduceMotion)) { ctx in
            let t = reduceMotion ? 0 : ctx.date.timeIntervalSinceReferenceDate
            HStack(alignment: .center, spacing: 2.5) {
                ForEach(0..<count, id: \.self) { n in
                    let phase = Double(n) * 1.7
                    let h = playing ? (reduceMotion ? 0.55 : 0.3 + 0.7 * abs(sin(t * (2.2 + Double(n) * 0.55) + phase))) : 0.2
                    Capsule().fill(tint).frame(width: 3, height: max(3, 20 * h))
                }
            }
            .frame(height: 22)
        }
        .accessibilityHidden(true)
    }
}

struct MediaArtworkThumb: View {
    var image: NSImage?
    var body: some View {
        Group {
            if let image {
                Image(nsImage: image).resizable().scaledToFill()
            } else {
                ZStack { Theme.card; Image(systemName: "music.note").font(.system(size: 12)).foregroundStyle(Theme.secondary) }
            }
        }
        .frame(width: 26, height: 26)
        .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
        .accessibilityHidden(true)
    }
}

private struct MediaScrubber: View {
    @ObservedObject var module: MediaModule
    @State private var drag: Double?
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private func fmt(_ s: Double) -> String {
        let n = Int(max(0, s)); return String(format: "%d:%02d", n / 60, n % 60)
    }

    var body: some View {
        TimelineView(.animation(minimumInterval: 0.25, paused: !module.isPlaying)) { _ in
            let pos = module.currentPosition()
            let frac = drag ?? (module.duration > 0 ? pos / module.duration : 0)
            VStack(spacing: 1) {
                GeometryReader { g in
                    NotchBar(value: frac, tint: .white, height: drag != nil ? 6 : 4)
                        .frame(maxHeight: .infinity)
                        .animation(reduceMotion ? nil : .easeOut(duration: 0.12), value: drag != nil)
                        .contentShape(Rectangle())
                        .gesture(DragGesture(minimumDistance: 0)
                            .onChanged { guard module.duration > 0, g.size.width > 0 else { return }
                                drag = min(max($0.location.x / g.size.width, 0), 1) }
                            .onEnded { v in
                                defer { drag = nil }
                                guard module.duration > 0, g.size.width > 0 else { return }
                                module.seek(toFraction: min(max(v.location.x / g.size.width, 0), 1))
                            })
                }
                .frame(height: 12)
                .accessibilityElement()
                .accessibilityLabel("Playback position")
                .accessibilityValue("\(fmt(pos)) of \(fmt(module.duration))")
                .accessibilityAdjustableAction { direction in
                    guard module.duration > 0 else { return }
                    let delta = 10 / module.duration
                    let base = module.currentPosition() / module.duration
                    module.seek(toFraction: direction == .increment ? base + delta : base - delta)
                }
                HStack {
                    Text(fmt(drag.map { $0 * module.duration } ?? pos))
                    Spacer()
                    Text(fmt(module.duration))
                }
                .font(.system(size: 9, weight: .medium).monospacedDigit()).foregroundStyle(Theme.tertiary)
            }
        }
    }
}

// MARK: Lyrics

private struct MediaLyricsPane: View {
    @ObservedObject var module: MediaModule
    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            NotchLabel(text: "Lyrics")
            if module.lyrics.isEmpty {
                Text(module.lyricsStatus.isEmpty ? "No synced lyrics" : module.lyricsStatus)
                    .font(.system(size: 12, weight: .medium)).foregroundStyle(Theme.tertiary)
                Spacer(minLength: 0)
            } else {
                TimelineView(.animation(minimumInterval: 0.25, paused: !module.isPlaying)) { _ in
                    MediaLyricsScroller(lines: module.lyrics, index: module.currentLyricIndex(at: module.currentPosition()))
                }
            }
        }
    }
}

private struct MediaLyricsScroller: View {
    let lines: [MediaLyricLine]
    let index: Int?
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        let cur = index ?? -1
        ScrollViewReader { proxy in
            ScrollView(.vertical, showsIndicators: false) {
                LazyVStack(alignment: .leading, spacing: 8) {
                    ForEach(lines.indices, id: \.self) { i in
                        let d = abs(i - cur)
                        Text(lines[i].text.isEmpty ? "♪" : lines[i].text)
                            .font(.system(size: d == 0 ? 17 : 13, weight: d == 0 ? .bold : .semibold))
                            .foregroundStyle(d == 0 ? Color.white : Color.white.opacity(d == 1 ? 0.4 : 0.22))
                            .fixedSize(horizontal: false, vertical: true)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .id(i)
                    }
                    Color.clear.frame(height: 90)
                }
                .animation(reduceMotion ? nil : .easeInOut(duration: 0.3), value: cur)
            }
            .mask(LinearGradient(stops: [.init(color: .clear, location: 0), .init(color: .black, location: 0.12),
                                         .init(color: .black, location: 0.78), .init(color: .clear, location: 1)],
                                 startPoint: .top, endPoint: .bottom))
            .onAppear { proxy.scrollTo(max(cur - 1, 0), anchor: .top) }
            .onChange(of: cur) { _, new in
                let target = max(new - 1, 0)
                if reduceMotion { proxy.scrollTo(target, anchor: .top) }
                else { withAnimation(.easeInOut(duration: 0.45)) { proxy.scrollTo(target, anchor: .top) } }
            }
        }
    }
}

// MARK: Ambient background

private struct MediaAmbientView: View {
    let style: String
    let tint: Color
    let playing: Bool

    var body: some View {
        TimelineView(.animation(minimumInterval: 1.0 / 20, paused: !playing)) { ctx in
            let t = ctx.date.timeIntervalSinceReferenceDate
            Canvas { gc, size in
                switch style {
                case "waves":
                    for k in 0..<3 {
                        var p = Path()
                        let base = size.height * (0.62 + 0.12 * Double(k))
                        let amp = 10.0 + 5.0 * Double(k)
                        p.move(to: CGPoint(x: 0, y: size.height))
                        var x: CGFloat = 0
                        while x <= size.width + 6 {
                            let y = base + amp * sin(Double(x) / Double(size.width) * .pi * (3 + Double(k)) + t * (0.8 + 0.3 * Double(k)))
                            p.addLine(to: CGPoint(x: x, y: y))
                            x += 6
                        }
                        p.addLine(to: CGPoint(x: size.width + 6, y: size.height))
                        p.closeSubpath()
                        gc.fill(p, with: .color(tint.opacity(0.16)))
                    }
                case "pulse":
                    let center = CGPoint(x: 70, y: size.height * 0.45)
                    let maxR = max(size.width, size.height) * 0.7
                    for k in 0..<3 {
                        let p = (t * 0.25 + Double(k) / 3).truncatingRemainder(dividingBy: 1)
                        let r = CGFloat(p) * maxR
                        let rect = CGRect(x: center.x - r, y: center.y - r, width: r * 2, height: r * 2)
                        gc.fill(Path(ellipseIn: rect), with: .color(tint.opacity(0.07 * (1 - p))))
                        gc.stroke(Path(ellipseIn: rect), with: .color(tint.opacity(0.35 * (1 - p))), lineWidth: 1.5)
                    }
                default:
                    let n = 56
                    let w = size.width / CGFloat(n)
                    for i in 0..<n {
                        let v = 0.2 + 0.8 * abs(sin(t * (1.1 + Double(i % 7) * 0.21) + Double(i) * 0.9))
                        let h = CGFloat(v) * size.height * 0.55
                        let r = CGRect(x: CGFloat(i) * w + w * 0.22, y: size.height - h, width: w * 0.56, height: h)
                        gc.fill(Path(roundedRect: r, cornerRadius: w * 0.28), with: .color(tint.opacity(0.22)))
                    }
                }
            }
        }
        .mask(LinearGradient(colors: [.clear, .black], startPoint: .top, endPoint: .bottom))
        .accessibilityHidden(true)
    }
}

// MARK: Header pieces

@MainActor private enum MediaIcons {
    private static var cache: [String: NSImage] = [:]
    static func icon(_ kind: MediaPlayerKind) -> NSImage? {
        if let c = cache[kind.bundleID] { return c }
        guard let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: kind.bundleID) else { return nil }
        let img = NSWorkspace.shared.icon(forFile: url.path)
        img.size = NSSize(width: 14, height: 14)
        cache[kind.bundleID] = img
        return img
    }
}

private struct MediaPlayerChip: View {
    let kind: MediaPlayerKind
    let action: () -> Void
    @State private var hover = false
    var body: some View {
        Button(action: action) {
            HStack(spacing: 4) {
                if let icon = MediaIcons.icon(kind) { Image(nsImage: icon).resizable().frame(width: 12, height: 12) }
                Text(kind.appName).font(.system(size: 10, weight: .semibold)).lineLimit(1)
            }
            .foregroundStyle(.white)
            .padding(.horizontal, 8).frame(height: 20)
            .background(Capsule().fill(hover ? Theme.cardHover : Theme.card))
            .contentShape(Capsule())
        }
        .buttonStyle(.plain).onHover { hover = $0 }
        .notchHelp("Open \(kind.appName)")
    }
}

private struct MediaOutputPanel: View {
    @ObservedObject var module: MediaModule
    let close: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .top) {
                VStack(alignment: .leading, spacing: 1) {
                    Text("Audio Output").font(.system(size: 12, weight: .bold))
                    Text("Select where sound plays").font(.system(size: 9)).foregroundStyle(Theme.secondary)
                }
                Spacer()
                NotchIconButton(symbol: "xmark", size: 20, help: "Close", action: close)
            }
            if let mixer = ModuleRegistry.shared.module("mixer") as? MixerModule, ModuleRegistry.shared.isEnabled("mixer") {
                MixerDeviceList(module: mixer, direction: .output, compact: true).frame(height: 92)
            } else {
                Text("Turn on the Sound module in Settings to switch outputs here.")
                    .font(.system(size: 10)).foregroundStyle(Theme.secondary).fixedSize(horizontal: false, vertical: true)
            }
            if module.hasTrack {
                HStack(spacing: 6) {
                    Image(systemName: "speaker.fill").font(.system(size: 9)).foregroundStyle(Theme.tertiary)
                    Slider(value: Binding(get: { module.volume }, set: { module.setVolume($0) }), in: 0...100)
                        .controlSize(.mini).tint(.white)
                        .accessibilityLabel("Player volume")
                    Image(systemName: "speaker.wave.3.fill").font(.system(size: 9)).foregroundStyle(Theme.tertiary)
                }
                Text("\(module.player?.appName ?? "Player") volume").font(.system(size: 9)).foregroundStyle(Theme.tertiary)
            }
        }
        .padding(12)
        .frame(width: 310)
        .background(RoundedRectangle(cornerRadius: 16, style: .continuous).fill(Color(white: 0.08)))
        .overlay(RoundedRectangle(cornerRadius: 16, style: .continuous).stroke(Color.white.opacity(0.12), lineWidth: 0.5))
        .shadow(color: .black.opacity(0.5), radius: 14, y: 6)
    }
}

// MARK: Main view

struct MediaNotchView: View {
    @ObservedObject var module: MediaModule
    @AppStorage(prefKey("media", "lyrics")) private var lyricsOn = false
    @AppStorage(prefKey("media", "ambient")) private var ambientOn = true
    @AppStorage(prefKey("media", "bgStyle")) private var bgStyle = "equalizer"
    @State private var showOutput = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var tint: Color { module.tint.map { Color(nsColor: $0) } ?? Theme.orange }

    var body: some View {
        ZStack(alignment: .topLeading) {
            if ambientOn, bgStyle != "off", !reduceMotion, module.hasTrack {
                MediaAmbientView(style: bgStyle, tint: tint, playing: module.isPlaying)
                    .padding(.horizontal, -20).allowsHitTesting(false)
            }
            VStack(spacing: 8) {
                header
                if module.hasTrack { player } else { emptyState }
            }
            if showOutput {
                MediaOutputPanel(module: module) { showOutput = false }
                    .padding(.top, 30).padding(.leading, 40)
                    .transition(.opacity)
            }
        }
        .animation(reduceMotion ? nil : .easeOut(duration: 0.15), value: showOutput)
    }

    // MARK: Header

    private var header: some View {
        NotchHeader("Media") {
            if let kind = module.player { MediaPlayerChip(kind: kind) { module.openPlayerApp() } }
        } trailing: {
            NotchIconButton(symbol: "arrow.clockwise", size: 24, help: "Refresh") { module.refresh() }
            if module.hasTrack {
                NotchIconButton(symbol: "text.bubble", size: 24, help: lyricsOn ? "Hide lyrics" : "Show synced lyrics",
                                tint: lyricsOn ? Theme.blue : .white) {
                    lyricsOn.toggle()
                    if lyricsOn { module.refresh() }
                }
                NotchIconButton(symbol: ambientOn ? "eye" : "eye.slash", size: 24,
                                help: ambientOn ? "Hide background animation" : "Show background animation",
                                tint: ambientOn ? Theme.blue : .white) { ambientOn.toggle() }
                NotchIconButton(symbol: "hifispeaker", size: 24, help: "Audio output",
                                tint: showOutput ? Theme.blue : .white) { showOutput.toggle() }
                Menu {
                    Picker("Background animation", selection: $bgStyle) {
                        Text("Equalizer").tag("equalizer")
                        Text("Waves").tag("waves")
                        Text("Pulse").tag("pulse")
                        Text("Off").tag("off")
                    }
                    .pickerStyle(.inline)
                } label: {
                    Image(systemName: "waveform")
                        .font(.system(size: 11, weight: .semibold)).foregroundStyle(.white)
                        .frame(width: 24, height: 24).background(Circle().fill(Theme.card))
                }
                .menuStyle(.button).buttonStyle(.plain).menuIndicator(.hidden).fixedSize()
                .notchHelp("Background animation")
                .accessibilityLabel("Background animation")
            }
        }
    }

    // MARK: Player

    private var player: some View {
        HStack(alignment: .top, spacing: 18) {
            VStack(alignment: .leading, spacing: 8) {
                HStack(alignment: .top, spacing: 14) {
                    artwork
                    VStack(alignment: .leading, spacing: 3) {
                        Text(module.title_).font(.system(size: 15, weight: .bold)).lineLimit(2)
                            .fixedSize(horizontal: false, vertical: true).notchHelp(module.title_)
                        Text([module.artist, module.album].filter { !$0.isEmpty }.joined(separator: " · "))
                            .font(.system(size: 10, weight: .medium)).foregroundStyle(Theme.secondary).lineLimit(2)
                            .notchHelp([module.artist, module.album].filter { !$0.isEmpty }.joined(separator: " · "))
                    }
                    .accessibilityElement(children: .combine)
                    Spacer(minLength: 0)
                }
                MediaScrubber(module: module)
                controls
            }
            .frame(maxWidth: lyricsOn ? 330 : 440, alignment: .leading)
            if lyricsOn {
                MediaLyricsPane(module: module).frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            } else {
                Spacer(minLength: 0)
            }
        }
        .padding(.horizontal, 4)
    }

    private var emptyState: some View {
        HStack(spacing: 12) {
            Image(systemName: "music.note")
                .font(.system(size: 22, weight: .semibold)).foregroundStyle(Theme.orange)
                .frame(width: 52, height: 52)
                .background(RoundedRectangle(cornerRadius: 14, style: .continuous).fill(Theme.card))
            VStack(alignment: .leading, spacing: 4) {
                if module.automationDenied {
                    Text("Automation access needed").font(.system(size: 13, weight: .semibold))
                    Text("macOS blocked Better Notch from reading Spotify or Music. Allow it in System Settings › Privacy & Security › Automation.")
                        .font(.system(size: 11)).foregroundStyle(Theme.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                    NotchPillButton(title: "Open Automation settings") { Permissions.request(.automation) }.padding(.top, 2)
                } else {
                    Text("Nothing playing").font(.system(size: 13, weight: .semibold))
                    Text("Play something in Spotify or Apple Music and it shows up here.")
                        .font(.system(size: 11)).foregroundStyle(Theme.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                    HStack(spacing: 8) {
                        ForEach(MediaPlayerKind.allCases.filter(module.isInstalled), id: \.self) { kind in
                            NotchPillButton(title: "Open \(kind.appName)", symbol: kind == .spotify ? "dot.radiowaves.left.and.right" : "music.note", prominent: false) { module.launch(kind) }
                        }
                    }
                    .padding(.top, 2)
                }
            }
            .frame(maxWidth: 360, alignment: .leading)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var artwork: some View {
        ZStack {
            if let img = module.artwork {
                Image(nsImage: img).resizable().scaledToFill()
                    .frame(width: 92, height: 92).blur(radius: 22).opacity(0.6).scaleEffect(1.12)
                Image(nsImage: img).resizable().scaledToFill()
                    .frame(width: 92, height: 92)
                    .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
                    .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous).stroke(Color.white.opacity(0.1), lineWidth: 0.5))
                    .scaleEffect(module.isPlaying ? 1 : 0.94)
                    .animation(reduceMotion ? nil : .spring(response: 0.4, dampingFraction: 0.8), value: module.isPlaying)
            } else {
                RoundedRectangle(cornerRadius: 14, style: .continuous).fill(Theme.card).frame(width: 92, height: 92)
                Image(systemName: "music.note").font(.system(size: 28)).foregroundStyle(Theme.secondary)
            }
        }
        .frame(width: 92, height: 92)
        .contentShape(Rectangle())
        .onTapGesture { module.openPlayerApp() }
        .notchHelp("Open \(module.player?.appName ?? "player")")
        .accessibilityElement()
        .accessibilityLabel("Artwork for \(module.title_)")
        .accessibilityAddTraits(.isButton)
        .accessibilityAction { module.openPlayerApp() }
    }

    private var controls: some View {
        HStack(spacing: 0) {
            transportButton("shuffle", size: 13, tint: module.shuffle ? Theme.blue : Theme.secondary,
                            help: module.shuffle ? "Shuffle on" : "Shuffle off") { module.toggleShuffle() }
                .accessibilityValue(module.shuffle ? "On" : "Off")
            Spacer()
            transportButton("backward.fill", size: 17, help: "Previous track") { module.previous() }
            Spacer()
            transportButton(module.isPlaying ? "pause.fill" : "play.fill", size: 24, help: module.isPlaying ? "Pause" : "Play") { module.togglePlay() }
            Spacer()
            transportButton("forward.fill", size: 17, help: "Next track") { module.next() }
            Spacer()
            transportButton(module.repeatMode == 2 ? "repeat.1" : "repeat", size: 13,
                            tint: module.repeatMode == 0 ? Theme.secondary : Theme.blue,
                            help: ["Repeat off", "Repeat all", "Repeat one"][min(max(module.repeatMode, 0), 2)]) { module.cycleRepeat() }
                .accessibilityValue(["Off", "All", "One"][min(max(module.repeatMode, 0), 2)])
            Spacer()
            transportButton("airplayaudio", size: 13, tint: showOutput ? Theme.blue : Theme.secondary, help: "Audio output") { showOutput.toggle() }
        }
        .padding(.horizontal, 4)
    }

    private func transportButton(_ symbol: String, size: CGFloat, tint: Color = .white, help: String,
                                 action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol).font(.system(size: size, weight: .bold)).foregroundStyle(tint)
                .frame(width: 30, height: 30).contentShape(Rectangle())
        }
        .buttonStyle(.plain).notchHelp(help).accessibilityLabel(help)
    }
}

struct MediaWidgetView: View {
    @ObservedObject var module: MediaModule
    var body: some View {
        if module.hasTrack {
            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 6) {
                    MediaArtworkThumb(image: module.artwork)
                    VStack(alignment: .leading, spacing: 1) {
                        Text(module.title_).font(.system(size: 11, weight: .semibold)).lineLimit(1).notchHelp(module.title_)
                        Text(module.artist).font(.system(size: 10)).foregroundStyle(Theme.secondary).lineLimit(1).notchHelp(module.artist)
                    }
                }
                Spacer(minLength: 0)
                HStack(spacing: 8) {
                    NotchIconButton(symbol: "backward.fill", size: 22, help: "Previous track") { module.previous() }
                        .accessibilityLabel("Previous track")
                    NotchIconButton(symbol: module.isPlaying ? "pause.fill" : "play.fill", size: 26, help: module.isPlaying ? "Pause" : "Play") { module.togglePlay() }
                        .accessibilityLabel(module.isPlaying ? "Pause" : "Play")
                    NotchIconButton(symbol: "forward.fill", size: 22, help: "Next track") { module.next() }
                        .accessibilityLabel("Next track")
                }
            }
        } else {
            VStack(spacing: 5) {
                Image(systemName: "music.note").font(.system(size: 16, weight: .semibold)).foregroundStyle(Theme.accent)
                    .frame(width: 36, height: 36).background(Circle().fill(Theme.card))
                Text("Nothing playing").font(.system(size: 11, weight: .medium)).foregroundStyle(Theme.secondary)
                Text(module.automationDenied ? "Allow Automation in Settings" : "Spotify · Music")
                    .font(.system(size: 9)).foregroundStyle(Theme.tertiary).lineLimit(2).multilineTextAlignment(.center)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }
}

struct MediaSettingsView: View {
    @AppStorage(prefKey("media", "source")) private var source = "auto"
    @AppStorage(prefKey("media", "lyrics")) private var lyrics = false
    @AppStorage(prefKey("media", "liveActivity")) private var live = true
    var body: some View {
        Form {
            Section("Player") {
                Picker("Source", selection: $source) {
                    Text("Automatic").tag("auto")
                    Text("Spotify").tag("spotify")
                    Text("Apple Music").tag("music")
                }
                Toggle("Show live activity while playing", isOn: $live)
            }
            Section("Lyrics") {
                Toggle("Show synced lyrics", isOn: $lyrics)
                Text("Looks up lyrics on lrclib.net by sending the track title, artist, album and length. Results are cached on this Mac. Off by default.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            Section("Permissions") {
                Text("Better Notch never launches Spotify or Music on its own; it only reads them while they are already running (the “Open” buttons start them when you click). The first time, macOS asks to allow Automation. If you declined, enable it in System Settings › Privacy & Security › Automation.")
                    .font(.caption).foregroundStyle(.secondary)
                Button("Open Automation settings") { Permissions.request(.automation) }
            }
        }
        .formStyle(.grouped)
    }
}

/// Compact prev / play-pause / next shown while hovering the collapsed media strip.
struct MediaHoverControls: View {
    @ObservedObject var module: MediaModule
    var body: some View {
        HStack(spacing: 10) {
            button("backward.fill", "Previous track") { module.previous() }
            button(module.isPlaying ? "pause.fill" : "play.fill", module.isPlaying ? "Pause" : "Play") { module.togglePlay() }
            button("forward.fill", "Next track") { module.next() }
        }
    }
    private func button(_ symbol: String, _ label: String, _ action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol).font(.system(size: 11, weight: .bold)).foregroundStyle(.white)
                .frame(width: 22, height: 24).contentShape(Rectangle())
        }
        .buttonStyle(.plain).accessibilityLabel(label).notchHelp(label)
    }
}
