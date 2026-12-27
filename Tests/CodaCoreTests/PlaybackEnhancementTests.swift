import Foundation
import Testing
@testable import CodaCore

@Suite("Playback enhancements")
struct PlaybackEnhancementTests {
    private let policy = RebufferPolicy(threshold: 2, strategy: .otherSource)

    @Test func existingPreferencesKeepTheOriginalPaths() throws {
        let name = "coda.test.playback.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        #expect(PlaybackEnhancements.recoveryPolicy(defaults) == nil)
        #expect(!defaults.bool(forKey: PlaybackEnhancements.quickQuality))
        #expect(!defaults.bool(forKey: PlaybackEnhancements.automaticQueries))
        #expect(!defaults.bool(forKey: PlaybackEnhancements.sizeLabels))
        #expect(PlaybackEnhancements.splitsNetworks(defaults))
        #expect(PlaybackEnhancements.usesLiveClock(defaults))
        defaults.set(true, forKey: PlaybackEnhancements.recovery)
        #expect(PlaybackEnhancements.recoveryPolicy(defaults)?.threshold == 3)
        defaults.set(99, forKey: PlaybackEnhancements.threshold)
        defaults.set("unknown", forKey: PlaybackEnhancements.strategy)
        #expect(PlaybackEnhancements.recoveryPolicy(defaults) == RebufferPolicy(threshold: 5, strategy: .otherSource))
        defaults.set(-1, forKey: PlaybackEnhancements.threshold)
        defaults.set("lowerTier", forKey: PlaybackEnhancements.strategy)
        #expect(PlaybackEnhancements.recoveryPolicy(defaults) == RebufferPolicy(threshold: 2, strategy: .lowerTier))
        defaults.set(false, forKey: PlaybackEnhancements.networkQuality)
        defaults.set(false, forKey: PlaybackEnhancements.liveClock)
        #expect(!PlaybackEnhancements.splitsNetworks(defaults))
        #expect(!PlaybackEnhancements.usesLiveClock(defaults))
    }

    @Test(arguments: 2...5) func onlyDistinctRebuffersCount(threshold: Int) {
        let rule = RebufferPolicy(threshold: threshold, strategy: .otherSource)
        var history = RebufferHistory()
        let initial = history.observe(.loading, at: 0, policy: rule)
        #expect(!initial)
        for i in 1...threshold {
            let now = Double(i * 3)
            let playing = history.observe(.playing, at: now, policy: rule)
            #expect(!playing)
            let triggered = history.observe(.loading, at: now + 1, policy: rule)
            #expect(triggered == (i == threshold))
            let duplicate = history.observe(.loading, at: now + 2, policy: rule)
            #expect(!duplicate)
        }
    }

    @Test func seekPauseStartupAndStablePlaybackResetTheWindow() {
        var history = RebufferHistory()
        history.interrupt(at: 1)
        _ = history.observe(.playing, at: 2, policy: policy)
        let ignoredDuringCooldown = history.observe(.loading, at: 3.49, policy: policy)
        #expect(!ignoredDuringCooldown)
        _ = history.observe(.playing, at: 4, policy: policy)
        let firstLoad = history.observe(.loading, at: 5, policy: policy)
        #expect(!firstLoad)
        _ = history.observe(.inactive, at: 6, policy: policy)
        _ = history.observe(.playing, at: 7, policy: policy)
        let afterInactive = history.observe(.loading, at: 9, policy: policy)
        #expect(!afterInactive)
        _ = history.observe(.playing, at: 10, policy: policy)
        let afterStable = history.observe(.loading, at: 25, policy: policy)
        #expect(!afterStable)
        _ = history.observe(.playing, at: 56, policy: policy)
        let afterWindow = history.observe(.loading, at: 57, policy: policy)
        #expect(!afterWindow)
        _ = history.observe(.playing, at: 58, policy: policy)
        let whenDisabled = history.observe(.loading, at: 59, policy: nil)
        #expect(!whenDisabled)
        _ = history.observe(.playing, at: 60, policy: policy)
        let afterReenable = history.observe(.loading, at: 61, policy: policy)
        #expect(!afterReenable)
    }

    @Test func repeatedFailureIsBounded() {
        var history = RebufferHistory()
        var attempts = 0
        for i in 0..<16 {
            let start = Double(i * 4)
            _ = history.observe(.playing, at: start, policy: policy)
            if history.observe(.loading, at: start + 1, policy: policy) { attempts += 1 }
        }
        #expect(attempts == 2)
    }

