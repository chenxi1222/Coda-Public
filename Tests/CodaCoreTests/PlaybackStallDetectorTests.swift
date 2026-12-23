import Foundation
import Testing
@testable import CodaCore

@Suite("Playback stall detection and fallback")
struct PlaybackStallDetectorTests {
    private final class ManualClock {
        var now: ContinuousClock.Instant = .now
        func advance(by duration: Duration) { now = now + duration }
    }

    // MARK: - PlaybackStallDetector

    @MainActor
    @Test func initialLoadDoesNotCountOnlyMidPlaybackRebufferingCounts() {
        let clock = ManualClock()
        let detector = PlaybackStallDetector(clock: { clock.now })
        let config = PlaybackStallConfiguration(windowDuration: .seconds(30), triggerCount: 3)

        // Initial load sequence after track start: idle -> loading -> playing.
        detector.resetForNewTrack()
        #expect(detector.recordEngineState(.loading, configuration: config, isEligible: true).outcome == .ignored)
        #expect(detector.stallTimestamps.isEmpty)

        #expect(detector.recordEngineState(.playing, configuration: config, isEligible: true).outcome == .ignored)
        #expect(detector.hasEnteredPlaying)

        // First mid-playback rebuffer: playing -> loading.
        clock.advance(by: .seconds(5))
        #expect(detector.recordEngineState(.loading, configuration: config, isEligible: true).outcome == .counted(count: 1, threshold: 3))

        // Recover then second rebuffer.
        clock.advance(by: .seconds(2))
        _ = detector.recordEngineState(.playing, configuration: config, isEligible: true)
        clock.advance(by: .seconds(6))
        #expect(detector.recordEngineState(.loading, configuration: config, isEligible: true).outcome == .counted(count: 2, threshold: 3))

        // Recover then third rebuffer within 30s -> triggers auto-switch.
        clock.advance(by: .seconds(2))
        _ = detector.recordEngineState(.playing, configuration: config, isEligible: true)
        clock.advance(by: .seconds(5))
        let triggered = detector.recordEngineState(.loading, configuration: config, isEligible: true)
        #expect(triggered.outcome == .triggered(count: 3, threshold: 3, windowSeconds: 30))
        #expect(detector.isRecovering)

        // Re-entrancy guard suppresses further triggers while recovery is running.
        clock.advance(by: .seconds(1))
        _ = detector.recordEngineState(.playing, configuration: config, isEligible: true)
        clock.advance(by: .seconds(1))
        #expect(detector.recordEngineState(.loading, configuration: config, isEligible: true).outcome == .ignored)
    }

    @MainActor
    @Test func slidingThirtySecondWindowExpiresOlderStalls() {
        let clock = ManualClock()
        let detector = PlaybackStallDetector(clock: { clock.now })
        let config = PlaybackStallConfiguration(windowDuration: .seconds(30), triggerCount: 3)

        detector.resetForNewTrack(initialState: .playing)

        // t = 5s: stall #1
        clock.advance(by: .seconds(5))
        #expect(detector.recordEngineState(.loading, configuration: config, isEligible: true).outcome == .counted(count: 1, threshold: 3))

        // t = 14s: resume playing; t = 25s (11s playing < 15s stable reset): stall #2
        clock.advance(by: .seconds(9))
        _ = detector.recordEngineState(.playing, configuration: config, isEligible: true)
        clock.advance(by: .seconds(11))
        #expect(detector.recordEngineState(.loading, configuration: config, isEligible: true).outcome == .counted(count: 2, threshold: 3))

        // t = 27s: resume playing; t = 38s (11s playing < 15s, but stall #1 at t=5s is 33s old > 30s)
        clock.advance(by: .seconds(2))
        _ = detector.recordEngineState(.playing, configuration: config, isEligible: true)
        clock.advance(by: .seconds(11))
        #expect(detector.recordEngineState(.loading, configuration: config, isEligible: true).outcome == .counted(count: 2, threshold: 3))
    }

