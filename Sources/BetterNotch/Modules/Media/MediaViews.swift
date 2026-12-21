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
            HStack(spacing: 6) {
                Text(fmt(drag.map { $0 * module.duration } ?? pos)).font(.system(size: 9).monospacedDigit()).foregroundStyle(Theme.tertiary).frame(width: 30, alignment: .trailing)
                GeometryReader { g in
                    NotchBar(value: frac, tint: drag != nil ? Theme.accent : .white, height: drag != nil ? 6 : 4)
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
                .frame(height: 14)
                .accessibilityElement()
                .accessibilityLabel("Playback position")
                .accessibilityValue("\(fmt(pos)) of \(fmt(module.duration))")
                .accessibilityAdjustableAction { direction in
                    guard module.duration > 0 else { return }
                    let delta = 10 / module.duration
                    let base = module.currentPosition() / module.duration
                    module.seek(toFraction: direction == .increment ? base + delta : base - delta)
                }
                Text(fmt(module.duration)).font(.system(size: 9).monospacedDigit()).foregroundStyle(Theme.tertiary).frame(width: 30, alignment: .leading)
            }
        }
    }
}

private struct MediaLyricLineView: View {
    @ObservedObject var module: MediaModule
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    var body: some View {
        TimelineView(.animation(minimumInterval: 0.25, paused: !module.isPlaying || module.lyrics.isEmpty)) { _ in
            let idx = module.currentLyricIndex(at: module.currentPosition())
            Group {
                if let idx, !module.lyrics[idx].text.isEmpty {
                    Text(module.lyrics[idx].text).foregroundStyle(Theme.accent)
                } else if module.lyrics.isEmpty {
                    Text(module.lyricsStatus).foregroundStyle(Theme.tertiary)
                } else {
                    Text("♪").foregroundStyle(Theme.tertiary)
                }
            }
            .font(.system(size: 11, weight: .medium))
            .lineLimit(1)
            .frame(maxWidth: .infinity, alignment: .leading)
            .help(idx.map { module.lyrics[$0].text } ?? "")
            .animation(reduceMotion ? nil : .easeInOut(duration: 0.2), value: idx)
        }
    }
}

