import AppIntents
import SwiftUI
import UIKit
import WidgetKit

// Home-screen player widget, modelled on the CodaTweak widget design
// (small/medium/large, spinning vinyl while playing, full-bleed cover
// while paused, prev/next buttons, tap zones, cover-tinted background,
// current lyric line) but implemented natively with WidgetKit.
//
// State arrives through the App Group written by WidgetBridge in the app;
// buttons write a pending command back through the same group and post a
// Darwin notification the app listens for. Settings (lyrics toggle,
// per-family rotation speed, medium square cover, background mode) are
// written by the app's settings page into the same group defaults.

private let appGroupID = "group.wow.caicai.coda"
private let commandNotification = "wow.caicai.coda.widget.command"
/// Playing state older than this is treated as "app was killed": the
/// app heartbeats the timestamp every 20 s while playing.
private let staleAfter: TimeInterval = 45

struct PlayerEntry: TimelineEntry {
    let date: Date
    var title: String = ""
    var artist: String = ""
    var album: String = ""
    var isPlaying: Bool = false
    var cover: UIImage?
    var lyricLine: String?
    /// Vinyl rotation in degrees at `date`.
    var rotation: Double = 0
    var rotationOff: Bool = false
    var mediumSquareCover: Bool = true
    var backgroundMode: Int = 3 // 0 system, 1 dark, 2 light, 3 tinted

    var hasTrack: Bool { !title.isEmpty }
}

struct PlayerProvider: TimelineProvider {
    func placeholder(in context: Context) -> PlayerEntry {
        PlayerEntry(date: Date(), title: "Coda", artist: "点按打开播放器")
    }

    func getSnapshot(in context: Context, completion: @escaping (PlayerEntry) -> Void) {
        completion(loadEntry(at: Date(), family: context.family))
    }

    func getTimeline(in context: Context, completion: @escaping (Timeline<PlayerEntry>) -> Void) {
        let now = Date()
        let base = loadEntry(at: now, family: context.family)
        guard base.isPlaying else {
            completion(Timeline(entries: [base], policy: .never))
            return
        }
        // While playing, step entries so the vinyl turns and the lyric
        // line advances. 4 s steps for ~3 minutes stays well inside the
        // widget reload budget; the app also reloads on every state
        // change. Entries past the staleness horizon render as paused,
        // so killing the app flips the widget back on its own.
        var entries: [PlayerEntry] = []
        for step in 0..<45 {
            entries.append(loadEntry(at: now.addingTimeInterval(Double(step) * 4),
                                     family: context.family))
        }
        completion(Timeline(entries: entries, policy: .atEnd))
    }

    /// Seconds per revolution per family/speed (CodaTweak reference
    /// values); nil means rotation off.
    private func rotationPeriod(family: WidgetFamily, defaults: UserDefaults?) -> Double? {
        let key: String
        let normal: Double
        let fast: Double
        let fallback: Int
        switch family {
        case .systemMedium: key = "medium"; normal = 50; fast = 30; fallback = 0
        case .systemLarge: key = "large"; normal = 150; fast = 120; fallback = 1
        default: key = "small"; normal = 60; fast = 45; fallback = 1
        }
        let speed = defaults?.object(forKey: "widget.settings.rotation.\(key)") as? Int ?? fallback
        switch speed {
        case 1: return normal
        case 2: return fast
        default: return nil
        }
    }

