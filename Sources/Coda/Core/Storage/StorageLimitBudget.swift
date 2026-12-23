import Foundation

/// One storage usage bucket that can be included in total storage-limit accounting.
/// Categories with `isAutoEvictable == false` contribute to the included total but
/// are strictly protected from automatic eviction.
enum StorageLimitCategory: String, CaseIterable, Identifiable, Hashable, Codable, Sendable {
    case musicCache
    case imageCache
    case temporary
    case library
    case networkCache
    case diagnostics
    case downloads
    case offlineIndex
    case account
    case application
    case other

    var id: String { rawValue }

    /// Whether automatic over-limit cleanup is allowed to reclaim space from this category.
    var isAutoEvictable: Bool {
        switch self {
        case .musicCache, .imageCache, .temporary, .library, .networkCache, .diagnostics:
            return true
        case .downloads, .offlineIndex, .account, .application, .other:
            return false
        }
    }

    /// Default checked set for new installs and upgrades from older builds.
    static let defaultIncluded: Set<StorageLimitCategory> = [
        .musicCache,
        .imageCache,
        .temporary,
        .library,
        .networkCache,
        .diagnostics,
    ]

    /// Strict safety priority order when reclaiming space on over-limit.
    /// Non-evictable categories never appear here.
    static let evictionOrder: [StorageLimitCategory] = [
        .temporary,
        .networkCache,
        .diagnostics,
        .library,
        .imageCache,
        .musicCache,
    ]

    /// Categories shown in the checklist on the current platform.
    static var visibleCases: [StorageLimitCategory] {
        #if os(macOS)
        // macOS shares /tmp across apps so `StorageSpaceModel` does not measure `.temporary`.
        allCases.filter { $0 != .temporary }
        #else
        allCases
        #endif
    }

    var title: String {
        switch self {
        case .musicCache: return String(localized: "歌曲缓存")
        case .imageCache: return String(localized: "图片缓存")
        case .temporary: return String(localized: "临时文件")
        case .library: return String(localized: "歌单与曲库快照")
        case .networkCache: return String(localized: "网络缓存")
        case .diagnostics: return String(localized: "诊断记录")
        case .downloads: return String(localized: "已下载")
        case .offlineIndex: return String(localized: "下载索引")
        case .account: return String(localized: "账号资料")
        case .application: return String(localized: "应用本体")
        case .other: return String(localized: "设置与其他")
        }
    }

    var nonEvictableNotice: String? {
        isAutoEvictable ? nil : String(localized: "仅计入占用统计，不会自动删除")
    }
}

/// One planned step in an over-limit eviction pass.
struct StorageLimitEvictionStep: Equatable, Sendable {
    let category: StorageLimitCategory
    let availableBytes: Int64
    let targetReclaimBytes: Int64
}

/// Pure, side-effect-free evaluation of total included storage vs. the configured limit.
struct StorageLimitEvaluation: Equatable, Sendable {
    let includedBytes: Int64
    let evictableIncludedBytes: Int64
    let nonEvictableIncludedBytes: Int64
    let limitBytes: Int64
    let bytesToReclaim: Int64
    let steps: [StorageLimitEvictionStep]
    /// True when checked non-evictable categories alone exceed the limit, or even
    /// clearing every checked auto-evictable category cannot close the deficit.
    let exceedsLimitEvenAfterEviction: Bool
}

/// Pure planner that sums included categories and distributes any deficit across
/// checked auto-evictable categories in `StorageLimitCategory.evictionOrder`.
enum StorageLimitPlanner {
    static func evaluate(
        usage: [StorageLimitCategory: Int64],
        included: Set<StorageLimitCategory>,
        limitBytes: Int64
    ) -> StorageLimitEvaluation {
        let clampedLimit = max(0, limitBytes)
        var includedTotal: Int64 = 0
        var evictableTotal: Int64 = 0
        var nonEvictableTotal: Int64 = 0

        for category in included {
            let bytes = max(0, usage[category] ?? 0)
            includedTotal += bytes
            if category.isAutoEvictable {
                evictableTotal += bytes
            } else {
                nonEvictableTotal += bytes
            }
        }

        let deficit = max(0, includedTotal - clampedLimit)
        guard deficit > 0 else {
            return StorageLimitEvaluation(
                includedBytes: includedTotal,
                evictableIncludedBytes: evictableTotal,
                nonEvictableIncludedBytes: nonEvictableTotal,
                limitBytes: clampedLimit,
                bytesToReclaim: 0,
                steps: [],
                exceedsLimitEvenAfterEviction: false
            )
        }

        var remaining = deficit
        var steps: [StorageLimitEvictionStep] = []
        for category in StorageLimitCategory.evictionOrder {
            guard remaining > 0 else { break }
            guard category.isAutoEvictable, included.contains(category) else { continue }
            let available = max(0, usage[category] ?? 0)
            guard available > 0 else { continue }
            let target = min(available, remaining)
            steps.append(
                StorageLimitEvictionStep(
                    category: category,
                    availableBytes: available,
                    targetReclaimBytes: target
                )
            )
            remaining -= target
        }

        return StorageLimitEvaluation(
            includedBytes: includedTotal,
            evictableIncludedBytes: evictableTotal,
            nonEvictableIncludedBytes: nonEvictableTotal,
            limitBytes: clampedLimit,
            bytesToReclaim: deficit,
            steps: steps,
            exceedsLimitEvenAfterEviction: remaining > 0
        )
    }
}

