import Foundation

/// One timed word (or short run) inside a verbatim (yrc) lyric line.
struct LyricWord: Hashable {
    let text: String
    let start: TimeInterval
    let duration: TimeInterval
    var end: TimeInterval { start + duration }
}

struct LyricLine: Identifiable, Hashable {
    let id: Int
    let time: TimeInterval
    let text: String
    var translation: String?
    var romaji: String?
    /// Base text split so each reading sits over the kanji it belongs to.
    /// Nil when there is nothing to annotate.
    var furigana: [RubySegment]?
    /// Per-word timings for karaoke highlighting; nil when only line-level
    /// (lrc) timing is available.
    var words: [LyricWord]?
    /// Background vocals sung alongside this line (TTML `x-bg`), shown
    /// smaller under the main text.
    var background: LyricBackground?
    /// Vocalist identity & side alignment from TTML `ttm:agent` or LRC/YRC duet
    /// tags. `.flipped` aligns the row to the trailing edge (Apple Music style).
    var agent: LyricAgent?
    /// True when this row is a display-fused credit line (作词/作曲/歌手等)
    /// rather than a sung vocal line. Always false on pure `ParsedLyrics.lines`.
    var isCredit: Bool = false
    /// Stable identity preserved across same-track lyric refreshes so SwiftUI
    /// scroll anchoring never jumps when credits arrive or toggle.
    var stableID: String? = nil

    var isTrailingAligned: Bool {
        agent?.alignment == .flipped
    }

    var stableRowID: String {
        stableID ?? "line:\(id):\(time.bitPattern):\(text)"
    }
}

struct LyricBackground: Hashable {
    let text: String
    let words: [LyricWord]?
    let translation: String?

    /// The background part as a line of its own, for the shared renderer.
    func line(id: Int, time: TimeInterval, agent: LyricAgent? = nil) -> LyricLine {
        LyricLine(id: id, time: time, text: text, words: words, agent: agent)
    }
}

struct LyricCredit: Identifiable, Hashable, Sendable {
    let id: String
    let role: String
    let value: String
    let rawText: String

    var displayText: String {
        guard !role.isEmpty else { return value }
        let isASCII = role.unicodeScalars.allSatisfy(\.isASCII)
        if isASCII && role.lowercased().hasSuffix(" by") {
            return "\(role) \(value)"
        }
        return isASCII ? "\(role): \(value)" : "\(role)：\(value)"
    }
}

struct ParsedLyrics: Hashable {
    var lines: [LyricLine] = [] {
        didSet { updateAnnotationFlags() }
    }
    /// Songwriter / producer / studio credits extracted separately from `lines`
    /// and `timeline` so playback sync, Bluetooth/LockScreen/CarPlay/Widget/Folia
    /// lyrics, chorus detection, and share indices remain 100% pure sung lyrics.
    var credits: [LyricCredit] = []
    /// Full timed credit lines (preserving authored timestamps & verbatim syllables
    /// from YRC/QRC/KRC/LRC/TTML/supplements) fused seamlessly into flowing display
    /// lyrics when `SettingsManager.shared.showLyricsCredits` is enabled.
    var creditLines: [TimedLyricLine] = []
    /// Display-layer-only performer credit fallback derived from `track.artists` or
    /// `[ar:]` when authored credits do not name the current recording's vocalist.
    /// Never injected into raw LRC or pure `lines`.
    var fallbackPerformerCredit: LyricCredit? = nil
    /// Known track duration in seconds (when parsed with a `Track`), used to keep
    /// outro credits within audio bounds.
    var trackDuration: TimeInterval? = nil
    var isInstrumental = false
    var contributor: String?
    var translationContributor: String?
    var timeline: [TimedLyricLine]?
    private(set) var hasRomaji = false
    private(set) var hasTranslation = false

    init(
        lines: [LyricLine] = [],
        isInstrumental: Bool = false,
        contributor: String? = nil,
        translationContributor: String? = nil,
        timeline: [TimedLyricLine]? = nil
    ) {
        self.lines = lines
        self.isInstrumental = isInstrumental
        self.contributor = contributor
        self.translationContributor = translationContributor
        self.timeline = timeline
        updateAnnotationFlags()
    }

    private mutating func updateAnnotationFlags() {
        hasRomaji = lines.contains { line in
            guard let romaji = line.romaji else { return false }
            return !romaji.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }
        hasTranslation = lines.contains { line in
            guard let translation = line.translation else { return false }
            return !translation.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }
    }

    var synchronizedLines: [TimedLyricLine] {
        timeline ?? lines.map { line in
            TimedLyricLine(id: line.stableID ?? "coda:\(line.id)", time: line.time,
                timingKind: line.words == nil ? .lineSynchronized : .precise,
                text: line.text, syllables: (line.words ?? []).map {
                    LyricSyllable(text: $0.text, startTime: $0.start, endTime: $0.end)
                })
        }
    }

    var isEmpty: Bool { lines.isEmpty }

    /// Whether the PURE sung lines carry word-level timing (ignores credit-only words
    /// so enabling credits never shifts the 0.2s lead-time of line-synced verses).
    var hasSungWordTiming: Bool {
        lines.contains { !$0.isCredit && $0.words?.isEmpty == false }
    }

    /// Maps an index in a display `ParsedLyrics` (possibly containing credit rows)
    /// back to the corresponding index in pure sung `self.lines`. Returns `nil`
    /// when the tapped row is itself a credit line so sharing never selects a wrong verse.
    func pureSungIndex(forDisplayIndex displayIndex: Int, in display: ParsedLyrics) -> Int? {
        guard display.lines.indices.contains(displayIndex),
              !display.lines[displayIndex].isCredit,
              !lines.isEmpty else { return nil }
        var sungOffset = 0
        for idx in 0..<displayIndex where !display.lines[idx].isCredit {
            sungOffset += 1
        }
        return lines.indices.contains(sungOffset) ? sungOffset : nil
    }

