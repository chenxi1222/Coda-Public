import SwiftUI

/// A music-library page, sharing the liked songs panel on iPad.
/// Only explicitly retained downloads belong here; automatic caches stay private.
struct DownloadedMusicView: View {
    @State private var refreshGate = PanelRefreshGate()
    var collectionID: String?
    @ObservedObject private var downloads = DownloadManager.shared
    @ObservedObject private var localStore = LocalAudioLibraryStore.shared
    @State private var showLocalManager = false
    private let player = PlayerService.shared
    @Environment(\.openDestination) private var openDestination
    private var trackLayout = MusicLibraryTrackLayout()
    private var phoneLayout = PhonePageLayout()
    @State private var filter = ""
    @State private var showSearch = false
    @State private var sort: MusicLibrarySort = .original
    @State private var temporaryAlphabetSort = false

    private var effectiveSort: MusicLibrarySort {
        temporaryAlphabetSort ? .song : sort
    }

    private var sortBinding: Binding<MusicLibrarySort> {
        Binding(
            get: { effectiveSort },
            set: { newValue in
                temporaryAlphabetSort = false
                sort = newValue
            }
        )
    }
    @State private var isSelecting = false
    @State private var selectedIDs: Set<Int> = []
    @State private var confirmRemoval = false
    @State private var pendingRemoval: Set<Int> = []
    @State private var isRemoving = false
    @State private var isExportingSelection = false

    init(collectionID: String? = nil) {
        self.collectionID = collectionID
    }

    private var collection: DownloadCollection? { downloads.collections.first { $0.id == collectionID } }
    private var tracks: [Track] { downloads.downloadedSongs(in: collectionID) }
    private var pendingCount: Int { downloads.pendingJobs.count }