/// Outcome of one bounded over-limit enforcement pass.
struct StorageLimitEnforcementReport: Equatable, Sendable {
    let includedBytesBefore: Int64
    let includedBytesAfter: Int64
    let limitBytes: Int64
    let initialDeficitBytes: Int64
    let reclaimedByCategory: [StorageLimitCategory: Int64]
    let totalReclaimedBytes: Int64
    let remainingDeficitBytes: Int64
    /// True when all checked auto-evictable categories were exhausted while total
    /// included usage remained above `limitBytes` (e.g., non-evictable items exceed
    /// the limit or remaining files are actively protected).
    let exhausted: Bool
    /// Exact sequence of categories asked to reclaim space in this pass.
    let visitedOrder: [StorageLimitCategory]
}

/// Executes a single bounded eviction pass in strict `StorageLimitCategory.evictionOrder`.
/// Never visits a non-evictable or unchecked category, and always terminates after at
/// most one pass over `evictionOrder` even if protected items keep usage above limit.
enum StorageLimitEnforcer {
    static func enforce(
        usage: [StorageLimitCategory: Int64],
        included: Set<StorageLimitCategory>,
        limitBytes: Int64,
        reclaim: (_ category: StorageLimitCategory, _ targetBytes: Int64) async -> Int64
    ) async -> StorageLimitEnforcementReport {
        let clampedLimit = max(0, limitBytes)
        var currentUsage: [StorageLimitCategory: Int64] = [:]
        for category in StorageLimitCategory.allCases {
            currentUsage[category] = max(0, usage[category] ?? 0)
        }

        let includedBefore = included.reduce(Int64(0)) { $0 + (currentUsage[$1] ?? 0) }
        let initialDeficit = max(0, includedBefore - clampedLimit)
        guard initialDeficit > 0 else {
            return StorageLimitEnforcementReport(
                includedBytesBefore: includedBefore,
                includedBytesAfter: includedBefore,
                limitBytes: clampedLimit,
                initialDeficitBytes: 0,
                reclaimedByCategory: [:],
                totalReclaimedBytes: 0,
                remainingDeficitBytes: 0,
                exhausted: false,
                visitedOrder: []
            )
        }

        var remainingDeficit = initialDeficit
        var reclaimedByCategory: [StorageLimitCategory: Int64] = [:]
        var totalReclaimed: Int64 = 0
        var visitedOrder: [StorageLimitCategory] = []

        for category in StorageLimitCategory.evictionOrder {
            guard remainingDeficit > 0 else { break }
            guard category.isAutoEvictable, included.contains(category) else { continue }
            let available = currentUsage[category] ?? 0
            guard available > 0 else { continue }

            visitedOrder.append(category)
            // Ask for the full remaining deficit so a category whose cached byte estimate
            // was slightly stale can still reclaim enough if it actually holds more bytes.
            let freed = max(0, await reclaim(category, remainingDeficit))
            if freed > 0 {
                reclaimedByCategory[category] = freed
                totalReclaimed += freed
                currentUsage[category] = max(0, available - freed)
                remainingDeficit = max(0, remainingDeficit - freed)
            }
        }

        let includedAfter = max(0, includedBefore - totalReclaimed)
        return StorageLimitEnforcementReport(
            includedBytesBefore: includedBefore,
            includedBytesAfter: includedAfter,
            limitBytes: clampedLimit,
            initialDeficitBytes: initialDeficit,
            reclaimedByCategory: reclaimedByCategory,
            totalReclaimedBytes: totalReclaimed,
            remainingDeficitBytes: remainingDeficit,
            exhausted: remainingDeficit > 0,
            visitedOrder: visitedOrder
        )
    }
}

