import Foundation
import Testing
@testable import CodaCore

@Suite("Storage limit budget planning and safe eviction")
struct StorageLimitBudgetTests {
    @Test func categoriesClassifyEvictabilityAndStrictEvictionOrder() {
        let evictable = Set(StorageLimitCategory.allCases.filter(\.isAutoEvictable))
        let nonEvictable = Set(StorageLimitCategory.allCases.filter { !$0.isAutoEvictable })

        #expect(evictable == [.musicCache, .imageCache, .temporary, .library, .networkCache, .diagnostics])
        #expect(nonEvictable == [.downloads, .offlineIndex, .account, .application, .other])
        #expect(StorageLimitCategory.defaultIncluded == evictable)
        #expect(StorageLimitCategory.evictionOrder == [
            .temporary, .networkCache, .diagnostics, .library, .imageCache, .musicCache,
        ])
        let allOrderEvictable = StorageLimitCategory.evictionOrder.allSatisfy { $0.isAutoEvictable }
        #expect(allOrderEvictable)
        for category in nonEvictable {
            #expect(category.nonEvictableNotice != nil)
        }
        for category in evictable {
            #expect(category.nonEvictableNotice == nil)
        }
    }

    @Test func persistenceMigratesLegacyUsersAndRespectsExplicitEmptySet() {
        let suiteName = "coda.storage-limit-tests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        // Missing key (fresh install / upgrading from older version) -> default 6 evictable categories.
        #expect(SettingsManager.loadStorageLimitIncludedCategories(from: defaults) == StorageLimitCategory.defaultIncluded)

        // Persisted subset with an unknown rawValue ignores the unknown key cleanly.
        defaults.set(
            ["musicCache", "downloads", "unknownFutureBucket"],
            forKey: SettingsManager.Keys.storageLimitIncludedCategories
        )
        #expect(SettingsManager.loadStorageLimitIncludedCategories(from: defaults) == [.musicCache, .downloads])

        // Explicit empty array stays empty rather than silently reverting to defaults.
        defaults.set([String](), forKey: SettingsManager.Keys.storageLimitIncludedCategories)
        #expect(SettingsManager.loadStorageLimitIncludedCategories(from: defaults).isEmpty)
    }

    @Test func plannerSumsOnlyIncludedCategoriesAndAllocatesDeficitInSafetyOrder() {
        let usage: [StorageLimitCategory: Int64] = [
            .temporary: 300,
            .networkCache: 200,
            .diagnostics: 100,
            .library: 400,
            .imageCache: 500,
            .musicCache: 2_000,
            .downloads: 5_000, // unchecked -> must be excluded from total
        ]
        let included: Set<StorageLimitCategory> = [
            .temporary, .networkCache, .diagnostics, .library, .imageCache, .musicCache,
        ]
        // Included total = 3500; limit = 2700 -> deficit = 800.
        // Expected order: temporary (300) + networkCache (200) + diagnostics (100) + library (200 of 400).
        // imageCache and musicCache must not be touched at all.
        let evaluation = StorageLimitPlanner.evaluate(usage: usage, included: included, limitBytes: 2_700)
        #expect(evaluation.includedBytes == 3_500)
        #expect(evaluation.evictableIncludedBytes == 3_500)
        #expect(evaluation.nonEvictableIncludedBytes == 0)
        #expect(evaluation.bytesToReclaim == 800)
        #expect(!evaluation.exceedsLimitEvenAfterEviction)
        #expect(evaluation.steps == [
            StorageLimitEvictionStep(category: .temporary, availableBytes: 300, targetReclaimBytes: 300),
            StorageLimitEvictionStep(category: .networkCache, availableBytes: 200, targetReclaimBytes: 200),
            StorageLimitEvictionStep(category: .diagnostics, availableBytes: 100, targetReclaimBytes: 100),
            StorageLimitEvictionStep(category: .library, availableBytes: 400, targetReclaimBytes: 200),
        ])
    }

    @Test func enforcerProtectsNonEvictableCategoriesAndTerminatesWhenExhausted() async {
        let usage: [StorageLimitCategory: Int64] = [
            .temporary: 300,
            .imageCache: 400,
            .musicCache: 500,
            .downloads: 8_000,
            .offlineIndex: 200,
            .account: 50,
            .application: 1_000,
            .other: 300,
        ]
        let included: Set<StorageLimitCategory> = [
            .temporary, .imageCache, .musicCache,
            .downloads, .offlineIndex, .account, .application, .other,
        ]
        // Included total = 10_750; non-evictable alone = 9_550 > limit 5_000.
        var attempted: [StorageLimitCategory] = []
        let report = await StorageLimitEnforcer.enforce(
            usage: usage,
            included: included,
            limitBytes: 5_000
        ) { category, targetBytes in
            attempted.append(category)
            let available = usage[category] ?? 0
            return min(available, targetBytes)
        }

        // Only checked auto-evictable categories are visited, once each, in exact priority order.
        #expect(attempted == [.temporary, .imageCache, .musicCache])
        #expect(report.visitedOrder == [.temporary, .imageCache, .musicCache])
        let allAttemptedEvictable = attempted.allSatisfy { $0.isAutoEvictable }
        #expect(allAttemptedEvictable)
        #expect(report.totalReclaimedBytes == 1_200)
        #expect(report.includedBytesBefore == 10_750)
        #expect(report.includedBytesAfter == 9_550)
        #expect(report.remainingDeficitBytes == 4_550)
        #expect(report.exhausted)
    }

    @Test func enforcerSkipsUncheckedEvictableCategoriesAndSpillsPartialDeficitForward() async {
        let usage: [StorageLimitCategory: Int64] = [
            .temporary: 500,    // only 100 reclaimable (400 are recent/active files)
            .networkCache: 400, // unchecked -> must NEVER be touched
            .diagnostics: 200,  // full 200 reclaimable
            .imageCache: 400,   // full 400 reclaimable
            .musicCache: 600,   // only 200 reclaimable (400 is playing/prefetching)
        ]
        let included: Set<StorageLimitCategory> = [
            .temporary, .diagnostics, .imageCache, .musicCache,
        ]
        // Included total = 1700; limit = 700 -> deficit = 1000.
        let maxReclaimable: [StorageLimitCategory: Int64] = [
            .temporary: 100,
            .diagnostics: 200,
            .imageCache: 400,
            .musicCache: 200,
        ]
        var requestedTargets: [(StorageLimitCategory, Int64)] = []
        let report = await StorageLimitEnforcer.enforce(
            usage: usage,
            included: included,
            limitBytes: 700
        ) { category, target in
            requestedTargets.append((category, target))
            return min(target, maxReclaimable[category] ?? 0)
        }

        #expect(report.visitedOrder == [.temporary, .diagnostics, .imageCache, .musicCache])
        #expect(!report.visitedOrder.contains(.networkCache))
        #expect(requestedTargets.map(\.0) == [.temporary, .diagnostics, .imageCache, .musicCache])
        // Deficit rolls forward cleanly as each category releases only what is safe.
        #expect(requestedTargets.map(\.1) == [1_000, 900, 700, 300])
        #expect(report.totalReclaimedBytes == 900)
        #expect(report.remainingDeficitBytes == 100)
        #expect(report.exhausted)
    }

    @Test func enforcerDoesNothingWhenOnlyNonEvictableCategoriesAreChecked() async {
        let usage: [StorageLimitCategory: Int64] = [
            .downloads: 6_000,
            .application: 500,
            .musicCache: 2_000,
        ]
        let included: Set<StorageLimitCategory> = [.downloads, .application]
        var called = false
        let report = await StorageLimitEnforcer.enforce(
            usage: usage,
            included: included,
            limitBytes: 5_000
        ) { _, _ in
            called = true
            return 1_000
        }

        #expect(!called)
        #expect(report.visitedOrder.isEmpty)
        #expect(report.totalReclaimedBytes == 0)
        #expect(report.includedBytesBefore == 6_500)
        #expect(report.includedBytesAfter == 6_500)
        #expect(report.remainingDeficitBytes == 1_500)
        #expect(report.exhausted)
    }

    @Test func snapshotMapsAllLimitCategoriesAccurately() {
        var snapshot = StorageUsageSnapshot()
        snapshot.bytes = [
            .musicCache: 1_000,
            .imageCache: 2_000,
            .downloads: 3_000,
            .appData: 2_100,
        ]
        snapshot.appData = [
            .temporary: 100,
            .library: 200,
            .networkCache: 300,
            .diagnostics: 400,
            .offlineIndex: 500,
            .account: 50,
            .application: 450,
            .other: 100,
        ]

        #expect(snapshot.bytes(for: .musicCache) == 1_000)
        #expect(snapshot.bytes(for: .imageCache) == 2_000)
        #expect(snapshot.bytes(for: .downloads) == 3_000)
        #expect(snapshot.bytes(for: .temporary) == 100)
        #expect(snapshot.bytes(for: .library) == 200)
        #expect(snapshot.bytes(for: .networkCache) == 300)
        #expect(snapshot.bytes(for: .diagnostics) == 400)
        #expect(snapshot.bytes(for: .offlineIndex) == 500)
        #expect(snapshot.bytes(for: .account) == 50)
        #expect(snapshot.bytes(for: .application) == 450)
        #expect(snapshot.bytes(for: .other) == 100)
        #expect(snapshot.includedBytes(for: StorageLimitCategory.defaultIncluded) == 4_000)
        #expect(snapshot.includedBytes(for: Set(StorageLimitCategory.allCases)) == 8_100)
    }

    @Test func directoryPrunerSkipsRecentActiveTempFilesAndSparedFolders() throws {
        let base = FileManager.default.temporaryDirectory
            .appendingPathComponent("coda-pruner-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: base) }
        let spared = base.appendingPathComponent("qishui", isDirectory: true)
        try FileManager.default.createDirectory(at: spared, withIntermediateDirectories: true)

        let oldest = base.appendingPathComponent("oldest.tmp")
        let older = base.appendingPathComponent("older.tmp")
        let active = base.appendingPathComponent("active-download.tmp")
        let sparedFile = spared.appendingPathComponent("decrypted.m4a")

        try Data(repeating: 1, count: 4_096).write(to: oldest)
        try Data(repeating: 2, count: 4_096).write(to: older)
        try Data(repeating: 3, count: 4_096).write(to: active)
        try Data(repeating: 4, count: 4_096).write(to: sparedFile)

        let now = Date()
        try FileManager.default.setAttributes([.modificationDate: now.addingTimeInterval(-7_200)], ofItemAtPath: oldest.path)
        try FileManager.default.setAttributes([.modificationDate: now.addingTimeInterval(-3_600)], ofItemAtPath: older.path)
        try FileManager.default.setAttributes([.modificationDate: now.addingTimeInterval(-7_200)], ofItemAtPath: sparedFile.path)
        try FileManager.default.setAttributes([.modificationDate: now], ofItemAtPath: active.path)

        let oneFileSize = StorageDirectoryPruner.allocatedSize(of: oldest)
        let reclaimed = StorageDirectoryPruner.pruneOldestFiles(
            in: [base],
            targetReclaimBytes: oneFileSize,
            keepingModifiedAfter: now.addingTimeInterval(-600),
            sparing: [spared]
        )

        #expect(reclaimed >= oneFileSize)
        #expect(!FileManager.default.fileExists(atPath: oldest.path))
        // Target already satisfied after removing the oldest file, so newer eligible file remains.
        #expect(FileManager.default.fileExists(atPath: older.path))
        // Active temp file and spared folder are always preserved.
        #expect(FileManager.default.fileExists(atPath: active.path))
        #expect(FileManager.default.fileExists(atPath: sparedFile.path))
        #expect(FileManager.default.fileExists(atPath: base.path))
    }

    @Test func audioCacheReclaimProtectsPlayingAndPrefetchingTracksAndMultiQualitySidecars() async throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("coda-audio-reclaim-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let cache = AudioCache(cacheDirectory: dir, autoEnforceOnCommitAndRelease: false)

        func writeTrack(_ id: Int, quality: String, ageSeconds: TimeInterval) async throws -> URL {
            let session = try await cache.beginWrite(
                trackID: id,
                requestedQuality: quality,
                servedQuality: quality,
                source: .netease,
                fileExtension: "mp3",
                maximumSizeMB: 500
            )
            let data = Data(repeating: UInt8(id), count: 8_192)
            try data.write(to: session.partialFileURL)
            guard case .retained(let entry, let lease) = try await cache.commitAndRetain(
                session,
                byteCount: Int64(data.count),
                contentType: "audio/mpeg"
            ) else {
                Issue.record("Expected cache write to be retained")
                throw CancellationError()
            }
            try await cache.release(lease)
            try FileManager.default.setAttributes(
                [.modificationDate: Date().addingTimeInterval(-ageSeconds)],
                ofItemAtPath: entry.fileURL.path
            )
            return entry.fileURL
        }

        // Track 1 is oldest, Track 2 is protected (currently playing/prefetching), Track 3 is newest.
        let file1 = try await writeTrack(1, quality: "exhigh", ageSeconds: 3_600)
        _ = try await writeTrack(2, quality: "exhigh", ageSeconds: 2_400)
        _ = try await writeTrack(2, quality: "lossless", ageSeconds: 2_300)
        _ = try await writeTrack(3, quality: "lossless", ageSeconds: 60)

        // Fresh instance rebuilds index with the backdated modification timestamps and multi-quality entries.
        let reopened = AudioCache(cacheDirectory: dir, autoEnforceOnCommitAndRelease: false)
        let beforeBytes = try await reopened.fastUsageBytes()
        #expect(beforeBytes > 0)

        // Ask to reclaim everything while protecting track 2 (playing) and track 3 (prefetching).
        let freed = try await reopened.reclaimBytes(beforeBytes, protectedTrackIDs: [2, 3])
        #expect(freed > 0)
        #expect(!FileManager.default.fileExists(atPath: file1.path))
        // Evicted track's quality-specific JSON sidecar must also be deleted (no orphaned metadata).
        #expect(!FileManager.default.fileExists(atPath: dir.appendingPathComponent("1-exhigh.json").path))
        // Protected tracks (including both qualities of track 2) remain intact.
        #expect(try await reopened.fallbackEntry(for: 1) == nil)
        #expect(try await reopened.cachedEntries(for: 2).count == 2)
        #expect(try await reopened.fallbackEntry(for: 3) != nil)
        #expect(try await reopened.fastUsageBytes() == beforeBytes - freed)
    }

    @Test func imageCacheReclaimPreservesDownloadedOfflineArtwork() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("coda-image-reclaim-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let imagesDir = root.appendingPathComponent("images", isDirectory: true)
        let offlineDir = root.appendingPathComponent("offline", isDirectory: true)
        try FileManager.default.createDirectory(at: imagesDir, withIntermediateDirectories: true)

        let png = Data(base64Encoded: "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mP8/x8AAwMCAO+a5XkAAAAASUVORK5CYII=")!
        let metadata = OfflineMetadataStore(directory: offlineDir)
        let coverURL = URL(string: "https://example.test/downloaded-cover.png")!
        try await metadata.saveArtwork(png, url: coverURL, scope: "acct")

        let oldImg = imagesDir.appendingPathComponent("old-cover")
        let newImg = imagesDir.appendingPathComponent("new-cover")
        try Data(repeating: 0xAA, count: 8_192).write(to: oldImg)
        try Data(repeating: 0xBB, count: 8_192).write(to: newImg)
        let now = Date()
        try FileManager.default.setAttributes([.modificationDate: now.addingTimeInterval(-3_600)], ofItemAtPath: oldImg.path)
        try FileManager.default.setAttributes([.modificationDate: now], ofItemAtPath: newImg.path)

        let cache = ImageCache(directory: imagesDir, offlineArtwork: { url in
            await metadata.artwork(url: url, scope: "acct")
        })
        let before = try await cache.fastDiskBytes()
        #expect(before > 0)

        let oneImageSize = StorageDirectoryPruner.allocatedSize(of: oldImg)
        let freed = try await cache.reclaimDiskBytes(oneImageSize)
        #expect(freed >= oneImageSize)
        #expect(!FileManager.default.fileExists(atPath: oldImg.path))
        #expect(FileManager.default.fileExists(atPath: newImg.path))
        // Downloaded song cover in OfflineMetadataStore must be completely untouched.
        #expect(await metadata.artwork(url: coverURL, scope: "acct") == png)
    }
}