    var body: some View {
        let displayed = trackLayout.usesPanel ? effectiveSort.tracks(tracks, matching: filter) : tracks
        let visible = !downloads.isReady && downloads.errorMessage == nil ? [] : displayed
        SongCollectionSplitPage(alphabetIndex: effectiveSort.alphabetIndexData(for: visible, filter: filter), onRequestAlphabetSort: { temporaryAlphabetSort = true }) {
            if !downloads.isReady && downloads.errorMessage == nil {
                MusicLibraryHeaderSkeleton(showsSaveButton: false)
            } else if isSelecting && phoneLayout.isEnabled {
                selectionHeader(tracks: displayed)
            } else {
                MusicLibraryHeader(title: collection?.name ?? String(localized: "已下载 · 本地"),
                                   icon: "arrow.down.circle.fill", tracks: tracks,
                                   filter: $filter, sort: sortBinding, selectDownloads: {
                                       selectedIDs = []
                                       isSelecting = true
                                   }, downloadTaskCount: pendingCount, openDownloadTasks: {
                                       openDestination(.downloadTasks)
                                   }, showSearch: $showSearch) {
                    player.play(tracks: displayed, source: .none)
                }
            }
        } content: {
            if isSelecting && !phoneLayout.isEnabled {
                selectionHeader(tracks: displayed)
            }
            if !downloads.isReady, downloads.errorMessage == nil {
                MusicLibraryLoadingView()
            } else if let error = downloads.errorMessage, tracks.isEmpty {
                EmptyStateView(icon: "exclamationmark.triangle", title: "无法读取下载", subtitle: LocalizedStringKey(error))
                    .frame(minHeight: 300)
            } else if tracks.isEmpty {
                EmptyStateView(icon: "arrow.down.circle", title: "还没有下载歌曲")
                    .frame(minHeight: 300)
            } else if displayed.isEmpty {
                EmptyStateView(icon: "magnifyingglass", title: "没有匹配的歌曲",
                               subtitle: "试试其他歌名、歌手或专辑")
                    .frame(minHeight: 180)
            } else {
                MusicTrackPanel(
                    tracks: visible,
                    source: .none,
                    showsLikeButton: false,
                    selection: isSelecting ? $selectedIDs : nil
                )
                .disabled(isRemoving)
            }
        }
        #if os(iOS)
        .environment(\.hidesTopScrollEdgeGlass, trackLayout.phoneLayout.isEnabled && !isSelecting)
        .ignoresSafeArea(edges: trackLayout.phoneLayout.isEnabled && !isSelecting ? .top : [])
        #endif
        .loadingCrossfade(!downloads.isReady && downloads.errorMessage == nil)
        .phoneCoverFlow(title: collection?.name ?? String(localized: "已下载 · 本地"), tracks: displayed, isLoading: !downloads.isReady && downloads.errorMessage == nil,
                        cover: nil, source: .none, context: nil)
        // NavigationStack keeps its previous page behind this destination.
        // Give the music page a surface so transparent scroll content cannot
        // show the previous list through a saved-collection page.
        .musicLibraryArtworkBackground(tracks.first?.album.picUrl)
        .musicLibraryNavigationTitle(collection?.name ?? String(localized: "已下载 · 本地"), enabled: trackLayout.usesPanel)
        #if os(iOS)
        .navigationBarTitleDisplayMode(trackLayout.usesPanel || collectionID != nil ? .inline : .large)
        .scrollDismissesKeyboard(.interactively)
        .modifier(DetailSearchOverlayModifier(enabled: trackLayout.phoneLayout.isEnabled && !isSelecting, isPresented: $showSearch, text: $filter, prompt: String(localized: "搜索歌曲")))
        #endif
        .panelRefresh(key: "downloads") { force in
            await downloads.start()
            guard let ticket = refreshGate.begin(key: "downloads", lifetime: 60, force: force) else { return }
            await downloads.refreshLibrary()
            refreshGate.finish(ticket, success: true)
        }
        .sheet(isPresented: $showLocalManager) {
            LocalAudioLibraryManagerSheet()
                .environmentObject(player)
        }
        .toolbar {
            if collectionID == nil {
                ToolbarItem(placement: .primaryAction) {
                    Menu {
                        Button {
                            // Background scan of 文件 → 我的 iPhone → Coda;
                            // missing metadata auto-matches afterwards.
                            SettingsManager.shared.localAudioLibraryEnabled = true
                            localStore.bootstrapIfNeeded()
                            Task {
                                await localStore.rescan()
                                ToastCenter.shared.show("本地扫描完成，共 \(localStore.items.count) 首")
                            }
                        } label: {
                            Label(localStore.isScanning ? "正在扫描本地…" : "扫描本地",
                                  systemImage: "arrow.clockwise")
                        }
                        .disabled(localStore.isScanning)
                        Button {
                            showLocalManager = true
                        } label: {
                            Label("本地音乐（\(localStore.items.count) 首）", systemImage: "music.note.house")
                        }
                    } label: {
                        Image(systemName: "ellipsis.circle")
                    }
                    .accessibilityLabel("更多操作")
                }
            }
            if !trackLayout.usesPanel || isSelecting {
                ToolbarItem(placement: .primaryAction) {
                    Button(isSelecting ? String(localized: "完成") : String(localized: "选择")) {
                        selectedIDs = []
                        isSelecting.toggle()
                    }
                    .disabled(isRemoving || (!isSelecting && displayed.isEmpty))
                    .accessibilityIdentifier("select-downloads")
                }
            }
        }
        .onChange(of: displayed.map(\.id)) { ids in
            selectedIDs.formIntersection(ids)
            if ids.isEmpty { isSelecting = false }
        }
        .alert("移除所选的 \(pendingRemoval.count) 首下载？", isPresented: $confirmRemoval) {
            Button("移除下载", role: .destructive) { removeSelection() }
            Button("取消", role: .cancel) {}
        } message: { Text("歌曲仍会保留在歌单中。") }
    }