/// Low-level directory measurement and oldest-first file pruning helpers used by
/// `StorageBudgetCoordinator` off the main thread.
enum StorageDirectoryPruner {
    private static let sizeKeys: Set<URLResourceKey> = [
        .isDirectoryKey, .isRegularFileKey, .isSymbolicLinkKey,
        .totalFileAllocatedSizeKey, .fileAllocatedSizeKey, .fileSizeKey,
    ]
    private static let pruneKeys: Set<URLResourceKey> = [
        .isDirectoryKey, .isRegularFileKey, .isSymbolicLinkKey,
        .totalFileAllocatedSizeKey, .fileAllocatedSizeKey, .fileSizeKey,
        .contentModificationDateKey,
    ]

    nonisolated static func allocatedSize(of url: URL) -> Int64 {
        guard let values = try? url.resourceValues(forKeys: sizeKeys),
              values.isSymbolicLink != true,
              values.isRegularFile == true else { return 0 }
        return Int64(max(0, values.totalFileAllocatedSize ?? values.fileAllocatedSize ?? values.fileSize ?? 0))
    }

    nonisolated static func directoryBytes(
        _ urls: [URL],
        sparing: [URL] = [],
        excludingPaths: Set<String> = [],
        excludingDirectory: URL? = nil,
        excludingExtensions: Set<String> = []
    ) -> Int64 {
        let manager = FileManager.default
        let spared = sparing.map { $0.standardizedFileURL.path }
        let excludedDirPath = excludingDirectory?.standardizedFileURL.path
        var visited: Set<String> = []
        var total: Int64 = 0

        func isSpared(_ path: String) -> Bool {
            spared.contains { path == $0 || path.hasPrefix($0 + "/") }
        }

        func countFile(_ url: URL) {
            let path = url.standardizedFileURL.path
            guard !isSpared(path), !excludingPaths.contains(path) else { return }
            if let excludedDirPath,
               (path == excludedDirPath || path.hasPrefix(excludedDirPath + "/")),
               excludingExtensions.contains(url.pathExtension) {
                return
            }
            guard visited.insert(path).inserted else { return }
            guard let info = try? url.resourceValues(forKeys: sizeKeys),
                  info.isSymbolicLink != true,
                  info.isRegularFile == true else { return }
            total += Int64(max(0, info.totalFileAllocatedSize ?? info.fileAllocatedSize ?? info.fileSize ?? 0))
        }

        for root in urls {
            let rootPath = root.standardizedFileURL.path
            guard !isSpared(rootPath), manager.fileExists(atPath: rootPath) else { continue }
            guard (try? root.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink) != true else { continue }
            countFile(root)
            guard let enumerator = manager.enumerator(
                at: root,
                includingPropertiesForKeys: Array(sizeKeys),
                options: []
            ) else { continue }
            for case let fileURL as URL in enumerator {
                let path = fileURL.standardizedFileURL.path
                if isSpared(path) || (try? fileURL.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink) == true {
                    enumerator.skipDescendants()
                    continue
                }
                countFile(fileURL)
            }
        }
        return total
    }