    private func loadEntry(at date: Date, family: WidgetFamily) -> PlayerEntry {
        let defaults = UserDefaults(suiteName: appGroupID)
        var entry = PlayerEntry(date: date)
        entry.title = defaults?.string(forKey: "widget.title") ?? ""
        entry.artist = defaults?.string(forKey: "widget.artist") ?? ""
        entry.album = defaults?.string(forKey: "widget.album") ?? ""
        entry.mediumSquareCover =
            defaults?.object(forKey: "widget.settings.mediumSquare") as? Bool ?? true
        entry.backgroundMode =
            defaults?.object(forKey: "widget.settings.background") as? Int ?? 3
        let period = rotationPeriod(family: family, defaults: defaults)
        entry.rotationOff = period == nil

        if let container = FileManager.default
            .containerURL(forSecurityApplicationGroupIdentifier: appGroupID) {
            let coverURL = container.appendingPathComponent("widget-cover.jpg")
            if let data = try? Data(contentsOf: coverURL) {
                entry.cover = UIImage(data: data)
            }
        }

        let updatedAt = defaults?.double(forKey: "widget.updatedAt") ?? 0
        let fresh = date.timeIntervalSince1970 - updatedAt < staleAfter
        entry.isPlaying = (defaults?.bool(forKey: "widget.isPlaying") ?? false) && fresh

        if entry.isPlaying {
            let position = defaults?.double(forKey: "widget.position") ?? 0
            let elapsed = max(0, date.timeIntervalSince1970 - updatedAt)
            let playbackTime = position + elapsed
            if let period {
                entry.rotation =
                    (playbackTime.truncatingRemainder(dividingBy: period) / period) * 360
            }
            if defaults?.bool(forKey: "widget.settings.lyrics") ?? false {
                entry.lyricLine = lyricLine(at: playbackTime, defaults: defaults)
            }
        }
        return entry
    }

    private func lyricLine(at time: TimeInterval, defaults: UserDefaults?) -> String? {
        guard let data = defaults?.data(forKey: "widget.lyrics"),
              let raw = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]]
        else { return nil }
        var current: String?
        for line in raw {
            guard let t = line["t"] as? Double, let s = line["s"] as? String else { continue }
            if t <= time { current = s } else { break }
        }
        return current
    }
}

// MARK: - Intents

private func sendCommand(_ command: String) {
    let defaults = UserDefaults(suiteName: appGroupID)
    defaults?.set(command, forKey: "widget.command")
    defaults?.set(Date().timeIntervalSince1970, forKey: "widget.commandAt")
    CFNotificationCenterPostNotification(
        CFNotificationCenterGetDarwinNotifyCenter(),
        CFNotificationName(commandNotification as CFString), nil, nil, true)
}

struct WidgetToggleIntent: AppIntent {
    static var title: LocalizedStringResource { "播放/暂停" }
    func perform() async throws -> some IntentResult {
        sendCommand("toggle")
        return .result()
    }
}

struct WidgetNextIntent: AppIntent {
    static var title: LocalizedStringResource { "下一首" }
    func perform() async throws -> some IntentResult {
        sendCommand("next")
        return .result()
    }
}

struct WidgetPreviousIntent: AppIntent {
    static var title: LocalizedStringResource { "上一首" }
    func perform() async throws -> some IntentResult {
        sendCommand("previous")
        return .result()
    }
}

/// Cover-zone tap: open the app (now-playing deep link handles routing)
/// without touching playback.
struct WidgetOpenIntent: AppIntent {
    static var title: LocalizedStringResource { "打开 Coda" }
    static var openAppWhenRun: Bool { true }
    func perform() async throws -> some IntentResult { .result() }
}

/// Medium paused whole-widget tap: open the app and resume playback.
/// The command is consumed on launch (fresh < 30 s) or immediately if
/// the app process is still alive.
struct WidgetOpenPlayIntent: AppIntent {
    static var title: LocalizedStringResource { "打开并播放" }
    static var openAppWhenRun: Bool { true }
    func perform() async throws -> some IntentResult {
        sendCommand("play")
        return .result()
    }
}

// MARK: - Views

struct PlayerWidgetView: View {
    @Environment(\.widgetFamily) private var family
    @Environment(\.colorScheme) private var colorScheme
    let entry: PlayerEntry

    /// White text on tinted/dark backgrounds, adaptive otherwise.
    private var foreground: Color {
        switch entry.backgroundMode {
        case 1, 3: return entry.cover == nil && entry.backgroundMode == 3 ? .primary : .white
        case 2: return .black
        default: return .primary
        }
    }

    var body: some View {
        tapZones
            .foregroundStyle(foreground)
            .modifier(WidgetBackground(entry: entry, colorScheme: colorScheme))
    }

