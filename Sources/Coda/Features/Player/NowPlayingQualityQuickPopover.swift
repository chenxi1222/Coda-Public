import SwiftUI
#if os(iOS)
import UIKit
#endif

@MainActor
private enum NowPlayingQualityHaptics {
    static func lightImpact() {
        #if os(iOS)
        UIImpactFeedbackGenerator(style: .light).impactOccurred()
        #endif
    }

    static func selection() {
        #if os(iOS)
        UISelectionFeedbackGenerator().selectionChanged()
        #endif
    }
}

/// Reports the drawn quality capsule's bounds to `NowPlayingView` so the quick
/// quality popover anchors directly above the badge across all layouts.
struct NowPlayingQualityBadgeAnchorKey: PreferenceKey {
    static var defaultValue: Anchor<CGRect>? = nil

    static func reduce(value: inout Anchor<CGRect>?, nextValue: () -> Anchor<CGRect>?) {
        value = nextValue() ?? value
    }
}

/// Coordinates presentation of the quick quality popover above the scrubber's
/// quality badge, falling back to `PlaybackSourcePicker` if no host is mounted.
@MainActor
final class NowPlayingQualityMenuController: ObservableObject {
    static let shared = NowPlayingQualityMenuController()

    @Published private(set) var presentedTrackID: Int?
    private var mountedHosts: Set<UUID> = []

    var isPresented: Bool { presentedTrackID != nil }

    private init() {}

    func registerHost(_ id: UUID) {
        mountedHosts.insert(id)
    }

    func unregisterHost(_ id: UUID) {
        mountedHosts.remove(id)
        if mountedHosts.isEmpty {
            presentedTrackID = nil
        }
    }

    func toggle(for player: PlayerService) {
        guard let track = player.currentTrack,
              !player.isSwitchingAudioQuality,
              !player.autoMixStatus.isActive else { return }
        guard !mountedHosts.isEmpty else {
            MeteredDownloadCenter.shared.playbackSourceRequest = DownloadSourceRequest(track: track)
            return
        }
        if presentedTrackID == track.id {
            presentedTrackID = nil
        } else if !PlaybackEnhancements.usesQuickQualityPopover() {
            // 「音质快捷浮层」关闭时直达完整音源优选，不再无视开关。
            MeteredDownloadCenter.shared.playbackSourceRequest = DownloadSourceRequest(track: track)
            return
        } else {
            presentedTrackID = track.id
        }
        NowPlayingQualityHaptics.lightImpact()
    }

    func dismiss() {
        guard presentedTrackID != nil else { return }
        presentedTrackID = nil
    }

    func openFullSourcePicker(for track: Track) {
        presentedTrackID = nil
        MeteredDownloadCenter.shared.playbackSourceRequest = DownloadSourceRequest(track: track)
    }
}

/// Loads available quality tiers and exact/estimated file sizes for the active
/// playback source of the current track.
@MainActor
final class NowPlayingQualityQuickModel: ObservableObject {
    enum Action: Equatable {
        case official(AudioQuality)
        case downloaded(id: String, quality: AudioQuality)
        case platform(AudioSourceID, AudioQuality)
        case custom(CustomSourcePin)
    }

    struct TierRow: Identifiable, Equatable {
        let id: String
        let quality: AudioQuality
        let badgeText: String
        let sizeText: String?
        let isDownloaded: Bool
        let isSelected: Bool
        let action: Action
    }

    private struct LocalDownloadInfo: Sendable {
        let id: String
        let quality: AudioQuality
        let byteCount: Int64?
        let bitrateKbps: Double?
    }

    private struct LocalCacheInfo: Sendable {
        let quality: AudioQuality
        let byteCount: Int64?
        let bitrateKbps: Double?
    }

    private struct OptionsCacheEntry {
        let options: [AudioQualityOption]
        let fetchedAt: Date
    }

    private static var optionsCache: [String: OptionsCacheEntry] = [:]
    private static let cacheLifetime: TimeInterval = 10 * 60
    private static let maxCacheEntries = 24

    @Published private(set) var rows: [TierRow] = []
    @Published private(set) var isLoading = false
    @Published private(set) var statusMessage: String?

    func header(for track: Track, player: PlayerService) -> (icon: String, title: String) {
        if player.playsDownloadedCopy {
            return ("arrow.down.circle.fill", String(localized: "已下载文件"))
        }
        if player.playsCachedCopy {
            return ("arrow.down.circle", String(localized: "已缓存文件"))
        }
        if player.currentExternalSourceID == .custom,
           let pinned = player.pinnedSource,
           pinned.trackID == track.id {
            return ("waveform", "\(pinned.pin.sourceName) · \(CustomSourcePin.platformName(pinned.pin.platform))")
        }
        if let source = player.currentExternalSourceID {
            return ("waveform", source.displayName)
        }
        return ("waveform", track.provider.name)
    }