    private func selectionHeader(tracks: [Track]) -> some View {
        HStack(spacing: Theme.Spacing.control) {
            Text("已选择 \(selectedIDs.count) 首")
                .font(Theme.Typography.caption)
                .foregroundStyle(.secondary)
                .lineLimit(1)
            Spacer(minLength: 8)
            let ids = Set(tracks.map(\.id))
            let allSelected = !ids.isEmpty && ids.isSubset(of: selectedIDs)
            Button(allSelected ? String(localized: "取消全选") : String(localized: "全选")) {
                selectedIDs = allSelected ? [] : ids
            }
            .keyboardShortcut("a", modifiers: .command)
            .accessibilityIdentifier("select-all-downloads")
            if isExportingSelection {
                ProgressView().controlSize(.small)
            } else {
                Button("导出") {
                    let exportIDs = selectedIDs.intersection(ids)
                    isExportingSelection = true
                    Task {
                        await CacheExportService.exportOfflineDownloadsInteractive(trackIDs: exportIDs)
                        isExportingSelection = false
                    }
                }
                .disabled(selectedIDs.isEmpty)
                .accessibilityLabel(Text("导出所选下载"))
                .accessibilityIdentifier("export-selected-downloads")
            }
            Button("移除下载", role: .destructive) {
                pendingRemoval = selectedIDs.intersection(ids)
                confirmRemoval = true
            }
            .disabled(selectedIDs.isEmpty || isExportingSelection)
            .accessibilityIdentifier("remove-selected-downloads")
            if !phoneLayout.isEnabled {
                Button("完成") {
                    selectedIDs = []
                    isSelecting = false
                }
                .accessibilityIdentifier("finish-select-downloads")
            }
        }
        .font(Theme.Typography.body.weight(.medium))
        .buttonStyle(.borderless)
        .disabled(isRemoving)
        .padding(.horizontal, Theme.Layout.contentInset)
        .pageHeaderTopPadding(Theme.Spacing.control)
    }

    private func removeSelection() {
        let ids = pendingRemoval
        guard !ids.isEmpty else { return }
        isRemoving = true
        Task {
            defer { isRemoving = false }
            let succeeded = await downloads.deleteLocalAudio(trackIDs: ids)
            selectedIDs.subtract(ids)
            pendingRemoval = []
            if !succeeded { ToastCenter.shared.show(String(localized: "部分下载未能移除，请重试")) }
        }
    }

