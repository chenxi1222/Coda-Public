#if os(iOS)
import AVFoundation
import os.log
import UIKit
#endif
import Combine
import Foundation
import MediaPlayer

/// System Now Playing integration: media keys, Control Center, lock-screen
/// metadata. Lock-screen lyrics and animated artwork follow upstream
/// v0.1.702 (current line as title, "song — artist" as artist, gated by
/// `showLockScreenLyrics` only). Car Bluetooth AVRCP / CarPlay lyric
/// injection (a separate local feature) resolves into the same fields and
/// wins on a car route.
@MainActor
final class NowPlayingManager {
    static let shared = NowPlayingManager()

    private weak var player: PlayerService?
    private var artworkTask: Task<Void, Never>?
    #if os(iOS)
    private var animatedArtworkTask: Task<Void, Never>?
    #endif
    private var playbackStateCancellables: Set<AnyCancellable> = []
    private var info: [String: Any] = [:]
    private var elapsedAnchor: (elapsed: TimeInterval, rate: Double, uptime: TimeInterval)?
    private var isAttached = false
    /// The track's own metadata, before any lyric line is injected into the
    /// title/artist fields; lyric display always resolves from these.
    private var baseTrackKey: String?
    private var baseTitle: String = ""
    private var baseArtist: String = ""
    private var baseAlbum: String = ""
    private var appliedDisplay: DisplayFields?
    private var liveLyricBoundaryTask: Task<Void, Never>?
    private var residualClearTask: Task<Void, Never>?
    private var representedTrack: Track?

    #if os(iOS)
    // iOS 26 Lock Screen full-screen cover pipeline state (mihua17 v1.5.1,
    // Heartbeat-style): Vision-framed static 3:4 stills via
    // `LockScreenArtworkStore`, upgraded to the real motion-cover video
    // when one is cached or finishes downloading.
    private var baseArtworkImage: UIImage?
    private var artworkData: Data?
    private var lockScreenArtworkTask: Task<Void, Never>?
    private var pendingSquareArtwork: MPMediaItemArtwork?
    private var pendingSquareTrackKey: String?
    private var prewarmTask: Task<Void, Never>?
    private var lockScreenArtworkRequestID: UUID?
    private var lockScreenArtworkRequest: LockScreenArtworkRequest?
    private var squareLockScreenArtworkRequest: LockScreenArtworkRequest?
    private var preparedLockScreenArtwork: Any?
    private var preparedSquareLockScreenArtwork: Any?
    private var preparedLockScreenArtworkTrackKey: String?
    private var prewarmedArtwork: [String: (data: Data, preview: UIImage, useFaceFraming: Bool)] = [:]
    private var prewarmedArtworkOrder: [String] = []
    private var lockScreenArtworkStopped = false
    private var motionArtworkTask: Task<Void, Never>?
    private var publishedMotionTrackKey: String?
    private static let lockScreenArtworkLogger = Logger(
        subsystem: "wow.caicai.coda",
        category: "LockScreenArtwork"
    )
    #endif

    struct DisplayFields: Equatable {
        let title: String
        let artist: String
        let album: String?
    }

    enum LockScreenArtworkSource: Equatable, Sendable {
        case disabled
        case motionVideo
        case staticFullScreen
    }

    /// Chooses whether iOS 26+ Lock Screen fullscreen artwork publishes a
    /// real moving Apple Music motion cover video or a Vision-framed
    /// static 3:4 still.
    nonisolated static func resolvedLockScreenArtworkSource(
        hasMotionVideo: Bool,
        motionCoverEnabled: Bool,
        lockScreenFullScreenEnabled: Bool,
        lowPowerMode: Bool
    ) -> LockScreenArtworkSource {
        guard lockScreenFullScreenEnabled, !lowPowerMode else { return .disabled }
        if hasMotionVideo && motionCoverEnabled {
            return .motionVideo
        }
        return .staticFullScreen
    }

    /// Determines whether toggling Lock Screen artwork preference or motion cover should
    /// immediately reload artwork (intentionally independent of `lockScreenArtworkStopped`
    /// so toggling while paused still refreshes the Lock Screen immediately).
    nonisolated static func shouldLoadLockScreenArtworkOnPreferenceChange(
        enabled: Bool,
        lowPowerMode: Bool,
        hasTrack: Bool
    ) -> Bool {
        enabled && !lowPowerMode && hasTrack
    }

    nonisolated static func shouldPushElapsedUpdate(
        elapsed: TimeInterval,
        rate: Double,
        lastElapsed: TimeInterval,
        lastRate: Double,
        secondsSinceLastPush: TimeInterval,
        force: Bool = false
    ) -> Bool {
        if force || lastRate < 0 || abs(rate - lastRate) > 0.001 { return true }
        if rate <= 0 { return abs(elapsed - lastElapsed) >= 0.5 }
        let projected = lastElapsed + max(0, secondsSinceLastPush) * lastRate
        return abs(elapsed - projected) >= 2.0
    }

    nonisolated static func resolvedLockScreenPlaybackState(
        isPlayingIntent: Bool,
        rate: Double
    ) -> MPNowPlayingPlaybackState {
        (isPlayingIntent || rate > 0) ? .playing : .paused
    }

    nonisolated static func shouldStopLockScreenArtwork(
        isPlayingIntent: Bool,
        rate: Double
    ) -> Bool {
        !isPlayingIntent && rate <= 0
    }

    /// Full-screen animated artwork pushes are expensive for SpringBoard;
    /// lyric-line republishes throttle harder while it is showing (car
    /// routes keep the tight interval for AVRCP repaint timing).
    nonisolated static func effectiveLyricDebounceInterval(
        hasFullScreenAnimatedArtwork: Bool,
        isBluetoothOrCar: Bool
    ) -> TimeInterval {
        (hasFullScreenAnimatedArtwork && !isBluetoothOrCar) ? 0.85 : 0.08
    }

    /// Whether switching/connecting on a Bluetooth route with Bluetooth
    /// lyrics OFF must immediately flush clean base metadata (bypassing the
    /// unchanged-fields guard) to clear residual lyric text cached by a car
    /// head unit's AVRCP parser.
    nonisolated static func shouldForceClearResidualBluetoothLyrics(
        isBluetoothRoute: Bool,
        bluetoothDeviceLyricsEnabled: Bool,
        forceRepublish: Bool,
        currentPublishedTitle: String,
        currentPublishedArtist: String,
        baseTitle: String,
        baseArtist: String
    ) -> Bool {
        guard isBluetoothRoute && !bluetoothDeviceLyricsEnabled else { return false }
        if forceRepublish { return true }
        let safeArtist = baseArtist.isEmpty ? "Coda" : baseArtist
        return currentPublishedTitle != baseTitle || currentPublishedArtist != safeArtist
    }

    struct LiveLyricContext: Equatable, Sendable {
        let previous: String?
        let current: String
        let next: String?
        let lineIndex: Int
    }