    func load(track: Track, player: PlayerService) async {
        statusMessage = nil
        let duration = (player.currentTrack?.id == track.id && player.duration > 0) ? player.duration : track.duration
        let servedQuality = Self.servedQuality(for: player)
        let activePin: CustomSourcePin? = (
            player.currentTrack?.id == track.id
                && player.currentExternalSourceID == .custom
                && !player.playsDownloadedCopy
                && !player.playsCachedCopy
                && player.pinnedSource?.trackID == track.id
        ) ? player.pinnedSource?.pin : nil
        let activeExternalPlatform: AudioSourceID? = (
            player.currentTrack?.id == track.id
                && !player.playsDownloadedCopy
                && !player.playsCachedCopy
                && player.currentExternalSourceID != nil
                && player.currentExternalSourceID != .custom
        ) ? player.currentExternalSourceID : nil

        // Custom source: use script's declared tokens + already probed results.
        if let pin = activePin {
            isLoading = false
            let localDownloads = await Self.loadDownloads(trackID: track.id)
            guard !Task.isCancelled else { return }
            rows = Self.buildCustomRows(
                track: track,
                pin: pin,
                duration: duration,
                player: player,
                downloads: localDownloads
            )
            if rows.isEmpty {
                statusMessage = String(localized: "当前音源暂无可切换音质")
            }
            return
        }

        // Another official platform (e.g. QQ / KuGou / Qishui while playing a NetEase track).
        if let sourceID = activeExternalPlatform {
            let cacheKey = "\(track.id)|platform:\(sourceID.rawValue)"
            if let cached = Self.cachedOptions(for: cacheKey) {
                rows = Self.buildPlatformRows(
                    sourceID: sourceID,
                    options: cached,
                    servedQuality: servedQuality,
                    duration: duration,
                    player: player
                )
            }
            isLoading = rows.isEmpty
            let fetched: [AudioQualityOption]
            if DownloadManager.shared.network.connected {
                fetched = (try? await AudioSourceResolver.qualityOptions(for: track, source: sourceID)) ?? []
            } else {
                fetched = []
            }
            guard !Task.isCancelled else { return }
            if !fetched.isEmpty {
                Self.storeCachedOptions(fetched, for: cacheKey)
            }
            let effective = !fetched.isEmpty ? fetched : (Self.cachedOptions(for: cacheKey) ?? [])
            rows = Self.buildPlatformRows(
                sourceID: sourceID,
                options: effective,
                servedQuality: servedQuality,
                duration: duration,
                player: player
            )
            isLoading = false
            if rows.isEmpty {
                statusMessage = String(localized: "当前音源暂无可切换音质")
            }
            return
        }

        // Official platform or local downloaded/cached playback.
        let cacheKey = "\(track.id)|official:\(track.provider.rawValue)"
        let localSnapshot = await Self.loadLocalSnapshot(track: track)
        guard !Task.isCancelled else { return }

        if let cachedOfficial = Self.cachedOptions(for: cacheKey) {
            rows = Self.buildOfficialRows(
                track: track,
                options: cachedOfficial,
                downloads: localSnapshot.downloads,
                cachedCopy: localSnapshot.cached,
                servedQuality: servedQuality,
                duration: duration,
                player: player
            )
        } else if !localSnapshot.downloads.isEmpty || localSnapshot.cached != nil || servedQuality != nil {
            rows = Self.buildOfficialRows(
                track: track,
                options: [],
                downloads: localSnapshot.downloads,
                cachedCopy: localSnapshot.cached,
                servedQuality: servedQuality,
                duration: duration,
                player: player
            )
        }

        let hasCachedOptions = Self.cachedOptions(for: cacheKey) != nil
        if !DownloadManager.shared.network.connected {
            isLoading = false
            if rows.isEmpty {
                statusMessage = String(localized: "没有网络连接")
            }
            return
        }

        isLoading = !hasCachedOptions && rows.isEmpty
        let trackID = track.id
        let fetched: [AudioQualityOption] = (try? await AudioSourceResolver.withTimeout(6) {
            try await MusicLibrary.songAudioQualityOptions(id: trackID)
        }) ?? []
        guard !Task.isCancelled else { return }

        let normalized = Self.normalizeOfficialOptions(fetched, track: track, player: player)
        if !normalized.isEmpty {
            Self.storeCachedOptions(normalized, for: cacheKey)
        }
        let effective = !normalized.isEmpty ? normalized : (Self.cachedOptions(for: cacheKey) ?? [])
        rows = Self.buildOfficialRows(
            track: track,
            options: effective,
            downloads: localSnapshot.downloads,
            cachedCopy: localSnapshot.cached,
            servedQuality: servedQuality,
            duration: duration,
            player: player
        )
        isLoading = false
        if rows.isEmpty {
            statusMessage = String(localized: "当前音源暂无可切换音质")
        }
    }

    func select(_ row: TierRow, track: Track, player: PlayerService) {
        guard player.currentTrack?.id == track.id else { return }
        if row.isSelected {
            // If this tier is already playing from the exact same backing copy, nothing to reload.
            if case .downloaded(let id, _) = row.action {
                if player.playsDownloadedCopy && player.playingDownloadID == id { return }
            } else {
                return
            }
        }
        switch row.action {
        case .downloaded(let id, _):
            Task { await player.switchSource(to: .downloaded(id)) }
        case .official(let quality):
            if player.currentExternalSourceID == nil, !player.playsDownloadedCopy {
                Task { await player.switchAudioQuality(to: quality, alwaysHighest: false) }
            } else {
                SettingsManager.shared.alwaysHighestAudioQuality = false
                SettingsManager.shared.audioQuality = quality
                Task { await player.switchSource(to: .official(quality)) }
            }
        case .platform(let sourceID, let quality):
            Task { await player.switchSource(to: .platform(sourceID, quality)) }
        case .custom(let pin):
            Task { await player.switchSource(to: .custom(pin)) }
        }
    }

    // MARK: - Helpers

    private static func servedQuality(for player: PlayerService) -> AudioQuality? {
        if let served = player.servedQuality.flatMap(AudioQuality.init(rawValue:)) {
            return served
        }
        if case .quality(let level)? = player.audioQualityBadgeState {
            return AudioQuality(rawValue: level)
        }
        return nil
    }