    private func header(tracks: [Track]) -> some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: Theme.Spacing.small) {
                songCount(tracks: tracks)
                Spacer(minLength: 12)
                actionRow(tracks: tracks)
            }
            VStack(alignment: .leading, spacing: Theme.Spacing.control) {
                songCount(tracks: tracks)
                ViewThatFits(in: .horizontal) {
                    actionRow(tracks: tracks)
                    VStack(alignment: .leading, spacing: Theme.Spacing.small) {
                        downloadQueueButton
                        playAllButton(tracks: tracks)
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(.horizontal, Theme.Layout.contentInset)
        .pageHeaderTopPadding(Theme.Spacing.control)
    }

    private func songCount(tracks: [Track]) -> some View {
        Text("已下载 \(tracks.count) 首")
            .font(Theme.Typography.caption)
            .foregroundStyle(.secondary)
            .lineLimit(1)
            .fixedSize(horizontal: true, vertical: false)
    }

    private func actionRow(tracks: [Track]) -> some View {
        HStack(spacing: Theme.Spacing.small) {
            downloadQueueButton
            playAllButton(tracks: tracks)
        }
        .fixedSize(horizontal: true, vertical: false)
    }

    private var downloadQueueButton: some View {
        DownloadTasksButton(count: pendingCount, compact: true) { openDestination(.downloadTasks) }
    }

    private func playAllButton(tracks: [Track]) -> some View {
        Button {
            player.play(tracks: tracks, source: .none)
        } label: {
            Label("播放全部", systemImage: "play.fill")
                .font(Theme.Typography.body.weight(.semibold))
                .lineLimit(1)
                .fixedSize(horizontal: true, vertical: false)
                .foregroundStyle(.white)
                .padding(.horizontal, Theme.Spacing.component)
                .padding(.vertical, Theme.Spacing.small)
                .background(Theme.accentGradient, in: Capsule())
        }
        .buttonStyle(.pressable)
        .disabled(tracks.isEmpty)
    }
}

/// Secondary download controls follow the music pages' spacing and row styling.
struct DownloadTasksView: View {
    @ObservedObject private var downloads = DownloadManager.shared
    @ObservedObject private var localStore = LocalAudioLibraryStore.shared
    @State private var showLocalManager = false
    @State private var confirmCancelAll = false

    private func displayedJobs(from pending: [DownloadJob]) -> [DownloadJob] {
        pending.filter { $0.status.isWorking } + pending.filter { !$0.status.isWorking }
    }

    var body: some View {
        let pending = downloads.pendingJobs
        ScenePreservingScrollView {
            VStack(alignment: .leading, spacing: Theme.Spacing.component) {
                HStack(spacing: Theme.Spacing.small) {
                    Text("任务：\(pending.count)")
                        .font(Theme.Typography.caption).foregroundStyle(.secondary)
                    Spacer()
                    taskButton("全部暂停", icon: "pause.fill", enabled: pending.contains { [.queued, .resolving, .downloading, .waitingNetwork].contains($0.status) }) {
                        Task { await downloads.pauseAll() }
                    }
                    taskButton("继续全部", icon: "play.fill", enabled: pending.contains { $0.status.canResume }) {
                        let count = pending.filter { $0.status.canResume }.count
                        MeteredDownloadCenter.shared.request(bulk: true, count: count, network: downloads.network) { metered in
                            Task { await downloads.resumeAll(allowsMetered: metered) }
                        }
                    }
                    Menu {
                        Button("重试失败任务") {
                            let count = pending.filter { [.failed, .unavailable].contains($0.status) }.count
                            MeteredDownloadCenter.shared.request(bulk: true, count: count, network: downloads.network) { metered in
                                Task { await downloads.resumeAll(failedOnly: true, allowsMetered: metered) }
                            }
                        }
                        Button("取消未完成任务", role: .destructive) { confirmCancelAll = true }
                    } label: {
                        Image(systemName: "ellipsis")
                            .font(Theme.Typography.body.weight(.semibold))
                            .frame(width: 30, height: 30)
                            .background(.primary.opacity(0.06), in: Circle())
                    }
                    #if os(macOS)
                    .menuStyle(.borderlessButton)
                    #endif
                    .fixedSize()
                    .accessibilityLabel("更多下载操作")
                    .disabled(pending.isEmpty)
                }
                .padding(.horizontal, Theme.Layout.contentInset)
                .pageHeaderTopPadding(Theme.Spacing.control)

                if pending.isEmpty {
                    EmptyStateView(icon: "arrow.down.circle", title: "暂无下载任务")
                        .frame(minHeight: 300)
                } else {
                    LazyVStack(spacing: Theme.Spacing.small) {
                        ForEach(displayedJobs(from: pending)) { job in
                            DownloadTaskRow(job: job, manager: downloads, progress: downloads.progress)
                        }
                    }
                    .padding(.horizontal, Theme.Layout.trackListInset)
                }
                PlayerClearanceSpacer()
            }
        }
        .navigationTitle("下载任务")
        .task { await downloads.start() }
        .alert("取消未完成的下载？", isPresented: $confirmCancelAll) {
            Button("取消下载", role: .destructive) {
                Task { await downloads.cancelAll() }
            }
            Button("保留任务", role: .cancel) {}
        } message: { Text("已完成的下载会保留。") }
    }

    private func taskButton(_ title: LocalizedStringKey, icon: String, enabled: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Label(title, systemImage: icon)
                .font(Theme.Typography.body.weight(.medium))
                .padding(.horizontal, Theme.Spacing.component).padding(.vertical, Theme.Spacing.small)
                .background(.primary.opacity(0.06), in: Capsule())
        }
        .buttonStyle(.pressable)
        .disabled(!enabled)
    }
}

private struct DownloadTaskRow: View {
    private static let byteFormatter: ByteCountFormatter = {
        let formatter = ByteCountFormatter()
        formatter.countStyle = .file
        return formatter
    }()

    let job: DownloadJob
    @ObservedObject var manager: DownloadManager
    @ObservedObject var progress: DownloadProgress
    @State private var isHovering = false
    @ScaledMetric(relativeTo: .body) private var artworkSize: CGFloat = 42
    private var waitsForWiFi: Bool {
        job.status == .waitingNetwork && manager.network.connected && !manager.network.permits(job)
    }