    @Test func localCachedRestrictedAndOfflineMediaAreNeverSwitched() {
        let remote = URL(string: "https://example.invalid/test")
        func eligible(_ url: URL?, downloaded: Bool = false, cached: Bool = false,
                      trial: Bool = false, cloud: Bool = false, connected: Bool = true) -> Bool {
            RebufferHistory.permitsMedia(url: url, downloaded: downloaded, cached: cached, trial: trial,
                                         cloud: cloud, connected: connected)
        }
        #expect(eligible(remote))
        #expect(!eligible(nil))
        #expect(!eligible(URL(fileURLWithPath: "/test.flac")))
        #expect(!eligible(remote, downloaded: true))
        #expect(!eligible(remote, cached: true))
        #expect(!eligible(remote, trial: true))
        #expect(!eligible(remote, cloud: true))
        #expect(!eligible(remote, connected: false))
    }

    @Test func choosesOnlyPermittedAlternativesAndRespectsMeteredCeiling() {
        let own = RebufferPolicy.candidates(from: [
            AudioQualityOption(quality: .standard, title: ""),
            AudioQualityOption(quality: .exhigh, title: ""),
            AudioQualityOption(quality: .lossless, title: "")
        ], source: nil, currentSource: nil)
        let others = RebufferPolicy.candidates(from: [
            AudioQualityOption(quality: .jymaster, title: "", restriction: "未登录"),
            AudioQualityOption(quality: .hires, title: ""),
            AudioQualityOption(quality: .lossless, title: "", actual: .standard)
        ], source: .qq, currentSource: nil)
        let all = own + others
        let lower = RebufferPolicy(threshold: 3, strategy: .lowerTier)
        #expect(others.count == 2)
        #expect(policy.select(from: all, current: .lossless, ceiling: nil)?.choice == .platform(.qq, .hires))
        #expect(lower.select(from: all, current: .lossless, ceiling: nil)?.choice == .official(.exhigh))
        #expect(policy.select(from: all, current: .lossless, ceiling: .higher)?.choice == .official(.standard))
        #expect(lower.select(from: own, current: .standard, ceiling: nil) == nil)
        #expect(policy.select(from: [], current: .hires, ceiling: nil) == nil)
        #expect(policy.select(from: own, current: nil, ceiling: nil) == nil)
        #expect(policy.select(from: [.init(choice: .cached, quality: .hires, sameSource: false)], current: .exhigh, ceiling: nil) == nil)
    }

    @Test func clockBoundsAllowManualBackwardSeekAndPauses() {
        #expect(NowPlayingClockSnapshot(elapsed: 32.6, rate: 1.25, duration: 100).elapsed == 32.6)
        let paused = NowPlayingClockSnapshot(elapsed: 4, rate: 0, duration: 100)
        #expect(paused.elapsed == 4 && paused.rate == 0)
        let invalid = NowPlayingClockSnapshot(elapsed: .infinity, rate: .nan, duration: nil)
        #expect(invalid.elapsed == 0 && invalid.rate == 0)
        #expect(NowPlayingClockSnapshot(elapsed: 201, rate: 1, duration: 200).elapsed == 200)
        #expect(NowPlayingClockSnapshot(elapsed: 8, rate: 1, duration: 0).elapsed == 8)
        #expect(!NowPlayingManager.shouldPushElapsedUpdate(elapsed: 35, rate: 1, lastElapsed: 32, lastRate: 1, secondsSinceLastPush: 3))
        #expect(NowPlayingManager.shouldPushElapsedUpdate(elapsed: 4, rate: 0, lastElapsed: 32, lastRate: 1, secondsSinceLastPush: 3))
    }

    @Test func qualityLabelSeparatesMeasuredAndEstimatedBytes() {
        let option = AudioQualityOption(quality: .exhigh, title: "", byteCount: 8_388_608)
        #expect(option.fileSizeText(duration: 0) == "8 MB")
        let unknown = AudioQualityOption(quality: .exhigh, title: "", bitrate: 320_000)
        #expect(unknown.fileSizeText(duration: 180)?.hasPrefix("约 ") == true)
        #expect(unknown.fileSizeText(duration: 0) == nil)
    }

    @Test func threeBandEditsPreserveTheOtherBandsAndClampBoosts() {
        let original: [Float] = [1, 2, 3, -1, 0, -2, -1, 11, 10, 12]
        let bass = StudioToneBand.bass.adjusting(original, to: 5)
        #expect(Array(bass.prefix(3)) == [4, 5, 6])
        #expect(bass.dropFirst(3) == original.dropFirst(3))
        #expect(StudioToneBand.middle.level(in: original) == -1)
        let treble = StudioToneBand.treble.adjusting(original, to: 12)
        #expect(treble.allSatisfy { (-12...12).contains($0) })
        #expect(StudioToneBand.bass.adjusting(original, to: .nan) == original)
        #expect(StudioToneBand.bass.adjusting([1], to: 2) == [1])
    }

