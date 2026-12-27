import SwiftUI

/// Quick playlist switcher opened by long-pressing the left transport button
/// (unified controls). Lists 我喜欢 / 自建歌单 / 最近播放 / 全部歌曲 /
/// 当前队列 / 音乐漫游 and switches either immediately or after the current
/// track finishes (`PlaylistSwitchTiming`), via `PlayerService.switchPlaylist`.
struct QuickPlaylistPickerSheet: View {
    @EnvironmentObject private var player: PlayerService
    @ObservedObject private var account = AccountStore.shared
    @ObservedObject private var localPlaylists = LocalPlaylistStore.shared
    @ObservedObject private var merged = MergedCollectionStore.shared
    @ObservedObject private var history = LocalPlaybackHistory.shared
    @Environment(\.dismiss) private var dismiss

    @State private var timing: PlaylistSwitchTiming = .immediate
    @State private var loadingID: String?

    private struct Entry: Identifiable {
        let id: String
        let title: String
        let subtitle: String
        let icon: String
        let descriptor: ActivePlaylistDescriptor
        let isRoaming: Bool
        let load: @MainActor () async -> (tracks: [Track], source: PlaySource, context: PlayContext?)?
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            header
            Picker("切换时机", selection: $timing) {
                ForEach(PlaylistSwitchTiming.allCases) { option in
                    Text(option.title).tag(option)
                }
            }
            .pickerStyle(.segmented)
            .padding(.horizontal, 18)

            if let pending = player.pendingPlaylistSwitch {
                HStack(spacing: 8) {
                    Image(systemName: "clock.arrow.circlepath")
                    Text("本曲播完后切换到「\(pending.descriptor.title)」")
                        .font(.caption)
                    Spacer()
                    Button("取消") { player.cancelPendingPlaylistSwitch() }
                        .font(.caption.weight(.semibold))
                }
                .foregroundStyle(Theme.accent)
                .padding(.horizontal, 18)
            }

