import Combine
import AVFoundation
import Foundation
#if os(iOS)
import UIKit
#else
import AppKit
import CoreAudio
#endif

enum RepeatMode: String, CaseIterable {
    case off, all, one

    var next: RepeatMode {
        switch self {
        case .off: return .all
        case .all: return .one
        case .one: return .off
        }
    }
}

/// Where playback started from — listed under "Recently Played" in the Dock
/// menu, where picking one reloads it and starts playing again.
///
/// This is deliberately separate from `PlaySource`: heartbeat mode plays out
/// of the liked-songs playlist for scrobbling purposes, but as a *place* it is
/// its own thing, and the recents page has no source at all.
struct PlayContext: Codable, Hashable {
    enum Kind: String, Codable {
        /// Reloaded by id.
        case playlist, album, artist
        /// Fixed per-account entry points, each reloaded from its own API.
        case daily, cloud, recents, heartbeat, fm
    }

    let kind: Kind
    /// Zero for the fixed entry points, which have no id of their own.
    let id: Int
    let name: String

    static func playlist(id: Int, name: String) -> PlayContext {
        .init(kind: .playlist, id: id, name: name)
    }

    static func album(id: Int, name: String) -> PlayContext {
        .init(kind: .album, id: id, name: name)
    }

    static func artist(id: Int, name: String) -> PlayContext {
        .init(kind: .artist, id: id, name: name)
    }

    static let mergedFavoritesID = -9_900_001

    static var mergedFavorites: PlayContext {
        .init(kind: .playlist, id: mergedFavoritesID, name: String(localized: "全平台收藏歌单"))
    }

    static var daily: PlayContext { .init(kind: .daily, id: 0, name: String(localized: "每日推荐")) }
    static var cloud: PlayContext { .init(kind: .cloud, id: 0, name: String(localized: "音乐云盘")) }
    static var recents: PlayContext { .init(kind: .recents, id: 0, name: String(localized: "最近播放")) }
    static var heartbeat: PlayContext { .init(kind: .heartbeat, id: 0, name: String(localized: "心动模式")) }
    static var fm: PlayContext { .init(kind: .fm, id: 0, name: String(localized: "私人漫游")) }

    /// Identity is the place, not its current title — a renamed playlist is
    /// still the same entry in the recents list.
    static func == (lhs: PlayContext, rhs: PlayContext) -> Bool {
        lhs.kind == rhs.kind && lhs.id == rhs.id
    }

    func hash(into hasher: inout Hasher) {
        hasher.combine(kind)
        hasher.combine(id)
    }
}

enum RightPanel {
    case lyrics, queue
}

/// The player on both platforms: queue, shuffle/repeat, personal FM, URL
/// resolution, lyrics and playback history, backed by MeloX's two-deck engine
/// (`AudioPlaybackEngine`), which also runs AutoMix hand-overs.
/// High-frequency playback position, isolated so per-tick updates only
/// re-render the scrubbers/lyrics that observe it — not every view holding
/// the PlayerService.
@MainActor
final class PlaybackClock: ObservableObject {
    @Published var progress: TimeInterval = 0
}

/// A running AutoMix hand-over, for the quality badge (MeloX's 混音中 pill).
/// Isolated like `PlaybackClock`: the engine reports progress about every
/// 80 ms, and only whole-percent changes are published, so the transition
/// re-renders that badge alone rather than every view holding the player.
@MainActor
final class AutoMixTransitionStatus: ObservableObject {
    /// Whole percent, 0...100; nil while no hand-over runs.
    @Published private(set) var percent: Int?
    /// The song being mixed in.
    @Published private(set) var incomingTitle: String?

    var isActive: Bool { percent != nil }

    fileprivate func begin(incomingTitle: String) {
        self.incomingTitle = incomingTitle
        percent = 0
    }

    fileprivate func update(progress: Double) {
        guard percent != nil, progress.isFinite else { return }
        let value = Int((min(max(progress, 0), 1) * 100).rounded(.down))
        if value != percent { percent = value }
    }

    fileprivate func end() {
        if percent != nil { percent = nil }
        if incomingTitle != nil { incomingTitle = nil }
    }
}

@MainActor
final class PlayerService: ObservableObject {
    static let shared = PlayerService()

    // MARK: - Observable state

    @Published private(set) var queue: [Track] = []
    @Published private(set) var shuffledQueue: [Track] = []
    @Published private(set) var playNextList: [Track] = []
    @Published private(set) var currentIndex = -1
    @Published private(set) var currentTrack: Track? {
        didSet {
            if currentTrack?.id != oldValue?.id || currentTrack?.provider != oldValue?.provider {
                interruptRebuffering()
                rebufferHistory = RebufferHistory()
            }
            guard currentTrack?.id != oldValue?.id else { return }
            lyricsTimingSteps = currentTrack.map {
                UserDefaults.standard.integer(forKey: "lyrics.timing.\($0.id)")
            } ?? 0
        }
    }
    /// Positive values display lyrics earlier; integer tenths avoid rounding drift.
    @Published private(set) var lyricsTimingSteps = 0 {
        didSet {
            updateLyricsCursor(at: livePlaybackTime)
            bumpLyricsSeekRevision()
        }
    }
    var lyricsTimeOffset: TimeInterval { Double(lyricsTimingSteps) / 10 }

    func adjustLyricsTiming(by steps: Int) {
        setLyricsTiming(steps: lyricsTimingSteps + steps)
    }

    func setLyricsTiming(steps: Int) {
        guard let track = currentTrack else { return }
        lyricsTimingSteps = steps
        scheduleLyricsResync()
        let key = "lyrics.timing.\(track.id)"
        if steps == 0 { UserDefaults.standard.removeObject(forKey: key) }
        else { UserDefaults.standard.set(steps, forKey: key) }
    }
    private var playbackAccountID: Int?
    @Published private(set) var source: PlaySource = .none
    private let qishuiContinuation = QishuiQueueContinuation()
    private var qishuiFeedDrained = false
    @Published private var isLoadingQishuiFeed = false
    @Published private(set) var pendingQishuiScene: QishuiListeningScene?
    @Published private var fmLoadID: UUID?

    var showsPlaybackLoading: Bool {
        isLoadingQishuiFeed || fmLoadID != nil
            || (isPlaying && (trackResolution?.generation == resolveGeneration || isBuffering))
    }
    @Published private var trackResolution: (generation: Int, task: Task<Void, Never>)?
    private var qishuiPrefetch: (trackID: String, quality: AudioQuality, task: Task<Void, Never>)?
    @Published private(set) var isPlaying = false {
        didSet {
            if oldValue != isPlaying {
                interruptRebuffering()
                PlaybackDiagnostics.note("isPlaying \(isPlaying) engine=\(engine.state) at=\(Int(progress)) "
                    + "app=\(Self.appStateName)")
                // An idle clock ticks slowly; playing must not wait for its next tick.
                if isPlaying { startClockSampling() }
            }
            updateLyricsCursor(at: livePlaybackTime); samplePlaybackReporting()
        }
    }
    @Published private(set) var isBuffering = false {
        didSet { updateLyricsCursor(at: livePlaybackTime); samplePlaybackReporting() }
    }
    @Published private(set) var duration: TimeInterval = 0
    /// The file or address playing, for its bitrate (`PlaybackBitrate`).
    private(set) var currentAudioURL: URL?
    typealias AudioQualityBadgeState = PlaybackState.AudioQualityBadge
    /// Keep the last resolved badge while the next stream is being resolved.
    @Published private(set) var audioQualityBadgeState: AudioQualityBadgeState?
    @Published private(set) var servedQishuiQualityOption: AudioQualityOption?
    @Published private(set) var servedQuality: String? {
        didSet {
            // A third-party stream keeps its "external source" badge; the
            // badge reads the served tier alongside it.
            if let servedQuality, !servedQuality.isEmpty, externalSource == nil {
                audioQualityBadgeState = .quality(servedQuality)
            }
        }
    }
    @Published private(set) var isSwitchingAudioQuality = false
    private var isReplacingQualityStream = false
    /// The quality title of the third-party stream, with its bitrate.
    @Published private(set) var externalQualityTitle: String?
    /// Bits per second the third-party source reported, kept with its cached copy.
    private var externalBitrate: Int?
    @Published private(set) var externalSource: String? {
        didSet {
            if externalSource == nil { externalQualityTitle = nil; externalBitrate = nil }
            if externalSource != nil {
                audioQualityBadgeState = .externalSource
            } else if oldValue != nil, let servedQuality, !servedQuality.isEmpty {
                audioQualityBadgeState = .quality(servedQuality)
            }
        }
    }
    @Published private(set) var isTrial = false
    let clock = PlaybackClock()
    let lyricsCursor = LyricsCursor()
    /// 显示轨 cursor：流式歌词视图用，含融入的制作人员行；`lyricsCursor`
    /// 保持纯演唱歌词，供锁屏/蓝牙/CarPlay/小组件/高潮定位/K歌使用。
    let displayLyricsCursor = LyricsCursor()
    let sleepTimer = SleepTimer()
    /// Passthrough to the clock so existing `progress` reads/writes keep working.
    var progress: TimeInterval {
        get { clock.progress }
        set { clock.progress = newValue }
    }
    /// Unified mutually-exclusive 5-mode playback state (v1.6). `repeatMode` /
    /// `shuffleEnabled` / `isFMMode` stay as legacy projections for subsystems
    /// that still read them; `setPlaybackMode` is the only writer that keeps
    /// all four in sync.
    @Published private(set) var playbackMode: PlaybackMode = .listLoop

    @Published private(set) var activePlaylist: ActivePlaylistDescriptor? {
        didSet {
            if let activePlaylist, let data = try? JSONEncoder().encode(activePlaylist) {
                UserDefaults.standard.set(data, forKey: "player.activePlaylist")
            } else if activePlaylist == nil {
                UserDefaults.standard.removeObject(forKey: "player.activePlaylist")
            }
        }
    }

    @Published private(set) var pendingPlaylistSwitch: PendingPlaylistSwitch?
    @Published var playbackModeSheetPresentationToken = UUID()

    private var isSyncingPlaybackMode = false
    private var suppressAutoActivePlaylistUpdate = false

    func requestOpenPlaybackModeSheet() {
        playbackModeSheetPresentationToken = UUID()
    }

    var canGoPrevious: Bool {
        guard hasCurrentTrack else { return false }
        if isFMMode { return !activeQueue.isEmpty && currentIndex > 0 }
        return !activeQueue.isEmpty && (currentIndex > 0 || playbackMode == .listLoop || playbackMode.usesShuffledOrder || hasCurrentTrack)
    }

    @Published var repeatMode: RepeatMode = .off {
        didSet { UserDefaults.standard.set(repeatMode.rawValue, forKey: "player.repeat") }
    }

    @Published private(set) var shuffleEnabled = false {
        didSet { queueOrder = shuffleEnabled ? .shuffled : .listed }
    }
    /// The Mac menus' name for the same switch.
    @Published private(set) var queueOrder: QueueOrder = .listed

    func cycleQueueOrder() { toggleShuffle() }

    func setQueueOrder(_ order: QueueOrder) {
        if order == .shuffled {
            setPlaybackMode(.shuffle, triggeredByUser: true)
        } else if playbackMode.usesShuffledOrder {
            setPlaybackMode(.listLoop, triggeredByUser: true)
        }
    }
    @Published var volume: Float = 1 {
        didSet {
            cancelVolumeFade()
            engine.volume = volume
            #if !os(iOS) || targetEnvironment(simulator)
            // Only platforms without a real system media volume persist an
            // in-app gain; on iOS the hardware/Bluetooth volume is the truth
            // and software gain stays at unity (see syncEffectiveEngineVolume).
            UserDefaults.standard.set(volume, forKey: "player.volume")
            #endif
        }
    }
    private var volumeFadeTask: Task<Void, Never>?

    private func cancelVolumeFade() {
        volumeFadeTask?.cancel()
        volumeFadeTask = nil
    }

    /// Gently ramps software gain back up after an interruption / HFP→A2DP
    /// switch without ever modifying the device's system hardware volume.
    private func applySafeResumeVolumeFade(target: Float, durationMS: Int = 220) {
        cancelVolumeFade()
        let clampedTarget = min(max(target, 0), 1)
        guard clampedTarget > 0.16 else {
            engine.volume = clampedTarget
            return
        }
        let startLevel = min(clampedTarget, 0.15)
        let steps = 8
        let stepMS = max(16, durationMS / steps)
        engine.volume = startLevel
        volumeFadeTask = Task { @MainActor [weak self] in
            for i in 1...steps {
                try? await Task.sleep(for: .milliseconds(stepMS))
                guard !Task.isCancelled, let self, self.isPlaying else { return }
                let progress = Float(i) / Float(steps)
                let eased = progress * (2 - progress)
                engine.volume = startLevel + (clampedTarget - startLevel) * eased
            }
            self?.volumeFadeTask = nil
        }
    }

    /// Keeps engine gain strictly at 1.0 (Unity) on iOS so we never stack a
    /// hidden software attenuation (the old default 0.8) underneath the
    /// hardware / car Bluetooth volume.
    private func syncEffectiveEngineVolume() {
        #if os(iOS) && !targetEnvironment(simulator)
        if abs(volume - 1.0) > 0.001 {
            volume = 1.0
        } else {
            engine.volume = 1.0
        }
        #endif
    }

    @Published private(set) var isFMMode = false
    /// Whether the active queue originated from Recommendations / Daily / FM / Explore / Radar.
    @Published private(set) var isRecommendationPlayback = false
    /// The QQ listening mode FM is playing; nil is the regular FM feed.
    @Published private(set) var qqFMSceneID: String?
    @Published private(set) var fmUpcoming: [Track] = []
    /// Where playback was most recently started from, newest first —
    /// surfaced as "Recently Played" in the Dock menu.
    @Published private(set) var recentContexts: [PlayContext] = []
    @Published private(set) var lyrics: ParsedLyrics? {
        didSet {
            lyricsRevision &+= 1
            lyricsHaveWordTiming = lyrics?.lines.contains(where: { $0.words?.isEmpty == false }) == true
            rebuildDisplayLyrics(showCredits: SettingsManager.shared.showLyricsCredits, bumpRevision: false)
            updateLyricsCursor(at: livePlaybackTime)
        }
    }
    /// Lets the lyric clock, sampled many times a second, skip comparing the whole lyrics.
    /// 流式歌词视图渲染的歌词：开启制作人员时为纯歌词融合署名行。
    @Published private(set) var displayLyrics: ParsedLyrics?
    private var lyricsRevision: UInt = 0
    private var displayLyricsRevision: UInt = 0
    private var lyricsHaveWordTiming = false
    private var lyricsSettingsObservation: AnyCancellable?
    private var lyricsCreditsObservation: AnyCancellable?
    @Published private(set) var lyricsLoadFailed = false
    @Published private(set) var lyricsSource: LyricsSource = .automatic
    @Published private(set) var resolvedLyricsSource: LyricsSource?
    /// Providers whose search for the current track came back without lyrics;
    /// the lyrics source menu greys them out.
    @Published private(set) var lyricsSourcesWithoutLyrics: Set<LyricsSource> = []
    @Published private(set) var lyricsSourceLoading = false
    private var lyricsRequestID = UUID()
    @Published var activePanel: RightPanel? {
        didSet {
            if activePanel == .lyrics, clockIsActive {
                updateLyricsCursor(at: livePlaybackTime)
                startClockSampling()
            }
        }
    }
    @Published var showNowPlaying = false {
        didSet {
            if showNowPlaying, clockIsActive {
                updateLyricsCursor(at: livePlaybackTime)
                startClockSampling()
            }
        }
    }

    /// The list the player is walking through (shuffled or ordered).
    var activeQueue: [Track] { shuffleEnabled ? shuffledQueue : queue }

    var upcomingTracks: [Track] {
        guard !activeQueue.isEmpty, currentIndex >= 0 else { return playNextList }
        let rest = activeQueue.suffix(from: min(currentIndex + 1, activeQueue.count))
        return playNextList + Array(rest.prefix(200))
    }

    var hasCurrentTrack: Bool { currentTrack != nil }

    // MARK: - Engine

    private let engine = AudioPlaybackEngine()
    private var lastPlaybackCheckpoint = ContinuousClock.now
    #if os(iOS)
    private let backgroundKeepAlive = BackgroundPlaybackKeepAlive()
    private var backgroundTransitionTaskID: UIBackgroundTaskIdentifier = .invalid
    #endif
    /// The current wait for sound while playback is wanted: when it began, how
    /// much of it the app was awake for, and for which resolve generation.
    private var playbackStall: (generation: Int, began: ContinuousClock.Instant,
                                awake: Duration, lastTick: ContinuousClock.Instant)?
    /// Automatic restarts spent on the current song by the stall watchdog.
    private var stallRecoveries: (trackID: Int, count: Int)?
    /// Tracks repeated mid-playback `playing -> loading` rebuffering for auto source switching.
    private let stallDetector = PlaybackStallDetector()
    /// Per-track blacklist of `(source, quality)` pairs that stalled or failed during auto-recovery.
    /// Cleared on track change or manual source/quality switch.
    private var stallBlacklist: Set<PlaybackStallBlacklistKey> = []
    /// Active in-flight automatic stall-recovery task (re-entrancy guard).
    private var stallRecoveryTask: Task<Void, Never>?
    /// Unique identifier for the currently active `stallRecoveryTask`.
    private var activeStallRecoveryID: UUID?
    /// Non-nil token while a specific auto-switch recovery attempt owns `performSourceSwitch`.
    private var autoSwitchToken: UUID?
    private var isAutoSwitchingForStall: Bool { autoSwitchToken != nil }
    /// Monotonic counter identifying the latest user-initiated manual source/quality switch.
    private var manualSwitchGeneration = 0
    /// Cached per-track official and cross-platform quality options probed during stall recovery.
    private var stallProbedOptions: (
        trackID: Int,
        official: [AudioQualityOption],
        officialSucceeded: Bool,
        platforms: [AudioSourceID: [AudioQualityOption]],
        probedPlatformIDs: Set<AudioSourceID>
    )?
    /// Per-track custom source entries (`sourceID|platform`) already probed during stall recovery.
    private var stallProbedCustomEntries: (trackID: Int, keys: Set<String>)?


    /// Live playback position straight from the player, for smooth per-frame
    /// karaoke highlighting (the published `progress` is intentionally coarse).
    var livePlaybackTime: TimeInterval {
        if let pendingSeek, engine.itemID == pendingSeek.itemID { return pendingSeek.target }
        return engine.currentPlaybackTime ?? progress
    }

    /// Real-time playback rate for `MPNowPlayingInfoCenter`: `0` when
    /// paused, buffering, or seeking; otherwise the deck tempo (AutoMix)
    /// combined with the Audio Studio effective rate, i.e. the speed the
    /// audio actually advances. Publishing anything else makes the lock
    /// screen / Dynamic Island scrubber drift and snap on the next push.
    /// Alias matching upstream v1.6 naming.
    var nowPlayingRate: Double { nowPlayingPlaybackRate }

    var nowPlayingPlaybackRate: Double {
        guard isPlaying, engine.state == .playing, !isBuffering, pendingSeek == nil else { return 0.0 }
        let deckRate = Double(engine.rate)
        let studioRate = Double(AudioStudioManager.shared.tuning.effectivePlaybackRate)
        let combined = (deckRate.isFinite && deckRate > 0 ? deckRate : 1.0)
            * (studioRate.isFinite && studioRate > 0 ? studioRate : 1.0)
        return combined.isFinite && combined > 0 ? combined : 1.0
    }
    private var pendingSeek: (target: TimeInterval, itemID: UUID)?
    private var seekCompletion: (@MainActor () -> Void)?
    private var clockSampling: Task<Void, Never>?
    private var lyricsResync: Task<Void, Never>?
    private var streamCache: StreamingAudioCacheWriter?
    private var audioCacheLease: UUID?
    private var engineInstallationID = UUID()
    private var resolveGeneration = 0
    private var lyricsLoad: (trackID: Int, generation: Int, requestID: UUID, task: Task<Void, Never>)?
    private var consecutiveFailures = 0
    /// Sources used up for the current song; shared with the iOS player.
    private let attempts = StreamAttempts()
    /// Why the current track's sources failed so far, for the final message.
    private var playbackFailure: PlaybackFailure?
    /// The external loop owns failures of the stream it is opening.
    private var openingExternalGeneration: Int?
    @Published private(set) var currentExternalSourceID: AudioSourceID?
    /// The custom source the user picked for the current song, if any.
    @Published private(set) var pinnedSource: PinnedPlaybackSource?
    /// Where the stream being loaded came from, for the song cache to record.
    private var streamOrigin = AudioCacheOrigin()
    /// The resolve generation that already spent its one reload after a
    /// failed item, so a reload that fails too gives up instead of looping.
    private var itemRetryGeneration: Int?
    /// Set when a failure skips to the next song, so that skip keeps counting
    /// toward the stop after five in a row instead of resetting it.
    private var advancingAfterFailure = false
    private var reportingBitrate: Int?
    /// Each platform's own playback reporter (NetEase's play history, KuGou's CSCC upload).
    private var reportersByProvider: [MusicProvider: any PlatformPlayReporter] = [:]
    /// Each served platform's reporter, made once per platform as plugins come.
    private var platformReporters: [any PlatformPlayReporter] {
        for provider in MusicProvider.allCases where reportersByProvider[provider] == nil {
            guard let reporter = (provider.platform as? any PlatformPlaybackReporting)?.makePlayReporter() else { continue }
            reportersByProvider[provider] = reporter
        }
        return MusicProvider.allCases.compactMap { reportersByProvider[$0] }
    }
    private let cloudHistoryReporter = CloudHistoryReporter()
    private let localHistory = LocalHistoryRecorder()

    // MARK: - Offline playback (downloads)

    /// The song that could not play because it is not on this device.
    @Published var offlineIssue: OfflinePlaybackIssue?
    /// Held while the player item reads a downloaded file, so the download
    /// cannot be deleted from under it.
    private var offlinePlaybackLease: OfflinePlaybackLease?
    /// Whether the current song plays from its downloaded copy.
    var playsDownloadedCopy: Bool { offlinePlaybackLease != nil }
    /// The downloaded copy playing, by its record id.
    var playingDownloadID: String? { offlinePlaybackLease?.descriptor.identity.id }
    /// Whether the current song plays from its copy in the playback cache.
    var playsCachedCopy: Bool { offlinePlaybackLease == nil && audioCacheLease != nil }
    /// Exact on-disk file size in bytes when playing a downloaded or local file.
    var playingLocalFileByteCount: Int64? {
        if let lease = offlinePlaybackLease {
            if let onDisk = (try? lease.url.resourceValues(forKeys: [.fileSizeKey]).fileSize).map(Int64.init), onDisk > 0 {
                return onDisk
            }
            return lease.descriptor.byteCount > 0 ? lease.descriptor.byteCount : nil
        }
        if let url = currentAudioURL, url.isFileURL,
           let onDisk = (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize).map(Int64.init), onDisk > 0 {
            return onDisk
        }
        return nil
    }
    /// Known stream bitrate in kbps for immediate size estimation before async probing finishes.
    var currentBitrateKbps: Double? {
        if let bps = externalBitrate, bps > 0 { return Double(bps) / 1000.0 }
        if let kbps = reportingBitrate, kbps > 0 { return Double(kbps) }
        return nil
    }
    private var offlineScan: Task<Void, Never>?
    private var offlineScanID = UUID()
    private var networkState = DownloadNetworkState.unknown
    private var networkObservation: AnyCancellable?
    /// Set by an automatic advance and consumed by `startPlaying`: a song that
    /// turns out to be missing offline is skipped rather than reported.
    private var pendingAutoAdvance = false
    private var currentWasAdvanced = false

    // MARK: - Queue prefetch (song cache)

    /// Fills the cache with the next few songs while the network is free.
    private let queuePrefetcher = QueuePrefetcher()
    private var prefetchObservations: Set<AnyCancellable> = []
    private var prefetchUpdateScheduled = false

    private enum ResolvedURLLoadResult {
        case loaded
        /// The stream was still wanted but could not be opened.
        case failed
        case superseded
    }

