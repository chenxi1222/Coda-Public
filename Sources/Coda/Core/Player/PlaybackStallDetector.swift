import Foundation

/// Thresholds and timing rules governing mid-playback stutter detection.
struct PlaybackStallConfiguration: Equatable, Sendable {
    /// Sliding window within which repeated mid-playback rebuffers accumulate.
    var windowDuration: Duration = .seconds(30)
    /// Number of valid `playing -> loading` transitions within `windowDuration`
    /// required to trigger an automatic source switch or quality downgrade.
    var triggerCount: Int = 3
    /// Grace window after seek, manual switch, or pause-resume during which
    /// transitional `.loading` events are ignored.
    var gracePeriod: Duration = .milliseconds(2500)
    /// Continuous `.playing` duration without rebuffering that clears accumulated
    /// stall counts for the current stream.
    var stableResetDuration: Duration = .seconds(15)

    var clampedTriggerCount: Int {
        min(max(triggerCount, SettingsManager.stallAutoSwitchThresholdRange.lowerBound),
            SettingsManager.stallAutoSwitchThresholdRange.upperBound)
    }
}

/// Outcome produced when the detector evaluates an engine state transition.
struct PlaybackStallEvaluation: Equatable, Sendable {
    enum Outcome: Equatable, Sendable {
        case ignored
        case counted(count: Int, threshold: Int)
        case triggered(count: Int, threshold: Int, windowSeconds: Int)
    }

    /// Non-nil if continuous playback had already reached `stableResetDuration`
    /// and cleared previous stall timestamps before evaluating this event.
    var stableResetClearedCount: Int?
    var outcome: Outcome
}

/// Detects repeated mid-playback rebuffering (`playing -> loading`) within a
/// sliding window while suppressing expected transitions (initial track load,
/// seeks, manual source/quality changes, and pause-resume warm-up).
@MainActor
final class PlaybackStallDetector {
    private let clock: () -> ContinuousClock.Instant

    /// True once the current stream has actually reached `.playing`; ensures
    /// initial loading after switching tracks is never counted as a stall.
    private(set) var hasEnteredPlaying = false
    private(set) var lastState: AudioPlaybackState = .idle
    private(set) var stallTimestamps: [ContinuousClock.Instant] = []
    private(set) var isRecovering = false
    private(set) var isExhausted = false

    private var isSeeking = false
    private var graceUntil: ContinuousClock.Instant?
    private var continuousPlayingSince: ContinuousClock.Instant?

    init(clock: @escaping () -> ContinuousClock.Instant = { .now }) {
        self.clock = clock
    }

    /// Resets all per-track stall tracking. Pass the engine's current state when
    /// adopting an already-playing deck (e.g. AutoMix / gapless hand-over).
    func resetForNewTrack(initialState: AudioPlaybackState = .idle) {
        let now = clock()
        lastState = initialState
        hasEnteredPlaying = initialState == .playing
        stallTimestamps.removeAll()
        isRecovering = false
        isExhausted = false
        isSeeking = false
        graceUntil = nil
        continuousPlayingSince = initialState == .playing ? now : nil
    }

    /// Marks the start of a user-initiated seek so loading transitions while
    /// seeking are ignored.
    func noteSeekBegan() {
        isSeeking = true
        continuousPlayingSince = nil
    }

    /// Marks completion of a user-initiated seek and starts the post-seek grace window.
    func noteSeekCompleted(engineState: AudioPlaybackState, gracePeriod: Duration = .milliseconds(2500)) {
        let now = clock()
        isSeeking = false
        graceUntil = now + gracePeriod
        lastState = engineState
        if engineState == .playing {
            hasEnteredPlaying = true
            continuousPlayingSince = now
        } else {
            continuousPlayingSince = nil
        }
    }

    /// Marks playback paused (user pause or audio interruption).
    func notePaused() {
        lastState = .paused
        continuousPlayingSince = nil
    }

    /// Marks playback resumed from pause and starts the post-resume grace window.
    func noteResumed(engineState: AudioPlaybackState, gracePeriod: Duration = .milliseconds(2500)) {
        let now = clock()
        graceUntil = now + gracePeriod
        lastState = engineState
        if engineState == .playing {
            hasEnteredPlaying = true
            continuousPlayingSince = now
        } else {
            continuousPlayingSince = nil
        }
    }

    /// Marks the start of a user-initiated manual source or quality switch.
    func noteManualSwitchBegan() {
        stallTimestamps.removeAll()
        isRecovering = false
        isExhausted = false
        isSeeking = false
        continuousPlayingSince = nil
    }

    /// Marks completion of a manual source or quality switch and starts the
    /// post-switch grace window so initial buffering on the chosen stream is ignored.
    func noteManualSwitchCompleted(engineState: AudioPlaybackState, gracePeriod: Duration = .milliseconds(2500)) {
        let now = clock()
        stallTimestamps.removeAll()
        isRecovering = false
        isExhausted = false
        isSeeking = false
        lastState = engineState
        hasEnteredPlaying = engineState == .playing
        graceUntil = now + gracePeriod
        continuousPlayingSince = engineState == .playing ? now : nil
    }

