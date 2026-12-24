import Foundation
#if os(iOS)
import UIKit
import WidgetKit
#endif

/// Bridge between the app and the home-screen player widget (ios/CodaWidget).
///
/// The widget extension cannot link CodaCore, so both sides speak a tiny
/// App Group protocol instead of sharing types:
/// - App -> widget: playback state + lyric lines in the group defaults,
///   cover art as `widget-cover.jpg` in the group container.
/// - Widget -> app: a pending command in the group defaults plus a Darwin
///   notification. If the app process is alive (playing or paused in the
///   background) the command runs immediately; if the app was killed, the
///   command is honoured on next launch only while it is still fresh
///   (< 30 s), which covers "tap widget, app opens, playback resumes".
///
/// Everything degrades silently when the App Group entitlement is missing
/// (unsigned / differently-signed builds): writes go nowhere the widget can
/// see and the widget simply shows its placeholder.
@MainActor
enum WidgetBridge {
    static let appGroupID = "group.wow.caicai.coda"
    static let commandNotification = "wow.caicai.coda.widget.command"

    private static var defaults: UserDefaults? {
        UserDefaults(suiteName: appGroupID)
    }

    private static var coverTask: Task<Void, Never>?
    private static var heartbeatTask: Task<Void, Never>?

    // MARK: - Widget settings (shared with the extension)

    enum RotationSpeed: Int, CaseIterable {
        case off = 0, normal = 1, fast = 2
        var label: String { self == .off ? "关闭" : (self == .normal ? "常规" : "稍快") }
    }

    enum BackgroundMode: Int, CaseIterable {
        case system = 0, dark = 1, light = 2, tinted = 3
        var label: String {
            switch self {
            case .system: return "跟随系统"
            case .dark: return "深色"
            case .light: return "浅色"
            case .tinted: return "融色"
            }
        }
    }

    static var lyricsEnabled: Bool {
        get { defaults?.bool(forKey: "widget.settings.lyrics") ?? false }
        set { defaults?.set(newValue, forKey: "widget.settings.lyrics"); reload() }
    }
    static var mediumSquareCover: Bool {
        get { defaults?.object(forKey: "widget.settings.mediumSquare") as? Bool ?? true }
        set { defaults?.set(newValue, forKey: "widget.settings.mediumSquare"); reload() }
    }
    static var backgroundMode: BackgroundMode {
        get { BackgroundMode(rawValue: defaults?.object(forKey: "widget.settings.background") as? Int ?? 3) ?? .tinted }
        set { defaults?.set(newValue.rawValue, forKey: "widget.settings.background"); reload() }
    }
    static func rotationSpeed(family: String) -> RotationSpeed {
        let fallback = family == "medium" ? 0 : 1
        return RotationSpeed(rawValue: defaults?.object(forKey: "widget.settings.rotation.\(family)") as? Int ?? fallback) ?? .normal
    }
    static func setRotationSpeed(_ speed: RotationSpeed, family: String) {
        defaults?.set(speed.rawValue, forKey: "widget.settings.rotation.\(family)")
        reload()
    }
    /// "小常规 · 中关闭 · 大常规" summary for the settings row.
    static var rotationSummary: String {
        "小\(rotationSpeed(family: "small").label) · 中\(rotationSpeed(family: "medium").label) · 大\(rotationSpeed(family: "large").label)"
    }
    private static func reload() {
        #if os(iOS)
        WidgetCenter.shared.reloadAllTimelines()
        #endif
    }
    private static var lastCoverTrackID: Int?
    private static var observingCommands = false

    // MARK: - Publishing state

    static func publish(track: Track?, isPlaying: Bool, position: TimeInterval) {
        #if os(iOS)
        guard let defaults else { return }
        defaults.set(track?.name ?? "", forKey: "widget.title")
        defaults.set(track?.artistNames ?? "", forKey: "widget.artist")
        defaults.set(track?.album.name ?? "", forKey: "widget.album")
        defaults.set(track?.id ?? 0, forKey: "widget.trackID")
        defaults.set(isPlaying, forKey: "widget.isPlaying")
        defaults.set(position, forKey: "widget.position")
        defaults.set(Date().timeIntervalSince1970, forKey: "widget.updatedAt")
        if let track, track.id != lastCoverTrackID {
            lastCoverTrackID = track.id
            updateCover(for: track)
        }
        WidgetCenter.shared.reloadAllTimelines()
        // Heartbeat while playing: the widget treats state older than
        // ~45 s as "app killed" and falls back to the paused cover, so
        // refresh the timestamp (advancing the stored position with it)
        // every 20 s without reloading timelines.
        heartbeatTask?.cancel()
        if isPlaying {
            heartbeatTask = Task {
                while !Task.isCancelled {
                    try? await Task.sleep(nanoseconds: 20_000_000_000)
                    guard !Task.isCancelled, let defaults else { return }
                    let now = Date().timeIntervalSince1970
                    let updatedAt = defaults.double(forKey: "widget.updatedAt")
                    let position = defaults.double(forKey: "widget.position")
                    defaults.set(position + max(0, now - updatedAt), forKey: "widget.position")
                    defaults.set(now, forKey: "widget.updatedAt")
                }
            }
        }
        #endif
    }