    var body: some View {
        HStack(alignment: .top, spacing: Theme.Spacing.control) {
            CachedAsyncImage(url: job.track.album.picUrl?.resizedImageURL(160), animated: false)
                .frame(width: artworkSize, height: artworkSize)
                .clipShape(RoundedRectangle(cornerRadius: Theme.Radius.small, style: .continuous))
            VStack(alignment: .leading, spacing: Theme.Spacing.small) {
                HStack(spacing: Theme.Spacing.small) {
                    VStack(alignment: .leading, spacing: Theme.Spacing.micro) {
                        Text(job.track.name).font(Theme.Typography.body.weight(.medium)).lineLimit(1)
                        Text(job.track.artistNames).font(Theme.Typography.caption).foregroundStyle(.secondary).lineLimit(1)
                    }
                    Spacer(minLength: 8)
                    if job.status.canResume {
                        control(job.status == .paused ? "play.fill" : "arrow.clockwise", title: "继续下载") {
                            MeteredDownloadCenter.shared.request(bulk: false, count: 1, network: manager.network) { metered in
                                Task { await manager.resume(job.id, allowsMetered: metered) }
                            }
                        }
                    } else if [.queued, .resolving, .downloading].contains(job.status) {
                        control("pause.fill", title: "暂停下载") { Task { await manager.pause(job.id) } }
                    }
                    control("xmark", title: "取消下载") { Task { await manager.cancel(job.id) } }
                }
                let value = progress.values[job.id]
                let received = value?.received ?? job.receivedBytes
                let expected = value?.expected ?? job.expectedBytes
                if [.downloading, .waitingNetwork, .paused].contains(job.status), expected > 0 {
                    ProgressView(value: min(1, Double(received) / Double(expected)))
                        .tint(Theme.accent).controlSize(.small)
                }
                HStack {
                    Text(job.errorMessage ?? (waitsForWiFi ? String(localized: "等待 Wi-Fi") : job.status.label))
                    Spacer(minLength: 8)
                    if expected > 0 {
                        Text("\(Self.byteFormatter.string(fromByteCount: received)) / \(Self.byteFormatter.string(fromByteCount: expected))")
                            .monospacedDigit()
                    }
                }.font(Theme.Typography.caption).foregroundStyle(.secondary)
                if waitsForWiFi {
                    Button("使用当前网络下载") { Task { await manager.resume(job.id, allowsMetered: true) } }
                        .font(Theme.Typography.caption).buttonStyle(.plain).foregroundStyle(Theme.accent)
                }
            }
        }
        .padding(Theme.Spacing.control)
        .background(RoundedRectangle(cornerRadius: Theme.Radius.standard, style: .continuous)
            .fill(isHovering ? Color.primary.opacity(0.06) : .clear))
        .onHover { isHovering = $0 }
        .accessibilityElement(children: .contain)
    }

    private func control(_ icon: String, title: LocalizedStringKey, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: icon).font(.callout.weight(.medium))
                #if os(macOS)
                .frame(width: 28, height: 28)
                #else
                .frame(width: 44, height: 44)
                #endif
                // Without a shape only the glyph is tappable, which a finger misses.
                .contentShape(Rectangle())
        }
        .buttonStyle(.pressable)
        .foregroundStyle(.secondary)
        .accessibilityLabel(title)
    }
}

struct TrackDownloadActions: View {
    let track: Track
    var showsIcons = false
    /// Passed by menu hosts that already observe the track's state, so menu
    /// evaluation does not create/mutate `trackStates` (#67). This fork's
    /// body reads `DownloadManager.jobsByTrackID`, so it is accepted for
    /// call-site compatibility and not otherwise consulted.
    var externalState: TrackDownloadState? = nil
    /// Menu hosts may defer presentation until menu teardown finishes (#67);
    /// without one, presentation is deferred a runloop turn on iOS below.
    var onBeforePresent: ((@escaping () -> Void) -> Void)? = nil
    @ObservedObject private var downloads = DownloadManager.shared
    @ObservedObject private var localStore = LocalAudioLibraryStore.shared
    @State private var showLocalManager = false

    private var job: DownloadJob? { downloads.jobsByTrackID[track.id] }

    var body: some View {
        if track.platformSong?.kugou?.cloud == nil { downloadBody }
    }