    private static func cachedOptions(for key: String) -> [AudioQualityOption]? {
        guard let entry = optionsCache[key] else { return nil }
        if Date().timeIntervalSince(entry.fetchedAt) > cacheLifetime {
            optionsCache[key] = nil
            return nil
        }
        return entry.options
    }

    private static func storeCachedOptions(_ options: [AudioQualityOption], for key: String) {
        let now = Date()
        if optionsCache.count >= maxCacheEntries {
            optionsCache = optionsCache.filter { now.timeIntervalSince($0.value.fetchedAt) <= cacheLifetime }
            if optionsCache.count >= maxCacheEntries,
               let oldestKey = optionsCache.min(by: { $0.value.fetchedAt < $1.value.fetchedAt })?.key {
                optionsCache[oldestKey] = nil
            }
        }
        optionsCache[key] = OptionsCacheEntry(options: options, fetchedAt: now)
    }

    private static func loadDownloads(trackID: Int) async -> [LocalDownloadInfo] {
        let files = (try? await OfflineStore.shared.playableCopies(accountScope: DownloadManager.scope, trackID: trackID)) ?? []
        return await Task.detached(priority: .userInitiated) {
            files.compactMap { file -> LocalDownloadInfo? in
                let identity = file.descriptor.identity
                guard let quality = AudioQualityCheck.localLevel(url: file.url, reported: identity.quality)
                    .flatMap(AudioQuality.init(rawValue:)) else { return nil }
                let option = AudioQualityOption.unifiedLocal(
                    url: file.url,
                    quality: quality,
                    duration: file.descriptor.duration
                )
                return LocalDownloadInfo(
                    id: identity.id,
                    quality: quality,
                    byteCount: file.descriptor.byteCount > 0 ? file.descriptor.byteCount : nil,
                    bitrateKbps: option.resolvedBitrateKbps
                )
            }
        }.value
    }

    private static func loadLocalSnapshot(track: Track) async -> (downloads: [LocalDownloadInfo], cached: LocalCacheInfo?) {
        let files = (try? await OfflineStore.shared.playableCopies(accountScope: DownloadManager.scope, trackID: track.id)) ?? []
        let entry = try? await AudioCache.shared.storedEntry(for: track.id)
        let trackDuration = track.duration
        return await Task.detached(priority: .userInitiated) {
            let downloads = files.compactMap { file -> LocalDownloadInfo? in
                let identity = file.descriptor.identity
                guard let quality = AudioQualityCheck.localLevel(url: file.url, reported: identity.quality)
                    .flatMap(AudioQuality.init(rawValue:)) else { return nil }
                let option = AudioQualityOption.unifiedLocal(
                    url: file.url,
                    quality: quality,
                    duration: file.descriptor.duration
                )
                return LocalDownloadInfo(
                    id: identity.id,
                    quality: quality,
                    byteCount: file.descriptor.byteCount > 0 ? file.descriptor.byteCount : nil,
                    bitrateKbps: option.resolvedBitrateKbps
                )
            }
            let cached = entry.flatMap { entry -> LocalCacheInfo? in
                let metadata = entry.metadata
                guard let quality = AudioQualityCheck.localLevel(url: entry.fileURL, reported: metadata.servedQuality)
                    .flatMap(AudioQuality.init(rawValue:)) else { return nil }
                let onDisk = (try? entry.fileURL.resourceValues(forKeys: [.fileSizeKey]).fileSize)
                    .map(Int64.init).flatMap { $0 > 0 ? $0 : nil }
                let exactBytes = onDisk ?? (metadata.byteCount > 0 ? metadata.byteCount : nil)
                let bitrateKbps = metadata.servedBitrate.map { Double($0) / 1000.0 }
                    ?? AudioQualityOption.unifiedLocal(url: entry.fileURL, quality: quality, duration: trackDuration).resolvedBitrateKbps
                return LocalCacheInfo(quality: quality, byteCount: exactBytes, bitrateKbps: bitrateKbps)
            }
            return (downloads, cached)
        }.value
    }

    private static func normalizeOfficialOptions(
        _ options: [AudioQualityOption],
        track: Track,
        player: PlayerService
    ) -> [AudioQualityOption] {
        guard track.provider.descriptor.namesOwnQualityTiers else {
            return AudioQualityOption.unified(options)
        }
        var result = options
        if player.currentTrack?.id == track.id,
           let served = player.servedQuality.flatMap(AudioQuality.init(rawValue:)) {
            let servedOption = player.servedQishuiQualityOption.flatMap { $0.quality == served ? $0 : nil }
            if let index = result.firstIndex(where: { $0.quality == served }) {
                if let servedOption, result[index].title == served.displayName {
                    result[index] = servedOption
                }
            } else {
                result.append(servedOption ?? AudioQualityOption(quality: served, title: served.displayName))
            }
        }
        let order = AudioQuality.allCases
        return result.sorted { (order.firstIndex(of: $0.quality) ?? 0) < (order.firstIndex(of: $1.quality) ?? 0) }
    }

