import Combine
import Foundation
import MediaPlayer
#if os(iOS)
import AVFoundation
import os.log
import UIKit
#endif

/// System Now Playing integration: media keys, Control Center, lock-screen
/// metadata, Lock Screen / Dynamic Island live lyrics, car Bluetooth
/// AVRCP lyric injection into the same fields, and remote-command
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
    private var representedTrack: Track?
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
    private var appliedArtworkTrackKey: String?
    private var renderedArtworkLyricKey: String?
    private var coverRenderTask: Task<Void, Never>?

    // 1:1 Heartbeat iOS 26 Lock Screen Full-Screen Cover pipeline state
    private var artworkData: Data?
    private var lockScreenArtworkTask: Task<Void, Never>?
    private var pendingSquareArtwork: MPMediaItemArtwork?
    private var pendingSquareTrackKey: String?
    private var prewarmTask: Task<Void, Never>?
    private var lockScreenArtworkRequestID: UUID?
    private var lockScreenArtworkRequest: LockScreenArtworkRequest?
    private var preparedLockScreenArtwork: Any?
    private var preparedLockScreenArtworkTrackKey: String?
    private var prewarmedArtwork: [String: (data: Data, preview: UIImage, useFaceFraming: Bool)] = [:]
    private var prewarmedArtworkOrder: [String] = []
    private var lockScreenArtworkStopped = false
    private static let lockScreenArtworkLogger = Logger(
        subsystem: "wow.caicai.coda",
        category: "LockScreenArtwork"
    )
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

    /// Title/artist/album as the lock screen (and, over Bluetooth, the car
    /// head unit via AVRCP — both read this one Now Playing dictionary)
    /// should show them: while playing with text lyrics on, the current
    /// line takes the configured field (`.artist` keeps the song name and
    /// moves the singer to the album field; `.title` shows the line as the
    /// title and folds "song - singer" into the artist field). On a
    /// Bluetooth/car route with car lyrics on, the car field choice wins
    /// over the lock-screen one. Otherwise the base metadata.
    nonisolated static func resolvedDisplay(
        baseTitle: String,
        baseArtist: String,
        baseAlbum: String,
        lyricLine: String?,
        lockScreenEnabled: Bool,
        lockScreenMode: CarBluetoothLyricsMode,
        isPlaying: Bool,
        carBluetoothEnabled: Bool = false,
        carBluetoothMode: CarBluetoothLyricsMode = .title,
        isBluetoothOrCar: Bool = false
    ) -> DisplayFields {
        let safeArtist = baseArtist.isEmpty ? "Coda" : baseArtist
        let activeMode: CarBluetoothLyricsMode?
        if isBluetoothOrCar && carBluetoothEnabled {
            activeMode = carBluetoothMode
        } else if lockScreenEnabled {
            activeMode = lockScreenMode
        } else {
            activeMode = nil
        }
        guard let activeMode, isPlaying else {
            return DisplayFields(title: baseTitle, artist: safeArtist, album: baseAlbum)
        }
        let cleaned = (lyricLine ?? "")
            .replacingOccurrences(of: "\n", with: " ")
            .replacingOccurrences(of: "\r", with: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleaned.isEmpty else {
            return DisplayFields(title: baseTitle, artist: safeArtist, album: baseAlbum)
        }
        switch activeMode {
        case .title:
            let combinedArtist = baseTitle.isEmpty ? safeArtist : "\(baseTitle) - \(safeArtist)"
            return DisplayFields(title: cleaned, artist: combinedArtist, album: baseAlbum)
        case .artist:
            return DisplayFields(title: baseTitle, artist: cleaned,
                                 album: baseAlbum.isEmpty ? safeArtist : baseAlbum)
        }
    }

    /// Live Apple CarPlay connection state; always false off iOS, where
    /// `CarPlayConnector` does not exist.
    private var isCarPlayConnected: Bool {
        #if os(iOS)
        return CarPlayConnector.shared.isConnected
        #else
        return false
        #endif
    }

    private var isAttached = false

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

        // Live-lyric surfaces (lock screen / Dynamic Island / car Bluetooth
        // AVRCP) re-resolve whenever an input changes: a seek or timing
        // shift, lyrics arriving, play/pause, the audio route moving to or
        // from Bluetooth/car, low-power mode, or CarPlay connecting. All
        // sinks hop to the main queue and capture self weakly; re-attaching
        // replaces them via `playbackStateCancellables.removeAll()` above.
        player.lyricsCursor.$seekRevision
            .removeDuplicates()
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                self?.refreshBluetoothLyricsState(immediate: true)
            }
            .store(in: &playbackStateCancellables)

        player.$lyrics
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
            .combineLatest(BluetoothAudioMonitor.shared.$isCarAudioConnected)
            .removeDuplicates { $0.0 == $1.0 && $0.1 == $1.1 }
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                self?.refreshBluetoothLyricsState(immediate: true)
            }
            .store(in: &playbackStateCancellables)

        SettingsManager.shared.$lowPowerMode
            .removeDuplicates()
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                self?.refreshBluetoothLyricsState(immediate: true)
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
        // Used when restoring a paused session at launch: report rate 0 so
        // the system does not treat us as actively playing (which also
        // kicks off animated lock-screen artwork work during startup).
        updateMetadata(
            for: track,
            duration: duration,
            elapsed: 0,
            rate: 0
        )
    }

    func updateMetadata(for track: Track, duration: TimeInterval,
                        elapsed: TimeInterval, rate: Double) {
        let safeDuration = duration.isFinite && duration > 0 ? duration : max(track.duration, 1)
        let safeElapsed = elapsed.isFinite && elapsed >= 0 ? min(elapsed, safeDuration) : 0
        let trackKey = "\(track.provider.rawValue):\(track.id):\(track.name)"
        let sameTrack = baseTrackKey == trackKey
        let artworkChanged = !sameTrack
            || representedTrack?.album.picUrl != track.album.picUrl
            || info[MPMediaItemPropertyArtwork] == nil
        let previousInfo = info

        if !sameTrack {
            pendingLyricTask?.cancel()
            pendingLyricTask = nil
            liveLyricBoundaryTask?.cancel()
            liveLyricBoundaryTask = nil
        }
        baseTrackKey = trackKey
        representedTrack = track
        baseTrackTitle = track.name
        baseTrackArtist = track.artistNames
        baseTrackAlbum = track.album.name

        let settings = SettingsManager.shared
        let isCarPlay = isCarPlayConnected
        let isBluetoothOrCar = BluetoothAudioMonitor.shared.isRouteBluetoothOrCar
            || (isCarPlay && settings.carPlayNowPlayingLyricsEnabled)
        let effectiveCarLyricsEnabled = settings.enhancedFeaturesEnabled
            && (settings.carBluetoothLyricsEnabled
                || (isCarPlay && settings.carPlayNowPlayingLyricsEnabled))
        let isPlaying = (player?.isPlaying ?? false) && rate > 0
        let lyricContext = resolveLiveLyricContext(
            playing: isPlaying, isBluetoothOrCar: isBluetoothOrCar, isCarPlay: isCarPlay)
        let display = Self.resolvedDisplay(
            baseTitle: baseTrackTitle,
            baseArtist: baseTrackArtist,
            baseAlbum: baseTrackAlbum,
            lyricLine: lyricContext?.current,
            lockScreenEnabled: (settings.enhancedFeaturesEnabled && settings.lockScreenLyricsEnabled),
            lockScreenMode: settings.lockScreenLyricsMode,
            isPlaying: isPlaying,
            carBluetoothEnabled: effectiveCarLyricsEnabled,
            carBluetoothMode: settings.carBluetoothLyricsMode,
            isBluetoothOrCar: isBluetoothOrCar
        )

        var nextInfo: [String: Any] = [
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

        if artworkChanged {
            artworkTask?.cancel()
            #if os(iOS)
            baseArtworkImage = nil
            appliedArtworkTrackKey = nil
            renderedArtworkLyricKey = nil
            coverRenderTask?.cancel()
            coverRenderTask = nil
            artworkData = nil
            if #available(iOS 26.0, *) {
                prewarmTask?.cancel()
                prewarmTask = nil
                if track.album.picUrl == nil {
                    removeLockScreenArtwork()
                } else {
                    cancelLockScreenArtworkRequest()
                }
                lockScreenArtworkStopped = false
            }
            #endif
        } else if let existingArt = previousInfo[MPMediaItemPropertyArtwork] {
            // Same track (force refresh / reclaim): keep the already-pushed
            // artwork instead of dropping and re-pushing it, which flickers the
            // Dynamic Island cover.
            nextInfo[MPMediaItemPropertyArtwork] = existingArt
        }

        var publishedPrewarmedArtwork = false
        #if os(iOS)
        if #available(iOS 26.0, *),
           settings.lockScreenFullScreenArtworkEnabled,
           !settings.lowPowerMode,
           let picUrl = track.album.picUrl {
            let wantFaceFraming = settings.lockScreenFaceFramingEnabled
            if artworkChanged,
               let prewarmed = prewarmedArtwork[picUrl],
               prewarmed.useFaceFraming == wantFaceFraming,
               let cover = UIImage(data: prewarmed.data) {
                // Pre-warmed while the previous song played: publish square + 3:4 fullscreen
                // artwork atomically in the VERY FIRST write — zero square flash!
                artworkData = prewarmed.data
                baseArtworkImage = cover
                appliedArtworkTrackKey = trackKey
                renderedArtworkLyricKey = "plain:\(trackKey)"
                nextInfo[MPMediaItemPropertyArtwork] = MPMediaItemArtwork(boundsSize: cover.size) { _ in cover }
                nextInfo[MPNowPlayingInfoProperty3x4AnimatedArtwork] = makeLockScreenArtwork(
                    trackKey: trackKey,
                    trackID: track.id,
                    data: prewarmed.data,
                    useFaceFraming: wantFaceFraming,
                    previewImage: prewarmed.preview,
                    fallbackImage: cover
                )
                publishedPrewarmedArtwork = true
            } else {
                // Hold the previous song's fullscreen artwork across the switch instead of
                // dropping back to square while the new cover + 3:4 preview prepare.
                nextInfo[MPNowPlayingInfoProperty3x4AnimatedArtwork] = previousInfo[MPNowPlayingInfoProperty3x4AnimatedArtwork]
            }
        }
        #endif

        info = nextInfo
        MPNowPlayingInfoCenter.default().nowPlayingInfo = info
        MPNowPlayingInfoCenter.default().playbackState = rate > 0 ? .playing : .paused
        refreshLikeState()

        if !artworkChanged {
            #if os(iOS)
            if baseArtworkImage != nil, appliedArtworkTrackKey == trackKey {
                updateLockScreenCoverLyricsIfNeeded(context: lyricContext, isPlaying: isPlaying)
            }
            #endif
            return
        }

        if publishedPrewarmedArtwork {
            #if os(iOS)
            if #available(iOS 26.0, *), let artworkData {
                let faceFraming = settings.lockScreenFaceFramingEnabled
                Task { await LockScreenArtworkStore.shared.noteArtworkPublished(data: artworkData, useFaceFraming: faceFraming) }
                maybePrewarmNextLockScreenArtwork()
            }
            #endif
            return
        }

        loadArtwork(for: track, expectedTrackKey: trackKey)
    }

    private func loadArtwork(for track: Track, expectedTrackKey: String) {
        guard track.album.picUrl != nil else { return }
        #if os(iOS)
        if #available(iOS 26.0, *),
           SettingsManager.shared.lockScreenFullScreenArtworkEnabled,
           !SettingsManager.shared.lowPowerMode {
            loadArtworkData(for: track, expectedTrackKey: expectedTrackKey)
            return
        }
        #endif
        loadCachedArtwork(for: track, expectedTrackKey: expectedTrackKey)
    }

    private func loadCachedArtwork(for track: Track, expectedTrackKey: String) {
        artworkTask?.cancel()
        // 1024px: the lock screen's tap-to-fullscreen artwork presentation
        // needs high-resolution art to engage.
        guard let url = track.album.picUrl?.resizedImageURL(1024) else { return }
        artworkTask = Task { [weak self] in
            var appliedOnce = false
            let apply: ImageCache.CachedImageHandler = { [weak self] image in
                guard let self, !Task.isCancelled, self.baseTrackKey == expectedTrackKey else { return }
                #if os(iOS)
                if #available(iOS 26.0, *),
                   self.preparedLockScreenArtworkTrackKey == expectedTrackKey,
                   self.info[MPMediaItemPropertyArtwork] != nil {
                    return
                }
                #endif
                if appliedOnce { return }
                appliedOnce = true
                #if os(iOS)
                self.baseArtworkImage = image
                self.appliedArtworkTrackKey = expectedTrackKey
                self.renderedArtworkLyricKey = "plain:\(expectedTrackKey)"
                #endif
                let artwork = MPMediaItemArtwork(boundsSize: image.size) { _ in image }
                #if os(iOS)
                if #available(iOS 26.0, *),
                   SettingsManager.shared.lockScreenFullScreenArtworkEnabled,
                   !SettingsManager.shared.lowPowerMode,
                   !self.lockScreenArtworkStopped,
                   self.artworkData == nil,
                   self.baseTrackKey == expectedTrackKey,
                   let jpegData = image.jpegData(compressionQuality: 0.92) {
                    self.artworkData = jpegData
                    self.pendingSquareArtwork = artwork
                    self.pendingSquareTrackKey = expectedTrackKey
                    if self.prepareLockScreenArtwork(fallbackImage: image) {
                        return
                    }
                    self.pendingSquareArtwork = nil
                    self.pendingSquareTrackKey = nil
                }
                #endif
                self.info[MPMediaItemPropertyArtwork] = artwork
                MPNowPlayingInfoCenter.default().nowPlayingInfo = self.info
                #if os(iOS)
                let currentlyPlaying = (self.player?.isPlaying ?? false)
                    && ((self.info[MPNowPlayingInfoPropertyPlaybackRate] as? Double ?? 0) > 0)
                let carPlay = CarPlayConnector.shared.isConnected
                let ctx = self.resolveLiveLyricContext(
                    playing: currentlyPlaying,
                    isBluetoothOrCar: BluetoothAudioMonitor.shared.isRouteBluetoothOrCar
                        || (carPlay && SettingsManager.shared.carPlayNowPlayingLyricsEnabled),
                    isCarPlay: carPlay
                )
                self.updateLockScreenCoverLyricsIfNeeded(context: ctx, isPlaying: currentlyPlaying)
                #endif
            }
            if let image = await ImageCache.shared.image(for: url, onCachedImage: apply) {
                apply(image)
            } else {
                #if os(iOS)
                if #available(iOS 26.0, *),
                   SettingsManager.shared.lockScreenFullScreenArtworkEnabled,
                   let self, !Task.isCancelled,
                   self.baseTrackKey == expectedTrackKey {
                    self.removeLockScreenArtwork()
                }
                #endif
            }
            // Allow a later same-track refresh to retry a failed load.
            if self?.baseTrackKey == expectedTrackKey { self?.artworkTask = nil }
        }
    }

    /// The lyric context around the live playback position, or nil when no
    /// live-lyric surface (lock screen, cover, car Bluetooth AVRCP) needs
    /// it. Also arms a one-shot task for the next line boundary so lines
    /// land on time even between clock ticks. The look-ahead depends on the
    /// surface that will paint the line: a car head unit lags far behind
    /// SpringBoard, so the Bluetooth route uses `carAdvance`.
    private func resolveLiveLyricContext(
        playing: Bool, isBluetoothOrCar: Bool, isCarPlay: Bool = false
    ) -> LiveLyricContext? {
        liveLyricBoundaryTask?.cancel()
        liveLyricBoundaryTask = nil

        let settings = SettingsManager.shared
        let carLyricsOn = settings.carBluetoothLyricsEnabled
            || (isCarPlay && settings.carPlayNowPlayingLyricsEnabled)
        let needsLiveLyric = playing && settings.enhancedFeaturesEnabled && (
            (isBluetoothOrCar && carLyricsOn)
            || settings.lockScreenLyricsEnabled
            || (settings.lockScreenCoverLyricsEnabled && !settings.lowPowerMode)
        )
        guard needsLiveLyric, let player, let lines = player.lyrics?.lines,
              !lines.isEmpty else { return nil }

        let speed = max(0.25, Double(AudioStudioManager.shared.tuning.effectivePlaybackRate))
        #if os(iOS)
        let outputLatency = AVAudioSession.sharedInstance().outputLatency
        #else
        let outputLatency = 0.0
        #endif
        let advance: Double
        if isCarPlay && settings.carPlayNowPlayingLyricsEnabled
            && !BluetoothAudioMonitor.shared.isBluetoothConnected {
            // CarPlay paints through the local display pipeline, not AVRCP,
            // so it takes the lock-screen-style advance with the car offset.
            advance = Self.lockScreenAdvance(manual: settings.carLyricOffset)
        } else if isBluetoothOrCar && carLyricsOn {
            advance = Self.carAdvance(manual: settings.carLyricOffset, outputLatency: outputLatency)
        } else {
            advance = Self.lockScreenAdvance(manual: settings.lockScreenLyricOffset)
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

    /// Re-resolves the Lock Screen / Dynamic Island / car Bluetooth AVRCP
    /// text fields (and the optional cover lyrics) from the base metadata.
    /// Pushes only when the displayed fields actually change — i.e. on a
    /// lyric-line change — so no surface repaints per clock tick. Turning a
    /// feature off, pausing, or leaving the Bluetooth/car route restores
    /// the base fields through this same path.
    func refreshBluetoothLyricsState(immediate: Bool = false) {
        guard !info.isEmpty, baseTrackKey != nil else { return }
        let settings = SettingsManager.shared
        let isCarPlay = isCarPlayConnected
        let isBluetoothOrCar = BluetoothAudioMonitor.shared.isRouteBluetoothOrCar
            || (isCarPlay && settings.carPlayNowPlayingLyricsEnabled)
        let effectiveCarLyricsEnabled = settings.enhancedFeaturesEnabled
            && (settings.carBluetoothLyricsEnabled
                || (isCarPlay && settings.carPlayNowPlayingLyricsEnabled))
        let isPlaying = player?.isPlaying ?? false
        let lyricContext = resolveLiveLyricContext(
            playing: isPlaying, isBluetoothOrCar: isBluetoothOrCar, isCarPlay: isCarPlay)
        let display = Self.resolvedDisplay(
            baseTitle: baseTrackTitle,
            baseArtist: baseTrackArtist,
            baseAlbum: baseTrackAlbum,
            lyricLine: lyricContext?.current,
            lockScreenEnabled: (settings.enhancedFeaturesEnabled && settings.lockScreenLyricsEnabled),
            lockScreenMode: settings.lockScreenLyricsMode,
            isPlaying: isPlaying,
            carBluetoothEnabled: effectiveCarLyricsEnabled,
            carBluetoothMode: settings.carBluetoothLyricsMode,
            isBluetoothOrCar: isBluetoothOrCar
        )
        #if os(iOS)
        updateLockScreenCoverLyricsIfNeeded(context: lyricContext, isPlaying: isPlaying)
        if #available(iOS 26.0, *), (!settings.lockScreenFullScreenArtworkEnabled || settings.lowPowerMode) {
            if info[MPNowPlayingInfoProperty3x4AnimatedArtwork] != nil || info[MPNowPlayingInfoProperty1x1AnimatedArtwork] != nil {
                removeLockScreenArtwork()
            }
        }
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
                self?.refreshBluetoothLyricsState(immediate: true)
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

    /// Lock-screen name for the same unified refresh, kept for existing
    /// callers; the car Bluetooth branch resolves inside it.
    func refreshLockScreenLyricsState(immediate: Bool = false) {
        refreshBluetoothLyricsState(immediate: immediate)
    }

    #if os(iOS)
    /// Cover-artwork lyrics, independently switchable. Off (the default):
    /// the plain cover is restored at most once and then never redrawn.
    /// On: three lines (previous / current bold / next) are composited at
    /// the cover's bottom and re-rendered only when the line changes.
    private func updateLockScreenCoverLyricsIfNeeded(context: LiveLyricContext?, isPlaying: Bool) {
        guard let baseImage = baseArtworkImage, let trackKey = baseTrackKey else { return }
        let settings = SettingsManager.shared
        // On iOS 26+ when full-screen 3:4 Lock Screen artwork is active, never overwrite
        // `MPMediaItemPropertyArtwork` on each lyric line — mutating the square cover knocks
        // iOS 26 Lock Screen back out of fullscreen cover mode.
        if #available(iOS 26.0, *),
           settings.lockScreenFullScreenArtworkEnabled,
           !settings.lowPowerMode,
           info[MPNowPlayingInfoProperty3x4AnimatedArtwork] != nil {
            return
        }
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

    // MARK: - 1:1 Heartbeat iOS 26 Full-Screen Lock Screen Artwork Pipeline

    @available(iOS 26.0, *)
    private func loadArtworkData(for track: Track, expectedTrackKey: String) {
        guard let picUrl = track.album.picUrl else { return }
        let isNeteaseCover = URLComponents(string: picUrl)?.host?.lowercased()
            .hasSuffix(".music.126.net") == true
        guard let requestURL = isNeteaseCover
            ? picUrl.resizedImageURL(2048) : picUrl.resizedImageURL(1024) else {
            loadCachedArtwork(for: track, expectedTrackKey: expectedTrackKey)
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
                guard let image = UIImage(data: data) else {
                    self.loadCachedArtwork(for: track, expectedTrackKey: expectedTrackKey)
                    return
                }
                self.artworkData = data
                self.baseArtworkImage = image
                self.appliedArtworkTrackKey = expectedTrackKey
                self.renderedArtworkLyricKey = "plain:\(expectedTrackKey)"
                let artwork = MPMediaItemArtwork(boundsSize: image.size) { _ in image }
                // Square + fullscreen in ONE atomic write: publishing the new square cover
                // while the previous song's animated artwork is still attached makes iOS 26
                // drop to the square first! Hold it in `pendingSquareArtwork` until ready.
                self.pendingSquareArtwork = artwork
                self.pendingSquareTrackKey = expectedTrackKey
                if !self.prepareLockScreenArtwork(fallbackImage: image) {
                    self.pendingSquareArtwork = nil
                    self.pendingSquareTrackKey = nil
                    self.info[MPMediaItemPropertyArtwork] = artwork
                    MPNowPlayingInfoCenter.default().nowPlayingInfo = self.info
                }
            } catch {
                guard !Task.isCancelled, let self,
                      self.baseTrackKey == expectedTrackKey else { return }
                self.loadCachedArtwork(for: track, expectedTrackKey: expectedTrackKey)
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
        if !lockScreenArtworkStopped,
           SettingsManager.shared.lockScreenFullScreenArtworkEnabled,
           !SettingsManager.shared.lowPowerMode,
           let track = representedTrack,
           let trackKey = baseTrackKey {
            artworkTask?.cancel()
            loadArtwork(for: track, expectedTrackKey: trackKey)
        }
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
        pendingSquareArtwork = nil
        pendingSquareTrackKey = nil
        lockScreenArtworkRequest?.cancel()
        lockScreenArtworkRequest = nil
        lockScreenArtworkRequestID = nil
    }

    @available(iOS 26.0, *)
    private func removeLockScreenArtwork() {
        lockScreenArtworkTask?.cancel()
        lockScreenArtworkTask = nil
        pendingSquareArtwork = nil
        pendingSquareTrackKey = nil
        lockScreenArtworkRequest?.cancel()
        lockScreenArtworkRequest = nil
        preparedLockScreenArtwork = nil
        preparedLockScreenArtworkTrackKey = nil
        Task { await LockScreenArtworkStore.shared.noteArtworkRemoved() }
        info.removeValue(forKey: MPNowPlayingInfoProperty3x4AnimatedArtwork)
        info.removeValue(forKey: MPNowPlayingInfoProperty1x1AnimatedArtwork)
        lockScreenArtworkRequestID = nil
        if baseTrackKey != nil {
            MPNowPlayingInfoCenter.default().nowPlayingInfo = info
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
        mergePendingSquareArtwork(for: trackKey)
        info[MPNowPlayingInfoProperty3x4AnimatedArtwork] = makeLockScreenArtwork(
            trackKey: trackKey,
            trackID: track.id,
            data: data,
            useFaceFraming: useFaceFraming,
            previewImage: previewImage,
            fallbackImage: fallbackImage
        )
        MPNowPlayingInfoCenter.default().nowPlayingInfo = info
        Task { await LockScreenArtworkStore.shared.noteArtworkPublished(data: data, useFaceFraming: useFaceFraming) }
        lockScreenArtworkTask = nil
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

    func updateElapsed(_ elapsed: TimeInterval, rate: Double) {
        // Never resurrect a cleared Now Playing entry with an elapsed-only
        // dictionary (a ghost lock-screen card with no controls).
        guard !info.isEmpty else { return }
        #if os(iOS)
        if #available(iOS 26.0, *), rate > 0, lockScreenArtworkStopped {
            lockScreenArtworkStopped = false
            if let prepared = preparedLockScreenArtwork,
               preparedLockScreenArtworkTrackKey == baseTrackKey {
                info[MPNowPlayingInfoProperty3x4AnimatedArtwork] = prepared
            } else if lockScreenArtworkTask == nil, representedTrack != nil {
                prepareLockScreenArtwork()
            }
        }
        #endif
        info[MPNowPlayingInfoPropertyElapsedPlaybackTime] = elapsed
        info[MPNowPlayingInfoPropertyPlaybackRate] = rate
        // Detect a lyric-line change (pause restores the base fields);
        // pushes only when the displayed fields actually change. Toggling
        // the features off restores the base fields from the settings
        // didSet, so no per-tick work is needed while every surface is off.
        let settings = SettingsManager.shared
        let isCarPlay = isCarPlayConnected
        let carLyricsActive = settings.enhancedFeaturesEnabled
            && (settings.carBluetoothLyricsEnabled
                || (isCarPlay && settings.carPlayNowPlayingLyricsEnabled))
            && (BluetoothAudioMonitor.shared.isRouteBluetoothOrCar || isCarPlay)
        if rate == 0
            || (settings.enhancedFeaturesEnabled && settings.lockScreenLyricsEnabled)
            || (settings.enhancedFeaturesEnabled && settings.lockScreenCoverLyricsEnabled)
            || carLyricsActive {
            refreshBluetoothLyricsState(immediate: true)
        }
        MPNowPlayingInfoCenter.default().nowPlayingInfo = info
        MPNowPlayingInfoCenter.default().playbackState = rate > 0 ? .playing : .paused
        #if os(iOS)
        if #available(iOS 26.0, *), rate == 0 {
            stopLockScreenArtwork()
        }
        #endif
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
        if #available(iOS 26.0, *) {
            prewarmTask?.cancel()
            prewarmTask = nil
            prewarmedArtwork = [:]
            prewarmedArtworkOrder = []
            removeLockScreenArtwork()
        }
        baseArtworkImage = nil
        appliedArtworkTrackKey = nil
        renderedArtworkLyricKey = nil
        artworkData = nil
        #endif
        baseTrackKey = nil
        representedTrack = nil
        baseTrackTitle = ""
        baseTrackArtist = ""
        baseTrackAlbum = ""
        info = [:]
        MPNowPlayingInfoCenter.default().nowPlayingInfo = nil
        MPNowPlayingInfoCenter.default().playbackState = .stopped
        MPRemoteCommandCenter.shared().likeCommand.isActive = false
    }
}