    /// Returns a fused display copy merging timed credit lines (歌手/演唱/作词/作曲/编曲等)
    /// into the flowing lyric timeline in exact chronological order with identical
    /// typography, size, blur, highlight, and spring-cascade physics as sung lyrics.
    /// Leaves pure `lines` untouched for system/Bluetooth/LockScreen/Widget/Karaoke/Share consumers.
    func withFlowingCredits(enabled: Bool, duration: TimeInterval? = nil) -> ParsedLyrics {
        guard enabled, !isInstrumental, !lines.isEmpty else { return self }
        let baseTimeline = synchronizedLines
        guard baseTimeline.count == lines.count else { return self }

        var effectiveCredits = credits
        var effectiveCreditLines = creditLines
        if let fallback = fallbackPerformerCredit,
           !LyricsParser.hasCurrentPerformerCredit(in: effectiveCredits, matching: fallback) {
            effectiveCredits.insert(fallback, at: 0)
            let fallbackLine = TimedLyricLine(
                id: "credit:fallback:\(fallback.id)",
                time: -1,
                duration: nil,
                timingKind: .lineSynchronized,
                text: fallback.displayText,
                syllables: []
            )
            effectiveCreditLines.insert(fallbackLine, at: 0)
        }
        guard !effectiveCreditLines.isEmpty else { return self }

        let firstSungTime = baseTimeline.first?.time ?? 0
        let lastSungLine = baseTimeline.last!
        let lastSungTime = lastSungLine.time
        let effectiveDuration: TimeInterval? = {
            if let duration, duration.isFinite, duration > 0 { return duration }
            if let trackDuration, trackDuration.isFinite, trackDuration > 0 { return trackDuration }
            return nil
        }()

        var intro: [TimedLyricLine] = []
        var interlude: [TimedLyricLine] = []
        var outro: [TimedLyricLine] = []
        for credit in effectiveCreditLines {
            if credit.time < 0 || credit.time <= firstSungTime + 0.005 {
                intro.append(credit)
            } else if credit.time <= lastSungTime + 0.005 {
                interlude.append(credit)
            } else {
                outro.append(credit)
            }
        }
        let normalizedIntro = LyricsParser.normalizedIntroCreditLines(intro, beforeFirstSungTime: firstSungTime)
        let normalizedOutro = LyricsParser.normalizedOutroCreditLines(
            outro,
            afterLastSung: lastSungLine,
            trackDuration: effectiveDuration
        )

        var mergedTimeline: [TimedLyricLine] = []
        var mergedLines: [LyricLine] = []
        mergedTimeline.reserveCapacity(normalizedIntro.count + interlude.count + lines.count + normalizedOutro.count)
        mergedLines.reserveCapacity(normalizedIntro.count + interlude.count + lines.count + normalizedOutro.count)

        func appendCredit(_ credit: TimedLyricLine) {
            let nextID = mergedLines.count
            mergedTimeline.append(credit)
            mergedLines.append(LyricsParser.lyricLine(from: credit, id: nextID, isCredit: true))
        }

        func appendSung(at offset: Int) {
            let sungLine = lines[offset]
            let timelineItem = baseTimeline[offset]
            let nextID = mergedLines.count
            mergedTimeline.append(timelineItem)
            mergedLines.append(LyricLine(
                id: nextID,
                time: sungLine.time,
                text: sungLine.text,
                translation: sungLine.translation,
                romaji: sungLine.romaji,
                furigana: sungLine.furigana,
                words: sungLine.words,
                background: sungLine.background,
                agent: sungLine.agent,
                isCredit: false,
                stableID: sungLine.stableID ?? timelineItem.id
            ))
        }

        for credit in normalizedIntro {
            appendCredit(credit)
        }

        if interlude.isEmpty {
            for offset in lines.indices {
                appendSung(at: offset)
            }
        } else {
            let sortedInterlude = interlude.sorted { $0.time < $1.time }
            var interludeCursor = 0
            for offset in lines.indices {
                appendSung(at: offset)
                let currentSung = baseTimeline[offset]
                let nextSungTime = offset + 1 < baseTimeline.count ? baseTimeline[offset + 1].time : Double.greatestFiniteMagnitude
                let currentVocalEnd: TimeInterval = {
                    if currentSung.timingKind == .precise || !currentSung.syllables.isEmpty {
                        return max(
                            currentSung.syllables.map(\.endTime).max() ?? currentSung.time,
                            currentSung.time + (currentSung.duration ?? 0)
                        )
                    }
                    return currentSung.time + 0.3
                }()
                var slotCursor = currentVocalEnd
                while interludeCursor < sortedInterlude.count && sortedInterlude[interludeCursor].time < nextSungTime - 0.005 {
                    let rawCredit = sortedInterlude[interludeCursor]
                    interludeCursor += 1
                    let maxStart = nextSungTime - 0.1
                    let targetStart: TimeInterval
                    if rawCredit.time >= slotCursor && rawCredit.time <= maxStart {
                        targetStart = rawCredit.time
                    } else if slotCursor <= maxStart {
                        targetStart = slotCursor
                    } else {
                        targetStart = min(rawCredit.time, maxStart)
                    }
                    let nextBoundary = interludeCursor < sortedInterlude.count && sortedInterlude[interludeCursor].time < nextSungTime
                        ? min(nextSungTime, max(targetStart + 0.2, sortedInterlude[interludeCursor].time))
                        : nextSungTime
                    let clampedDur = max(0.15, min(rawCredit.duration ?? (nextBoundary - targetStart), nextBoundary - targetStart))
                    let adjusted = LyricsParser.shiftingCreditLine(rawCredit, to: targetStart, duration: clampedDur)
                    appendCredit(adjusted)
                    slotCursor = targetStart + 0.2
                }
            }
            while interludeCursor < sortedInterlude.count {
                appendCredit(sortedInterlude[interludeCursor])
                interludeCursor += 1
            }
        }

        for credit in normalizedOutro {
            appendCredit(credit)
        }

        var copy = self
        copy.credits = effectiveCredits
        copy.creditLines = normalizedIntro + interlude + normalizedOutro
        copy.timeline = mergedTimeline
        copy.lines = mergedLines
        return copy
    }

    /// The playback timeline handles lyric lookup, including overlapping vocals.
    func activeIndex(at time: TimeInterval) -> Int? {
        guard time.isFinite else { return nil }
        let native = synchronizedLines
        let position = LyricPlaybackTimeline.position(at: time, in: native)
        return native.firstIndex { $0.id == position.highlightedLyricID }
    }
}

// The timed lyric parser handles parsing and annotation alignment.
// This adapter only retains Coda's API response and Japanese-reading models.
enum LyricsParser {
    static func parseLRC(_ source: String) -> [(time: TimeInterval, text: String)] {
        TimedLyricParser.parseLRC(source).map { ($0.time, $0.text) }
    }

    static func parseYRC(_ source: String) -> [LyricLine] {
        TimedLyricParser.parseYRC(source).enumerated().map { index, line in
            adapt(line, id: index, wordTiming: true)
        }
    }

    static func lyricLine(from line: TimedLyricLine, id: Int, isCredit: Bool = false) -> LyricLine {
        adapt(line, id: id, wordTiming: true, isCredit: isCredit)
    }

    private static func adapt(_ line: TimedLyricLine, id: Int, wordTiming: Bool, isCredit: Bool = false) -> LyricLine {
        func words(_ syllables: [LyricSyllable]) -> [LyricWord]? {
            wordTiming && !syllables.isEmpty ? syllables.map {
                LyricWord(text: $0.text, start: $0.startTime, duration: $0.endTime - $0.startTime)
            } : nil
        }
        return LyricLine(id: id, time: line.time, text: line.text,
            translation: line.translation, romaji: line.romanization,
            words: words(line.syllables),
            background: line.backgroundVocal.map {
                LyricBackground(text: $0.text, words: words($0.syllables), translation: $0.translation)
            },
            agent: line.agent,
            isCredit: isCredit,
            stableID: line.id)
    }

    /// Credit and notice lines ("作词：X", "Producer: Y", "Lyrics by Z",
    /// copyright notices) are not sung, so only the lyric body is shown.
    /// A colon line counts only when its label names a credit role: duet
    /// labels such as "男：" or "合：" are sung parts and stay.
    static func isCredit(_ text: String) -> Bool {
        let line = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if creditNotices.contains(where: line.contains) { return true }
        if line.range(of: #"^(lyrics?|music|words|composed|written|arranged|produced|mixed|mastered|recorded)\s+by\s+\S"#,
                      options: [.regularExpression, .caseInsensitive]) != nil { return true }
        guard let colon = line.firstIndex(where: { $0 == ":" || $0 == "：" }) else { return false }
        let body = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
        return !body.isEmpty && isCreditRole(String(line[..<colon]))
    }