    private init() {
        sleepTimer.onDeadlineReached = { [weak self] in
            PlaybackDiagnostics.note("sleep timer pause")
            self?.pause()
        }
        // Stopping after this song means no hand-over into the next one.
        sleepTimer.onStateChange = { [weak self] state in
            if state == .endOfCurrentTrack { self?.cancelAutoMixPreparation() }
        }
        // On iOS, playback follows the real system media volume
        // (`AVAudioSession.outputVolume`, synced with hardware keys and car
        // Bluetooth AVRCP) and software gain stays at 1.0 (Unity) — no second
        // persisted gain (previously default 0.8) underneath it. The simulator
        // and macOS have no system media volume route, so they keep the
        // persisted in-app gain.
        #if os(iOS) && !targetEnvironment(simulator)
        volume = 1
        #else
        volume = UserDefaults.standard.object(forKey: "player.volume") as? Float ?? 0.8
        #endif
        engine.volume = volume
        AudioStudioManager.shared.onRenderConfigurationChanged = { [weak self] config in
            self?.engine.applyStudioConfiguration(config)
        }
        AudioStudioManager.shared.broadcast()
        let legacyRepeat = UserDefaults.standard.string(forKey: "player.repeat")
            .flatMap(RepeatMode.init) ?? .off
        if let savedMode = PlaybackMode.fromPersisted(UserDefaults.standard.string(forKey: "player.playbackMode")) {
            playbackMode = savedMode
        } else {
            playbackMode = PlaybackMode(migratingRepeat: legacyRepeat, shuffled: false, isFM: false)
        }
        repeatMode = playbackMode.legacyRepeatMode
        shuffleEnabled = playbackMode.usesShuffledOrder
        if let data = UserDefaults.standard.data(forKey: "player.activePlaylist"),
           let decoded = try? JSONDecoder().decode(ActivePlaylistDescriptor.self, from: data) {
            activePlaylist = decoded
        }

        #if os(iOS)
        BluetoothAudioMonitor.shared.refreshRoute(notifyIfActivated: false)
        BluetoothAudioMonitor.shared.onBluetoothRouteActivated = { [weak self] in
            guard let self else { return }
            // Re-assert metadata/remote commands for the car head unit, but
            // never activate the session while paused/interrupted or while
            // another app owns the microphone (no focus stealing).
            if self.isPlaying, !self.isAudioSessionInterrupted,
               !Self.isIOSRouteUsingVoiceMicrophone() {
                self.ensureAudioSessionActiveForPlayback()
            }
            // 「车机切歌与歌名保护」关闭时只做普通路由处理，不额外重申
            // 远程命令/强制刷新元数据，避免与车机自身的控制通道打架。
            guard SettingsManager.shared.enforceBluetoothCarControl else { return }
            NowPlayingManager.shared.reassertRemoteCommands()
            NowPlayingManager.shared.forceRefresh(player: self)
        }
        // Only configure the category on launch without calling `setActive(true)` —
        // activating the session before playback starts interferes with WeChat/QQ voice input
        // and system keyboard dictation even when Coda is idle. Playback entry points
        // activate the session on demand via `ensureAudioSessionActiveForPlayback()`.
        configureAudioSessionCategoryIfNeeded()
        // @Published delivers before the setting is stored; apply afterwards.
        mixSettingObservation = SettingsManager.shared.$mixWithOtherApps
            .removeDuplicates().dropFirst().sink { [weak self] _ in
                Task { @MainActor in self?.applyMixSetting() }
            }

        // Resume after interruptions (phone calls, WeChat voice messages, …).
        NotificationCenter.default.addObserver(
            forName: AVAudioSession.interruptionNotification,
            object: AVAudioSession.sharedInstance(), queue: .main
        ) { [weak self] note in
            MainActor.assumeIsolated {
                self?.handleAudioInterruption(note)
            }
        }
        NotificationCenter.default.addObserver(
            forName: AVAudioSession.silenceSecondaryAudioHintNotification,
            object: AVAudioSession.sharedInstance(), queue: .main
        ) { [weak self] note in
            MainActor.assumeIsolated {
                self?.handleSecondaryAudioHint(note)
            }
        }
        NotificationCenter.default.addObserver(forName: UIApplication.willResignActiveNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                // Only reassert the audio session when actively playing, NOT interrupted,
                // and no voice-mic route is up (never hijack WeChat/QQ voice recording,
                // Siri, or phone calls when switching away).
                if self.hasCurrentTrack {
                    if self.isPlaying, !self.isAudioSessionInterrupted,
                       !Self.isIOSRouteUsingVoiceMicrophone() {
                        self.ensureAudioSessionActiveForPlayback()
                    }
                    NowPlayingManager.shared.forceRefresh(player: self)
                }
            }
        }
        NotificationCenter.default.addObserver(
            forName: UIApplication.didBecomeActiveNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                BluetoothAudioMonitor.shared.refreshRoute()
                self.resumeAfterInterruptionOnForegroundIfNeeded()
            }
        }
        // Pause when the output route disappears (headphones unplugged).
        NotificationCenter.default.addObserver(forName: UIApplication.willTerminateNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                let position = self.engine.currentPlaybackTime ?? self.progress
                for reporter in self.platformReporters { reporter.flush(position: position) }
            }
        }
        NotificationCenter.default.addObserver(
            forName: AVAudioSession.routeChangeNotification,
            object: AVAudioSession.sharedInstance(), queue: .main
        ) { [weak self] note in
            MainActor.assumeIsolated {
                guard let self,
                      let reasonValue = note.userInfo?[AVAudioSessionRouteChangeReasonKey] as? UInt,
                      let reason = AVAudioSession.RouteChangeReason(rawValue: reasonValue) else { return }
                BluetoothAudioMonitor.shared.refreshRoute()
                let outputs = AVAudioSession.sharedInstance().currentRoute.outputs.map(\.portType.rawValue)
                PlaybackDiagnostics.note("route change reason=\(reasonValue) outputs=\(outputs) playing=\(self.isPlaying)")
                switch reason {
                case .oldDeviceUnavailable:
                    self.cancelVolumeFade()
                    IOSSystemVolumeMonitor.shared.refresh()
                    if self.isPlaying {
                        self.pauseForHeadphoneRemoval(reason: "ios-route-old-device-unavailable")
                    }
                case .newDeviceAvailable:
                    IOSSystemVolumeMonitor.shared.refresh()
                    let session = AVAudioSession.sharedInstance()
                    if !self.isAudioSessionInterrupted,
                       !session.secondaryAudioShouldBeSilencedHint,
                       !Self.isIOSRouteUsingVoiceMicrophone(),
                       HeadphoneAutoResumePolicy.shouldAutoResume(
                        enabled: SettingsManager.shared.autoResumeOnHeadphonesReconnect,
                        pausedByHeadphoneRemovalAt: self.pausedByHeadphoneRemovalAt,
                        hasCurrentTrack: self.hasCurrentTrack,
                        isPlaying: self.isPlaying,
                        isHeadphoneRoute: Self.isIOSCurrentRouteHeadphones(),
                        otherAudioPlaying: session.isOtherAudioPlaying
                       ) {
                        self.scheduleHeadphoneAutoResume(delayMilliseconds: 260, reason: "ios-headphones-reconnect")
                    } else if AudioSessionActivationPolicy.shouldReactivateOnRouteChange(
                        kind: .newDeviceAvailable,
                        isPlaying: self.isPlaying,
                        isInterrupted: self.isAudioSessionInterrupted,
                        hasVoiceMicRoute: Self.isIOSRouteUsingVoiceMicrophone()
                    ) {
                        self.syncEffectiveEngineVolume()
                        self.applyMixSetting()
                        self.ensureAudioSessionActiveForPlayback()
                        self.refreshCarBluetoothNowPlaying(userInitiated: false)
                    }
                case .override, .categoryChange:
                    // NEVER call setCategory/setActive(true) or refreshCarBluetoothNowPlaying here! When
                    // WeChat, QQ, or iOS dictation activates
                    // `.playAndRecord`/`.record`, iOS broadcasts
                    // `.categoryChange`/`.override` to background apps;
                    // reactivating `.playback` here immediately hijacks and
                    // aborts the user's microphone input even when paused.
                    break
                default:
                    break
                }
            }
        }
        // The media server restarted: every audio object is gone, ours too.
        NotificationCenter.default.addObserver(
            forName: AVAudioSession.mediaServicesWereResetNotification,
            object: AVAudioSession.sharedInstance(), queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.handleMediaServicesReset() }
        }
        for (name, label) in [(UIApplication.didEnterBackgroundNotification, "background"),
                              (UIApplication.willEnterForegroundNotification, "foreground")] {
            NotificationCenter.default.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated {
                    guard let self else { return }
                    if UIApplication.shared.applicationState == .background {
                        if AudioSessionActivationPolicy.shouldDeactivateOnBackground(
                            isPlaying: self.isPlaying,
                            hasPendingHeadphoneAutoResume: self.pausedByHeadphoneRemovalAt != nil
                        ) {
                            // Paused/idle in background: release the session so
                            // WeChat/QQ voice and dictation are never blocked by us.
                            self.deactivateAudioSessionIfIdle(reason: "did-enter-background-idle")
                        } else if self.stallRecoveryTask != nil, self.isPlaying,
                                  !self.isAudioSessionInterrupted,
                                  !Self.isIOSRouteUsingVoiceMicrophone() {
                            self.beginBackgroundTransitionTask(reason: "stall-auto-switch-bg", startSilentBridge: true)
                            self.ensureAudioSessionActiveForPlayback()
                            self.backgroundKeepAlive.update(needed: true)
                        }
                    }
                    PlaybackDiagnostics.note("app \(label) playing=\(self.isPlaying) engine=\(self.engine.state) "
                        + "resolving=\(self.trackResolution != nil) at=\(Int(self.progress))")
                }
            }
        }
        #else
        BluetoothAudioMonitor.shared.refreshRoute(notifyIfActivated: false)
        installMacAudioRouteMonitor()
        #endif

        startClockSampling()

        lyricsSettingsObservation = SettingsManager.shared.$verbatimLyrics
            .removeDuplicates().dropFirst().sink { [weak self] enabled in
                guard let self else { return }
                // This switch changes presentation and lead time, not
                // the authored source timeline. @Published delivers before
                // the setting is stored, so use its incoming value explicitly.
                self.updateLyricsCursor(at: self.livePlaybackTime, wordByWord: enabled)
                self.bumpLyricsSeekRevision()
            }

        lyricsCreditsObservation = SettingsManager.shared.$showLyricsCredits
            .removeDuplicates().dropFirst().sink { [weak self] enabled in
                guard let self else { return }
                self.rebuildDisplayLyrics(showCredits: enabled, bumpRevision: true)
            }

        NowPlayingManager.shared.attach(to: self)
        networkObservation = DownloadManager.shared.$network.removeDuplicates().sink { [weak self] network in
            self?.networkState = network
            if !network.connected {
                self?.cancelStallRecovery()
            }
            if network.connected {
                PlatformCloudSyncManager.shared.scheduleFlushIfNeeded()
            }
        }
        PlatformCloudSyncManager.shared.autoPullIfStale()
        observePrefetchInputs()
        setUpAutoMix()
        // Check the total storage budget on launch without blocking startup.
        StorageBudgetController.shared.requestCheck()
        restoreState()
        ChorusLocatorService.shared.startObservingIfNeeded(player: self)
        // Restoring a paused session does not call startPlaying. Its lyrics
        // still need to load before the player is opened for the first time.
        Task { await loadCurrentLyricsIfNeeded() }
    }

    /// Set while the user drags the seek bar so the time observer doesn't fight the thumb.
    var isScrubbing = false

    private static var appStateName: String {
        #if os(iOS)
        switch UIApplication.shared.applicationState {
        case .active: return "active"
        case .inactive: return "inactive"
        case .background: return "background"
        @unknown default: return "unknown"
        }
        #else
        return NSApp?.isActive == true ? "active" : "inactive"
        #endif
    }

    /// Timestamp when playback was paused because headphones were taken off / disconnected.
    /// Cleared immediately on any explicit user pause so we never fight manual controls.
    private var pausedByHeadphoneRemovalAt: Date?
    private var headphoneAutoResumeTask: Task<Void, Never>?
    private var hasTriggeredLaunchAutoPlay = false
    private var launchAutoPlayTask: Task<Void, Never>?

    #if os(macOS)
    private var lastMacOutputWasHeadphones = false
    private var macObservedBuiltInDeviceID: AudioDeviceID = 0
    private var macDefaultOutputListenerBlock: AudioObjectPropertyListenerBlock?
    private var macDataSourceListenerBlock: AudioObjectPropertyListenerBlock?

    private func installMacAudioRouteMonitor() {
        let initialDevice = Self.macDefaultOutputDeviceID()
        lastMacOutputWasHeadphones = Self.isMacDeviceHeadphones(initialDevice)
        attachMacDataSourceListener(for: initialDevice)

        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultOutputDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        let block: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
            Task { @MainActor [weak self] in
                self?.handleMacAudioOutputRouteChange()
            }
        }
        macDefaultOutputListenerBlock = block
        AudioObjectAddPropertyListenerBlock(
            AudioObjectID(kAudioObjectSystemObject),
            &address,
            DispatchQueue.main,
            block
        )
    }

    private func attachMacDataSourceListener(for deviceID: AudioDeviceID) {
        if macObservedBuiltInDeviceID != 0, let prevBlock = macDataSourceListenerBlock {
            var oldAddr = AudioObjectPropertyAddress(
                mSelector: kAudioDevicePropertyDataSource,
                mScope: kAudioDevicePropertyScopeOutput,
                mElement: kAudioObjectPropertyElementMain
            )
            AudioObjectRemovePropertyListenerBlock(macObservedBuiltInDeviceID, &oldAddr, DispatchQueue.main, prevBlock)
            macObservedBuiltInDeviceID = 0
            macDataSourceListenerBlock = nil
        }
        guard deviceID != 0 else { return }
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyDataSource,
            mScope: kAudioDevicePropertyScopeOutput,
            mElement: kAudioObjectPropertyElementMain
        )
        guard AudioObjectHasProperty(deviceID, &addr) else { return }
        let block: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
            Task { @MainActor [weak self] in
                self?.handleMacAudioOutputRouteChange()
            }
        }
        if AudioObjectAddPropertyListenerBlock(deviceID, &addr, DispatchQueue.main, block) == noErr {
            macObservedBuiltInDeviceID = deviceID
            macDataSourceListenerBlock = block
        }
    }

    private func handleMacAudioOutputRouteChange() {
        let deviceID = Self.macDefaultOutputDeviceID()
        if deviceID != macObservedBuiltInDeviceID {
            attachMacDataSourceListener(for: deviceID)
        }
        let nowHeadphones = Self.isMacDeviceHeadphones(deviceID)
        let wasHeadphones = lastMacOutputWasHeadphones
        lastMacOutputWasHeadphones = nowHeadphones
        guard wasHeadphones != nowHeadphones else { return }

        PlaybackDiagnostics.note("mac route change headphones \(wasHeadphones)->\(nowHeadphones) playing=\(isPlaying)")
        if wasHeadphones && !nowHeadphones {
            if isPlaying {
                pauseForHeadphoneRemoval(reason: "mac-headphones-disconnected")
            }
        } else if !wasHeadphones && nowHeadphones {
            if HeadphoneAutoResumePolicy.shouldAutoResume(
                enabled: SettingsManager.shared.autoResumeOnHeadphonesReconnect,
                pausedByHeadphoneRemovalAt: pausedByHeadphoneRemovalAt,
                hasCurrentTrack: hasCurrentTrack,
                isPlaying: isPlaying,
                isHeadphoneRoute: true,
                otherAudioPlaying: false
            ) {
                scheduleHeadphoneAutoResume(delayMilliseconds: 320, reason: "mac-headphones-reconnect")
            }
        }
    }

    private static func macDefaultOutputDeviceID() -> AudioDeviceID {
        var deviceID = AudioDeviceID(0)
        var size = UInt32(MemoryLayout<AudioDeviceID>.size)
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultOutputDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        let status = AudioObjectGetPropertyData(
            AudioObjectID(kAudioObjectSystemObject),
            &address,
            0,
            nil,
            &size,
            &deviceID
        )
        return status == noErr ? deviceID : 0
    }

    private static func isMacDeviceHeadphones(_ deviceID: AudioDeviceID) -> Bool {
        guard deviceID != 0 else { return false }
        var transport: UInt32 = 0
        var size = UInt32(MemoryLayout<UInt32>.size)
        var transportAddr = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyTransportType,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        if AudioObjectGetPropertyData(deviceID, &transportAddr, 0, nil, &size, &transport) == noErr {
            if transport == kAudioDeviceTransportTypeBluetooth
                || transport == kAudioDeviceTransportTypeBluetoothLE
                || transport == kAudioDeviceTransportTypeUSB {
                return true
            }
        }
        // Check wired 3.5mm headphone jack on built-in Mac output (`'hdpn'` = 0x6864706E).
        var dataSource: UInt32 = 0
        var dsSize = UInt32(MemoryLayout<UInt32>.size)
        var dsAddr = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyDataSource,
            mScope: kAudioObjectPropertyScopeOutput,
            mElement: kAudioObjectPropertyElementMain
        )
        if AudioObjectGetPropertyData(deviceID, &dsAddr, 0, nil, &dsSize, &dataSource) == noErr {
            if dataSource == 0x6864706E { // 'hdpn'
                return true
            }
        }
        return false
    }
    #endif

    #if os(iOS)
    private static func isIOSCurrentRouteHeadphones() -> Bool {
        let outputs = AVAudioSession.sharedInstance().currentRoute.outputs
        return outputs.contains { desc in
            switch desc.portType {
            case .headphones, .bluetoothA2DP, .bluetoothHFP, .bluetoothLE, .usbAudio, .headsetMic:
                return true
            default:
                return false
            }
        }
    }
    #endif

    private func pauseForHeadphoneRemoval(reason: String) {
        headphoneAutoResumeTask?.cancel()
        headphoneAutoResumeTask = nil
        pausedByHeadphoneRemovalAt = Date()
        RunLog.info(.playback, "检测到摘下/断开耳机，已自动暂停并等待戴回续播（\(reason)）")
        pause(preserveHeadphoneAutoResume: true)
    }

    /// Invoked by MPRemoteCommandCenter pause/toggle-pause (which includes AirPods Automatic Ear Detection).
    func pauseFromRemoteCommand() {
        #if os(iOS)
        let onHeadphones = Self.isIOSCurrentRouteHeadphones()
        #else
        let onHeadphones = Self.isMacDeviceHeadphones(Self.macDefaultOutputDeviceID())
        #endif
        if onHeadphones && SettingsManager.shared.autoResumeOnHeadphonesReconnect {
            pauseForHeadphoneRemoval(reason: "remote-ear-detect")
        } else {
            pause()
        }
    }

    /// Resumes playback reliably after AirPods ear-in, headphone reconnect, or remote Play command.
    /// If the audio engine was torn down during route change, seamlessly re-opens the track at `progress`.
    func resumePlaybackReliably(reason: String) {
        headphoneAutoResumeTask?.cancel()
        headphoneAutoResumeTask = nil
        pausedByHeadphoneRemovalAt = nil
        guard let track = currentTrack else { return }
        guard !isPlaying else { return }
        RunLog.info(.playback, "恢复播放（\(reason)）\(PlaybackDiagnostics.name(track)) at=\(Int(progress))")
        if !engine.hasCurrentItem {
            startPlaying(track, resumeAt: progress)
            return
        }
        #if os(iOS)
        ensureAudioSessionActiveForPlayback()
        syncEffectiveEngineVolume()
        #endif
        let resumeTargetVolume = volume
        engine.play()
        isPlaying = engine.state == .playing || engine.state == .loading
        if !isPlaying {
            // Audio engine stopped after hardware route reset: re-open cleanly at current timestamp.
            startPlaying(track, resumeAt: progress)
            return
        }
        if reason.contains("reconnect") || reason.contains("recovery") || reason.contains("interruption") {
            applySafeResumeVolumeFade(target: resumeTargetVolume, durationMS: 220)
        }
        stallDetector.noteResumed(engineState: engine.state, gracePeriod: stallDetectionConfiguration.gracePeriod)
        scrobbleStartIfNeeded()
        NowPlayingManager.shared.updateElapsed(progress, rate: Double(AudioStudioManager.shared.tuning.effectivePlaybackRate))
    }

    private func scheduleHeadphoneAutoResume(delayMilliseconds: Int, reason: String) {
        headphoneAutoResumeTask?.cancel()
        headphoneAutoResumeTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(delayMilliseconds))
            guard !Task.isCancelled, let self else { return }
            #if os(iOS)
            let session = AVAudioSession.sharedInstance()
            guard !self.isAudioSessionInterrupted,
                  !session.secondaryAudioShouldBeSilencedHint,
                  !Self.isIOSRouteUsingVoiceMicrophone() else { return }
            let isHeadphones = Self.isIOSCurrentRouteHeadphones()
            let otherAudio = session.isOtherAudioPlaying
            #else
            let isHeadphones = Self.isMacDeviceHeadphones(Self.macDefaultOutputDeviceID())
            let otherAudio = false
            #endif
            guard HeadphoneAutoResumePolicy.shouldAutoResume(
                enabled: SettingsManager.shared.autoResumeOnHeadphonesReconnect,
                pausedByHeadphoneRemovalAt: self.pausedByHeadphoneRemovalAt,
                hasCurrentTrack: self.hasCurrentTrack,
                isPlaying: self.isPlaying,
                isHeadphoneRoute: isHeadphones,
                otherAudioPlaying: otherAudio
            ) else { return }
            self.resumePlaybackReliably(reason: reason)
        }
    }

    #if os(iOS)
    private var wasPlayingBeforeInterruption = false
    private var resumeOnForegroundAfterInterruption = false
    private var isAudioSessionInterrupted = false
    private var sessionMixesWithOthers = SettingsManager.shared.mixWithOtherApps
    private var mixSettingObservation: AnyCancellable?
    private var interruptionBeganAt: Date?
    private var otherAppFinishWatcherTask: Task<Void, Never>?
    private var interruptionWatcherBgTaskID: UIBackgroundTaskIdentifier = .invalid
    private var carRefreshTask: Task<Void, Never>?

    /// Returns `true` when the active iOS audio route currently has an
    /// active microphone input or Bluetooth Hands-Free Profile (HFP) voice
    /// channel (WeChat/QQ voice, dictation, calls, Siri).
    private static func isIOSRouteUsingVoiceMicrophone() -> Bool {
        let route = AVAudioSession.sharedInstance().currentRoute
        if !route.inputs.isEmpty {
            return true
        }
        return route.outputs.contains { $0.portType == .bluetoothHFP }
    }

    /// The long-form policy and `mixWithOthers` cannot be combined.
    /// Falls back gracefully from `.longFormAudio` to `.default` if
    /// LiveContainer or a route rejects it.
    private func setSessionCategory(mixing: Bool) throws {
        let session = AVAudioSession.sharedInstance()
        if mixing {
            try session.setCategory(.playback, mode: .default, policy: .default, options: [.mixWithOthers])
            return
        }
        do {
            try session.setCategory(.playback, mode: .default, policy: .longFormAudio, options: [])
        } catch {
            try session.setCategory(.playback, mode: .default, options: [])
        }
    }

    /// Configure the `.playback` category (honoring the local mix setting)
    /// WITHOUT activating the session. Used on cold launch and after media
    /// services reset so an idle/paused Coda never occupies the microphone
    /// route ahead of WeChat/QQ voice or dictation.
    private func configureAudioSessionCategoryIfNeeded() {
        let mixing = sessionMixesWithOthers
        do {
            try setSessionCategory(mixing: mixing)
            sessionMixesWithOthers = mixing
        } catch {
            try? AVAudioSession.sharedInstance().setCategory(.playback, mode: .default, options: [])
        }
    }

    /// Release the audio session while paused/idle so other apps (WeChat/QQ
    /// voice, dictation, calls) can take the microphone cleanly.
    private func deactivateAudioSessionIfIdle(reason: String) {
        guard !isPlaying else { return }
        carRefreshTask?.cancel()
        carRefreshTask = nil
        endBackgroundTransitionGuard()
        do {
            try AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
            PlaybackDiagnostics.note("audio session deactivated (\(reason))")
        } catch {
            // Normal when another app already owns the audio session.
            PlaybackDiagnostics.note("audio session deactivate skipped (\(reason)): \(error.localizedDescription)")
        }
    }

    private func ensureAudioSessionActiveForPlayback() {
        let session = AVAudioSession.sharedInstance()
        do {
            try setSessionCategory(mixing: sessionMixesWithOthers)
            try session.setActive(true)
        } catch {
            do {
                try session.setCategory(.playback, mode: .default, options: [])
                try session.setActive(true)
            } catch {
                PlaybackDiagnostics.note("audio session activation failed: \(error.localizedDescription) category=\(session.category.rawValue)")
            }
        }
    }

    private func applyMixSetting() {
        let mixing = SettingsManager.shared.mixWithOtherApps
        guard mixing != sessionMixesWithOthers else { return }
        // Changing the policy can reroute the output: stop the hardware first
        // and let the resume reactivate the session and restart the engine.
        let resumes = engine.state == .playing
        if resumes { engine.pause() }
        do {
            try setSessionCategory(mixing: mixing)
            sessionMixesWithOthers = mixing
        } catch {
            // Keep the previous behavior, and the switch in step with it.
            SettingsManager.shared.mixWithOtherApps = sessionMixesWithOthers
            ToastCenter.shared.show("无法切换播放方式，请稍后重试")
        }
        NowPlayingManager.shared.reassertRemoteCommands()
        guard resumes else { return }
        engine.play()
        isPlaying = engine.state == .playing || engine.state == .loading
        stallDetector.noteResumed(engineState: engine.state, gracePeriod: stallDetectionConfiguration.gracePeriod)
        NowPlayingManager.shared.forceRefresh(player: self)
    }

    /// Re-asserts audio session policy, remote commands, and Now Playing
    /// metadata (immediately, then again at 0.35s and 1.2s) so Lock Screen,
    /// Dynamic Island, and car Bluetooth head units receive song info and
    /// controls. Automatic refreshes never activate the session while
    /// paused, interrupted, or while another app owns the microphone.
    func refreshCarBluetoothNowPlaying(userInitiated: Bool = true) {
        carRefreshTask?.cancel()
        BluetoothAudioMonitor.shared.refreshRoute()
        let canActivate = AudioSessionActivationPolicy.shouldActivateOnCarRefresh(
            userInitiated: userInitiated,
            isPlaying: isPlaying,
            isInterrupted: isAudioSessionInterrupted,
            isAppActive: UIApplication.shared.applicationState == .active,
            hasVoiceMicRoute: Self.isIOSRouteUsingVoiceMicrophone()
        )
        if canActivate {
            ensureAudioSessionActiveForPlayback()
        }
        NowPlayingManager.shared.reassertRemoteCommands()
        NowPlayingManager.shared.forceRefresh(player: self)
        RunLog.info(.playback, "刷新锁屏/灵动岛/车机元数据：\(currentTrack?.name ?? "无")（输出：\(BluetoothAudioMonitor.shared.outputDeviceName)）")
        carRefreshTask = Task { @MainActor [weak self] in
            for delayMS in [350, 1200] {
                try? await Task.sleep(for: .milliseconds(delayMS))
                guard !Task.isCancelled, let self else { return }
                if AudioSessionActivationPolicy.shouldActivateOnCarRefresh(
                    userInitiated: false,
                    isPlaying: self.isPlaying,
                    isInterrupted: self.isAudioSessionInterrupted,
                    isAppActive: UIApplication.shared.applicationState == .active,
                    hasVoiceMicRoute: Self.isIOSRouteUsingVoiceMicrophone()
                ) {
                    self.ensureAudioSessionActiveForPlayback()
                }
                NowPlayingManager.shared.reassertRemoteCommands()
                NowPlayingManager.shared.forceRefresh(player: self)
            }
        }
    }

    private func handleMediaServicesReset() {
        PlaybackDiagnostics.note("media services reset playing=\(isPlaying)")
        cancelVolumeFade()
        configureAudioSessionCategoryIfNeeded()
        // The volume monitor rebuilds its KVO on this notification; re-read
        // the route/volume and restore unity gain before restarting output.
        BluetoothAudioMonitor.shared.refreshRoute(notifyIfActivated: false)
        IOSSystemVolumeMonitor.shared.refresh()
        syncEffectiveEngineVolume()
        NowPlayingManager.shared.reassertRemoteCommands()
        guard isPlaying, let track = currentTrack else { return }
        ensureAudioSessionActiveForPlayback()
        startPlaying(track, resumeAt: progress)
    }

    private func handleAudioInterruption(_ note: Notification) {
        guard let typeValue = note.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt,
              let type = AVAudioSession.InterruptionType(rawValue: typeValue) else { return }
        let reasonValue = note.userInfo?[AVAudioSessionInterruptionReasonKey] as? UInt
        let optionsValue = note.userInfo?[AVAudioSessionInterruptionOptionKey] as? UInt
        let wasSuspended = reasonValue == AVAudioSession.InterruptionReason.appWasSuspended.rawValue
            || (note.userInfo?["AVAudioSessionInterruptionWasSuspendedKey"] as? Bool) == true
        PlaybackDiagnostics.note("interruption \(type == .began ? "began" : "ended") reason=\(reasonValue.map(String.init) ?? "-") "
            + "options=\(optionsValue.map(String.init) ?? "-") suspended=\(wasSuspended) playing=\(isPlaying) "
            + "engine=\(engine.state) app=\(Self.appStateName)")
        switch type {
        case .began where wasSuspended:
            // Not a new interruption: the system took the session while the
            // app was suspended, and says so once the app runs again. Playback
            // is still wanted; restart the output instead of pausing.
            guard isPlaying else { return }
            if engine.isReady {
                engine.pause()
                engine.play()
                stallDetector.noteResumed(engineState: engine.state, gracePeriod: stallDetectionConfiguration.gracePeriod)
            }
        case .began:
            cancelVolumeFade()
            cancelStallRecovery()
            stallDetector.notePaused()
            cancelOtherAppFinishWatcher()
            carRefreshTask?.cancel()
            carRefreshTask = nil
            headphoneAutoResumeTask?.cancel()
            headphoneAutoResumeTask = nil
            endBackgroundTransitionGuard()
            isAudioSessionInterrupted = true
            let wasPlayingNow = isPlaying
            wasPlayingBeforeInterruption = wasPlayingNow
            resumeOnForegroundAfterInterruption = wasPlayingNow
            interruptionBeganAt = Date()
            if wasPlayingNow || engine.state == .playing || engine.state == .loading {
                // Freeze decoding too, so resume can restart the hardware after
                // the system releases our audio session. Local `engine.pause()`
                // already stops AURemoteIO synchronously (no fade-out pending
                // state), so the microphone route is yielded immediately.
                engine.pause()
            }
            if wasPlayingNow {
                isPlaying = false
                backgroundKeepAlive.update(needed: false)
                NowPlayingManager.shared.updateElapsed(progress, rate: 0)
                persistState()
                if SettingsManager.shared.mixWithOtherApps {
                    startOtherAppFinishWatcher()
                }
            }
        case .ended:
            cancelOtherAppFinishWatcher()
            isAudioSessionInterrupted = false
            let options = AVAudioSession.InterruptionOptions(rawValue: optionsValue ?? 0)
            let hasShouldResume = options.contains(.shouldResume)
            let smartCoexist = SettingsManager.shared.mixWithOtherApps
            let wasPlaying = wasPlayingBeforeInterruption
            let elapsed = interruptionBeganAt.map { Date().timeIntervalSince($0) } ?? 0
            wasPlayingBeforeInterruption = false
            interruptionBeganAt = nil

            // Never activate `AVAudioSession` in the background when Coda wasn't playing before
            // the interruption — otherwise brief chime→mic transitions in WeChat/QQ get hijacked.
            guard wasPlaying else { return }

            // 5-step backoff: car Bluetooth head units often take 0.3s–1.2s to
            // drop HFP after a call, Siri request, or voice message finishes.
            // Retry gracefully instead of leaving music dead silent after one
            // fixed settle delay.
            let settleDelaysMS: [Int] = hasShouldResume ? [250, 300, 450, 600, 800] : [650, 350, 500, 700, 900]
            Task { @MainActor [weak self] in
                for (attempt, delayMS) in settleDelaysMS.enumerated() {
                    if delayMS > 0 {
                        try? await Task.sleep(for: .milliseconds(delayMS))
                    }
                    // `resumeOnForegroundAfterInterruption` is cleared by a manual
                    // pause/resume in the meantime, so it doubles as a cancel token.
                    guard let self, !self.isAudioSessionInterrupted, !self.isPlaying,
                          self.resumeOnForegroundAfterInterruption else { return }
                    BluetoothAudioMonitor.shared.refreshRoute(notifyIfActivated: false)
                    IOSSystemVolumeMonitor.shared.refresh()
                    let session = AVAudioSession.sharedInstance()
                    let hasVoiceMic = Self.isIOSRouteUsingVoiceMicrophone()
                    let otherAudio = session.isOtherAudioPlaying
                    let silenced = session.secondaryAudioShouldBeSilencedHint
                    if AudioSessionActivationPolicy.shouldResumeAfterInterruptionEnd(
                        smartCoexistence: smartCoexist,
                        wasPlayingBeforeInterruption: wasPlaying,
                        hasShouldResumeOption: hasShouldResume,
                        interruptionDuration: elapsed,
                        otherAudioPlaying: otherAudio,
                        secondaryAudioShouldBeSilenced: silenced,
                        hasVoiceMicRoute: hasVoiceMic
                    ) {
                        self.resumeOnForegroundAfterInterruption = false
                        self.reclaimNowPlayingAfterOtherAppFinished(resumePlayback: true)
                        return
                    }
                    // Policy declined while the voice-mic (HFP) route or other
                    // audio is still up: back off and re-check. Otherwise stay
                    // paused; the foreground-return path remains as fallback.
                    guard BluetoothVolumeRoutingPolicy.shouldRetryInterruptionRecovery(
                        attempt: attempt + 1,
                        maxAttempts: settleDelaysMS.count,
                        isInterrupted: self.isAudioSessionInterrupted,
                        wasPlayingBeforeInterruption: wasPlaying,
                        hasVoiceMicRoute: hasVoiceMic,
                        otherAudioPlaying: otherAudio || silenced
                    ) else {
                        return
                    }
                }
            }
        @unknown default:
            break
        }
    }

    private func handleSecondaryAudioHint(_ note: Notification) {
        guard let raw = note.userInfo?[AVAudioSessionSilenceSecondaryAudioHintTypeKey] as? UInt,
              let hint = AVAudioSession.SilenceSecondaryAudioHintType(rawValue: raw) else { return }
        switch hint {
        case .begin:
            cancelVolumeFade()
            cancelStallRecovery()
            stallDetector.notePaused()
            carRefreshTask?.cancel()
            carRefreshTask = nil
            endBackgroundTransitionGuard()
            if isPlaying {
                wasPlayingBeforeInterruption = true
                resumeOnForegroundAfterInterruption = true
                interruptionBeganAt = Date()
                engine.pause()
                isPlaying = false
                backgroundKeepAlive.update(needed: false)
                NowPlayingManager.shared.updateElapsed(progress, rate: 0)
                persistState()
            }
        case .end:
            guard SettingsManager.shared.mixWithOtherApps, wasPlayingBeforeInterruption else { return }
            let session = AVAudioSession.sharedInstance()
            guard !isAudioSessionInterrupted,
                  !session.isOtherAudioPlaying,
                  !session.secondaryAudioShouldBeSilencedHint,
                  !Self.isIOSRouteUsingVoiceMicrophone() else { return }
            wasPlayingBeforeInterruption = false
            resumeOnForegroundAfterInterruption = false
            interruptionBeganAt = nil
            BluetoothAudioMonitor.shared.refreshRoute(notifyIfActivated: false)
            IOSSystemVolumeMonitor.shared.refresh()
            reclaimNowPlayingAfterOtherAppFinished(resumePlayback: true)
        @unknown default:
            break
        }
    }

    private func startOtherAppFinishWatcher() {
        cancelOtherAppFinishWatcher()
        interruptionWatcherBgTaskID = UIApplication.shared.beginBackgroundTask(withName: "Coda.AudioCoexistenceWatcher") { [weak self] in
            Task { @MainActor in
                self?.cancelOtherAppFinishWatcher()
            }
        }
        let watcherBgTaskID = interruptionWatcherBgTaskID
        otherAppFinishWatcherTask = Task { @MainActor [weak self] in
            // Only end our own background task; a superseded watcher's defer
            // must not end the replacement watcher's task.
            defer {
                if let self, self.interruptionWatcherBgTaskID == watcherBgTaskID {
                    self.endInterruptionWatcherBgTask()
                }
            }
            var sawOtherAudioActive = false
            var consecutiveSilentTicks = 0
            for _ in 0..<28 {
                try? await Task.sleep(nanoseconds: 900_000_000)
                guard !Task.isCancelled, let self else { return }
                guard !self.isPlaying, self.wasPlayingBeforeInterruption else { return }
                let session = AVAudioSession.sharedInstance()
                let otherPlaying = session.isOtherAudioPlaying
                if session.secondaryAudioShouldBeSilencedHint || Self.isIOSRouteUsingVoiceMicrophone() {
                    consecutiveSilentTicks = 0
                } else if otherPlaying {
                    sawOtherAudioActive = true
                    consecutiveSilentTicks = 0
                } else if sawOtherAudioActive {
                    // Only count silent ticks AFTER another app was actually seen outputting audio.
                    // During WeChat/QQ voice message recording, phone calls, or Siri dictation,
                    // `isOtherAudioPlaying` stays `false` throughout — never hijack the microphone!
                    // Recovery happens cleanly as soon as `.interruptionNotification(.ended)` arrives.
                    consecutiveSilentTicks += 1
                    if AudioInterruptionRecoveryPolicy.shouldTriggerWatcherRecovery(
                        consecutiveSilentTicks: consecutiveSilentTicks,
                        otherAudioPlaying: otherPlaying,
                        smartCoexistence: SettingsManager.shared.mixWithOtherApps,
                        sawOtherAudioActive: sawOtherAudioActive,
                        isAudioSessionInterrupted: false
                    ) {
                        self.isAudioSessionInterrupted = false
                        self.wasPlayingBeforeInterruption = false
                        self.resumeOnForegroundAfterInterruption = false
                        self.interruptionBeganAt = nil
                        self.reclaimNowPlayingAfterOtherAppFinished(resumePlayback: true)
                        return
                    }
                }
            }
        }
    }

    private func cancelOtherAppFinishWatcher() {
        otherAppFinishWatcherTask?.cancel()
        otherAppFinishWatcherTask = nil
        endInterruptionWatcherBgTask()
    }

    private func endInterruptionWatcherBgTask() {
        if interruptionWatcherBgTaskID != .invalid {
            let id = interruptionWatcherBgTaskID
            interruptionWatcherBgTaskID = .invalid
            UIApplication.shared.endBackgroundTask(id)
        }
    }

    private func reclaimNowPlayingAfterOtherAppFinished(resumePlayback: Bool) {
        BluetoothAudioMonitor.shared.refreshRoute(notifyIfActivated: false)
        IOSSystemVolumeMonitor.shared.refresh()
        syncEffectiveEngineVolume()
        ensureAudioSessionActiveForPlayback()
        NowPlayingManager.shared.reassertRemoteCommands()
        if resumePlayback, hasCurrentTrack {
            resumeAfterInterruption()
        }
        NowPlayingManager.shared.forceRefresh(player: self)
        if BluetoothAudioMonitor.shared.isRouteBluetoothOrCar {
            refreshCarBluetoothNowPlaying(userInitiated: false)
        }
    }

    /// Many third-party apps (e.g. short-video / social apps) interrupt playback
    /// without notifying `.shouldResume` on deactivation. When the user returns to
    /// Coda and nothing else is playing audio, resume automatically; if another app
    /// or the system still holds audio, inform the user that playback stays paused.
    /// Keeps the app alive across track changes, error fallbacks, and remote commands while locked
    /// or connected to a car Bluetooth head unit.
    func beginRemoteCommandBackgroundGuard(reason: String) {
        ensureAudioSessionActiveForPlayback()
        beginBackgroundTransitionTask(reason: reason, startSilentBridge: true)
    }

    private func beginBackgroundTransitionTask(reason: String, startSilentBridge: Bool = true) {
        let previous = backgroundTransitionTaskID
        backgroundTransitionTaskID = UIApplication.shared.beginBackgroundTask(withName: "Coda.\(reason)") { [weak self] in
            Task { @MainActor in
                self?.endBackgroundTransitionGuard()
            }
        }
        if previous != .invalid {
            UIApplication.shared.endBackgroundTask(previous)
        }
        if startSilentBridge,
           SettingsManager.shared.backgroundTransitionKeepAlive,
           UIApplication.shared.applicationState != .active {
            ensureAudioSessionActiveForPlayback()
            backgroundKeepAlive.update(needed: true)
        }
    }

    private func endBackgroundTransitionGuard() {
        let waiting = !isAudioSessionInterrupted
            && isPlaying
            && currentTrack != nil
            && (engine.state != .playing || stallRecoveryTask != nil)
        if !waiting || UIApplication.shared.applicationState == .active {
            backgroundKeepAlive.update(needed: false)
        }
        if backgroundTransitionTaskID != .invalid {
            let id = backgroundTransitionTaskID
            backgroundTransitionTaskID = .invalid
            UIApplication.shared.endBackgroundTask(id)
        }
    }

    private func resumeAfterInterruptionOnForegroundIfNeeded() {
        guard resumeOnForegroundAfterInterruption else { return }
        resumeOnForegroundAfterInterruption = false
        guard !isPlaying, currentTrack != nil else { return }
        if AVAudioSession.sharedInstance().isOtherAudioPlaying {
            ToastCenter.shared.show(String(localized: "音频被其他软件或系统打断，已暂停播放"))
            return
        }
        wasPlayingBeforeInterruption = false
        PlaybackDiagnostics.note("resuming on foreground after interruption at=\(Int(progress))")
        resumeAfterInterruption(notifyIfBlocked: true)
    }

    private func resumeAfterInterruption(notifyIfBlocked: Bool = false) {
        // The interrupting app may have left the shared session in
        // `.playAndRecord`/`.record`; restore our `.playback` category and
        // activate before restarting the engine.
        ensureAudioSessionActiveForPlayback()
        syncEffectiveEngineVolume()
        NowPlayingManager.shared.reassertRemoteCommands()
        if engine.hasCurrentItem {
            let targetVolume = volume
            engine.play()
            isPlaying = engine.state == .playing || engine.state == .loading
            if isPlaying {
                applySafeResumeVolumeFade(target: targetVolume, durationMS: 220)
                backgroundKeepAlive.update(needed: true)
                stallDetector.noteResumed(engineState: engine.state, gracePeriod: stallDetectionConfiguration.gracePeriod)
                scrobbleStartIfNeeded()
            } else if notifyIfBlocked {
                ToastCenter.shared.show(String(localized: "音频被其他软件或系统打断，已暂停播放"))
            }
            NowPlayingManager.shared.updateElapsed(progress, rate: isPlaying ? 1 : 0)
        } else if let track = currentTrack {
            startPlaying(track, resumeAt: progress)
        }
    }
    #else
    func refreshCarBluetoothNowPlaying(userInitiated: Bool = true) {
        BluetoothAudioMonitor.shared.refreshRoute()
        NowPlayingManager.shared.reassertRemoteCommands()
        NowPlayingManager.shared.forceRefresh(player: self)
    }
    #endif

    // MARK: - Entry points

    /// - Parameter context: the place these tracks came from. Supplying it
    ///   lists that place in the Dock menu's recently played section; callers
    ///   playing an ad-hoc selection (search results, a single track) omit it.
    func play(tracks: [Track], source: PlaySource, startAt track: Track? = nil,
              context: PlayContext? = nil, isRecommendation: Bool? = nil) {
        guard !tracks.isEmpty else { return }
        RunLog.info(.playback, "播放列表 \(tracks.count) 首，从 \(PlaybackDiagnostics.name(track ?? tracks[0])) 开始")
        tracks.forEach { PlatformCatalogStore.shared.restore($0) }
        if let context { recordRecent(context) }
        if playbackMode == .roaming, !suppressAutoActivePlaylistUpdate, context?.kind != .fm {
            // A manual playlist play leaves roaming; keep the queue it built
            // only until this play replaces it below.
            AggregateRoamingService.shared.stopSession(keepQueue: true)
            playbackMode = .listLoop
            UserDefaults.standard.set(playbackMode.rawValue, forKey: "player.playbackMode")
            repeatMode = playbackMode.legacyRepeatMode
            shuffleEnabled = false
        }
        isFMMode = false
        isRecommendationPlayback = isRecommendation ?? Self.inferRecommendationSource(source: source, context: context)
        queue = tracks
        self.source = source
        playNextList.removeAll()
        let startTrack = track ?? tracks[0]
        if !suppressAutoActivePlaylistUpdate {
            pendingPlaylistSwitch = nil
            activePlaylist = Self.inferActivePlaylist(source: source, context: context, count: tracks.count)
        }
        if shuffleEnabled {
            reshuffle(keeping: startTrack)
            currentIndex = 0
        } else {
            currentIndex = tracks.firstIndex(where: { $0.id == startTrack.id }) ?? 0
        }
        startPlaying(activeQueue[currentIndex])
        qishuiContinuation.reset()
    }


    // MARK: - Unified 5-mode control & roaming queue

    func setPlaybackMode(_ mode: PlaybackMode, triggeredByUser: Bool = true) {
        guard !isSyncingPlaybackMode else { return }
        let previous = playbackMode
        isSyncingPlaybackMode = true
        defer { isSyncingPlaybackMode = false }

        playbackMode = mode
        UserDefaults.standard.set(mode.rawValue, forKey: "player.playbackMode")
        repeatMode = mode.legacyRepeatMode
        let wantsShuffle = mode.usesShuffledOrder
        if shuffleEnabled != wantsShuffle {
            shuffleEnabled = wantsShuffle
        }

        if triggeredByUser {
            #if os(iOS)
            UIImpactFeedbackGenerator(style: .light).impactOccurred()
            #endif
        }

        RunLog.info(.playback, "播放模式切换：\(previous.displayName) → \(mode.displayName)")

        if previous == .roaming && mode != .roaming {
            AggregateRoamingService.shared.stopSession(keepQueue: true)
            isFMMode = false
        }

        switch mode {
        case .shuffle:
            isFMMode = false
            if let current = currentTrack {
                shuffledQueue = PlaybackQueuePlan.reshuffledCycle(from: queue.isEmpty ? [current] : queue, keepingFirst: current)
                if !queue.contains(where: { $0.id == current.id }) { queue = shuffledQueue }
                currentIndex = 0
            } else if !queue.isEmpty {
                shuffledQueue = PlaybackQueuePlan.reshuffledCycle(from: queue)
                currentIndex = 0
            }

        case .roaming:
            let originPlaylist = activePlaylist
            isFMMode = false
            isRecommendationPlayback = true
            MusicRoamingEngine.shared.activateSeamlessRoaming(
                in: self,
                originPlaylist: originPlaylist,
                interruptCurrent: currentTrack == nil
            )

        case .sequential, .listLoop, .singleLoop:
            isFMMode = false
            if previous.usesShuffledOrder, let current = currentTrack {
                if let idx = queue.firstIndex(where: { $0.id == current.id }) {
                    currentIndex = idx
                }
            }
        }

        if triggeredByUser {
            ToastCenter.shared.show("播放模式：\(mode.displayName)")
        }
        persistState()
    }

    /// Existing aggregate-roaming entry points (banner / config sheet):
    /// sync the unified mode first, then start the aggregate session
    /// directly (MusicRoamingEngine's cross-platform path would do the
    /// same start, so this avoids a double activation).
    func beginAggregateRoamingFromEntry() {
        playbackMode = .roaming
        UserDefaults.standard.set(playbackMode.rawValue, forKey: "player.playbackMode")
        repeatMode = playbackMode.legacyRepeatMode
        shuffleEnabled = false
        isFMMode = false
        isRecommendationPlayback = true
        activePlaylist = ActivePlaylistDescriptor(
            id: "builtin:roaming:aggregate",
            kind: .roaming,
            title: "跨平台聚合漫游"
        )
        Task { @MainActor in
            await AggregateRoamingService.shared.startRoaming(in: self, keepCurrentTrack: false)
            if !AggregateRoamingService.shared.isActiveSession, self.playbackMode == .roaming {
                // Offline / no lanes: local multi-signal fallback.
                MusicRoamingEngine.shared.activateSeamlessRoaming(
                    in: self,
                    originPlaylist: ActivePlaylistDescriptor.mergedFavorites(count: 0),
                    interruptCurrent: self.currentTrack == nil
                )
            }
        }
    }

    func cyclePlaybackModeForExternalControl() {
        setPlaybackMode(playbackMode.nextExternalCycle, triggeredByUser: true)
    }

    /// Classic 3-state repeat cycle for the legacy repeat button.
    func cycleClassicRepeatMode() {
        switch playbackMode {
        case .sequential: setPlaybackMode(.listLoop, triggeredByUser: true)
        case .listLoop: setPlaybackMode(.singleLoop, triggeredByUser: true)
        case .singleLoop: setPlaybackMode(.sequential, triggeredByUser: true)
        case .shuffle, .roaming: setPlaybackMode(.listLoop, triggeredByUser: true)
        }
    }

    func applyExternalShuffle(_ enabled: Bool) {
        if enabled {
            setPlaybackMode(.shuffle, triggeredByUser: false)
        } else if playbackMode.usesShuffledOrder {
            setPlaybackMode(.listLoop, triggeredByUser: false)
        }
    }

    func applyExternalRepeat(_ mode: RepeatMode) {
        switch mode {
        case .one: setPlaybackMode(.singleLoop, triggeredByUser: false)
        case .all: setPlaybackMode(.listLoop, triggeredByUser: false)
        case .off: setPlaybackMode(.sequential, triggeredByUser: false)
        }
    }

    func switchPlaylist(
        descriptor: ActivePlaylistDescriptor,
        tracks: [Track],
        source: PlaySource,
        context: PlayContext? = nil,
        timing: PlaylistSwitchTiming,
        isRoamingTarget: Bool = false
    ) {
        if timing == .afterCurrentTrack, hasCurrentTrack {
            pendingPlaylistSwitch = PendingPlaylistSwitch(
                descriptor: descriptor,
                tracks: tracks,
                source: source,
                context: context,
                isRoamingTarget: isRoamingTarget
            )
            let songName = currentTrack?.name ?? "当前歌曲"
            ToastCenter.shared.show("将在《\(songName)》播完后切换到「\(descriptor.title)」")
            #if os(iOS)
            UIImpactFeedbackGenerator(style: .light).impactOccurred()
            #endif
            return
        }

        pendingPlaylistSwitch = nil
        if isRoamingTarget {
            activePlaylist = .roaming
            setPlaybackMode(.roaming, triggeredByUser: true)
            return
        }
        guard !tracks.isEmpty else {
            ToastCenter.shared.show("「\(descriptor.title)」暂无可播放歌曲")
            return
        }
        // Switching "to" the queue that is already playing only relabels it
        // (and leaves roaming); restarting it would replay the current song.
        if descriptor.kind == .currentQueue,
           tracks.map(\.id) == activeQueue.map(\.id), hasCurrentTrack {
            if playbackMode == .roaming { setPlaybackMode(.listLoop, triggeredByUser: false) }
            activePlaylist = .currentQueue(count: tracks.count)
            ToastCenter.shared.show("已在当前队列（\(tracks.count) 首）")
            return
        }
        activePlaylist = ActivePlaylistDescriptor(
            id: descriptor.id,
            kind: descriptor.kind,
            title: descriptor.title,
            trackCount: tracks.count,
            providerRaw: descriptor.providerRaw,
            playlistNumericID: descriptor.playlistNumericID,
            localPlaylistUUID: descriptor.localPlaylistUUID
        )
        if playbackMode == .roaming {
            setPlaybackMode(.listLoop, triggeredByUser: false)
        }
        suppressAutoActivePlaylistUpdate = true
        play(tracks: tracks, source: source, context: context, isRecommendation: descriptor.kind == .roaming)
        suppressAutoActivePlaylistUpdate = false
        #if os(iOS)
        UIImpactFeedbackGenerator(style: .light).impactOccurred()
        #endif
        ToastCenter.shared.show("已切换到「\(descriptor.title)」（\(tracks.count) 首）")
    }

    func cancelPendingPlaylistSwitch() {
        pendingPlaylistSwitch = nil
        ToastCenter.shared.show("已取消播完切换")
    }

    /// Replaces only upcoming tracks for seamless roaming without interrupting current playback.
    func replaceUpcomingQueueForRoaming(keeping current: Track, upcoming: [Track]) {
        upcoming.forEach { PlatformCatalogStore.shared.restore($0) }
        var seen: Set<Int> = [current.id]
        let filtered = upcoming.filter { seen.insert($0.id).inserted }
        queue = [current] + filtered
        if shuffleEnabled {
            shuffledQueue = queue
        }
        currentIndex = 0
        playNextList.removeAll()
        isRecommendationPlayback = true
        persistState()
    }

    func updateActivePlaylistForRoaming(_ descriptor: ActivePlaylistDescriptor) {
        activePlaylist = descriptor
    }

    func startRoamingQueue(_ tracks: [Track]) {
        guard !tracks.isEmpty else { return }
        tracks.forEach { PlatformCatalogStore.shared.restore($0) }
        isFMMode = false
        isRecommendationPlayback = true
        activePlaylist = .roaming
        queue = tracks
        shuffledQueue = []
        playNextList.removeAll()
        source = .daily
        currentIndex = 0
        startPlaying(tracks[0])
        persistState()
    }

    func appendRoamingTracks(_ tracks: [Track]) {
        guard !tracks.isEmpty else { return }
        tracks.forEach { PlatformCatalogStore.shared.restore($0) }
        let existing = Set(queue.map(\.id))
        let fresh = tracks.filter { !existing.contains($0.id) }
        guard !fresh.isEmpty else { return }
        queue.append(contentsOf: fresh)
        if shuffleEnabled {
            shuffledQueue.append(contentsOf: fresh)
        }
    }

    private static func inferActivePlaylist(source: PlaySource, context: PlayContext?, count: Int) -> ActivePlaylistDescriptor {
        if let context {
            switch context.kind {
            case .playlist:
                if context.id == PlayContext.mergedFavoritesID {
                    return .mergedFavorites(count: count)
                }
                let isLiked = AccountStore.shared.likedSongsPlaylist?.id == context.id
                return ActivePlaylistDescriptor(
                    id: isLiked ? "builtin:favorites" : "playlist:\(context.id)",
                    kind: isLiked ? .favorites : .userPlaylist,
                    title: context.name,
                    trackCount: count,
                    providerRaw: MusicProviderContext.shared.current.rawValue,
                    playlistNumericID: context.id
                )
            case .recents:
                return .recent(count: count)
            case .fm, .heartbeat, .daily:
                return ActivePlaylistDescriptor(
                    id: "builtin:\(context.kind.rawValue)",
                    kind: context.kind == .fm ? .roaming : .other,
                    title: context.name,
                    trackCount: count
                )
            default:
                return ActivePlaylistDescriptor(
                    id: "\(context.kind.rawValue):\(context.id)",
                    kind: .other,
                    title: context.name,
                    trackCount: count
                )
            }
        }
        switch source {
        case .playlist(let id):
            let name = AccountStore.shared.userPlaylists.first(where: { $0.id == id })?.name ?? "歌单 #\(id)"
            return ActivePlaylistDescriptor(
                id: "playlist:\(id)",
                kind: .userPlaylist,
                title: name,
                trackCount: count,
                playlistNumericID: id
            )
        case .daily:
            return ActivePlaylistDescriptor(id: "builtin:daily", kind: .other, title: "每日推荐", trackCount: count)
        case .cloud:
            return ActivePlaylistDescriptor(id: "builtin:cloud", kind: .other, title: "音乐云盘", trackCount: count)
        default:
            return .currentQueue(count: count)
        }
    }

    /// Starts `tracks` in shuffled order from a random first track
    /// (used by the local audio library's shuffle button).
    func playShuffled(tracks: [Track], source: PlaySource, context: PlayContext? = nil, isRecommendation: Bool? = nil) {
        guard !tracks.isEmpty else { return }
        if !playbackMode.usesShuffledOrder {
            // Unified with every other platform/entry point: shuffle is a
            // playback mode, not just a queue order (play() clears FM anyway).
            isFMMode = false
            setPlaybackMode(.shuffle, triggeredByUser: true)
        }
        let startTrack = tracks.randomElement() ?? tracks[0]
        play(tracks: tracks, source: source, startAt: startTrack, context: context, isRecommendation: isRecommendation)
    }

    func playQishuiScene(_ scene: QishuiListeningScene) {
        guard pendingQishuiScene != scene else { return }
        pause()
        let outgoing = currentTrack
        let played = QishuiPlayedMedia(track: outgoing, position: progress)
        let state = QishuiFeedState(kind: .scene(scene), startedAt: Int64(Date().timeIntervalSince1970))
        pendingQishuiScene = scene
        isLoadingQishuiFeed = true
        qishuiContinuation.load(state, excluding: [outgoing].compactMap { $0 },
                                played: [played].compactMap { $0 }) { [weak self] result in
            guard let self else { return }
            self.pendingQishuiScene = nil
            self.isLoadingQishuiFeed = false
            switch result {
            case .success(let batch):
                guard !batch.tracks.isEmpty else {
                    ToastCenter.shared.show(String(localized: "此场景暂无推荐歌曲"))
                    return
                }
                self.play(tracks: batch.tracks, source: .qishuiFeed(batch.state, playlistID: nil))
            case .failure(let error):
                ToastCenter.shared.show(error.localizedDescription)
            }
        }
    }

    private func cancelQishuiFeedLoad() {
        qishuiContinuation.cancel()
        pendingQishuiScene = nil
        isLoadingQishuiFeed = false
    }

    func playTrack(_ track: Track) {
        if let idx = activeQueue.firstIndex(where: { $0.id == track.id }) {
            currentIndex = idx
            startPlaying(track)
        } else {
            play(tracks: [track], source: .none)
        }
    }

    /// Insert a track right after the current one.
    func addToPlayNext(_ track: Track, playNow: Bool = false) {
        playNextList.append(track)
        if playNow || currentTrack == nil {
            advanceToNext(userInitiated: true)
        } else {
            ToastCenter.shared.show(String(localized: "已添加到下一首播放"))
        }
    }

    /// Non-disruptively updates the unplayed future tail of the queue for Aggregate Roaming 2.0
    /// (live lane/weight changes, 「换一批」, and endless auto-extend) without interrupting the
    /// currently playing song or touching manually queued `playNextList` tracks.
    func applyAggregateRoamingTail(removingIDs: Set<Int>, appending fresh: [Track]) {
        if !removingIDs.isEmpty {
            let currentID = currentTrack?.id
            queue.removeAll { removingIDs.contains($0.id) && $0.id != currentID }
            if shuffleEnabled {
                shuffledQueue.removeAll { removingIDs.contains($0.id) && $0.id != currentID }
            }
            if let currentID, let newIdx = activeQueue.firstIndex(where: { $0.id == currentID }) {
                currentIndex = newIdx
            }
        }
        guard !fresh.isEmpty else { return }
        fresh.forEach { PlatformCatalogStore.shared.restore($0) }
        let existing = Set(queue.map(\.id))
        let unique = fresh.filter { !existing.contains($0.id) }
        guard !unique.isEmpty else { return }
        queue.append(contentsOf: unique)
        if shuffleEnabled {
            shuffledQueue.append(contentsOf: unique)
        }
    }

    /// Batch-add tracks to the play-next list, skipping the current track
    /// and duplicates. Returns how many were actually appended.
    @discardableResult
    func addTracksToPlayNext(_ tracks: [Track]) -> Int {
        let currentID = currentTrack?.id
        var existingIDs = Set(playNextList.map(\.id))
        var appended: [Track] = []
        appended.reserveCapacity(tracks.count)
        for track in tracks {
            if track.id == currentID { continue }
            guard existingIDs.insert(track.id).inserted else { continue }
            appended.append(track)
        }
        guard !appended.isEmpty else { return 0 }
        playNextList.append(contentsOf: appended)
        if currentTrack == nil {
            advanceToNext(userInitiated: true)
        } else {
            ToastCenter.shared.show(String(localized: "已将 \(appended.count) 首歌曲加入待播放列表"))
        }
        return appended.count
    }

    func togglePlayPause() {
        RunLog.info(.playback, isPlaying ? "点击暂停" : "点击播放 \(currentTrack.map(PlaybackDiagnostics.name) ?? "（无歌曲）")")
        if isLoadingQishuiFeed || fmLoadID != nil {
            pause()
            return
        }
        guard let track = currentTrack else { return }
        if !isPlaying {
            // A manual resume supersedes any pending headphone auto-resume.
            pausedByHeadphoneRemovalAt = nil
            headphoneAutoResumeTask?.cancel()
            headphoneAutoResumeTask = nil
        }
        if !isPlaying, qishuiFeedDrained, source.qishuiFeed?.hasMore == true {
            advanceToNext(userInitiated: true)
            return
        }
        if isPlaying {
            pause()
            return
        } else if !engine.hasCurrentItem {
            zzTrace("toggle restart resumeAt=\(progress)")
            // Restored session: re-resolve the source.
            startPlaying(track, resumeAt: progress)
            return
        } else {
            // A manual resume supersedes any pending interruption
            // recovery; activate our session before restarting the engine
            // in case another app took the route while we were paused.
            #if os(iOS)
            wasPlayingBeforeInterruption = false
            resumeOnForegroundAfterInterruption = false
            cancelOtherAppFinishWatcher()
            ensureAudioSessionActiveForPlayback()
            #endif
            engine.play()
            zzTrace("toggle engine.play state=\(engine.state) t=\(String(describing: engine.currentPlaybackTime)) progress=\(progress)")
            isPlaying = engine.state == .playing || engine.state == .loading
            if isPlaying {
                stallDetector.noteResumed(engineState: engine.state, gracePeriod: stallDetectionConfiguration.gracePeriod)
                scrobbleStartIfNeeded()
            }
        }
        NowPlayingManager.shared.updateElapsed(progress, rate: isPlaying ? 1 : 0)
    }

    func pause() {
        pause(preserveHeadphoneAutoResume: false)
    }

    private func pause(preserveHeadphoneAutoResume: Bool) {
        if !preserveHeadphoneAutoResume {
            pausedByHeadphoneRemovalAt = nil
            headphoneAutoResumeTask?.cancel()
            headphoneAutoResumeTask = nil
        }
        #if os(iOS)
        if !preserveHeadphoneAutoResume {
            wasPlayingBeforeInterruption = false
            resumeOnForegroundAfterInterruption = false
            cancelOtherAppFinishWatcher()
        }
        #endif
        if isPlaying { RunLog.info(.playback, "暂停 \(currentTrack?.id ?? 0) at=\(Int(progress))") }
        cancelStallRecovery()
        stallDetector.notePaused()
        fmLoadID = nil
        cancelQishuiFeedLoad()
        if let resolution = trackResolution, resolution.generation == resolveGeneration {
            resolveGeneration += 1
            resolution.task.cancel()
            trackResolution = nil
            clearEngine()
            releaseCurrentPlaybackResources()
        }
        cancelVolumeFade()
        engine.pause()
        engine.volume = volume
        isPlaying = false
        #if os(iOS)
        endBackgroundTransitionGuard()
        #endif
        AudioSpectrum.shared.reset()
        NowPlayingManager.shared.updateElapsed(progress, rate: 0)
        persistState()
    }

    func next() {
        RunLog.info(.playback, "下一首（当前 \(currentTrack?.id ?? 0)）")
        advanceToNext(userInitiated: true)
    }

    /// Auto-advances to the next track when a Chorus Preview snippet completes.
    func advanceFromChorusPreview() {
        guard isPlaying else { return }
        #if os(iOS)
        beginBackgroundTransitionTask(reason: "chorus-preview-advance")
        #endif
        if sleepTimer.consumeEndOfCurrentTrack() {
            pause()
            return
        }
        RunLog.info(.playback, "高潮速听片段播完，自动切下一首（当前 \(currentTrack?.id ?? 0)）")
        advanceToNext(userInitiated: false)
    }

    func markRecommendationPlayback(_ active: Bool) {
        isRecommendationPlayback = active
    }

    private static func inferRecommendationSource(source: PlaySource, context: PlayContext?) -> Bool {
        if case .daily = source { return true }
        if case .qishuiFeed = source { return true }
        if let kind = context?.kind, kind == .daily || kind == .fm || kind == .heartbeat {
            return true
        }
        return false
    }

    func previous() {
        RunLog.info(.playback, "上一首（当前 \(currentTrack?.id ?? 0)）")
        guard let idx = PlaybackAdvancePlan.previousIndex(
            queueCount: activeQueue.count, currentIndex: currentIndex,
            isFM: isFMMode, repeatMode: repeatMode) else { return }
        currentIndex = idx
        startPlaying(activeQueue[idx])
    }

    /// Recomputes the current lyric line, publishing only on a change.
    /// Uses the same media-time basis as karaoke word highlighting.
    private func rebuildDisplayLyrics(showCredits: Bool, bumpRevision: Bool) {
        let effectiveDuration = duration > 0 ? duration : currentTrack?.duration
        displayLyrics = lyrics?.withFlowingCredits(enabled: showCredits, duration: effectiveDuration)
        displayLyricsRevision &+= 1
        if bumpRevision {
            updateLyricsCursor(at: livePlaybackTime)
            // 只 bump 显示轨，纯歌词观察者（蓝牙/锁屏/小组件）不受扰动。
            displayLyricsCursor.seekRevision &+= 1
        }
    }

    private func bumpLyricsSeekRevision() {
        lyricsCursor.seekRevision &+= 1
        displayLyricsCursor.seekRevision &+= 1
    }

    private func updateLyricsCursor(at seconds: TimeInterval, wordByWord: Bool? = nil) {
        // 提前量只按纯演唱歌词判定，制作人员逐字不能改变正文 0.2s 提前量。
        let wordTimed = (wordByWord ?? SettingsManager.shared.verbatimLyrics) && lyricsHaveWordTiming
        // Line lyrics lead by 0.2s. Authored word timing uses its original timestamps.
        let lead: TimeInterval = wordTimed ? 0 : 0.2
        lyricsCursor.synchronize(lyrics: lyrics, revision: lyricsRevision, at: seconds, playing: isPlaying && !isBuffering && pendingSeek == nil,
            rate: Double(engine.rate), duration: duration, advanceTime: lead, timeOffset: lyricsTimeOffset)
        displayLyricsCursor.synchronize(lyrics: displayLyrics, revision: displayLyricsRevision, at: seconds, playing: isPlaying && !isBuffering && pendingSeek == nil,
            rate: Double(engine.rate), duration: duration, advanceTime: lead, timeOffset: lyricsTimeOffset)
    }

    /// After a user adjustment (progress, lyrics timing/source, audio quality),
    /// wait until the engine is actually rendering again, then re-anchor the
    /// lyrics to its media time. A few follow-up checks catch a stream that
    /// settles late; they only redraw when the lyric clock has drifted.
    private func scheduleLyricsResync() {
        lyricsResync?.cancel()
        lyricsResync = Task { @MainActor [weak self] in
            let deadline = ContinuousClock.now + .seconds(20)
            while ContinuousClock.now < deadline {
                guard !Task.isCancelled, let self else { return }
                if self.pendingSeek == nil, !self.isBuffering, !self.isScrubbing,
                   self.engine.currentPlaybackTime != nil { break }
                try? await Task.sleep(for: .milliseconds(50))
            }
            for (index, delay) in [0, 400, 1200, 3000].enumerated() {
                if delay > 0 { try? await Task.sleep(for: .milliseconds(delay)) }
                guard !Task.isCancelled, let self else { return }
                self.resyncLyricsToPlayback(force: index == 0)
            }
        }
    }

    private func resyncLyricsToPlayback(force: Bool) {
        guard !isScrubbing, pendingSeek == nil, !isBuffering,
              let seconds = engine.currentPlaybackTime, seconds.isFinite else { return }
        let drift = abs(lyricsCursor.playbackTime - lyricsTimeOffset - seconds)
        progress = seconds
        updateLyricsCursor(at: seconds)
        if force || drift > 0.12 {
            zzTrace("lyricsResync t=\(seconds) drift=\(drift) force=\(force)")
            bumpLyricsSeekRevision()
            NowPlayingManager.shared.updateElapsed(seconds, rate: Double(engine.rate))
        }
    }

    func seek(to seconds: TimeInterval, completion: (@MainActor () -> Void)? = nil) {
        interruptRebuffering()
        RunLog.info(.playback, "跳转 \(currentTrack?.id ?? 0) \(Int(progress))s → \(Int(seconds))s")
        guard seconds.isFinite else { return }
        let wasReplacingAutoSwitch = isAutoSwitchingForStall && isReplacingQualityStream
        cancelStallRecovery()
        scheduleLyricsResync()
        cancelQishuiFeedLoad()
        qishuiFeedDrained = false
        cloudHistoryReporter.discontinuity()
        localHistory.discontinuity()
        for reporter in platformReporters { reporter.willSeek(position: engine.currentPlaybackTime ?? progress) }
        let target = min(max(0, seconds), duration > 0 ? duration : max(0, seconds))
        if wasReplacingAutoSwitch, isPlaying, let track = currentTrack {
            progress = target
            ChorusLocatorService.shared.onUserManualSeek(to: target)
            stallDetector.noteSeekBegan()
            startPlaying(track, resumeAt: target)
            return
        }
        ChorusLocatorService.shared.onUserManualSeek(to: target)
        zzTrace("seek target=\(target) item=\(engine.itemID != nil) state=\(engine.state) progress=\(progress)")
        progress = target
        guard let itemID = engine.itemID else {
            updateLyricsCursor(at: target)
            bumpLyricsSeekRevision()
            persistState()
            completion?()
            return
        }
        seekCompletion?()
        cancelAutoMix()
        pendingSeek = (target, itemID)
        seekCompletion = completion
        stallDetector.noteSeekBegan()
        engine.seek(to: target)
        updateLyricsCursor(at: target)
        bumpLyricsSeekRevision()
        NowPlayingManager.shared.updateElapsed(target, rate: 0)
        persistState()
    }

    /// Resolve first while the old stream keeps playing. Only swap after a
    /// usable URL arrives; the queue, lyrics and current play/pause state stay put.
    func switchAudioQuality(to quality: AudioQuality?, alwaysHighest: Bool) async {
        interruptRebuffering()
        manualSwitchGeneration &+= 1
        let myManualGen = manualSwitchGeneration
        let targetTrackID = currentTrack?.id
        await preemptStallRecoveryForManualSwitch()
        guard myManualGen == manualSwitchGeneration, currentTrack?.id == targetTrackID else { return }
        stallBlacklist.removeAll()
        stallDetector.noteManualSwitchBegan()
        _ = await switchStream(to: quality, alwaysHighest: alwaysHighest, choice: nil,
                               remembersPreference: true, feedback: .manual, rollbackOnFailure: true,
                               resumePositionOverride: nil)
        guard currentTrack?.id == targetTrackID else { return }
        stallDetector.noteManualSwitchCompleted(engineState: engine.state,
                                                gracePeriod: stallDetectionConfiguration.gracePeriod)
    }

    /// Plays the current song from one source the user picked, without
    /// touching the quality preference.
    func switchSource(to choice: PlaybackSourceChoice) async {
        interruptRebuffering()
        manualSwitchGeneration &+= 1
        let myManualGen = manualSwitchGeneration
        let targetTrackID = currentTrack?.id
        await preemptStallRecoveryForManualSwitch()
        guard myManualGen == manualSwitchGeneration, currentTrack?.id == targetTrackID else { return }
        stallBlacklist.removeAll()
        stallDetector.noteManualSwitchBegan()
        _ = await performSourceSwitch(to: choice, remembersPreference: true, feedback: .manual,
                                      rollbackOnFailure: true, resumePositionOverride: nil)
        guard currentTrack?.id == targetTrackID else { return }
        stallDetector.noteManualSwitchCompleted(engineState: engine.state,
                                                gracePeriod: stallDetectionConfiguration.gracePeriod)
    }

    private enum SourceSwitchFeedback {
        case manual
        case silent
    }

    private func performSourceSwitch(
        to choice: PlaybackSourceChoice,
        remembersPreference: Bool,
        feedback: SourceSwitchFeedback,
        rollbackOnFailure: Bool,
        resumePositionOverride: TimeInterval?
    ) async -> Bool {
        switch choice {
        case .downloaded, .cached:
            return await switchToLocalCopy(choice, feedback: feedback, resumePositionOverride: resumePositionOverride)
        default:
            return await switchStream(to: nil, alwaysHighest: true, choice: choice,
                                      remembersPreference: remembersPreference, feedback: feedback,
                                      rollbackOnFailure: rollbackOnFailure,
                                      resumePositionOverride: resumePositionOverride)
        }
    }

    /// Moves the current song onto its downloaded or cached file at the same
    /// position. Needs no network; a file that fails to open takes the
    /// ordinary failure path, which loads the song again without local copies.
    private func switchToLocalCopy(
        _ choice: PlaybackSourceChoice,
        feedback: SourceSwitchFeedback = .manual,
        resumePositionOverride: TimeInterval? = nil
    ) async -> Bool {
        guard !isSwitchingAudioQuality, let track = currentTrack else { return false }
        var generation = resolveGeneration
        isSwitchingAudioQuality = true
        defer { isSwitchingAudioQuality = false }
        var offlineLease: OfflinePlaybackLease?
        var cached: (entry: AudioCacheEntry, lease: UUID)?
        switch choice {
        case .downloaded(let id):
            offlineLease = try? await OfflineStore.shared.acquire(id: id)
        case .cached:
            if let entry = try? await AudioCache.shared.fallbackEntry(for: track) {
                cached = (entry, await AudioCache.shared.retain(entry))
            }
        default:
            return false
        }
        guard generation == resolveGeneration, currentTrack?.id == track.id,
              let url = offlineLease?.url ?? cached?.entry.fileURL else {
            if let offlineLease { Task { try? await OfflineStore.shared.release(offlineLease) } }
            if let cached { releaseAudioCacheLease(cached.lease) }
            if case .manual = feedback, generation == resolveGeneration, currentTrack?.id == track.id {
                ToastCenter.shared.show(String(localized: "本地文件已不可用"))
            }
            return false
        }
        // The load still in flight is superseded by the chosen file.
        if !engine.hasCurrentItem || isBuffering {
            resolveGeneration &+= 1
            generation = resolveGeneration
        }
        let position = resumePositionOverride ?? livePlaybackTime
        progress = position
        pinnedSource = nil
        currentExternalSourceID = nil
        servedQishuiQualityOption = nil
        isTrial = false
        let reported = offlineLease?.descriptor.identity.quality ?? cached?.entry.metadata.servedQuality
        servedQuality = AudioQualityCheck.localLevel(url: url, reported: reported)
        if let cached, case .external(let name) = cached.entry.metadata.source {
            externalSource = name
            externalQualityTitle = cachedQualityTitle(cached.entry, track: track)
            externalBitrate = cached.entry.metadata.servedBitrate
            reportingBitrate = externalBitrate.map { $0 / 1000 }
        } else {
            externalSource = nil
            reportingBitrate = nil
        }
        AudioSpectrum.shared.beginPreparing()
        let loaded = await installResolvedAsset(AVURLAsset(url: url), for: track, generation: generation,
                                                durationMS: offlineLease.map { Int($0.descriptor.duration * 1000) },
                                                cacheLease: cached?.lease, offlineLease: offlineLease,
                                                resumeAt: position)
        guard generation == resolveGeneration, currentTrack?.id == track.id, case .loaded = loaded else { return false }
        scheduleLyricsResync()
        persistState()
        if case .manual = feedback {
            let quality = servedQuality.flatMap(AudioQuality.init(rawValue:))
                .map { AudioQualityOption.unifiedTitle(quality: $0) } ?? String(localized: "未知音质")
            ToastCenter.shared.show(offlineLease != nil
                ? String(localized: "已切换到已下载的文件（\(quality)）")
                : String(localized: "已切换到已缓存的文件（\(quality)）"))
        }
        return true
    }

    /// The source and tier a switch asks, when it is not the platform's own
    /// stream: a chosen platform, or the source serving a gray track.
    private func replacementTarget(_ choice: PlaybackSourceChoice?) -> (AudioSourceID, AudioQuality)? {
        let settings = SettingsManager.shared
        switch choice {
        case .platform(let id, let quality)?: return (id, quality)
        case nil:
            guard let id = currentExternalSourceID ?? (settings.playbackSourceMode == .custom ? .custom : nil) else { return nil }
            return (id, settings.preferredPlaybackQuality)
        default: return nil
        }
    }

    private func switchStream(
        to quality: AudioQuality?,
        alwaysHighest: Bool,
        choice: PlaybackSourceChoice?,
        remembersPreference: Bool = true,
        feedback: SourceSwitchFeedback = .manual,
        rollbackOnFailure: Bool = true,
        resumePositionOverride: TimeInterval? = nil,
        recovery: RecoveryRequest? = nil
    ) async -> Bool {
        guard !isSwitchingAudioQuality else { return false }
        let settings = SettingsManager.shared
        if choice == nil {
            settings.alwaysHighestAudioQuality = alwaysHighest
            if let quality { settings.audioQuality = quality }
        }
        guard let track = currentTrack else { return false }
        guard networkState.connected else {
            if case .manual = feedback {
                ToastCenter.shared.show(choice == nil ? String(localized: "音质偏好已保存，联网播放时生效") : String(localized: "联网后才能切换音源"))
            }
            return false
        }
        // A chosen source may replace a song that is still loading or stuck
        // buffering, which is when it is needed most; a preference change
        // waits for the next load.
        let replacesLoading = !engine.hasCurrentItem || isBuffering
        guard choice != nil || !replacesLoading else {
            if case .manual = feedback {
                ToastCenter.shared.show(String(localized: "音质偏好已保存，下次载入时生效"))
            }
            return false
        }
        var generation = resolveGeneration
        let scope = offlineAccountScope
        isSwitchingAudioQuality = true
        defer {
            isSwitchingAudioQuality = false
            interruptRebuffering()
        }
        do {
            var url: URL
            let served: String?
            var qishuiOption: AudioQualityOption?
            var bitrate: Int?
            var durationMS: Int?
            var trial = false
            var external: ResolvedAudioSource?
            if case .custom(let pin)? = choice {
                let resolved: ResolvedAudioSource
                do {
                    resolved = try await CustomAudioSource.resolve(track: track, pin: pin)
                } catch is CancellationError {
                    return false
                } catch {
                    if case .manual = feedback, generation == resolveGeneration, currentTrack?.id == track.id {
                        ToastCenter.shared.show(String(localized: "该音源暂时无法播放：\(PlaybackFailure.describe(error))"))
                    }
                    return false
                }
                guard !Task.isCancelled, generation == resolveGeneration,
                      currentTrack?.id == track.id, scope == offlineAccountScope else { return false }
                url = resolved.url
                served = resolved.quality?.rawValue
                external = resolved
            } else if let (sourceID, wanted) = replacementTarget(choice) {
                // A gray track switches tiers on the source that is serving
                // it; a chosen platform is asked for the chosen tier.
                let resolution = await AudioSourceResolver.resolve(track, source: sourceID, quality: wanted)
                guard !Task.isCancelled, generation == resolveGeneration,
                      currentTrack?.id == track.id, scope == offlineAccountScope else { return false }
                guard let resolved = resolution.source else {
                    if case .manual = feedback {
                        if choice != nil {
                            let reason = resolution.failures.first?.reason ?? String(localized: "没有找到这首歌")
                            ToastCenter.shared.show(String(localized: "该音源暂时无法播放：\(reason)"))
                        } else {
                            ToastCenter.shared.show("当前音源暂不支持此音质，继续原音质播放")
                        }
                    }
                    return false
                }
                url = resolved.url
                served = resolved.quality?.rawValue
                external = resolved
            } else {
                let result: SongURLData?
                if case .official(let level)? = choice {
                    result = try await MusicLibrary.songURL(ids: [track.id], level: level.rawValue).first
                } else if alwaysHighest {
                    result = try await MusicLibrary.preferredSongURL(id: track.id,
                        quality: settings.preferredPlaybackQuality, alwaysHighest: true)
                } else {
                    result = try await MusicLibrary.songURL(ids: [track.id], level: settings.audioQuality.rawValue).first
                }
                guard !Task.isCancelled, generation == resolveGeneration,
                      currentTrack?.id == track.id, scope == offlineAccountScope else { return false }
                guard let data = result, let address = data.url,
                      let platformURL = track.playbackURL(address) else {
                    if case .manual = feedback {
                        ToastCenter.shared.show("当前歌曲或账号暂不支持此音质，继续原音质播放")
                    }
                    return false
                }
                guard data.freeTrialInfo == nil || isTrial else {
                    if case .manual = feedback {
                        ToastCenter.shared.show("此音质仅可试听，继续原音质完整播放")
                    }
                    return false
                }
                url = platformURL
                served = data.resolvedAudioQuality?.rawValue ?? data.level
                qishuiOption = track.platformSong?.source == .qishui ? data.qishuiQualityOption : nil
                bitrate = data.br > 0 ? data.br / 1000 : nil
                durationMS = data.time
                trial = data.freeTrialInfo != nil
            }
            let actual = served.flatMap(AudioQuality.init(rawValue:))
            if let recovery {
                guard acceptsRecovery(recovery, track: track), !trial, let actual,
                      !ContentDecryption.isEncrypted(url), !url.isFileURL else { return false }
                if recovery.candidate.sameSource {
                    guard let previous = servedQuality.flatMap(AudioQuality.init(rawValue:)),
                          AudioQualityOption.isBelow(actual, previous) else { return false }
                }
                if let ceiling = recoveryQualityCeiling, AudioQualityOption.isBelow(ceiling, actual) { return false }
            }
            if case .silent = feedback, let currentURL = engine.sourceURL, url == currentURL {
                return false
            }
            if choice == nil || external == nil, let served, served == servedQuality,
               external?.id == currentExternalSourceID, trial == isTrial {
                if choice != nil { pinnedSource = nil; return false }
                if case .manual = feedback, let actual, !alwaysHighest, actual != quality {
                    ToastCenter.shared.show("当前可播放音质为\(actual.displayName)")
                }
                return false
            }
            if ContentDecryption.isEncrypted(url) {
                do {
                    url = try await ContentDecryption.prepareForPlayback(url)
                    if var ext = external {
                        ext.url = url
                        external = ext
                    }
                } catch is CancellationError {
                    return false
                } catch {
                    if case .manual = feedback, generation == resolveGeneration, currentTrack?.id == track.id {
                        ToastCenter.shared.show(String(localized: "该音源暂时无法播放：\(PlaybackFailure.describe(error))"))
                    }
                    return false
                }
                guard !Task.isCancelled, generation == resolveGeneration,
                      currentTrack?.id == track.id, scope == offlineAccountScope else { return false }
            }
            // The load still in flight is superseded by the chosen source.
            guard !Task.isCancelled, generation == resolveGeneration, currentTrack?.id == track.id else { return false }
            if replacesLoading {
                resolveGeneration &+= 1
                generation = resolveGeneration
            }
            let position = resumePositionOverride ?? livePlaybackTime
            let previousURL = engine.sourceURL
            let previousQuality = servedQuality
            let previousQishuiQualityOption = servedQishuiQualityOption
            let previousBitrate = reportingBitrate
            let previousDuration = duration
            let previousTrial = isTrial
            let previousExternal = externalSource
            let previousExternalTitle = externalQualityTitle
            let previousExternalBitrate = externalBitrate
            let previousSourceID = currentExternalSourceID
            let previousOrigin = streamOrigin
            // Hold a file lease until the replacement succeeds, so a cache trim
            // cannot remove the rollback file while the new stream is buffering.
            let previousCacheLease = audioCacheLease
            let previousOfflineLease = offlinePlaybackLease
            audioCacheLease = nil
            offlinePlaybackLease = nil
            var transferredPreviousLeases = false
            defer {
                isReplacingQualityStream = false
                if !transferredPreviousLeases {
                    if let previousCacheLease { releaseAudioCacheLease(previousCacheLease) }
                    if let previousOfflineLease {
                        Task { try? await OfflineStore.shared.release(previousOfflineLease) }
                    }
                }
            }
            isReplacingQualityStream = true
            progress = position
            servedQuality = served
            servedQishuiQualityOption = qishuiOption
            reportingBitrate = bitrate
            isTrial = trial
            externalSource = external?.displayName
            externalQualityTitle = external?.title
            externalBitrate = external?.bitrate
            if let external { reportingBitrate = external.bitrate.map { $0 / 1000 } }
            currentExternalSourceID = external?.id
            streamOrigin = AudioCacheOrigin(sourceID: external?.id, pin: external?.pin)
            AudioSpectrum.shared.beginPreparing()
            let loaded = await loadResolvedURL(track, url: url, durationMS: durationMS,
                generation: generation, resumeAt: position)
            guard !Task.isCancelled, generation == resolveGeneration, currentTrack?.id == track.id else { return false }
            if case .loaded = loaded {
                scheduleLyricsResync()
                persistState()
                NowPlayingManager.shared.updateElapsed(progress, rate: nowPlayingPlaybackRate)
                if case .custom(let pin)? = choice {
                    pinnedSource = PinnedPlaybackSource(trackID: track.id, pin: pin)
                } else {
                    pinnedSource = external?.pin.map { PinnedPlaybackSource(trackID: track.id, pin: $0) }
                }
                if let choice {
                    if remembersPreference {
                        TrackSourcePreferenceStore.shared.remember(track: track, choice: choice, servedQuality: actual)
                    }
                    if case .manual = feedback {
                        ToastCenter.shared.show(PlaybackSourceChoice.switchedMessage(external: external, served: actual))
                    }
                }
                if case .manual = feedback, let actual, !alwaysHighest, actual != quality {
                    ToastCenter.shared.show("当前可播放音质为\(actual.displayName)")
                }
                return true
            } else if rollbackOnFailure, let previousURL {
                servedQuality = previousQuality
                servedQishuiQualityOption = previousQishuiQualityOption
                reportingBitrate = previousBitrate
                duration = previousDuration
                NowPlayingManager.shared.updateMetadata(for: track, duration: duration)
                isTrial = previousTrial
                externalSource = previousExternal
                externalQualityTitle = previousExternalTitle
                externalBitrate = previousExternalBitrate
                currentExternalSourceID = previousSourceID
                streamOrigin = previousOrigin
                transferredPreviousLeases = true
                let restored = await installResolvedAsset(AVURLAsset(url: previousURL), for: track,
                    generation: generation, durationMS: nil,
                    remoteURL: previousURL.isFileURL ? nil : previousURL,
                    cacheLease: previousCacheLease, offlineLease: previousOfflineLease,
                    resumeAt: position)
                guard generation == resolveGeneration, currentTrack?.id == track.id else { return false }
                if case .loaded = restored {
                    scheduleLyricsResync()
                    if case .manual = feedback { ToastCenter.shared.show("音质切换失败，已恢复原音源") }
                } else {
                    if case .manual = feedback { ToastCenter.shared.show("音质切换失败，请重试播放") }
                }
                return false
            } else if rollbackOnFailure, replacesLoading {
                // Nothing played before: look for a source again from here.
                if case .manual = feedback {
                    ToastCenter.shared.show(String(localized: "该音源暂时无法播放，正在查找其他音源"))
                }
                await resolveAndLoad(track, generation: generation, resumeAt: position)
                return false
            }
            return false
        } catch is CancellationError { return false }
        catch {
            if case .manual = feedback, generation == resolveGeneration, currentTrack?.id == track.id {
                ToastCenter.shared.show("音质切换失败，继续原音质播放")
            }
            return false
        }
    }

    private func finishSeek() {
        guard let pendingSeek, engine.itemID == pendingSeek.itemID else { return }
        self.pendingSeek = nil
        stallDetector.noteSeekCompleted(engineState: engine.state, gracePeriod: stallDetectionConfiguration.gracePeriod)
        progress = livePlaybackTime
        zzTrace("finishSeek progress=\(progress)")
        updateLyricsCursor(at: progress)
        bumpLyricsSeekRevision()
        NowPlayingManager.shared.updateElapsed(progress, rate: Double(engine.rate))
        let completion = seekCompletion
        seekCompletion = nil
        completion?()
        persistState()
    }

    private func clearEngine() {
        cancelAutoMix()
        engineInstallationID = UUID()
        engine.onStateChanged = nil
        engine.onSeekCompleted = nil
        engine.onEnded = nil
        engine.onFailure = nil
        pendingSeek = nil
        let completion = seekCompletion
        seekCompletion = nil
        engine.clear()
        engine.httpDataSink = nil
        engine.cachedChunkReader = nil
        isBuffering = false
        completion?()
    }

    /// Reanchor from the engine before showing lyrics after system overlays or
    /// background suspension; a projected clock may span missed engine events.
    func refreshPlaybackPresentation() {
        samplePlaybackClock()
        updateLyricsCursor(at: livePlaybackTime)
        bumpLyricsSeekRevision()
    }

    /// Playback is wanted but nothing sounds: a song resolving, opening or
    /// buffering. In the background the keep-alive holds the app awake through
    /// it; a wait that outlasts every source's timeouts is a stall the player
    /// will not leave by itself (a request frozen by a suspension, a lost
    /// callback), and gets the restart a manual pause and play would give it.
    /// Samples the engine's clock at 30 Hz while anything moves. Paused or
    /// stopped, nothing does: it then ticks once a second instead of waking
    /// the app 30 times a second, in the background too.
    private func startClockSampling() {
        clockSampling?.cancel()
        clockSampling = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                let interval = self?.clockSampleInterval ?? .seconds(1)
                try? await Task.sleep(for: interval)
                guard !Task.isCancelled else { return }
                self?.syncSpectrumSamplingEnabled()
                self?.superviseSoundGap()
                self?.samplePlaybackClock()
            }
        }
    }

    private var clockIsActive: Bool {
        isPlaying || isBuffering || engine.state == .playing || engine.state == .loading
    }

    private var clockSampleInterval: Duration {
        guard clockIsActive else { return .seconds(1) }
        #if os(iOS)
        if UIApplication.shared.applicationState == .background {
            return .milliseconds(500)
        }
        let showsLyrics = showNowPlaying || activePanel == .lyrics
        #else
        let showsLyrics = showNowPlaying || activePanel == .lyrics || SettingsManager.shared.showDesktopLyrics
        if !MainWindowVisibility.shared.isVisible && !SettingsManager.shared.showDesktopLyrics {
            return .milliseconds(500)
        }
        #endif
        if showsLyrics { return .milliseconds(33) }
        return .milliseconds(200)
    }

    private func syncSpectrumSamplingEnabled() {
        #if os(iOS)
        let visible = UIApplication.shared.applicationState != .background
        #else
        let visible = MainWindowVisibility.shared.isVisible
        #endif
        if AudioSpectrum.isSamplingEnabled != visible {
            AudioSpectrum.isSamplingEnabled = visible
        }
    }

    // MARK: - Repeated rebuffering (independent of the long-hang watchdog)

    private var rebufferHistory = RebufferHistory()
    private var recoveryLookup: Task<Void, Never>?
    private var recoveryRevision = 0

    private struct RecoveryRequest {
        let revision: Int
        let installation: UUID
        let policy: RebufferPolicy
        let sourceMode: PlaybackSourceMode
        let accountScope: String?
        let requestedAt: TimeInterval
        let candidate: RebufferPolicy.Candidate
    }

    private func interruptRebuffering() {
        recoveryRevision &+= 1
        recoveryLookup?.cancel()
        recoveryLookup = nil
        let now = ProcessInfo.processInfo.systemUptime
        rebufferHistory.interrupt(at: now)
        if isPlaying, engine.state == .playing, let policy = PlaybackEnhancements.recoveryPolicy() {
            _ = rebufferHistory.observe(.playing, at: now, policy: policy)
        }
    }

    private var eligibleForRebuffering: Bool {
        guard isPlaying, !isFMMode, !usesOfflineQueue, SettingsManager.shared.enhancedFeaturesEnabled,
              !autoMixStatus.isActive, pendingSeek == nil, !isScrubbing,
              let track = currentTrack, !track.noCopyright, track.duration > 0,
              track.provider.descriptor.audioSource != nil else { return false }
        return RebufferHistory.permitsMedia(url: currentAudioURL, downloaded: playsDownloadedCopy,
                                            cached: playsCachedCopy, trial: isTrial, cloud: track.isCloud,
                                            connected: networkState.connected)
    }

    private var recoveryQualityCeiling: AudioQuality? {
        (networkState.expensive || networkState.constrained) ? SettingsManager.shared.activePlaybackQuality.quality : nil
    }

    private func observeRebuffering(track: Track) {
        let now = ProcessInfo.processInfo.systemUptime
        guard let policy = PlaybackEnhancements.recoveryPolicy() else {
            rebufferHistory = RebufferHistory()
            return
        }
        let event: RebufferHistory.Event
        if !eligibleForRebuffering || isSwitchingAudioQuality || recoveryLookup != nil {
            event = .inactive
        } else {
            switch engine.state {
            case .playing: event = .playing
            case .loading: event = .loading
            case .paused, .idle: event = .inactive
            }
        }
        guard rebufferHistory.observe(event, at: now, policy: policy), recoveryLookup == nil else { return }
        let mode = SettingsManager.shared.playbackSourceMode
        let revision = recoveryRevision
        let installation = engineInstallationID
        let scope = offlineAccountScope
        let currentSource = currentExternalSourceID
        let pin = pinnedSource?.trackID == track.id ? pinnedSource?.pin : nil
        recoveryLookup = Task { @MainActor [weak self] in
            guard !Task.isCancelled else { return }
            let choices = await RebufferSources.choices(for: track, current: currentSource, pin: pin, mode: mode)
            guard !Task.isCancelled, let self, revision == self.recoveryRevision else { return }
            self.recoveryLookup = nil
            let available = choices.filter { RebufferSources.allowed($0.choice, track: track, mode: mode) }
            guard let candidate = policy.select(from: available,
                                                current: self.servedQuality.flatMap(AudioQuality.init(rawValue:)),
                                                ceiling: self.recoveryQualityCeiling) else { return }
            let request = RecoveryRequest(revision: revision, installation: installation, policy: policy, sourceMode: mode,
                                          accountScope: scope, requestedAt: now, candidate: candidate)
            guard self.acceptsRecovery(request, track: track) else { return }
            _ = await self.switchStream(to: nil, alwaysHighest: true, choice: candidate.choice,
                                        remembersPreference: false, feedback: .silent,
                                        rollbackOnFailure: true, resumePositionOverride: nil,
                                        recovery: request)
        }
    }

    /// The user may seek, pause, change accounts, turn off a source or move
    /// to a metered network while a source is being queried.
    private func acceptsRecovery(_ request: RecoveryRequest, track: Track) -> Bool {
        guard request.revision == recoveryRevision, request.installation == engineInstallationID,
              request.accountScope == offlineAccountScope, eligibleForRebuffering,
              ProcessInfo.processInfo.systemUptime - request.requestedAt < 15,
              PlaybackEnhancements.recoveryPolicy() == request.policy,
              request.sourceMode == SettingsManager.shared.playbackSourceMode,
              RebufferSources.allowed(request.candidate.choice, track: track, mode: request.sourceMode) else { return false }
        return request.candidate.permitted(upTo: recoveryQualityCeiling)
    }

    private func superviseSoundGap() {
        if let track = currentTrack { observeRebuffering(track: track) }
        pollStallStableResetIfNeeded()
        let needsKeepAlive = isPlaying && currentTrack != nil
            && (engine.state != .playing || stallRecoveryTask != nil)
        let waiting = isPlaying && currentTrack != nil
            && engine.state != .playing && stallRecoveryTask == nil && !isSwitchingAudioQuality
        #if os(iOS)
        backgroundKeepAlive.update(needed: needsKeepAlive && UIApplication.shared.applicationState != .active)
        #endif
        if isPlaying, engine.state == .playing, stallRecoveries?.trackID == currentTrack?.id {
            stallRecoveries = nil
        }
        guard waiting, let track = currentTrack else { playbackStall = nil; return }
        let now = ContinuousClock.now
        guard var stall = playbackStall, stall.generation == resolveGeneration else {
            playbackStall = (resolveGeneration, now, .zero, now)
            return
        }
        // Only time the app was running counts toward `awake`: after a
        // suspension the frozen requests get a moment to finish on their own.
        stall.awake += min(stall.lastTick.duration(to: now), .milliseconds(500))
        stall.lastTick = now
        playbackStall = stall
        guard stall.began.duration(to: now) >= .seconds(90), stall.awake >= .seconds(8) else { return }
        playbackStall = nil
        let count = stallRecoveries?.trackID == track.id ? stallRecoveries!.count : 0
        let resumeAt = progress
        PlaybackDiagnostics.note("stall \(track.id) for \(Int(stall.began.duration(to: now).components.seconds))s "
            + "awake=\(Int(stall.awake.components.seconds))s engine=\(engine.state) resolving=\(trackResolution != nil) "
            + "recoveries=\(count) -> \(count < 2 ? "restart at \(Int(resumeAt))" : "pause")")
        guard count < 2 else {
            stallRecoveries = nil
            pause()
            ToastCenter.shared.show(String(localized: "播放长时间没有响应，已暂停"))
            return
        }
        stallRecoveries = (track.id, count + 1)
        startPlaying(track, resumeAt: resumeAt)
    }

    private func samplePlaybackClock() {
        guard !isScrubbing, pendingSeek == nil,
              let seconds = engine.currentPlaybackTime, seconds.isFinite else { return }
        samplePlaybackReporting(position: seconds, advancing: isPlaying && engine.state == .playing && !isBuffering)
        if isPlaying, let loopTarget = AudioStudioManager.shared.abLoopJumpTarget(for: seconds) {
            seek(to: loopTarget)
            return
        }
        updateLyricsCursor(at: seconds)
        if let actualDuration = engine.playbackDuration(referenceDuration: currentTrack?.duration ?? duration), abs(actualDuration - duration) > 0.1 {
            duration = actualDuration
            if let track = currentTrack { NowPlayingManager.shared.updateMetadata(for: track, duration: duration) }
        }
        if abs(seconds - progress) > 0.45 {
            progress = seconds
            NowPlayingManager.shared.updateElapsed(seconds, rate: Double(engine.rate))
        }
        if isPlaying, lastPlaybackCheckpoint.duration(to: .now) >= .seconds(20) { persistState() }
        if lastAutoMixCheck.duration(to: .now) >= .milliseconds(250) {
            lastAutoMixCheck = .now
            prepareAutoMixIfNeeded()
        }
    }

    func toggleShuffle() {
        guard !isFMMode else { return }
        if playbackMode.usesShuffledOrder {
            setPlaybackMode(.listLoop, triggeredByUser: true)
        } else {
            setPlaybackMode(.shuffle, triggeredByUser: true)
        }
    }

    func cycleRepeatMode() {
        guard !isFMMode else { return }
        cycleClassicRepeatMode()
    }

    /// Jump to a track in the upcoming list (queue panel click).
    func jumpTo(_ track: Track) {
        if let nextIdx = playNextList.firstIndex(where: { $0.id == track.id }) {
            playNextList.removeSubrange(0...nextIdx)
            startPlaying(track)
            return
        }
        if let idx = activeQueue.firstIndex(where: { $0.id == track.id }) {
            currentIndex = idx
            startPlaying(track)
        }
    }

    func removeFromUpcoming(_ track: Track) {
        if let idx = playNextList.firstIndex(where: { $0.id == track.id }) {
            playNextList.remove(at: idx)
            return
        }
        if let idx = queue.firstIndex(where: { $0.id == track.id }), idx != currentIndex || shuffleEnabled {
            queue.remove(at: idx)
            if !shuffleEnabled && idx < currentIndex {
                currentIndex = max(0, currentIndex - 1)
            }
        }
        if let idx = shuffledQueue.firstIndex(where: { $0.id == track.id }), idx != currentIndex || !shuffleEnabled {
            shuffledQueue.remove(at: idx)
            if shuffleEnabled && idx < currentIndex {
                currentIndex = max(0, currentIndex - 1)
            }
        }
    }

    /// Queue rows carry their occurrence, so a repeated song selects the row
    /// the listener clicked rather than its first occurrence.
    func jumpToUpcoming(at index: Int, matching trackID: Int) {
        guard let selected = upcomingCandidate(at: index, matching: trackID) else { return }
        switch selected.origin {
        case .inserted(let offset):
            playNextList.removeSubrange(0...offset)
        case .queue(let offset):
            if !playNextList.isEmpty { playNextList.removeAll() }
            currentIndex = offset
        case .fm: return
        }
        startPlaying(selected.track)
    }

    /// Removes the row itself: a repeated song leaves the occurrence the
    /// listener chose, not its first one, so the current index stays put.
    func removeUpcoming(at index: Int, matching trackID: Int) {
        guard let selected = upcomingCandidate(at: index, matching: trackID) else { return }
        switch selected.origin {
        case .inserted(let offset): playNextList.remove(at: offset)
        case .queue(let offset): removeQueueRow(at: offset, trackID: selected.track.id)
        case .fm: return
        }
    }

    /// Match the displayed snapshot so a drag cannot edit a different row if
    /// playback advances before it is dropped. Index-based movement preserves
    /// separate occurrences of the same song.
    @discardableResult
    func moveUpcoming(from offsets: IndexSet, to destination: Int, matching trackIDs: [Int]) -> Bool {
        guard !isFMMode, upcomingTracks.map(\.id) == trackIDs,
              offsets.allSatisfy({ trackIDs.indices.contains($0) }),
              (0...trackIDs.count).contains(destination),
              let reordered = PlaybackQueuePlan.reorderingUpcoming(
                queue: activeQueue, currentIndex: currentIndex, inserted: playNextList,
                from: offsets, to: destination
              ) else { return false }
        if shuffleEnabled {
            // Keep the canonical order's membership in sync when priority
            // entries are promoted without duplicating existing tracks.
            let existingIDs = Set(queue.map(\.id))
            queue.append(contentsOf: playNextList.filter { !existingIDs.contains($0.id) })
            shuffledQueue = reordered
        } else {
            queue = reordered
        }
        playNextList.removeAll()
        persistState()
        return true
    }

    /// The row sits after the current index in the active order; the other
    /// order drops one copy of the same song so both stay the same length.
    private func removeQueueRow(at offset: Int, trackID: Int) {
        if shuffleEnabled {
            shuffledQueue.remove(at: offset)
            if let idx = queue.firstIndex(where: { $0.id == trackID }) { queue.remove(at: idx) }
        } else {
            queue.remove(at: offset)
            if let idx = shuffledQueue.firstIndex(where: { $0.id == trackID }) { shuffledQueue.remove(at: idx) }
        }
    }

    /// The row at `index` of `upcomingTracks`, if it still shows `trackID`.
    private func upcomingCandidate(at index: Int, matching trackID: Int) -> PlaybackQueueCandidate? {
        let candidates = PlaybackQueuePlan.next(queue: activeQueue, currentIndex: currentIndex, inserted: playNextList,
                                                fm: [], isFM: false, repeatAll: false, limit: max(0, index + 1))
        guard candidates.indices.contains(index), candidates[index].track.id == trackID else { return nil }
        return candidates[index]
    }

    // MARK: - Personal FM

    /// - Parameter provider: the platform to roam; defaults to the active one.
    func startFM(provider: MusicProvider? = nil, qqScene: QQMusicRecommendationMode? = nil) {
        let context = MusicProviderContext.shared
        let provider = provider ?? context.current
        let switchesProvider = context.fmProvider != provider
        let switchesScene = qqScene?.id != qqFMSceneID || switchesProvider
        guard fmLoadID == nil, !isFMMode || !isPlaying || switchesScene else { return }
        context.fmProvider = provider
        if switchesProvider { fmUpcoming = [] }
        if provider == .qq {
            if switchesScene { fmUpcoming = [] }
            qqFMSceneID = qqScene?.id
        }
        qishuiContinuation.reset()
        qishuiFeedDrained = false
        recordRecent(.fm)
        isFMMode = true
        isRecommendationPlayback = true
        shuffleEnabled = false
        repeatMode = .off
        playbackMode = .roaming
        UserDefaults.standard.set(playbackMode.rawValue, forKey: "player.playbackMode")
        activePlaylist = .roaming
        queue = []
        shuffledQueue = []
        playNextList = []
        currentIndex = -1
        source = .none
        Task { await fmAdvance() }
    }

    func fmNext() {
        guard isFMMode else { return }
        Task { await fmAdvance() }
    }

    func fmTrash() {
        guard isFMMode, let track = currentTrack else { return }
        Task {
            await fmAdvance()
            try? await MusicLibrary.fmTrash(id: track.id)
        }
    }

    private func fmAdvance() async {
        guard isFMMode, fmLoadID == nil else { return }
        if usesOfflineQueue {
            advanceOffline()
            return
        }
        if fmUpcoming.isEmpty {
            pause()
            let requestID = UUID()
            fmLoadID = requestID
            let refill = await PersonalFMRefill.load { self.fmLoadID == requestID }
            if refill == .superseded { return }
            if case .loaded(let tracks) = refill { fmUpcoming = tracks }
            fmLoadID = nil
        }
        guard !fmUpcoming.isEmpty else { return }
        let track = fmUpcoming.removeFirst()
        pendingAutoAdvance = true
        startPlaying(track)
        if fmUpcoming.isEmpty {
            let generation = resolveGeneration
            if let more = try? await MusicLibrary.personalFM(),
               isFMMode, fmLoadID == nil, generation == resolveGeneration {
                fmUpcoming.append(contentsOf: more)
            }
        }
    }

    // MARK: - Advancing

    private var isManualGaplessPromote = false

    private func advanceToNext(userInitiated: Bool) {
        let outgoingTrack = currentTrack
        let outgoingSeconds = engine.currentPlaybackTime ?? progress
        if pendingQishuiScene != nil { cancelQishuiFeedLoad() }
        if userInitiated, isPlaying, !SettingsManager.shared.automixEnabled,
           let target = autoMixTarget() {
            isManualGaplessPromote = true
            let promoted = autoMix.promotePreparedIfReady(for: target.id, wantsPlayback: true)
            isManualGaplessPromote = false
            if promoted {
                MusicRoamingEngine.shared.recordTransition(
                    finishedTrack: outgoingTrack,
                    listenedSeconds: outgoingSeconds,
                    userSkipped: true
                )
                AggregateRoamingService.shared.recordTrackTransition(
                    finishedTrack: outgoingTrack,
                    listenedSeconds: outgoingSeconds,
                    userSkipped: true,
                    in: self
                )
                if playbackMode == .roaming {
                    MusicRoamingEngine.shared.replenishIfNeeded(in: self)
                }
                return
            }
        }
        let step = PlaybackAdvancePlan.next(
            queueCount: activeQueue.count, currentIndex: currentIndex,
            hasPlayNext: !playNextList.isEmpty, isFM: isFMMode,
            offlineHasCandidates: usesOfflineQueue && !nextCandidates().isEmpty,
            playbackMode: playbackMode, userInitiated: userInitiated,
            qishuiFeed: source.qishuiFeed, isLoadingQishuiFeed: isLoadingQishuiFeed)
        switch step {
        case .offline:
            pendingAutoAdvance = !userInitiated
            advanceOffline()
        case .personalFM:
            Task { await fmAdvance() }
        case .playNext:
            let track = playNextList.removeFirst()
            pendingAutoAdvance = !userInitiated
            startPlaying(track)
        case .queue(let idx):
            if idx == 0 && playbackMode.usesShuffledOrder && queue.count > 1 {
                shuffledQueue = PlaybackQueuePlan.reshuffledCycle(
                    from: queue,
                    avoidingFirstID: outgoingTrack?.id,
                    keepingFirst: nil
                )
            }
            currentIndex = idx
            pendingAutoAdvance = !userInitiated
            startPlaying(activeQueue[idx])
        case .loadMoreQishui(let feed):
            loadMoreQishui(feed, userInitiated: userInitiated)
        case .endOfQueue:
            if userInitiated {
                ToastCenter.shared.show(String(localized: "已经是最后一首了"))
            } else {
                isPlaying = false
                NowPlayingManager.shared.updateElapsed(progress, rate: 0)
            }
        case .waitForQishui, .idle:
            break
        }
        MusicRoamingEngine.shared.recordTransition(
            finishedTrack: outgoingTrack,
            listenedSeconds: outgoingSeconds,
            userSkipped: userInitiated
        )
        AggregateRoamingService.shared.recordTrackTransition(
            finishedTrack: outgoingTrack,
            listenedSeconds: outgoingSeconds,
            userSkipped: userInitiated,
            in: self
        )
        if playbackMode == .roaming {
            MusicRoamingEngine.shared.replenishIfNeeded(in: self)
        }
    }

    private func loadMoreQishui(_ state: QishuiFeedState, userInitiated: Bool) {
        pause()
        qishuiFeedDrained = true
        isLoadingQishuiFeed = true
        qishuiContinuation.record(currentTrack, position: progress)
        let excluded = PlaybackAdvancePlan.qishuiExclusions(
            queue: queue, playNext: playNextList, current: currentTrack)
        qishuiContinuation.load(state, excluding: excluded) { [weak self] result in
            guard let self else { return }
            self.isLoadingQishuiFeed = false
            let message: String
            switch result {
            case .success(let batch):
                self.source = self.source.withQishuiFeed(batch.state)
                let tracks = batch.tracks
                if !tracks.isEmpty {
                    self.queue.append(contentsOf: tracks)
                    if self.shuffleEnabled { self.shuffledQueue.append(contentsOf: tracks) }
                    self.advanceToNext(userInitiated: userInitiated)
                    return
                }
                message = String(localized: "汽水暂时没有新的推荐歌曲")
            case .failure(let error):
                message = error.localizedDescription
            }
            self.persistState()
            ToastCenter.shared.show(message)
        }
    }

    private func handleItemEnded() {
        PlaybackDiagnostics.note("ended \(currentTrack?.id ?? 0) at=\(Int(progress)) playing=\(isPlaying) app=\(Self.appStateName)")
        scrobbleIfNeeded(completed: true)
        MusicRoamingEngine.shared.recordTransition(
            finishedTrack: currentTrack,
            listenedSeconds: max(duration, progress),
            userSkipped: false
        )

        if sleepTimer.consumeEndOfCurrentTrack() {
            progress = duration
            updateLyricsCursor(at: duration)
            pause()
            clearEngine()
            releaseCurrentPlaybackResources()
            return
        }

        guard isPlaying else { return }
        #if os(iOS)
        beginBackgroundTransitionTask(reason: "track-ended")
        #endif

        if let pending = pendingPlaylistSwitch {
            pendingPlaylistSwitch = nil
            switchPlaylist(
                descriptor: pending.descriptor,
                tracks: pending.tracks,
                source: pending.source,
                context: pending.context,
                timing: .immediate,
                isRoamingTarget: pending.isRoamingTarget
            )
            return
        }

        if playbackMode == .singleLoop, !isFMMode {
            for reporter in platformReporters { reporter.restart() }
            seek(to: 0)
            engine.play()
            isPlaying = true
            scrobbleStartIfNeeded()
            return
        }
        advanceToNext(userInitiated: false)
    }

    // MARK: - Source resolution

    private func startPlaying(_ track: Track,
                              localLease: OfflinePlaybackLease? = nil, resumeAt: TimeInterval = 0) {
        PlaybackDiagnostics.note("play \(PlaybackDiagnostics.name(track)) platform=\(track.provider.rawValue) "
            + "auto=\(pendingAutoAdvance) resumeAt=\(Int(resumeAt)) local=\(localLease != nil)")
        resetStallTrackingForNewTrack()
        fmLoadID = nil
        cancelQishuiFeedLoad()
        qishuiFeedDrained = false
        PlatformCatalogStore.shared.restore(track)
        offlineScan?.cancel()
        offlineScan = nil
        offlineScanID = UUID()
        offlineIssue = nil
        currentWasAdvanced = pendingAutoAdvance
        pendingAutoAdvance = false
        scrobbleIfNeeded(completed: false)
        clearEngine()
        releaseCurrentPlaybackResources()
        currentTrack = track
        playbackAccountID = AccountStore.shared.profile?.userId
        progress = resumeAt
        duration = track.duration
        reportingBitrate = nil
        servedQishuiQualityOption = nil
        servedQuality = nil
        externalSource = nil
        currentExternalSourceID = nil
        attempts.reset()
        playbackFailure = nil
        isTrial = false
        lyrics = nil
        resolvedLyricsSource = nil
        lyricsSourcesWithoutLyrics = []
        lyricsLoadFailed = false
        for reporter in platformReporters { reporter.restart() }
        isPlaying = true
        lyricsCursor.activeIndex = nil
        displayLyricsCursor.activeIndex = nil
        // Before the URL is even resolved: holds the bars still rather than
        // letting them fall back to the decorative animation for the moment it
        // takes to find out whether this source can be tapped.
        AudioSpectrum.shared.beginPreparing()
        resolveGeneration += 1
        let generation = resolveGeneration
        if advancingAfterFailure {
            advancingAfterFailure = false
        } else {
            consecutiveFailures = 0
        }

        ChorusLocatorService.shared.onTrackWillStart(track: track)
        AudioStudioManager.shared.handleTrackChanged(trackKey: "\(track.provider.rawValue):\(track.id)", localFileURL: localLease?.url)
        Task { await AccompanimentCoordinator.shared.handleTrackChanged(track) }
        NowPlayingManager.shared.updateMetadata(for: track, duration: track.duration)
        persistState()

        trackResolution?.task.cancel()
        let resolution = Task {
            defer {
                if trackResolution?.generation == generation { trackResolution = nil }
            }
            guard generation == resolveGeneration else { return }
            await resolveAndLoad(track, generation: generation, localLease: localLease, resumeAt: resumeAt)
        }
        trackResolution = (generation, resolution)
        Task {
            await loadLyrics(for: track, generation: generation)
        }
    }

    /// Downloads first, then the song cache, then every enabled source at
    /// once (`PlaybackSourceResolver`). A local copy plays when it serves the
    /// expected tier, or was lately found as good as anything the sources had
    /// for it (`BestOfferMemory`, `AudioCacheMetadata.bestFor`); otherwise
    /// the sources are asked, and a local copy at least as good as their best
    /// still plays.
    ///
    /// - Parameter skipsLocalCopies: set when the downloaded or cached copy
    ///   just failed to play, so the reload fetches the song again instead
    ///   of the same file.
    private func resolveAndLoad(_ track: Track, generation: Int,
                                localLease: OfflinePlaybackLease? = nil,
                                skipsLocalCopies: Bool = false,
                                resumeAt: TimeInterval = 0) async {
        let goal = QualityRace.Goal.current
        let cacheEnabled = SettingsManager.shared.enableAudioCache && !skipsLocalCopies
        // A stream found by a fresh resolution is the best the sources had
        // for the goal; one found after a source failed may not be.
        streamOrigin = AudioCacheOrigin(bestFor: attempts.excluded.isEmpty ? goal : nil)

        // A device-local audio file (MP3/FLAC/M4A/WAV) plays immediately offline with zero network.
        if let deviceFileURL = LocalAudioLibraryStore.shared.playableFileURL(for: track.id) {
            LocalAudioLibraryStore.shared.autoMatchIfNeeded(trackID: track.id)
            await playDeviceLocalFile(deviceFileURL, for: track, generation: generation, resumeAt: resumeAt)
            return
        }

        // A downloaded copy beats the network, and is all there is without one.
        if !skipsLocalCopies, let lease = await acquireOfflineLease(for: track, generation: generation, reusing: localLease, goal: goal) {
            await playOfflineFile(lease, for: track, generation: generation, resumeAt: resumeAt)
            return
        }
        guard generation == resolveGeneration else { return }

        if cacheEnabled, !usesOfflineQueue, let cached = await goodCachedCopy(of: track, goal: goal) {
            guard generation == resolveGeneration else { return }
            await playCachedCopy(cached, for: track, generation: generation, resumeAt: resumeAt)
            return
        }
        guard generation == resolveGeneration else { return }

        // Without a network, the cache is the last place to look.
        if usesOfflineQueue {
            if cacheEnabled, await loadFallbackCache(for: track, generation: generation, resumeAt: resumeAt) { return }
            guard generation == resolveGeneration else { return }
            unavailableOffline(track, generation: generation)
            return
        }

        // The same chain for every platform: every enabled source at once,
        // then a local copy of any tier, then the platform's preview.
        guard let resolution = await openResolvedSource(track, official: nil, generation: generation,
                                                        prefersLocalCopy: !skipsLocalCopies, resumeAt: resumeAt) else { return }
        if resolution.url == nil || resolution.isTrial {
            // No full stream anywhere: any local copy beats a preview.
            if !skipsLocalCopies, let lease = await acquireOfflineLease(for: track, generation: generation, anyQuality: true) {
                await playOfflineFile(lease, for: track, generation: generation, resumeAt: resumeAt)
                return
            }
            guard generation == resolveGeneration else { return }
            if cacheEnabled, await loadFallbackCache(for: track, generation: generation, resumeAt: resumeAt) { return }
            guard generation == resolveGeneration else { return }
        }
        guard let url = resolution.url else {
            handleUnplayable(track)
            return
        }
        let data = resolution.data
        streamOrigin = AudioCacheOrigin(bestFor: streamOrigin.bestFor)
        if !skipsLocalCopies, !resolution.isTrial,
           await playBetterLocalCopy(track, than: data?.resolvedAudioQuality?.rawValue ?? data?.level,
                                     generation: generation, resumeAt: resumeAt) { return }

        servedQuality = data?.resolvedAudioQuality?.rawValue ?? data?.level
        servedQishuiQualityOption = track.platformSong?.source == .qishui ? data?.qishuiQualityOption : nil
        reportingBitrate = data.flatMap { $0.br > 0 ? $0.br / 1000 : nil }
        if data?.freeTrialInfo != nil {
            isTrial = true
            ToastCenter.shared.show(String(localized: "VIP 歌曲，当前为试听片段"))
        }
        _ = await loadResolvedURL(track, url: url, durationMS: data?.time, generation: generation, resumeAt: resumeAt)
    }

    /// The song's cached copy when it is good enough for `goal`: it serves the
    /// tier, it was the best on offer when cached, or the sources lately had
    /// nothing better.
    private func goodCachedCopy(of track: Track, goal: QualityRace.Goal) async -> AudioCacheEntry? {
        if let entry = try? await AudioCache.shared.entry(for: track, goal: goal) { return entry }
        guard let floor = await BestOfferMemory.shared.floor(trackID: track.id, goal: goal),
              let entry = try? await AudioCache.shared.storedEntry(for: track),
              AudioCache.rank(entry.metadata.servedQuality) >= floor else { return nil }
        return entry
    }

    private func playCachedCopy(_ cached: AudioCacheEntry, for track: Track, generation: Int,
                                resumeAt: TimeInterval) async {
        let lease = await AudioCache.shared.retain(cached)
        guard generation == resolveGeneration else {
            releaseAudioCacheLease(lease)
            return
        }
        servedQuality = AudioQualityCheck.localLevel(url: cached.fileURL, reported: cached.metadata.servedQuality)
        if case .external(let source) = cached.metadata.source {
            externalSource = source
            externalQualityTitle = cachedQualityTitle(cached, track: track)
        }
        _ = await installResolvedAsset(
            AVURLAsset(url: cached.fileURL),
            for: track,
            generation: generation,
            durationMS: nil,
            cacheLease: lease,
            resumeAt: resumeAt
        )
    }

    /// Resolves the track and opens replacement streams one after another until
    /// one plays. Returns nil when that happened (or the track was replaced),
    /// otherwise what is left: the platform's own stream, or nothing.
    private func openResolvedSource(
        _ track: Track,
        official: PlaybackSourceResolver.Official?,
        generation: Int,
        requiresActivePlayback: Bool = false,
        prefersLocalCopy: Bool = false,
        resumeAt: TimeInterval = 0
    ) async -> PlaybackSourceResolver.Resolution? {
        var official = official
        var pass = 0
        while true {
            guard generation == resolveGeneration, !requiresActivePlayback || isPlaying else { return nil }
            // After a stream failed, the next one is not known to be the best.
            if pass > 0 { streamOrigin.bestFor = nil }
            pass += 1
            let fresh = official == nil ? streamOrigin.bestFor : nil
            let resolution = await PlaybackSourceResolver.resolve(track, official: official, excluding: attempts.excluded)
            guard generation == resolveGeneration, !requiresActivePlayback || isPlaying else { return nil }
            attempts.resolved(resolution.attemptedSources)
            official = official ?? resolution.official
            noteFailure(resolution.failure)
            // Every source was asked: what won is the best there is for now.
            if let goal = fresh, resolution.url != nil, !resolution.isTrial {
                let data = resolution.data
                let best = resolution.external.map { $0.quality?.rawValue } ?? (data?.resolvedAudioQuality?.rawValue ?? data?.level)
                await BestOfferMemory.shared.record(trackID: track.id, goal: goal, best: best)
            }
            guard let external = resolution.external else { return resolution }
            if pass == 1, prefersLocalCopy,
               await playBetterLocalCopy(track, than: external.quality?.rawValue, generation: generation, resumeAt: resumeAt) {
                return nil
            }

            currentExternalSourceID = external.id
            pinnedSource = external.pin.map { PinnedPlaybackSource(trackID: track.id, pin: $0) }
            streamOrigin = AudioCacheOrigin(sourceID: external.id, pin: external.pin, bestFor: streamOrigin.bestFor)
            externalSource = external.displayName
            externalQualityTitle = external.title
            externalBitrate = external.bitrate
            reportingBitrate = external.bitrate.map { $0 / 1000 }
            servedQishuiQualityOption = nil
            servedQuality = external.quality?.rawValue
            isTrial = false
            openingExternalGeneration = generation
            let result = await loadResolvedURL(track, url: external.url, durationMS: nil,
                                               generation: generation, resumeAt: resumeAt)
            if openingExternalGeneration == generation { openingExternalGeneration = nil }
            guard case .failed = result else { return nil }
            let loadError = engine.error
            // The address answered but the stream parser could not read it:
            // the whole file usually plays, as it does on the Mac.
            if StreamAttempts.playsAsWholeFile(loadError) {
                PlaybackDiagnostics.note("load \(track.id) downloading whole file after: \(loadError.map(PlaybackFailure.describe) ?? "?")")
                isBuffering = true
                let file: URL?
                do {
                    file = try await WholeFileDownload.fetch(external.url)
                } catch {
                    file = nil
                    PlaybackDiagnostics.note("load \(track.id) whole file failed: \(PlaybackFailure.describe(error))")
                }
                if let file, generation == resolveGeneration, !requiresActivePlayback || isPlaying {
                    openingExternalGeneration = generation
                    let fileResult = await installResolvedAsset(AVURLAsset(url: file), for: track, generation: generation,
                                                                durationMS: nil, resumeAt: resumeAt)
                    if openingExternalGeneration == generation { openingExternalGeneration = nil }
                    guard case .failed = fileResult else { return nil }
                }
                guard generation == resolveGeneration else { return nil }
            }
            noteFailure(source: external.id, reason: loadError.map(PlaybackFailure.describe)
                        ?? String(localized: "音频无法播放"))
            await attempts.streamFailed(external.id, pin: external.pin, track: track, error: loadError)
            currentExternalSourceID = nil
            externalSource = nil
            externalQualityTitle = nil
            externalBitrate = nil
            reportingBitrate = nil
            servedQuality = nil
            clearEngine()
            releaseCurrentPlaybackResources()
            AudioSpectrum.shared.beginPreparing()
        }
    }

    /// Keeps the first answer of each source: a later pass excludes the ones already tried.
    private func noteFailure(_ failure: PlaybackFailure) {
        guard let previous = playbackFailure else { playbackFailure = failure; return }
        var merged = PlaybackFailure(platform: previous.platform ?? failure.platform,
                                     official: failure.official ?? previous.official,
                                     reason: failure.reason ?? previous.reason, sources: previous.sources)
        for item in failure.sources where !merged.sources.contains(where: { $0.source == item.source }) {
            merged.sources.append(item)
        }
        playbackFailure = merged
    }

    private func noteFailure(source: AudioSourceID, reason: String) {
        guard var failure = playbackFailure else { return }
        failure.sources.removeAll { $0.source == source }
        failure.sources.append(.init(source: source, reason: reason))
        playbackFailure = failure
    }

    private func handleUnplayable(_ track: Track) {
        consecutiveFailures += 1
        let failure = playbackFailure ?? (SettingsManager.shared.playbackSourceMode.usesOfficial
            ? PlaybackFailure(platform: PlaybackSourceResolver.platformName(track), official: String(localized: "没有返回播放地址"))
            : PlaybackSourceResolver.noSourceFailure)
        PlaybackDiagnostics.note("unplayable \(track.id) streak=\(consecutiveFailures) playing=\(isPlaying) -> skip: \(failure.lines)")
        ToastCenter.shared.show(failure.message(for: track))
        guard isPlaying else {
            clearEngine()
            releaseCurrentPlaybackResources()
            #if os(iOS)
            endBackgroundTransitionGuard()
            #endif
            return
        }
        #if os(iOS)
        let inBackground = UIApplication.shared.applicationState != .active
        let allowBackgroundSkip = SettingsManager.shared.autoSkipUnplayableInBackground
        if inBackground && !allowBackgroundSkip {
            isPlaying = false
            endBackgroundTransitionGuard()
            NowPlayingManager.shared.updateElapsed(progress, rate: 0)
            return
        }
        let maxFailures = allowBackgroundSkip ? 8 : 5
        if consecutiveFailures < maxFailures {
            RunLog.warning(.playback, "《\(track.name)》无法播放（连续第 \(consecutiveFailures) 首），自动切下一首")
            beginBackgroundTransitionTask(reason: "skip-unplayable")
            advancingAfterFailure = true
            advanceToNext(userInitiated: false)
        } else {
            RunLog.error(.playback, "连续 \(consecutiveFailures) 首歌曲无法播放，已自动暂停")
            isPlaying = false
            endBackgroundTransitionGuard()
            NowPlayingManager.shared.updateElapsed(progress, rate: 0)
        }
        #else
        if consecutiveFailures < 5 {
            advancingAfterFailure = true
            advanceToNext(userInitiated: false)
        } else {
            isPlaying = false
        }
        #endif
    }

    private func loadResolvedURL(
        _ track: Track,
        url: URL,
        durationMS: Int?,
        generation: Int,
        resumeAt: TimeInterval = 0
    ) async -> ResolvedURLLoadResult {
        // Skip a CDN host that just failed to connect (see NeteaseCDNHost).
        let remote = url.isFileURL ? url : NeteaseCDNHost.preferred(for: url)

        return await installResolvedAsset(
            AVURLAsset(url: remote), for: track, generation: generation,
            durationMS: durationMS, remoteURL: remote.isFileURL ? nil : remote, resumeAt: resumeAt
        )
    }

    /// The sources were asked and their best is no better than a local copy
    /// of the song: the copy plays instead, a download first. A cached copy is
    /// kept as the best there is for the goal.
    private func playBetterLocalCopy(_ track: Track, than served: String?, generation: Int,
                                     resumeAt: TimeInterval) async -> Bool {
        let candidateIDs = DownloadManager.shared.matchingOfflineTrackIDs(for: track)
        for candidateID in candidateIDs {
            if let copy = try? await OfflineStore.shared.playableCopies(accountScope: DownloadManager.scope, trackID: candidateID).first,
               AudioCache.rank(copy.descriptor.identity.quality) >= AudioCache.rank(served),
               let lease = try? await OfflineStore.shared.acquire(id: copy.descriptor.identity.id) {
                guard generation == resolveGeneration else {
                    try? await OfflineStore.shared.release(lease)
                    return true
                }
                PlaybackDiagnostics.note("download \(candidateID) \(copy.descriptor.identity.quality) beats \(served ?? "?")")
                await playOfflineFile(lease, for: track, generation: generation, resumeAt: resumeAt)
                return true
            }
        }
        guard generation == resolveGeneration, SettingsManager.shared.enableAudioCache,
              let cached = try? await AudioCache.shared.storedEntry(for: track),
              AudioCache.rank(cached.metadata.servedQuality) >= AudioCache.rank(served),
              generation == resolveGeneration else { return false }
        PlaybackDiagnostics.note("cache \(track.id) \(cached.metadata.servedQuality ?? "?") beats \(served ?? "?")")
        if let goal = streamOrigin.bestFor { try? await AudioCache.shared.confirmBest(cached, for: goal) }
        return await loadFallbackCache(for: track, generation: generation, resumeAt: resumeAt)
    }

    private func loadFallbackCache(
        for track: Track,
        generation: Int,
        resumeAt: TimeInterval = 0
    ) async -> Bool {
        do {
            guard let cached = try await AudioCache.shared.fallbackEntry(for: track) else { return false }
            guard generation == resolveGeneration else { return true }
            let lease = await AudioCache.shared.retain(cached)
            guard generation == resolveGeneration else {
                releaseAudioCacheLease(lease)
                return true
            }
            servedQuality = AudioQualityCheck.localLevel(url: cached.fileURL, reported: cached.metadata.servedQuality)
            servedQishuiQualityOption = nil
            if case .external(let source) = cached.metadata.source {
                externalSource = source
                externalQualityTitle = cachedQualityTitle(cached, track: track)
            }
            _ = await installResolvedAsset(
                AVURLAsset(url: cached.fileURL),
                for: track,
                generation: generation,
                durationMS: nil,
                cacheLease: lease,
                resumeAt: resumeAt
            )
            return true
        } catch {
            print("Audio cache fallback lookup failed: \(error)")
            return false
        }
    }

    /// The bitrate the source reported when the file was cached; only older
    /// entries without one fall back to measuring the file.
    private func cachedQualityTitle(_ cached: AudioCacheEntry, track: Track) -> String? {
        servedQuality.flatMap(AudioQuality.init(rawValue:)).map { quality in
            if let bitrate = cached.metadata.servedBitrate {
                return AudioQualityOption.unifiedTitle(quality: quality, bitrate: Double(bitrate))
            }
            return AudioQualityOption.unifiedLocal(url: cached.fileURL, quality: quality, duration: track.duration).title
        }
    }

    private func installResolvedAsset(
        _ asset: AVURLAsset,
        for track: Track,
        generation: Int,
        durationMS: Int?,
        remoteURL: URL? = nil,
        cacheLease: UUID? = nil,
        offlineLease: OfflinePlaybackLease? = nil,
        resumeAt: TimeInterval = 0
    ) async -> ResolvedURLLoadResult {
        guard generation == resolveGeneration else {
            if let cacheLease { releaseAudioCacheLease(cacheLease) }
            if let offlineLease { Task { try? await OfflineStore.shared.release(offlineLease) } }
            return .superseded
        }
        currentAudioURL = asset.url
        clearEngine()
        releaseCurrentPlaybackResources()
        audioCacheLease = cacheLease
        offlinePlaybackLease = offlineLease
        let installationID = engineInstallationID
        let sourceID = currentExternalSourceID
        if let remoteURL, SettingsManager.shared.enableAudioCache, !isTrial, !ContentDecryption.isEncrypted(remoteURL) {
            final class WriterBox: @unchecked Sendable { weak var writer: StreamingAudioCacheWriter? }
            let writerBox = WriterBox()
            let writer = await StreamingAudioCacheWriter.make(
                url: remoteURL, track: track,
                requestedQuality: SettingsManager.shared.alwaysHighestAudioQuality
                    ? (servedQuality ?? SettingsManager.shared.preferredPlaybackQuality.rawValue)
                    : SettingsManager.shared.preferredPlaybackQuality.rawValue,
                servedQuality: servedQuality,
                source: externalSource.map(AudioCacheSource.external) ?? .netease,
                servedBitrate: externalSource == nil ? nil : externalBitrate,
                origin: streamOrigin,
                onCompleted: { [weak self] in
                    guard let self, let w = writerBox.writer, self.streamCache === w,
                          self.currentTrack?.id == track.id else { return }
                    self.engine.httpDataSink = nil
                },
                onFailed: { [weak self] in
                    guard let self, let w = writerBox.writer, self.streamCache === w,
                          self.currentTrack?.id == track.id else { return }
                    self.engine.httpDataSink = nil
                })
            writerBox.writer = writer
            guard generation == resolveGeneration, installationID == engineInstallationID else {
                writer?.cancel()
                return .superseded
            }
            streamCache = writer
            engine.httpDataSink = writer.map { writer in { chunk in writer.receive(chunk) } }
            engine.cachedChunkReader = writer.map { writer in
                { offset, maxLength in writer.readCached(from: offset, maxLength: maxLength) }
            }
        }
        engine.sampleSink = AudioSpectrum.shared.makeStreamingSink()
        bindEngineCallbacks(track: track, generation: generation, installationID: installationID,
                            sourceID: sourceID, remoteURL: remoteURL, durationMS: durationMS)
        if let durationMS, durationMS > 0 {
            duration = TimeInterval(durationMS) / 1000
            NowPlayingManager.shared.updateMetadata(for: track, duration: duration)
        }
        let length = durationMS.map { TimeInterval($0) / 1000 } ?? duration
        let initialPosition = max(0, length > 0.1 ? min(resumeAt, length - 0.1) : resumeAt)
        zzTrace("install start=\(initialPosition) resumeAt=\(resumeAt) file=\(asset.url.isFileURL) ext=\(asset.url.pathExtension)")
        let extendedBuffer = !asset.url.isFileURL
            && ["lossless", "hires", "jyeffect", "sky", "jymaster"].contains(servedQuality ?? "")
        let loadStart = Date()
        PlaybackDiagnostics.note("load \(track.id) \(asset.url.isFileURL ? "file" : (asset.url.host ?? "?")) "
            + "source=\(sourceID?.rawValue ?? "official") quality=\(servedQuality ?? "?") at=\(Int(initialPosition))")
        let loaded = await engine.load(asset.url, identifier: track.id, startAt: initialPosition,
                                       autoplay: isPlaying, bufferDuration: extendedBuffer ? 16 : 8,
                                       startTimeout: asset.url.isFileURL ? nil : StreamAttempts.noDataTimeout)
        PlaybackDiagnostics.note("load \(track.id) \(loaded ? "playing" : "failed") in \(String(format: "%.1f", Date().timeIntervalSince(loadStart)))s"
            + (engine.error.map { " error=\(PlaybackFailure.describe($0))" } ?? ""))
        guard generation == resolveGeneration, installationID == engineInstallationID else { return .superseded }
        if loaded {
            #if os(iOS)
            // Playback is really starting: claim the session (launch only
            // configures the category) and re-assert the remote commands
            // so LiveContainer shows lock-screen controls.
            if isPlaying {
                ensureAudioSessionActiveForPlayback()
                NowPlayingManager.shared.reassertRemoteCommands()
            }
            endBackgroundTransitionGuard()
            #endif
            if initialPosition > 0 {
                streamCache?.fillLeadingMissingRangesIfNeeded()
            }
            itemBecameReady(generation: generation)
            if track.platformSong?.source == .qishui, asset.url.isFileURL,
               let option = AudioQualityOption.qishuiLocal(url: asset.url, level: servedQuality, duration: duration) {
                servedQishuiQualityOption = option
            }
            progress = livePlaybackTime
            updateLyricsCursor(at: progress)
            bumpLyricsSeekRevision()
            if isPlaying { scrobbleStartIfNeeded() }
            ChorusLocatorService.shared.onAudioReady(track: track, duration: duration, resumeAt: initialPosition, in: self)
            zzTrace("install loaded t=\(String(describing: engine.currentPlaybackTime)) progress=\(progress)")
        }
        return loaded ? .loaded : .failed
    }

    /// Routes the active deck's events to the song it plays. Called for every
    /// load and again when an AutoMix hand-over gives playback to the next
    /// song, so a late event from either can only reach its own song.
    private func bindEngineCallbacks(track: Track, generation: Int, installationID: UUID,
                                     sourceID: AudioSourceID?, remoteURL: URL?, durationMS: Int?) {
        engine.onStateChanged = { [weak self] in
            guard let self, generation == self.resolveGeneration, installationID == self.engineInstallationID else { return }
            if self.isPlaying, self.engine.state != .idle {
                PlaybackDiagnostics.note("engine \(self.engine.state) at=\(Int(self.livePlaybackTime)) app=\(Self.appStateName)")
            }
            self.isBuffering = self.engine.state == .loading
            self.handleStallEngineStateChange(self.engine.state, for: track)
            self.updateLyricsCursor(at: self.livePlaybackTime)
            NowPlayingManager.shared.updateElapsed(self.livePlaybackTime, rate: Double(self.engine.rate))
        }
        engine.onSeekCompleted = { [weak self] in
            guard let self, installationID == self.engineInstallationID else { return }
            self.finishSeek()
        }
        engine.onEnded = { [weak self] in
            guard let self, generation == self.resolveGeneration, installationID == self.engineInstallationID else { return }
            self.progress = self.engine.currentPlaybackTime ?? self.duration
            self.handleItemEnded()
        }
        engine.onFailure = { [weak self] error in
            guard let self else { return }
            // Decided now, while the load that owns this failure is still
            // waiting: by the time the task below runs, the opener has already
            // cleared its flag and is retrying, and the failure must not be
            // handled a second time.
            let ownedByLoader = self.isReplacingQualityStream || self.openingExternalGeneration == generation
            // Leave the delegate stack before replacing/discarding its player.
            Task { @MainActor in
                guard generation == self.resolveGeneration, installationID == self.engineInstallationID else { return }
                // A quality replacement owns its rollback. It must not trigger
                // the ordinary failure path that may advance to another song.
                guard !ownedByLoader else { return }
                if let sourceID {
                    self.handleExternalItemFailure(track: track, generation: generation, sourceID: sourceID, error: error)
                } else {
                    self.handleItemFailure(track: track, generation: generation, remoteURL: remoteURL,
                                           durationMS: durationMS, error: error)
                }
            }
        }
    }

    private func handleExternalItemFailure(
        track: Track,
        generation: Int,
        sourceID: AudioSourceID,
        error: Error
    ) {
        guard generation == resolveGeneration,
              currentTrack?.id == track.id,
              currentExternalSourceID == sourceID
        else { return }
        cancelStallRecovery()

        noteFailure(source: sourceID, reason: PlaybackFailure.describe(error))
        PlaybackDiagnostics.note("stream failed \(track.id) source=\(sourceID.rawValue) at=\(Int(progress)): \(PlaybackFailure.describe(error))")
        let resumeAt = progress > 1 ? progress : 0
        let pin = pinnedSource.flatMap { $0.trackID == track.id ? $0.pin : nil }
        currentExternalSourceID = nil
        externalSource = nil
        clearEngine()
        releaseCurrentPlaybackResources()
        AudioSpectrum.shared.beginPreparing()

        guard isPlaying else {
            return
        }
        Task {
            await attempts.streamFailed(sourceID, pin: pin, track: track, error: error)
            guard generation == resolveGeneration else { return }
            openAnotherSource(track, generation: generation, reason: nil, requiresActivePlayback: true, resumeAt: resumeAt)
        }
    }

    /// The stream that was playing is beyond saving: try every source not yet
    /// tried, or say why nothing plays.
    private func openAnotherSource(_ track: Track, generation: Int, reason: Error?,
                                   requiresActivePlayback: Bool, resumeAt: TimeInterval) {
        cancelStallRecovery()
        Task {
            if let reason, ConnectivityFailure.matches(reason),
               let lease = await acquireOfflineLease(for: track, generation: generation, anyQuality: true) {
                await playOfflineFile(lease, for: track, generation: generation, resumeAt: resumeAt)
                return
            }
            guard generation == resolveGeneration else { return }
            let official = PlaybackSourceResolver.Official(error: reason)
            guard let rest = await openResolvedSource(track, official: official, generation: generation,
                                                      requiresActivePlayback: requiresActivePlayback,
                                                      resumeAt: resumeAt) else { return }
            guard generation == resolveGeneration, rest.url == nil else { return }
            handleUnplayable(track)
        }
    }

    /// The song is playing for real: the failure streak is over.
    private func itemBecameReady(generation: Int) {
        guard generation == resolveGeneration else { return }
        consecutiveFailures = 0
        if engine.state == .playing && !isReplacingQualityStream && !isAutoSwitchingForStall {
            stallDetector.syncPlayingReady()
        }
    }

    /// A NetEase stream or a cached file failed. The song gets one reload,
    /// resuming where it stopped: on the CDN twin when the host could not be
    /// reached (the caching loader already swaps hosts itself, so this covers
    /// streams that bypass it), otherwise from a freshly resolved URL, since a
    /// signature may have expired, the network changed, or the local file
    /// was bad. With no network at all, or when the reload fails for lack of
    /// one, a downloaded copy takes over; any other second failure goes to the
    /// third-party sources, then skips.
    private func handleItemFailure(
        track: Track,
        generation: Int,
        remoteURL: URL?,
        durationMS: Int?,
        error: Error?
    ) {
        guard generation == resolveGeneration,
              currentTrack?.id == track.id,
              currentExternalSourceID == nil
        else { return }
        cancelStallRecovery()

        PlaybackDiagnostics.note("stream failed \(track.id) source=official at=\(Int(progress)): \(error.map(PlaybackFailure.describe) ?? "?")")
        clearEngine()
        releaseCurrentPlaybackResources()
        let connectivity = error.map(ConnectivityFailure.matches) ?? false

        guard itemRetryGeneration != generation else {
            if connectivity, usesOfflineQueue {
                handleConnectivityItemFailure(track: track, generation: generation)
                return
            }
            openAnotherSource(track, generation: generation, reason: error, requiresActivePlayback: false,
                              resumeAt: progress > 1 ? progress : 0)
            return
        }
        itemRetryGeneration = generation
        let twin = remoteURL.flatMap { url in
            error.flatMap { NeteaseCDNHost.failover(from: url, after: $0) }
        }
        // No network at all: the downloaded copy is the only way on.
        if twin == nil, connectivity, usesOfflineQueue {
            handleConnectivityItemFailure(track: track, generation: generation)
            return
        }
        AudioSpectrum.shared.beginPreparing()
        let resumeAt = progress > 1 ? progress : 0
        zzTrace("itemFailure resumeAt=\(resumeAt) error=\(String(describing: error))")
        Task {
            if let twin {
                _ = await loadResolvedURL(track, url: twin, durationMS: durationMS, generation: generation, resumeAt: resumeAt)
            } else {
                await resolveAndLoad(track, generation: generation, skipsLocalCopies: remoteURL == nil, resumeAt: resumeAt)
            }
        }
    }

    // MARK: - Stall Auto-Switch

    private struct StallRollbackSnapshot {
        let url: URL?
        let servedQuality: String?
        let servedQishuiQualityOption: AudioQualityOption?
        let reportingBitrate: Int?
        let duration: TimeInterval
        let isTrial: Bool
        let externalSource: String?
        let externalQualityTitle: String?
        let externalBitrate: Int?
        let currentExternalSourceID: AudioSourceID?
        let pinnedSource: PinnedPlaybackSource?
        let streamOrigin: AudioCacheOrigin
    }

    private var stallDetectionConfiguration: PlaybackStallConfiguration {
        PlaybackStallConfiguration(
            windowDuration: .seconds(30),
            triggerCount: SettingsManager.shared.stallAutoSwitchThreshold,
            gracePeriod: .milliseconds(2500),
            stableResetDuration: .seconds(15)
        )
    }

    private var isCurrentStreamEligibleForStallDetection: Bool {
        guard SettingsManager.shared.stallAutoSwitchEnabled else { return false }
        guard isPlaying, currentTrack != nil else { return false }
        guard !playsDownloadedCopy, !playsCachedCopy, currentAudioURL?.isFileURL != true else { return false }
        guard networkState.connected else { return false }
        guard !isSwitchingAudioQuality, !isReplacingQualityStream, !isAutoSwitchingForStall else { return false }
        guard pendingSeek == nil, !isScrubbing, !autoMixStatus.isActive else { return false }
        #if os(iOS)
        guard !isAudioSessionInterrupted else { return false }
        #endif
        return true
    }

    private func currentStallIdentity(
        for track: Track
    ) -> (source: PlaybackStallSourceID, quality: AudioQuality, bitrate: Int?, description: String) {
        let source: PlaybackStallSourceID
        let sourceName: String
        if currentExternalSourceID == .custom {
            let activePin = (pinnedSource?.trackID == track.id ? pinnedSource?.pin : nil)
                ?? CustomSourceResults.shared.lastChosen(AudioSourceQuery(track: track))
            if let pin = activePin {
                source = .custom(sourceID: pin.sourceID, platform: pin.platform)
                sourceName = "\(pin.sourceName) · \(CustomSourcePin.platformName(pin.platform))"
            } else {
                source = .platform(.custom)
                sourceName = AudioSourceID.custom.displayName
            }
        } else if let extID = currentExternalSourceID {
            source = .platform(extID)
            sourceName = extID.displayName
        } else {
            source = .official(track.provider)
            sourceName = track.provider.name
        }

        let quality: AudioQuality =
            servedQuality.flatMap(AudioQuality.init(rawValue:))
            ?? (pinnedSource?.trackID == track.id ? pinnedSource.map { CustomSourcePin.quality(token: $0.pin.token) } : nil)
            ?? {
                if case .quality(let level)? = audioQualityBadgeState { return AudioQuality(rawValue: level) }
                return nil
            }()
            ?? SettingsManager.shared.preferredPlaybackQuality

        let bitrate = externalBitrate ?? reportingBitrate.map { $0 * 1000 }
        return (source, quality, bitrate, "\(sourceName) · \(quality.displayName)")
    }

    private func handleStallEngineStateChange(_ state: AudioPlaybackState, for track: Track) {
        guard currentTrack?.id == track.id else { return }
        let evaluation = stallDetector.recordEngineState(
            state,
            configuration: stallDetectionConfiguration,
            isEligible: isCurrentStreamEligibleForStallDetection
        )
        if let cleared = evaluation.stableResetClearedCount {
            logStallStableReset(track: track, clearedCount: cleared)
        }
        switch evaluation.outcome {
        case .ignored:
            break
        case .counted(let count, let threshold):
            let pos = Int(livePlaybackTime)
            let current = currentStallIdentity(for: track)
            PlaybackDiagnostics.note("stall count=\(count)/\(threshold) at=\(pos)s track=\(track.id) source=\(current.source)@\(current.quality.rawValue)")
            RunLog.warning(.playback, "stall count=\(count)/\(threshold) at=\(pos)s（\(track.name) · \(current.description)）")
        case .triggered(let count, let threshold, let windowSeconds):
            let pos = Int(livePlaybackTime)
            let current = currentStallIdentity(for: track)
            PlaybackDiagnostics.note("stall count=\(count)/\(threshold) at=\(pos)s track=\(track.id) source=\(current.source)@\(current.quality.rawValue)")
            RunLog.warning(.playback, "stall count=\(count)/\(threshold) at=\(pos)s（\(track.name) · \(current.description)）")
            startStallAutoSwitch(for: track, count: count, threshold: threshold, windowSeconds: windowSeconds)
        }
    }

    private func pollStallStableResetIfNeeded() {
        guard SettingsManager.shared.stallAutoSwitchEnabled,
              let track = currentTrack,
              !playsDownloadedCopy, !playsCachedCopy, currentAudioURL?.isFileURL != true else { return }
        if let cleared = stallDetector.pollStableReset(
            isPlaying: isPlaying,
            engineState: engine.state,
            configuration: stallDetectionConfiguration
        ) {
            logStallStableReset(track: track, clearedCount: cleared)
        }
    }

    private func logStallStableReset(track: Track, clearedCount: Int) {
        let pos = Int(livePlaybackTime)
        RunLog.info(.playback, "stall stable reset track=\(track.id) cleared=\(clearedCount) after=15s at=\(pos)s")
        RunLog.info(.playback, "《\(track.name)》稳定播放 15 秒，已清空卡顿计数（清零 \(clearedCount) 次，at=\(pos)s）")
    }

    private func resetStallTrackingForNewTrack(initialState: AudioPlaybackState = .idle) {
        cancelStallRecovery(markExhausted: false)
        stallBlacklist.removeAll()
        stallProbedOptions = nil
        stallProbedCustomEntries = nil
        stallDetector.resetForNewTrack(initialState: initialState)
    }

    private func cancelStallRecovery(markExhausted: Bool = false) {
        let hadTask = stallRecoveryTask != nil
        let wasReplacingStream = isAutoSwitchingForStall && isReplacingQualityStream
        stallRecoveryTask?.cancel()
        stallRecoveryTask = nil
        activeStallRecoveryID = nil
        autoSwitchToken = nil
        if wasReplacingStream {
            resolveGeneration &+= 1
            clearEngine()
        }
        if hadTask || stallDetector.isRecovering {
            stallDetector.endRecovery(engineState: engine.state, exhausted: markExhausted)
        }
        #if os(iOS)
        if hadTask {
            endBackgroundTransitionGuard()
        }
        #endif
    }

    /// Cancels an in-flight automatic stall switch so a manual user switch always wins.
    private func preemptStallRecoveryForManualSwitch() async {
        guard let task = stallRecoveryTask else { return }
        let hadAutoSwitch = isAutoSwitchingForStall
        let wasReplacingStream = hadAutoSwitch && isReplacingQualityStream
        stallRecoveryTask = nil
        activeStallRecoveryID = nil
        autoSwitchToken = nil
        task.cancel()
        if hadAutoSwitch {
            resolveGeneration &+= 1
            if wasReplacingStream {
                clearEngine()
            }
        }
        await task.value
        stallDetector.endRecovery(engineState: engine.state, exhausted: false)
    }

    private func startStallAutoSwitch(for track: Track, count: Int, threshold: Int, windowSeconds: Int) {
        guard stallRecoveryTask == nil else { return }
        guard !isSwitchingAudioQuality, !isReplacingQualityStream,
              isPlaying, currentTrack?.id == track.id, networkState.connected else {
            stallDetector.endRecovery(engineState: engine.state)
            return
        }

        let recoveryID = UUID()
        activeStallRecoveryID = recoveryID
        var resumePosition = livePlaybackTime
        let strategy = SettingsManager.shared.stallAutoSwitchStrategy
        let preferSpatial = SettingsManager.shared.preferSpatialAudio
        let current = currentStallIdentity(for: track)

        let currentKey = PlaybackStallBlacklistKey(source: current.source, quality: current.quality)
        stallBlacklist.insert(currentKey)
        if currentExternalSourceID == .custom {
            let activePin = (pinnedSource?.trackID == track.id ? pinnedSource?.pin : nil)
                ?? CustomSourceResults.shared.lastChosen(AudioSourceQuery(track: track))
            if let pin = activePin {
                let tokenQuality = CustomSourcePin.quality(token: pin.token)
                stallBlacklist.insert(PlaybackStallBlacklistKey(source: current.source, quality: tokenQuality))
            }
        }

        let originalSnapshot = StallRollbackSnapshot(
            url: engine.sourceURL,
            servedQuality: servedQuality,
            servedQishuiQualityOption: servedQishuiQualityOption,
            reportingBitrate: reportingBitrate,
            duration: duration,
            isTrial: isTrial,
            externalSource: externalSource,
            externalQualityTitle: externalQualityTitle,
            externalBitrate: externalBitrate,
            currentExternalSourceID: currentExternalSourceID,
            pinnedSource: pinnedSource,
            streamOrigin: streamOrigin
        )

        PlaybackDiagnostics.note(
            "stall auto-switch trigger track=\(track.id) count=\(count)/\(threshold) window=\(windowSeconds)s "
            + "strategy=\(strategy.rawValue) from=\(currentKey) at=\(Int(resumePosition))s"
        )

        #if os(iOS)
        if UIApplication.shared.applicationState != .active,
           !isAudioSessionInterrupted,
           !Self.isIOSRouteUsingVoiceMicrophone() {
            beginBackgroundTransitionTask(reason: "stall-auto-switch", startSilentBridge: true)
            ensureAudioSessionActiveForPlayback()
            backgroundKeepAlive.update(needed: true)
        }
        #endif

        stallRecoveryTask = Task { @MainActor [weak self] in
            guard let self else { return }
            defer {
                if self.autoSwitchToken == recoveryID {
                    self.autoSwitchToken = nil
                }
                if self.activeStallRecoveryID == recoveryID {
                    self.stallRecoveryTask = nil
                    self.activeStallRecoveryID = nil
                    #if os(iOS)
                    self.endBackgroundTransitionGuard()
                    #endif
                }
            }

            #if os(iOS)
            guard !self.isAudioSessionInterrupted else {
                if self.activeStallRecoveryID == recoveryID {
                    self.stallDetector.endRecovery(engineState: self.engine.state)
                }
                return
            }
            #endif

            await self.ensureStallPlatformOptions(for: track, recoveryID: recoveryID)
            guard !Task.isCancelled, self.activeStallRecoveryID == recoveryID,
                  self.currentTrack?.id == track.id, self.isPlaying,
                  self.networkState.connected else {
                if self.activeStallRecoveryID == recoveryID {
                    self.stallDetector.endRecovery(engineState: self.engine.state)
                }
                return
            }

            var didProbeCustomSources = false
            var switched = false
            while !Task.isCancelled {
                guard SettingsManager.shared.stallAutoSwitchEnabled,
                      self.activeStallRecoveryID == recoveryID,
                      self.currentTrack?.id == track.id,
                      self.isPlaying,
                      self.networkState.connected else {
                    if self.activeStallRecoveryID == recoveryID {
                        self.stallDetector.endRecovery(engineState: self.engine.state)
                    }
                    return
                }

                var candidates = self.buildStallCandidates(
                    for: track,
                    currentSource: current.source,
                    currentQuality: current.quality
                )
                var next = PlaybackStallFallbackPlanner.selectNextCandidate(
                    currentSource: current.source,
                    currentQuality: current.quality,
                    currentBitrate: current.bitrate,
                    strategy: strategy,
                    preferSpatialAudio: preferSpatial,
                    candidates: candidates,
                    blacklist: self.stallBlacklist
                )

                // If race fast-play left `CustomSourceResults` incomplete and we have no
                // non-blacklisted other-source candidate yet, probe unprobed custom sources once.
                let hasOtherSourceCandidate = candidates.contains {
                    $0.source != current.source && !self.stallBlacklist.contains($0.blacklistKey)
                }
                let needsCustomProbe = !didProbeCustomSources
                    && SettingsManager.shared.playbackSourceMode.usesCustom
                    && CustomSourceStore.shared.hasEnabledSources
                    && ((strategy == .switchSourceFirst && !hasOtherSourceCandidate) || next == nil)
                if needsCustomProbe {
                    didProbeCustomSources = true
                    await self.probeCustomSourcesForStall(
                        for: track,
                        currentSource: current.source,
                        preferSpatial: preferSpatial,
                        recoveryID: recoveryID
                    )
                    guard !Task.isCancelled, self.activeStallRecoveryID == recoveryID,
                          self.currentTrack?.id == track.id, self.isPlaying,
                          self.networkState.connected else {
                        if self.activeStallRecoveryID == recoveryID {
                            self.stallDetector.endRecovery(engineState: self.engine.state)
                        }
                        return
                    }
                    candidates = self.buildStallCandidates(
                        for: track,
                        currentSource: current.source,
                        currentQuality: current.quality
                    )
                    next = PlaybackStallFallbackPlanner.selectNextCandidate(
                        currentSource: current.source,
                        currentQuality: current.quality,
                        currentBitrate: current.bitrate,
                        strategy: strategy,
                        preferSpatialAudio: preferSpatial,
                        candidates: candidates,
                        blacklist: self.stallBlacklist
                    )
                }

                guard let chosen = next else {
                    break
                }

                if self.engine.hasCurrentItem, let live = self.engine.currentPlaybackTime, live.isFinite, live >= 0 {
                    resumePosition = live
                }

                PlaybackDiagnostics.note(
                    "stall auto-switch target track=\(track.id) -> \(chosen.logDescription) at=\(Int(resumePosition))s"
                )

                self.autoSwitchToken = recoveryID
                let ok = await self.performSourceSwitch(
                    to: chosen.choice,
                    remembersPreference: false,
                    feedback: .silent,
                    rollbackOnFailure: false,
                    resumePositionOverride: resumePosition
                )
                if self.autoSwitchToken == recoveryID {
                    self.autoSwitchToken = nil
                }

                guard !Task.isCancelled, self.activeStallRecoveryID == recoveryID,
                      self.currentTrack?.id == track.id else {
                    return
                }

                if ok {
                    switched = true
                    self.stallDetector.noteAutoSwitchCompleted(
                        engineState: self.engine.state,
                        gracePeriod: self.stallDetectionConfiguration.gracePeriod
                    )
                    PlaybackDiagnostics.note(
                        "stall auto-switch done track=\(track.id) -> \(chosen.logDescription) at=\(Int(resumePosition))s"
                    )
                    RunLog.warning(.playback, "连续卡顿自动换源：《\(track.name)》已切换至 \(chosen.displayName)（at=\(Int(resumePosition))s）")
                    ToastCenter.shared.show(String(localized: "检测到连续卡顿，已切换至 \(chosen.displayName)"))
                    return
                }

                self.stallBlacklist.insert(chosen.blacklistKey)
                if case .custom(let failedPin) = chosen.choice {
                    let tokenQuality = CustomSourcePin.quality(token: failedPin.token)
                    self.stallBlacklist.insert(PlaybackStallBlacklistKey(source: chosen.source, quality: tokenQuality))
                    if self.engine.error != nil {
                        CustomSourceResults.shared.markUnplayable(AudioSourceQuery(track: track), failedPin, wholePlatform: false)
                    }
                }
                PlaybackDiagnostics.note(
                    "stall auto-switch candidate failed track=\(track.id) candidate=\(chosen.logDescription) -> trying next"
                )
            }

            guard !switched, !Task.isCancelled, self.activeStallRecoveryID == recoveryID,
                  self.currentTrack?.id == track.id else { return }

            // If an attempted switch tore down the engine, restore the previous stream before stopping.
            if self.isPlaying,
               let prevURL = originalSnapshot.url,
               self.engine.sourceURL != prevURL || !self.engine.isReady {
                await self.restoreStallSnapshot(originalSnapshot, for: track, resumeAt: resumePosition, recoveryID: recoveryID)
                guard !Task.isCancelled, self.activeStallRecoveryID == recoveryID,
                      self.currentTrack?.id == track.id else { return }
            }

            let summary = self.stallBlacklist.map(\.description).sorted().joined(separator: ", ")
            PlaybackDiagnostics.note(
                "stall auto-switch exhausted track=\(track.id) strategy=\(strategy.rawValue) "
                + "blacklist=[\(summary)] at=\(Int(resumePosition))s -> stop switching"
            )
            RunLog.warning(.playback, "《\(track.name)》卡顿自动换源候选已耗尽（已排除 \(self.stallBlacklist.count) 项），停止自动切换")
            self.stallDetector.endRecovery(engineState: self.engine.state, exhausted: true)
        }
    }

    private func ensureStallPlatformOptions(for track: Track, recoveryID: UUID) async {
        guard SettingsManager.shared.playbackSourceMode.usesOfficial else { return }
        let existing = stallProbedOptions?.trackID == track.id ? stallProbedOptions : nil
        let needOfficial = existing?.officialSucceeded != true

        let otherPlatformIDs = AggregateMode.shared.browsingProviders
            .filter { $0 != track.provider }
            .compactMap(AudioSourceID.init(platform:))
        let query = AudioSourceQuery(track: track)
        var filteredOtherIDs: [AudioSourceID] = []
        for id in otherPlatformIDs where existing?.probedPlatformIDs.contains(id) != true {
            if await AudioSourceFailureMemory.shared.reason(id, query) == nil {
                filteredOtherIDs.append(id)
            }
        }
        guard needOfficial || !filteredOtherIDs.isEmpty else { return }
        guard !Task.isCancelled, activeStallRecoveryID == recoveryID, currentTrack?.id == track.id else { return }

        let trackID = track.id
        enum ProbeEntry: @unchecked Sendable {
            case official([AudioQualityOption], Bool)
            case platform(AudioSourceID, [AudioQualityOption])
        }

        let probed = await withTaskGroup(of: ProbeEntry.self) { group -> ([AudioQualityOption], Bool, [AudioSourceID: [AudioQualityOption]]) in
            if needOfficial {
                group.addTask {
                    do {
                        let options = try await AudioSourceResolver.withTimeout(6) {
                            try await MusicLibrary.songAudioQualityOptions(id: trackID)
                        }
                        return .official(options, true)
                    } catch {
                        return .official([], false)
                    }
                }
            }
            for id in filteredOtherIDs {
                group.addTask {
                    let options = (try? await AudioSourceResolver.qualityOptions(for: track, source: id)) ?? []
                    return .platform(id, options)
                }
            }
            var officialOptions = existing?.official ?? []
            var officialOK = existing?.officialSucceeded ?? false
            var platformOptions = existing?.platforms ?? [:]
            for await item in group {
                switch item {
                case .official(let opts, let ok):
                    if ok {
                        officialOptions = opts
                        officialOK = true
                    }
                case .platform(let id, let opts):
                    if !opts.isEmpty {
                        platformOptions[id] = opts
                    }
                }
            }
            return (officialOptions, officialOK, platformOptions)
        }

        guard !Task.isCancelled, activeStallRecoveryID == recoveryID, currentTrack?.id == track.id else { return }
        var probedIDs = existing?.probedPlatformIDs ?? []
        for (id, opts) in probed.2 where !opts.isEmpty {
            probedIDs.insert(id)
        }
        stallProbedOptions = (
            trackID: track.id,
            official: probed.0,
            officialSucceeded: probed.1,
            platforms: probed.2,
            probedPlatformIDs: probedIDs
        )
    }

    /// Probes unprobed enabled custom sources when race fast-play returned before
    /// other scripts answered, recording every result into `CustomSourceResults.shared`.
    private func probeCustomSourcesForStall(
        for track: Track,
        currentSource: PlaybackStallSourceID,
        preferSpatial: Bool,
        recoveryID: UUID
    ) async {
        let query = AudioSourceQuery(track: track)
        let targetQuality = SettingsManager.shared.preferredPlaybackQuality
        let entries = await CustomAudioSource.entries(
            query,
            quality: targetQuality,
            spatial: preferSpatial,
            store: .shared
        )
        guard !Task.isCancelled, activeStallRecoveryID == recoveryID, currentTrack?.id == track.id else { return }

        var alreadyProbed = stallProbedCustomEntries?.trackID == track.id ? stallProbedCustomEntries!.keys : Set<String>()
        let toProbe = entries.filter { entry in
            let entryKey = "\(entry.scriptID)|\(entry.platform)"
            guard !alreadyProbed.contains(entryKey) else { return false }
            let sourceID = PlaybackStallSourceID.custom(sourceID: entry.scriptID, platform: entry.platform)
            return sourceID != currentSource
        }.prefix(6)

        guard !toProbe.isEmpty else { return }
        for entry in toProbe {
            alreadyProbed.insert("\(entry.scriptID)|\(entry.platform)")
        }
        stallProbedCustomEntries = (trackID: track.id, keys: alreadyProbed)

        PlaybackDiagnostics.note("stall auto-switch probing \(toProbe.count) unprobed custom sources for track=\(track.id)")

        await withTaskGroup(of: Void.self) { group in
            for entry in toProbe {
                group.addTask {
                    try? await AudioSourceResolver.withTimeout(6) {
                        let (runtime, capabilities) = try await CustomSourceStore.shared.runtime(for: entry.scriptID)
                        guard let declared = capabilities[entry.platform], !declared.isEmpty else { return }
                        guard let info = try await CustomAudioSource.musicInfo(platform: entry.platform, query: query) else { return }
                        let tokens = CustomAudioSource.tokens(for: targetQuality, declared: declared, spatial: preferSpatial)
                        var askedCount = 0
                        for token in tokens {
                            try Task.checkCancellation()
                            let pin = CustomSourcePin(
                                sourceID: entry.scriptID,
                                sourceName: entry.script,
                                platform: entry.platform,
                                token: token
                            )
                            let (skip, existing) = await MainActor.run {
                                (CustomSourceResults.shared.hasFailedPlaying(query, pin)
                                    || CustomSourceStats.shared.neverServes(entry.scriptID, platform: entry.platform, token: token),
                                 CustomSourceResults.shared.outcome(query, pin))
                            }
                            if skip { continue }
                            if let existing {
                                if case .found(let found) = existing, found.reached { return }
                                continue
                            }
                            guard askedCount < 2 else { return }
                            askedCount += 1
                            if let found = try? await CustomAudioSource.ask(pin, info: info, runtime: runtime, query: query),
                               found.reached {
                                return
                            }
                        }
                    }
                }
            }
        }
    }

    private func buildStallCandidates(
        for track: Track,
        currentSource: PlaybackStallSourceID,
        currentQuality: AudioQuality
    ) -> [PlaybackStallCandidate] {
        let mode = SettingsManager.shared.playbackSourceMode
        let query = AudioSourceQuery(track: track)
        var candidates: [PlaybackStallCandidate] = []

        if mode.usesOfficial, let probed = stallProbedOptions, probed.trackID == track.id {
            for option in probed.official where option.isPlayable {
                let quality = option.effectiveQuality
                candidates.append(PlaybackStallCandidate(
                    source: .official(track.provider),
                    quality: quality,
                    choice: .official(option.quality),
                    displayName: "\(track.provider.name) · \(quality.displayName)",
                    estimatedBitrate: option.bitrate.map { Int($0) }
                ))
            }
            for (sourceID, options) in probed.platforms {
                for option in options where option.isPlayable {
                    let quality = option.effectiveQuality
                    candidates.append(PlaybackStallCandidate(
                        source: .platform(sourceID),
                        quality: quality,
                        choice: .platform(sourceID, option.quality),
                        displayName: "\(sourceID.displayName) · \(quality.displayName)",
                        estimatedBitrate: option.bitrate.map { Int($0) }
                    ))
                }
            }
        }

        if mode.usesCustom, CustomSourceStore.shared.hasEnabledSources {
            let enabledSources = CustomSourceStore.shared.enabledSources
            let enabledNames = Dictionary(uniqueKeysWithValues: enabledSources.map { ($0.id, $0.name) })
            let cached = CustomSourceResults.shared.freshFoundCandidates(for: query, enabledSourceNames: enabledNames)
            var coveredCustomKeys: Set<PlaybackStallBlacklistKey> = []

            for (pin, found) in cached {
                let source = PlaybackStallSourceID.custom(sourceID: pin.sourceID, platform: pin.platform)
                let quality = found.stream.quality ?? CustomSourcePin.quality(token: pin.token)
                let candidate = PlaybackStallCandidate(
                    source: source,
                    quality: quality,
                    choice: .custom(pin),
                    displayName: "\(pin.sourceName) · \(CustomSourcePin.platformName(pin.platform)) · \(quality.displayName)",
                    estimatedBitrate: found.stream.bitrate,
                    isEncryptedSlow: ContentDecryption.requiresWholeFileDecryption(found.stream.url),
                    probeElapsed: found.elapsed
                )
                coveredCustomKeys.insert(candidate.blacklistKey)
                candidates.append(candidate)
            }

            // Also include declared lower tiers on the currently playing custom source so
            // downgrade strategy can step down even when lower tiers have not yet been probed.
            if case .custom(let currentScriptID, let currentPlatform) = currentSource,
               let script = enabledSources.first(where: { $0.id == currentScriptID }) {
                let declared = script.capabilities?[currentPlatform] ?? CustomAudioSource.basicTokens
                for token in LXQualityToken.effective(declared) {
                    let tier = CustomSourcePin.quality(token: token)
                    guard DownloadSourceSearch.rank(tier) < DownloadSourceSearch.rank(currentQuality) else { continue }
                    let key = PlaybackStallBlacklistKey(source: currentSource, quality: tier)
                    guard !coveredCustomKeys.contains(key) else { continue }
                    let pin = CustomSourcePin(
                        sourceID: script.id,
                        sourceName: script.name,
                        platform: currentPlatform,
                        token: token
                    )
                    guard !CustomSourceResults.shared.hasFailedPlaying(query, pin),
                          !CustomSourceStats.shared.neverServes(script.id, platform: currentPlatform, token: token) else {
                        continue
                    }
                    if case .failed? = CustomSourceResults.shared.outcome(query, pin) { continue }
                    candidates.append(PlaybackStallCandidate(
                        source: currentSource,
                        quality: tier,
                        choice: .custom(pin),
                        displayName: "\(script.name) · \(CustomSourcePin.platformName(currentPlatform)) · \(tier.displayName)"
                    ))
                }
            }
        }

        return candidates
    }

    private func restoreStallSnapshot(
        _ snapshot: StallRollbackSnapshot,
        for track: Track,
        resumeAt position: TimeInterval,
        recoveryID: UUID
    ) async {
        guard let url = snapshot.url,
              activeStallRecoveryID == recoveryID,
              currentTrack?.id == track.id else { return }
        servedQuality = snapshot.servedQuality
        servedQishuiQualityOption = snapshot.servedQishuiQualityOption
        reportingBitrate = snapshot.reportingBitrate
        duration = snapshot.duration
        NowPlayingManager.shared.updateMetadata(for: track, duration: duration)
        isTrial = snapshot.isTrial
        externalSource = snapshot.externalSource
        externalQualityTitle = snapshot.externalQualityTitle
        externalBitrate = snapshot.externalBitrate
        currentExternalSourceID = snapshot.currentExternalSourceID
        pinnedSource = snapshot.pinnedSource
        streamOrigin = snapshot.streamOrigin
        isReplacingQualityStream = true
        autoSwitchToken = recoveryID
        defer {
            isReplacingQualityStream = false
            if autoSwitchToken == recoveryID {
                autoSwitchToken = nil
            }
        }
        let restored = await installResolvedAsset(
            AVURLAsset(url: url),
            for: track,
            generation: resolveGeneration,
            durationMS: nil,
            remoteURL: url.isFileURL ? nil : url,
            resumeAt: position
        )
        if case .loaded = restored, activeStallRecoveryID == recoveryID, currentTrack?.id == track.id {
            scheduleLyricsResync()
        }
    }

    private func releaseAudioCacheLease(_ leaseID: UUID) {
        Task {
            do {
                try await AudioCache.shared.release(leaseID)
            } catch {
                print("Audio cache could not release its playback lease: \(error)")
            }
        }
    }

    private func releaseCurrentPlaybackResources() {
        let cacheLease = audioCacheLease
        audioCacheLease = nil
        streamCache?.cancel()
        streamCache = nil
        if let cacheLease {
            releaseAudioCacheLease(cacheLease)
        }
        releaseOfflineLease()
    }

    private func displayLyrics(_ response: LyricResponse, for track: Track? = nil) {
        lyrics = LyricsParser.parse(response, track: track ?? currentTrack)
    }

    func selectLyricsSource(_ source: LyricsSource) async {
        guard let track = currentTrack else { return }
        lyricsLoad?.task.cancel()
        lyricsLoad = nil
        source.save(for: track.id)
        await loadLyrics(for: track, generation: resolveGeneration, userInitiated: true)
        scheduleLyricsResync()
    }

    func loadCurrentLyricsIfNeeded() async {
        guard lyrics == nil, let track = currentTrack else { return }
        await loadLyrics(for: track, generation: resolveGeneration)
    }

    /// Exposes the active local file URL (cache or offline lease) for Karaoke & AI stem separation.
    func activeLocalAudioURL(for trackID: Int) -> URL? {
        guard currentTrack?.id == trackID else { return nil }
        if let local = currentAudioURL, local.isFileURL, FileManager.default.fileExists(atPath: local.path) {
            return local
        }
        if let offline = offlinePlaybackLease?.url, FileManager.default.fileExists(atPath: offline.path) {
            return offline
        }
        return nil
    }

    /// Exposes the active stream URL so Karaoke/AI separation can cache audio on demand.
    func activeRemoteAudioURL(for trackID: Int) -> URL? {
        guard currentTrack?.id == trackID, let url = currentAudioURL, !url.isFileURL else { return nil }
        return url
    }

    private func loadLyrics(for track: Track, generation: Int, userInitiated: Bool = false) async {
        guard generation == resolveGeneration, currentTrack?.id == track.id else { return }
        if !userInitiated,
           let localLRC = LocalAudioLibraryStore.shared.sidecarLyrics(for: track.id) {
            let response = LyricResponse(
                lrc: .init(lyric: localLRC),
                tlyric: nil, romalrc: nil, yrc: nil, ytlrc: nil, yromalrc: nil,
                lyricUser: nil, transUser: nil, nolyric: nil, uncollected: nil
            )
            let parsed = LyricsParser.parse(response, track: track)
            if !parsed.isEmpty {
                lyrics = parsed
                let source = LyricsSource.saved(for: track.id)
                lyricsSource = source
                resolvedLyricsSource = source
                updateLyricsCursor(at: livePlaybackTime)
                return
            }
        }
        if !userInitiated,
           let binding = AccompanimentCoordinator.shared.lyricsBinding(for: track.id),
           let boundLyrics = binding.parsedLyrics, !boundLyrics.isEmpty {
            lyrics = boundLyrics
            let source = LyricsSource.saved(for: track.id)
            lyricsSource = source
            resolvedLyricsSource = binding.resolvedSource ?? source
            updateLyricsCursor(at: livePlaybackTime)
            if binding.lyricsResolvedComplete {
                return
            }
        }
        if let pending = lyricsLoad, pending.trackID == track.id, pending.generation == generation {
            await pending.task.value
            return
        }
        lyricsLoad?.task.cancel()
        lyricsLoadFailed = false
        // Owned by the player, so closing the lyric view does not cancel a
        // useful request. Startup and presentation share this same task.
        let requestID = UUID()
        lyricsRequestID = requestID
        let source = LyricsSource.saved(for: track.id)
        if lyrics == nil { lyricsSource = source }
        lyricsSourceLoading = true
        let lookupTrack = (!userInitiated ? AccompanimentCoordinator.shared.lyricsBinding(for: track.id)?.originalTrack : nil) ?? track
        let task = Task { await fetchLyrics(for: lookupTrack, playingTrackID: track.id, generation: generation, source: source, requestID: requestID, userInitiated: userInitiated) }
        lyricsLoad = (track.id, generation, requestID, task)
        await task.value
        if lyricsLoad?.requestID == requestID {
            lyricsLoad = nil
        }
    }

    private func fetchLyrics(for track: Track, playingTrackID: Int? = nil, generation: Int, source: LyricsSource, requestID: UUID, userInitiated: Bool) async {
        defer { if lyricsRequestID == requestID { lyricsSourceLoading = false } }
        let expectedTrackID = playingTrackID ?? track.id
        let reqTag = String(requestID.uuidString.prefix(8))
        func isCurrent() -> Bool {
            lyricsRequestID == requestID && generation == resolveGeneration && currentTrack?.id == expectedTrackID
        }
        // Lyrics kept with a download or a cached copy show at once; offline
        // they are all there is, whichever source they came from. A source
        // the listener just picked is asked even when a copy is kept.
        let scope = DownloadManager.scope
        let offline = usesOfflineQueue
        let activeProviders = LyricsSource.activeProviders
        // Fold the custom lyrics order into the freshness signature so
        // reordering sources re-resolves kept lyrics instead of serving the
        // previous order's pick as fresh.
        let lyricsSettings = SettingsManager.shared
        let accountSignature = AggregateMode.shared.signedInSignature
            + (lyricsSettings.customLyricsSourceOrderEnabled
                ? "|lyricsOrder:\(lyricsSettings.lyricsSourceOrder.joined(separator: ","))|off:\(lyricsSettings.disabledLyricsSources.sorted().joined(separator: ","))"
                : "")
        var showedStored = false
        if offline || !userInitiated, let stored = await OfflineMetadataStore.shared.lyrics(trackID: track.id, scope: scope),
           offline || stored.requested == source.rawValue {
            guard !Task.isCancelled, isCurrent() else { return }
            showStoredLyrics(stored, source: source, track: track)
            showedStored = stored.response != nil
            let needsBackfill = !offline && !userInitiated && stored.needsCreditBackfill(for: track)
            if !needsBackfill, (offline || stored.isFresh(activeProviders: activeProviders, accountSignature: accountSignature)) {
                RunLog.info(.playback, "歌词命中本地缓存 req=\(reqTag) track=\(track.id) requested=\(source.rawValue) hasLyrics=\(showedStored)")
                return
            }
        }
        RunLog.info(.playback, "开始请求歌词 req=\(reqTag) track=\(track.id) requested=\(source.rawValue) user=\(userInitiated) accounts=\(accountSignature)")
        let checks = LyricsSourceChecks()
        do {
            guard !offline else { throw URLError(.notConnectedToInternet) }
            let selection = try await AlternativeLyricsAPI.resolve(track: track, source: source, onUpdate: { [weak self] interim in
                await MainActor.run {
                    guard let self, self.lyricsRequestID == requestID,
                          self.resolveGeneration == generation, self.currentTrack?.id == expectedTrackID else { return }
                    self.displayLyrics(interim.response, for: track)
                    self.lyricsSource = source
                    self.resolvedLyricsSource = interim.source
                    self.updateLyricsCursor(at: self.livePlaybackTime)
                }
            }, onChecked: { [weak self] checked, hasLyrics in
                await checks.record(checked, hasLyrics)
                await MainActor.run {
                    guard let self, self.lyricsRequestID == requestID,
                          self.resolveGeneration == generation, self.currentTrack?.id == expectedTrackID else { return }
                    if hasLyrics {
                        self.lyricsSourcesWithoutLyrics.remove(checked)
                    } else {
                        self.lyricsSourcesWithoutLyrics.insert(checked)
                    }
                }
            })
            guard !Task.isCancelled, isCurrent() else { return }
            displayLyrics(selection.response, for: track)
            lyricsSource = source
            resolvedLyricsSource = selection.source
            updateLyricsCursor(at: livePlaybackTime)
            if expectedTrackID != track.id, let parsed = lyrics, !parsed.isEmpty {
                AccompanimentCoordinator.shared.upgradeLyricsBinding(
                    forAccompanimentTrackID: expectedTrackID,
                    originalTrackID: track.id,
                    parsedLyrics: parsed,
                    resolvedSource: selection.source
                )
            }
            let kind = selection.response.pureMusic == true
                ? "instrumental"
                : ((selection.response.yrc?.lyric?.isEmpty == false) ? "verbatim" : "lrc")
            RunLog.info(.playback, "歌词命中 req=\(reqTag) track=\(track.id) requested=\(source.rawValue) resolved=\(selection.source.rawValue) kind=\(kind)")
            await keepLyrics(OfflineLyrics(requested: source, selection: selection, checks: await checks.values,
                                           activeProviders: LyricsSource.activeProviders,
                                           accountSignature: accountSignature,
                                           definitiveMiss: false), for: track)
        } catch {
            guard !Task.isCancelled, isCurrent() else { return }
            let checkedValues = await checks.values
            let isDefinitiveNoMatch = (error as? AlternativeLyricsAPI.Failure) == .noMatch && !checkedValues.isEmpty
            let shouldCacheMiss = isDefinitiveNoMatch && !showedStored && lyrics == nil
            if shouldCacheMiss {
                // Only cache "none found" when every queried provider definitively answered with no lyrics.
                await keepLyrics(OfflineLyrics(requested: source, selection: nil, checks: checkedValues,
                                               activeProviders: LyricsSource.activeProviders,
                                               accountSignature: accountSignature,
                                               definitiveMiss: true), for: track)
                guard isCurrent() else { return }
            }
            let errorLabel = (error as? AlternativeLyricsAPI.Failure).map { String(describing: $0) }
                ?? String(describing: type(of: error))
            RunLog.warning(
                .playback,
                "歌词未命中 req=\(reqTag) track=\(track.id) requested=\(source.rawValue) error=\(errorLabel) cachedMiss=\(shouldCacheMiss) checked=\(checkedValues.count)"
            )
            lyricsLoadFailed = lyrics == nil
            // Keep the displayed lyrics and their selection if a replacement fails.
            if lyrics != nil { lyricsSource.save(for: track.id) }
            // A refresh of kept lyrics fails quietly: they are still showing.
            guard !(showedStored && !userInitiated) else { return }
            if let message = source.failureToast(for: error, userInitiated: userInitiated, keptLyrics: !(lyrics?.isEmpty ?? true)) {
                ToastCenter.shared.show(message)
            }
        }
    }

    /// Shows lyrics kept on disk, as a finished load would.
    private func showStoredLyrics(_ stored: OfflineLyrics, source: LyricsSource, track: Track? = nil) {
        for (raw, hasLyrics) in stored.checks {
            guard let checked = LyricsSource(rawValue: raw) else { continue }
            if hasLyrics { lyricsSourcesWithoutLyrics.remove(checked) } else { lyricsSourcesWithoutLyrics.insert(checked) }
        }
        guard let response = stored.response else {
            lyricsLoadFailed = lyrics == nil
            return
        }
        displayLyrics(response, for: track)
        lyricsSource = LyricsSource(rawValue: stored.requested) ?? source
        resolvedLyricsSource = stored.source.flatMap(LyricsSource.init(rawValue:))
        lyricsLoadFailed = false
        updateLyricsCursor(at: livePlaybackTime)
    }

    /// Keeps a song's lyrics with its download or cached copy, and its record
    /// and artwork with them. Only for songs that can play offline.
    private func keepLyrics(_ lyrics: OfflineLyrics, for track: Track) async {
        guard SettingsManager.shared.enableAudioCache || DownloadManager.shared.isDownloaded(trackID: track.id) else { return }
        let scope = DownloadManager.scope
        try? await OfflineMetadataStore.shared.saveLyrics(lyrics, trackID: track.id, scope: scope)
        await QueuePrefetcher.keepPlaybackData(track: track)
    }

    // MARK: - AutoMix (MeloX)

    private let autoMixAnalyzer = AutoMixAudioAnalyzer()
    private var autoMix: AutoMixPlaybackCoordinator!
    /// The running hand-over, for the now-playing quality badge.
    let autoMixStatus = AutoMixTransitionStatus()
    private var lastAutoMixCheck = ContinuousClock.now
    private var autoMixSettingObservation: AnyCancellable?
    /// The outgoing song's leases and cache writer: its deck keeps reading
    /// the file (or the stream keeps arriving) until the fade has finished.
    private var outgoingResources: (cacheLease: UUID?, offlineLease: OfflinePlaybackLease?,
                                    streamCache: StreamingAudioCacheWriter?)?

    private func setUpAutoMix() {
        autoMix = AutoMixPlaybackCoordinator(
            engine: engine, analyzer: autoMixAnalyzer,
            resolve: { [weak self] track in
                guard let self else { throw CancellationError() }
                return try await self.resolveAutoMixSource(for: track)
            },
            discard: { [weak self] incoming in self?.discardAutoMixSource(incoming) })
        autoMix.onTransitionBegan = { [weak self] context, plan in
            guard let self, context.outgoingTrackID == self.currentTrack?.id else { return }
            PlaybackDiagnostics.note("automix begin \(context.outgoingTrackID)->\(context.incoming.id) "
                + "\(plan.kind.rawValue) at=\(Int(self.livePlaybackTime))")
            self.autoMixStatus.begin(incomingTitle: context.incoming.name)
        }
        autoMix.onTransitionProgress = { [weak self] progress in
            self?.autoMixStatus.update(progress: progress)
        }
        autoMix.onPlaybackHandoff = { [weak self] context in self?.adoptAutoMixTrack(context) }
        autoMix.onTransitionCompleted = { [weak self] context in
            guard let self else { return }
            PlaybackDiagnostics.note("automix done \(context.incoming.id)")
            self.autoMixStatus.end()
            self.releaseOutgoingResources()
        }
        // #58: re-plan the hand-over whenever the transition choice itself
        // changes — not just the master switches, but also AutoMix mode /
        // fixed duration picked from the Now Playing quick-switch menu.
        autoMixSettingObservation = Publishers.CombineLatest4(
            SettingsManager.shared.$automixEnabled.removeDuplicates(),
            SettingsManager.shared.$gaplessPlaybackEnabled.removeDuplicates(),
            AutoMixPreferences.shared.$mode.removeDuplicates(),
            AutoMixPreferences.shared.$fixedDuration.removeDuplicates()
        )
        .dropFirst()
        .sink { [weak self] automixOn, gaplessOn, _, _ in
            self?.cancelAutoMixPreparation()
            if automixOn || gaplessOn {
                self?.prepareAutoMixIfNeeded()
            }
        }
    }

    /// The song the player would move to on its own, when a hand-over into it
    /// is possible: not a trial, a repeated song, the offline queue, personal
    /// FM (fetched on demand) or the end of a Qishui feed.
    private func autoMixTarget() -> Track? {
        guard !isTrial, repeatMode != .one, !isFMMode, !usesOfflineQueue, pendingQishuiScene == nil,
              sleepTimer.state != .endOfCurrentTrack else { return nil }
        if let next = playNextList.first { return next }
        guard !activeQueue.isEmpty, currentIndex >= 0 else { return nil }
        let index = currentIndex + 1
        if index < activeQueue.count { return activeQueue[index] }
        return repeatMode == .all && source.qishuiFeed == nil ? activeQueue.first : nil
    }

    private func prepareAutoMixIfNeeded() {
        guard let track = currentTrack, let url = currentAudioURL else { return }
        let automixOn = SettingsManager.shared.automixEnabled
        // #58: gapless is its own switch now; both off means a plain
        // (non-gapless) track change, so no hand-over is prepared at all.
        let gaplessOn = SettingsManager.shared.gaplessPlaybackEnabled && !automixOn
        guard automixOn || gaplessOn else {
            cancelAutoMixPreparation()
            return
        }
        let enabled = !isSwitchingAudioQuality && stallRecoveryTask == nil && pendingSeek == nil
        let target = enabled ? autoMixTarget() : nil
        guard let target else {
            cancelAutoMixPreparation()
            return
        }
        autoMix.prepareIfNeeded(
            isEnabled: true,
            isPlaying: isPlaying && engine.state == .playing,
            repeatsCurrentSong: repeatMode == .one,
            outgoing: track,
            outgoingSource: PlaybackSource(url: url, format: url.pathExtension.isEmpty ? nil : url.pathExtension),
            outgoingSourceIsLocal: url.isFileURL,
            outgoingDuration: duration,
            outgoingProgress: livePlaybackTime,
            incoming: target,
            configuration: AutoMixPreferences.shared.configuration,
            gaplessOnly: gaplessOn)
    }

    /// Drops a preparation that has not started; a running hand-over goes on.
    private func cancelAutoMixPreparation() {
        guard !autoMixStatus.isActive else { return }
        autoMix?.cancelPreparation()
    }

    /// Stops AutoMix outright: a hard track change, a seek or a new load.
    private func cancelAutoMix() {
        autoMix?.cancel()
        autoMixStatus.end()
        releaseOutgoingResources()
    }

    private func releaseOutgoingResources() {
        guard let resources = outgoingResources else { return }
        outgoingResources = nil
        resources.streamCache?.cancel()
        if let lease = resources.cacheLease { releaseAudioCacheLease(lease) }
        if let lease = resources.offlineLease { Task { try? await OfflineStore.shared.release(lease) } }
    }

    /// The next song through the same chain as playback: a download, a
    /// cached copy good enough for the wanted tier, then the sources. A
    /// stream is mirrored into the song cache as an ordinary load is.
    private func resolveAutoMixSource(for track: Track) async throws -> AutoMixIncomingSource {
        let incoming = try await resolveAutoMixIncomingSource(for: track)
        incoming.spectrumChannel = AudioSpectrum.shared.makeDetachedChannel()
        return incoming
    }

    private func resolveAutoMixIncomingSource(for track: Track) async throws -> AutoMixIncomingSource {
        let settings = SettingsManager.shared
        let wanted = settings.preferredPlaybackQuality.rawValue
        let goal = QualityRace.Goal.current
        let filter = await downloadFilter(for: track, goal: goal)
        for candidateID in DownloadManager.shared.matchingOfflineTrackIDs(for: track) {
            if let lease = try? await OfflineStore.shared.acquire(
                accountScope: DownloadManager.scope, trackID: candidateID, preferredQuality: wanted,
                accepts: filter) {
                return AutoMixIncomingSource(
                    source: PlaybackSource(url: lease.url, format: lease.url.pathExtension),
                    isLocal: true,
                    servedQuality: AudioQualityCheck.localLevel(url: lease.url, reported: lease.descriptor.identity.quality),
                    durationMS: Int(lease.descriptor.duration * 1000),
                    offlineLease: lease)
            }
        }
        try Task.checkCancellation()
        if settings.enableAudioCache, let cached = await goodCachedCopy(of: track, goal: goal) {
            let lease = await AudioCache.shared.retain(cached)
            var name: String?
            if case .external(let source) = cached.metadata.source { name = source }
            return AutoMixIncomingSource(
                source: PlaybackSource(url: cached.fileURL, format: cached.fileURL.pathExtension),
                isLocal: true,
                servedQuality: AudioQualityCheck.localLevel(url: cached.fileURL, reported: cached.metadata.servedQuality),
                durationMS: nil,
                externalSourceName: name,
                externalQualityTitle: name == nil ? nil : cachedQualityTitle(cached, track: track),
                cacheLease: lease)
        }
        try Task.checkCancellation()
        let resolution = await PlaybackSourceResolver.resolve(track, purpose: .prefetch)
        try Task.checkCancellation()
        guard let url = resolution.url, !resolution.isTrial else { throw AutoMixPreparationError.itemFailed(nil) }
        let external = resolution.external
        let data = resolution.data
        let served = external?.quality?.rawValue ?? data?.resolvedAudioQuality?.rawValue ?? data?.level
        let remote = url.isFileURL ? url : NeteaseCDNHost.preferred(for: url)
        let quality = served.flatMap(AudioQuality.init(rawValue:))
        let incoming = AutoMixIncomingSource(
            source: PlaybackSource(
                url: remote, format: remote.pathExtension.isEmpty ? nil : remote.pathExtension,
                bufferDuration: !remote.isFileURL && [.lossless, .hires, .jyeffect, .sky, .jymaster].contains(quality)
                    ? 16 : 8),
            isLocal: remote.isFileURL,
            servedQuality: served,
            durationMS: external == nil ? data?.time : nil,
            externalSourceID: external?.id,
            externalSourceName: external?.displayName,
            externalQualityTitle: external?.title,
            externalBitrate: external?.bitrate)
        if !remote.isFileURL, settings.enableAudioCache, !ContentDecryption.isEncrypted(remote) {
            incoming.streamCache = await StreamingAudioCacheWriter.make(
                url: remote, track: track,
                requestedQuality: settings.alwaysHighestAudioQuality ? (served ?? wanted) : wanted,
                servedQuality: served,
                source: external.map { AudioCacheSource.external($0.displayName) } ?? .netease,
                servedBitrate: external?.bitrate,
                origin: AudioCacheOrigin(sourceID: external?.id, pin: external?.pin, bestFor: .current))
        }
        return incoming
    }

    /// Releases what an unused preparation held. Safe to call twice.
    private func discardAutoMixSource(_ incoming: AutoMixIncomingSource) {
        incoming.streamCache?.cancel()
        incoming.streamCache = nil
        incoming.spectrumChannel = nil
        if let lease = incoming.cacheLease { releaseAudioCacheLease(lease) }
        incoming.cacheLease = nil
        if let lease = incoming.offlineLease { Task { try? await OfflineStore.shared.release(lease) } }
        incoming.offlineLease = nil
    }

    /// Moves the queue onto `track` the way an automatic advance would,
    /// without loading anything. False when `track` is no longer next.
    private func advanceQueueForAutoMix(to track: Track) -> Bool {
        if let next = playNextList.first {
            guard next.id == track.id else { return false }
            playNextList.removeFirst()
            return true
        }
        guard !activeQueue.isEmpty, currentIndex >= 0 else { return false }
        let index = currentIndex + 1 < activeQueue.count ? currentIndex + 1 : (repeatMode == .all ? 0 : -1)
        guard index >= 0, activeQueue[index].id == track.id else { return false }
        currentIndex = index
        return true
    }

    /// The transition midpoint: the incoming deck now carries playback, and
    /// the player takes its song over — the same state `startPlaying` sets,
    /// without touching the engine.
    private func adoptAutoMixTrack(_ context: PreparedAutoMixContext) {
        let track = context.incoming
        let incoming = context.source
        guard context.outgoingTrackID == currentTrack?.id else { return }
        if !advanceQueueForAutoMix(to: track) {
            PlaybackDiagnostics.note("automix handoff \(track.id) is no longer next; adopting it anyway")
        }
        PlaybackDiagnostics.note("automix handoff \(context.outgoingTrackID)->\(track.id) "
            + "source=\(incoming.externalSourceID?.rawValue ?? "official") local=\(incoming.isLocal)")
        scrobbleIfNeeded(completed: !isManualGaplessPromote)

        releaseOutgoingResources()
        outgoingResources = (audioCacheLease, offlinePlaybackLease, streamCache)
        audioCacheLease = incoming.cacheLease
        offlinePlaybackLease = incoming.offlineLease
        streamCache = incoming.streamCache
        if let spectrumChannel = incoming.spectrumChannel {
            AudioSpectrum.shared.activate(spectrumChannel)
        }
        incoming.cacheLease = nil
        incoming.offlineLease = nil
        incoming.streamCache = nil
        incoming.spectrumChannel = nil

        trackResolution?.task.cancel()
        trackResolution = nil
        fmLoadID = nil
        qishuiFeedDrained = false
        PlatformCatalogStore.shared.restore(track)
        offlineScan?.cancel()
        offlineScan = nil
        offlineScanID = UUID()
        offlineIssue = nil
        currentWasAdvanced = true
        pendingAutoAdvance = false
        currentTrack = track
        playbackAccountID = AccountStore.shared.profile?.userId
        resolveGeneration += 1
        let generation = resolveGeneration
        engineInstallationID = UUID()
        pendingSeek = nil
        progress = engine.currentPlaybackTime ?? 0
        duration = incoming.durationMS.map { TimeInterval($0) / 1000 } ?? track.duration
        servedQishuiQualityOption = nil
        servedQuality = nil
        externalSource = incoming.externalSourceName
        externalQualityTitle = incoming.externalQualityTitle
        externalBitrate = incoming.externalBitrate
        servedQuality = incoming.servedQuality
        reportingBitrate = incoming.externalBitrate.map { $0 / 1000 }
        currentExternalSourceID = incoming.externalSourceID
        pinnedSource = nil
        attempts.reset()
        resetStallTrackingForNewTrack(initialState: engine.state)
        playbackFailure = nil
        itemRetryGeneration = nil
        isTrial = false
        lyrics = nil
        resolvedLyricsSource = nil
        lyricsSourcesWithoutLyrics = []
        lyricsLoadFailed = false
        for reporter in platformReporters { reporter.restart() }
        lyricsCursor.activeIndex = nil
        displayLyricsCursor.activeIndex = nil
        consecutiveFailures = 0
        currentAudioURL = incoming.source.url
        bindEngineCallbacks(track: track, generation: generation, installationID: engineInstallationID,
                            sourceID: incoming.externalSourceID,
                            remoteURL: incoming.source.url.isFileURL ? nil : incoming.source.url,
                            durationMS: incoming.durationMS)
        isBuffering = engine.state == .loading
        NowPlayingManager.shared.updateMetadata(for: track, duration: duration)
        NowPlayingManager.shared.updateElapsed(progress, rate: Double(engine.rate))
        updateLyricsCursor(at: progress)
        bumpLyricsSeekRevision()
        if isPlaying { scrobbleStartIfNeeded() }
        ChorusLocatorService.shared.onAudioReady(track: track, duration: duration, resumeAt: 0, in: self)
        persistState()
        Task { await loadLyrics(for: track, generation: generation) }
        scheduleUpdatePrefetch()
    }

    // MARK: - Offline playback

    /// The signed-in account a quality switch started under.
    private var offlineAccountScope: String? { AccountStore.shared.offlineScope }
    private var usesOfflineQueue: Bool { networkState.isKnown && !networkState.connected }

    private func nextCandidates() -> [PlaybackQueueCandidate] {
        PlaybackQueuePlan.next(queue: activeQueue, currentIndex: currentIndex, inserted: playNextList,
                               fm: fmUpcoming, isFM: isFMMode, repeatAll: repeatMode == .all && source.qishuiFeed == nil)
    }

    /// Everything the prefetch window depends on. `@Published` fires before
    /// the value lands, so the update itself waits for the next turn.
    private func observePrefetchInputs() {
        let player: [AnyPublisher<Void, Never>] = [
            $queue.map { _ in }.eraseToAnyPublisher(), $shuffledQueue.map { _ in }.eraseToAnyPublisher(),
            $shuffleEnabled.map { _ in }.eraseToAnyPublisher(), $playNextList.map { _ in }.eraseToAnyPublisher(),
            $currentIndex.map { _ in }.eraseToAnyPublisher(), $currentTrack.map { _ in }.eraseToAnyPublisher(),
            $fmUpcoming.map { _ in }.eraseToAnyPublisher(), $isFMMode.map { _ in }.eraseToAnyPublisher(),
            $repeatMode.map { _ in }.eraseToAnyPublisher(), $isPlaying.map { _ in }.eraseToAnyPublisher(),
            $isBuffering.map { _ in }.eraseToAnyPublisher(),
        ]
        let environment: [AnyPublisher<Void, Never>] = [
            DownloadManager.shared.$network.map { _ in }.eraseToAnyPublisher(),
            DownloadManager.shared.$jobs.map { _ in }.eraseToAnyPublisher(),
            SettingsManager.shared.$enableAudioCache.map { _ in }.eraseToAnyPublisher(),
            SettingsManager.shared.$audioQuality.map { _ in }.eraseToAnyPublisher(),
            SettingsManager.shared.$alwaysHighestAudioQuality.map { _ in }.eraseToAnyPublisher(),
            SettingsManager.shared.$wifiPrefetchCount.map { _ in }.eraseToAnyPublisher(),
            SettingsManager.shared.$cellularPrefetchCount.map { _ in }.eraseToAnyPublisher(),
            SettingsManager.shared.$lowPowerMode.map { _ in }.eraseToAnyPublisher(),
            NotificationCenter.default.publisher(for: .NSProcessInfoPowerStateDidChange).map { _ in }.eraseToAnyPublisher(),
        ]
        Publishers.MergeMany(player + environment)
            .sink { [weak self] _ in self?.scheduleUpdatePrefetch() }
            .store(in: &prefetchObservations)
    }

    private func scheduleUpdatePrefetch() {
        guard !prefetchUpdateScheduled else { return }
        prefetchUpdateScheduled = true
        Task { @MainActor [weak self] in
            guard let self else { return }
            self.prefetchUpdateScheduled = false
            self.updatePrefetch()
        }
    }

    /// Track IDs that automatic cache eviction must never delete: the currently
    /// playing song plus any songs currently being prefetched or in the active window.
    var protectedCacheTrackIDs: Set<Int> {
        var ids = queuePrefetcher.protectedTrackIDs
        if let currentID = currentTrack?.id {
            ids.insert(currentID)
        }
        return ids
    }

    /// Buffering holds the window rather than ending it: a seek or a song
    /// change buffers briefly, and ending the window there threw away the
    /// sources' answers (several scripts and platforms each) only to ask
    /// for the same songs again a moment later.
    private func updatePrefetch() {
        let prefetchCount = SettingsManager.shared.preferredPrefetchCount(expensiveNetwork: networkState.expensive)
        guard isPlaying, SettingsManager.shared.enableAudioCache,
              prefetchCount > 0,
              let current = currentTrack,
              QueuePrefetcher.permits(
                network: networkState,
                lowPower: ProcessInfo.processInfo.isLowPowerModeEnabled,
                allowsExpensive: networkState.expensive && SettingsManager.shared.cellularPrefetchCount > 0
              )
        else { cancelQishuiPrefetch(); queuePrefetcher.update(nil); return }
        if current.platformSong?.source == .qishui {
            queuePrefetcher.update(nil)
            cancelQishuiPrefetch()
            return
        }
        cancelQishuiPrefetch()
        guard !SettingsManager.shared.alwaysHighestAudioQuality else { queuePrefetcher.update(nil); return }
        let upcoming = PrefetchLimits(tracks: prefetchCount).window(nextCandidates().map(\.track))
        guard !upcoming.isEmpty else { queuePrefetcher.update(nil); return }
        let pending = Set(DownloadManager.shared.pendingJobs.map(\.track.id))
        queuePrefetcher.update(.init(currentTrackID: current.id, tracks: upcoming,
                                     quality: SettingsManager.shared.preferredPlaybackQuality.rawValue,
                                     pendingDownloadTrackIDs: pending,
                                     maxTracks: prefetchCount,
                                     allowsExpensiveNetwork: networkState.expensive && SettingsManager.shared.cellularPrefetchCount > 0),
                              held: isBuffering)
    }

    private func cancelQishuiPrefetch() {
        qishuiPrefetch?.task.cancel()
        qishuiPrefetch = nil
    }

    /// A downloaded copy of the track. Online it must match the chosen quality
    /// or better; offline, any quality will do.
    /// Which downloaded tiers are good enough for `goal`: one serving its
    /// tier, or one at least as good as the best the sources lately had
    /// (`BestOfferMemory`). Without a network every tier is.
    private func downloadFilter(for track: Track, goal: QualityRace.Goal) async -> (@Sendable (String) -> Bool)? {
        guard networkState.connected else { return nil }
        let floor = await BestOfferMemory.shared.floor(trackID: track.id, goal: goal)
        return { quality in
            goal.meetsTier(AudioQuality(rawValue: quality)) || floor.map { AudioCache.rank(quality) >= $0 } == true
        }
    }

    /// A downloaded copy of the song to play. With a `goal` and a network,
    /// only one good enough for it: one serving the goal's tier, or one at
    /// least as good as the best the sources lately had (`BestOfferMemory`).
    /// Otherwise any tier, the best first.
    private func acquireOfflineLease(for track: Track, generation: Int, reusing lease: OfflinePlaybackLease? = nil,
                                     goal: QualityRace.Goal? = nil,
                                     anyQuality: Bool = false) async -> OfflinePlaybackLease? {
        var lease = lease
        if lease == nil {
            var accepts: (@Sendable (String) -> Bool)?
            if !anyQuality, let goal { accepts = await downloadFilter(for: track, goal: goal) }
            let preferred = (goal?.wanted ?? SettingsManager.shared.preferredPlaybackQuality).rawValue
            for candidateID in DownloadManager.shared.matchingOfflineTrackIDs(for: track) {
                if let matched = try? await OfflineStore.shared.acquire(accountScope: DownloadManager.scope, trackID: candidateID,
                    preferredQuality: preferred, accepts: accepts) {
                    lease = matched
                    break
                }
            }
        }
        guard let lease else { return nil }
        guard generation == resolveGeneration else {
            try? await OfflineStore.shared.release(lease)
            return nil
        }
        return lease
    }

    private func playDeviceLocalFile(_ fileURL: URL, for track: Track, generation: Int,
                                     resumeAt: TimeInterval = 0) async {
        servedQishuiQualityOption = nil
        servedQuality = AudioQualityCheck.localLevel(url: fileURL, reported: nil)
        _ = await installResolvedAsset(AVURLAsset(url: fileURL), for: track, generation: generation,
                                       durationMS: track.durationMS, resumeAt: resumeAt)
    }

    private func playOfflineFile(_ lease: OfflinePlaybackLease, for track: Track, generation: Int,
                                 resumeAt: TimeInterval = 0) async {
        servedQishuiQualityOption = nil
        servedQuality = AudioQualityCheck.localLevel(url: lease.url, reported: lease.descriptor.identity.quality)
        externalSource = nil
        externalQualityTitle = nil
        externalBitrate = nil
        currentExternalSourceID = nil
        pinnedSource = nil
        _ = await installResolvedAsset(AVURLAsset(url: lease.url), for: track, generation: generation,
                                       durationMS: Int(lease.descriptor.duration * 1000),
                                       offlineLease: lease, resumeAt: resumeAt)
    }

    /// The stream died for lack of network. A download of the same song picks
    /// up where it stopped; otherwise the song is reported or skipped.
    private func handleConnectivityItemFailure(track: Track, generation: Int) {
        guard generation == resolveGeneration, currentTrack?.id == track.id else { return }
        let position = max(progress, livePlaybackTime)
        resolveGeneration += 1
        let recovery = resolveGeneration
        clearEngine()
        releaseCurrentPlaybackResources()
        Task {
            if let lease = await acquireOfflineLease(for: track, generation: recovery, anyQuality: true) {
                await playOfflineFile(lease, for: track, generation: recovery, resumeAt: position)
                return
            }
            guard recovery == resolveGeneration else { return }
            unavailableOffline(track, generation: recovery, autoAdvance: currentWasAdvanced && position < 0.5)
        }
    }

    private func releaseOfflineLease() {
        guard let lease = offlinePlaybackLease else { return }
        offlinePlaybackLease = nil
        Task { try? await OfflineStore.shared.release(lease) }
    }

    private func unavailableOffline(_ track: Track, generation: Int, autoAdvance: Bool? = nil) {
        guard generation == resolveGeneration else { return }
        if autoAdvance ?? currentWasAdvanced {
            advanceOffline(initialSkipped: 1, excludingFailedCurrent: true)
            return
        }
        clearEngine()
        releaseCurrentPlaybackResources()
        isPlaying = false
        isBuffering = false
        offlineIssue = .init(kind: .missingTrack, trackName: track.name)
        NowPlayingManager.shared.updateElapsed(progress, rate: 0)
    }

    func playNextAvailableOffline() {
        offlineIssue = nil
        advanceOffline()
    }

    /// Walks the upcoming list for the first song that is on this device.
    private func advanceOffline(initialSkipped: Int = 0, excludingFailedCurrent: Bool = false) {
        offlineScan?.cancel()
        let requestID = UUID()
        offlineScanID = requestID
        resolveGeneration += 1
        let generation = resolveGeneration
        var candidates = nextCandidates()
        if excludingFailedCurrent { candidates.removeAll { $0.origin == .queue(currentIndex) } }
        clearEngine()
        releaseCurrentPlaybackResources()
        isPlaying = false
        offlineScan = Task { [weak self] in
            guard let self, !Task.isCancelled, self.offlineScanID == requestID else { return }
            let selected = try? await OfflineQueueSelector.firstAvailable(candidates,
                quality: SettingsManager.shared.preferredPlaybackQuality.rawValue, store: .shared,
                isCached: { await self.isCachedForOffline($0) })
            guard !Task.isCancelled, self.offlineScanID == requestID, self.resolveGeneration == generation else {
                if let lease = selected?.lease { try? await OfflineStore.shared.release(lease) }
                return
            }
            self.offlineScan = nil
            guard let selected else {
                self.pendingAutoAdvance = false
                self.offlineIssue = .init(kind: .emptyQueue, trackName: nil)
                self.isBuffering = false
                NowPlayingManager.shared.updateElapsed(self.progress, rate: 0)
                return
            }
            // The queue may have been edited while the scan ran.
            guard self.stillHolds(selected.candidate) else {
                if let lease = selected.lease { try? await OfflineStore.shared.release(lease) }
                self.advanceOffline(initialSkipped: initialSkipped, excludingFailedCurrent: excludingFailedCurrent)
                return
            }
            switch selected.candidate.origin {
            case .inserted(let index): self.playNextList.removeSubrange(0...index)
            case .queue(let index):
                if !self.playNextList.isEmpty { self.playNextList.removeAll() }
                self.currentIndex = index
            case .fm(let index): self.fmUpcoming.removeSubrange(0...index)
            }
            let skipped = initialSkipped + selected.skipped
            self.pendingAutoAdvance = true
            self.startPlaying(selected.candidate.track, localLease: selected.lease)
            if skipped > 0 { ToastCenter.shared.show(String(localized: "已跳过 \(skipped) 首未下载歌曲")) }
        }
    }

    /// Whether the song cache can play the track without the network.
    private func isCachedForOffline(_ trackID: Int) async -> Bool {
        guard SettingsManager.shared.enableAudioCache else { return false }
        return (try? await AudioCache.shared.fallbackEntry(for: trackID)) != nil
    }

    private func stillHolds(_ candidate: PlaybackQueueCandidate) -> Bool {
        switch candidate.origin {
        case .inserted(let index): return playNextList.indices.contains(index) && playNextList[index].id == candidate.track.id
        case .queue(let index): return activeQueue.indices.contains(index) && activeQueue[index].id == candidate.track.id
        case .fm(let index): return fmUpcoming.indices.contains(index) && fmUpcoming[index].id == candidate.track.id
        }
    }

    // MARK: - Scrobble

    private func samplePlaybackReporting() {
        guard !isScrubbing, pendingSeek == nil else { return }
        samplePlaybackReporting(position: engine.currentPlaybackTime ?? progress,
            advancing: isPlaying && !isBuffering && engine.state == .playing)
    }


    private func samplePlaybackReporting(position: TimeInterval, advancing: Bool) {
        for reporter in platformReporters { reporter.sample(position: position, advancing: advancing) }
        cloudHistoryReporter.sample(position: position, advancing: advancing)
        localHistory.sample(position: position, advancing: advancing)
    }

    private func scrobbleStartIfNeeded() {
        guard let track = currentTrack else { return }
        localHistory.begin(track)
        if !isTrial { cloudHistoryReporter.begin(track) }
        let report = PlaybackReport(track: track, position: engine.currentPlaybackTime ?? progress,
                                    sourceID: source.sourceID > 0 ? source.sourceID : track.album.id,
                                    quality: servedQuality, bitrate: reportingBitrate)
        for reporter in platformReporters { reporter.begin(report) }
    }

    private func scrobbleIfNeeded(completed: Bool) {
        cloudHistoryReporter.finish()
        localHistory.finish()
        if source.qishuiFeed != nil { qishuiContinuation.record(currentTrack, position: progress) }
        let end = PlaybackEnd(position: engine.currentPlaybackTime ?? progress, progress: progress,
                              duration: duration, completed: completed)
        for reporter in platformReporters { reporter.finish(end) }
    }

    // MARK: - Shuffle helpers

    private func reshuffle(keeping first: Track) {
        var rest = queue
        if let index = rest.firstIndex(where: { $0.id == first.id }) { rest.remove(at: index) }
        rest.shuffle()
        shuffledQueue = [first] + rest
    }

    // MARK: - Persistence

    private static let recentContextsLimit = 6

    private func recordRecent(_ context: PlayContext) {
        recentContexts.removeAll { $0 == context }
        recentContexts.insert(context, at: 0)
        if recentContexts.count > Self.recentContextsLimit {
            recentContexts.removeLast(recentContexts.count - Self.recentContextsLimit)
        }
        let sample = currentTrack ?? queue.first
        let fallbackAlbumCover: String? = {
            guard context.kind == .album else { return nil }
            if let current = currentTrack, current.album.id == context.id, current.album.picUrl?.isEmpty == false {
                return current.album.picUrl
            }
            return queue.first(where: { $0.album.id == context.id && $0.album.picUrl?.isEmpty == false })?.album.picUrl
        }()
        RecentCollectionHistory.shared.record(
            context: context,
            coverURL: fallbackAlbumCover,
            provider: PlatformCatalogStore.shared.provider(ofID: context.id) ?? sample?.provider
        )
    }

    /// Reloads a place from the recents list and starts playing it again.
    func play(context: PlayContext) {
        // Personal FM is a stream, not a fixed list — restart it in place.
        guard context.kind != .fm else { return startFM() }
        Task {
            do {
                guard let resolved = try await resolve(context) else { return }
                play(tracks: resolved.tracks, source: resolved.source, context: context)
            } catch {
                ToastCenter.shared.show(error.localizedDescription)
            }
        }
    }

    func resolve(_ context: PlayContext) async throws -> (tracks: [Track], source: PlaySource)? {
        try await OfflineContextResolver.resolve(context, offline: usesOfflineQueue) { try await resolveOnline(context) }
    }

    private func resolveOnline(_ context: PlayContext) async throws -> (tracks: [Track], source: PlaySource)? {
        switch context.kind {
        case .fm:
            return nil
        case .album:
            return (try await MusicLibrary.album(id: context.id).songs, .album(context.id))
        case .artist:
            return (try await MusicLibrary.artist(id: context.id).hotSongs, .artist(context.id))
        case .daily:
            return (try await MusicLibrary.dailyRecommendSongs(), .daily)
        case .cloud:
            let songs = try await MusicLibrary.cloudSongs().data?.compactMap(\.simpleSong) ?? []
            return (songs, .cloud)
        case .recents:
            await LocalPlaybackHistory.shared.load()
            let local = LocalPlaybackHistory.shared.tracks
            if !local.isEmpty { return (local, .none) }
            if MusicProviderContext.shared.current == .qishui {
                return (try await MusicLibrary.recentSongs().map(\.song), .none)
            }
            guard let uid = AccountStore.shared.profile?.userId else { return nil }
            return (try await MusicLibrary.playRecords(uid: uid, week: false).map(\.song), .none)
        case .heartbeat:
            // Regenerated from a fresh seed, the same way the Home card does it.
            guard let liked = AccountStore.shared.likedSongsPlaylist,
                  let seed = AccountStore.shared.likedTrackIDs.randomElement() else { return nil }
            let tracks = try await MusicLibrary.intelligenceList(songID: seed, playlistID: liked.id)
            return (tracks, .playlist(liked.id))
        case .playlist:
            let response = try await MusicLibrary.playlistDetail(id: context.id)
            if response.playlist.qishuiFeed != nil {
                return (response.playlist.tracks, response.playlist.playSource)
            }
            var tracks = response.playlist.tracks
            // /v6/playlist/detail only carries the first page of tracks.
            let remaining = response.playlist.trackIds.map(\.id).dropFirst(tracks.count)
            for chunk in stride(from: 0, to: remaining.count, by: 500)
                .map({ Array(remaining.dropFirst($0).prefix(500)) }) {
                guard let more = try? await MusicLibrary.songDetails(ids: chunk) else { break }
                tracks += more.songs
            }
            return (tracks, .playlist(context.id))
        }
    }

    var playbackSession: PlaybackSession? {
        guard let currentTrack else { return nil }
        return PlaybackSession(accountID: playbackAccountID, queue: queue, orderedQueue: activeQueue,
                               currentIndex: currentIndex, currentTrack: currentTrack, playNext: playNextList,
                               source: source, repeatMode: repeatMode.rawValue, shuffled: shuffleEnabled,
                               automaticOrder: false, isFM: isFMMode, progress: progress,
                               playbackMode: playbackMode.rawValue,
                               activePlaylistTitle: activePlaylist?.title,
                               activePlaylistID: activePlaylist?.id)
    }

    func resume(_ session: PlaybackSession) throws {
        let accountID = AccountStore.shared.authenticatedAccountID
        try session.validateAccess(accountID: accountID)
        scrobbleIfNeeded(completed: false)
        pause()
        applyPlaybackSession(session)
        startPlaying(session.currentTrack, resumeAt: session.progress)
    }

    private func applyPlaybackSession(_ session: PlaybackSession) {
        // Older Mac builds could reorder the queue for AutoMix; keep that order as listed.
        queue = session.automaticOrder ? session.orderedQueue : session.queue
        shuffledQueue = session.shuffled ? session.orderedQueue : []
        shuffleEnabled = session.shuffled
        currentIndex = session.currentIndex
        currentTrack = session.currentTrack
        playbackAccountID = session.accountID
        playNextList = session.playNext
        qishuiContinuation.reset()
        qishuiFeedDrained = false
        source = PlatformCatalogStore.shared.restoredPlaySource(session.source)
        if let mode = RepeatMode(rawValue: session.repeatMode) { repeatMode = mode }
        isFMMode = session.isFM
        if let pm = PlaybackMode.fromPersisted(session.playbackMode) {
            playbackMode = pm
            repeatMode = pm.legacyRepeatMode
            shuffleEnabled = pm.usesShuffledOrder
            UserDefaults.standard.set(pm.rawValue, forKey: "player.playbackMode")
        } else {
            let migrated = PlaybackMode(migratingRepeat: repeatMode, shuffled: session.shuffled, isFM: session.isFM)
            playbackMode = migrated
        }
        if let title = session.activePlaylistTitle, !title.isEmpty, activePlaylist == nil {
            activePlaylist = ActivePlaylistDescriptor(
                id: session.activePlaylistID ?? "restored:\(title)",
                kind: playbackMode == .roaming ? .roaming : .other,
                title: title,
                trackCount: queue.count
            )
        }
        fmUpcoming = []
        progress = session.progress
        duration = session.currentTrack.duration
        for reporter in platformReporters { reporter.skipCurrent() }
    }

    func checkpointPlayback() { samplePlaybackReporting(); localHistory.checkpoint(); persistState() }

    func finishPlaybackReporting() async {
        pause()
        for reporter in platformReporters { reporter.flush(position: engine.currentPlaybackTime ?? progress) }
        for reporter in platformReporters { await reporter.waitForPendingSubmissions(timeout: 3) }
    }

    func suspendForAccountChange() {
        resetStallTrackingForNewTrack()
        cloudHistoryReporter.finish()
        localHistory.finish()
        resolveGeneration += 1
        trackResolution?.task.cancel()
        trackResolution = nil
        cancelQishuiPrefetch()
        for reporter in platformReporters { reporter.skipCurrent() }
        pause()
        clearEngine()
        releaseCurrentPlaybackResources()
    }

    func resetForMusicAccountChange() {
        suspendForAccountChange()
        qishuiContinuation.reset()
        qishuiFeedDrained = false
        queue = []; shuffledQueue = []; playNextList = []
        currentTrack = nil; currentIndex = -1
        recentContexts = []; source = .none; fmUpcoming = []
        progress = 0; duration = 0
        isPlaying = false; isBuffering = false; isFMMode = false
        showNowPlaying = false
        audioQualityBadgeState = nil
        lyricsLoad?.task.cancel(); lyricsLoad = nil
        lyricsRequestID = UUID(); lyrics = nil
        lyricsSourcesWithoutLyrics = []
        lyricsSourceLoading = false
        persistState()
        NowPlayingManager.shared.clear()
    }

    private func persistState() {
        lastPlaybackCheckpoint = .now
        let state = PlaybackState(session: playbackSession, recentContexts: recentContexts, audioQualityBadge: audioQualityBadgeState)
        PlaybackStateStorage.save(state, to: Self.stateFileURL)
    }

    private func restoreState() {
        guard let data = try? Data(contentsOf: Self.stateFileURL),
              let state = try? JSONDecoder().decode(PlaybackState.self, from: data)
        else { return }
        // Recents outlive the queue: restore them before bailing out on an
        // empty queue, or the next played track persists an empty list over
        // them and the Dock menu loses its history for good.
        recentContexts = Array((state.recentContexts ?? []).prefix(Self.recentContextsLimit))
        if let session = state.session {
            do {
                try session.validate()
                applyPlaybackSession(session)
                audioQualityBadgeState = state.audioQualityBadge
                NowPlayingManager.shared.updateMetadata(for: session.currentTrack, duration: duration)
                let savedQueue = session.queue
                Task { @MainActor in
                    await PlatformCatalogStore.shared.prepareCatalog()
                    savedQueue.forEach { PlatformCatalogStore.shared.restore($0) }
                    self.scheduleAutoPlayOnLaunchIfNeeded()
                }
            } catch { ToastCenter.shared.show(error.localizedDescription) }
            return
        }
        guard MusicProviderContext.shared.current == .netease, let legacy = state.legacy, !legacy.queue.isEmpty else { return }
        queue = legacy.queue
        shuffleEnabled = legacy.shuffle
        if shuffleEnabled {
            shuffledQueue = queue.shuffled()
        }
        if let id = legacy.currentID,
           let idx = activeQueue.firstIndex(where: { $0.id == id }) {
            currentIndex = idx
            currentTrack = activeQueue[idx]
            duration = activeQueue[idx].duration
            NowPlayingManager.shared.updateMetadata(for: activeQueue[idx], duration: duration)
            scheduleAutoPlayOnLaunchIfNeeded()
        }
    }

    /// Pure decision helper so launch auto-play policy can be unit-tested cleanly.
    nonisolated static func shouldAutoPlayOnLaunch(
        enhancedFeaturesEnabled: Bool,
        autoPlayOnLaunchEnabled: Bool,
        hasRestoredTrack: Bool,
        alreadyPlaying: Bool,
        isRunningTests: Bool,
        voiceMicOrInterrupted: Bool
    ) -> Bool {
        enhancedFeaturesEnabled
            && autoPlayOnLaunchEnabled
            && hasRestoredTrack
            && !alreadyPlaying
            && !isRunningTests
            && !voiceMicOrInterrupted
    }

    private func scheduleAutoPlayOnLaunchIfNeeded() {
        guard !hasTriggeredLaunchAutoPlay else { return }
        hasTriggeredLaunchAutoPlay = true
        scheduleAutomaticResume(returning: false)
    }

    /// Cold launch (`returning: false`) and, when the user picked the
    /// "every open" tier, returning from the background. Strictly yields to
    /// calls and WeChat/QQ voice (mic route / interruption / secondary-audio
    /// hint), re-checked after a short settle delay.
    func scheduleAutomaticResume(returning: Bool) {
        if returning && !HostFeature.resumeOnReturn.enabled() { return }
        guard let expectedTrack = currentTrack?.id, !isBuffering, !showsPlaybackLoading else { return }
        let runningTests = ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] != nil
        guard Self.shouldAutoPlayOnLaunch(
            enhancedFeaturesEnabled: SettingsManager.shared.enhancedFeaturesEnabled,
            autoPlayOnLaunchEnabled: SettingsManager.shared.autoPlayOnLaunchEnabled,
            hasRestoredTrack: currentTrack != nil,
            alreadyPlaying: isPlaying,
            isRunningTests: runningTests,
            voiceMicOrInterrupted: false
        ) else { return }

        launchAutoPlayTask?.cancel()
        launchAutoPlayTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(400))
            guard !Task.isCancelled, let self else { return }
            #if os(iOS)
            guard !returning || (HostFeature.resumeOnReturn.enabled() && UIApplication.shared.applicationState == .active) else { return }
            let session = AVAudioSession.sharedInstance()
            let blocked = self.isAudioSessionInterrupted
                || session.secondaryAudioShouldBeSilencedHint
                || Self.isIOSRouteUsingVoiceMicrophone()
            #else
            let blocked = false
            #endif
            guard Self.shouldAutoPlayOnLaunch(
                enhancedFeaturesEnabled: SettingsManager.shared.enhancedFeaturesEnabled,
                autoPlayOnLaunchEnabled: SettingsManager.shared.autoPlayOnLaunchEnabled,
                hasRestoredTrack: self.currentTrack?.id == expectedTrack,
                alreadyPlaying: self.isPlaying || self.showsPlaybackLoading || self.isBuffering,
                isRunningTests: runningTests,
                voiceMicOrInterrupted: blocked
            ) else { return }
            RunLog.info(.playback, "启动自动续播触发：\(self.currentTrack.map(PlaybackDiagnostics.name) ?? "") at=\(Int(self.progress))s")
            self.resumePlaybackReliably(reason: "launch-auto-play")
            // Single verification retry if the first auto-play attempt silently failed to start
            // (prevents CodaTweak v1.36's stuck-autoplay edge case).
            try? await Task.sleep(for: .seconds(4))
            guard !Task.isCancelled else { return }
            #if os(iOS)
            guard UIApplication.shared.applicationState == .active else { return }
            #endif
            guard SettingsManager.shared.enhancedFeaturesEnabled,
                  SettingsManager.shared.autoPlayOnLaunchEnabled,
                  self.currentTrack?.id == expectedTrack,
                  !self.isPlaying, !self.isBuffering else { return }
            RunLog.info(.playback, "启动自动续播校验重试：\(self.currentTrack.map(PlaybackDiagnostics.name) ?? "")")
            self.resumePlaybackReliably(reason: "launch-auto-play-retry")
        }
    }

    private static var stateFileURL: URL {
        let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Coda", isDirectory: true)
        try? FileManager.default.createDirectory(at: support, withIntermediateDirectories: true)
        return support.appendingPathComponent("player-state.json")
    }
}

