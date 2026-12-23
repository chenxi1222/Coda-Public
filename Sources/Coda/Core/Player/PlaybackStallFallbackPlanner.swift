import Foundation

/// Identifies a distinct audio source stream origin for per-track stall blacklisting
/// and same-source vs cross-source fallback selection.
enum PlaybackStallSourceID: Hashable, Sendable, CustomStringConvertible {
    /// The track's own platform official API (e.g. NetEase / QQ / KuGou / Qishui).
    case official(MusicProvider)
    /// Another enabled platform's official API (e.g. `.qq`, `.kugou`, `.qishui`).
    case platform(AudioSourceID)
    /// One custom source script serving one platform code (e.g. scriptID + `"tx"`).
    case custom(sourceID: String, platform: String)

    var description: String {
        switch self {
        case .official(let provider):
            return "official:\(provider.rawValue)"
        case .platform(let sourceID):
            return "platform:\(sourceID.rawValue)"
        case .custom(let sourceID, let platform):
            return "custom:\(sourceID)/\(platform)"
        }
    }

    /// Coarse provider family used to prefer switching away from a lagging script
    /// server before trying another platform hosted by the same script.
    var providerFamilyKey: String {
        switch self {
        case .official(let provider):
            return "official:\(provider.rawValue)"
        case .platform(let sourceID):
            return "platform:\(sourceID.rawValue)"
        case .custom(let sourceID, _):
            return "custom:\(sourceID)"
        }
    }
}

/// Per-track stall blacklist entry combining source identity and quality tier.
struct PlaybackStallBlacklistKey: Hashable, Sendable, CustomStringConvertible {
    let source: PlaybackStallSourceID
    let quality: AudioQuality

    var description: String { "\(source)@\(quality.rawValue)" }
}

/// One probed playable candidate available for automatic stall recovery.
struct PlaybackStallCandidate: Equatable, Sendable {
    let source: PlaybackStallSourceID
    let quality: AudioQuality
    let choice: PlaybackSourceChoice
    let displayName: String
    var estimatedBitrate: Int? = nil
    var isEncryptedSlow: Bool = false
    var probeElapsed: TimeInterval? = nil

    var blacklistKey: PlaybackStallBlacklistKey {
        PlaybackStallBlacklistKey(source: source, quality: quality)
    }

    var logDescription: String {
        "\(source)@\(quality.rawValue) (\(displayName))"
    }
}

/// Selects the next fallback source or quality tier for the current track based
/// on the user's stall-switching strategy and per-track blacklist.
enum PlaybackStallFallbackPlanner {
    /// Ranks quality tiers for choosing the best available candidate from another
    /// source, matching `PlaybackSourcePicker`'s ordering (spatial first when preferred).
    static func qualityPreferenceScore(_ quality: AudioQuality, preferSpatial: Bool) -> Int {
        let top: Int
        switch quality {
        case .sky: top = preferSpatial ? 3 : 0
        case .jymaster: top = 2
        case .jyeffect: top = 1
        default: top = 0
        }
        return DownloadSourceSearch.rank(quality) * 10 + top
    }

    /// Returns whether `candidate` represents a strictly lower quality/bitrate tier
    /// than the current playing stream on the same source.
    static func isLowerTier(
        _ candidate: PlaybackStallCandidate,
        thanQuality currentQuality: AudioQuality,
        currentBitrate: Int?
    ) -> Bool {
        let candidateRank = DownloadSourceSearch.rank(candidate.quality)
        let currentRank = DownloadSourceSearch.rank(currentQuality)
        if candidateRank < currentRank { return true }
        // Distinguish distinct top-tier variants (e.g. spatial/master -> effect)
        // only when both bitrates are known and show a clear reduction.
        if candidateRank == currentRank,
           candidate.quality != currentQuality,
           let candidateBitrate = candidate.estimatedBitrate,
           let currentBitrate,
           candidateBitrate > 0,
           currentBitrate > 0,
           Double(candidateBitrate) < Double(currentBitrate) * 0.85 {
            return true
        }
        return false
    }

    /// Picks the next candidate according to `strategy`, excluding everything in `blacklist`.
    static func selectNextCandidate(
        currentSource: PlaybackStallSourceID,
        currentQuality: AudioQuality,
        currentBitrate: Int?,
        strategy: PlaybackStallSwitchStrategy,
        preferSpatialAudio: Bool,
        candidates: [PlaybackStallCandidate],
        blacklist: Set<PlaybackStallBlacklistKey>
    ) -> PlaybackStallCandidate? {
        let deduped = deduplicate(
            candidates.filter { !blacklist.contains($0.blacklistKey) },
            preferSpatialAudio: preferSpatialAudio
        )
        guard !deduped.isEmpty else { return nil }

        let otherSources = deduped.filter { $0.source != currentSource }
        let lowerOnCurrent = deduped.filter {
            $0.source == currentSource && isLowerTier($0, thanQuality: currentQuality, currentBitrate: currentBitrate)
        }

        let bestOther = otherSources.max { lhs, rhs in
            isWorseOtherSource(lhs, than: rhs, currentSource: currentSource, preferSpatial: preferSpatialAudio)
        }
        let bestLower = lowerOnCurrent.max { lhs, rhs in
            isWorseLowerTier(lhs, than: rhs)
        }

        switch strategy {
        case .switchSourceFirst:
            return bestOther ?? bestLower
        case .downgradeCurrentFirst:
            return bestLower ?? bestOther
        }
    }