    /// Seconds to look ahead for a car head unit over Bluetooth AVRCP: it
    /// gives no ACK when it repaints a title, so pre-compensate ~0.75s of
    /// display lag minus the already-delayed audio output latency. A manual
    /// offset replaces the automatic value.
    nonisolated static func carAdvance(manual: Double?, outputLatency: Double) -> Double {
        if let manual, manual.isFinite { return min(5.0, max(-2.0, manual)) }
        let latency = outputLatency.isFinite ? max(0, outputLatency) : 0
        return max(0, 0.75 - min(0.75, latency))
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

    /// Sanitizes `(elapsed, rate)` before writing to `MPNowPlayingInfoCenter`,
    /// guaranteeing finite, non-negative values clamped to `duration` when known.
    nonisolated static func sanitizedPlaybackClock(
        elapsed: TimeInterval,
        rate: Double,
        duration: TimeInterval?
    ) -> (elapsed: TimeInterval, rate: Double) {
        let safeRate = (rate.isFinite && rate > 0) ? rate : 0.0
        var safeElapsed = (elapsed.isFinite && elapsed >= 0) ? elapsed : 0.0
        if let duration, duration.isFinite, duration > 0 {
            safeElapsed = min(safeElapsed, duration)
        }
        return (safeElapsed, safeRate)
    }

    /// Updates only the elapsed/rate keys on an existing Now Playing
    /// dictionary, without touching `MPMediaItemPropertyArtwork` (or the
    /// animated artwork) or any other metadata key, so a lyric-line push
    /// neither snaps the scrubber back nor re-renders/re-pushes the cover.
    nonisolated static func applyingLivePlaybackClock(
        to info: [String: Any],
        elapsed: TimeInterval,
        rate: Double
    ) -> (info: [String: Any], elapsed: TimeInterval, rate: Double) {
        let duration = info[MPMediaItemPropertyPlaybackDuration] as? TimeInterval
        let clock = sanitizedPlaybackClock(elapsed: elapsed, rate: rate, duration: duration)
        var updated = info
        updated[MPNowPlayingInfoPropertyElapsedPlaybackTime] = clock.elapsed
        updated[MPNowPlayingInfoPropertyPlaybackRate] = clock.rate
        return (updated, clock.elapsed, clock.rate)
    }

    /// Real-time clock from the playback engine; falls back to projecting
    /// the last pushed anchor so a metadata/artwork push can never resurrect
    /// the elapsed time captured when the track started.
    private func livePlaybackClock() -> (elapsed: TimeInterval, rate: Double) {
        let duration = info[MPMediaItemPropertyPlaybackDuration] as? TimeInterval
        if let player {
            return Self.sanitizedPlaybackClock(
                elapsed: player.livePlaybackTime,
                rate: player.nowPlayingPlaybackRate,
                duration: duration
            )
        }
        if let anchor = elapsedAnchor {
            let projected = anchor.elapsed
                + max(0, ProcessInfo.processInfo.systemUptime - anchor.uptime) * anchor.rate
            return Self.sanitizedPlaybackClock(elapsed: projected, rate: anchor.rate, duration: duration)
        }
        let fallbackElapsed = info[MPNowPlayingInfoPropertyElapsedPlaybackTime] as? TimeInterval ?? 0
        let fallbackRate = info[MPNowPlayingInfoPropertyPlaybackRate] as? Double ?? 0
        return Self.sanitizedPlaybackClock(elapsed: fallbackElapsed, rate: fallbackRate, duration: duration)
    }

    /// Single publication chokepoint for `nowPlayingInfo`. Every push
    /// (lyric line, artwork arrival, metadata refresh) re-anchors
    /// elapsed/rate from the live engine unless explicit values are given,
    /// and never regenerates the artwork already in `info`.
    private func publishNowPlayingInfo(elapsed explicitElapsed: TimeInterval? = nil,
                                       rate explicitRate: Double? = nil) {
        guard !info.isEmpty else { return }
        let live = (explicitElapsed == nil || explicitRate == nil)
            ? livePlaybackClock() : (elapsed: 0.0, rate: 0.0)
        let applied = Self.applyingLivePlaybackClock(
            to: info,
            elapsed: explicitElapsed ?? live.elapsed,
            rate: explicitRate ?? live.rate
        )
        info = applied.info
        elapsedAnchor = (applied.elapsed, applied.rate, ProcessInfo.processInfo.systemUptime)
        MPNowPlayingInfoCenter.default().nowPlayingInfo = info
        MPNowPlayingInfoCenter.default().playbackState = applied.rate > 0 ? .playing : .paused
    }

    private var isCarPlayConnected: Bool {
        #if os(iOS)
        return CarPlayConnector.shared.isConnected
        #else
        return false
        #endif
    }

    private init() {}

    func attach(to player: PlayerService) {
        self.player = player
        if isAttached {
            reassertRemoteCommands()
            return
        }
        isAttached = true
        #if os(iOS)
        UIApplication.shared.beginReceivingRemoteControlEvents()
        #endif
        playbackStateCancellables.removeAll()
        let center = MPRemoteCommandCenter.shared()

        center.playCommand.addTarget { [weak player] _ in
            PlaybackDiagnostics.note("remote play playing=\(player?.isPlaying == true)")
            guard let player, player.hasCurrentTrack else { return .noActionableNowPlayingItem }
            #if os(iOS)
            player.beginRemoteCommandBackgroundGuard(reason: "remote-play")
            #endif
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
            #if os(iOS)
            player.beginRemoteCommandBackgroundGuard(reason: "remote-toggle")
            #endif
            if player.isPlaying {
                player.pauseFromRemoteCommand()
            } else {
                player.resumePlaybackReliably(reason: "remote-toggle")
            }
            return .success
        }
        center.nextTrackCommand.addTarget { [weak player] _ in
            guard let player, player.hasCurrentTrack else { return .noActionableNowPlayingItem }
            #if os(iOS)
            player.beginRemoteCommandBackgroundGuard(reason: "remote-next")
            #endif
            player.next()
            return .success
        }
        center.previousTrackCommand.addTarget { [weak player] _ in
            guard let player, player.hasCurrentTrack else { return .noActionableNowPlayingItem }
            #if os(iOS)
            player.beginRemoteCommandBackgroundGuard(reason: "remote-previous")
            #endif
            player.previous()
            return .success
        }
        center.changePlaybackPositionCommand.addTarget { [weak player] event in
            guard let player, player.hasCurrentTrack else { return .noActionableNowPlayingItem }
            guard let event = event as? MPChangePlaybackPositionCommandEvent else { return .commandFailed }
            #if os(iOS)
            player.beginRemoteCommandBackgroundGuard(reason: "remote-seek")
            #endif
            player.seek(to: event.positionTime)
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

        // Playback-mode cycle in the Lock Screen card's left feedback slot
        // (bookmark command), title carries the current mode.
        updateBookmarkModeCommandTitle(for: player.playbackMode)
        center.bookmarkCommand.addTarget { [weak player] _ in
            guard let player else { return .noActionableNowPlayingItem }
            Task { @MainActor in
                player.cyclePlaybackModeForExternalControl()
                NowPlayingManager.shared.updateBookmarkModeCommandTitle(for: player.playbackMode)
            }
            return .success
        }

        // Shuffle / Repeat — backs the shuffle and repeat buttons on the CarPlay Now Playing screen.
        center.changeShuffleModeCommand.addTarget { [weak player] event in
            guard let player,
                  let event = event as? MPChangeShuffleModeCommandEvent else { return .commandFailed }
            let wantOn = event.shuffleType != .off
            player.applyExternalShuffle(wantOn)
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
            if let target { player.applyExternalRepeat(target) }
            return .success
        }

        player.$playbackMode
            .removeDuplicates()
            .sink { [weak self] mode in
                self?.updateBookmarkModeCommandTitle(for: mode)
                switch mode {
                case .shuffle:
                    center.changeShuffleModeCommand.currentShuffleType = .items
                    center.changeRepeatModeCommand.currentRepeatType = .all
                case .singleLoop:
                    center.changeShuffleModeCommand.currentShuffleType = .off
                    center.changeRepeatModeCommand.currentRepeatType = .one
                case .listLoop:
                    center.changeShuffleModeCommand.currentShuffleType = .off
                    center.changeRepeatModeCommand.currentRepeatType = .all
                case .sequential, .roaming:
                    center.changeShuffleModeCommand.currentShuffleType = .off
                    center.changeRepeatModeCommand.currentRepeatType = .off
                }
            }
            .store(in: &playbackStateCancellables)

        AccountStore.shared.$likedTrackIDs
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                self?.refreshLikeState()
            }
            .store(in: &playbackStateCancellables)

        #if os(iOS)
        Publishers.CombineLatest3(
            player.lyricsCursor.$activeIndex.removeDuplicates(),
            player.$lyrics,
            SettingsManager.shared.$showLockScreenLyrics.removeDuplicates()
        )
        // @Published emits in willSet, so a synchronous sink would read the
        // previous activeIndex/lyrics/setting back off the objects and the
        // lock screen would lag exactly one lyric line behind. Deferring to
        // the main queue (as the sinks below do) reads the stored values.
        .receive(on: DispatchQueue.main)
        .sink { [weak self] _, _, _ in
            self?.refreshBluetoothLyricsState(immediate: true)
        }
        .store(in: &playbackStateCancellables)
        #endif

        // Car Bluetooth AVRCP / CarPlay lyric surfaces re-resolve when a seek
        // shifts timing, play/pause flips, or the route moves to/from a car.
        player.lyricsCursor.$seekRevision
            .removeDuplicates()
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                self?.refreshBluetoothLyricsState(immediate: true)
            }
            .store(in: &playbackStateCancellables)

        player.$isPlaying
            .removeDuplicates()
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                self?.refreshBluetoothLyricsState(immediate: true)
            }
            .store(in: &playbackStateCancellables)

        BluetoothAudioMonitor.shared.$isBluetoothConnected
            .combineLatest(
                BluetoothAudioMonitor.shared.$isCarAudioConnected,
                BluetoothAudioMonitor.shared.$currentConnectionSessionID
            )
            .removeDuplicates { $0.0 == $1.0 && $0.1 == $1.1 && $0.2 == $1.2 }
            .receive(on: DispatchQueue.main)
            .sink { [weak self] bt, car, _ in
                // A fresh Bluetooth/car session with lyrics OFF must flush
                // clean metadata so the head unit drops any residual lyric.
                let forceClear = (bt || car)
                    && !SettingsManager.shared.bluetoothDeviceLyricsEnabled
                self?.refreshBluetoothLyricsState(immediate: true, forceRepublish: forceClear)
            }
            .store(in: &playbackStateCancellables)