            ScrollView(.vertical, showsIndicators: false) {
                VStack(alignment: .leading, spacing: 6) {
                    ForEach(builtinEntries) { entry in row(entry) }
                    if !createdEntries.isEmpty {
                        Text("自建歌单")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.secondary)
                            .padding(.top, 10)
                            .padding(.horizontal, 12)
                        ForEach(createdEntries) { entry in row(entry) }
                    }
                }
                .padding(.horizontal, 14)
                .padding(.bottom, 16)
            }
        }
        #if os(macOS)
        .frame(width: 360, height: 520)
        #else
        .presentationDetents([.medium, .large])
        .presentationDragIndicator(.visible)
        #endif
        .task { await history.load() }
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: 3) {
            Text("快捷切换歌单")
                .font(.headline.weight(.semibold))
            Text("当前：\(player.activePlaylist?.title ?? "当前队列") · 选择后\(timing == .immediate ? "立即切换" : "播完本曲再切换")")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
        .padding(.horizontal, 18)
        .padding(.top, 18)
    }

    // MARK: - Entries

    private var builtinEntries: [Entry] {
        var entries: [Entry] = []

        // 我喜欢: merged cross-platform favorites when available, else the
        // current platform's liked playlist.
        if !merged.tracks.isEmpty {
            let tracks = merged.tracks
            entries.append(Entry(
                id: ActivePlaylistDescriptor.mergedFavoritesID,
                title: "我喜欢",
                subtitle: "全平台收藏 · \(tracks.count) 首",
                icon: "heart.fill",
                descriptor: .mergedFavorites(count: tracks.count),
                isRoaming: false,
                load: { (tracks, .none, .mergedFavorites) }
            ))
        } else if let liked = account.likedSongsPlaylist {
            entries.append(cloudEntry(
                summary: liked,
                title: "我喜欢",
                subtitle: "\(account.provider.name) · \(liked.trackCount) 首",
                icon: "heart.fill",
                kind: .favorites
            ))
        }

        let recentTracks = history.tracks
        entries.append(Entry(
            id: "builtin:recent",
            title: "最近播放",
            subtitle: recentTracks.isEmpty ? "暂无记录" : "\(recentTracks.count) 首",
            icon: "clock.arrow.circlepath",
            descriptor: .recent(count: recentTracks.count),
            isRoaming: false,
            load: {
                await LocalPlaybackHistory.shared.load()
                let tracks = LocalPlaybackHistory.shared.tracks
                return tracks.isEmpty ? nil : (tracks, .none, .recents)
            }
        ))

        entries.append(Entry(
            id: "builtin:all-songs",
            title: "全部歌曲",
            subtitle: "收藏、自建歌单与本地曲库汇总",
            icon: "music.note.list",
            descriptor: .allSongs(count: 0),
            isRoaming: false,
            load: { [queue = player.queue] in
                let tracks = await MusicRoamingEngine.shared.collectAllUniqueLibraryTracks(including: queue)
                return tracks.isEmpty ? nil : (tracks, .none, nil)
            }
        ))

        let queueTracks = player.activeQueue
        entries.append(Entry(
            id: "builtin:current-queue",
            title: "当前队列",
            subtitle: "\(queueTracks.count) 首",
            icon: "list.bullet",
            descriptor: .currentQueue(count: queueTracks.count),
            isRoaming: false,
            load: { queueTracks.isEmpty ? nil : (queueTracks, .none, nil) }
        ))

        entries.append(Entry(
            id: "builtin:roaming",
            title: "音乐漫游",
            subtitle: "按当前歌单平台智能续播",
            icon: "dot.radiowaves.left.and.right",
            descriptor: .roaming,
            isRoaming: true,
            load: { ([], .daily, .fm) }
        ))

        return entries
    }

    private var createdEntries: [Entry] {
        var entries: [Entry] = account.createdPlaylists.map { summary in
            cloudEntry(
                summary: summary,
                title: summary.name,
                subtitle: "\(account.provider.name) · \(summary.trackCount) 首",
                icon: "music.note.list",
                kind: .userPlaylist
            )
        }
        entries += localPlaylists.playlists.map { playlist in
            Entry(
                id: "local:\(playlist.id.uuidString)",
                title: playlist.name,
                subtitle: "本地歌单 · \(playlist.tracks.count) 首",
                icon: "folder",
                descriptor: ActivePlaylistDescriptor(
                    id: "local:\(playlist.id.uuidString)",
                    kind: .localPlaylist,
                    title: playlist.name,
                    trackCount: playlist.tracks.count,
                    localPlaylistUUID: playlist.id
                ),
                isRoaming: false,
                load: { playlist.tracks.isEmpty ? nil : (playlist.tracks, .none, nil) }
            )
        }
        return entries
    }

    private func cloudEntry(
        summary: PlaylistSummary,
        title: String,
        subtitle: String,
        icon: String,
        kind: ActivePlaylistDescriptor.Kind
    ) -> Entry {
        let providerRaw = account.provider.rawValue
        return Entry(
            id: kind == .favorites ? "builtin:favorites" : "playlist:\(summary.id)",
            title: title,
            subtitle: subtitle,
            icon: icon,
            descriptor: ActivePlaylistDescriptor(
                id: kind == .favorites ? "builtin:favorites" : "playlist:\(summary.id)",
                kind: kind,
                title: title,
                trackCount: summary.trackCount,
                providerRaw: providerRaw,
                playlistNumericID: summary.id
            ),
            isRoaming: false,
            load: {
                let content = PlaylistContent(playlistID: summary.id)
                await content.load(summary: summary)
                let tracks = content.orderedTracks
                return tracks.isEmpty ? nil : (tracks, .playlist(summary.id), .playlist(id: summary.id, name: summary.name))
            }
        )
    }

    // MARK: - Row

    private func row(_ entry: Entry) -> some View {
        let isCurrent = player.activePlaylist?.id == entry.descriptor.id
            || (entry.isRoaming && player.playbackMode == .roaming)
        return Button {
            guard loadingID == nil else { return }
            loadingID = entry.id
            Task { @MainActor in
                defer { loadingID = nil }
                guard let loaded = await entry.load() else {
                    ToastCenter.shared.show("「\(entry.title)」暂无可播放歌曲")
                    return
                }
                player.switchPlaylist(
                    descriptor: entry.descriptor,
                    tracks: loaded.tracks,
                    source: loaded.source,
                    context: loaded.context,
                    timing: timing,
                    isRoamingTarget: entry.isRoaming
                )
                dismiss()
            }
        } label: {
            HStack(spacing: 12) {
                ZStack {
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .fill(isCurrent ? Theme.accent.opacity(0.22) : Color.primary.opacity(0.07))
                        .frame(width: 36, height: 36)
                    if loadingID == entry.id {
                        ProgressView().controlSize(.small)
                    } else {
                        Image(systemName: entry.icon)
                            .font(.system(size: 16, weight: .semibold))
                            .foregroundStyle(isCurrent ? Theme.accent : .primary)
                    }
                }
                VStack(alignment: .leading, spacing: 2) {
                    Text(entry.title)
                        .font(.subheadline.weight(isCurrent ? .semibold : .medium))
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                    Text(entry.subtitle)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                Spacer(minLength: 8)
                if isCurrent {
                    Image(systemName: "checkmark.circle.fill")
                        .font(.system(size: 19, weight: .semibold))
                        .foregroundStyle(Theme.accent)
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 9)
            .background(
                RoundedRectangle(cornerRadius: 13, style: .continuous)
                    .fill(isCurrent ? Theme.accent.opacity(0.10) : Color.clear)
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(loadingID != nil)
        .accessibilityLabel("\(entry.title)，\(entry.subtitle)")
        .accessibilityValue(isCurrent ? "当前歌单" : "")
    }
}