    /// Removes the oldest regular files inside `urls` until at least `targetReclaimBytes`
    /// have been freed. Directories listed in `urls` themselves are preserved (emptied, not
    /// deleted). Files modified on or after `keepingModifiedAfter`, symlinks, and anything
    /// inside `sparing` are left untouched.
    nonisolated static func pruneOldestFiles(
        in urls: [URL],
        targetReclaimBytes: Int64,
        keepingModifiedAfter cutoff: Date? = nil,
        sparing: [URL] = []
    ) -> Int64 {
        guard targetReclaimBytes > 0 else { return 0 }
        let manager = FileManager.default
        let spared = sparing.map { $0.standardizedFileURL.path }
        let rootPaths = Set(urls.map { $0.standardizedFileURL.path })

        func isSpared(_ path: String) -> Bool {
            spared.contains { path == $0 || path.hasPrefix($0 + "/") }
        }

        struct Candidate {
            let url: URL
            let size: Int64
            let modifiedAt: Date
        }

        var candidates: [Candidate] = []
        var visited: Set<String> = []
        var scannedDirs: [URL] = []

        func collect(_ url: URL) {
            let path = url.standardizedFileURL.path
            guard !isSpared(path), visited.insert(path).inserted else { return }
            guard let info = try? url.resourceValues(forKeys: pruneKeys),
                  info.isSymbolicLink != true,
                  info.isRegularFile == true else { return }
            let modified = info.contentModificationDate ?? .distantPast
            if let cutoff, modified >= cutoff { return }
            let size = Int64(max(0, info.totalFileAllocatedSize ?? info.fileAllocatedSize ?? info.fileSize ?? 0))
            candidates.append(Candidate(url: url, size: size, modifiedAt: modified))
        }

        for root in urls {
            let rootPath = root.standardizedFileURL.path
            guard !isSpared(rootPath), manager.fileExists(atPath: rootPath) else { continue }
            var isDir: ObjCBool = false
            guard manager.fileExists(atPath: rootPath, isDirectory: &isDir) else { continue }
            guard (try? root.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink) != true else { continue }
            if !isDir.boolValue {
                collect(root)
                continue
            }
            guard let enumerator = manager.enumerator(
                at: root,
                includingPropertiesForKeys: Array(pruneKeys),
                options: []
            ) else { continue }
            for case let fileURL as URL in enumerator {
                let path = fileURL.standardizedFileURL.path
                if isSpared(path) || (try? fileURL.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink) == true {
                    enumerator.skipDescendants()
                    continue
                }
                let info = try? fileURL.resourceValues(forKeys: [.isDirectoryKey])
                if info?.isDirectory == true {
                    scannedDirs.append(fileURL)
                } else {
                    collect(fileURL)
                }
            }
        }

        candidates.sort { lhs, rhs in
            if lhs.modifiedAt != rhs.modifiedAt { return lhs.modifiedAt < rhs.modifiedAt }
            return lhs.size > rhs.size
        }

        var reclaimed: Int64 = 0
        for item in candidates where reclaimed < targetReclaimBytes {
            do {
                try manager.removeItem(at: item.url)
                reclaimed += item.size
            } catch {
                continue
            }
        }

        // Remove subdirectories that became empty without removing any top-level root.
        for dir in scannedDirs.sorted(by: { $0.path.count > $1.path.count }) {
            let path = dir.standardizedFileURL.path
            guard !rootPaths.contains(path), !isSpared(path) else { continue }
            if (try? manager.contentsOfDirectory(atPath: path))?.isEmpty == true {
                try? manager.removeItem(at: dir)
            }
        }

        return reclaimed
    }
}