        #if os(iOS)
        CarPlayConnector.shared.$isConnected
            .removeDuplicates()
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                self?.refreshBluetoothLyricsState(immediate: true)
            }
            .store(in: &playbackStateCancellables)
        #endif

        reassertRemoteCommands()
    }

    /// Re-enables every remote command. Under LiveContainer (and after some
    /// audio-session takeovers) the lock screen / Dynamic Island can show
    /// the song without playback controls until the commands are asserted
    /// again; this is cheap and safe to call on every reclaim/refresh.
    func updateBookmarkModeCommandTitle(for mode: PlaybackMode) {
        let bookmark = MPRemoteCommandCenter.shared().bookmarkCommand
        bookmark.localizedTitle = "切换播放模式（当前：\(mode.shortTitle)）"
        bookmark.localizedShortTitle = "模式·\(mode.shortTitle)"
        bookmark.isActive = (mode == .shuffle || mode == .roaming)
    }

    private func configureRemoteCommandAvailability(_ center: MPRemoteCommandCenter) {
        center.playCommand.isEnabled = true
        center.pauseCommand.isEnabled = true
        center.togglePlayPauseCommand.isEnabled = true
        center.nextTrackCommand.isEnabled = true
        center.previousTrackCommand.isEnabled = true
        center.changePlaybackPositionCommand.isEnabled = true
        center.changeShuffleModeCommand.isEnabled = true
        center.changeRepeatModeCommand.isEnabled = true

        // Left feedback slot of the native Lock Screen media card. Style is
        // read straight from UserDefaults (`settings.lockScreenLeftActionStyle`:
        // likeAndModeMenu / modeCycleOnly / likeOnly) so the settings UI can
        // own the picker without this manager depending on its lifecycle.
        switch LockScreenLeftActionStyle.current {
        case .modeCycleOnly:
            center.likeCommand.isEnabled = false
            center.bookmarkCommand.isEnabled = true
        case .likeOnly:
            center.likeCommand.isEnabled = true
            center.bookmarkCommand.isEnabled = false
        default:
            center.likeCommand.isEnabled = true
            center.bookmarkCommand.isEnabled = true
        }
        if let mode = player?.playbackMode {
            updateBookmarkModeCommandTitle(for: mode)
        }

        // Explicitly disable competing commands that can displace prev/next/scrubber
        // on the Lock Screen after AVKit, WKWebView, or system media interactions.
        center.skipForwardCommand.isEnabled = false
        center.skipBackwardCommand.isEnabled = false
        center.seekForwardCommand.isEnabled = false
        center.seekBackwardCommand.isEnabled = false
        center.dislikeCommand.isEnabled = false
        center.ratingCommand.isEnabled = false
        center.changePlaybackRateCommand.isEnabled = false
    }

    func reassertRemoteCommands() {
        #if os(iOS)
        UIApplication.shared.beginReceivingRemoteControlEvents()
        #endif
        configureRemoteCommandAvailability(MPRemoteCommandCenter.shared())
    }

    /// Re-pushes the full metadata + elapsed anchor and re-asserts the
    /// remote commands, e.g. when reclaiming the lock screen after another
    /// app's audio finishes or refreshing a car head unit.
    func forceRefresh(player: PlayerService, rebuildLockScreenArtwork: Bool = false) {
        reassertRemoteCommands()
        guard let track = player.currentTrack else { return }
        #if os(iOS)
        if #available(iOS 26.0, *), rebuildLockScreenArtwork {
            prewarmTask?.cancel()
            prewarmTask = nil
            prewarmedArtwork = [:]
            prewarmedArtworkOrder = []
            lockScreenArtworkStopped = false
            removeLockScreenArtwork(publish: false)
        }
        #endif
        let duration = player.duration > 0 ? player.duration : track.duration
        updateMetadata(
            for: track,
            duration: duration,
            elapsed: player.livePlaybackTime,
            rate: player.nowPlayingPlaybackRate,
            forceArtworkReload: rebuildLockScreenArtwork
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
        updateMetadata(for: track, duration: duration, elapsed: nil, rate: nil)
    }

    /// Nil elapsed/rate mean "not specified": a same-track refresh (duration
    /// correction, quality restore, reclaim) re-anchors from the live
    /// engine instead of resetting the scrubber to the track start, while a
    /// new track still starts at 0 (the live clock may still be the
    /// previous song's).
    func updateMetadata(for track: Track, duration: TimeInterval,
                        elapsed: TimeInterval?, rate: Double?,
                        forceArtworkReload: Bool = false) {
        let safeDuration = duration.isFinite && duration > 0 ? duration : max(track.duration, 1)
        let trackKey = "\(track.provider.rawValue):\(track.id):\(track.name)"
        let sameTrack = baseTrackKey == trackKey
        let live = sameTrack ? livePlaybackClock() : nil
        let clock = Self.sanitizedPlaybackClock(
            elapsed: elapsed ?? live?.elapsed ?? 0,
            // A same-track restart is still loading (live rate 0); keep
            // reporting playing at the Studio rate as before, only the
            // elapsed anchor changes.
            rate: rate ?? (live.flatMap { $0.rate > 0 ? $0.rate : nil })
                ?? ((player?.isPlaying ?? false)
                    ? Double(AudioStudioManager.shared.tuning.effectivePlaybackRate) : 0.0),
            duration: safeDuration
        )
        let safeElapsed = clock.elapsed
        let safeRate = clock.rate
        let previousInfo = info
        if !sameTrack {
            liveLyricBoundaryTask?.cancel()
            liveLyricBoundaryTask = nil
            residualClearTask?.cancel()
            residualClearTask = nil
        }
        let artworkChanged = forceArtworkReload
            || !sameTrack
            || representedTrack?.album.picUrl != track.album.picUrl
            || info[MPMediaItemPropertyArtwork] == nil
        representedTrack = track
        baseTrackKey = trackKey
        baseTitle = track.name
        baseArtist = track.artistNames
        baseAlbum = track.album.name
        appliedDisplay = nil

        info = [
            MPMediaItemPropertyTitle: track.name,
            MPMediaItemPropertyArtist: track.artistNames,
            MPMediaItemPropertyAlbumTitle: track.album.name,
            MPMediaItemPropertyPlaybackDuration: safeDuration,
            MPNowPlayingInfoPropertyElapsedPlaybackTime: safeElapsed,
            MPNowPlayingInfoPropertyPlaybackRate: safeRate,
            MPNowPlayingInfoPropertyDefaultPlaybackRate: 1.0,
            // Declare the session as audio so system surfaces treat it as a
            // complete now-playing app (best-effort hardening for #36/#40).
            MPNowPlayingInfoPropertyMediaType: MPNowPlayingInfoMediaType.audio.rawValue,
            MPNowPlayingInfoPropertyIsLiveStream: false,
            // Stable per-track identity so SpringBoard / MediaRemote bind the
            // Lock Screen card, Dynamic Island and animated artwork to this
            // item across metadata refreshes (#4/#25/#28).
            MPNowPlayingInfoPropertyExternalContentIdentifier: trackKey,
        ]
        if !artworkChanged, let existingArt = previousInfo[MPMediaItemPropertyArtwork] {
            // Same track (force refresh / reclaim): keep the already-pushed
            // artwork instead of dropping and re-pushing it, which flickers
            // the Dynamic Island cover.
            info[MPMediaItemPropertyArtwork] = existingArt
        }
        var publishedPrewarmedArtwork = false
        #if os(iOS)
        if #available(iOS 26.0, *) {
            if artworkChanged {
                // New cover: drop the previous song's pipeline state, but
                // hold its fullscreen artwork across the switch instead of
                // dropping back to square while the new 3:4 prepares.
                baseArtworkImage = nil
                artworkData = nil
                prewarmTask?.cancel()
                prewarmTask = nil
                if track.album.picUrl == nil {
                    removeLockScreenArtwork()
                } else {
                    cancelLockScreenArtworkRequest()
                }
                lockScreenArtworkStopped = false
                if let animated = previousInfo[MPNowPlayingInfoProperty3x4AnimatedArtwork] {
                    info[MPNowPlayingInfoProperty3x4AnimatedArtwork] = animated
                }
                if let animated = previousInfo[MPNowPlayingInfoProperty1x1AnimatedArtwork] {
                    info[MPNowPlayingInfoProperty1x1AnimatedArtwork] = animated
                }
                let settings = SettingsManager.shared
                if settings.lockScreenFullScreenArtworkEnabled,
                   !settings.lowPowerMode,
                   let picUrl = track.album.picUrl {
                    let wantFaceFraming = settings.lockScreenFaceFramingEnabled
                    if let prewarmed = prewarmedArtwork[picUrl],
                       prewarmed.useFaceFraming == wantFaceFraming,
                       let cover = UIImage(data: prewarmed.data) {
                        // Pre-warmed while the previous song played: publish
                        // square + 3:4 fullscreen atomically in the first
                        // write — zero square flash.
                        artworkData = prewarmed.data
                        baseArtworkImage = cover
                        info[MPMediaItemPropertyArtwork] =
                            MPMediaItemArtwork(boundsSize: cover.size) { _ in cover }
                        info[MPNowPlayingInfoProperty3x4AnimatedArtwork] = makeLockScreenArtwork(
                            trackKey: trackKey,
                            trackID: track.id,
                            data: prewarmed.data,
                            useFaceFraming: wantFaceFraming,
                            previewImage: prewarmed.preview,
                            fallbackImage: cover
                        )
                        publishedPrewarmedArtwork = true
                    }
                }
            } else {
                // Same artwork: keep the animated artwork too. Dropping it
                // here left the Lock Screen motion cover frozen on the
                // still frame after every force refresh / reclaim (#28).
                for key in [MPNowPlayingInfoProperty3x4AnimatedArtwork,
                            MPNowPlayingInfoProperty1x1AnimatedArtwork] {
                    if let animated = previousInfo[key] { info[key] = animated }
                }
            }
        }
        #endif
        applyDisplayFields(resolveDisplayFields(isPlaying: safeRate > 0))
        publishNowPlayingInfo(elapsed: safeElapsed, rate: safeRate)
        MPNowPlayingInfoCenter.default().playbackState = Self.resolvedLockScreenPlaybackState(
            isPlayingIntent: player?.isPlaying ?? (safeRate > 0),
            rate: safeRate
        )
        if artworkChanged || previousInfo.isEmpty {
            reassertRemoteCommands()
        }
        refreshLikeState()

        guard artworkChanged else { return }
        artworkTask?.cancel()
        #if os(iOS)
        animatedArtworkTask?.cancel()
        animatedArtworkTask = nil
        if publishedPrewarmedArtwork {
            if #available(iOS 26.0, *), let artworkData {
                let faceFraming = SettingsManager.shared.lockScreenFaceFramingEnabled
                Task { await LockScreenArtworkStore.shared.noteArtworkPublished(data: artworkData, useFaceFraming: faceFraming) }
                scheduleMotionLockScreenArtworkUpgrade(for: track, trackKey: trackKey, fallbackImage: baseArtworkImage)
                maybePrewarmNextLockScreenArtwork()
            }
            return
        }
        if #available(iOS 26.0, *),
           SettingsManager.shared.lockScreenFullScreenArtworkEnabled,
           !SettingsManager.shared.lowPowerMode,
           track.album.picUrl != nil {
            // Full-screen pipeline owns the artwork load (static 3:4
            // first, motion upgrade after); the square cover is held
            // pending so the first write is atomic.
            loadArtworkData(for: track, expectedTrackKey: trackKey)
            return
        }
        if #available(iOS 26.0, *), SettingsManager.shared.motionCoverEnabled {
            startAnimatedArtworkTask(for: track)
        }
        #endif
        // 1024px: the lock screen's tap-to-fullscreen artwork presentation
        // needs high-resolution art to engage.
        guard let url = track.album.picUrl?.resizedImageURL(1024) else {
            // No cover for this track: clear the previous song's artwork
            // instead of leaving it as a residual image.
            #if os(iOS)
            if #available(iOS 26.0, *),
               preparedLockScreenArtworkTrackKey != trackKey {
                removeLockScreenArtwork(publish: false)
            }
            #endif
            info.removeValue(forKey: MPMediaItemPropertyArtwork)
            publishNowPlayingInfo()
            return
        }
        artworkTask = Task { [weak self] in
            let apply: ImageCache.CachedImageHandler = { [weak self] image in
                guard let self, !Task.isCancelled, self.baseTrackKey == trackKey else { return }
                #if os(iOS)
                self.baseArtworkImage = image
                #endif
                let artwork = MPMediaItemArtwork(boundsSize: image.size) { _ in image }
                self.info[MPMediaItemPropertyArtwork] = artwork
                self.publishNowPlayingInfo()
            }
            if let image = await ImageCache.shared.image(for: url, onCachedImage: apply) {
                apply(image)
            }
        }
    }

    func updateElapsed(_ elapsed: TimeInterval, rate: Double, force: Bool = false) {
        // Never resurrect a cleared Now Playing entry with an elapsed-only
        // dictionary (a ghost lock-screen card with no controls).
        guard !info.isEmpty else { return }
        // Callers variously pass the deck tempo, the Studio rate, or 1;
        // a positive rate is normalized to the true audible rate (0 while
        // buffering/seeking) so the system extrapolates the scrubber at
        // the speed the audio actually advances. An explicit 0 (pause /
        // seek) is honored as-is.
        let effectiveRate = rate > 0 ? (player?.nowPlayingPlaybackRate ?? rate) : rate
        let clock = Self.sanitizedPlaybackClock(
            elapsed: elapsed, rate: effectiveRate,
            duration: info[MPMediaItemPropertyPlaybackDuration] as? TimeInterval)
        let now = ProcessInfo.processInfo.systemUptime
        if !force, let anchor = elapsedAnchor, anchor.rate == clock.rate {
            let projected = anchor.elapsed + max(0, now - anchor.uptime) * anchor.rate
            if abs(projected - clock.elapsed) < 0.85, clock.rate > 0 {
                // Still check for a lyric-line change on car routes, whose
                // advance differs from the lock-screen cursor.
                if carLyricsActive { refreshBluetoothLyricsState(immediate: true) }
                return
            }
        }
        #if os(iOS)
        if #available(iOS 26.0, *), clock.rate > 0, lockScreenArtworkStopped {
            lockScreenArtworkStopped = false
            if let prepared = preparedLockScreenArtwork,
               preparedLockScreenArtworkTrackKey == baseTrackKey {
                info[MPNowPlayingInfoProperty3x4AnimatedArtwork] = prepared
            } else if lockScreenArtworkTask == nil, representedTrack != nil {
                prepareLockScreenArtwork()
            }
        }
        #endif
        // Resolve any lyric-line change into `info` first, then publish
        // once with the explicit clock (no duplicate XPC push).
        refreshBluetoothLyricsState(immediate: true, publish: false)
        publishNowPlayingInfo(elapsed: clock.elapsed, rate: clock.rate)
        #if os(iOS)
        if #available(iOS 26.0, *),
           Self.shouldStopLockScreenArtwork(isPlayingIntent: player?.isPlaying ?? false, rate: clock.rate) {
            // Paused: stop pending encodes without removing the published
            // fullscreen cover (no square flash on pause/scrub).
            stopLockScreenArtwork()
        }
        #endif
    }

    func clear() {
        artworkTask?.cancel()
        artworkTask = nil
        liveLyricBoundaryTask?.cancel()
        liveLyricBoundaryTask = nil
        residualClearTask?.cancel()
        residualClearTask = nil
        #if os(iOS)
        animatedArtworkTask?.cancel()
        animatedArtworkTask = nil
        if #available(iOS 26.0, *) {
            prewarmTask?.cancel()
            prewarmTask = nil
            prewarmedArtwork = [:]
            prewarmedArtworkOrder = []
            removeLockScreenArtwork()
        }
        baseArtworkImage = nil
        artworkData = nil
        #endif
        representedTrack = nil
        baseTrackKey = nil
        baseTitle = ""
        baseArtist = ""
        baseAlbum = ""
        appliedDisplay = nil
        info = [:]
        elapsedAnchor = nil
        MPNowPlayingInfoCenter.default().nowPlayingInfo = nil
        MPNowPlayingInfoCenter.default().playbackState = .stopped
        MPRemoteCommandCenter.shared().likeCommand.isActive = false
    }

    // MARK: - Lyric display fields

    private var carLyricsActive: Bool {
        let settings = SettingsManager.shared
        guard settings.enhancedFeaturesEnabled else { return false }
        // Bluetooth route first: its switch alone decides (OFF must not be
        // overridden by the CarPlay switch); CarPlay only off Bluetooth.
        if BluetoothAudioMonitor.shared.isRouteBluetoothOrCar {
            return settings.bluetoothDeviceLyricsEnabled
        }
        return isCarPlayConnected && settings.carPlayNowPlayingLyricsEnabled
    }

    /// Upstream lock-screen fields, unless a car route's AVRCP/CarPlay
    /// lyrics are active, in which case the car field choice wins.
    private func resolveDisplayFields(isPlaying: Bool) -> DisplayFields {
        let base = DisplayFields(title: baseTitle, artist: baseArtist, album: baseAlbum)
        guard isPlaying, let player else { return base }
        let settings = SettingsManager.shared
        if carLyricsActive {
            guard let context = resolveLiveLyricContext(player: player) else { return base }
            let safeArtist = baseArtist.isEmpty ? "Coda" : baseArtist
            switch settings.carBluetoothLyricsMode {
            case .title:
                let combined = baseTitle.isEmpty ? safeArtist : "\(baseTitle) — \(safeArtist)"
                return DisplayFields(title: context.current, artist: combined, album: baseAlbum)
            case .artist:
                return DisplayFields(title: baseTitle, artist: context.current,
                                     album: baseAlbum.isEmpty ? safeArtist : baseAlbum)
            }
        }
        // HARD GATE: on a Bluetooth/car route with Bluetooth lyrics OFF,
        // never fall back to lock-screen lyrics — iOS sends the same
        // MPNowPlayingInfoCenter fields over AVRCP, so the fallback would
        // leak lyrics onto the head unit after the user turned them off.
        // (CarPlay's own lyrics switch still applies on a CarPlay route.)
        if BluetoothAudioMonitor.shared.isRouteBluetoothOrCar,
           !(settings.enhancedFeaturesEnabled && settings.bluetoothDeviceLyricsEnabled),
           !(isCarPlayConnected && settings.carPlayNowPlayingLyricsEnabled) {
            return base
        }
        #if os(iOS)
        guard settings.showLockScreenLyrics,
              let lines = player.lyrics?.lines,
              let index = player.lyricsCursor.activeIndex,
              lines.indices.contains(index) else { return base }
        let line = lines[index].text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !line.isEmpty else { return base }
        return DisplayFields(
            title: line,
            artist: baseArtist.isEmpty ? baseTitle : "\(baseTitle) — \(baseArtist)",
            album: nil
        )
        #else
        return base
        #endif
    }

    private func applyDisplayFields(_ display: DisplayFields) {
        appliedDisplay = display
        info[MPMediaItemPropertyTitle] = display.title
        info[MPMediaItemPropertyArtist] = display.artist
        if let album = display.album {
            info[MPMediaItemPropertyAlbumTitle] = album
        } else {
            info.removeValue(forKey: MPMediaItemPropertyAlbumTitle)
        }
    }

    /// Immediately applies a toggle of the independent
    /// `bluetoothDeviceLyricsEnabled` switch. Turning it OFF cancels pending
    /// lyric pushes, restores the real title/artist/album at once and
    /// force-republishes so no residual lyric stays on the head unit.
    func handleBluetoothLyricsToggleChanged(enabled: Bool) {
        residualClearTask?.cancel()
        residualClearTask = nil
        if !enabled {
            liveLyricBoundaryTask?.cancel()
            liveLyricBoundaryTask = nil
        }
        refreshBluetoothLyricsState(immediate: true, forceRepublish: !enabled)
    }

    /// Re-resolves the title/artist/album fields (lock-screen lyric or car
    /// AVRCP lyric) and pushes only when they actually change (or when
    /// `forceRepublish` clears residual Bluetooth lyrics). Name kept from
    /// the car-lyrics feature; settings didSets call it too.
    /// `publish: false` only resolves the fields into `info`; the caller
    /// (updateElapsed) then publishes once with its explicit clock.
    func refreshBluetoothLyricsState(immediate: Bool = false, publish: Bool = true,
                                     forceRepublish: Bool = false) {
        guard !info.isEmpty, baseTrackKey != nil, let player else { return }
        let display = resolveDisplayFields(isPlaying: player.isPlaying)
        let clearingResidual = Self.shouldForceClearResidualBluetoothLyrics(
            isBluetoothRoute: BluetoothAudioMonitor.shared.isRouteBluetoothOrCar,
            bluetoothDeviceLyricsEnabled: SettingsManager.shared.bluetoothDeviceLyricsEnabled,
            forceRepublish: forceRepublish,
            currentPublishedTitle: info[MPMediaItemPropertyTitle] as? String ?? "",
            currentPublishedArtist: info[MPMediaItemPropertyArtist] as? String ?? "",
            baseTitle: baseTitle,
            baseArtist: baseArtist
        )
        guard forceRepublish || clearingResidual || display != appliedDisplay else { return }
        applyDisplayFields(display)
        if clearingResidual && publish {
            reassertRemoteCommands()
            scheduleResidualBluetoothMetadataFlush(expectedTrackKey: baseTrackKey)
        }
        // Text-only lyric update: publishNowPlayingInfo re-anchors
        // elapsed/rate from the live engine and leaves the artwork keys
        // untouched, so the scrubber never snaps back to the track start
        // and the cover is not re-pushed per line.
        if publish { publishNowPlayingInfo() }
    }

    /// One clean follow-up metadata flush (~350ms later) after clearing
    /// Bluetooth lyrics, for head units that drop a single rapid AVRCP
    /// attribute update. Playback and remote controls are untouched.
    private func scheduleResidualBluetoothMetadataFlush(expectedTrackKey: String?) {
        residualClearTask?.cancel()
        guard let expectedTrackKey else { return }
        residualClearTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(350))
            guard !Task.isCancelled,
                  let self,
                  self.baseTrackKey == expectedTrackKey,
                  !self.info.isEmpty,
                  BluetoothAudioMonitor.shared.isRouteBluetoothOrCar,
                  !SettingsManager.shared.bluetoothDeviceLyricsEnabled else { return }
            self.applyDisplayFields(DisplayFields(
                title: self.baseTitle, artist: self.baseArtist, album: self.baseAlbum))
            self.publishNowPlayingInfo()
            self.reassertRemoteCommands()
            self.residualClearTask = nil
        }
    }

    /// Car-route lyric context with AVRCP/CarPlay advance compensation and
    /// a boundary timer so the head unit repaints on the line change.
    private func resolveLiveLyricContext(player: PlayerService) -> LiveLyricContext? {
        liveLyricBoundaryTask?.cancel()
        liveLyricBoundaryTask = nil
        let settings = SettingsManager.shared
        guard let lines = player.lyrics?.lines, !lines.isEmpty else { return nil }
        let speed = max(0.25, Double(AudioStudioManager.shared.tuning.effectivePlaybackRate))
        #if os(iOS)
        let outputLatency = AVAudioSession.sharedInstance().outputLatency
        #else
        let outputLatency = 0.0
        #endif
        let isCarPlay = isCarPlayConnected
        let advance: Double
        if isCarPlay && settings.carPlayNowPlayingLyricsEnabled
            && !BluetoothAudioMonitor.shared.isBluetoothConnected {
            // CarPlay paints through the local display pipeline, not AVRCP.
            advance = settings.carLyricOffset.map { min(3.0, max(-2.0, $0)) } ?? 0.18
        } else {
            advance = Self.carAdvance(manual: settings.carLyricOffset, outputLatency: outputLatency)
        }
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
                    self.refreshBluetoothLyricsState(immediate: true)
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

    #if os(iOS)
    @available(iOS 26.0, *)
    private func startAnimatedArtworkTask(for track: Track) {
        let supportedKeys = MPNowPlayingInfoCenter.supportedAnimatedArtworkKeys
        guard supportedKeys.contains(MPNowPlayingInfoProperty3x4AnimatedArtwork)
                || supportedKeys.contains(MPNowPlayingInfoProperty1x1AnimatedArtwork) else {
            return
        }

        let trackKey = baseTrackKey
        let cached = MotionCoverStore.shared.cached(for: track)
        animatedArtworkTask = Task { [weak self] in
            if cached == nil {
                // Skipping through songs should not trigger Apple Music lookups for each track.
                do { try await Task.sleep(for: .milliseconds(600)) } catch { return }
            }
            guard let videoURL = await MotionCoverStore.shared.video(for: track),
                  !Task.isCancelled else { return }

            let asset = AVURLAsset(url: videoURL)
            guard let videoTrack = try? await asset.loadTracks(withMediaType: .video).first,
                  !Task.isCancelled else { return }
            let naturalSize = (try? await videoTrack.load(.naturalSize)) ?? .zero
            let transform = (try? await videoTrack.load(.preferredTransform)) ?? .identity
            let transformed = naturalSize.applying(transform)
            let width = abs(transformed.width)
            let height = abs(transformed.height)
            guard width > 0, height > 0 else { return }

            let isTall = height > width * 1.15
            // The Lock Screen fullscreen slot is 3:4. A square (1:1) motion
            // cover published only under the 1x1 key left that slot on the
            // frozen still frame (#28), so conform square/wide videos into a
            // center-cropped 3:4 mp4 and publish under the 3x4 key whenever
            // the system supports it; fall back to the original file/key
            // when conforming fails or only 1x1 is supported.
            var publishURL = videoURL
            var key = isTall ? MPNowPlayingInfoProperty3x4AnimatedArtwork : MPNowPlayingInfoProperty1x1AnimatedArtwork
            if !isTall, supportedKeys.contains(MPNowPlayingInfoProperty3x4AnimatedArtwork),
               let conformed = await Self.conformedThreeByFourVideo(from: videoURL, asset: asset, track: videoTrack, displaySize: CGSize(width: width, height: height)),
               !Task.isCancelled {
                publishURL = conformed
                key = MPNowPlayingInfoProperty3x4AnimatedArtwork
            }
            guard supportedKeys.contains(key), !Task.isCancelled else { return }

            let generator = AVAssetImageGenerator(asset: AVURLAsset(url: publishURL))
            generator.appliesPreferredTrackTransform = true
            generator.requestedTimeToleranceBefore = .positiveInfinity
            generator.requestedTimeToleranceAfter = .positiveInfinity
            let previewCGImage = try? await generator.image(at: .zero).image
            guard !Task.isCancelled else { return }
            let previewImage = previewCGImage.map { UIImage(cgImage: $0) }

            let publishedURL = publishURL
            let artworkID = "\(track.album.id)-\(publishedURL.lastPathComponent)"
            let animatedArtwork = MPMediaItemAnimatedArtwork(
                artworkID: artworkID,
                previewImageRequestHandler: { _, completion in
                    completion(previewImage)
                },
                videoAssetFileURLRequestHandler: { _, completion in
                    completion(FileManager.default.fileExists(atPath: publishedURL.path) ? publishedURL : nil)
                }
            )

            guard let self, !Task.isCancelled, self.baseTrackKey == trackKey else { return }
            self.info[key] = animatedArtwork
            self.publishNowPlayingInfo()
        }
    }

    /// Center-crops a square/wide motion cover into a cached 1080×1440 (3:4)
    /// H.264 mp4 for the iOS 26 Lock Screen animated-artwork slot (#28).
    /// Returns nil on any failure; the caller then publishes the original.
    @available(iOS 26.0, *)
    private static func conformedThreeByFourVideo(
        from sourceURL: URL,
        asset: AVURLAsset,
        track: AVAssetTrack,
        displaySize: CGSize
    ) async -> URL? {
        let fileManager = FileManager.default
        guard let caches = fileManager.urls(for: .cachesDirectory, in: .userDomainMask).first else { return nil }
        let directory = caches.appendingPathComponent("LockScreenMotionArtwork", isDirectory: true)
        let size = (try? sourceURL.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
        let baseName = sourceURL.deletingPathExtension().lastPathComponent
        let output = directory.appendingPathComponent("\(baseName)-\(size)-3x4.mp4")
        if let existing = try? output.resourceValues(forKeys: [.fileSizeKey]).fileSize, existing > 0 {
            return output
        }
        do {
            try fileManager.createDirectory(at: directory, withIntermediateDirectories: true)
            let duration = try await asset.load(.duration)
            let naturalSize = try await track.load(.naturalSize)
            let preferredTransform = try await track.load(.preferredTransform)
            let transformedRect = CGRect(origin: .zero, size: naturalSize).applying(preferredTransform)
            guard displaySize.width > 0, displaySize.height > 0, duration.isValid, duration.seconds > 0 else { return nil }

            let composition = AVMutableComposition()
            guard let compositionTrack = composition.addMutableTrack(
                withMediaType: .video,
                preferredTrackID: kCMPersistentTrackID_Invalid
            ) else { return nil }
            try compositionTrack.insertTimeRange(
                CMTimeRange(start: .zero, duration: duration), of: track, at: .zero)

            let targetSize = CGSize(width: 1_080, height: 1_440)
            let scale = max(targetSize.width / displaySize.width, targetSize.height / displaySize.height)
            let tx = (targetSize.width - displaySize.width * scale) / 2
            let ty = (targetSize.height - displaySize.height * scale) / 2
            let transform = preferredTransform
                .concatenating(CGAffineTransform(translationX: -transformedRect.minX, y: -transformedRect.minY))
                .concatenating(CGAffineTransform(scaleX: scale, y: scale))
                .concatenating(CGAffineTransform(translationX: tx, y: ty))
            let layerInstruction = AVMutableVideoCompositionLayerInstruction(assetTrack: compositionTrack)
            layerInstruction.setTransform(transform, at: .zero)
            let instruction = AVMutableVideoCompositionInstruction()
            instruction.timeRange = CMTimeRange(start: .zero, duration: duration)
            instruction.layerInstructions = [layerInstruction]
            let videoComposition = AVMutableVideoComposition()
            videoComposition.renderSize = targetSize
            let nominalFPS = (try? await track.load(.nominalFrameRate)) ?? 30
            let fps = max(24, min(60, Int32(nominalFPS.rounded())))
            videoComposition.frameDuration = CMTime(value: 1, timescale: fps)
            videoComposition.instructions = [instruction]

            guard let exporter = AVAssetExportSession(
                asset: composition, presetName: AVAssetExportPresetHighestQuality) else { return nil }
            exporter.videoComposition = videoComposition
            exporter.shouldOptimizeForNetworkUse = true
            let partial = directory.appendingPathComponent("\(UUID().uuidString).partial.mp4")
            defer { try? fileManager.removeItem(at: partial) }
            try await exporter.export(to: partial, as: .mp4)
            try Task.checkCancellation()
            let exportedSize = (try? partial.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
            guard exportedSize > 0 else { return nil }
            if fileManager.fileExists(atPath: output.path) {
                try fileManager.removeItem(at: output)
            }
            try fileManager.moveItem(at: partial, to: output)
            return output
        } catch {
            return nil
        }
    }

    @available(iOS 26.0, *)
    private func loadArtworkData(for track: Track, expectedTrackKey: String) {
        guard let picUrl = track.album.picUrl else { return }
        let isNeteaseCover = URLComponents(string: picUrl)?.host?.lowercased()
            .hasSuffix(".music.126.net") == true
        guard let requestURL = isNeteaseCover
            ? picUrl.resizedImageURL(2048) : picUrl.resizedImageURL(1024) else {
            loadSquareArtwork(for: track, expectedTrackKey: expectedTrackKey)
            return
        }
        artworkTask?.cancel()
        artworkTask = Task { [weak self, requestURL] in
            do {
                var request = URLRequest(url: requestURL)
                request.cachePolicy = .returnCacheDataElseLoad
                let (data, _) = try await URLSession.shared.data(for: request)
                try Task.checkCancellation()
                guard let self,
                      self.baseTrackKey == expectedTrackKey,
                      self.representedTrack?.album.picUrl == picUrl else { return }
                guard SettingsManager.shared.lockScreenFullScreenArtworkEnabled,
                      !SettingsManager.shared.lowPowerMode else {
                    self.artworkData = nil
                    self.loadSquareArtwork(for: track, expectedTrackKey: expectedTrackKey)
                    return
                }
                guard let image = UIImage(data: data) else {
                    self.loadSquareArtwork(for: track, expectedTrackKey: expectedTrackKey)
                    return
                }
                self.artworkData = data
                self.baseArtworkImage = image
                let artwork = MPMediaItemArtwork(boundsSize: image.size) { _ in image }
                // Square + fullscreen in ONE atomic write: publishing the new square cover
                // while the previous song's animated artwork is still attached makes iOS 26
                // drop to the square first! Hold it in `pendingSquareArtwork` until ready.
                self.pendingSquareArtwork = artwork
                self.pendingSquareTrackKey = expectedTrackKey
                if !self.prepareLockScreenArtwork(fallbackImage: image) {
                    self.pendingSquareArtwork = nil
                    self.pendingSquareTrackKey = nil
                    if self.preparedLockScreenArtworkTrackKey != expectedTrackKey {
                        self.removeLockScreenArtwork(publish: false)
                    }
                    self.info[MPMediaItemPropertyArtwork] = artwork
                    self.publishNowPlayingInfo()
                }
            } catch {
                guard !Task.isCancelled, let self,
                      self.baseTrackKey == expectedTrackKey else { return }
                self.loadSquareArtwork(for: track, expectedTrackKey: expectedTrackKey)
            }
        }
    }


    /// Square-cover fallback load (full-screen pipeline unavailable or
    /// its data fetch failed).
    @available(iOS 26.0, *)
    private func loadSquareArtwork(for track: Track, expectedTrackKey: String) {
        artworkTask?.cancel()
        guard let url = track.album.picUrl?.resizedImageURL(1024) else {
            if preparedLockScreenArtworkTrackKey != expectedTrackKey {
                removeLockScreenArtwork(publish: false)
            }
            info.removeValue(forKey: MPMediaItemPropertyArtwork)
            publishNowPlayingInfo()
            return
        }
        artworkTask = Task { [weak self] in
            var appliedOnce = false
            let apply: ImageCache.CachedImageHandler = { [weak self] image in
                guard let self, !Task.isCancelled, self.baseTrackKey == expectedTrackKey else { return }
                appliedOnce = true
                self.baseArtworkImage = image
                if self.preparedLockScreenArtworkTrackKey != expectedTrackKey {
                    self.removeLockScreenArtwork(publish: false)
                }
                self.info[MPMediaItemPropertyArtwork] =
                    MPMediaItemArtwork(boundsSize: image.size) { _ in image }
                self.publishNowPlayingInfo()
            }
            if let image = await ImageCache.shared.image(for: url, onCachedImage: apply) {
                apply(image)
            } else {
                guard let self, !Task.isCancelled, self.baseTrackKey == expectedTrackKey else { return }
                if self.preparedLockScreenArtworkTrackKey != expectedTrackKey {
                    self.removeLockScreenArtwork(publish: false)
                }
                if !appliedOnce {
                    self.info.removeValue(forKey: MPMediaItemPropertyArtwork)
                    self.publishNowPlayingInfo()
                }
            }
        }
    }

    @available(iOS 26.0, *)
    func applyLockScreenArtworkPreference() {
        prewarmTask?.cancel()
        prewarmTask = nil
        prewarmedArtwork = [:]
        prewarmedArtworkOrder = []
        removeLockScreenArtwork()
        if SettingsManager.shared.lockScreenFullScreenArtworkEnabled,
           !SettingsManager.shared.lowPowerMode {
            lockScreenArtworkStopped = false
            if Self.shouldLoadLockScreenArtworkOnPreferenceChange(
                enabled: SettingsManager.shared.lockScreenFullScreenArtworkEnabled,
                lowPowerMode: SettingsManager.shared.lowPowerMode,
                hasTrack: representedTrack != nil && baseTrackKey != nil
            ), let track = representedTrack, let trackKey = baseTrackKey {
                artworkTask?.cancel()
                animatedArtworkTask?.cancel()
                animatedArtworkTask = nil
                loadArtworkData(for: track, expectedTrackKey: trackKey)
            } else if let player, player.currentTrack != nil {
                forceRefresh(player: player, rebuildLockScreenArtwork: true)
                return
            }
        } else {
            artworkTask?.cancel()
            artworkTask = nil
            artworkData = nil
            animatedArtworkTask?.cancel()
            animatedArtworkTask = nil
            if let track = representedTrack, let trackKey = baseTrackKey {
                if SettingsManager.shared.motionCoverEnabled {
                    startAnimatedArtworkTask(for: track)
                }
                loadSquareArtwork(for: track, expectedTrackKey: trackKey)
            }
        }
        reassertRemoteCommands()
    }

    /// Marks animated artwork as paused without removing the already-published fullscreen cover
    /// so pausing or scrubbing on the Lock Screen never flashes back to a square thumbnail.
    @available(iOS 26.0, *)
    private func stopLockScreenArtwork() {
        lockScreenArtworkStopped = true
        lockScreenArtworkTask?.cancel()
        lockScreenArtworkTask = nil
    }

    @available(iOS 26.0, *)
    private func cancelLockScreenArtworkRequest() {
        lockScreenArtworkTask?.cancel()
        lockScreenArtworkTask = nil
        motionArtworkTask?.cancel()
        motionArtworkTask = nil
        publishedMotionTrackKey = nil
        pendingSquareArtwork = nil
        pendingSquareTrackKey = nil
        lockScreenArtworkRequest?.cancel()
        lockScreenArtworkRequest = nil
        squareLockScreenArtworkRequest?.cancel()
        squareLockScreenArtworkRequest = nil
        lockScreenArtworkRequestID = nil
    }

    @available(iOS 26.0, *)
    private func removeLockScreenArtwork(publish: Bool = true) {
        lockScreenArtworkTask?.cancel()
        lockScreenArtworkTask = nil
        motionArtworkTask?.cancel()
        motionArtworkTask = nil
        publishedMotionTrackKey = nil
        pendingSquareArtwork = nil
        pendingSquareTrackKey = nil
        lockScreenArtworkRequest?.cancel()
        lockScreenArtworkRequest = nil
        squareLockScreenArtworkRequest?.cancel()
        squareLockScreenArtworkRequest = nil
        preparedLockScreenArtwork = nil
        preparedSquareLockScreenArtwork = nil
        preparedLockScreenArtworkTrackKey = nil
        Task { await LockScreenArtworkStore.shared.noteArtworkRemoved() }
        info.removeValue(forKey: MPNowPlayingInfoProperty3x4AnimatedArtwork)
        info.removeValue(forKey: MPNowPlayingInfoProperty1x1AnimatedArtwork)
        lockScreenArtworkRequestID = nil
        if publish, baseTrackKey != nil {
            publishNowPlayingInfo()
        }
    }

    @available(iOS 26.0, *)
    private func makeMotionLockScreenArtwork(
        trackKey: String,
        trackID: Int,
        videoURL: URL,
        previewImage: UIImage?,
        fallbackImage: UIImage
    ) -> MPMediaItemAnimatedArtwork {
        let requestID = UUID()
        lockScreenArtworkRequestID = requestID
        Self.lockScreenArtworkLogger.notice("Publishing real motion Lock Screen artwork for song \(trackID, privacy: .public), request \(requestID, privacy: .public)")
        let request = LockScreenArtworkRequest(id: requestID, motionVideoURL: videoURL)
        let artwork = MPMediaItemAnimatedArtwork(
            artworkID: LockScreenArtworkStore.motionIdentifier(videoURL: videoURL),
            previewImageRequestHandler: { _ in
                if let previewImage { return previewImage }
                guard let preview = try? await LockScreenArtworkStore.shared.motionPreviewData(from: videoURL),
                      let image = UIImage(data: preview) else {
                    return fallbackImage
                }
                return image
            },
            videoAssetFileURLRequestHandler: { _ in await request.fileURL() }
        )
        lockScreenArtworkRequest = request
        preparedLockScreenArtwork = artwork
        preparedLockScreenArtworkTrackKey = trackKey
        publishedMotionTrackKey = trackKey
        return artwork
    }

    @available(iOS 26.0, *)
    private func makeSquareMotionLockScreenArtwork(
        trackKey: String,
        trackID: Int,
        videoURL: URL,
        previewImage: UIImage?,
        fallbackImage: UIImage
    ) -> MPMediaItemAnimatedArtwork {
        let requestID = UUID()
        Self.lockScreenArtworkLogger.notice("Publishing 1:1 motion Lock Screen artwork for song \(trackID, privacy: .public), request \(requestID, privacy: .public)")
        let request = LockScreenArtworkRequest(id: requestID, squareMotionVideoURL: videoURL)
        let artwork = MPMediaItemAnimatedArtwork(
            artworkID: LockScreenArtworkStore.squareMotionIdentifier(videoURL: videoURL),
            previewImageRequestHandler: { _ in
                if let previewImage { return previewImage }
                guard let preview = try? await LockScreenArtworkStore.shared.squareMotionPreviewData(from: videoURL),
                      let image = UIImage(data: preview) else {
                    return fallbackImage
                }
                return image
            },
            videoAssetFileURLRequestHandler: { _ in await request.fileURL() }
        )
        squareLockScreenArtworkRequest = request
        preparedSquareLockScreenArtwork = artwork
        preparedLockScreenArtworkTrackKey = trackKey
        publishedMotionTrackKey = trackKey
        return artwork
    }

    /// Upgrades the Lock Screen 3:4 & 1:1 artwork slots to the real Apple Music animated video cover
    /// whenever one is cached or finishes downloading (#28), instead of leaving it frozen.
    @available(iOS 26.0, *)
    private func scheduleMotionLockScreenArtworkUpgrade(
        for track: Track,
        trackKey: String,
        fallbackImage: UIImage?
    ) {
        let settings = SettingsManager.shared
        let supportedKeys = MPNowPlayingInfoCenter.supportedAnimatedArtworkKeys
        let supports3x4 = supportedKeys.contains(MPNowPlayingInfoProperty3x4AnimatedArtwork)
        let supports1x1 = supportedKeys.contains(MPNowPlayingInfoProperty1x1AnimatedArtwork)
        guard settings.motionCoverEnabled,
              settings.lockScreenFullScreenArtworkEnabled,
              !settings.lowPowerMode,
              !lockScreenArtworkStopped,
              publishedMotionTrackKey != trackKey,
              supports3x4 || supports1x1 else { return }

        motionArtworkTask?.cancel()
        motionArtworkTask = Task { [weak self] in
            let videoURL: URL?
            if let cached = MotionCoverStore.shared.cached(for: track) {
                videoURL = cached
            } else {
                videoURL = await MotionCoverStore.shared.video(for: track)
            }
            guard !Task.isCancelled,
                  let self,
                  let videoURL,
                  self.baseTrackKey == trackKey,
                  !self.lockScreenArtworkStopped,
                  SettingsManager.shared.motionCoverEnabled,
                  SettingsManager.shared.lockScreenFullScreenArtworkEnabled,
                  !SettingsManager.shared.lowPowerMode else { return }

            let previewData = supports3x4 ? (try? await LockScreenArtworkStore.shared.motionPreviewData(from: videoURL)) : nil
            let squarePreviewData = supports1x1 ? (try? await LockScreenArtworkStore.shared.squareMotionPreviewData(from: videoURL)) : nil
            guard !Task.isCancelled,
                  self.baseTrackKey == trackKey,
                  !self.lockScreenArtworkStopped else { return }

            let fallback = fallbackImage ?? self.baseArtworkImage
                ?? (previewData.flatMap(UIImage.init(data:)))
                ?? (squarePreviewData.flatMap(UIImage.init(data:)))
            guard let fallback else { return }
            self.mergePendingSquareArtwork(for: trackKey)
            if supports3x4 {
                let preview = previewData.flatMap(UIImage.init(data:)) ?? fallback
                self.info[MPNowPlayingInfoProperty3x4AnimatedArtwork] = self.makeMotionLockScreenArtwork(
                    trackKey: trackKey,
                    trackID: track.id,
                    videoURL: videoURL,
                    previewImage: preview,
                    fallbackImage: fallback
                )
            }
            if supports1x1 {
                let sqPreview = squarePreviewData.flatMap(UIImage.init(data:)) ?? fallback
                self.info[MPNowPlayingInfoProperty1x1AnimatedArtwork] = self.makeSquareMotionLockScreenArtwork(
                    trackKey: trackKey,
                    trackID: track.id,
                    videoURL: videoURL,
                    previewImage: sqPreview,
                    fallbackImage: fallback
                )
            }
            self.publishNowPlayingInfo()
            Task {
                if supports3x4 {
                    await LockScreenArtworkStore.shared.noteMotionArtworkPublished(videoURL: videoURL)
                }
                if supports1x1 {
                    await LockScreenArtworkStore.shared.noteSquareMotionArtworkPublished(videoURL: videoURL)
                }
            }
        }
    }

    @available(iOS 26.0, *)
    private func makeLockScreenArtwork(
        trackKey: String,
        trackID: Int,
        data: Data,
        useFaceFraming: Bool,
        previewImage: UIImage?,
        fallbackImage: UIImage
    ) -> MPMediaItemAnimatedArtwork {
        let requestID = UUID()
        lockScreenArtworkRequestID = requestID
        Self.lockScreenArtworkLogger.notice("Publishing Lock Screen fullscreen artwork for song \(trackID, privacy: .public), request \(requestID, privacy: .public)")
        let request = LockScreenArtworkRequest(id: requestID, data: data, useFaceFraming: useFaceFraming)
        let artwork = MPMediaItemAnimatedArtwork(
            artworkID: LockScreenArtworkStore.identifier(data: data, useFaceFraming: useFaceFraming),
            previewImageRequestHandler: { _ in
                if let previewImage { return previewImage }
                guard let preview = try? await LockScreenArtworkStore.shared.previewData(from: data, useFaceFraming: useFaceFraming),
                      let image = UIImage(data: preview) else {
                    return fallbackImage
                }
                return image
            },
            videoAssetFileURLRequestHandler: { _ in await request.fileURL() }
        )
        lockScreenArtworkRequest = request
        preparedLockScreenArtwork = artwork
        preparedLockScreenArtworkTrackKey = trackKey
        return artwork
    }

    @available(iOS 26.0, *)
    @discardableResult
    private func prepareLockScreenArtwork(fallbackImage: UIImage? = nil) -> Bool {
        let settings = SettingsManager.shared
        guard settings.lockScreenFullScreenArtworkEnabled,
              !settings.lowPowerMode,
              !lockScreenArtworkStopped,
              MPNowPlayingInfoCenter.supportedAnimatedArtworkKeys.contains(
                MPNowPlayingInfoProperty3x4AnimatedArtwork
              ),
              let track = representedTrack,
              let trackKey = baseTrackKey,
              let data = artworkData,
              let fallbackImage = fallbackImage ?? UIImage(data: data) else { return false }
        let useFaceFraming = settings.lockScreenFaceFramingEnabled
        if let picUrl = track.album.picUrl,
           let cached = prewarmedArtwork[picUrl],
           cached.useFaceFraming == useFaceFraming {
            publishLockScreenArtwork(
                track: track,
                trackKey: trackKey,
                data: data,
                useFaceFraming: useFaceFraming,
                previewImage: cached.preview,
                fallbackImage: fallbackImage
            )
            return true
        }
        let requestID = UUID()
        lockScreenArtworkRequestID = requestID
        lockScreenArtworkTask?.cancel()
        lockScreenArtworkTask = Task { [weak self] in
            do {
                let previewData = try await LockScreenArtworkStore.shared.previewData(
                    from: data,
                    useFaceFraming: useFaceFraming
                )
                try Task.checkCancellation()
                guard let self,
                      self.lockScreenArtworkRequestID == requestID,
                      self.baseTrackKey == trackKey,
                      SettingsManager.shared.lockScreenFullScreenArtworkEnabled,
                      !SettingsManager.shared.lowPowerMode,
                      !self.lockScreenArtworkStopped else { return }
                guard let preview = UIImage(data: previewData) else {
                    self.mergePendingSquareArtwork(for: trackKey)
                    self.removeLockScreenArtwork()
                    self.maybePrewarmNextLockScreenArtwork()
                    return
                }
                self.publishLockScreenArtwork(
                    track: track,
                    trackKey: trackKey,
                    data: data,
                    useFaceFraming: useFaceFraming,
                    previewImage: preview,
                    fallbackImage: fallbackImage
                )
            } catch is CancellationError {
                // Superseded by track change or toggle-off.
            } catch {
                Self.lockScreenArtworkLogger.error("Failed to prepare Lock Screen artwork: \(error.localizedDescription, privacy: .public)")
                guard let self, self.lockScreenArtworkRequestID == requestID else { return }
                self.mergePendingSquareArtwork(for: trackKey)
                self.removeLockScreenArtwork()
                self.maybePrewarmNextLockScreenArtwork()
            }
        }
        return true
    }

    @available(iOS 26.0, *)
    private func mergePendingSquareArtwork(for trackKey: String) {
        if pendingSquareTrackKey == trackKey, let pendingSquareArtwork {
            info[MPMediaItemPropertyArtwork] = pendingSquareArtwork
        }
        pendingSquareArtwork = nil
        pendingSquareTrackKey = nil
    }

    @available(iOS 26.0, *)
    private func publishLockScreenArtwork(
        track: Track,
        trackKey: String,
        data: Data,
        useFaceFraming: Bool,
        previewImage: UIImage,
        fallbackImage: UIImage
    ) {
        let settings = SettingsManager.shared
        // If a real Apple Music motion cover is already cached locally, publish it immediately
        // instead of overwriting the Lock Screen with a frozen 2-frame still (#28).
        if Self.resolvedLockScreenArtworkSource(
            hasMotionVideo: MotionCoverStore.shared.cached(for: track) != nil,
            motionCoverEnabled: settings.motionCoverEnabled,
            lockScreenFullScreenEnabled: settings.lockScreenFullScreenArtworkEnabled,
            lowPowerMode: settings.lowPowerMode
        ) == .motionVideo, let motionURL = MotionCoverStore.shared.cached(for: track) {
            let supportedKeys = MPNowPlayingInfoCenter.supportedAnimatedArtworkKeys
            let supports3x4 = supportedKeys.contains(MPNowPlayingInfoProperty3x4AnimatedArtwork)
            let supports1x1 = supportedKeys.contains(MPNowPlayingInfoProperty1x1AnimatedArtwork)
            mergePendingSquareArtwork(for: trackKey)
            if supports3x4 {
                info[MPNowPlayingInfoProperty3x4AnimatedArtwork] = makeMotionLockScreenArtwork(
                    trackKey: trackKey,
                    trackID: track.id,
                    videoURL: motionURL,
                    previewImage: previewImage,
                    fallbackImage: fallbackImage
                )
            }
            if supports1x1 {
                info[MPNowPlayingInfoProperty1x1AnimatedArtwork] = makeSquareMotionLockScreenArtwork(
                    trackKey: trackKey,
                    trackID: track.id,
                    videoURL: motionURL,
                    previewImage: nil,
                    fallbackImage: fallbackImage
                )
            }
            publishNowPlayingInfo()
            Task {
                if supports3x4 {
                    await LockScreenArtworkStore.shared.noteMotionArtworkPublished(videoURL: motionURL)
                }
                if supports1x1 {
                    await LockScreenArtworkStore.shared.noteSquareMotionArtworkPublished(videoURL: motionURL)
                }
            }
            lockScreenArtworkTask = nil
            maybePrewarmNextLockScreenArtwork()
            return
        }

        mergePendingSquareArtwork(for: trackKey)
        info[MPNowPlayingInfoProperty3x4AnimatedArtwork] = makeLockScreenArtwork(
            trackKey: trackKey,
            trackID: track.id,
            data: data,
            useFaceFraming: useFaceFraming,
            previewImage: previewImage,
            fallbackImage: fallbackImage
        )
        publishNowPlayingInfo()
        Task { await LockScreenArtworkStore.shared.noteArtworkPublished(data: data, useFaceFraming: useFaceFraming) }
        lockScreenArtworkTask = nil
        scheduleMotionLockScreenArtworkUpgrade(for: track, trackKey: trackKey, fallbackImage: fallbackImage)
        maybePrewarmNextLockScreenArtwork()
    }

    @available(iOS 26.0, *)
    private func maybePrewarmNextLockScreenArtwork() {
        let settings = SettingsManager.shared
        guard settings.lockScreenFullScreenArtworkEnabled,
              !settings.lowPowerMode,
              !lockScreenArtworkStopped,
              lockScreenArtworkTask == nil,
              let next = player?.upcomingTracks.first,
              next.id != representedTrack?.id else { return }
        let network = DownloadManager.shared.network
        guard network.isKnown, network.connected, !network.expensive, !network.constrained else { return }
        let useFaceFraming = settings.lockScreenFaceFramingEnabled
        prewarmTask?.cancel()
        prewarmTask = Task(priority: .utility) { [weak self] in
            await self?.prewarmLockScreenArtwork(for: next, useFaceFraming: useFaceFraming)
        }
    }

    @available(iOS 26.0, *)
    private func prewarmLockScreenArtwork(for track: Track, useFaceFraming: Bool) async {
        guard let picUrl = track.album.picUrl else { return }
        if let existing = prewarmedArtwork[picUrl], existing.useFaceFraming == useFaceFraming { return }
        let isNeteaseCover = URLComponents(string: picUrl)?.host?.lowercased()
            .hasSuffix(".music.126.net") == true
        guard let requestURL = isNeteaseCover
            ? picUrl.resizedImageURL(2048) : picUrl.resizedImageURL(1024) else { return }
        do {
            try await Task.sleep(for: .seconds(3))
            var request = URLRequest(url: requestURL)
            request.cachePolicy = .returnCacheDataElseLoad
            let (data, _) = try await URLSession.shared.data(for: request)
            try Task.checkCancellation()
            let previewData = try await LockScreenArtworkStore.shared.previewData(
                from: data,
                useFaceFraming: useFaceFraming
            )
            try Task.checkCancellation()
            _ = try await LockScreenArtworkStore.shared.prepare(
                data: data,
                useFaceFraming: useFaceFraming,
                requestID: UUID(),
                onScreen: false
            )
            try Task.checkCancellation()
            guard let preview = UIImage(data: previewData) else { return }
            prewarmedArtwork[picUrl] = (data: data, preview: preview, useFaceFraming: useFaceFraming)
            prewarmedArtworkOrder.removeAll { $0 == picUrl }
            prewarmedArtworkOrder.append(picUrl)
            while prewarmedArtworkOrder.count > 2 {
                prewarmedArtwork.removeValue(forKey: prewarmedArtworkOrder.removeFirst())
            }
        } catch is CancellationError {
            // Superseded by track change.
        } catch {
            Self.lockScreenArtworkLogger.error("Failed to pre-warm Lock Screen artwork for song \(track.id, privacy: .public): \(String(describing: error), privacy: .public)")
        }
    }
    #endif
}