    @ViewBuilder private var downloadBody: some View {
        if let job, job.status == .complete {
            Button(role: .destructive) { Task { await downloads.deleteLocalAudio(trackID: track.id) } } label: {
                actionLabel("移除下载", systemImage: "trash")
            }
        } else if let job, [.queued, .resolving, .downloading, .verifying, .waitingNetwork].contains(job.status) {
            if job.status != .verifying {
                Button { Task { await downloads.pause(job.id) } } label: { actionLabel("暂停下载", systemImage: "pause") }
            }
            Button(role: .destructive) { Task { await downloads.cancel(job.id) } } label: {
                actionLabel("取消下载", systemImage: "xmark")
            }
        } else if let job, job.status.canResume {
            Button { resume(job) } label: { actionLabel("继续下载", systemImage: "play") }
        } else {
            Button {
                let track = track
                runBeforePresent { MeteredDownloadCenter.shared.chooseSource(for: track) }
            } label: {
                actionLabel("下载…", systemImage: "arrow.down.circle")
            }
        }
    }

    @ViewBuilder
    private func actionLabel(_ title: LocalizedStringKey, systemImage: String) -> some View {
        if showsIcons { Label(title, systemImage: systemImage) }
        else { Text(title) }
    }

    private func runBeforePresent(_ action: @escaping () -> Void) {
        if let onBeforePresent { onBeforePresent(action) }
        else {
            #if os(iOS)
            // Let UIMenu / contextMenu teardown finish before presenting (#67).
            DispatchQueue.main.async { action() }
            #else
            action()
            #endif
        }
    }

    private func resume(_ job: DownloadJob) {
        let jobID = job.id
        runBeforePresent {
            MeteredDownloadCenter.shared.request(bulk: false, count: 1, network: downloads.network) { metered in
                Task { await downloads.resume(jobID, allowsMetered: metered) }
            }
        }
    }
}

struct DownloadCollectionButton: View {
    let tracks: [Track]
    let owner: String
    let name: String
    var enabled = true
    var compact = false
    var menuPresentation = false
    @ObservedObject private var downloads = DownloadManager.shared
    @ObservedObject private var localStore = LocalAudioLibraryStore.shared
    @State private var showLocalManager = false
    @ObservedObject private var progress = DownloadManager.shared.progress
    @EnvironmentObject private var settings: SettingsManager
    @State private var isSubmitting = false
    @State private var confirmRemoval = false
    @State private var pendingRemoval: Set<Int> = []
    @State private var isRemoving = false

    private var collectionJobs: [DownloadJob] { downloads.jobs.filter { $0.owners.contains(owner) } }
    private var downloadedIDs: Set<Int> {
        downloads.downloadedTrackIDs.intersection(tracks.map(\.id))
    }
    private var isComplete: Bool {
        !tracks.isEmpty && Set(tracks.map(\.id)).count == downloadedIDs.count
    }
    private var removalTitle: String {
        if owner.hasPrefix("album:") { return String(localized: "要移除此专辑的所有下载吗？") }
        if owner.hasPrefix("recents:") || owner.hasPrefix("liked:") {
            return String(localized: "要移除此列表的所有下载吗？")
        }
        return String(localized: "要移除此歌单的所有下载吗？")
    }
    private var removalAction: String {
        if owner.hasPrefix("album:") { return String(localized: "移除专辑下载") }
        if owner.hasPrefix("recents:") || owner.hasPrefix("liked:") {
            return String(localized: "移除列表下载")
        }
        return String(localized: "移除歌单下载")
    }
    private var isActive: Bool { collectionJobs.contains { $0.status.isInProgress } }
    private var canResume: Bool { collectionJobs.contains { $0.status.canResume && $0.status != .waitingNetwork } }
    private var fraction: Double? {
        let ids = Set(tracks.map(\.id))
        guard !ids.isEmpty else { return nil }
        let jobs = Dictionary(collectionJobs.map { ($0.track.id, $0) }, uniquingKeysWith: { first, _ in first })
        let saved = downloadedIDs
        let total = ids.reduce(0.0) { sum, id in
            sum + (jobs[id].flatMap { progress.fraction(for: $0) } ?? (saved.contains(id) ? 1 : 0))
        }
        return total > 0 ? total / Double(ids.count) : nil
    }
    private var title: String {
        if isActive || isSubmitting { return String(localized: "停止下载") }
        if canResume { return String(localized: "继续下载") }
        if isComplete { return removalAction }
        return String(localized: "下载全部")
    }