    /// Also consulted by the duet parser, so a credit label is never mistaken
    /// for a singer and stripped off, which would leave the bare name behind.
    static func isCreditRole(_ label: String) -> Bool {
        let head = label.lowercased().filter { !$0.isWhitespace }
        guard !head.isEmpty, head.count <= 24 else { return false }
        if exactCreditRoles.contains(head) || creditRoles.contains(where: { head.contains($0) }) {
            return true
        }
        let parts = head.split(whereSeparator: { "/／、&+·".contains($0) }).map(String.init)
        return parts.count >= 2 && parts.allSatisfy {
            exactCreditRoles.contains($0) || creditRoles.contains(where: $0.contains)
        }
    }

    private static let creditNotices = ["未经许可", "未经授权", "未经著作权人", "著作权", "版权所有", "未經許可", "未經授權", "著作權", "版權所有"]
    private static let exactCreditRoles: Set<String> = ["词", "詞", "曲", "鼓", "op", "sp"]
    private static let creditRoles = [
        "作词", "作詞", "作曲", "填词", "填詞", "词曲", "詞曲", "编曲", "編曲", "编配", "編配", "编写", "編寫",
        "制作", "製作", "监制", "監製", "监棚", "監棚", "出品", "混音", "缩混", "縮混",
        "母带", "母帶", "录音", "錄音", "吉他", "贝斯", "貝斯", "键盘", "鍵盤", "弦乐", "弦樂", "钢琴", "鋼琴",
        "演奏", "发行", "發行", "宣传", "宣傳", "策划", "策劃", "统筹", "統籌",
        "经纪", "經紀", "文案", "助理", "厂牌", "廠牌", "设计", "設計", "版权", "版權", "企划", "企劃",
        "出版", "工程", "演唱", "歌手", "原唱", "翻唱", "主唱", "独唱", "獨唱", "配唱", "和声", "和聲", "合声", "合聲",
        "伴唱", "作者", "音乐总监", "音樂總監", "乐器", "樂器", "调音", "調音", "修音",
        "lyric", "compos", "writer", "arrang", "produc", "mix", "master", "record",
        "engineer", "publish", "label", "guitar", "bass", "drum", "keyboard", "piano", "string",
        "vocal", "artist", "singer", "perform", "backing", "harmon", "studio", "copyright", "credit",
    ]

    private static let duetMarkerLabels: Set<String> = [
        "男", "女", "合", "众", "眾", "男声", "男聲", "女声", "女聲", "合唱", "全体", "全體", "齐", "齊"
    ]

    /// QQ Music and Kugou open with a "歌名 - 歌手" line. Only an opening line
    /// made of the track's own title and primary artist, joined by a dash,
    /// counts, so a sung line that merely mentions the title stays.
    static func isTitleHeader(_ text: String, track: Track) -> Bool {
        guard text.contains(where: { "-—–－".contains($0) }) else { return false }
        let key = RecordingMatcher.normalized(text)
        let title = RecordingMatcher.normalized(track.name)
        let artists = track.artists.map { RecordingMatcher.normalized($0.name) }.filter { !$0.isEmpty }
        guard !title.isEmpty, let primary = artists.first,
              key.count <= title.count + artists.reduce(0, { $0 + $1.count }) + 12 else { return false }
        return (key.hasPrefix(title) && key.dropFirst(title.count).contains(primary))
            || (key.hasPrefix(primary) && key.hasSuffix(title))
    }

    private static func normalizedLabelToken(_ label: String) -> String {
        label.trimmingCharacters(in: .whitespacesAndNewlines)
            .folding(options: [.caseInsensitive, .widthInsensitive], locale: .current)
            .replacingOccurrences(of: " ", with: "")
    }

    /// Identifies labels that represent duet vocalists (standard markers like 男/女/合,
    /// repeated non-credit singer labels like 小甲/小乙 across the song, or the track's
    /// own artist names) so credit-block chaining NEVER swallows sung duet verses.
    private static func protectedDuetLabels(
        in lines: [(time: TimeInterval, text: String)],
        track: Track?
    ) -> Set<String> {
        var protected = Set(duetMarkerLabels.map(normalizedLabelToken))
        if let track {
            for artist in track.artists {
                let token = normalizedLabelToken(artist.name)
                if !token.isEmpty, !isCreditRole(artist.name) {
                    protected.insert(token)
                }
            }
        }
        var labelCounts: [String: Int] = [:]
        for entry in lines {
            let trimmed = entry.text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !creditNotices.contains(where: trimmed.contains),
                  let colon = trimmed.firstIndex(where: { $0 == ":" || $0 == "：" }) else { continue }
            let rawLabel = String(trimmed[..<colon]).trimmingCharacters(in: .whitespaces)
            let body = trimmed[trimmed.index(after: colon)...].trimmingCharacters(in: .whitespaces)
            guard !rawLabel.isEmpty, !body.isEmpty, rawLabel.count <= 24, !isCreditRole(rawLabel) else { continue }
            let token = normalizedLabelToken(rawLabel)
            guard !token.isEmpty else { continue }
            labelCounts[token, default: 0] += 1
        }
        // Any non-credit label appearing 2+ times across the song is a recurring singer/duet part,
        // never a one-off production/instrument credit role.
        for (token, count) in labelCounts where count >= 2 {
            protected.insert(token)
        }
        return protected
    }

    /// Indices of credit lines. Besides lines `isCredit` recognises, a credit
    /// block also carries roles no keyword list can cover ("音乐总监：X",
    /// "爱尔兰风笛 : Y"). Providers write such a block as "label：name" lines a
    /// few seconds apart (Netease 1 s; QQ Music under 3 s, even in QRC), so
    /// every colon line chained to a recognised credit within that gap goes —
    /// EXCEPT protected duet vocalist labels (男/女/合, repeated singer names,
    /// or track artist prefixes), which are sung verses and ALWAYS stay.
    static func creditIndices(_ lines: [(time: TimeInterval, text: String)], track: Track? = nil) -> Set<Int> {
        let maximumGap: TimeInterval = 5
        let protectedLabels = protectedDuetLabels(in: lines, track: track)
        func isLabelledCreditCandidate(_ text: String) -> Bool {
            guard let colon = text.firstIndex(where: { $0 == ":" || $0 == "：" }) else { return false }
            let label = String(text[..<colon]).trimmingCharacters(in: .whitespaces)
            let body = text[text.index(after: colon)...].trimmingCharacters(in: .whitespaces)
            guard !body.isEmpty, (2...24).contains(label.count) || isCreditRole(label) else { return false }
            let token = normalizedLabelToken(label)
            if protectedLabels.contains(token) { return false }
            return true
        }
        var drop = Set(lines.indices.filter { isCredit(lines[$0].text) })
        for seed in drop.sorted() {
            for step in [-1, 1] {
                var previous = seed, next = seed + step
                while lines.indices.contains(next), abs(lines[next].time - lines[previous].time) <= maximumGap,
                      drop.contains(next) || isLabelledCreditCandidate(lines[next].text) {
                    drop.insert(next)
                    previous = next
                    next += step
                }
            }
        }
        return drop
    }

