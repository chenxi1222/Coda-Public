import Foundation
import Testing
@testable import CodaCore

@Suite("iOS audio session activation policy")
struct AudioSessionActivationPolicyTests {
    @Test("Never hijacks WeChat/QQ voice input or system dictation")
    func audioSessionMicrophoneCoexistencePolicy() {
        // 1. Route `.categoryChange` / `.override` (fired the instant WeChat/QQ/dictation opens mic)
        // MUST NEVER reactivate `.playback` — whether Coda is playing OR paused!
        #expect(!AudioSessionActivationPolicy.shouldReactivateOnRouteChange(
            kind: .categoryChange, isPlaying: false, isInterrupted: false, hasVoiceMicRoute: false
        ))
        #expect(!AudioSessionActivationPolicy.shouldReactivateOnRouteChange(
            kind: .categoryChange, isPlaying: true, isInterrupted: false, hasVoiceMicRoute: false
        ))
        #expect(!AudioSessionActivationPolicy.shouldReactivateOnRouteChange(
            kind: .override, isPlaying: true, isInterrupted: false, hasVoiceMicRoute: false
        ))

        // 2. `.newDeviceAvailable` (e.g. AirPods switching to HFP voice mic for WeChat) MUST NOT
        // reactivate when paused, interrupted, or when a voice mic route is active.
        #expect(!AudioSessionActivationPolicy.shouldReactivateOnRouteChange(
            kind: .newDeviceAvailable, isPlaying: false, isInterrupted: false, hasVoiceMicRoute: false
        ))
        #expect(!AudioSessionActivationPolicy.shouldReactivateOnRouteChange(
            kind: .newDeviceAvailable, isPlaying: true, isInterrupted: true, hasVoiceMicRoute: false
        ))
        #expect(!AudioSessionActivationPolicy.shouldReactivateOnRouteChange(
            kind: .newDeviceAvailable, isPlaying: true, isInterrupted: false, hasVoiceMicRoute: true
        ))
        #expect(AudioSessionActivationPolicy.shouldReactivateOnRouteChange(
            kind: .newDeviceAvailable, isPlaying: true, isInterrupted: false, hasVoiceMicRoute: false
        ))

        // 3. Entering background while paused/idle MUST deactivate the audio session unless waiting on headphone ear-in.
        #expect(AudioSessionActivationPolicy.shouldDeactivateOnBackground(
            isPlaying: false, hasPendingHeadphoneAutoResume: false
        ))
        #expect(!AudioSessionActivationPolicy.shouldDeactivateOnBackground(
            isPlaying: true, hasPendingHeadphoneAutoResume: false
        ))
        #expect(!AudioSessionActivationPolicy.shouldDeactivateOnBackground(
            isPlaying: false, hasPendingHeadphoneAutoResume: true
        ))

        // 4. Automatic car/Bluetooth refresh NEVER activates session when paused or interrupted.
        #expect(!AudioSessionActivationPolicy.shouldActivateOnCarRefresh(
            userInitiated: false, isPlaying: false, isInterrupted: false, isAppActive: false, hasVoiceMicRoute: false
        ))
        #expect(!AudioSessionActivationPolicy.shouldActivateOnCarRefresh(
            userInitiated: false, isPlaying: true, isInterrupted: true, isAppActive: false, hasVoiceMicRoute: false
        ))
        #expect(AudioSessionActivationPolicy.shouldActivateOnCarRefresh(
            userInitiated: true, isPlaying: false, isInterrupted: false, isAppActive: true, hasVoiceMicRoute: false
        ))
        #expect(!AudioSessionActivationPolicy.shouldActivateOnCarRefresh(
            userInitiated: true, isPlaying: false, isInterrupted: false, isAppActive: true, hasVoiceMicRoute: true
        ))

        // 5. Interruption end resumes ONLY when previously playing AND no voice mic / secondary silence hint is active.
        #expect(!AudioSessionActivationPolicy.shouldResumeAfterInterruptionEnd(
            smartCoexistence: true,
            wasPlayingBeforeInterruption: false,
            hasShouldResumeOption: true,
            interruptionDuration: 2,
            otherAudioPlaying: false,
            secondaryAudioShouldBeSilenced: false,
            hasVoiceMicRoute: false
        ))
        #expect(!AudioSessionActivationPolicy.shouldResumeAfterInterruptionEnd(
            smartCoexistence: true,
            wasPlayingBeforeInterruption: true,
            hasShouldResumeOption: true,
            interruptionDuration: 4,
            otherAudioPlaying: false,
            secondaryAudioShouldBeSilenced: false,
            hasVoiceMicRoute: true
        ))
        #expect(!AudioSessionActivationPolicy.shouldResumeAfterInterruptionEnd(
            smartCoexistence: true,
            wasPlayingBeforeInterruption: true,
            hasShouldResumeOption: true,
            interruptionDuration: 4,
            otherAudioPlaying: false,
            secondaryAudioShouldBeSilenced: true,
            hasVoiceMicRoute: false
        ))
        #expect(AudioSessionActivationPolicy.shouldResumeAfterInterruptionEnd(
            smartCoexistence: true,
            wasPlayingBeforeInterruption: true,
            hasShouldResumeOption: true,
            interruptionDuration: 8,
            otherAudioPlaying: false,
            secondaryAudioShouldBeSilenced: false,
            hasVoiceMicRoute: false
        ))

        // 6. Background reclaim is strictly forbidden so Coda never hijacks another app's mic transition.
        #expect(!AudioInterruptionRecoveryPolicy.shouldReclaimNowPlaying(
            smartCoexistence: true,
            hasCurrentTrack: true,
            otherAudioPlaying: false,
            isAudioSessionInterrupted: false,
            isAppActive: false,
            hasVoiceMicRoute: false
        ))
    }

    @Test("Watcher never recovers from a voice-recording interruption it never heard")
    func watcherRecoveryPolicy() {
        // WeChat/QQ recording: `isOtherAudioPlaying` stays false the whole time,
        // so `sawOtherAudioActive` is false and the watcher must stay silent.
        #expect(!AudioInterruptionRecoveryPolicy.shouldTriggerWatcherRecovery(
            consecutiveSilentTicks: 10,
            otherAudioPlaying: false,
            smartCoexistence: true,
            sawOtherAudioActive: false,
            isAudioSessionInterrupted: false
        ))
        // Another app genuinely played audio, then stopped: recover after enough silent ticks.
        #expect(!AudioInterruptionRecoveryPolicy.shouldTriggerWatcherRecovery(
            consecutiveSilentTicks: 1,
            otherAudioPlaying: false,
            smartCoexistence: true,
            sawOtherAudioActive: true,
            isAudioSessionInterrupted: false
        ))
        #expect(AudioInterruptionRecoveryPolicy.shouldTriggerWatcherRecovery(
            consecutiveSilentTicks: 2,
            otherAudioPlaying: false,
            smartCoexistence: true,
            sawOtherAudioActive: true,
            isAudioSessionInterrupted: false
        ))
        // Implicit auto-resume (no `.shouldResume`) is bounded to short interruptions.
        #expect(AudioInterruptionRecoveryPolicy.shouldAutoResume(
            smartCoexistence: true,
            wasPlayingBeforeInterruption: true,
            hasShouldResumeOption: false,
            interruptionDuration: 60,
            otherAudioPlaying: false
        ))
        #expect(!AudioInterruptionRecoveryPolicy.shouldAutoResume(
            smartCoexistence: true,
            wasPlayingBeforeInterruption: true,
            hasShouldResumeOption: false,
            interruptionDuration: 600,
            otherAudioPlaying: false
        ))
        #expect(!AudioInterruptionRecoveryPolicy.shouldAutoResume(
            smartCoexistence: false,
            wasPlayingBeforeInterruption: true,
            hasShouldResumeOption: false,
            interruptionDuration: 60,
            otherAudioPlaying: false
        ))
    }
}