/// Coordinates total storage-limit accounting and background over-limit cleanup across
/// all checked `StorageLimitCategory` buckets without scanning the disk on every audio
/// cache write.
actor StorageBudgetCoordinator {
    static let shared = StorageBudgetCoordinator()

    /// Non-audio directory measurements are reused for 45 seconds before re-measuring
    /// asynchronously in the background.
    static let nonAudioCacheTTL: TimeInterval = 45
    /// Minimum spacing between passive background checks triggered by audio cache writes.
    static let passiveMutationCooldown: TimeInterval = 5

    private struct CachedMetric {
        var bytes: Int64
        var measuredAt: Date
    }

    private var metrics: [StorageLimitCategory: CachedMetric] = [:]
    private var qishuiCacheMetric: CachedMetric?
    private var motionCoversMetric: CachedMetric?
    private var isEnforcing = false
    private var pendingPassiveRecheck = false
    private var lastPassiveTriggerAt: Date?

    /// Seeds cached category byte counts from a freshly computed `StorageUsageSnapshot`
    /// (e.g., when opening Settings › 存储空间) so background enforcement avoids duplicate scans.
    func seed(from snapshot: StorageUsageSnapshot) {
        let now = snapshot.measuredAt
        for category in StorageLimitCategory.allCases {
            if let value = snapshot.bytes(for: category) {
                metrics[category] = CachedMetric(bytes: value, measuredAt: now)
            }
        }
    }

    /// Invalidates one or more cached categories (for example after a manual user deletion).
    func invalidate(_ categories: Set<StorageLimitCategory>? = nil) {
        if let categories {
            for category in categories {
                metrics.removeValue(forKey: category)
                if category == .musicCache { qishuiCacheMetric = nil }
                if category == .imageCache { motionCoversMetric = nil }
            }
        } else {
            metrics.removeAll()
            qishuiCacheMetric = nil
            motionCoversMetric = nil
        }
    }

    /// Fast estimate of recoverable auto-evictable bytes for `AutomaticCacheLimit`,
    /// reusing in-memory `AudioCache`/`ImageCache` counters and TTL-cached metrics.
    func recoverableBytesForAutomaticLimit(included: Set<StorageLimitCategory>) async -> Int64 {
        let evictable = included.filter(\.isAutoEvictable)
        guard !evictable.isEmpty else { return 0 }
        let usage = await usageByCategory(for: evictable, forceRefresh: false)
        return evictable.reduce(Int64(0)) { $0 + max(0, usage[$1] ?? 0) }
    }

    /// Measures (or returns TTL-cached) byte counts for `categories`.
    /// `AudioCache` and `ImageCache` use O(1) in-memory byte counters; non-audio
    /// directories are cached for `nonAudioCacheTTL` seconds and scanned off-main.
    func usageByCategory(
        for categories: Set<StorageLimitCategory>,
        forceRefresh: Bool = false
    ) async -> [StorageLimitCategory: Int64] {
        let now = Date()
        var result: [StorageLimitCategory: Int64] = [:]
        var staleNonAudio: Set<StorageLimitCategory> = []

        for category in categories {
            switch category {
            case .musicCache:
                let audioBytes = (try? await AudioCache.shared.fastUsageBytes()) ?? 0
                let qishuiBytes = await cachedQishuiBytes(now: now, forceRefresh: forceRefresh)
                let total = max(0, audioBytes) + max(0, qishuiBytes)
                result[.musicCache] = total
                metrics[.musicCache] = CachedMetric(bytes: total, measuredAt: now)

            case .imageCache:
                let imgBytes = (try? await ImageCache.shared.fastDiskBytes()) ?? 0
                let motionBytes = await cachedMotionCoverBytes(now: now, forceRefresh: forceRefresh)
                let total = max(0, imgBytes) + max(0, motionBytes)
                result[.imageCache] = total
                metrics[.imageCache] = CachedMetric(bytes: total, measuredAt: now)

            default:
                if !forceRefresh,
                   let cached = metrics[category],
                   now.timeIntervalSince(cached.measuredAt) < Self.nonAudioCacheTTL {
                    result[category] = cached.bytes
                } else {
                    staleNonAudio.insert(category)
                }
            }
        }

        if !staleNonAudio.isEmpty {
            let measured = await measureNonAudioCategories(staleNonAudio)
            let measuredAt = Date()
            for (category, bytes) in measured {
                metrics[category] = CachedMetric(bytes: bytes, measuredAt: measuredAt)
                if categories.contains(category) {
                    result[category] = bytes
                }
            }
        }

        return result
    }

    /// Lightweight fire-and-forget entry point called after `AudioCache.shared` commits
    /// a write or releases a lease. Coalesced and executed in background `.utility` priority
    /// so playback and cache writes never block on disk scans.
    nonisolated func scheduleAfterAudioCacheMutation() {
        Task.detached(priority: .utility) {
            await StorageBudgetCoordinator.shared.handlePassiveMutation()
        }
    }

    /// Runs a total-usage limit check using the live `SettingsManager` settings.
    func enforceCurrentSettings(forceRefresh: Bool = false, reason: String) async -> StorageLimitEnforcementReport {
        let (limitMB, included) = await MainActor.run { () -> (Int, Set<StorageLimitCategory>) in
            let settings = SettingsManager.shared
            return (settings.audioCacheAutomatic ? -1 : settings.audioCacheSizeMB, settings.storageLimitIncludedCategories)
        }
        let resolvedLimitMB: Int
        if limitMB < 0 {
            resolvedLimitMB = await SettingsManager.shared.effectiveAudioCacheSizeMB(refresh: forceRefresh)
        } else {
            resolvedLimitMB = limitMB
        }
        return await enforce(limitMB: resolvedLimitMB, included: included, forceRefresh: forceRefresh, reason: reason)
    }

    /// Evaluates total usage across `included` categories against `limitMB` and reclaims
    /// space in strict safety order when over limit.
    func enforce(
        limitMB: Int,
        included: Set<StorageLimitCategory>,
        forceRefresh: Bool = false,
        reason: String
    ) async -> StorageLimitEnforcementReport {
        let limitBytes = Int64(max(0, limitMB)) * 1_000_000
        guard !included.isEmpty else {
            return StorageLimitEnforcementReport(
                includedBytesBefore: 0,
                includedBytesAfter: 0,
                limitBytes: limitBytes,
                initialDeficitBytes: 0,
                reclaimedByCategory: [:],
                totalReclaimedBytes: 0,
                remainingDeficitBytes: 0,
                exhausted: false,
                visitedOrder: []
            )
        }

        if isEnforcing {
            pendingPassiveRecheck = true
            let cachedUsage = await usageByCategory(for: included, forceRefresh: false)
            let before = included.reduce(Int64(0)) { $0 + max(0, cachedUsage[$1] ?? 0) }
            let deficit = max(0, before - limitBytes)
            return StorageLimitEnforcementReport(
                includedBytesBefore: before,
                includedBytesAfter: before,
                limitBytes: limitBytes,
                initialDeficitBytes: deficit,
                reclaimedByCategory: [:],
                totalReclaimedBytes: 0,
                remainingDeficitBytes: deficit,
                exhausted: false,
                visitedOrder: []
            )
        }

        isEnforcing = true
        defer { isEnforcing = false }

        let usage = await usageByCategory(for: included, forceRefresh: forceRefresh)

        let report = await StorageLimitEnforcer.enforce(
            usage: usage,
            included: included,
            limitBytes: limitBytes
        ) { category, targetBytes in
            await self.reclaimAndRecord(
                category: category,
                targetBytes: targetBytes,
                baselineUsage: usage[category] ?? 0
            )
        }

        if (report.reclaimedByCategory[.musicCache] ?? 0) > 0 {
            await DownloadManager.shared.refreshCachedTracks()
        }

        if report.totalReclaimedBytes > 0 || report.exhausted {
            let beforeText = ByteCountFormatter.string(fromByteCount: report.includedBytesBefore, countStyle: .file)
            let afterText = ByteCountFormatter.string(fromByteCount: report.includedBytesAfter, countStyle: .file)
            let limitText = ByteCountFormatter.string(fromByteCount: report.limitBytes, countStyle: .file)
            let reclaimedText = ByteCountFormatter.string(fromByteCount: report.totalReclaimedBytes, countStyle: .file)
            let breakdown = StorageLimitCategory.evictionOrder.compactMap { category -> String? in
                guard let freed = report.reclaimedByCategory[category], freed > 0 else { return nil }
                return "\(category.rawValue)=\(ByteCountFormatter.string(fromByteCount: freed, countStyle: .file))"
            }.joined(separator: ", ")
            if report.exhausted {
                RunLog.warning(
                    .storage,
                    "总占用上限清理(\(reason))：已释放 \(reclaimedText)（\(beforeText) → \(afterText) / 上限 \(limitText)），可清理项已耗尽" + (breakdown.isEmpty ? "" : " [\(breakdown)]")
                )
            } else {
                RunLog.info(
                    .storage,
                    "总占用上限清理(\(reason))：已释放 \(reclaimedText)（\(beforeText) → \(afterText) / 上限 \(limitText)）" + (breakdown.isEmpty ? "" : " [\(breakdown)]")
                )
            }
        }

        if pendingPassiveRecheck {
            pendingPassiveRecheck = false
            Task.detached(priority: .utility) {
                try? await Task.sleep(for: .seconds(StorageBudgetCoordinator.passiveMutationCooldown))
                await StorageBudgetCoordinator.shared.handlePassiveMutation()
            }
        }
        return report
    }

    // MARK: - Private helpers

    private func handlePassiveMutation() async {
        let now = Date()
        if let last = lastPassiveTriggerAt, now.timeIntervalSince(last) < Self.passiveMutationCooldown {
            pendingPassiveRecheck = true
            return
        }
        lastPassiveTriggerAt = now
        _ = await enforceCurrentSettings(forceRefresh: false, reason: "audio-cache-write")
    }

    private func cachedQishuiBytes(now: Date, forceRefresh: Bool) async -> Int64 {
        if !forceRefresh,
           let cached = qishuiCacheMetric,
           now.timeIntervalSince(cached.measuredAt) < Self.nonAudioCacheTTL {
            return cached.bytes
        }
        let dir = ContentDecryption.qishuiDirectory
        let bytes = await Task.detached(priority: .utility) {
            StorageDirectoryPruner.directoryBytes([dir])
        }.value
        qishuiCacheMetric = CachedMetric(bytes: bytes, measuredAt: Date())
        return bytes
    }

    private func cachedMotionCoverBytes(now: Date, forceRefresh: Bool) async -> Int64 {
        if !forceRefresh,
           let cached = motionCoversMetric,
           now.timeIntervalSince(cached.measuredAt) < Self.nonAudioCacheTTL {
            return cached.bytes
        }
        let dir = CodaPaths.motionCovers
        let bytes = await Task.detached(priority: .utility) {
            StorageDirectoryPruner.directoryBytes([dir])
        }.value
        motionCoversMetric = CachedMetric(bytes: bytes, measuredAt: Date())
        return bytes
    }

    private func measureNonAudioCategories(_ categories: Set<StorageLimitCategory>) async -> [StorageLimitCategory: Int64] {
        // Only fall back to a full sandbox scan when `.other` is actually checked.
        if categories.contains(.other) {
            let imagesDir = ImageCache.shared.directory
            let musicCaches = await MainActor.run { StorageSpaceModel.musicCacheDirectories }
            let appLocations = await MainActor.run { StorageSpaceModel.appDataLocations }
            let downloadDir = OfflineStore.shared.directory.appendingPathComponent("downloads")
            let audioFiles = (try? await OfflineStore.shared.storageFiles()) ?? []
            let reader = StorageUsageReader(
                roots: CodaPaths.storageRoots + [imagesDir, Bundle.main.bundleURL] + musicCaches,
                imageDirectory: imagesDir,
                musicCacheDirectories: musicCaches,
                downloadDirectory: downloadDir,
                volumeURL: CodaPaths.applicationSupport,
                appDataLocations: appLocations
            )
            let snapshot = await reader.read(audioFiles: audioFiles)
            var all: [StorageLimitCategory: Int64] = [:]
            for category in StorageLimitCategory.allCases {
                if let value = snapshot.bytes(for: category) {
                    all[category] = value
                }
            }
            return all
        }

        let appLocations = await MainActor.run { StorageSpaceModel.appDataLocations }
        let needsOfflineFiles = categories.contains(.downloads) || categories.contains(.offlineIndex)
        let audioFiles = needsOfflineFiles ? ((try? await OfflineStore.shared.storageFiles()) ?? []) : []
        let downloadDir = OfflineStore.shared.directory.appendingPathComponent("downloads")
        let qishuiDir = ContentDecryption.qishuiDirectory

        return await Task.detached(priority: .utility) {
            var measured: [StorageLimitCategory: Int64] = [:]
            let assetPaths = Set(audioFiles.map { $0.url.standardizedFileURL.path })

            func locations(for kind: AppDataKind) -> [URL] {
                appLocations.filter { $0.kind == kind }.map(\.url)
            }

            for category in categories {
                switch category {
                case .temporary:
                    measured[.temporary] = StorageDirectoryPruner.directoryBytes(
                        locations(for: .temporary),
                        sparing: [qishuiDir]
                    )
                case .library:
                    measured[.library] = StorageDirectoryPruner.directoryBytes(locations(for: .library))
                case .networkCache:
                    measured[.networkCache] = StorageDirectoryPruner.directoryBytes(locations(for: .networkCache))
                case .diagnostics:
                    measured[.diagnostics] = StorageDirectoryPruner.directoryBytes(locations(for: .diagnostics))
                case .offlineIndex:
                    measured[.offlineIndex] = StorageDirectoryPruner.directoryBytes(
                        locations(for: .offlineIndex),
                        excludingPaths: assetPaths,
                        excludingDirectory: downloadDir,
                        excludingExtensions: ["audio", "resume"]
                    )
                case .account:
                    measured[.account] = StorageDirectoryPruner.directoryBytes(locations(for: .account))
                case .application:
                    measured[.application] = StorageDirectoryPruner.directoryBytes(locations(for: .application))
                case .downloads:
                    var seenDownloads: Set<String> = []
                    var downloadBytes: Int64 = 0
                    for file in audioFiles {
                        let path = file.url.standardizedFileURL.path
                        guard seenDownloads.insert(path).inserted else { continue }
                        downloadBytes += StorageDirectoryPruner.allocatedSize(of: file.url)
                    }
                    if let enumerator = FileManager.default.enumerator(
                        at: downloadDir,
                        includingPropertiesForKeys: [.isRegularFileKey, .isSymbolicLinkKey, .totalFileAllocatedSizeKey, .fileAllocatedSizeKey, .fileSizeKey],
                        options: []
                    ) {
                        for case let fileURL as URL in enumerator {
                            if (try? fileURL.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink) == true {
                                enumerator.skipDescendants()
                                continue
                            }
                            guard ["audio", "resume"].contains(fileURL.pathExtension) else { continue }
                            let path = fileURL.standardizedFileURL.path
                            guard seenDownloads.insert(path).inserted else { continue }
                            downloadBytes += StorageDirectoryPruner.allocatedSize(of: fileURL)
                        }
                    }
                    measured[.downloads] = downloadBytes
                case .musicCache, .imageCache, .other:
                    break
                }
            }
            return measured
        }.value
    }

    private func reclaimAndRecord(
        category: StorageLimitCategory,
        targetBytes: Int64,
        baselineUsage: Int64
    ) async -> Int64 {
        let freed = await reclaim(category: category, targetBytes: targetBytes)
        if freed > 0 {
            let previous = metrics[category]?.bytes ?? baselineUsage
            metrics[category] = CachedMetric(bytes: max(0, previous - freed), measuredAt: Date())
        }
        return freed
    }

    private func reclaim(category: StorageLimitCategory, targetBytes: Int64) async -> Int64 {
        guard category.isAutoEvictable, targetBytes > 0 else { return 0 }
        let appLocations = await MainActor.run { StorageSpaceModel.appDataLocations }
        func urls(for kind: AppDataKind) -> [URL] {
            appLocations.filter { $0.kind == kind }.map(\.url)
        }

        switch category {
        case .temporary:
            // Strictly skip files modified within `inUseWindow` (active downloads / streaming writes)
            // and spare `qishuiDirectory` (managed under `.musicCache`).
            let tempURLs = urls(for: .temporary)
            guard !tempURLs.isEmpty else { return 0 }
            let cutoff = Date().addingTimeInterval(-StorageSpaceModel.inUseWindow)
            let qishuiDir = ContentDecryption.qishuiDirectory
            return await Task.detached(priority: .utility) {
                StorageDirectoryPruner.pruneOldestFiles(
                    in: tempURLs,
                    targetReclaimBytes: targetBytes,
                    keepingModifiedAfter: cutoff,
                    sparing: [qishuiDir]
                )
            }.value

        case .networkCache:
            let networkURLs = urls(for: .networkCache)
            guard !networkURLs.isEmpty else { return 0 }
            let fsCachedData = CodaPaths.networkCache.appendingPathComponent("fsCachedData")
            return await Task.detached(priority: .utility) {
                let before = StorageDirectoryPruner.directoryBytes(networkURLs)
                guard before > 0 else { return Int64(0) }
                // First prune older fsCachedData entries gently without disturbing active transfers.
                let fsFreed = StorageDirectoryPruner.pruneOldestFiles(
                    in: [fsCachedData],
                    targetReclaimBytes: targetBytes,
                    keepingModifiedAfter: Date().addingTimeInterval(-15)
                )
                if fsFreed >= targetBytes {
                    return fsFreed
                }
                URLCache.shared.removeAllCachedResponses()
                _ = StorageSpaceModel.remove(networkURLs)
                let after = StorageDirectoryPruner.directoryBytes(networkURLs)
                return max(fsFreed, max(0, before - after))
            }.value

        case .diagnostics:
            let diagURLs = urls(for: .diagnostics)
            guard !diagURLs.isEmpty else { return 0 }
            let activeRunLog = RunLog.fileURL
            return await Task.detached(priority: .utility) {
                // Prune older diagnostic traces/taps/logs first while sparing the live run.log.
                var freed = StorageDirectoryPruner.pruneOldestFiles(
                    in: diagURLs,
                    targetReclaimBytes: targetBytes,
                    sparing: [activeRunLog]
                )
                if freed < targetBytes {
                    freed += StorageDirectoryPruner.pruneOldestFiles(
                        in: [activeRunLog],
                        targetReclaimBytes: targetBytes - freed
                    )
                }
                return freed
            }.value

        case .library:
            let libraryURLs = urls(for: .library)
            guard !libraryURLs.isEmpty else { return 0 }
            return await Task.detached(priority: .utility) {
                StorageDirectoryPruner.pruneOldestFiles(
                    in: libraryURLs,
                    targetReclaimBytes: targetBytes
                )
            }.value

        case .imageCache:
            var freed: Int64 = 0
            // 1. Prune large motion cover videos first (counted under `.imageCache`),
            //    then LRU static image cache files. Neither touches `OfflineMetadataStore`
            //    downloaded song artwork.
            let motionFreed = await MotionCoverStore.shared.reclaimBytes(targetBytes)
            freed += motionFreed
            if motionFreed > 0 {
                motionCoversMetric = nil
            }
            let remaining = targetBytes - freed
            if remaining > 0 {
                let imageFreed = (try? await ImageCache.shared.reclaimDiskBytes(remaining)) ?? 0
                freed += imageFreed
            }
            return freed

        case .musicCache:
            var freed: Int64 = 0
            let qishuiDir = ContentDecryption.qishuiDirectory
            let cutoff = Date().addingTimeInterval(-StorageSpaceModel.inUseWindow)
            let qishuiFreed = await Task.detached(priority: .utility) {
                StorageDirectoryPruner.pruneOldestFiles(
                    in: [qishuiDir],
                    targetReclaimBytes: targetBytes,
                    keepingModifiedAfter: cutoff
                )
            }.value
            freed += qishuiFreed
            if qishuiFreed > 0 {
                qishuiCacheMetric = nil
            }
            let remaining = targetBytes - freed
            if remaining > 0 {
                let protectedIDs = await MainActor.run { PlayerService.shared.protectedCacheTrackIDs }
                let audioFreed = (try? await AudioCache.shared.reclaimBytes(remaining, protectedTrackIDs: protectedIDs)) ?? 0
                freed += audioFreed
            }
            return freed

        case .downloads, .offlineIndex, .account, .application, .other:
            return 0
        }
    }
}