    static func publishLyrics(_ lyrics: ParsedLyrics?) {
        #if os(iOS)
        guard let defaults else { return }
        let lines = (lyrics?.lines ?? [])
            .filter { !$0.text.trimmingCharacters(in: .whitespaces).isEmpty }
            .prefix(120)
            .map { ["t": $0.time, "s": $0.text] as [String: Any] }
        if let data = try? JSONSerialization.data(withJSONObject: Array(lines)) {
            defaults.set(data, forKey: "widget.lyrics")
        } else {
            defaults.removeObject(forKey: "widget.lyrics")
        }
        WidgetCenter.shared.reloadAllTimelines()
        #endif
    }

    private static func updateCover(for track: Track) {
        #if os(iOS)
        coverTask?.cancel()
        guard let container = FileManager.default
            .containerURL(forSecurityApplicationGroupIdentifier: appGroupID) else { return }
        let destination = container.appendingPathComponent("widget-cover.jpg")
        guard let pic = track.album.picUrl, !pic.isEmpty else {
            try? FileManager.default.removeItem(at: destination)
            WidgetCenter.shared.reloadAllTimelines()
            return
        }
        coverTask = Task {
            let data: Data?
            if let url = URL(string: pic), url.isFileURL {
                data = try? Data(contentsOf: url)
            } else if let url = URL(string: pic) {
                data = try? await URLSession.shared.data(from: url).0
            } else {
                data = nil
            }
            guard !Task.isCancelled, let data,
                  let image = UIImage(data: data) else { return }
            // Downscale: widget memory budget is tight (~30 MB) and the
            // largest widget is well under 400 pt.
            let maxSide: CGFloat = 600
            let scale = min(1, maxSide / max(image.size.width, image.size.height))
            let size = CGSize(width: image.size.width * scale,
                              height: image.size.height * scale)
            let resized = UIGraphicsImageRenderer(size: size).image { _ in
                image.draw(in: CGRect(origin: .zero, size: size))
            }
            guard let jpeg = resized.jpegData(compressionQuality: 0.85) else { return }
            try? jpeg.write(to: destination, options: .atomic)
            WidgetCenter.shared.reloadAllTimelines()
        }
        #endif
    }

    // MARK: - Receiving commands

    /// Registers the Darwin observer once. Call from PlayerService init;
    /// the callback only touches `PlayerService.shared` when a command
    /// actually arrives, long after init finished.
    static func startObservingCommands() {
        #if os(iOS)
        guard !observingCommands else { return }
        observingCommands = true
        CFNotificationCenterAddObserver(
            CFNotificationCenterGetDarwinNotifyCenter(), nil,
            { _, _, _, _, _ in
                Task { @MainActor in WidgetBridge.consumePendingCommand() }
            },
            commandNotification as CFString, nil, .deliverImmediately)
        // A command left by a widget tap that launched the app. Deferred:
        // this runs inside PlayerService.init, and consuming touches
        // PlayerService.shared, which must not be re-entered from init.
        Task { @MainActor in
            try? await Task.sleep(nanoseconds: 500_000_000)
            WidgetBridge.consumePendingCommand()
        }
        #endif
    }

    private static func consumePendingCommand() {
        #if os(iOS)
        guard let defaults,
              let command = defaults.string(forKey: "widget.command"),
              !command.isEmpty else { return }
        let sentAt = defaults.double(forKey: "widget.commandAt")
        defaults.removeObject(forKey: "widget.command")
        defaults.removeObject(forKey: "widget.commandAt")
        guard Date().timeIntervalSince1970 - sentAt < 30 else { return }
        let player = PlayerService.shared
        switch command {
        case "toggle": player.togglePlayPause()
        case "play": if !player.isPlaying { player.togglePlayPause() }
        case "next": player.next()
        case "previous": player.previous()
        default: break
        }
        #endif
    }
}