    private static func buildOfficialRows(
        track: Track,
        options: [AudioQualityOption],
        downloads: [LocalDownloadInfo],
        cachedCopy: LocalCacheInfo?,
        servedQuality: AudioQuality?,
        duration: TimeInterval,
        player: PlayerService
    ) -> [TierRow] {
        var downloadsByQuality: [AudioQuality: LocalDownloadInfo] = [:]
        for item in downloads {
            if let existing = downloadsByQuality[item.quality] {
                if player.playingDownloadID == item.id || (item.byteCount ?? 0) > (existing.byteCount ?? 0) {
                    downloadsByQuality[item.quality] = item
                }
            } else {
                downloadsByQuality[item.quality] = item
            }
        }

        var optionsByQuality: [AudioQuality: AudioQualityOption] = [:]
        for option in options {
            let hasDownload = downloadsByQuality[option.quality] != nil
            let isCurrent = servedQuality == option.quality
            if option.isPlayable || hasDownload || isCurrent {
                optionsByQuality[option.quality] = option
            }
        }

        var qualities = Set(optionsByQuality.keys)
        qualities.formUnion(downloadsByQuality.keys)
        if let servedQuality, player.playsDownloadedCopy || player.playsCachedCopy || optionsByQuality.isEmpty {
            qualities.insert(servedQuality)
        }

        let sorted = qualities.sorted {
            (AudioQuality.allCases.firstIndex(of: $0) ?? 0) < (AudioQuality.allCases.firstIndex(of: $1) ?? 0)
        }

        return sorted.map { quality in
            let option = optionsByQuality[quality]
            let download = downloadsByQuality[quality]
            let isCurrentTier = (servedQuality == quality)
            let isPlayingThisDownload = player.playsDownloadedCopy
                && (download.map { player.playingDownloadID == $0.id } ?? isCurrentTier)
            let isSelected = player.playsDownloadedCopy ? isPlayingThisDownload : isCurrentTier

            let sizeText: String?
            let action: Action
            if let download {
                let exactBytes = download.byteCount ?? (isPlayingThisDownload ? player.playingLocalFileByteCount : nil)
                let fallbackKbps = download.bitrateKbps ?? option?.resolvedBitrateKbps ?? (isSelected ? player.currentBitrateKbps : nil)
                sizeText = AudioQualityOption.formattedFileSize(
                    sizeBytes: exactBytes,
                    bitrateKbps: fallbackKbps,
                    durationSeconds: duration
                )
                action = .downloaded(id: download.id, quality: quality)
            } else {
                let isPlayingCachedHere = player.playsCachedCopy && isCurrentTier
                let exactBytes: Int64? = isPlayingCachedHere
                    ? (cachedCopy?.byteCount ?? player.playingLocalFileByteCount)
                    : option?.byteCount
                let bitrateKbps = option?.resolvedBitrateKbps
                    ?? (isPlayingCachedHere ? cachedCopy?.bitrateKbps : nil)
                    ?? (isCurrentTier ? player.currentBitrateKbps : nil)
                sizeText = AudioQualityOption.formattedFileSize(
                    sizeBytes: exactBytes,
                    bitrateKbps: bitrateKbps,
                    durationSeconds: duration
                )
                action = .official(quality)
            }

            let badge = option?.badgeText ?? AudioQualityOption(quality: quality, title: "").badgeText
            return TierRow(
                id: "official-\(quality.rawValue)",
                quality: quality,
                badgeText: badge,
                sizeText: sizeText,
                isDownloaded: download != nil,
                isSelected: isSelected,
                action: action
            )
        }
    }

    private static func buildPlatformRows(
        sourceID: AudioSourceID,
        options: [AudioQualityOption],
        servedQuality: AudioQuality?,
        duration: TimeInterval,
        player: PlayerService
    ) -> [TierRow] {
        var byQuality: [AudioQuality: AudioQualityOption] = [:]
        for option in options where option.isPlayable || option.quality == servedQuality {
            byQuality[option.quality] = option
        }
        if let servedQuality, byQuality[servedQuality] == nil {
            byQuality[servedQuality] = AudioQualityOption(
                quality: servedQuality,
                title: player.externalQualityTitle ?? AudioQualityOption.unifiedTitle(quality: servedQuality),
                bitrate: player.currentBitrateKbps.map { $0 * 1000.0 }
            )
        }
        let sorted = byQuality.values.sorted {
            (AudioQuality.allCases.firstIndex(of: $0.quality) ?? 0) < (AudioQuality.allCases.firstIndex(of: $1.quality) ?? 0)
        }
        return sorted.map { option in
            let isSelected = (servedQuality == option.quality)
            let kbps = option.resolvedBitrateKbps ?? (isSelected ? player.currentBitrateKbps : nil)
            let sizeText = AudioQualityOption.formattedFileSize(
                sizeBytes: option.byteCount,
                bitrateKbps: kbps,
                durationSeconds: duration
            )
            return TierRow(
                id: "platform-\(sourceID.rawValue)-\(option.quality.rawValue)",
                quality: option.quality,
                badgeText: option.badgeText,
                sizeText: sizeText,
                isDownloaded: false,
                isSelected: isSelected,
                action: .platform(sourceID, option.quality)
            )
        }
    }

