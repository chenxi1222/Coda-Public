import Foundation

/// Metadata belongs to the recording found in that provider's catalog. Missing
/// fields remain missing: the current track's album must never fill a search hit.
struct LyricsCandidate {
    let source: LyricsSource
    let id: String
    let title: String
    let artists: [String]
    let album: String?
    let duration: TimeInterval?
    let response: LyricResponse
    /// Found by the track's own id in that catalog (Netease id, QQ mid, Qishui
    /// track id, Kugou hash), so its recording identity is certain.
    var matchedByID = false
}

struct LyricsSelection {
    let source: LyricsSource
    let response: LyricResponse

    /// Deterministic digest of supplemental/merged credits for update change detection
    /// (ensures late-arriving same-recording credits still trigger `onUpdate` even when
    /// the winning lyric source itself stays unchanged).
    var supplementalCreditSignature: String {
        (response.supplementalCredits ?? [])
            .map { "\($0.time.map { String(format: "%.3f", $0) } ?? "nil")|\($0.text)" }
            .joined(separator: "\n")
    }
}

/// Picks the lyrics for a track: which provider's hit is the same recording
/// (`RecordingMatcher` with the `.lyrics` policy) and whose lyrics are best.
enum LyricsMatching {
    /// Whether a catalog title names the track's song and recording.
    static func titleMatch(_ title: String, track: Track) -> RecordingMatcher.TitleMatch? {
        RecordingMatcher.titleMatch(title, target: RecordingTarget(track: track))
    }

    /// Whether the track's main artist is credited, by name or catalog alias.
    static func artistMatches(_ artists: [String], track: Track) -> Bool {
        RecordingMatcher.creditsMainArtist(artists, target: RecordingTarget(track: track))
    }

    /// How closely a hit's metadata names the track's recording; nil when it
    /// does not. `instrumental` is nil while a provider pre-filters hits whose
    /// lyrics are not yet known.
    static func metadataScore(title: String, artists: [String], album: String?,
                              duration: TimeInterval?, track: Track, instrumental: Bool? = nil) -> Double? {
        RecordingMatcher.score(title: title, artists: artists, album: album, duration: duration,
                               target: RecordingTarget(track: track), policy: .lyrics, instrumental: instrumental)
    }

    struct ScoredCandidate {
        let candidate: LyricsCandidate
        let score: Double
        let instrumental: Bool
    }

