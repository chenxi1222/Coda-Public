import Combine
import Foundation
import MediaPlayer
#if os(iOS)
import UIKit
#endif

/// System Now Playing integration: media keys, Control Center, lock-screen
/// metadata, Lock Screen / Dynamic Island live lyrics, and remote-command
/// re-assertion for LiveContainer (where the lock-screen controls can be
/// missing until the commands are explicitly re-enabled).
@MainActor
final class NowPlayingManager {
    static let shared = NowPlayingManager()

    private weak var player: PlayerService?
    private var artworkTask: Task<Void, Never>?
    private var playbackStateCancellables: Set<AnyCancellable> = []
    private var info: [String: Any] = [:]

    /// The track's own metadata, before any lyric line is injected into the
    /// title/artist fields; lyric display always resolves from these.
    private var baseTrackKey: String?
    private var baseTrackTitle: String = ""
    private var baseTrackArtist: String = ""
    private var baseTrackAlbum: String = ""
    private var lastLyricPushUptime: TimeInterval = 0
    private var pendingLyricTask: Task<Void, Never>?
    private var liveLyricBoundaryTask: Task<Void, Never>?
    private static let minDebounceInterval: TimeInterval = 0.08

    #if os(iOS)
    /// The untouched cover. With cover lyrics off it is pushed once and never
    /// redrawn, so the Dynamic Island artwork cannot flicker per lyric line.
    private var baseArtworkImage: UIImage?
    private var renderedArtworkLyricKey: String?
    private var coverRenderTask: Task<Void, Never>?
    #endif

    private init() {}

    struct DisplayFields: Equatable {
        let title: String
        let artist: String
        let album: String
    }

    struct LiveLyricContext: Equatable, Sendable {
        let previous: String?
        let current: String
        let next: String?
        let lineIndex: Int
    }

    // MARK: - Lock-screen lyric resolution (pure, adapted from the enhanced build)

    /// Seconds to look ahead so the pushed line lands with the vocal despite
    /// SpringBoard XPC + Dynamic Island paint latency. A manual offset
    /// replaces the automatic +0.18s.
    nonisolated static func lockScreenAdvance(manual: Double?) -> Double {
        if let manual, manual.isFinite { return min(3.0, max(-2.0, manual)) }
        return 0.18
    }

    /// Index of the last line starting at or before `time`, nil before the first.
    nonisolated static func lineIndex(at time: Double, lines: [LyricLine]) -> Int? {
        guard time.isFinite, !lines.isEmpty else { return nil }
        var low = 0, high = lines.count
        while low < high {
            let mid = (low + high) / 2
            if lines[mid].time <= time { low = mid + 1 } else { high = mid }
        }
        return low == 0 ? nil : low - 1
    }