struct MediaNotchView: View {
    @ObservedObject var module: MediaModule
    @AppStorage(prefKey("media", "lyrics")) private var lyricsOn = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        if !module.hasTrack {
            HStack(spacing: 12) {
                Image(systemName: "music.note")
                    .font(.system(size: 22, weight: .semibold)).foregroundStyle(Theme.accent)
                    .frame(width: 52, height: 52)
                    .background(RoundedRectangle(cornerRadius: 14, style: .continuous).fill(Theme.card))
                    .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous).stroke(Theme.stroke, lineWidth: 0.5))
                VStack(alignment: .leading, spacing: 4) {
                    if module.automationDenied {
                        Text("Automation access needed").font(.system(size: 13, weight: .semibold))
                        Text("macOS blocked Better Notch from reading Spotify or Music. Allow it in System Settings › Privacy & Security › Automation.")
                            .font(.system(size: 11)).foregroundStyle(Theme.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                        Button("Open Automation settings") { Permissions.request(.automation) }
                            .buttonStyle(.borderedProminent).controlSize(.small)
                    } else {
                        Text("Nothing playing").font(.system(size: 13, weight: .semibold))
                        Text("Play something in Spotify or Apple Music and it shows up here.")
                            .font(.system(size: 11)).foregroundStyle(Theme.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                        HStack(spacing: 8) {
                            ForEach(MediaPlayerKind.allCases.filter(module.isInstalled), id: \.self) { kind in
                                Button { module.launch(kind) } label: {
                                    Label("Open \(kind.appName)", systemImage: kind == .spotify ? "dot.radiowaves.left.and.right" : "music.note")
                                        .font(.system(size: 11, weight: .medium))
                                }
                                .buttonStyle(.bordered).controlSize(.small)
                            }
                        }
                        .padding(.top, 4)
                    }
                }
                .frame(maxWidth: 340, alignment: .leading)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            HStack(spacing: 16) {
                artwork
                VStack(alignment: .leading, spacing: 5) {
                    HStack(alignment: .top) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(module.title_).font(.system(size: 15, weight: .semibold)).lineLimit(1).help(module.title_)
                            Text(module.artist).font(.system(size: 12, weight: .medium)).foregroundStyle(Theme.secondary).lineLimit(1).help(module.artist)
                            if !module.album.isEmpty {
                                Text(module.album).font(.system(size: 10)).foregroundStyle(Theme.tertiary).lineLimit(1).help(module.album)
                            }
                        }
                        .accessibilityElement(children: .combine)
                        Spacer(minLength: 8)
                        MediaBars(playing: module.isPlaying, tint: Theme.accent)
                    }
                    MediaScrubber(module: module)
                    controls
                    if lyricsOn { MediaLyricLineView(module: module) }
                }
            }
            .padding(.horizontal, 6)
        }
    }

    private var artwork: some View {
        ZStack {
            if let img = module.artwork {
                Image(nsImage: img).resizable().scaledToFill()
                    .frame(width: 110, height: 110).blur(radius: 24).opacity(0.7).scaleEffect(1.15)
                Image(nsImage: img).resizable().scaledToFill()
                    .frame(width: 110, height: 110)
                    .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
                    .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous).stroke(Color.white.opacity(0.1), lineWidth: 0.5))
                    .scaleEffect(module.isPlaying ? 1 : 0.94)
                    .animation(reduceMotion ? nil : .spring(response: 0.4, dampingFraction: 0.8), value: module.isPlaying)
            } else {
                RoundedRectangle(cornerRadius: 14, style: .continuous).fill(Theme.card).frame(width: 110, height: 110)
                Image(systemName: "music.note").font(.system(size: 30)).foregroundStyle(Theme.secondary)
            }
        }
        .frame(width: 110, height: 110)
        .contentShape(Rectangle())
        .onTapGesture { module.openPlayerApp() }
        .help("Open \(module.player?.appName ?? "player")")
        .accessibilityElement()
        .accessibilityLabel("Artwork for \(module.title_)")
        .accessibilityAddTraits(.isButton)
        .accessibilityAction { module.openPlayerApp() }
    }

    private var controls: some View {
        HStack(spacing: 8) {
            NotchIconButton(symbol: "shuffle", size: 24, help: module.shuffle ? "Shuffle on" : "Shuffle off", tint: module.shuffle ? Theme.accent : Theme.secondary) { module.toggleShuffle() }
                .accessibilityLabel("Shuffle").accessibilityValue(module.shuffle ? "On" : "Off")
            NotchIconButton(symbol: "backward.fill", size: 28, help: "Previous track") { module.previous() }
                .accessibilityLabel("Previous track")
            Button { module.togglePlay() } label: {
                Image(systemName: module.isPlaying ? "pause.fill" : "play.fill")
                    .font(.system(size: 14, weight: .bold)).foregroundStyle(.black)
                    .frame(width: 34, height: 34).background(Circle().fill(Color.white))
            }
            .buttonStyle(.plain)
            .help(module.isPlaying ? "Pause" : "Play")
            .accessibilityLabel(module.isPlaying ? "Pause" : "Play")
            NotchIconButton(symbol: "forward.fill", size: 28, help: "Next track") { module.next() }
                .accessibilityLabel("Next track")
            NotchIconButton(symbol: module.repeatMode == 2 ? "repeat.1" : "repeat", size: 24,
                            help: ["Repeat off", "Repeat all", "Repeat one"][min(max(module.repeatMode, 0), 2)],
                            tint: module.repeatMode == 0 ? Theme.secondary : Theme.accent) { module.cycleRepeat() }
                .accessibilityLabel("Repeat").accessibilityValue(["Off", "All", "One"][min(max(module.repeatMode, 0), 2)])
            Spacer(minLength: 6)
            Image(systemName: "speaker.fill").font(.system(size: 9)).foregroundStyle(Theme.tertiary)
            Slider(value: Binding(get: { module.volume }, set: { module.setVolume($0) }), in: 0...100)
                .controlSize(.mini).frame(minWidth: 44, idealWidth: 80, maxWidth: 80).tint(Theme.accent)
                .accessibilityLabel("Player volume")
            NotchIconButton(symbol: "arrow.up.forward.app", size: 24, help: "Open \(module.player?.appName ?? "player")") { module.openPlayerApp() }
                .accessibilityLabel("Open \(module.player?.appName ?? "player")")
        }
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
                        Text(module.title_).font(.system(size: 11, weight: .semibold)).lineLimit(1).help(module.title_)
                        Text(module.artist).font(.system(size: 10)).foregroundStyle(Theme.secondary).lineLimit(1).help(module.artist)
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