    var body: some View {
        if !tracks.contains(where: { $0.platformSong?.kugou?.cloud != nil }) { downloadBody }
    }

    /// A fresh download, where a tier can be chosen; stop, resume and remove stay plain actions.
    private var offersQualityChoice: Bool {
        !isActive && !canResume && !isComplete && enabled && !tracks.isEmpty && !isSubmitting && !isRemoving
    }

    @ViewBuilder private var downloadBody: some View {
        Group {
            if menuPresentation && offersQualityChoice {
                DownloadQualityMenu(title: "下载全部") { activate(quality: $0) }
                    .accessibilityIdentifier("collection-download-\(owner)")
                if tracks.count > 1 {
                    Button {
                        MeteredDownloadCenter.shared.openBatchDownload(tracks: tracks, owner: owner, name: name)
                    } label: {
                        Label("多选歌曲下载…", systemImage: "checklist")
                    }
                    .accessibilityIdentifier("collection-multiselect-download-\(owner)")
                }
            } else {
                actionButton
            }
            if menuPresentation { auxiliaryActions }
        }
    }

    private var actionButton: some View {
        Button(action: activate) {
            if menuPresentation {
                Label(title, systemImage: isActive ? "stop.circle" : (isComplete ? "checkmark.circle" : "arrow.down.circle"))
            } else {
                DownloadButtonIcon(isActive: isActive || isSubmitting, isComplete: isComplete && !canResume && !isActive,
                                   progress: fraction, size: compact ? 21 : 19, symbolSize: compact ? 16 : 14,
                                   completedSymbol: "checkmark")
                    .foregroundStyle(Theme.accent)
                    .frame(width: compact ? 38 : 34, height: compact ? 38 : 34)
                    .background(.primary.opacity(0.06), in: Circle())
                    .contentShape(Circle())
            }
        }
        .buttonStyle(.pressable)
        .accessibilityLabel(title)
        .accessibilityIdentifier("collection-download-\(owner)")
        .help(title)
        .disabled(isSubmitting || isRemoving || (!isActive && !canResume && (!enabled || tracks.isEmpty)))
        .alert(removalTitle, isPresented: $confirmRemoval) {
            Button("移除下载", role: .destructive) { removeDownloads() }
            Button("取消", role: .cancel) {}
        } message: {
            Text("其他歌单中的相同歌曲也会移除下载。")
        }
        .contextMenu {
            if !menuPresentation { auxiliaryActions }
        }
    }

    @ViewBuilder
    private var auxiliaryActions: some View {
        if !menuPresentation, offersQualityChoice {
            DownloadQualityMenu(title: "下载全部") { activate(quality: $0) }
        }
        if collectionJobs.contains(where: { [.queued, .resolving, .downloading, .waitingNetwork].contains($0.status) }) {
            Button("暂停下载") {
                Task { await downloads.pauseCollection(owner)
                }
            }
        }
        if canResume && !menuPresentation {
            Button("继续下载") {
                let count = collectionJobs.filter { $0.status.canResume }.count
                MeteredDownloadCenter.shared.request(bulk: true, count: count, network: downloads.network) { metered in
                    Task { await downloads.resumeCollection(owner, allowsMetered: metered) }
                }
            }
        }
        if canResume || (isActive && !menuPresentation) {
            Button("停止下载") {
                Task { await downloads.cancelCollection(owner) }
            }
        }
        if !downloadedIDs.isEmpty && (!menuPresentation || !isComplete) {
            Button(removalAction, role: .destructive) { requestRemoval() }
        }
    }

    private func activate() { activate(quality: nil) }

    private func activate(quality: AudioQuality?) {
        guard !isSubmitting, !isRemoving else { return }
        if quality == nil && !isActive && !canResume && isComplete { requestRemoval(); return }
        if isActive {
            isSubmitting = true
            Task {
                defer { isSubmitting = false }
                await downloads.cancelCollection(owner)
            }
            return
        }
        let level = (quality ?? settings.preferredDownloadQuality).rawValue
        MeteredDownloadCenter.shared.request(bulk: true, count: tracks.count, network: downloads.network) { metered in
            isSubmitting = true
            Task {
                defer { isSubmitting = false }
                await downloads.resumeCollection(owner, allowsMetered: metered)
                await downloads.enqueue(tracks: tracks, owner: owner, name: name,
                                        quality: level, allowsMetered: metered)
            }
        }
    }