    /// Title/artist/album as the lock screen should show them: while playing
    /// with text lyrics on, the current line takes the configured field
    /// (`.artist` keeps the song name and moves the singer to the album
    /// field; `.title` shows the line as the title and folds
    /// "song - singer" into the artist field). Otherwise the base metadata.
    nonisolated static func resolvedDisplay(
        baseTitle: String,
        baseArtist: String,
        baseAlbum: String,
        lyricLine: String?,
        lockScreenEnabled: Bool,
        lockScreenMode: CarBluetoothLyricsMode,
        isPlaying: Bool
    ) -> DisplayFields {
        let safeArtist = baseArtist.isEmpty ? "Coda" : baseArtist
        guard lockScreenEnabled, isPlaying else {
            return DisplayFields(title: baseTitle, artist: safeArtist, album: baseAlbum)
        }
        let cleaned = (lyricLine ?? "")
            .replacingOccurrences(of: "\n", with: " ")
            .replacingOccurrences(of: "\r", with: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleaned.isEmpty else {
            return DisplayFields(title: baseTitle, artist: safeArtist, album: baseAlbum)
        }
        switch lockScreenMode {
        case .title:
            let combinedArtist = baseTitle.isEmpty ? safeArtist : "\(baseTitle) - \(safeArtist)"
            return DisplayFields(title: cleaned, artist: combinedArtist, album: baseAlbum)
        case .artist:
            return DisplayFields(title: baseTitle, artist: cleaned,
                                 album: baseAlbum.isEmpty ? safeArtist : baseAlbum)
        }
    }

    func attach(to player: PlayerService) {
        self.player = player
        #if os(iOS)
        UIApplication.shared.beginReceivingRemoteControlEvents()
        #endif
        playbackStateCancellables.removeAll()
        let center = MPRemoteCommandCenter.shared()

        center.playCommand.addTarget { [weak player] _ in
            PlaybackDiagnostics.note("remote play playing=\(player?.isPlaying == true)")
            guard let player, player.hasCurrentTrack else { return .noActionableNowPlayingItem }
            if !player.isPlaying { player.resumePlaybackReliably(reason: "remote-play") }
            return .success
        }
        center.pauseCommand.addTarget { [weak player] _ in
            PlaybackDiagnostics.note("remote pause playing=\(player?.isPlaying == true)")
            guard let player, player.hasCurrentTrack else { return .noActionableNowPlayingItem }
            if player.isPlaying { player.pauseFromRemoteCommand() }
            return .success
        }
        center.togglePlayPauseCommand.addTarget { [weak player] _ in
            PlaybackDiagnostics.note("remote togglePlayPause playing=\(player?.isPlaying == true)")
            guard let player, player.hasCurrentTrack else { return .noActionableNowPlayingItem }
            if player.isPlaying {
                player.pauseFromRemoteCommand()
            } else {
                player.resumePlaybackReliably(reason: "remote-toggle")
            }
            return .success
        }
        center.nextTrackCommand.addTarget { [weak player] _ in
            player?.next()
            return .success
        }
        center.previousTrackCommand.addTarget { [weak player] _ in
            player?.previous()
            return .success
        }
        center.changePlaybackPositionCommand.addTarget { [weak player] event in
            guard let event = event as? MPChangePlaybackPositionCommandEvent else { return .commandFailed }
            player?.seek(to: event.positionTime)
            return .success
        }

        // Like feedback (Control Center long-press / CarPlay; isActive = hearted)
        center.likeCommand.isEnabled = true
        center.likeCommand.localizedTitle = String(localized: "喜欢")
        center.likeCommand.localizedShortTitle = String(localized: "喜欢")
        center.likeCommand.addTarget { [weak player] _ in
            guard let track = player?.currentTrack else { return .noActionableNowPlayingItem }
            Task { @MainActor in
                await AccountStore.shared.toggleLike(track: track)
                NowPlayingManager.shared.refreshLikeState()
            }
            return .success
        }

        // NB: we deliberately do NOT register skipForward/skipBackward (±15s).
        // Enabling those commands makes iOS show "back 15s / forward 15s" on the
        // lock screen and Dynamic Island *instead of* previous/next track — a
        // podcast-style layout that's wrong for a music player and hid the
        // skip-track buttons (#83, #87). Previous/next above stay the system
        // media buttons everywhere, including CarPlay.

        // Shuffle / Repeat — backs the shuffle and repeat buttons on the CarPlay Now Playing screen.
        center.changeShuffleModeCommand.addTarget { [weak player] event in
            guard let player,
                  let event = event as? MPChangeShuffleModeCommandEvent else { return .commandFailed }
            let wantOn = event.shuffleType != .off
            if player.shuffleEnabled != wantOn { player.toggleShuffle() }
            return .success
        }
        center.changeRepeatModeCommand.addTarget { [weak player] event in
            guard let player,
                  let event = event as? MPChangeRepeatModeCommandEvent else { return .commandFailed }
            // MPRepeatType: .off / .one / .all → RepeatMode: .off / .one / .all
            let target: RepeatMode? = switch event.repeatType {
                case .off:  .off
                case .one:  .one
                case .all:  .all
                default:    nil
            }
            if let target, player.repeatMode != target { player.repeatMode = target }
            return .success
        }

        #if os(macOS)
        // Shuffle is one of the queue orders on macOS (`shuffleEnabled` is
        // derived), so observe the order and map it back to on/off.
        player.$queueOrder
            .map { $0 == .shuffled }
            .removeDuplicates()
            .sink { enabled in
                center.changeShuffleModeCommand.currentShuffleType = enabled ? .items : .off
            }
            .store(in: &playbackStateCancellables)
        #else
        player.$shuffleEnabled
            .removeDuplicates()
            .sink { enabled in
                center.changeShuffleModeCommand.currentShuffleType = enabled ? .items : .off
            }
            .store(in: &playbackStateCancellables)
        #endif

        player.$repeatMode
            .removeDuplicates()
            .sink { mode in
                center.changeRepeatModeCommand.currentRepeatType = switch mode {
                case .off: .off
                case .one: .one
                case .all: .all
                }
            }
            .store(in: &playbackStateCancellables)

        reassertRemoteCommands()
    }

    /// Re-enables every remote command. Under LiveContainer (and after some
    /// audio-session takeovers) the lock screen / Dynamic Island can show
    /// the song without playback controls until the commands are asserted
    /// again; this is cheap and safe to call on every reclaim/refresh.
    func reassertRemoteCommands() {
        #if os(iOS)
        UIApplication.shared.beginReceivingRemoteControlEvents()
        #endif
        let center = MPRemoteCommandCenter.shared()
        center.playCommand.isEnabled = true
        center.pauseCommand.isEnabled = true
        center.togglePlayPauseCommand.isEnabled = true
        center.nextTrackCommand.isEnabled = true
        center.previousTrackCommand.isEnabled = true
        center.changePlaybackPositionCommand.isEnabled = true
        center.likeCommand.isEnabled = true
        center.changeShuffleModeCommand.isEnabled = true
        center.changeRepeatModeCommand.isEnabled = true
    }

    /// Re-pushes the full metadata + elapsed anchor and re-asserts the
    /// remote commands, e.g. when leaving the app or reclaiming the lock
    /// screen after another app's audio finishes.
    func forceRefresh(player: PlayerService) {
        reassertRemoteCommands()
        guard let track = player.currentTrack else { return }
        let duration = player.duration > 0 ? player.duration : track.duration
        updateMetadata(
            for: track,
            duration: duration,
            elapsed: player.livePlaybackTime,
            rate: player.isPlaying
                ? Double(AudioStudioManager.shared.tuning.effectivePlaybackRate) : 0
        )
    }

    /// Reflects the current track's hearted state on the like command.
    func refreshLikeState() {
        guard let track = player?.currentTrack else {
            MPRemoteCommandCenter.shared().likeCommand.isActive = false
            return
        }
        MPRemoteCommandCenter.shared().likeCommand.isActive =
            AccountStore.shared.isLiked(track.id)
    }

    func updateMetadata(for track: Track, duration: TimeInterval) {
        updateMetadata(
            for: track,
            duration: duration,
            elapsed: 0,
            rate: Double(AudioStudioManager.shared.tuning.effectivePlaybackRate)
        )
    }

    func updateMetadata(for track: Track, duration: TimeInterval,
                        elapsed: TimeInterval, rate: Double) {
        let safeDuration = duration.isFinite && duration > 0 ? duration : max(track.duration, 1)
        let safeElapsed = elapsed.isFinite && elapsed >= 0 ? min(elapsed, safeDuration) : 0
        let trackKey = "\(track.provider.rawValue):\(track.id):\(track.name)"
        let sameTrack = baseTrackKey == trackKey
        let previousArtwork = sameTrack ? info[MPMediaItemPropertyArtwork] : nil

        if !sameTrack {
            artworkTask?.cancel()
            artworkTask = nil
            pendingLyricTask?.cancel()
            pendingLyricTask = nil
            liveLyricBoundaryTask?.cancel()
            liveLyricBoundaryTask = nil
            #if os(iOS)
            coverRenderTask?.cancel()
            coverRenderTask = nil
            baseArtworkImage = nil
            renderedArtworkLyricKey = nil
            #endif
        }
        baseTrackKey = trackKey
        baseTrackTitle = track.name
        baseTrackArtist = track.artistNames
        baseTrackAlbum = track.album.name

        let settings = SettingsManager.shared
        let isPlaying = (player?.isPlaying ?? false) && rate > 0
        let lyricContext = resolveLiveLyricContext(playing: isPlaying)
        let display = Self.resolvedDisplay(
            baseTitle: baseTrackTitle,
            baseArtist: baseTrackArtist,
            baseAlbum: baseTrackAlbum,
            lyricLine: lyricContext?.current,
            lockScreenEnabled: (settings.enhancedFeaturesEnabled && settings.lockScreenLyricsEnabled),
            lockScreenMode: settings.lockScreenLyricsMode,
            isPlaying: isPlaying
        )

        info = [
            MPMediaItemPropertyTitle: display.title,
            MPMediaItemPropertyArtist: display.artist,
            MPMediaItemPropertyAlbumTitle: display.album,
            MPMediaItemPropertyPlaybackDuration: safeDuration,
            MPNowPlayingInfoPropertyElapsedPlaybackTime: safeElapsed,
            MPNowPlayingInfoPropertyPlaybackRate: rate,
            // Declare the session as audio so system surfaces treat it as a
            // complete now-playing app (best-effort hardening for #36/#40).
            MPNowPlayingInfoPropertyMediaType: MPNowPlayingInfoMediaType.audio.rawValue,
        ]
        // Same track (force refresh / reclaim): keep the already-pushed
        // artwork instead of dropping and re-pushing it, which flickers the
        // Dynamic Island cover.
        if let previousArtwork {
            info[MPMediaItemPropertyArtwork] = previousArtwork
        }
        MPNowPlayingInfoCenter.default().nowPlayingInfo = info
        MPNowPlayingInfoCenter.default().playbackState = rate > 0 ? .playing : .paused
        refreshLikeState()
        #if os(iOS)
        updateLockScreenCoverLyricsIfNeeded(context: lyricContext, isPlaying: isPlaying)
        #endif

        // A same-track refresh with artwork already pushed (or still
        // loading) needs no reload; the static cover stays exactly as pushed.
        guard previousArtwork == nil, artworkTask == nil else { return }
        // 1024px: the lock screen's tap-to-fullscreen artwork presentation
        // needs high-resolution art to engage.
        guard let url = track.album.picUrl?.resizedImageURL(1024) else { return }
        artworkTask = Task { [weak self] in
            let apply: ImageCache.CachedImageHandler = { [weak self] image in
                guard let self, !Task.isCancelled, self.baseTrackKey == trackKey else { return }
                #if os(iOS)
                // Preview-then-final delivery of the same image must not
                // re-push the cover.
                if self.baseArtworkImage === image,
                   self.renderedArtworkLyricKey == "plain:\(trackKey)" {
                    return
                }
                self.baseArtworkImage = image
                self.renderedArtworkLyricKey = nil
                if SettingsManager.shared.lockScreenCoverLyricsEnabled, self.player?.isPlaying == true {
                    // Draw the current three lines over the fresh cover.
                    self.refreshLockScreenLyricsState(immediate: true)
                    if self.renderedArtworkLyricKey != nil { return }
                }
                self.renderedArtworkLyricKey = "plain:\(trackKey)"
                #endif
                let artwork = MPMediaItemArtwork(boundsSize: image.size) { _ in image }
                self.info[MPMediaItemPropertyArtwork] = artwork
                MPNowPlayingInfoCenter.default().nowPlayingInfo = self.info
            }
            if let image = await ImageCache.shared.image(for: url, onCachedImage: apply) {
                apply(image)
            }
            // Allow a later same-track refresh to retry a failed load.
            if self?.baseTrackKey == trackKey { self?.artworkTask = nil }
        }
    }

    /// The lyric context around the live playback position, or nil when no
    /// lock-screen lyric surface needs it. Also arms a one-shot task for the
    /// next line boundary so lines land on time even between clock ticks.
    private func resolveLiveLyricContext(playing: Bool) -> LiveLyricContext? {
        liveLyricBoundaryTask?.cancel()
        liveLyricBoundaryTask = nil

        let settings = SettingsManager.shared
        let needsLiveLyric = playing && (
            (settings.enhancedFeaturesEnabled && settings.lockScreenLyricsEnabled)
            || ((settings.enhancedFeaturesEnabled && settings.lockScreenCoverLyricsEnabled) && !settings.lowPowerMode)
        )
        guard needsLiveLyric, let player, let lines = player.lyrics?.lines,
              !lines.isEmpty else { return nil }

        let speed = max(0.25, Double(AudioStudioManager.shared.tuning.effectivePlaybackRate))
        let advance = Self.lockScreenAdvance(manual: settings.lockScreenLyricOffset)
        let queryTime = player.livePlaybackTime + player.lyricsTimeOffset + advance * speed
        let activeIndex = Self.lineIndex(at: queryTime, lines: lines)

        let nextBoundaryIndex = (activeIndex ?? -1) + 1
        if lines.indices.contains(nextBoundaryIndex) {
            let delay = (lines[nextBoundaryIndex].time - queryTime) / speed
            if delay.isFinite, delay > 0, delay < 86_400 {
                let expectedKey = baseTrackKey
                liveLyricBoundaryTask = Task { @MainActor [weak self] in
                    try? await Task.sleep(for: .seconds(max(0.025, delay)))
                    guard !Task.isCancelled, let self, self.baseTrackKey == expectedKey else { return }
                    self.refreshLockScreenLyricsState(immediate: true)
                }
            }
        }

        guard let activeIndex, lines.indices.contains(activeIndex) else { return nil }
        let clean: (String) -> String = {
            $0.replacingOccurrences(of: "\n", with: " ")
                .replacingOccurrences(of: "\r", with: " ")
                .trimmingCharacters(in: .whitespacesAndNewlines)
        }
        let current = clean(lines[activeIndex].text)
        guard !current.isEmpty else { return nil }
        let previous = activeIndex > 0 ? clean(lines[activeIndex - 1].text) : nil
        let next = activeIndex + 1 < lines.count ? clean(lines[activeIndex + 1].text) : nil
        return LiveLyricContext(
            previous: previous?.isEmpty == false ? previous : nil,
            current: current,
            next: next?.isEmpty == false ? next : nil,
            lineIndex: activeIndex
        )
    }

    /// Re-resolves the Lock Screen / Dynamic Island text fields (and the
    /// optional cover lyrics) from the base metadata. Pushes only when the
    /// displayed fields actually change — i.e. on a lyric-line change — so
    /// the island never repaints per clock tick.
    func refreshLockScreenLyricsState(immediate: Bool = false) {
        guard !info.isEmpty, baseTrackKey != nil else { return }
        let settings = SettingsManager.shared
        let isPlaying = player?.isPlaying ?? false
        let lyricContext = resolveLiveLyricContext(playing: isPlaying)
        let display = Self.resolvedDisplay(
            baseTitle: baseTrackTitle,
            baseArtist: baseTrackArtist,
            baseAlbum: baseTrackAlbum,
            lyricLine: lyricContext?.current,
            lockScreenEnabled: (settings.enhancedFeaturesEnabled && settings.lockScreenLyricsEnabled),
            lockScreenMode: settings.lockScreenLyricsMode,
            isPlaying: isPlaying
        )
        #if os(iOS)
        updateLockScreenCoverLyricsIfNeeded(context: lyricContext, isPlaying: isPlaying)
        #endif

        let currentTitle = info[MPMediaItemPropertyTitle] as? String ?? ""
        let currentArtist = info[MPMediaItemPropertyArtist] as? String ?? ""
        let currentAlbum = info[MPMediaItemPropertyAlbumTitle] as? String ?? ""
        guard currentTitle != display.title
                || currentArtist != display.artist
                || currentAlbum != display.album else { return }

        let now = ProcessInfo.processInfo.systemUptime
        let elapsedSinceLast = now - lastLyricPushUptime
        if !immediate, elapsedSinceLast < Self.minDebounceInterval {
            let wait = Self.minDebounceInterval - elapsedSinceLast
            pendingLyricTask?.cancel()
            pendingLyricTask = Task { @MainActor [weak self] in
                try? await Task.sleep(for: .seconds(wait))
                guard !Task.isCancelled else { return }
                self?.refreshLockScreenLyricsState(immediate: true)
            }
            return
        }

        pendingLyricTask?.cancel()
        pendingLyricTask = nil
        lastLyricPushUptime = now
        info[MPMediaItemPropertyTitle] = display.title
        info[MPMediaItemPropertyArtist] = display.artist
        info[MPMediaItemPropertyAlbumTitle] = display.album
        MPNowPlayingInfoCenter.default().nowPlayingInfo = info
    }

    #if os(iOS)
    /// Cover-artwork lyrics, independently switchable. Off (the default):
    /// the plain cover is restored at most once and then never redrawn.
    /// On: three lines (previous / current bold / next) are composited at
    /// the cover's bottom and re-rendered only when the line changes.
    private func updateLockScreenCoverLyricsIfNeeded(context: LiveLyricContext?, isPlaying: Bool) {
        guard let baseImage = baseArtworkImage, let trackKey = baseTrackKey else { return }
        let settings = SettingsManager.shared
        let shouldDraw = (settings.enhancedFeaturesEnabled && settings.lockScreenCoverLyricsEnabled)
            && !settings.lowPowerMode && isPlaying && context != nil

        guard shouldDraw, let context else {
            if renderedArtworkLyricKey != "plain:\(trackKey)" {
                coverRenderTask?.cancel()
                coverRenderTask = nil
                renderedArtworkLyricKey = "plain:\(trackKey)"
                info[MPMediaItemPropertyArtwork] =
                    MPMediaItemArtwork(boundsSize: baseImage.size) { _ in baseImage }
                MPNowPlayingInfoCenter.default().nowPlayingInfo = info
            }
            return
        }

        let renderKey = "\(trackKey)#\(context.lineIndex)#\(context.current)"
        guard renderedArtworkLyricKey != renderKey else { return }
        renderedArtworkLyricKey = renderKey
        coverRenderTask?.cancel()
        coverRenderTask = Task.detached(priority: .utility) { [weak self] in
            let composed = Self.renderLockScreenLyricCover(baseImage: baseImage, context: context)
            guard !Task.isCancelled else { return }
            await MainActor.run {
                guard let self, self.baseTrackKey == trackKey,
                      self.renderedArtworkLyricKey == renderKey else { return }
                self.info[MPMediaItemPropertyArtwork] =
                    MPMediaItemArtwork(boundsSize: composed.size) { _ in composed }
                MPNowPlayingInfoCenter.default().nowPlayingInfo = self.info
            }
        }
    }

    nonisolated static func renderLockScreenLyricCover(baseImage: UIImage, context: LiveLyricContext) -> UIImage {
        let side: CGFloat = 600
        let size = CGSize(width: side, height: side)
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1.0
        format.opaque = true
        let renderer = UIGraphicsImageRenderer(size: size, format: format)
        return renderer.image { ctx in
            let rect = CGRect(origin: .zero, size: size)
            let imgSize = baseImage.size
            if imgSize.width > 0 && imgSize.height > 0 {
                let scale = max(side / imgSize.width, side / imgSize.height)
                let drawW = imgSize.width * scale
                let drawH = imgSize.height * scale
                let drawRect = CGRect(x: (side - drawW) / 2, y: (side - drawH) / 2, width: drawW, height: drawH)
                baseImage.draw(in: drawRect)
            } else {
                UIColor.black.setFill()
                ctx.fill(rect)
            }

            let colors = [
                UIColor.black.withAlphaComponent(0.0).cgColor,
                UIColor.black.withAlphaComponent(0.62).cgColor,
                UIColor.black.withAlphaComponent(0.88).cgColor
            ] as CFArray
            let locations: [CGFloat] = [0.0, 0.42, 1.0]
            if let gradient = CGGradient(colorsSpace: CGColorSpaceCreateDeviceRGB(), colors: colors, locations: locations) {
                ctx.cgContext.drawLinearGradient(
                    gradient,
                    start: CGPoint(x: 0, y: side * 0.46),
                    end: CGPoint(x: 0, y: side),
                    options: []
                )
            }

            let paragraph = NSMutableParagraphStyle()
            paragraph.alignment = .center
            paragraph.lineBreakMode = .byTruncatingTail
            let shadow = NSShadow()
            shadow.shadowColor = UIColor.black.withAlphaComponent(0.75)
            shadow.shadowBlurRadius = 8
            shadow.shadowOffset = CGSize(width: 0, height: 2)

            let insetX: CGFloat = 28
            let textW = side - insetX * 2

            if let prev = context.previous {
                let attrs: [NSAttributedString.Key: Any] = [
                    .font: UIFont.systemFont(ofSize: 21, weight: .medium),
                    .foregroundColor: UIColor.white.withAlphaComponent(0.55),
                    .paragraphStyle: paragraph,
                    .shadow: shadow
                ]
                (prev as NSString).draw(in: CGRect(x: insetX, y: side - 190, width: textW, height: 30), withAttributes: attrs)
            }

            let currentParagraph = NSMutableParagraphStyle()
            currentParagraph.alignment = .center
            currentParagraph.lineBreakMode = .byWordWrapping
            let currentAttrs: [NSAttributedString.Key: Any] = [
                .font: UIFont.systemFont(ofSize: 30, weight: .bold),
                .foregroundColor: UIColor.white,
                .paragraphStyle: currentParagraph,
                .shadow: shadow
            ]
            (context.current as NSString).draw(
                with: CGRect(x: insetX, y: side - 152, width: textW, height: 82),
                options: [.usesLineFragmentOrigin, .truncatesLastVisibleLine],
                attributes: currentAttrs,
                context: nil
            )

            if let next = context.next {
                let attrs: [NSAttributedString.Key: Any] = [
                    .font: UIFont.systemFont(ofSize: 22, weight: .medium),
                    .foregroundColor: UIColor.white.withAlphaComponent(0.70),
                    .paragraphStyle: paragraph,
                    .shadow: shadow
                ]
                (next as NSString).draw(in: CGRect(x: insetX, y: side - 58, width: textW, height: 32), withAttributes: attrs)
            }
        }
    }
    #endif

    func updateElapsed(_ elapsed: TimeInterval, rate: Double) {
        // Never resurrect a cleared Now Playing entry with an elapsed-only
        // dictionary (a ghost lock-screen card with no controls).
        guard !info.isEmpty else { return }
        info[MPNowPlayingInfoPropertyElapsedPlaybackTime] = elapsed
        info[MPNowPlayingInfoPropertyPlaybackRate] = rate
        // Detect a lyric-line change (pause restores the base fields);
        // pushes only when the displayed fields actually change. Toggling
        // the features off restores the base fields from the settings
        // didSet, so no per-tick work is needed while both are off.
        let settings = SettingsManager.shared
        if (settings.enhancedFeaturesEnabled && settings.lockScreenLyricsEnabled) || (settings.enhancedFeaturesEnabled && settings.lockScreenCoverLyricsEnabled) {
            refreshLockScreenLyricsState(immediate: true)
        }
        MPNowPlayingInfoCenter.default().nowPlayingInfo = info
        MPNowPlayingInfoCenter.default().playbackState = rate > 0 ? .playing : .paused
    }

    func clear() {
        artworkTask?.cancel()
        artworkTask = nil
        pendingLyricTask?.cancel()
        pendingLyricTask = nil
        liveLyricBoundaryTask?.cancel()
        liveLyricBoundaryTask = nil
        #if os(iOS)
        coverRenderTask?.cancel()
        coverRenderTask = nil
        baseArtworkImage = nil
        renderedArtworkLyricKey = nil
        #endif
        baseTrackKey = nil
        baseTrackTitle = ""
        baseTrackArtist = ""
        baseTrackAlbum = ""
        info = [:]
        MPNowPlayingInfoCenter.default().nowPlayingInfo = nil
        MPNowPlayingInfoCenter.default().playbackState = .stopped
        MPRemoteCommandCenter.shared().likeCommand.isActive = false
    }
}