    @MainActor
    @Test func seekManualSwitchAndResumeGraceSuppressLoadingForTwoPointFiveSeconds() {
        let clock = ManualClock()
        let detector = PlaybackStallDetector(clock: { clock.now })
        let config = PlaybackStallConfiguration(windowDuration: .seconds(30), triggerCount: 2)

        detector.resetForNewTrack(initialState: .playing)

        // Seek grace.
        detector.noteSeekBegan()
        #expect(detector.recordEngineState(.loading, configuration: config, isEligible: true).outcome == .ignored)
        clock.advance(by: .seconds(1))
        detector.noteSeekCompleted(engineState: .playing, gracePeriod: config.gracePeriod)
        clock.advance(by: .milliseconds(2000))
        #expect(detector.recordEngineState(.loading, configuration: config, isEligible: true).outcome == .ignored)

        // Manual switch grace.
        detector.noteManualSwitchBegan()
        detector.noteManualSwitchCompleted(engineState: .playing, gracePeriod: config.gracePeriod)
        clock.advance(by: .milliseconds(2400))
        #expect(detector.recordEngineState(.loading, configuration: config, isEligible: true).outcome == .ignored)

        // Pause -> resume grace.
        detector.notePaused()
        clock.advance(by: .seconds(5))
        detector.noteResumed(engineState: .playing, gracePeriod: config.gracePeriod)
        clock.advance(by: .milliseconds(2400))
        #expect(detector.recordEngineState(.loading, configuration: config, isEligible: true).outcome == .ignored)

        // After grace window expires (>= 2.5s), a real rebuffer counts normally.
        clock.advance(by: .milliseconds(200))
        _ = detector.recordEngineState(.playing, configuration: config, isEligible: true)
        clock.advance(by: .seconds(1))
        #expect(detector.recordEngineState(.loading, configuration: config, isEligible: true).outcome == .counted(count: 1, threshold: 2))
    }

    @MainActor
    @Test func continuousFifteenSecondsPlayingClearsStallCount() {
        let clock = ManualClock()
        let detector = PlaybackStallDetector(clock: { clock.now })
        let config = PlaybackStallConfiguration(windowDuration: .seconds(30), triggerCount: 3)

        detector.resetForNewTrack(initialState: .playing)

        clock.advance(by: .seconds(3))
        #expect(detector.recordEngineState(.loading, configuration: config, isEligible: true).outcome == .counted(count: 1, threshold: 3))
        clock.advance(by: .seconds(1))
        _ = detector.recordEngineState(.playing, configuration: config, isEligible: true)

        // After 14s still not cleared.
        clock.advance(by: .seconds(14))
        #expect(detector.pollStableReset(isPlaying: true, engineState: .playing, configuration: config) == nil)
        #expect(detector.stallTimestamps.count == 1)

        // At 15s continuous playing -> stable reset clears count.
        clock.advance(by: .seconds(1))
        #expect(detector.pollStableReset(isPlaying: true, engineState: .playing, configuration: config) == 1)
        #expect(detector.stallTimestamps.isEmpty)
    }

    @MainActor
    @Test func autoSwitchCompletionAppliesGraceWindowForInternalSeek() {
        let clock = ManualClock()
        let detector = PlaybackStallDetector(clock: { clock.now })
        let config = PlaybackStallConfiguration(windowDuration: .seconds(30), triggerCount: 2)

        detector.resetForNewTrack(initialState: .playing)
        // Simulate auto-switch resuming at target position and emitting .playing early.
        detector.noteAutoSwitchCompleted(engineState: .playing, gracePeriod: config.gracePeriod)

        // Internal seek settling dip within 2.5s must not be counted as a stall.
        clock.advance(by: .milliseconds(1500))
        #expect(detector.recordEngineState(.loading, configuration: config, isEligible: true).outcome == .ignored)
        #expect(detector.stallTimestamps.isEmpty)

        // After 2.5s grace expires, genuine mid-playback rebuffering counts normally.
        clock.advance(by: .milliseconds(1200))
        _ = detector.recordEngineState(.playing, configuration: config, isEligible: true)
        clock.advance(by: .seconds(1))
        #expect(detector.recordEngineState(.loading, configuration: config, isEligible: true).outcome == .counted(count: 1, threshold: 2))
    }

    @MainActor
    @Test func localOrIneligibleStreamsNeverTrigger() {
        let clock = ManualClock()
        let detector = PlaybackStallDetector(clock: { clock.now })
        let config = PlaybackStallConfiguration(windowDuration: .seconds(30), triggerCount: 2)

        detector.resetForNewTrack(initialState: .playing)
        for _ in 0..<4 {
            clock.advance(by: .seconds(2))
            #expect(detector.recordEngineState(.loading, configuration: config, isEligible: false).outcome == .ignored)
            clock.advance(by: .seconds(1))
            _ = detector.recordEngineState(.playing, configuration: config, isEligible: false)
        }
        #expect(detector.stallTimestamps.isEmpty)
    }