    private static func evaluateQuality(_ response: LyricResponse, duration: TimeInterval, track: Track? = nil) -> (quality: Double?, instrumental: Bool) {
        let parsed = LyricsParser.parse(response, track: track, includeAnnotations: false)
        let instrumental = response.pureMusic == true || parsed.isInstrumental
        if parsed.isInstrumental { return (0, instrumental) }
        // Credit lines are already removed by the parser.
        let lines = parsed.lines.filter { !$0.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
        guard !lines.isEmpty else { return (nil, instrumental) }
        var previous: TimeInterval = -1
        for line in lines {
            guard line.time.isFinite, line.time >= 0, line.time >= previous,
                  duration <= 0 || line.time <= duration + 10 else { return (nil, instrumental) }
            previous = line.time
        }
        let timed = lines.filter { line in
            guard let words = line.words, words.count > 1 else { return false }
            var end = line.time
            for word in words {
                guard word.start.isFinite, word.duration.isFinite, word.duration > 0,
                      word.start >= end - 0.05, duration <= 0 || word.end <= duration + 10 else { return false }
                end = word.end
            }
            return RecordingMatcher.normalized(words.map(\.text).joined()) == RecordingMatcher.normalized(line.text)
        }.count
        let wordBonus = 24 * Double(timed) / Double(lines.count)
        let translated = lines.filter { $0.translation?.isEmpty == false }.count
        return (wordBonus + 2 * Double(translated) / Double(lines.count), instrumental)
    }

    /// Score real word coverage rather than trusting a provider's format label.
    static func qualityScore(_ response: LyricResponse, duration: TimeInterval, track: Track? = nil) -> Double? {
        evaluateQuality(response, duration: duration, track: track).quality
    }

    static func isInstrumental(_ candidate: LyricsCandidate) -> Bool {
        candidate.response.pureMusic == true || LyricsParser.parse(candidate.response, includeAnnotations: false).isInstrumental
    }

    static func evaluate(_ candidate: LyricsCandidate, for track: Track) -> ScoredCandidate? {
        guard candidate.source != .automatic else { return nil }
        let evaluated = evaluateQuality(candidate.response, duration: track.duration, track: track)
        guard let quality = evaluated.quality else { return nil }
        // AMLL TTML is reviewed by hand and carries vocalists and background
        // vocals no other source has; it wins over equally matched platforms.
        let curated: Double = candidate.response.ttml != nil ? 4 : 0
        if candidate.matchedByID {
            return ScoredCandidate(candidate: candidate, score: 100 + quality + curated, instrumental: evaluated.instrumental)
        }
        guard let metadata = metadataScore(title: candidate.title, artists: candidate.artists, album: candidate.album,
                                           duration: candidate.duration, track: track,
                                           instrumental: evaluated.instrumental) else { return nil }
        return ScoredCandidate(candidate: candidate, score: metadata + quality + curated, instrumental: evaluated.instrumental)
    }

    static func score(_ candidate: LyricsCandidate, for track: Track) -> Double? {
        evaluate(candidate, for: track)?.score
    }

    /// Each platform reports instrumentals its own way; providers translate
    /// that into `pureMusic`. A catalog that knows the track by id has the
    /// final word. Otherwise matched candidates vote: instrumental only when
    /// none of them has real lyrics, since an instrumental flag on a
    /// mismatched recording (an accompaniment upload) is the likelier error.
    static func best(_ candidates: [LyricsCandidate], for track: Track,
                     preferredOrder: [LyricsSource] = LyricsSource.providers,
                     honorPreferredOrder: Bool = false) -> LyricsSelection? {
        bestScored(candidates.compactMap { evaluate($0, for: track) },
                   preferredOrder: preferredOrder, honorPreferredOrder: honorPreferredOrder)
    }

    static func bestScored(_ scored: [ScoredCandidate],
                           preferredOrder: [LyricsSource] = LyricsSource.providers,
                           honorPreferredOrder: Bool = false) -> LyricsSelection? {
        if let native = scored.first(where: { $0.candidate.matchedByID && $0.instrumental }) {
            return LyricsSelection(source: native.candidate.source, response: native.candidate.response)
        }
        // Custom lyrics order: earlier sources get a ranking bonus so the
        // user's drag order genuinely steers automatic selection, while a
        // clearly better match from a later source can still win.
        func effectiveScore(_ item: ScoredCandidate) -> Double {
            guard honorPreferredOrder, !item.instrumental,
                  let rank = preferredOrder.firstIndex(of: item.candidate.source) else {
                return item.score
            }
            return item.score + Double(max(0, preferredOrder.count - rank)) * 6.0
        }
        let ranked = scored.sorted { lhs, rhs in
            let leftScore = effectiveScore(lhs)
            let rightScore = effectiveScore(rhs)
            if leftScore != rightScore { return leftScore > rightScore }
            let left = preferredOrder.firstIndex(of: lhs.candidate.source) ?? preferredOrder.count
            let right = preferredOrder.firstIndex(of: rhs.candidate.source) ?? preferredOrder.count
            if left != right { return left < right }
            if lhs.candidate.source.rawValue != rhs.candidate.source.rawValue {
                return lhs.candidate.source.rawValue < rhs.candidate.source.rawValue
            }
            return lhs.candidate.id < rhs.candidate.id
        }
        guard let chosen = ranked.first(where: { !$0.instrumental }) ?? ranked.first else { return nil }
        if chosen.instrumental {
            return LyricsSelection(source: chosen.candidate.source, response: chosen.candidate.response)
        }
        let merged = mergingVerifiedCredits(
            into: chosen.candidate.response,
            from: ranked.filter { !$0.instrumental && !($0.candidate.source == chosen.candidate.source && $0.candidate.id == chosen.candidate.id) }.map(\.candidate),
            track: track
        )
        return LyricsSelection(source: chosen.candidate.source, response: merged)
    }

    /// Collects authored credits from all verified same-recording candidates (in canonical
    /// score/provider order, independent of network arrival order) and attaches missing
    /// credits to the winning sung response without altering the winner's sung body or
    /// verbatim word timings.
    private static func mergingVerifiedCredits(
        into winner: LyricResponse,
        from donors: [LyricsCandidate],
        track: Track
    ) -> LyricResponse {
        guard !donors.isEmpty else { return winner }
        let winnerParsed = LyricsParser.parse(winner, track: track, includeAnnotations: false)
        var accepted: [(roleKey: String, value: String)] = winnerParsed.credits.map {
            (LyricsParser.canonicalCreditRoleKey($0.role), $0.value)
        }
        var supplements = winner.supplementalCredits ?? []
        var addedAny = false

        for donor in donors {
            let donorParsed = LyricsParser.parse(donor.response, track: track, includeAnnotations: false)
            guard !donorParsed.isInstrumental, !donorParsed.lines.isEmpty,
                  donorParsed.credits.count == donorParsed.creditLines.count else { continue }
            for (credit, creditLine) in zip(donorParsed.credits, donorParsed.creditLines) {
                let roleKey = LyricsParser.canonicalCreditRoleKey(credit.role)
                if accepted.contains(where: {
                    $0.roleKey == roleKey && LyricsParser.areCreditValuesEquivalent($0.value, credit.value)
                }) {
                    continue
                }
                accepted.append((roleKey, credit.value))
                let validTime: TimeInterval? = creditLine.time >= 0 && creditLine.time.isFinite ? creditLine.time : nil
                supplements.append(LyricCreditSupplement(
                    time: validTime,
                    duration: creditLine.duration,
                    text: creditLine.text,
                    syllables: creditLine.syllables.isEmpty ? nil : creditLine.syllables
                ))
                addedAny = true
            }
        }
        guard addedAny else { return winner }
        var copy = winner
        copy.supplementalCredits = supplements
        return copy
    }
}

/// Only successful automatic matches are cached, by full track metadata. Manual
/// selection always makes a fresh request; errors never poison later retries.
actor LyricsSelectionCache {
    static let shared = LyricsSelectionCache()
    typealias Entry = (selection: LyricsSelection, checks: [LyricsSource: Bool])
    private var entries: [Track: (date: Date, entry: Entry)] = [:]

    func value(for track: Track) -> Entry? {
        guard let cached = entries[track], Date().timeIntervalSince(cached.date) < 900 else {
            entries[track] = nil
            return nil
        }
        return cached.entry
    }

    func store(_ selection: LyricsSelection, checks: [LyricsSource: Bool] = [:], for track: Track) {
        if entries.count >= 40, let oldest = entries.min(by: { $0.value.date < $1.value.date })?.key {
            entries[oldest] = nil
        }
        entries[track] = (Date(), (selection, checks))
    }

    func clear() {
        entries.removeAll()
    }
}

/// Which providers an automatic search found lyrics in, kept with the cached
/// selection so a cache hit can grey out the same menu items.
actor LyricsSourceChecks {
    private(set) var values: [LyricsSource: Bool] = [:]
    func record(_ source: LyricsSource, _ hasLyrics: Bool) { values[source] = hasLyrics }
}