import os
private let zzLog = Logger(subsystem: "wow.caicai.coda.zz", category: "seek")
func zzTrace(_ m: String) { zzLog.notice("ZZ \(m, privacy: .public)") }

#if os(iOS)
/// Holds the app awake in the background while playback is wanted but no
/// song is producing sound: between songs the engine is torn down while the
/// next source resolves and opens, and iOS suspends an app whose audio has
/// stopped for a few seconds — freezing the very requests that would bring
/// the sound back. A looping, muted, silent clip keeps the session playing
/// until real audio starts. It must start before the app is suspended, so the
/// player starts it the moment the gap opens.
@MainActor
final class BackgroundPlaybackKeepAlive {
    /// Long enough for every source to time out more than once; past this the
    /// stall watchdog has already recovered or stopped playback.
    private static let limit: Duration = .seconds(240)
    private var player: AVAudioPlayer?
    private var startedAt: ContinuousClock.Instant?

    var isActive: Bool { player?.isPlaying == true }

    func update(needed: Bool) {
        guard needed else { stop(); return }
        if let startedAt {
            if startedAt.duration(to: .now) > Self.limit { stop(keepsExpiry: true) }
            return
        }
        start()
    }

    private func start() {
        if player == nil {
            player = try? AVAudioPlayer(data: Self.silence)
            player?.numberOfLoops = -1
            player?.volume = 0
        }
        startedAt = .now
        if player?.play() == true {
            PlaybackDiagnostics.note("keep-alive on")
        } else {
            PlaybackDiagnostics.note("keep-alive failed to start")
        }
    }