    /// Keeps the single best candidate per `(source, quality)` pair (for example
    /// preferring a faster non-encrypted token when `hires` and `flac24bit` coexist).
    private static func deduplicate(
        _ candidates: [PlaybackStallCandidate],
        preferSpatialAudio: Bool
    ) -> [PlaybackStallCandidate] {
        var bestByKey: [PlaybackStallBlacklistKey: PlaybackStallCandidate] = [:]
        var order: [PlaybackStallBlacklistKey] = []
        for candidate in candidates {
            let key = candidate.blacklistKey
            if let existing = bestByKey[key] {
                if isBetterSameKey(candidate, than: existing, preferSpatial: preferSpatialAudio) {
                    bestByKey[key] = candidate
                }
            } else {
                bestByKey[key] = candidate
                order.append(key)
            }
        }
        return order.compactMap { bestByKey[$0] }
    }

    private static func isBetterSameKey(
        _ lhs: PlaybackStallCandidate,
        than rhs: PlaybackStallCandidate,
        preferSpatial: Bool
    ) -> Bool {
        if lhs.isEncryptedSlow != rhs.isEncryptedSlow { return !lhs.isEncryptedSlow }
        let ls = qualityPreferenceScore(lhs.quality, preferSpatial: preferSpatial)
        let rs = qualityPreferenceScore(rhs.quality, preferSpatial: preferSpatial)
        if ls != rs { return ls > rs }
        if let le = lhs.probeElapsed, let re = rhs.probeElapsed, abs(le - re) > 0.05 {
            return le < re
        }
        return (lhs.estimatedBitrate ?? 0) > (rhs.estimatedBitrate ?? 0)
    }

    /// Ordering comparator for `max(by:)` among other-source candidates:
    /// highest quality first, then different provider family, then fast non-encrypted stream,
    /// then higher bitrate, then lower probe latency.
    private static func isWorseOtherSource(
        _ lhs: PlaybackStallCandidate,
        than rhs: PlaybackStallCandidate,
        currentSource: PlaybackStallSourceID,
        preferSpatial: Bool
    ) -> Bool {
        let ls = qualityPreferenceScore(lhs.quality, preferSpatial: preferSpatial)
        let rs = qualityPreferenceScore(rhs.quality, preferSpatial: preferSpatial)
        if ls != rs { return ls < rs }

        let lDiffFamily = lhs.source.providerFamilyKey != currentSource.providerFamilyKey
        let rDiffFamily = rhs.source.providerFamilyKey != currentSource.providerFamilyKey
        if lDiffFamily != rDiffFamily { return !lDiffFamily && rDiffFamily }

        if lhs.isEncryptedSlow != rhs.isEncryptedSlow { return lhs.isEncryptedSlow && !rhs.isEncryptedSlow }

        let lb = lhs.estimatedBitrate ?? 0
        let rb = rhs.estimatedBitrate ?? 0
        if lb != rb { return lb < rb }

        let le = lhs.probeElapsed ?? .infinity
        let re = rhs.probeElapsed ?? .infinity
        if le != re { return le > re }
        return false
    }

    /// Ordering comparator for `max(by:)` among lower tiers on the same source:
    /// highest tier below current first, then higher bitrate, then non-encrypted, then lower latency.
    private static func isWorseLowerTier(
        _ lhs: PlaybackStallCandidate,
        than rhs: PlaybackStallCandidate
    ) -> Bool {
        let lr = DownloadSourceSearch.rank(lhs.quality)
        let rr = DownloadSourceSearch.rank(rhs.quality)
        if lr != rr { return lr < rr }

        let lb = lhs.estimatedBitrate ?? 0
        let rb = rhs.estimatedBitrate ?? 0
        if lb != rb { return lb < rb }

        if lhs.isEncryptedSlow != rhs.isEncryptedSlow { return lhs.isEncryptedSlow && !rhs.isEncryptedSlow }

        let le = lhs.probeElapsed ?? .infinity
        let re = rhs.probeElapsed ?? .infinity
        if le != re { return le > re }
        return false
    }
}