    private struct CreditCandidate {
        let time: TimeInterval?
        let duration: TimeInterval?
        let rawText: String
        let syllables: [LyricSyllable]
        let timingKind: LyricLineTimingKind
    }

    /// Credits leave the raw LRC before the duet parser runs; otherwise it
    /// reads an unknown role as a singer and leaves the bare name behind.
    static func removingCredits(fromLRC source: String, track: Track? = nil) -> String {
        extractingTimedCredits(fromLRC: source, track: track).cleaned
    }

    static func extractingCredits(fromLRC source: String, track: Track? = nil) -> (cleaned: String, credits: [String]) {
        let result = extractingTimedCredits(fromLRC: source, track: track)
        return (result.cleaned, result.credits.map(\.rawText))
    }

    /// Extracts timed credit lines from an LRC payload into codable `LyricCreditSupplement`
    /// items (used by dual-format plugins like KRC+LRC without mixing two sung lyric bodies).
    static func extractSupplementCredits(fromLRC source: String, track: Track? = nil) -> [LyricCreditSupplement] {
        let extracted = extractingTimedCredits(fromLRC: source, track: track).credits
        var supplements = extracted.compactMap { candidate -> LyricCreditSupplement? in
            guard makeCredit(from: candidate.rawText, track: track) != nil else { return nil }
            return LyricCreditSupplement(
                time: candidate.time,
                duration: candidate.duration,
                text: candidate.rawText,
                syllables: candidate.syllables.isEmpty ? nil : candidate.syllables
            )
        }
        if supplements.isEmpty, let ar = extractLRCMetadataArtist(from: source) {
            supplements.append(LyricCreditSupplement(time: nil, duration: nil, text: "歌手：\(ar)", syllables: nil))
        }
        return supplements
    }