    // MARK: - PlaybackStallFallbackPlanner

    @Test func switchSourceFirstPrefersHighestQualityOnOtherSourceThenDowngradesCurrent() {
        let currentSource = PlaybackStallSourceID.official(.netease)
        let qqSource = PlaybackStallSourceID.platform(.qq)
        let customSource = PlaybackStallSourceID.custom(sourceID: "s1", platform: "tx")
        let customPin = CustomSourcePin(sourceID: "s1", sourceName: "脚本甲", platform: "tx", token: "flac24bit")

        let candidates: [PlaybackStallCandidate] = [
            .init(source: currentSource, quality: .hires, choice: .official(.hires), displayName: "网易 · Hi-Res"),
            .init(source: currentSource, quality: .lossless, choice: .official(.lossless), displayName: "网易 · 无损"),
            .init(source: currentSource, quality: .exhigh, choice: .official(.exhigh), displayName: "网易 · 极高"),
            .init(source: qqSource, quality: .lossless, choice: .platform(.qq, .lossless), displayName: "QQ · 无损"),
            .init(source: customSource, quality: .hires, choice: .custom(customPin), displayName: "脚本甲 · Hi-Res"),
        ]

        var blacklist: Set<PlaybackStallBlacklistKey> = [
            PlaybackStallBlacklistKey(source: currentSource, quality: .hires)
        ]

        // 1st pick: other source with highest quality -> custom Hi-Res.
        let first = PlaybackStallFallbackPlanner.selectNextCandidate(
            currentSource: currentSource, currentQuality: .hires, currentBitrate: nil,
            strategy: .switchSourceFirst, preferSpatialAudio: false,
            candidates: candidates, blacklist: blacklist
        )
        #expect(first?.source == customSource)
        #expect(first?.quality == .hires)
        blacklist.insert(first!.blacklistKey)

        // 2nd pick (still looking from currentSource): next best other source -> QQ lossless.
        let second = PlaybackStallFallbackPlanner.selectNextCandidate(
            currentSource: currentSource, currentQuality: .hires, currentBitrate: nil,
            strategy: .switchSourceFirst, preferSpatialAudio: false,
            candidates: candidates, blacklist: blacklist
        )
        #expect(second?.source == qqSource)
        #expect(second?.quality == .lossless)
        blacklist.insert(second!.blacklistKey)

        // 3rd pick: no other sources left -> fall back to highest lower tier on current source -> lossless.
        let third = PlaybackStallFallbackPlanner.selectNextCandidate(
            currentSource: currentSource, currentQuality: .hires, currentBitrate: nil,
            strategy: .switchSourceFirst, preferSpatialAudio: false,
            candidates: candidates, blacklist: blacklist
        )
        #expect(third?.source == currentSource)
        #expect(third?.quality == .lossless)
        blacklist.insert(third!.blacklistKey)

        // 4th pick: next lower tier on current source -> exhigh.
        let fourth = PlaybackStallFallbackPlanner.selectNextCandidate(
            currentSource: currentSource, currentQuality: .lossless, currentBitrate: nil,
            strategy: .switchSourceFirst, preferSpatialAudio: false,
            candidates: candidates, blacklist: blacklist
        )
        #expect(fourth?.source == currentSource)
        #expect(fourth?.quality == .exhigh)
        blacklist.insert(fourth!.blacklistKey)

        // 5th pick: all candidates exhausted -> returns nil to prevent infinite loop.
        let fifth = PlaybackStallFallbackPlanner.selectNextCandidate(
            currentSource: currentSource, currentQuality: .exhigh, currentBitrate: nil,
            strategy: .switchSourceFirst, preferSpatialAudio: false,
            candidates: candidates, blacklist: blacklist
        )
        #expect(fifth == nil)
    }