    /// Marks completion of an automatic stall-recovery switch onto a fresh candidate.
    /// Applies a short grace window so the new stream's internal seek / initial range
    /// stabilization is never miscounted as a stall, while subsequent rebuffering
    /// after the grace window is caught normally.
    func noteAutoSwitchCompleted(engineState: AudioPlaybackState, gracePeriod: Duration = .milliseconds(2500)) {
        let now = clock()
        stallTimestamps.removeAll()
        isRecovering = false
        isSeeking = false
        lastState = engineState
        hasEnteredPlaying = engineState == .playing
        graceUntil = now + gracePeriod
        continuousPlayingSince = engineState == .playing ? now : nil
    }

    /// Ends an automatic recovery attempt without changing the playing stream
    /// (for example when cancelled or aborted mid-flight).
    func endRecovery(engineState: AudioPlaybackState, exhausted: Bool = false) {
        let now = clock()
        isRecovering = false
        if exhausted {
            isExhausted = true
            stallTimestamps.removeAll()
        }
        lastState = engineState
        if engineState == .playing {
            hasEnteredPlaying = true
            if continuousPlayingSince == nil {
                continuousPlayingSince = now
            }
        } else {
            continuousPlayingSince = nil
        }
    }

    /// Synchronizes state once initial playback becomes ready on the engine.
    func syncPlayingReady() {
        let now = clock()
        hasEnteredPlaying = true
        lastState = .playing
        if continuousPlayingSince == nil {
            continuousPlayingSince = now
        }
    }

    /// Evaluates an `AudioPlaybackState` change from the active playback deck.
    func recordEngineState(
        _ newState: AudioPlaybackState,
        configuration: PlaybackStallConfiguration,
        isEligible: Bool
    ) -> PlaybackStallEvaluation {
        let now = clock()
        let previousState = lastState
        lastState = newState

        var stableResetCleared: Int?
        if previousState == .playing,
           let since = continuousPlayingSince,
           !stallTimestamps.isEmpty,
           since.duration(to: now) >= configuration.stableResetDuration {
            stableResetCleared = stallTimestamps.count
            stallTimestamps.removeAll()
        }

        switch newState {
        case .playing:
            if !isRecovering && !isSeeking {
                hasEnteredPlaying = true
                if continuousPlayingSince == nil {
                    continuousPlayingSince = now
                }
            }
            return PlaybackStallEvaluation(stableResetClearedCount: stableResetCleared, outcome: .ignored)

        case .loading:
            continuousPlayingSince = nil
            guard isEligible,
                  !isRecovering,
                  !isExhausted,
                  !isSeeking,
                  hasEnteredPlaying,
                  previousState == .playing else {
                return PlaybackStallEvaluation(stableResetClearedCount: stableResetCleared, outcome: .ignored)
            }
            if let graceUntil, now < graceUntil {
                return PlaybackStallEvaluation(stableResetClearedCount: stableResetCleared, outcome: .ignored)
            }

            stallTimestamps.removeAll { $0.duration(to: now) > configuration.windowDuration }
            stallTimestamps.append(now)

            let threshold = configuration.clampedTriggerCount
            let count = stallTimestamps.count
            if count >= threshold {
                isRecovering = true
                let windowSeconds = Int(configuration.windowDuration.components.seconds)
                return PlaybackStallEvaluation(
                    stableResetClearedCount: stableResetCleared,
                    outcome: .triggered(count: count, threshold: threshold, windowSeconds: windowSeconds)
                )
            }
            return PlaybackStallEvaluation(
                stableResetClearedCount: stableResetCleared,
                outcome: .counted(count: count, threshold: threshold)
            )

        case .paused, .idle:
            continuousPlayingSince = nil
            return PlaybackStallEvaluation(stableResetClearedCount: stableResetCleared, outcome: .ignored)
        }
    }

    /// Periodic check called from the playback clock to clear accumulated stall
    /// counts once the track has played continuously for `stableResetDuration`.
    /// Returns the number of cleared stall events when a stable reset occurs.
    func pollStableReset(
        isPlaying: Bool,
        engineState: AudioPlaybackState,
        configuration: PlaybackStallConfiguration
    ) -> Int? {
        let now = clock()
        guard isPlaying, engineState == .playing, !isRecovering, !isSeeking else {
            continuousPlayingSince = nil
            return nil
        }
        hasEnteredPlaying = true
        guard let since = continuousPlayingSince else {
            continuousPlayingSince = now
            return nil
        }
        guard !stallTimestamps.isEmpty, since.duration(to: now) >= configuration.stableResetDuration else {
            return nil
        }
        let cleared = stallTimestamps.count
        stallTimestamps.removeAll()
        return cleared
    }
}