    @Test @MainActor func olderStudioSettingsAndPresetsSurviveEqualizerBypass() throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("coda-eq-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: file) }
        try Data(#"{"fxEnabled":true,"eqGains":[1,2,3,4,5,6,7,8,9,10],"preampDB":-3}"#.utf8).write(to: file)
        let studio = AudioStudioManager(fileURL: file)
        #expect(studio.equalizerEnabled && !studio.simpleEqualizer)
        let saved = studio.saveCurrentAsCustomPreset(name: "Old")
        studio.simpleEqualizer = true
        studio.equalizerEnabled = false
        #expect(!studio.currentRenderConfiguration.isEQActive)
        let restored = AudioStudioManager(fileURL: file)
        #expect(restored.simpleEqualizer && !restored.equalizerEnabled && restored.fxEnabled)
        #expect(restored.eqGains == saved.eqGains)
        #expect(restored.preampDB == -3)
        #expect(restored.customPresets.first?.eqGains == saved.eqGains)
        restored.equalizerEnabled = true
        #expect(restored.eqGains == saved.eqGains)
    }

    @Test @MainActor func roamingFallbackSkipsEmptyAndFailingSources() async throws {
        let track = try JSONDecoder().decode(Track.self, from: Data(#"{"id":101,"name":"FallbackSong","ar":[{"id":1,"name":"Tester"}]}"#.utf8))
        var called: [String] = []
        let result = await AggregateRoamingService.Fallback.firstNonEmpty([
            { called.append("recommended"); return [] },
            { called.append("fm"); return [] },
            { called.append("daily"); return [track] },
            { called.append("should-not-run"); return [] }
        ])
        #expect(result.map(\.id) == [101])
        #expect(called == ["recommended", "fm", "daily"])

        let empty = await AggregateRoamingService.Fallback.firstNonEmpty([
            { [] },
            { [] }
        ])
        #expect(empty.isEmpty)
    }

    @Test @MainActor func playbackIssue37RaceTimingsAndFallbackDefaults() throws {
        let name = "coda.test.issue37.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        #expect(PlaybackEnhancements.allowsCustomFallbackOfficial(defaults))
        #expect(!PlaybackEnhancements.downloadsLyricsWithSong(defaults))
        defaults.set(false, forKey: PlaybackEnhancements.customFallbackOfficial)
        defaults.set(true, forKey: PlaybackEnhancements.downloadLyrics)
        #expect(!PlaybackEnhancements.allowsCustomFallbackOfficial(defaults))
        #expect(PlaybackEnhancements.downloadsLyricsWithSong(defaults))

        let goal = QualityRace.Goal(wanted: .lossless, strict: false, spatial: false)
        let timings = PlaybackSourceResolver.effectiveRaceTimings(
            goal: goal, preferHighestQuality: true, hasCustomSources: true
        )
        #expect(timings.window == PlaybackSourceResolver.highQualityWindow)
        #expect(timings.catchUp == PlaybackSourceResolver.highQualityCatchUp)

        let exhighGoal = QualityRace.Goal(wanted: .exhigh, strict: true, spatial: false)
        let exhighTimings = PlaybackSourceResolver.effectiveRaceTimings(
            goal: exhighGoal, preferHighestQuality: true, hasCustomSources: true
        )
        #expect(exhighTimings.catchUp == PlaybackSourceResolver.catchUp)
    }

    @Test func lockScreenStateAndArtworkStayStableDuringSeekAndBuffering() {
        #expect(NowPlayingManager.resolvedLockScreenPlaybackState(isPlayingIntent: true, rate: 0) == .playing)
        #expect(NowPlayingManager.resolvedLockScreenPlaybackState(isPlayingIntent: true, rate: 1) == .playing)
        #expect(NowPlayingManager.resolvedLockScreenPlaybackState(isPlayingIntent: false, rate: 0) == .paused)
        #expect(NowPlayingManager.resolvedLockScreenPlaybackState(isPlayingIntent: false, rate: 1) == .playing)

        #expect(!NowPlayingManager.shouldStopLockScreenArtwork(isPlayingIntent: true, rate: 0))
        #expect(!NowPlayingManager.shouldStopLockScreenArtwork(isPlayingIntent: true, rate: 1))
        #expect(NowPlayingManager.shouldStopLockScreenArtwork(isPlayingIntent: false, rate: 0))
        #expect(!NowPlayingManager.shouldStopLockScreenArtwork(isPlayingIntent: false, rate: 1))

        #expect(NowPlayingManager.effectiveLyricDebounceInterval(hasFullScreenAnimatedArtwork: true, isBluetoothOrCar: false) >= 0.8)
        #expect(NowPlayingManager.effectiveLyricDebounceInterval(hasFullScreenAnimatedArtwork: true, isBluetoothOrCar: true) == 0.08)
        #expect(NowPlayingManager.effectiveLyricDebounceInterval(hasFullScreenAnimatedArtwork: false, isBluetoothOrCar: false) == 0.08)
    }
}