    private static func buildCustomRows(
        track: Track,
        pin: CustomSourcePin,
        duration: TimeInterval,
        player: PlayerService,
        downloads: [LocalDownloadInfo]
    ) -> [TierRow] {
        let query = AudioSourceQuery(track: track)
        let results = CustomSourceResults.shared
        let script = CustomSourceStore.shared.enabledSources.first { $0.id == pin.sourceID }
        var tokens = DownloadSourceSearch.tokens(declared: script?.capabilities?[pin.platform] ?? [])
        if !tokens.contains(pin.token) {
            tokens.append(pin.token)
        }

        var downloadsByQuality: [AudioQuality: LocalDownloadInfo] = [:]
        for item in downloads {
            downloadsByQuality[item.quality] = item
        }

        // Deduplicate multiple tokens mapping to the same AudioQuality, keeping the active pin first.
        var chosenByQuality: [AudioQuality: (pin: CustomSourcePin, found: CustomSourceResults.Found?)] = [:]
        for token in tokens {
            let candidatePin = CustomSourcePin(
                sourceID: pin.sourceID,
                sourceName: pin.sourceName,
                platform: pin.platform,
                token: token
            )
            let isCurrentPin = (candidatePin == pin)
            if !isCurrentPin && results.hasFailedPlaying(query, candidatePin) {
                continue
            }
            let outcome = results.outcome(query, candidatePin)
            if !isCurrentPin, case .failed? = outcome {
                continue
            }
            let found: CustomSourceResults.Found? = {
                if case .found(let value)? = outcome, value.reached { return value }
                return nil
            }()
            let quality = found?.stream.quality ?? CustomSourcePin.quality(token: token)
            if let existing = chosenByQuality[quality] {
                if isCurrentPin || (existing.pin != pin && existing.found == nil && found != nil) {
                    chosenByQuality[quality] = (candidatePin, found)
                }
            } else {
                chosenByQuality[quality] = (candidatePin, found)
            }
        }

        let sorted = chosenByQuality.keys.sorted {
            (AudioQuality.allCases.firstIndex(of: $0) ?? 0) < (AudioQuality.allCases.firstIndex(of: $1) ?? 0)
        }
        return sorted.compactMap { quality in
            guard let entry = chosenByQuality[quality] else { return nil }
            let isSelected = (entry.pin == pin)
            let download = downloadsByQuality[quality]
            let sizeText = AudioQualityOption.formattedFileSize(
                sizeBytes: entry.found?.byteCount,
                bitrateKbps: entry.found?.stream.bitrate.map { Double($0) / 1000.0 }
                    ?? (isSelected ? player.currentBitrateKbps : nil),
                durationSeconds: duration
            )
            let badge = AudioQualityOption(quality: quality, title: "").badgeText
            return TierRow(
                id: "custom-\(entry.pin.sourceID)-\(entry.pin.platform)-\(entry.pin.token)",
                quality: quality,
                badgeText: badge,
                sizeText: sizeText,
                isDownloaded: download != nil,
                isSelected: isSelected,
                action: .custom(entry.pin)
            )
        }
    }
}

/// Geometry metrics shared between the host overlay and bubble view.
private struct QualityPopoverLayout {
    let bubbleWidth: CGFloat
    let bubbleLeftX: CGFloat
    let arrowLocalX: CGFloat
    let topLimit: CGFloat
    let maxBubbleHeight: CGFloat

    var anchorUnitPoint: UnitPoint {
        UnitPoint(x: arrowLocalX / max(bubbleWidth, 1), y: 1.0)
    }
}

/// Hosts the anchored quick quality popover in `NowPlayingView` so both the
/// scrim fade and the arrow-anchored spring pop-out animate smoothly on insert
/// and removal without intercepting touches while closed.
struct NowPlayingQualityQuickPopoverHost: View {
    let anchor: Anchor<CGRect>?
    let isAllowed: Bool

    @EnvironmentObject private var player: PlayerService
    @ObservedObject private var controller = NowPlayingQualityMenuController.shared
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private static let cornerRadius: CGFloat = 28
    private static let arrowWidth: CGFloat = 18
    private static let arrowHeight: CGFloat = 8

    private var activeTrack: Track? {
        guard isAllowed,
              let track = player.currentTrack,
              controller.presentedTrackID == track.id else { return nil }
        return track
    }

    private var isShowing: Bool { activeTrack != nil }

    private var presentationAnimation: Animation? {
        guard !reduceMotion else { return nil }
        return isShowing
            ? .spring(response: 0.30, dampingFraction: 0.78)
            : .easeOut(duration: 0.16)
    }

    private func computeLayout(for proxy: GeometryProxy) -> QualityPopoverLayout {
        let safeRect = anchor.map { proxy[$0] }
        let hasValidAnchor = safeRect.map { !$0.isEmpty && $0.minX.isFinite && $0.minY.isFinite } ?? false
        let fallbackCenterX: CGFloat = proxy.size.width / 2
        let fallbackTopY: CGFloat = max(proxy.safeAreaInsets.top + 220, proxy.size.height - 290)
        let badgeMidX: CGFloat = hasValidAnchor ? (safeRect?.midX ?? fallbackCenterX) : fallbackCenterX
        let badgeMinY: CGFloat = hasValidAnchor ? (safeRect?.minY ?? fallbackTopY) : fallbackTopY

        let horizontalMargin: CGFloat = 16
        let bubbleWidth: CGFloat = min(244, max(216, proxy.size.width - horizontalMargin * 2))
        let maxLeftX: CGFloat = max(horizontalMargin, proxy.size.width - horizontalMargin - bubbleWidth)
        let bubbleLeftX: CGFloat = min(max(horizontalMargin, badgeMidX - bubbleWidth / 2), maxLeftX)
        let minArrowX: CGFloat = Self.cornerRadius + Self.arrowWidth / 2 + 6
        let maxArrowX: CGFloat = bubbleWidth - minArrowX
        let arrowLocalX: CGFloat = minArrowX <= maxArrowX
            ? min(max(minArrowX, badgeMidX - bubbleLeftX), maxArrowX)
            : bubbleWidth / 2

        let topLimit: CGFloat = max(proxy.safeAreaInsets.top + 12, 16)
        let arrowTipY: CGFloat = max(topLimit + 160, badgeMinY - 3)
        let maxBubbleHeight: CGFloat = max(160, arrowTipY - topLimit)
        return QualityPopoverLayout(
            bubbleWidth: bubbleWidth,
            bubbleLeftX: bubbleLeftX,
            arrowLocalX: arrowLocalX,
            topLimit: topLimit,
            maxBubbleHeight: maxBubbleHeight
        )
    }

