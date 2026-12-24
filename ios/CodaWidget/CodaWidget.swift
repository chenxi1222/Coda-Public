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
// Darwin notification the app listens for.

private let appGroupID = "group.wow.caicai.coda"
private let commandNotification = "wow.caicai.coda.widget.command"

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

    var hasTrack: Bool { !title.isEmpty }
}

struct PlayerProvider: TimelineProvider {
    func placeholder(in context: Context) -> PlayerEntry {
        PlayerEntry(date: Date(), title: "Coda", artist: "点按打开播放器")
    }

    func getSnapshot(in context: Context, completion: @escaping (PlayerEntry) -> Void) {
        completion(loadEntry(at: Date()))
    }

    func getTimeline(in context: Context, completion: @escaping (Timeline<PlayerEntry>) -> Void) {
        let now = Date()
        let base = loadEntry(at: now)
        guard base.isPlaying else {
            completion(Timeline(entries: [base], policy: .never))
            return
        }
        // While playing, step entries so the vinyl turns and the lyric
        // line advances. 4 s steps for ~3 minutes stays well inside the
        // widget reload budget; the app also reloads on every state change.
        var entries: [PlayerEntry] = []
        for step in 0..<45 {
            entries.append(loadEntry(at: now.addingTimeInterval(Double(step) * 4)))
        }
        completion(Timeline(entries: entries, policy: .atEnd))
    }

    private func loadEntry(at date: Date) -> PlayerEntry {
        let defaults = UserDefaults(suiteName: appGroupID)
        var entry = PlayerEntry(date: date)
        entry.title = defaults?.string(forKey: "widget.title") ?? ""
        entry.artist = defaults?.string(forKey: "widget.artist") ?? ""
        entry.album = defaults?.string(forKey: "widget.album") ?? ""
        entry.isPlaying = defaults?.bool(forKey: "widget.isPlaying") ?? false

        if let container = FileManager.default
            .containerURL(forSecurityApplicationGroupIdentifier: appGroupID) {
            let coverURL = container.appendingPathComponent("widget-cover.jpg")
            if let data = try? Data(contentsOf: coverURL) {
                entry.cover = UIImage(data: data)
            }
        }

        if entry.isPlaying {
            let position = defaults?.double(forKey: "widget.position") ?? 0
            let updatedAt = defaults?.double(forKey: "widget.updatedAt") ?? 0
            let elapsed = max(0, date.timeIntervalSince1970 - updatedAt)
            let playbackTime = position + elapsed
            // One revolution per 12 s.
            entry.rotation = (playbackTime.truncatingRemainder(dividingBy: 12) / 12) * 360
            entry.lyricLine = lyricLine(at: playbackTime, defaults: defaults)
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

// MARK: - Views

struct PlayerWidgetView: View {
    @Environment(\.widgetFamily) private var family
    let entry: PlayerEntry

    var body: some View {
        content
            .widgetURL(URL(string: "coda://nowplaying"))
            .modifier(WidgetBackground(entry: entry))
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
                Text(entry.hasTrack ? entry.artist : "点按打开")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            controls(compact: true)
        }
        .padding(10)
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
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                } else {
                    Text(entry.hasTrack ? entry.artist : "点按打开播放器")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                    if entry.hasTrack, !entry.album.isEmpty {
                        Text(entry.album)
                            .font(.caption)
                            .foregroundStyle(.tertiary)
                            .lineLimit(1)
                    }
                }
                Spacer(minLength: 0)
                controls(compact: false)
            }
            Spacer(minLength: 0)
        }
        .padding(14)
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
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                } else {
                    Text(entry.hasTrack ? entry.artist : "点按打开播放器")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
            }
            controls(compact: false)
        }
        .padding(16)
    }

    /// Playing: circular vinyl (cover in a black disc with a centre hole),
    /// rotated per entry. Paused: square cover, no rotation.
    @ViewBuilder
    private func coverArt(size: CGFloat) -> some View {
        if entry.isPlaying {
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
                Circle()
                    .fill(Color.black)
                    .frame(width: size * 0.14, height: size * 0.14)
                    .overlay(Circle().stroke(Color.white.opacity(0.35), lineWidth: 1))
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
            HStack(spacing: compact ? 14 : 22) {
                Button(intent: WidgetPreviousIntent()) {
                    Image(systemName: "backward.fill")
                        .font(.system(size: compact ? 13 : 16))
                }
                Button(intent: WidgetToggleIntent()) {
                    Image(systemName: entry.isPlaying ? "pause.fill" : "play.fill")
                        .font(.system(size: compact ? 16 : 20))
                }
                Button(intent: WidgetNextIntent()) {
                    Image(systemName: "forward.fill")
                        .font(.system(size: compact ? 13 : 16))
                }
            }
            .buttonStyle(.plain)
        }
    }
}

/// Cover-tinted background: blurred cover under a dark veil, falling back
/// to the system widget background when there is no cover.
private struct WidgetBackground: ViewModifier {
    let entry: PlayerEntry

    func body(content: Content) -> some View {
        if #available(iOS 17.0, *) {
            content.containerBackground(for: .widget) { background }
        } else {
            content.background(background)
        }
    }

    @ViewBuilder
    private var background: some View {
        if let cover = entry.cover {
            Image(uiImage: cover)
                .resizable()
                .scaledToFill()
                .blur(radius: 28)
                .overlay(Color.black.opacity(0.45))
        } else {
            Color(.systemBackground)
        }
    }
}

struct CodaPlayerWidget: Widget {
    var body: some WidgetConfiguration {
        StaticConfiguration(kind: "CodaPlayerWidget", provider: PlayerProvider()) { entry in
            PlayerWidgetView(entry: entry)
                .foregroundStyle(entry.cover == nil ? Color.primary : Color.white)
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