    private static func extractingTimedCredits(fromLRC source: String, track: Track? = nil) -> (cleaned: String, credits: [CreditCandidate]) {
        let lines = source.components(separatedBy: .newlines)
        let timed = lines.indices.compactMap { index -> (index: Int, time: TimeInterval, text: String)? in
            let line = lines[index]
            guard let stamp = line.range(of: #"^\s*\[\d+:\d+(\.\d+)?\]"#, options: .regularExpression) else { return nil }
            let parts = line[stamp].trimmingCharacters(in: CharacterSet(charactersIn: " []")).split(separator: ":")
            let text = line.replacingOccurrences(of: #"^(\s*\[[^\]]*\])+"#, with: "", options: .regularExpression)
                .trimmingCharacters(in: .whitespaces)
            guard parts.count == 2, let minutes = Double(parts[0]), let seconds = Double(parts[1]), !text.isEmpty else { return nil }
            return (index, minutes * 60 + seconds, text)
        }
        let dropTimedIndices = creditIndices(timed.map { ($0.time, $0.text) }, track: track)
        let dropLineIndices = Set(dropTimedIndices.map { timed[$0].index })
        let extracted = dropTimedIndices.sorted().map { idx in
            CreditCandidate(
                time: timed[idx].time,
                duration: nil,
                rawText: timed[idx].text,
                syllables: [],
                timingKind: .lineSynchronized
            )
        }
        let cleaned = lines.indices.filter { !dropLineIndices.contains($0) }.map { lines[$0] }.joined(separator: "\n")
        return (cleaned, extracted)
    }

    private static let placeholderArtistTokens: Set<String> = [
        "无", "暂无", "未知", "未知歌手", "未知艺人", "unknown", "unknown artist", "none", "n/a", "-", "—", "/"
    ]

    private static func extractLRCMetadataArtist(from source: String) -> String? {
        guard !source.isEmpty else { return nil }
        for rawLine in source.components(separatedBy: .newlines) {
            let trimmed = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
            guard let match = trimmed.firstMatch(of: #/^\[ar\s*[:：]\s*([^\]]+)\]\s*$/#) else { continue }
            let artist = String(match.output.1).trimmingCharacters(in: .whitespacesAndNewlines)
            guard !artist.isEmpty, !placeholderArtistTokens.contains(artist.lowercased()) else { continue }
            return artist
        }
        return nil
    }

    private static func buildFallbackPerformerCredit(track: Track?, rawLRC: String) -> LyricCredit? {
        if let track {
            var seen: Set<String> = []
            var names: [String] = []
            for artist in track.artists {
                let name = artist.name.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !name.isEmpty else { continue }
                let lower = name.lowercased()
                guard !placeholderArtistTokens.contains(lower) else { continue }
                let norm = normalizedLabelToken(name)
                if seen.insert(norm).inserted {
                    names.append(name)
                }
            }
            if !names.isEmpty {
                let joined = names.joined(separator: "、")
                return LyricCredit(id: "演唱:\(joined.lowercased())", role: "歌手", value: joined, rawText: "歌手：\(joined)")
            }
        }
        if let ar = extractLRCMetadataArtist(from: rawLRC) {
            return LyricCredit(id: "演唱:\(ar.lowercased())", role: "歌手", value: ar, rawText: "歌手：\(ar)")
        }
        return nil
    }

    static func hasCurrentPerformerCredit(in credits: [LyricCredit], matching fallback: LyricCredit) -> Bool {
        let fallbackNorm = normalizedLabelToken(fallback.value)
        for credit in credits {
            let key = canonicalCreditRoleKey(credit.role)
            if key == "演唱" || key == "翻唱" {
                return true
            }
            if key == "原唱" && normalizedLabelToken(credit.value) == fallbackNorm {
                return true
            }
        }
        return false
    }

    private struct YRCJSONCreditLine: Decodable {
        struct Item: Decodable {
            let tx: String?
        }
        let t: Int?
        let c: [Item]?
    }

    private static func extractYRCJSONCredits(from yrcSource: String) -> [CreditCandidate] {
        guard !yrcSource.isEmpty else { return [] }
        return yrcSource.components(separatedBy: .newlines).compactMap { rawLine -> CreditCandidate? in
            let trimmed = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
            guard trimmed.hasPrefix("{"),
                  let data = trimmed.data(using: .utf8),
                  let decoded = try? JSONDecoder().decode(YRCJSONCreditLine.self, from: data),
                  let items = decoded.c else { return nil }
            let joined = items.compactMap(\.tx).joined().trimmingCharacters(in: .whitespacesAndNewlines)
            guard !joined.isEmpty else { return nil }
            let time: TimeInterval? = decoded.t.map { TimeInterval($0) / 1_000 }
            return CreditCandidate(
                time: time,
                duration: nil,
                rawText: joined,
                syllables: [],
                timingKind: .lineSynchronized
            )
        }
    }

    private static func extractTTMLMetadataCredits(from root: TTMLNode?) -> [CreditCandidate] {
        guard let root else { return [] }
        let meta = TTMLDocument.metadata(in: root)
        let mappings: [(keys: [String], label: String)] = [
            (["lyricist", "lyricists", "writer", "writers", "songwriter", "songwriters", "作词"], "作词"),
            (["composer", "composers", "作曲"], "作曲"),
            (["arranger", "arrangers", "编曲"], "编曲"),
            (["producer", "producers", "制作人"], "制作人"),
        ]
        var results: [CreditCandidate] = []
        for mapping in mappings {
            var values: [String] = []
            for key in mapping.keys {
                if let entries = meta[key] {
                    values.append(contentsOf: entries)
                }
            }
            let cleaned = values
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty }
            if !cleaned.isEmpty {
                var seen: Set<String> = []
                let unique = cleaned.filter { seen.insert($0.lowercased()).inserted }
                results.append(CreditCandidate(
                    time: nil,
                    duration: nil,
                    rawText: "\(mapping.label)：\(unique.joined(separator: " / "))",
                    syllables: [],
                    timingKind: .lineSynchronized
                ))
            }
        }
        return results
    }

    private static let excludedDisplayCreditRoles: Set<String> = [
        "op", "sp", "op/sp", "版权", "版權", "出版", "发行", "發行", "企划", "企劃",
        "宣传", "宣傳", "经纪", "經紀", "厂牌", "廠牌", "publish", "label", "copyright"
    ]

    static func canonicalCreditRoleKey(_ role: String) -> String {
        let trimmed = role.trimmingCharacters(in: .whitespacesAndNewlines)
        // Strip bilingual English suffix after a CJK role label (e.g. "词 Lyrics by" -> "词",
        // "制作人 Produced by" -> "制作人", "主唱录音 Vocal Recorded by" -> "主唱录音").
        let strippedBilingual: String = {
            guard let range = trimmed.range(
                of: #"^([\p{Han}]+(?:\s*[\p{Han}]+)*)\s+[A-Za-z][A-Za-z0-9\s/&\-]*$"#,
                options: .regularExpression
            ) else { return trimmed }
            let prefix = trimmed[range]
            if let firstASCII = prefix.firstIndex(where: { $0.isASCII && $0.isLetter }) {
                let cjkHead = prefix[..<firstASCII].trimmingCharacters(in: .whitespaces)
                if !cjkHead.isEmpty { return cjkHead }
            }
            return trimmed
        }()
        let compact = strippedBilingual.lowercased().filter { !$0.isWhitespace }
        switch compact {
        case "词", "詞", "填词", "填詞", "作词", "作詞", "lyric", "lyrics", "lyricist", "lyricists", "lyricsby", "words", "wordsby", "writtenby":
            return "作词"
        case "曲", "作曲", "composer", "composers", "composedby", "music", "musicby":
            return "作曲"
        case "编曲", "編曲", "arranger", "arrangers", "arrangedby", "musicarrangedby":
            return "编曲"
        case "制作", "製作", "制作人", "製作人", "producer", "producers", "producedby":
            return "制作人"
        case "演唱", "歌手", "主唱", "演唱者", "独唱", "獨唱", "artist", "singer", "vocal", "vocals", "performer", "performedby":
            return "演唱"
        case "原唱":
            return "原唱"
        case "翻唱":
            return "翻唱"
        case "和声", "和聲", "合声", "合聲", "伴唱", "backingvocal", "backingvocals":
            return "和声"
        case "混音", "缩混", "縮混", "mix", "mixing", "mixedby":
            return "混音"
        case "母带", "母帶", "master", "mastering", "masteredby":
            return "母带"
        case "录音", "錄音", "record", "recording", "recordedby":
            return "录音"
        case "主唱录音", "主唱錄音", "vocalrecordedby", "vocalrecording":
            return "主唱录音"
        case "弦乐录音", "弦樂錄音", "stringsrecordedby", "stringrecording":
            return "弦乐录音"
        case "乐器录音", "樂器錄音", "instrumentrecordedby", "instrumentsrecordedby":
            return "乐器录音"
        case "弦乐监制", "弦樂監製", "stringsdirectedby":
            return "弦乐监制"
        case "音乐编辑", "音樂編輯", "musiceditedby":
            return "音乐编辑"
        case "制作统筹", "製作統籌", "coordinatedby":
            return "制作统筹"
        case "鼓", "drum", "drums", "drumsby":
            return "鼓"
        case "贝斯", "貝斯", "bass", "bassby":
            return "贝斯"
        case "吉他", "guitar", "guitars", "guitarsby":
            return "吉他"
        case "钢琴", "鋼琴", "piano", "pianoby":
            return "钢琴"
        case "弦乐", "弦樂", "string", "strings", "stringsby":
            return "弦乐"
        case "键盘", "鍵盤", "keyboard", "keyboards", "keyboardsby":
            return "键盘"
        default:
            return compact
        }
    }

    /// Splits a credit value into normalized person/entity tokens plus optional `@studio` tag
    /// so separator/order differences (`/` vs `、` vs `,`, `A/B` vs `B, A`) deduplicate reliably.
    static func canonicalCreditValueParts(_ value: String) -> (tokens: [String], studio: String) {
        let folded = value.folding(options: [.caseInsensitive, .widthInsensitive], locale: .current)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let peoplePart: String
        let studioPart: String
        if let atIdx = folded.firstIndex(of: "@") {
            peoplePart = String(folded[..<atIdx])
            studioPart = String(folded[atIdx...]).filter { !$0.isWhitespace }
        } else {
            peoplePart = folded
            studioPart = ""
        }
        let separators = CharacterSet(charactersIn: "/／、,，&+;")
        var seen: Set<String> = []
        let tokens = peoplePart
            .components(separatedBy: separators)
            .map { $0.filter { !$0.isWhitespace } }
            .filter { !$0.isEmpty && seen.insert($0).inserted }
            .sorted()
        return (tokens, studioPart)
    }

    /// True when two credit values under the SAME canonical role name the same people/entity,
    /// including separator differences, re-ordered co-writers, or truncated single-name fragments
    /// (e.g. `"JOHN FRUSCI"` vs `"Anthony Kiedis,Chad Smith,Flea,John Frusciante"`).
    static func areCreditValuesEquivalent(_ lhs: String, _ rhs: String) -> Bool {
        let a = canonicalCreditValueParts(lhs)
        let b = canonicalCreditValueParts(rhs)
        guard !a.tokens.isEmpty, !b.tokens.isEmpty else {
            return lhs.folding(options: [.caseInsensitive, .widthInsensitive], locale: .current)
                .filter { !$0.isWhitespace } == rhs.folding(options: [.caseInsensitive, .widthInsensitive], locale: .current)
                .filter { !$0.isWhitespace }
        }
        if a.tokens == b.tokens && (a.studio == b.studio || a.studio.isEmpty || b.studio.isEmpty) {
            return true
        }
        // Catch truncated/partial single-name duplicate when another source lists the full credits for the same role.
        if a.tokens.count == 1, let only = a.tokens.first, only.count >= 5,
           b.tokens.contains(where: { $0.hasPrefix(only) || only.hasPrefix($0) && $0.count >= 5 }) {
            return true
        }
        if b.tokens.count == 1, let only = b.tokens.first, only.count >= 5,
           a.tokens.contains(where: { $0.hasPrefix(only) || only.hasPrefix($0) && $0.count >= 5 }) {
            return true
        }
        return false
    }

    private static func creditValueRichness(_ value: String) -> Int {
        let parts = canonicalCreditValueParts(value)
        return parts.tokens.count * 100 + value.count
    }

    private static func rolePreferenceScore(_ role: String) -> Int {
        let isCJK = role.unicodeScalars.contains { !$0.isASCII }
        let isPureCJK = !role.isEmpty && role.unicodeScalars.allSatisfy { !$0.isASCII || CharacterSet.whitespaces.contains($0) }
        return (isPureCJK ? 200 : (isCJK ? 100 : 0)) + role.count
    }

    private static func makeCredit(from raw: String, track: Track?) -> LyricCredit? {
        let text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return nil }
        if creditNotices.contains(where: text.contains) { return nil }
        if ["纯音乐，请欣赏", "没有填词的纯音乐"].contains(where: text.contains) { return nil }
        if let track, isTitleHeader(text, track: track) { return nil }

        let role: String
        let value: String
        if let colon = text.firstIndex(where: { $0 == ":" || $0 == "：" }) {
            let rawRole = text[..<colon].trimmingCharacters(in: .whitespaces)
            let rawValue = text[text.index(after: colon)...].trimmingCharacters(in: .whitespaces)
            guard !rawRole.isEmpty, !rawValue.isEmpty else { return nil }
            let roleLower = rawRole.lowercased().filter { !$0.isWhitespace }
            if excludedDisplayCreditRoles.contains(roleLower)
                || excludedDisplayCreditRoles.contains(where: { $0.count >= 2 && roleLower.contains($0) && roleLower.count <= 8 }) {
                return nil
            }
            role = rawRole
            value = rawValue
        } else if let range = text.range(
            of: #"^(lyrics?|music|words|composed|written|arranged|produced|mixed|mastered|recorded)\s+by\s+"#,
            options: [.regularExpression, .caseInsensitive]
        ) {
            role = text[range].trimmingCharacters(in: .whitespaces)
            value = text[range.upperBound...].trimmingCharacters(in: .whitespaces)
            guard !value.isEmpty else { return nil }
        } else {
            return nil
        }

        let lowerValue = value.lowercased()
        guard !["无", "暂无", "none", "n/a", "-", "—", "/"].contains(lowerValue) else { return nil }

        let id = "\(canonicalCreditRoleKey(role)):\(lowerValue)"
        return LyricCredit(id: id, role: role, value: value, rawText: text)
    }

    private static func buildCreditsAndLines(
        from rawCandidates: [CreditCandidate],
        track: Track?
    ) -> (credits: [LyricCredit], lines: [TimedLyricLine]) {
        struct Entry {
            var roleKey: String
            var credit: LyricCredit
            var candidate: CreditCandidate
        }
        var entries: [Entry] = []

        for candidate in rawCandidates {
            guard let credit = makeCredit(from: candidate.rawText, track: track) else { continue }
            let roleKey = canonicalCreditRoleKey(credit.role)
            if let existingIdx = entries.firstIndex(where: {
                $0.roleKey == roleKey && areCreditValuesEquivalent($0.credit.value, credit.value)
            }) {
                let existing = entries[existingIdx]
                let newHasSyllables = !candidate.syllables.isEmpty
                let oldHasSyllables = !existing.candidate.syllables.isEmpty
                let newRichness = creditValueRichness(credit.value)
                let oldRichness = creditValueRichness(existing.credit.value)
                if newHasSyllables && !oldHasSyllables {
                    entries[existingIdx] = Entry(roleKey: roleKey, credit: credit, candidate: candidate)
                } else if newHasSyllables == oldHasSyllables {
                    // Prefer fuller value first (e.g. full co-writer list over truncated "JOHN FRUSCI"),
                    // then cleaner CJK role label ("作词" over "词 Lyrics by" / "Composed by"), preserving timing.
                    if newRichness > oldRichness + 10 {
                        let mergedCandidate = CreditCandidate(
                            time: existing.candidate.time ?? candidate.time,
                            duration: existing.candidate.duration ?? candidate.duration,
                            rawText: candidate.syllables.isEmpty ? credit.displayText : candidate.rawText,
                            syllables: candidate.syllables.isEmpty ? existing.candidate.syllables : candidate.syllables,
                            timingKind: candidate.syllables.isEmpty ? existing.candidate.timingKind : candidate.timingKind
                        )
                        entries[existingIdx] = Entry(roleKey: roleKey, credit: credit, candidate: mergedCandidate)
                    } else if newRichness >= oldRichness - 10,
                              rolePreferenceScore(credit.role) > rolePreferenceScore(existing.credit.role) {
                        let mergedCandidate = CreditCandidate(
                            time: existing.candidate.time ?? candidate.time,
                            duration: existing.candidate.duration ?? candidate.duration,
                            rawText: existing.candidate.syllables.isEmpty ? credit.displayText : existing.candidate.rawText,
                            syllables: existing.candidate.syllables,
                            timingKind: existing.candidate.timingKind
                        )
                        entries[existingIdx] = Entry(roleKey: roleKey, credit: credit, candidate: mergedCandidate)
                    } else if existing.candidate.time == nil, candidate.time != nil {
                        entries[existingIdx].candidate = CreditCandidate(
                            time: candidate.time,
                            duration: existing.candidate.duration ?? candidate.duration,
                            rawText: existing.candidate.rawText,
                            syllables: existing.candidate.syllables,
                            timingKind: existing.candidate.timingKind
                        )
                    }
                }
            } else {
                entries.append(Entry(roleKey: roleKey, credit: credit, candidate: candidate))
            }
        }

        let credits = entries.map(\.credit)
        let lines = entries.enumerated().map { offset, entry -> TimedLyricLine in
            let hasSyllables = !entry.candidate.syllables.isEmpty
            // Keep exact authored text when syllables exist so Core Text word-to-character
            // karaoke alignment stays 100% exact; otherwise normalize spacing & punctuation.
            let lineText = hasSyllables ? entry.candidate.rawText : entry.credit.displayText
            let rawTime = entry.candidate.time ?? -1
            return TimedLyricLine(
                id: "credit:\(offset):\(entry.credit.id)",
                time: rawTime,
                duration: entry.candidate.duration,
                timingKind: hasSyllables ? .precise : entry.candidate.timingKind,
                text: lineText,
                syllables: entry.candidate.syllables
            )
        }
        return (credits, lines)
    }

    /// Moves a credit line to `newStart` while shifting its authored word syllables
    /// by the exact same delta (and scaling inside `newDuration` if needed) so karaoke
    /// character timestamps always stay locked to the row's start time.
    static func shiftingCreditLine(
        _ line: TimedLyricLine,
        to newStart: TimeInterval,
        duration newDuration: TimeInterval?
    ) -> TimedLyricLine {
        guard !line.syllables.isEmpty, newStart >= 0 else {
            return TimedLyricLine(
                id: line.id,
                time: newStart,
                duration: newDuration,
                timingKind: .lineSynchronized,
                text: line.text,
                syllables: []
            )
        }
        let delta = newStart - line.time
        var shifted = line.syllables.map { s in
            let ns = max(newStart, s.startTime + delta)
            let ne = max(ns + 0.02, s.endTime + delta)
            return LyricSyllable(text: s.text, startTime: ns, endTime: ne)
        }
        if let newDuration, newDuration > 0.05,
           let maxEnd = shifted.map(\.endTime).max(),
           maxEnd > newStart + newDuration {
            let span = max(0.05, maxEnd - newStart)
            let scale = newDuration / span
            shifted = shifted.map { s in
                let ns = newStart + (s.startTime - newStart) * scale
                let ne = max(ns + 0.015, newStart + (s.endTime - newStart) * scale)
                return LyricSyllable(text: s.text, startTime: ns, endTime: ne)
            }
        }
        return TimedLyricLine(
            id: line.id,
            time: newStart,
            duration: newDuration,
            timingKind: .precise,
            text: line.text,
            syllables: shifted
        )
    }

    /// Normalizes opening credit lines:
    /// 1. Stable-sorts validly timed credits by authored time first so out-of-order
    ///    multi-source credits (e.g. 3.0s verbatim + 0.0s LRC) NEVER collide or lose syllables.
    /// 2. Preserves authored timestamps and verbatim syllables whenever cleanly spaced.
    /// 3. For colliding `[00:00.00]` / untimed / short-intro credits, spaces them with
    ///    `step >= 0.22s` (> 0.2s LRC lead) when room exists so `0s` ALWAYS focuses credit 0
    ///    and sung line 0 still arrives right on time.
    /// 4. For zero-second start (`firstSungTime < 0.35s`), parks credits just ahead of `0s`
    ///    so scrolling up reveals them while sung line 0 highlights immediately at `0s`.
    static func normalizedIntroCreditLines(
        _ intro: [TimedLyricLine],
        beforeFirstSungTime firstSungTime: TimeInterval
    ) -> [TimedLyricLine] {
        guard !intro.isEmpty else { return [] }
        let safeFirst = max(0, firstSungTime.isFinite ? firstSungTime : 0)

        // Stable-sort validly timed intro lines while keeping untimed lines in their relative order.
        let indexed = intro.enumerated().map { ($0.offset, $0.element) }
        let untimed = indexed.filter { !($0.1.time.isFinite && $0.1.time >= 0 && $0.1.time < safeFirst) }.map(\.1)
        let timed = indexed
            .filter { $0.1.time.isFinite && $0.1.time >= 0 && $0.1.time < safeFirst }
            .sorted { lhs, rhs in
                if lhs.1.time != rhs.1.time { return lhs.1.time < rhs.1.time }
                return lhs.0 < rhs.0
            }
            .map(\.1)

        // Zero-second / instant-start songs: park credits cleanly before 0s without stealing line 0 focus.
        if safeFirst < 0.35 {
            let ordered = untimed + timed
            let count = ordered.count
            return ordered.enumerated().map { idx, line in
                TimedLyricLine(
                    id: line.id,
                    time: -0.01 * Double(count - idx),
                    duration: 0.008,
                    timingKind: .lineSynchronized,
                    text: line.text,
                    syllables: []
                )
            }
        }

        let minimumStep: TimeInterval = 0.22
        let timedWellSpaced: Bool = {
            guard !timed.isEmpty else { return false }
            var prev: TimeInterval = -Double.greatestFiniteMagnitude
            for line in timed {
                if prev >= 0, line.time < prev + minimumStep { return false }
                prev = line.time
            }
            return true
        }()

        // Fast path A: all intro credits are validly timed and cleanly spaced — keep 100% verbatim timing!
        if untimed.isEmpty, timedWellSpaced {
            return timed.enumerated().map { idx, line in
                let nextBoundary = idx + 1 < timed.count ? timed[idx + 1].time : safeFirst
                let maxDuration = max(0.1, nextBoundary - line.time)
                let resolvedDuration = line.duration.flatMap { $0.isFinite && $0 > 0 ? min($0, maxDuration) : nil } ?? maxDuration
                return shiftingCreditLine(line, to: line.time, duration: resolvedDuration)
            }
        }

        // Fast path B: untimed credits (e.g. fallback 歌手 or TTML meta) fit cleanly before timed[0].
        if !untimed.isEmpty, timedWellSpaced, let firstTimed = timed.first,
           firstTimed.time >= Double(untimed.count) * minimumStep {
            let untimedStep = min(1.4, firstTimed.time / Double(untimed.count))
            let placedUntimed = untimed.enumerated().map { idx, line in
                shiftingCreditLine(line, to: Double(idx) * untimedStep, duration: untimedStep)
            }
            let placedTimed = timed.enumerated().map { idx, line in
                let nextBoundary = idx + 1 < timed.count ? timed[idx + 1].time : safeFirst
                let maxDuration = max(0.1, nextBoundary - line.time)
                let resolvedDuration = line.duration.flatMap { $0.isFinite && $0 > 0 ? min($0, maxDuration) : nil } ?? maxDuration
                return shiftingCreditLine(line, to: line.time, duration: resolvedDuration)
            }
            return placedUntimed + placedTimed
        }

        // General path: resolve collisions while preserving any well-separated later verbatim lines!
        let ordered = untimed + timed
        let windowEnd = max(0.25, safeFirst - min(0.08, safeFirst * 0.1))
        let count = ordered.count
        if count == 1 {
            let dur = min(1.4, windowEnd)
            return [shiftingCreditLine(ordered[0], to: 0, duration: dur)]
        }

        let naturalStep = windowEnd / Double(count)
        if naturalStep >= minimumStep {
            let step = min(1.4, naturalStep)
            return ordered.enumerated().map { idx, line in
                let target = Double(idx) * step
                let dur = min(step, max(0.1, safeFirst - target))
                return shiftingCreditLine(line, to: target, duration: dur)
            }
        }

        // Very short intro with many credits (e.g. 1.0s with 5+ credits): anchor credit 0 at 0.0s
        // with at least 0.22s before credit 1 so 0s focus ALWAYS lands on credit 0 even under 0.2s LRC lead.
        let secondStart = min(minimumStep, max(0.21, safeFirst * 0.45))
        let tailWindow = max(0.04, (safeFirst - 0.03) - secondStart)
        let tailCount = max(1, count - 1)
        let tailStep = tailWindow / Double(tailCount)
        return ordered.enumerated().map { idx, line in
            let target = idx == 0 ? 0.0 : secondStart + Double(idx - 1) * tailStep
            let nextBoundary = idx == 0 ? secondStart : min(safeFirst, target + tailStep)
            return shiftingCreditLine(line, to: target, duration: max(0.05, nextBoundary - target))
        }
    }

    static func normalizedOutroCreditLines(
        _ outro: [TimedLyricLine],
        afterLastSung lastSung: TimedLyricLine,
        trackDuration: TimeInterval?
    ) -> [TimedLyricLine] {
        guard !outro.isEmpty else { return [] }
        let sorted = outro.sorted { $0.time < $1.time }
        let lastSungEnd: TimeInterval = {
            if lastSung.timingKind == .precise || !lastSung.syllables.isEmpty {
                return max(
                    lastSung.syllables.map(\.endTime).max() ?? lastSung.time,
                    lastSung.time + (lastSung.duration ?? 0)
                )
            }
            return lastSung.time + 0.5
        }()

        let minGap: TimeInterval = 0.2
        if let dur = trackDuration, dur.isFinite, dur > 0 {
            let ceiling = max(lastSung.time + 0.05, dur - 0.02)
            let floor = min(lastSungEnd, ceiling)
            let available = ceiling - floor
            // If all authored outro lines already sit cleanly inside [floor, ceiling] with >= 0.2s spacing, keep exact times.
            let alreadyFits: Bool = {
                var prev: TimeInterval = -Double.greatestFiniteMagnitude
                for line in sorted {
                    guard line.time >= floor - 0.001, line.time <= ceiling else { return false }
                    if prev >= 0, line.time < prev + minGap - 0.001 { return false }
                    prev = line.time
                }
                return true
            }()
            if alreadyFits {
                return sorted.enumerated().map { idx, line in
                    let nextBoundary = idx + 1 < sorted.count ? sorted[idx + 1].time : dur
                    let maxDur = max(0.1, nextBoundary - line.time)
                    let resolvedDur = line.duration.flatMap { $0.isFinite && $0 > 0 ? min($0, maxDur) : nil } ?? maxDur
                    return shiftingCreditLine(line, to: line.time, duration: resolvedDur)
                }
            }
            if available >= 0.15 {
                let step = min(1.0, available / Double(sorted.count))
                return sorted.enumerated().map { idx, line in
                    let start = min(ceiling, floor + Double(idx) * step)
                    let maxDur = max(0.05, dur - start)
                    return shiftingCreditLine(line, to: start, duration: min(step, maxDur))
                }
            }
            // No outro gap left before audio ends: place safely at ceiling without stealing active vocal highlight.
            let step = min(0.02, max(0.005, (dur - floor) / Double(max(1, sorted.count))))
            return sorted.enumerated().map { idx, line in
                let start = min(dur - 0.005, floor + Double(idx) * step)
                return shiftingCreditLine(line, to: start, duration: max(0.005, dur - start))
            }
        }

        // No explicit trackDuration provided: guarantee outro starts at or after lastSungEnd,
        // respect authored spacing >= 0.2s, and shift any verbatim syllables cleanly with the line!
        var cursor = lastSungEnd
        var starts: [TimeInterval] = []
        starts.reserveCapacity(sorted.count)
        for (idx, line) in sorted.enumerated() {
            let start = idx == 0 ? max(cursor, line.time) : max(cursor, line.time)
            starts.append(start)
            let authoredSpan = line.syllables.map(\.endTime).max().map { $0 - line.time } ?? (line.duration ?? 0)
            let step = max(minGap, min(1.0, authoredSpan > 0 ? authoredSpan : minGap))
            cursor = start + step
        }
        return sorted.enumerated().map { idx, line in
            let start = starts[idx]
            let nextBoundary = idx + 1 < starts.count ? starts[idx + 1] : start + max(1.0, line.duration ?? 1.5)
            let maxDur = max(0.15, nextBoundary - start)
            let resolvedDur = line.duration.flatMap { $0.isFinite && $0 > 0 ? min($0, maxDur) : nil } ?? maxDur
            return shiftingCreditLine(line, to: start, duration: resolvedDur)
        }
    }

    static func parse(_ response: LyricResponse, track: Track? = nil, includeAnnotations: Bool = true) -> ParsedLyrics {
        let rawLRC = response.lrc?.lyric ?? ""
        let rawYRC = response.yrc?.lyric ?? ""
        let lrcExtraction = extractingTimedCredits(fromLRC: rawLRC, track: track)
        let lrc = lrcExtraction.cleaned
        let yrcJSONCredits = extractYRCJSONCredits(from: rawYRC)
        // Netease writes only credit lines as JSON inside YRC.
        let yrc = rawYRC.components(separatedBy: .newlines)
            .filter { !$0.trimmingCharacters(in: .whitespaces).hasPrefix("{") }.joined(separator: "\n")
        // AMLL TTML carries its own vocalists, background vocals and
        // annotations; the derived LRC/YRC would lose them.
        let ttmlRoot = response.ttml?.lyric.flatMap(TTMLDocument.parse)
        let ttml = ttmlRoot.map(TTMLLyricParser.parse(root:)) ?? []
        let ttmlMetaCredits = extractTTMLMetadataCredits(from: ttmlRoot)
        var native = !ttml.isEmpty ? ttml : TimedLyricParser.parse(
            yrc: yrc, lrc: lrc,
            translatedYRC: response.ytlrc?.lyric ?? "",
            translatedLRC: response.tlyric?.lyric ?? "",
            romanizedYRC: response.yromalrc?.lyric ?? "",
            romanizedLRC: response.romalrc?.lyric ?? "")
        var result = ParsedLyrics()
        result.isInstrumental = response.pureMusic == true
        result.contributor = response.lyricUser?.nickname
        result.translationContributor = response.transUser?.nickname
        result.trackDuration = track.flatMap { $0.duration.isFinite && $0.duration > 0 ? $0.duration : nil }
        // Preserve the provider's instrumental designation, which is outside
        // synchronization and is used by track matching and the empty state.
        let markers = ["纯音乐，请欣赏", "没有填词的纯音乐"]
        var nativeCredits: [CreditCandidate] = []
        if native.count <= 10, native.contains(where: { line in markers.contains(where: line.text.contains) }) {
            result.isInstrumental = true
            native.removeAll { line in
                if line.text.range(of: #"^作(词|曲)\s*[:：]"#, options: .regularExpression) != nil {
                    nativeCredits.append(CreditCandidate(
                        time: line.time,
                        duration: line.duration,
                        rawText: line.text,
                        syllables: line.syllables,
                        timingKind: line.timingKind
                    ))
                    return true
                }
                return markers.contains(where: line.text.contains)
            }
        }
        let creditIdxSet = creditIndices(native.map { ($0.time, $0.text) }, track: track)
        nativeCredits.append(contentsOf: creditIdxSet.sorted().map { idx in
            let line = native[idx]
            return CreditCandidate(
                time: line.time,
                duration: line.duration,
                rawText: line.text,
                syllables: line.syllables,
                timingKind: line.timingKind
            )
        })
        native = native.indices.filter { !creditIdxSet.contains($0) }.map { native[$0] }
        if let track, let first = native.first, isTitleHeader(first.text, track: track) {
            native.removeFirst()
        }
        let supplementCandidates: [CreditCandidate] = (response.supplementalCredits ?? []).map { sup in
            let syls = sup.syllables ?? []
            return CreditCandidate(
                time: sup.time,
                duration: sup.duration,
                rawText: sup.text,
                syllables: syls,
                timingKind: syls.isEmpty ? .lineSynchronized : .precise
            )
        }
        // Native verbatim credits (QRC/KRC/Qishui) go first to preserve word-level
        // syllables; YRC JSON and LRC add any extra roles; verified same-recording
        // supplements and TTML metadata fill remaining gaps.
        let built = buildCreditsAndLines(
            from: nativeCredits + yrcJSONCredits + lrcExtraction.credits + supplementCandidates + ttmlMetaCredits,
            track: track
        )
        result.credits = built.credits
        result.creditLines = built.lines
        result.timeline = native
        result.lines = native.enumerated().map { adapt($0.element, id: $0.offset, wordTiming: true) }
        if !result.isInstrumental && !result.lines.isEmpty {
            result.fallbackPerformerCredit = buildFallbackPerformerCredit(track: track, rawLRC: rawLRC)
        }
        guard includeAnnotations else { return result }
        if RomajiTranscriber.isJapanese(result.lines.map(\.text)) {
            for index in result.lines.indices {
                if result.lines[index].romaji == nil {
                    result.lines[index].romaji = RomajiTranscriber.transcribe(result.lines[index].text)
                }
                result.lines[index].furigana = Furigana.segments(for: result.lines[index].text)
            }
        } else {
            for index in result.lines.indices { result.lines[index].romaji = nil }
        }
        return result
    }
}
