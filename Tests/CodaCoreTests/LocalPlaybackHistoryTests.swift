import Foundation
import Testing
@testable import CodaCore

@MainActor @Suite struct LocalPlaybackHistoryTests {
    private func file() -> URL {
        FileManager.default.temporaryDirectory.appendingPathComponent("local-history-\(UUID())/history.json")
    }

    private func netease(_ id: Int) throws -> Track {
        try JSONDecoder().decode(Track.self, from: Data(#"{"id":\#(id),"name":"song \#(id)","dt":1000}"#.utf8))
    }

    private func platform(_ source: ProviderSongSource, id: Int) -> Track {
        let song = ProviderSong(id: id, name: "\(source.rawValue) \(id)", artists: "a", album: "b", coverURL: nil,
                                duration: 1, source: source)
        return Track(id: -id, song: song, artists: [], album: AlbumRef(id: 0, name: "", picUrl: nil))
    }

    @Test func playsFromEveryPlatformSurviveARelaunch() async throws {
        let file = file()
        defer { try? FileManager.default.removeItem(at: file.deletingLastPathComponent()) }
        let history = LocalPlaybackHistory(file: file)
        await history.load()
        let start = Date(timeIntervalSince1970: 1_000)
        history.record(try netease(1), at: start)
        history.record(platform(.qq, id: 2), at: start + 1)
        history.record(platform(.kugou, id: 3), at: start + 2)
        history.record(try netease(1), at: start + 3)
        await history.waitForPendingWrites()

        let reopened = LocalPlaybackHistory(file: file)
        await reopened.load()
        #expect(reopened.records.map(\.song.id) == [1, -3, -2])
        #expect(reopened.records.map(\.song.provider) == [.netease, .kugou, .qq])
        #expect(reopened.records.first?.playedAt == start + 3)
    }

    @Test func playsBeforeLoadingAreKept() async throws {
        let file = file()
        defer { try? FileManager.default.removeItem(at: file.deletingLastPathComponent()) }
        let first = LocalPlaybackHistory(file: file)
        await first.load()
        first.record(try netease(1))
        await first.waitForPendingWrites()

        let second = LocalPlaybackHistory(file: file)
        second.record(try netease(2))
        await second.load()
        #expect(second.records.map(\.song.id) == [2, 1])
        second.clear()
        await second.waitForPendingWrites()
        let third = LocalPlaybackHistory(file: file)
        await third.load()
        #expect(third.isLoaded && third.records.isEmpty)
    }

    @Test func anUnreadableFileIsNotReplaced() async throws {
        let file = file()
        // A directory in its place fails to read without being missing.
        try FileManager.default.createDirectory(at: file, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: file.deletingLastPathComponent()) }
        let history = LocalPlaybackHistory(file: file)
        history.record(try netease(1))
        await history.load()
        #expect(!history.isLoaded)
        try FileManager.default.removeItem(at: file)
        await history.load()
        #expect(history.records.map(\.song.id) == [1])
        await history.waitForPendingWrites()
    }

    @Test func historyIsBounded() throws {
        var records: [RecentSongPlayRecord] = []
        for id in 1...(LocalPlaybackHistory.limit + 5) {
            records = LocalPlaybackHistory.inserting(.init(song: try netease(id), playedAt: .now), into: records)
        }
        #expect(records.count == LocalPlaybackHistory.limit)
        #expect(records.first?.song.id == LocalPlaybackHistory.limit + 5)
    }

    @Test func onlyAudiblePlaysAreRecordedOnce() async throws {
        let file = file()
        defer { try? FileManager.default.removeItem(at: file.deletingLastPathComponent()) }
        let history = LocalPlaybackHistory(file: file)
        await history.load()
        var now: TimeInterval = 0
        let log = ListeningLog(directory: file.deletingLastPathComponent().appendingPathComponent("log"),
                               device: .init(id: "test", name: "Test", kind: .other))
        await log.load()
        let recorder = LocalHistoryRecorder(history: history, log: log, clock: { now })

        recorder.begin(try netease(1))
        for _ in 0..<5 { recorder.sample(position: 0, advancing: false); now += 0.2 }
        recorder.finish()
        #expect(history.records.isEmpty)

        recorder.begin(platform(.bodian, id: 2))
        var position: TimeInterval = 0
        for _ in 0..<10 { recorder.sample(position: position, advancing: true); now += 0.2; position += 0.2 }
        let played = history.records
        #expect(played.map(\.song.id) == [-2])
        recorder.begin(platform(.bodian, id: 2))
        recorder.sample(position: position, advancing: true)
        #expect(history.records == played)
        await history.waitForPendingWrites()
        await log.waitForPendingWrites()
    }

    @Test func listeningIsLoggedPerPlayWithTheTimeHeard() async throws {
        let file = file()
        defer { try? FileManager.default.removeItem(at: file.deletingLastPathComponent()) }
        let history = LocalPlaybackHistory(file: file)
        await history.load()
        let logDirectory = file.deletingLastPathComponent().appendingPathComponent("log")
        let device = ListeningDevice(id: "test", name: "Test", kind: .other)
        let log = ListeningLog(directory: logDirectory, device: device)
        await log.load()
        var now: TimeInterval = 0
        let recorder = LocalHistoryRecorder(history: history, log: log, clock: { now })
        let song = try netease(1)

        func play(_ seconds: Int) {
            var position: TimeInterval = 0
            for _ in 0...seconds { recorder.sample(position: position, advancing: true); now += 1; position += 1 }
        }

        // A skip is not logged.
        recorder.begin(song); play(3); recorder.finish()
        #expect(log.events.isEmpty)

        // Long plays are logged while they go on, then completed.
        recorder.begin(song); play(70)
        #expect(log.events.count == 1)
        #expect(log.events[0].seconds >= LocalHistoryRecorder.logInterval)
        recorder.finish()
        #expect(log.events.count == 1)
        #expect(abs(log.events[0].seconds - 70) < 0.01)

        // Playing the song again is a second play.
        recorder.begin(song); play(40); recorder.checkpoint()
        #expect(log.events.count == 2)
        recorder.finish()
        await log.waitForPendingWrites()

        let reopened = ListeningLog(directory: logDirectory, device: device)
        await reopened.load()
        #expect(reopened.events.map(\.trackID) == [1, 1])
        let allCount = reopened.events.allSatisfy { $0.countsAsPlay }
        #expect(allCount)
        #expect(reopened.tracks[1]?.name == "song 1")
        await history.waitForPendingWrites()
    }

    @Test func disabledStatsNeverBackfillOnReenable() async throws {
        let file = file()
        defer { try? FileManager.default.removeItem(at: file.deletingLastPathComponent()) }
        let history = LocalPlaybackHistory(file: file)
        await history.load()
        let log = ListeningLog(directory: file.deletingLastPathComponent().appendingPathComponent("log"),
                               device: .init(id: "test", name: "Test", kind: .other))
        await log.load()
        var now: TimeInterval = 0
        var statsOn = false
        let recorder = LocalHistoryRecorder(
            history: history, log: log, clock: { now }, isLoggingEnabled: { statsOn })
        let song = try netease(1)

        // 40s heard while stats are off: nothing recorded, history still kept.
        recorder.begin(song)
        var position: TimeInterval = 0
        for _ in 0...40 { recorder.sample(position: position, advancing: true); now += 1; position += 1 }
        #expect(log.events.isEmpty)
        #expect(history.records.map(\.song.id) == [1])

        // Re-enabling mid-track counts only from now — no backfill of the 40s.
        statsOn = true
        for _ in 0...20 { recorder.sample(position: position, advancing: true); now += 1; position += 1 }
        recorder.finish()
        #expect(log.events.count == 1)
        #expect(abs(log.events[0].seconds - 20) < 0.01)

        // Turning off mid-track flushes what was authorized, then stops.
        statsOn = true
        recorder.begin(song)
        position = 0
        for _ in 0...10 { recorder.sample(position: position, advancing: true); now += 1; position += 1 }
        statsOn = false
        for _ in 0...30 { recorder.sample(position: position, advancing: true); now += 1; position += 1 }
        recorder.finish()
        #expect(log.events.count == 2)
        #expect(abs(log.events[1].seconds - 10) < 0.01)
        await log.waitForPendingWrites()
        await history.waitForPendingWrites()
    }

    @Test func reportSourceFilterSplitsAllLocalAndCloud() {
        func event(_ id: Int) -> ListeningEvent {
            ListeningEvent(id: UUID(), trackID: id, startedAt: .now, seconds: 60, duration: 200)
        }
        let own = event(1), otherDevice = event(2), imported = event(3), legacy = event(4)
        let devices: [UUID: String] = [
            own.id: "own", otherDevice.id: "iphone-2",
            imported.id: ListeningLog.importedDevicePrefix + "netease",
        ]
        let all = [own, otherDevice, imported, legacy]
        #expect(ListeningReportView.filterEvents(all, eventDevices: devices, ownDeviceID: "own", filter: .all).count == 4)
        #expect(Set(ListeningReportView.filterEvents(all, eventDevices: devices, ownDeviceID: "own", filter: .localOnly).map(\.trackID)) == [1, 4])
        #expect(Set(ListeningReportView.filterEvents(all, eventDevices: devices, ownDeviceID: "own", filter: .cloudOnly).map(\.trackID)) == [2, 3])
    }
}