    /// Tap zones (iOS 17+ buttons; iOS 16 falls back to whole-widget
    /// open): cover zone opens the app, everywhere else toggles
    /// play/pause, and the prev/next/play buttons sit above both.
    /// Medium paused is one whole open-and-play zone.
    @ViewBuilder
    private var tapZones: some View {
        if #available(iOS 17.0, *) {
            GeometryReader { geo in
                ZStack {
                    // Bottom layer: play/pause everywhere…
                    Button(intent: WidgetToggleIntent()) {
                        Color.clear.contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    content
                        .allowsHitTesting(false)
                    // …cover zone above it opens the app…
                    coverZoneButton(size: geo.size)
                    // …and the transport buttons above both.
                    controlsOverlay(size: geo.size)
                }
            }
        } else {
            content.widgetURL(URL(string: "coda://nowplaying"))
        }
    }

    @available(iOS 17.0, *)
    @ViewBuilder
    private func coverZoneButton(size: CGSize) -> some View {
        if family == .systemMedium && !entry.isPlaying {
            // Medium paused: whole widget opens and resumes.
            Button(intent: WidgetOpenPlayIntent()) {
                Color.clear.contentShape(Rectangle())
            }
            .buttonStyle(.plain)
        } else {
            // Small/large: full-width band above the vinyl-circle chord
            // (approx. top 60 %); medium: left cover column.
            let width = family == .systemMedium ? size.width * 0.42 : size.width
            let height = family == .systemMedium ? size.height : size.height * 0.60
            Button(intent: WidgetOpenIntent()) {
                Color.clear.contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .frame(width: width, height: height)
            .position(x: width / 2, y: height / 2)
        }
    }

    @available(iOS 17.0, *)
    private func controlsOverlay(size: CGSize) -> some View {
        VStack {
            Spacer()
            controls(compact: family == .systemSmall)
                .padding(.bottom, family == .systemSmall ? 8 : 12)
        }
        .frame(width: size.width, height: size.height)
    }

    @ViewBuilder
    private var content: some View {
        switch family {
        case .systemMedium:
            mediumLayout
        case .systemLarge:
            largeLayout
        default:
            smallLayout
        }
    }

    // Small: vinyl (playing) or full cover (paused), title below.
    private var smallLayout: some View {
        VStack(spacing: 6) {
            coverArt(size: 92)
            VStack(spacing: 1) {
                Text(entry.hasTrack ? entry.title : "Coda")
                    .font(.caption.weight(.semibold))
                    .lineLimit(1)
                Text(subtitle)
                    .font(.caption2)
                    .opacity(0.75)
                    .lineLimit(1)
            }
            Spacer(minLength: 22)
        }
        .padding(10)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    // Medium: art on the left, title/lyric and controls on the right.
    private var mediumLayout: some View {
        HStack(spacing: 12) {
            coverArt(size: 118)
            VStack(alignment: .leading, spacing: 4) {
                Text(entry.hasTrack ? entry.title : "Coda")
                    .font(.headline)
                    .lineLimit(1)
                if let lyric = entry.lyricLine, entry.isPlaying {
                    Text(lyric)
                        .font(.subheadline)
                        .opacity(0.8)
                        .lineLimit(2)
                } else {
                    Text(entry.hasTrack ? entry.artist : "点按打开播放器")
                        .font(.subheadline)
                        .opacity(0.8)
                        .lineLimit(1)
                    if entry.hasTrack, !entry.album.isEmpty {
                        Text(entry.album)
                            .font(.caption)
                            .opacity(0.6)
                            .lineLimit(1)
                    }
                }
                Spacer(minLength: 22)
            }
            Spacer(minLength: 0)
        }
        .padding(14)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
    }

    // Large: big art, title, lyric line, controls.
    private var largeLayout: some View {
        VStack(spacing: 10) {
            coverArt(size: 190)
            VStack(spacing: 2) {
                Text(entry.hasTrack ? entry.title : "Coda")
                    .font(.title3.weight(.semibold))
                    .lineLimit(1)
                if let lyric = entry.lyricLine, entry.isPlaying {
                    Text(lyric)
                        .font(.subheadline)
                        .opacity(0.8)
                        .lineLimit(1)
                } else {
                    Text(entry.hasTrack ? entry.artist : "点按打开播放器")
                        .font(.subheadline)
                        .opacity(0.8)
                        .lineLimit(1)
                }
            }
            Spacer(minLength: 26)
        }
        .padding(16)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var subtitle: String {
        if let lyric = entry.lyricLine, entry.isPlaying { return lyric }
        return entry.hasTrack ? entry.artist : "点按打开"
    }

    /// Playing: circular vinyl (cover in a black disc with a centre
    /// hole), rotated per entry — medium with rotation off shows the
    /// square cover instead when that setting is on. Paused: square
    /// cover, no rotation.
    @ViewBuilder
    private func coverArt(size: CGFloat) -> some View {
        if entry.isPlaying && !(family == .systemMedium && entry.rotationOff && entry.mediumSquareCover) {
            ZStack {
                Circle().fill(Color.black)
                if let cover = entry.cover {
                    Image(uiImage: cover)
                        .resizable()
                        .scaledToFill()
                        .frame(width: size * 0.72, height: size * 0.72)
                        .clipShape(Circle())
                } else {
                    Image(systemName: "music.note")
                        .font(.system(size: size * 0.3))
                        .foregroundStyle(.white)
                }
                if family != .systemMedium {
                    Circle()
                        .fill(Color.black)
                        .frame(width: size * 0.14, height: size * 0.14)
                        .overlay(Circle().stroke(Color.white.opacity(0.35), lineWidth: 1))
                }
            }
            .frame(width: size, height: size)
            .rotationEffect(.degrees(entry.rotation))
            .shadow(radius: 4, y: 2)
        } else if let cover = entry.cover {
            Image(uiImage: cover)
                .resizable()
                .scaledToFill()
                .frame(width: size, height: size)
                .clipShape(RoundedRectangle(cornerRadius: size * 0.12))
                .shadow(radius: 4, y: 2)
        } else {
            RoundedRectangle(cornerRadius: size * 0.12)
                .fill(Color.secondary.opacity(0.25))
                .frame(width: size, height: size)
                .overlay(
                    Image(systemName: "music.note")
                        .font(.system(size: size * 0.32))
                        .foregroundStyle(.secondary))
        }
    }

    @ViewBuilder
    private func controls(compact: Bool) -> some View {
        if #available(iOS 17.0, *) {
            HStack(spacing: compact ? 18 : 26) {
                Button(intent: WidgetPreviousIntent()) {
                    Image(systemName: "backward.fill")
                        .font(.system(size: compact ? 13 : 16))
                        .frame(width: 44, height: 36)
                        .contentShape(Rectangle())
                }
                Button(intent: WidgetToggleIntent()) {
                    Image(systemName: entry.isPlaying ? "pause.fill" : "play.fill")
                        .font(.system(size: compact ? 16 : 20))
                        .frame(width: 44, height: 36)
                        .contentShape(Rectangle())
                }
                Button(intent: WidgetNextIntent()) {
                    Image(systemName: "forward.fill")
                        .font(.system(size: compact ? 13 : 16))
                        .frame(width: 44, height: 36)
                        .contentShape(Rectangle())
                }
            }
            .buttonStyle(.plain)
        }
    }
}

/// Background per setting: system / dark / light / cover-tinted
/// (blurred cover under a dark veil, system fallback without cover).
private struct WidgetBackground: ViewModifier {
    let entry: PlayerEntry
    let colorScheme: ColorScheme

    func body(content: Content) -> some View {
        if #available(iOS 17.0, *) {
            content.containerBackground(for: .widget) { background }
        } else {
            content.background(background)
        }
    }

    @ViewBuilder
    private var background: some View {
        switch entry.backgroundMode {
        case 1:
            Color.black
        case 2:
            Color.white
        case 3:
            if let cover = entry.cover {
                Image(uiImage: cover)
                    .resizable()
                    .scaledToFill()
                    .blur(radius: 28)
                    .overlay(Color.black.opacity(0.45))
            } else {
                Color(.systemBackground)
            }
        default:
            Color(.systemBackground)
        }
    }
}

struct CodaPlayerWidget: Widget {
    var body: some WidgetConfiguration {
        StaticConfiguration(kind: "CodaPlayerWidget", provider: PlayerProvider()) { entry in
            PlayerWidgetView(entry: entry)
        }
        .configurationDisplayName("Coda 播放器")
        .description("正在播放、黑胶转动与切歌控制")
        .supportedFamilies([.systemSmall, .systemMedium, .systemLarge])
    }
}

@main
struct CodaWidgetBundle: WidgetBundle {
    var body: some Widget {
        CodaPlayerWidget()
    }
}