    @Test func downgradeCurrentFirstStepsDownCurrentSourceThenSwitchesOtherSource() {
        let currentSource = PlaybackStallSourceID.official(.netease)
        let qqSource = PlaybackStallSourceID.platform(.qq)

        let candidates: [PlaybackStallCandidate] = [
            .init(source: currentSource, quality: .hires, choice: .official(.hires), displayName: "网易 · Hi-Res"),
            .init(source: currentSource, quality: .lossless, choice: .official(.lossless), displayName: "网易 · 无损"),
            .init(source: currentSource, quality: .exhigh, choice: .official(.exhigh), displayName: "网易 · 极高"),
            .init(source: currentSource, quality: .standard, choice: .official(.standard), displayName: "网易 · 标准"),
            .init(source: qqSource, quality: .hires, choice: .platform(.qq, .hires), displayName: "QQ · Hi-Res"),
            .init(source: qqSource, quality: .exhigh, choice: .platform(.qq, .exhigh), displayName: "QQ · 极高"),
        ]

        var blacklist: Set<PlaybackStallBlacklistKey> = [
            PlaybackStallBlacklistKey(source: currentSource, quality: .hires)
        ]

        // Step down on current source: lossless -> exhigh -> standard.
        let step1 = PlaybackStallFallbackPlanner.selectNextCandidate(
            currentSource: currentSource, currentQuality: .hires, currentBitrate: nil,
            strategy: .downgradeCurrentFirst, preferSpatialAudio: false,
            candidates: candidates, blacklist: blacklist
        )
        #expect(step1?.source == currentSource && step1?.quality == .lossless)
        blacklist.insert(step1!.blacklistKey)

        let step2 = PlaybackStallFallbackPlanner.selectNextCandidate(
            currentSource: currentSource, currentQuality: .lossless, currentBitrate: nil,
            strategy: .downgradeCurrentFirst, preferSpatialAudio: false,
            candidates: candidates, blacklist: blacklist
        )
        #expect(step2?.source == currentSource && step2?.quality == .exhigh)
        blacklist.insert(step2!.blacklistKey)

        let step3 = PlaybackStallFallbackPlanner.selectNextCandidate(
            currentSource: currentSource, currentQuality: .exhigh, currentBitrate: nil,
            strategy: .downgradeCurrentFirst, preferSpatialAudio: false,
            candidates: candidates, blacklist: blacklist
        )
        #expect(step3?.source == currentSource && step3?.quality == .standard)
        blacklist.insert(step3!.blacklistKey)

        // Already at lowest tier on current source -> switch to highest available quality on other source.
        let step4 = PlaybackStallFallbackPlanner.selectNextCandidate(
            currentSource: currentSource, currentQuality: .standard, currentBitrate: nil,
            strategy: .downgradeCurrentFirst, preferSpatialAudio: false,
            candidates: candidates, blacklist: blacklist
        )
        #expect(step4?.source == qqSource && step4?.quality == .hires)
    }

    // MARK: - CustomSourceResults cached candidates

    @MainActor
    @Test func freshFoundCandidatesExcludesFailedUnreachedAndUnplayableEntries() {
        let query = AudioSourceQuery(
            origin: .netease,
            title: "stall-cache-\(UUID().uuidString)",
            artists: ["Tester"],
            album: "Album",
            durationMS: 200_000
        )
        let okPin = CustomSourcePin(sourceID: "s-ok", sourceName: "正常源", platform: "tx", token: "flac")
        let unreachedPin = CustomSourcePin(sourceID: "s-ok", sourceName: "正常源", platform: "wy", token: "320k")
        let failedPin = CustomSourcePin(sourceID: "s-fail", sourceName: "失败源", platform: "tx", token: "flac")
        let unplayablePin = CustomSourcePin(sourceID: "s-bad", sourceName: "不可播源", platform: "kg", token: "flac")

        let url = URL(string: "https://example.com/audio.flac")!
        CustomSourceResults.shared.record(
            query, okPin,
            .found(.init(stream: AudioSourceStream(url: url, quality: .lossless, bitrate: 950_000, pin: okPin), reached: true, elapsed: 0.4))
        )
        CustomSourceResults.shared.record(
            query, unreachedPin,
            .found(.init(stream: AudioSourceStream(url: url, quality: nil, pin: unreachedPin), reached: false, elapsed: 1.0))
        )
        CustomSourceResults.shared.record(query, failedPin, .failed("播放地址已失效（HTTP 403）"))
        CustomSourceResults.shared.record(
            query, unplayablePin,
            .found(.init(stream: AudioSourceStream(url: url, quality: .lossless, pin: unplayablePin), reached: true, elapsed: 0.5))
        )
        CustomSourceResults.shared.markUnplayable(query, unplayablePin)

        let candidates = CustomSourceResults.shared.freshFoundCandidates(
            for: query,
            enabledSourceNames: ["s-ok": "正常源", "s-fail": "失败源", "s-bad": "不可播源"]
        )
        #expect(candidates.count == 1)
        #expect(candidates.first?.pin == okPin)
    }
}