    private func bubbleTransition(layout: QualityPopoverLayout) -> AnyTransition {
        if reduceMotion { return .opacity }
        let anchorPoint = layout.anchorUnitPoint
        return .asymmetric(
            insertion: .scale(scale: 0.78, anchor: anchorPoint).combined(with: .opacity),
            removal: .scale(scale: 0.86, anchor: anchorPoint).combined(with: .opacity)
        )
    }

    var body: some View {
        GeometryReader { proxy in
            let layout = computeLayout(for: proxy)
            ZStack(alignment: .topLeading) {
                if isShowing {
                    dismissScrim
                        .transition(.opacity)
                }
                if let track = activeTrack {
                    VStack(spacing: 0) {
                        Spacer(minLength: 0)
                        NowPlayingQualityQuickPopoverBubble(
                            track: track,
                            layout: layout,
                            cornerRadius: Self.cornerRadius,
                            arrowWidth: Self.arrowWidth,
                            arrowHeight: Self.arrowHeight,
                            onDismiss: { controller.dismiss() },
                            onOpenSourcePicker: { controller.openFullSourcePicker(for: track) }
                        )
                    }
                    .frame(width: layout.bubbleWidth, height: layout.maxBubbleHeight, alignment: .bottom)
                    .offset(x: layout.bubbleLeftX, y: layout.topLimit)
                    .transition(bubbleTransition(layout: layout))
                }
            }
            .frame(width: proxy.size.width, height: proxy.size.height, alignment: .topLeading)
            .animation(presentationAnimation, value: isShowing)
        }
        .allowsHitTesting(isShowing)
    }

    private var dismissScrim: some View {
        Color.black.opacity(0.04)
            .ignoresSafeArea()
            .contentShape(Rectangle())
            .onTapGesture {
                NowPlayingQualityHaptics.lightImpact()
                controller.dismiss()
            }
            .accessibilityLabel("关闭音质菜单")
            .accessibilityAddTraits(.isButton)
    }
}

/// Anchored dark frosted popover bubble rendered directly above the NowPlaying quality badge.
private struct NowPlayingQualityQuickPopoverBubble: View {
    let track: Track
    let layout: QualityPopoverLayout
    let cornerRadius: CGFloat
    let arrowWidth: CGFloat
    let arrowHeight: CGFloat
    let onDismiss: () -> Void
    let onOpenSourcePicker: () -> Void

    @EnvironmentObject private var player: PlayerService
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @AppStorage(PlaybackEnhancements.sizeLabels) private var showSizes = false
    @StateObject private var model = NowPlayingQualityQuickModel()
    @State private var listContentHeight: CGFloat = 0
    @State private var pendingSelectionID: String?
    @State private var dismissTask: Task<Void, Never>?

    private static let headerHeight: CGFloat = 44
    private static let footerHeight: CGFloat = 50

    private var loadKey: String {
        [
            String(track.id),
            player.servedQuality ?? "",
            player.currentExternalSourceID?.rawValue ?? "",
            player.playingDownloadID ?? "",
            player.playsCachedCopy ? "cache" : "",
            player.pinnedSource?.pin.token ?? ""
        ].joined(separator: "|")
    }

    var body: some View {
        let shape = QualityPopoverBubbleShape(
            cornerRadius: cornerRadius,
            arrowWidth: arrowWidth,
            arrowHeight: arrowHeight,
            arrowCenterX: layout.arrowLocalX
        )
        let chromeHeight: CGFloat = Self.headerHeight + Self.footerHeight + arrowHeight + 2
        let maxListHeight: CGFloat = max(56, layout.maxBubbleHeight - chromeHeight)
        let fallbackListHeight: CGFloat = CGFloat(max(model.rows.count, 1)) * 44 + 16
        let resolvedListHeight: CGFloat = listContentHeight > 0
            ? min(listContentHeight, maxListHeight)
            : min(fallbackListHeight, maxListHeight)

        VStack(spacing: 0) {
            popoverHeader
            hairlineDivider
            popoverBody(maxListHeight: maxListHeight, resolvedListHeight: resolvedListHeight)
            hairlineDivider
            switchSourceFooter
        }
        .padding(.bottom, arrowHeight)
        .frame(width: layout.bubbleWidth)
        .background { popoverBackground(shape: shape) }
        .overlay { popoverRimHighlight(shape: shape) }
        .clipShape(shape)
        .contentShape(shape)
        .shadow(color: .black.opacity(0.34), radius: 26, x: 0, y: 12)
        .accessibilityIdentifier("nowPlayingQualityPopover")
        .task(id: loadKey) {
            await model.load(track: track, player: player)
        }
        .onDisappear {
            dismissTask?.cancel()
            dismissTask = nil
            pendingSelectionID = nil
        }
    }

    private var popoverHeader: some View {
        let header = model.header(for: track, player: player)
        return HStack(spacing: 6) {
            Image(systemName: header.icon)
                .font(.system(size: 12.5, weight: .medium))
            Text(header.title)
                .font(.system(size: 13, weight: .regular))
                .lineLimit(1)
        }
        .foregroundStyle(.white.opacity(0.62))
        .padding(.top, 2)
        .frame(maxWidth: .infinity)
        .frame(height: Self.headerHeight)
        .padding(.horizontal, 18)
        .contentShape(Rectangle())
        .onTapGesture {}
    }

