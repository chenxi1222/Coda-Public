import Foundation
import MediaPlayer
import Testing
@testable import CodaCore

@Suite("Now Playing live clock")
struct NowPlayingLiveClockTests {
    @Test func sanitizesClockValues() {
        // Non-finite, negative, and out-of-range clock values must never
        // reach MPNowPlayingInfoCenter.
        let nanClock = NowPlayingManager.sanitizedPlaybackClock(elapsed: .nan, rate: .nan, duration: 240)
        #expect(nanClock.elapsed == 0)
        #expect(nanClock.rate == 0)

        let negClock = NowPlayingManager.sanitizedPlaybackClock(elapsed: -12.5, rate: -1.0, duration: 240)
        #expect(negClock.elapsed == 0)
        #expect(negClock.rate == 0)

        let clampedClock = NowPlayingManager.sanitizedPlaybackClock(elapsed: 300, rate: 1.25, duration: 240)
        #expect(clampedClock.elapsed == 240)
        #expect(clampedClock.rate == 1.25)
    }

    @Test func lyricPushesAdvanceElapsedAndPreserveArtwork() {
        // Lock-screen lyric line updates after play began at 2:04 (124s):
        // elapsed advances with the live clock while the existing artwork
        // object is carried over untouched (no per-line cover re-push).
        let sentinelArtwork = "existing-artwork-token"
        var cachedInfo: [String: Any] = [
            MPMediaItemPropertyTitle: "Song",
            MPMediaItemPropertyArtist: "Line 1",
            MPMediaItemPropertyPlaybackDuration: TimeInterval(240),
            MPNowPlayingInfoPropertyElapsedPlaybackTime: TimeInterval(124),
            MPNowPlayingInfoPropertyPlaybackRate: 1.0,
            MPMediaItemPropertyArtwork: sentinelArtwork,
        ]

        cachedInfo[MPMediaItemPropertyArtist] = "Line 2"
        let firstLyricPush = NowPlayingManager.applyingLivePlaybackClock(
            to: cachedInfo, elapsed: 127.4, rate: 1.0)
        #expect(firstLyricPush.elapsed == 127.4)
        #expect(firstLyricPush.rate == 1.0)
        #expect((firstLyricPush.info[MPNowPlayingInfoPropertyElapsedPlaybackTime] as? TimeInterval) == 127.4)
        #expect((firstLyricPush.info[MPNowPlayingInfoPropertyPlaybackRate] as? Double) == 1.0)
        #expect((firstLyricPush.info[MPMediaItemPropertyArtwork] as? String) == sentinelArtwork)

        var nextInfo = firstLyricPush.info
        nextInfo[MPMediaItemPropertyArtist] = "Line 3"
        let secondLyricPush = NowPlayingManager.applyingLivePlaybackClock(
            to: nextInfo, elapsed: 129.8, rate: 1.0)
        #expect((secondLyricPush.info[MPNowPlayingInfoPropertyElapsedPlaybackTime] as? TimeInterval) == 129.8)
        #expect((secondLyricPush.info[MPNowPlayingInfoPropertyPlaybackRate] as? Double) == 1.0)
        #expect((secondLyricPush.info[MPMediaItemPropertyArtwork] as? String) == sentinelArtwork)

        let pausedPush = NowPlayingManager.applyingLivePlaybackClock(
            to: secondLyricPush.info, elapsed: 129.8, rate: 0.0)
        #expect((pausedPush.info[MPNowPlayingInfoPropertyPlaybackRate] as? Double) == 0.0)
        #expect((pausedPush.info[MPNowPlayingInfoPropertyElapsedPlaybackTime] as? TimeInterval) == 129.8)
    }
}