    /// - Parameter keepsExpiry: an expired keep-alive stays off until the gap
    ///   closes, so it is not restarted on the next tick.
    private func stop(keepsExpiry: Bool = false) {
        if player?.isPlaying == true {
            player?.stop()
            PlaybackDiagnostics.note(keepsExpiry ? "keep-alive expired" : "keep-alive off")
        }
        if !keepsExpiry { startedAt = nil }
    }

    /// Half a second of 8 kHz, 16-bit mono silence as a WAV file.
    private static let silence: Data = {
        let sampleRate: UInt32 = 8000
        let samples = Data(count: Int(sampleRate / 2) * 2)
        var data = Data()
        func append<T: FixedWidthInteger>(_ value: T) { withUnsafeBytes(of: value.littleEndian) { data.append(contentsOf: $0) } }
        data.append(contentsOf: Array("RIFF".utf8)); append(UInt32(36 + samples.count))
        data.append(contentsOf: Array("WAVEfmt ".utf8)); append(UInt32(16)); append(UInt16(1)); append(UInt16(1))
        append(sampleRate); append(sampleRate * 2); append(UInt16(2)); append(UInt16(16))
        data.append(contentsOf: Array("data".utf8)); append(UInt32(samples.count))
        data.append(samples)
        return data
    }()
}
#endif