    @ViewBuilder
    private func popoverBody(maxListHeight: CGFloat, resolvedListHeight: CGFloat) -> some View {
        if model.isLoading && model.rows.isEmpty {
            HStack(spacing: 8) {
                ProgressView()
                    .controlSize(.small)
                    .tint(.white)
                Text("正在加载音质…")
                    .font(.system(size: 13))
                    .foregroundStyle(.white.opacity(0.68))
            }
            .frame(maxWidth: .infinity)
            .frame(height: 60)
        } else if model.rows.isEmpty {
            Text(model.statusMessage ?? String(localized: "当前音源暂无可切换音质"))
                .font(.system(size: 13))
                .foregroundStyle(.white.opacity(0.64))
                .multilineTextAlignment(.center)
                .padding(.horizontal, 18)
                .frame(maxWidth: .infinity, minHeight: 56)
        } else {
            ScrollView(.vertical, showsIndicators: listContentHeight > maxListHeight + 1) {
                VStack(spacing: 3) {
                    ForEach(model.rows) { row in
                        tierRow(row)
                    }
                }
                .padding(.horizontal, 8)
                .padding(.vertical, 8)
                .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { height in
                    if abs(height - listContentHeight) > 0.5 {
                        listContentHeight = height
                    }
                }
            }
            .frame(height: resolvedListHeight)
        }
    }

    private var switchSourceFooter: some View {
        Button {
            guard dismissTask == nil else { return }
            NowPlayingQualityHaptics.lightImpact()
            onOpenSourcePicker()
        } label: {
            HStack(spacing: 8) {
                Image(systemName: "arrow.triangle.2.circlepath")
                    .font(.system(size: 14.5, weight: .regular))
                    .foregroundStyle(.white.opacity(0.90))
                Text("切换音源")
                    .font(.system(size: 14.5, weight: .regular))
                    .foregroundStyle(.white.opacity(0.92))
                Spacer(minLength: 8)
                Image(systemName: "chevron.right")
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(.white.opacity(0.45))
            }
            .padding(.horizontal, 12)
            .frame(maxWidth: .infinity)
            .frame(height: Self.footerHeight - 8)
            .contentShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
        }
        .buttonStyle(QualityPopoverRowButtonStyle())
        .padding(.horizontal, 8)
        .padding(.vertical, 4)
        .accessibilityIdentifier("nowPlayingSwitchSource")
    }

    @ViewBuilder
    private func popoverBackground(shape: QualityPopoverBubbleShape) -> some View {
        if reduceTransparency {
            shape.fill(Color(white: 0.13).opacity(0.96))
        } else {
            ZStack {
                shape.fill(.ultraThinMaterial)
                shape.fill(Color.black.opacity(0.18))
                shape.fill(
                    LinearGradient(
                        colors: [.white.opacity(0.11), .white.opacity(0.02), .black.opacity(0.08)],
                        startPoint: .top,
                        endPoint: .bottom
                    )
                )
            }
            .environment(\.colorScheme, .dark)
        }
    }

    private func popoverRimHighlight(shape: QualityPopoverBubbleShape) -> some View {
        shape.strokeBorder(
            LinearGradient(
                colors: [
                    .white.opacity(0.32),
                    .white.opacity(0.12),
                    .white.opacity(0.10),
                    .white.opacity(0.22)
                ],
                startPoint: .topLeading,
                endPoint: .bottomTrailing
            ),
            lineWidth: 0.85
        )
    }

    private var hairlineDivider: some View {
        Rectangle()
            .fill(.white.opacity(0.11))
            .frame(height: 0.5)
            .padding(.horizontal, 20)
    }

    private func handleTierSelection(_ row: NowPlayingQualityQuickModel.TierRow) {
        guard dismissTask == nil else { return }
        NowPlayingQualityHaptics.selection()
        let alreadyActive = row.isSelected
        model.select(row, track: track, player: player)
        if alreadyActive || reduceMotion {
            onDismiss()
            return
        }
        withAnimation(.spring(response: 0.22, dampingFraction: 0.78)) {
            pendingSelectionID = row.id
        }
        dismissTask = Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(95))
            guard !Task.isCancelled else { return }
            onDismiss()
        }
    }

    private func tierRow(_ row: NowPlayingQualityQuickModel.TierRow) -> some View {
        let isSelected = pendingSelectionID != nil ? (pendingSelectionID == row.id) : row.isSelected
        return Button {
            handleTierSelection(row)
        } label: {
            HStack(spacing: 16) {
                Text(row.badgeText)
                    .font(.system(size: 13, weight: isSelected ? .semibold : .regular))
                    .foregroundStyle(isSelected ? Color.black.opacity(0.90) : Color.white.opacity(0.88))
                    .lineLimit(1)
                    .frame(minWidth: 62)
                    .padding(.horizontal, 9)
                    .frame(height: 27)
                    .background {
                        if isSelected {
                            Capsule()
                                .fill(Color.white)
                                .shadow(color: .black.opacity(0.18), radius: 4, x: 0, y: 1)
                        } else {
                            Capsule()
                                .fill(Color.white.opacity(0.03))
                        }
                    }
                    .overlay {
                        if !isSelected {
                            Capsule().strokeBorder(.white.opacity(0.38), lineWidth: 0.85)
                        }
                    }

                if showSizes, let sizeText = row.sizeText {
                    Text(sizeText)
                        .font(.system(size: 14.5, weight: isSelected ? .medium : .regular))
                        .monospacedDigit()
                        .foregroundStyle(isSelected ? Color.white.opacity(0.96) : Color.white.opacity(0.60))
                        .lineLimit(1)
                }

                Spacer(minLength: 4)

                if row.isDownloaded {
                    Image(systemName: "arrow.down.circle.fill")
                        .font(.system(size: 15.5, weight: .medium))
                        .foregroundStyle(isSelected ? Color.white.opacity(0.96) : Color.white.opacity(0.68))
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 7)
            .frame(maxWidth: .infinity, alignment: .leading)
            .contentShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
        }
        .buttonStyle(QualityPopoverRowButtonStyle())
        .animation(reduceMotion ? nil : .easeOut(duration: 0.16), value: isSelected)
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }
}