    private func requestRemoval() {
        pendingRemoval = downloadedIDs
        guard !pendingRemoval.isEmpty else { return }
        confirmRemoval = true
    }

    private func removeDownloads() {
        let ids = pendingRemoval
        guard !ids.isEmpty, !isRemoving else { return }
        isRemoving = true
        Task {
            defer { isRemoving = false }
            let succeeded = await downloads.deleteLocalAudio(trackIDs: ids)
            pendingRemoval = []
            if !succeeded { ToastCenter.shared.show(String(localized: "部分下载未能移除，请重试")) }
        }
    }
}

/// Safe modal multi-select downloader shared by Playlist, Album, Artist, and Daily pages (Issue #33 / #78).
struct TrackSelectionDownloadSheet: View {
    let tracks: [Track]
    let owner: String
    let name: String

    @Environment(\.dismiss) private var dismiss
    @EnvironmentObject private var settings: SettingsManager
    @ObservedObject private var downloads = DownloadManager.shared
    @State private var selectedIDs: Set<Int> = []
    @State private var selectedQuality: AudioQuality = SettingsManager.shared.preferredDownloadQuality

    private var chosenTracks: [Track] {
        tracks.filter { selectedIDs.contains($0.id) }
    }

    var body: some View {
        NavigationStack {
            List {
                Section {
                    Picker("下载音质", selection: $selectedQuality) {
                        ForEach([AudioQuality.standard, .higher, .exhigh, .lossless, .hires, .jymaster], id: \.self) { tier in
                            Text(AudioQualityOption.unifiedTitle(quality: tier)).tag(tier)
                        }
                    }
                    Toggle("同时保存同名 .lrc 歌词", isOn: Binding(
                        get: { UserDefaults.standard.bool(forKey: PlaybackEnhancements.downloadLyrics) },
                        set: { UserDefaults.standard.set($0, forKey: PlaybackEnhancements.downloadLyrics) }
                    ))
                }
                Section {
                    ForEach(tracks) { track in
                        let picked = selectedIDs.contains(track.id)
                        Button {
                            if picked { selectedIDs.remove(track.id) }
                            else { selectedIDs.insert(track.id) }
                        } label: {
                            HStack(spacing: 10) {
                                Image(systemName: picked ? "checkmark.circle.fill" : "circle")
                                    .foregroundStyle(picked ? Theme.accent : .secondary)
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(track.name).foregroundStyle(.primary).lineLimit(1)
                                    Text(track.artistNames).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                                }
                                Spacer()
                                if downloads.downloadedTrackIDs.contains(track.id) {
                                    Text("已下载").font(.caption2).foregroundStyle(.secondary)
                                }
                            }
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                    }
                } header: {
                    HStack {
                        Text("\(name)（已选 \(selectedIDs.count) / \(tracks.count)）")
                        Spacer()
                        Button(selectedIDs.count == tracks.count ? "全不选" : "全选") {
                            selectedIDs = selectedIDs.count == tracks.count ? [] : Set(tracks.map(\.id))
                        }
                        .font(.caption)
                    }
                }
            }
            .navigationTitle("多选下载")
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("下载 (\(chosenTracks.count))") {
                        let list = chosenTracks
                        guard !list.isEmpty else { return }
                        let level = selectedQuality.rawValue
                        dismiss()
                        MeteredDownloadCenter.shared.request(bulk: list.count > 1, count: list.count, network: downloads.network) { metered in
                            Task {
                                await downloads.enqueue(tracks: list, owner: owner, name: name,
                                                        quality: level, allowsMetered: metered)
                            }
                        }
                    }
                    .disabled(chosenTracks.isEmpty)
                }
            }
        }
        #if os(macOS)
        .frame(minWidth: 460, idealWidth: 520, minHeight: 500, idealHeight: 600)
        #endif
        .onAppear {
            selectedQuality = settings.preferredDownloadQuality
        }
    }
}