/// Frosted highlight + tactile micro-scale feedback for rows inside the quality
/// popover, including a brief pulse for quick taps inside the vertical scroll view.
private struct QualityPopoverRowButtonStyle: PrimitiveButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        QualityPopoverRowButton(configuration: configuration)
    }
}

private struct QualityPopoverRowButton: View {
    let configuration: PrimitiveButtonStyleConfiguration

    @State private var pulsing = false
    @State private var pulseTask: Task<Void, Never>?
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        Button(role: configuration.role, action: handleTap) {
            configuration.label
        }
        .buttonStyle(QualityPopoverRowPressReader(
            pulsing: pulsing,
            reduceMotion: reduceMotion
        ))
        .onDisappear {
            pulseTask?.cancel()
            pulseTask = nil
            pulsing = false
        }
    }

    private func handleTap() {
        pulseTask?.cancel()
        pulsing = true
        configuration.trigger()
        pulseTask = Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(120))
            guard !Task.isCancelled else { return }
            pulsing = false
        }
    }
}

private struct QualityPopoverRowPressReader: ButtonStyle {
    let pulsing: Bool
    let reduceMotion: Bool

    func makeBody(configuration: Configuration) -> some View {
        let active = configuration.isPressed || pulsing
        configuration.label
            .background {
                RoundedRectangle(cornerRadius: 14, style: .continuous)
                    .fill(.white.opacity(active ? 0.13 : 0))
            }
            .scaleEffect(active && !reduceMotion ? 0.97 : 1.0)
            .animation(
                reduceMotion ? nil : (active
                    ? .easeOut(duration: 0.08)
                    : .spring(response: 0.24, dampingFraction: 0.78)),
                value: active
            )
    }
}

/// Rounded popover container with an integrated downward pointer arrow and
/// smooth shoulder fillets on its bottom edge.
private struct QualityPopoverBubbleShape: InsettableShape {
    let cornerRadius: CGFloat
    let arrowWidth: CGFloat
    let arrowHeight: CGFloat
    var arrowCenterX: CGFloat
    var insetAmount: CGFloat = 0

    var animatableData: CGFloat {
        get { arrowCenterX }
        set { arrowCenterX = newValue }
    }

    func inset(by amount: CGFloat) -> Self {
        var copy = self
        copy.insetAmount += amount
        return copy
    }

    func path(in rect: CGRect) -> Path {
        let box = rect.insetBy(dx: insetAmount, dy: insetAmount)
        guard box.width > 0, box.height > arrowHeight else { return Path() }

        let bodyBottom = box.maxY - arrowHeight
        let r = min(cornerRadius, box.width / 2, (bodyBottom - box.minY) / 2)
        let halfArrow = arrowWidth / 2
        let fillet: CGFloat = 4
        let minArrowX = box.minX + r + halfArrow + fillet + 2
        let maxArrowX = box.maxX - r - halfArrow - fillet - 2
        let ax = minArrowX <= maxArrowX
            ? min(max(arrowCenterX, minArrowX), maxArrowX)
            : box.midX

        var path = Path()
        path.move(to: CGPoint(x: box.minX + r, y: box.minY))
        path.addLine(to: CGPoint(x: box.maxX - r, y: box.minY))
        path.addArc(
            center: CGPoint(x: box.maxX - r, y: box.minY + r),
            radius: r,
            startAngle: .degrees(-90),
            endAngle: .degrees(0),
            clockwise: false
        )
        path.addLine(to: CGPoint(x: box.maxX, y: bodyBottom - r))
        path.addArc(
            center: CGPoint(x: box.maxX - r, y: bodyBottom - r),
            radius: r,
            startAngle: .degrees(0),
            endAngle: .degrees(90),
            clockwise: false
        )
        path.addLine(to: CGPoint(x: ax + halfArrow + fillet, y: bodyBottom))
        path.addQuadCurve(
            to: CGPoint(x: ax + halfArrow - 1.5, y: bodyBottom + 1.8),
            control: CGPoint(x: ax + halfArrow, y: bodyBottom)
        )
        path.addLine(to: CGPoint(x: ax + 1.8, y: box.maxY - 1.5))
        path.addQuadCurve(
            to: CGPoint(x: ax - 1.8, y: box.maxY - 1.5),
            control: CGPoint(x: ax, y: box.maxY)
        )
        path.addLine(to: CGPoint(x: ax - halfArrow + 1.5, y: bodyBottom + 1.8))
        path.addQuadCurve(
            to: CGPoint(x: ax - halfArrow - fillet, y: bodyBottom),
            control: CGPoint(x: ax - halfArrow, y: bodyBottom)
        )
        path.addLine(to: CGPoint(x: box.minX + r, y: bodyBottom))
        path.addArc(
            center: CGPoint(x: box.minX + r, y: bodyBottom - r),
            radius: r,
            startAngle: .degrees(90),
            endAngle: .degrees(180),
            clockwise: false
        )
        path.addLine(to: CGPoint(x: box.minX, y: box.minY + r))
        path.addArc(
            center: CGPoint(x: box.minX + r, y: box.minY + r),
            radius: r,
            startAngle: .degrees(180),
            endAngle: .degrees(270),
            clockwise: false
        )
        path.closeSubpath()
        return path
    }
}
