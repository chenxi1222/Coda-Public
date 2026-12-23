import SwiftUI

/// Shared rhythm for the recommendation page, including its nested song sections.
enum HomeLayout {
    static let sectionSpacing = Theme.Spacing.discoverySection
    static let headerSpacing = Theme.Spacing.component
    static let headerHeight: CGFloat = 44
    /// Song sections sit directly under their title, without a rule between them.
    static let songHeaderHeight: CGFloat = 36
    static let songHeaderSpacing = Theme.Spacing.tight
    /// Every home cover shelf matches the radar cards in the first row, on all platforms.
    static let coverSize: CGFloat = Theme.Layout.cardSize
    /// Covers share the radar cards' continuous corner radius.
    static let coverCornerRadius: CGFloat = Theme.Radius.cover
}

@MainActor
final class HomeViewModel: ObservableObject {
    /// Every aggregated platform's charts, on the explore page.
    static let aggregateToplists = HomeViewModel()

    enum State {
        case idle, loading, loaded
        case error(String)
    }

    typealias ToplistPreview = (tracks: [Track], previousRanks: [Int: Int], growthRatios: [Int: Double])
    private let fetchRadarPlaylists: () async throws -> [RadarPlaylist]
    private let fetchToplistPreview: (Int) async throws -> ToplistPreview
    private let refreshGate = PanelRefreshGate()
    private var authentication: String?
    private var radarFetchedAt: Date?
    private var radarAuthentication: String?
    private var radarRequest: UUID?

    init(fetchRadarPlaylists: @escaping () async throws -> [RadarPlaylist] = { try await MusicLibrary.radarPlaylists() },
         fetchToplistPreview: @escaping (Int) async throws -> ToplistPreview = { try await MusicLibrary.toplistPreviewTracks(id: $0) }) {
        self.fetchRadarPlaylists = fetchRadarPlaylists
        self.fetchToplistPreview = fetchToplistPreview
    }

    enum Module: Hashable { case features, toplists, albums, artists }
    @Published private(set) var loadingModules: Set<Module> = [.features, .toplists, .albums, .artists]
    @Published var state: State = .idle
    @Published var radarPlaylists: [RadarPlaylist] = []
    @Published var toplists: [ToplistItem] = []
    @Published var toplistGrowthRatios: [Int: [Int: Double]] = [:]
    @Published var toplistPreviousRanks: [Int: [Int: Int]] = [:]
    @Published var toplistTracks: [Int: [Track]] = [:]
    @Published var failedToplistIDs: Set<Int> = []
    private var toplistRequests: [Int: UUID] = [:]
    private var toplistFetchedAt: [Int: Date] = [:]
    /// The platform of each chart, when several platforms share the list.
    @Published private(set) var toplistProviders: [Int: MusicProvider] = [:]
    @Published private(set) var toplistsByProvider: [MusicProvider: [ToplistItem]] = [:]
    @Published private(set) var failedToplistProviders: Set<MusicProvider> = []
    static let homeToplistIDs = [19_723_756, 3_778_678, 3_779_629]

    let albumPages = HorizontalPageSource<AlbumSummary>(pageSize: 20)
    @Published var newAlbums: [AlbumSummary] = []
    @Published var topArtists: [ArtistSummary] = []
    @Published var dailyFirstCover: String?
    @Published var refreshError: String?
    func load(loggedIn: Bool, force: Bool = false) async {
        let binding = MusicProviderContext.shared.authenticationKey
        if binding != authentication {
            authentication = binding; refreshGate.invalidate()
            dailyFirstCover = nil
            toplists = []; newAlbums = []; topArtists = []
            albumPages.replace([], hasMore: false)
            state = .idle
            toplistRequests = [:]; toplistFetchedAt = [:]
            toplistTracks = [:]; toplistPreviousRanks = [:]; toplistGrowthRatios = [:]
            failedToplistIDs = []
        }
        guard let ticket = refreshGate.begin(key: binding ?? "guest", lifetime: 1800, force: force) else {
            for chart in toplists.prefix(3) { await loadToplistTracks(id: chart.id) }
            await refreshRadarPlaylists(loggedIn: loggedIn, force: force)
            await refreshDailyCover(loggedIn: loggedIn, force: force)
            return
        }
        var success = false
        defer { refreshGate.finish(ticket, success: success) }
        albumPages.invalidate()
        loadingModules = [.features, .toplists, .albums, .artists]
        if toplists.isEmpty && newAlbums.isEmpty { state = .loading }

        let provider = MusicProviderContext.shared.current
        // Each module commits a complete batch and clears its own skeleton.
        // Slow modules never hold the rest of the page behind a loading state.
        @MainActor func acceptContent() -> Bool {
            !Task.isCancelled && refreshGate.accepts(ticket)
                && binding == MusicProviderContext.shared.authenticationKey
        }
        @MainActor @Sendable func loadCharts() async -> Bool {
            defer { if refreshGate.isCurrent(ticket) { loadingModules.remove(.toplists) } }
            guard let charts = try? await MusicLibrary.toplists(), acceptContent() else { return false }
            let ordered = Self.leadingFirst(charts)
            await withTaskGroup(of: Void.self) { group in
                for chart in ordered.prefix(3) {
                    group.addTask { await self.loadToplistTracks(id: chart.id, force: force) }
                }
            }
            guard acceptContent() else { return false }
            toplists = ordered
            state = .loaded
            return true
        }
        @MainActor @Sendable func loadAlbums() async -> Bool {
            defer { if refreshGate.isCurrent(ticket) { loadingModules.remove(.albums) } }
            guard provider.supports(.newAlbums) else { return true }
            guard let albums = try? await MusicLibrary.newAlbums(limit: 20), acceptContent() else { return false }
            newAlbums = albums
            albumPages.replace(albums, hasMore: albums.count == 20)
            if !albums.isEmpty { state = .loaded }
            return true
        }
        @MainActor @Sendable func loadArtists() async -> Bool {
            defer { if refreshGate.isCurrent(ticket) { loadingModules.remove(.artists) } }
            guard provider.supports(.topArtists) else { return true }
            guard let artists = try? await MusicLibrary.topArtists(), acceptContent() else { return false }
            topArtists = artists.shuffled()
            return true
        }
        @MainActor @Sendable func loadFeatures() async {
            defer { if refreshGate.isCurrent(ticket) { loadingModules.remove(.features) } }
            async let daily: Void = refreshDailyCover(loggedIn: loggedIn, force: force)
            async let radar: Void = refreshRadarPlaylists(loggedIn: loggedIn, force: force)
            _ = await (daily, radar)
        }
        async let chartsTask = loadCharts()
        async let albumsTask = loadAlbums()
        async let artistsTask = loadArtists()
        async let featuresTask: Void = loadFeatures()
        let (charts, albums, artists) = await (chartsTask, albumsTask, artistsTask)
        await featuresTask
        guard refreshGate.accepts(ticket), binding == MusicProviderContext.shared.authenticationKey else { return }
        success = charts && albums && artists
        refreshError = success ? nil : String(localized: "部分推荐刷新失败，请重试")
        state = toplists.isEmpty && newAlbums.isEmpty ? .error(String(localized: "网络连接失败")) : .loaded
    }

    private func refreshDailyCover(loggedIn: Bool, force: Bool) async {
        guard loggedIn, MusicProviderContext.shared.current.supports(.dailySongs) else { dailyFirstCover = nil; return }
        let binding = MusicProviderContext.shared.authenticationKey
        await SidebarResources.daily.load(lifetime: 86_400, key: SidebarResources.dailyPeriod(), force: force) {
            try await MusicLibrary.dailyRecommendSongs()
        }
        guard !Task.isCancelled, binding == MusicProviderContext.shared.authenticationKey else { return }
        dailyFirstCover = SidebarResources.daily.value.first?.album.picUrl
    }

    nonisolated static func leadingFirst(_ charts: [ToplistItem]) -> [ToplistItem] {
        let leading = homeToplistIDs.compactMap { id in charts.first { $0.id == id } }
        var seen = Set<Int>()
        return (leading + charts).filter { seen.insert($0.id).inserted }
    }

    /// Loads several platforms' charts side by side; a slow or failing one never
    /// holds back the rest. Not cancelled by the page that asked for it.
    func loadToplists(of providers: [MusicProvider], force: Bool = false,
                      fetch: @escaping @MainActor () async throws -> [ToplistItem] = { try await MusicLibrary.toplists() }) async {
        await Task {
            let providers = providers.filter { $0.supports(.toplists) }
            let key = providers.map(\.rawValue).joined(separator: "|") + ":\(MusicProviderContext.shared.ticket)"
            guard let ticket = refreshGate.begin(key: key, lifetime: 1800, force: force) else { return }
            var failed: Set<MusicProvider> = []
            toplistsByProvider = toplistsByProvider.filter { providers.contains($0.key) }
            failedToplistProviders = []
            mixToplists(of: providers)
            if toplists.isEmpty { loadingModules.insert(.toplists) } else { loadingModules.remove(.toplists) }
            await withTaskGroup(of: (MusicProvider, [ToplistItem]?).self) { group in
                for provider in providers {
                    group.addTask { @MainActor in
                        (provider, try? await MusicProviderContext.scope(provider) { try await fetch() })
                    }
                }
                for await (provider, charts) in group {
                    guard refreshGate.accepts(ticket) else { continue }
                    if let charts {
                        toplistsByProvider[provider] = Self.leadingFirst(charts)
                        mixToplists(of: providers)
                        if !toplists.isEmpty { loadingModules.remove(.toplists) }
                    } else {
                        failed.insert(provider)
                        failedToplistProviders = failed
                    }
                }
            }
            if refreshGate.isCurrent(ticket) { loadingModules.remove(.toplists) }
            refreshGate.finish(ticket, success: failed.isEmpty)
        }.value
    }

    /// Charts take turns by platform, so every platform appears near the start.
    private func mixToplists(of providers: [MusicProvider]) {
        let groups = providers.map { toplistsByProvider[$0] ?? [] }
        toplistProviders = Dictionary(zip(providers, groups).flatMap { provider, charts in
            charts.map { ($0.id, provider) }
        }, uniquingKeysWith: { first, _ in first })
        var seenChartIDs = Set<Int>()
        toplists = (0..<(groups.map(\.count).max() ?? 0)).flatMap { index in
            groups.compactMap { $0.indices.contains(index) ? $0[index] : nil }
        }.filter { seenChartIDs.insert($0.id).inserted }
    }

    func reload(loggedIn: Bool) async {
        await load(loggedIn: loggedIn, force: true)
    }

    /// Cache previews and request additional charts only as they become visible.
    func loadToplistTracks(id: Int, force: Bool = false, now: Date = Date()) async {
        if !force {
            guard toplistRequests[id] == nil else { return }
            if let fetchedAt = toplistFetchedAt[id], now.timeIntervalSince(fetchedAt) >= 0,
               now.timeIntervalSince(fetchedAt) < 1800 { return }
        }
        let request = UUID()
        let binding = MusicProviderContext.shared.authenticationKey
        toplistRequests[id] = request
        defer { if toplistRequests[id] == request { toplistRequests[id] = nil } }
        do {
            let tracks = try await fetchToplistPreview(id)
            try Task.checkCancellation()
            guard toplistRequests[id] == request, binding == MusicProviderContext.shared.authenticationKey else { return }
            toplistGrowthRatios[id] = tracks.growthRatios
            toplistPreviousRanks[id] = tracks.previousRanks
            toplistTracks[id] = tracks.tracks
            toplistFetchedAt[id] = now
            failedToplistIDs.remove(id)
        } catch {
            if !Task.isCancelled, toplistRequests[id] == request,
               binding == MusicProviderContext.shared.authenticationKey { failedToplistIDs.insert(id) }
        }
    }

    func retryToplistTracks(id: Int) async {
        failedToplistIDs.remove(id)
        await loadToplistTracks(id: id, force: true)
    }

    func refreshRadarPlaylists(loggedIn: Bool, force: Bool = false, now: Date = Date()) async {
        let authentication = MusicProviderContext.shared.authenticationKey
        if !loggedIn || radarAuthentication != authentication {
            radarPlaylists = []
            radarFetchedAt = nil
            radarRequest = nil
            radarAuthentication = authentication
        }
        guard loggedIn, MusicProviderContext.shared.current.supports(.radarPlaylists) else { radarPlaylists = []; return }
        if !force {
            guard radarRequest == nil else { return }
            if let fetchedAt = radarFetchedAt,
               now.timeIntervalSince(fetchedAt) < 300,
               Calendar.current.isDate(fetchedAt, inSameDayAs: now) { return }
        }
        let request = UUID()
        radarRequest = request
        defer { if radarRequest == request { radarRequest = nil } }
        do {
            let fresh = try await fetchRadarPlaylists()
            guard !Task.isCancelled, radarRequest == request,
                  authentication == MusicProviderContext.shared.authenticationKey else { return }
            // Replace the whole successful snapshot: removals and reordering are source updates too.
            radarPlaylists = fresh
            radarFetchedAt = now
        } catch {
            // Keep the previous snapshot on transport/schema failure and retry on the next refresh.
        }
    }


}

struct HomeView: View {
    var body: some View {
        AggregateHomeView()
            .environment(\.denseTrackRows, true)
    }
}

/// A fixed card width, or the full column when `size` is nil. The fixed case must
/// be `width`, not `maxWidth`: a horizontal shelf measures its height with no
/// proposed width, where `maxWidth` reports a wrapping title as one line. The
/// shelf then came out one line short and clipped cards with two-line titles.
private struct CoverCardWidth: ViewModifier {
    let size: CGFloat?

    @ViewBuilder
    func body(content: Content) -> some View {
        if let size {
            content.frame(width: size, alignment: .leading)
        } else {
            content.frame(maxWidth: .infinity, alignment: .leading)
        }
    }
}

/// Card body without its own Button wrapper (for use inside NavigationLink).
struct CoverCardBody: View {
    let coverURL: URL?
    var playlistID: Int?
    let title: String
    var subtitle: String?
    var playCount: Int = 0
    var size: CGFloat = Theme.Layout.cardSize
    var cornerRadius: CGFloat = Theme.Radius.cover
    var reservesTitleSpace = false
    var badge: MusicProvider?
    /// Shown after the badge, in the same capsule.
    var badgeLabel: String?
    /// The play-count badge over the cover's top trailing corner; off unless asked for.
    var showsPlayCountBadge = false
    var onPlay: (() -> Void)?

    @State private var isHovering = false
    @Environment(\.flexibleCardWidth) private var flexibleWidth

    var body: some View {
        VStack(alignment: .leading, spacing: Theme.Spacing.small) {
            artwork
                .clipShape(RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                        .strokeBorder(.primary.opacity(0.08), lineWidth: 0.5)
                )
                .overlay(alignment: .topTrailing) {
                    if showsPlayCountBadge, playCount > 0 {
                        PlayCountBadge(count: playCount)
                            .padding(Theme.Spacing.small)
                    }
                }
                .overlay(alignment: .topLeading) {
                    if let badge, let badgeLabel {
                        CoverInfoBadge(provider: badge, text: badgeLabel)
                            .padding(Theme.Spacing.small)
                    } else if let badge {
                        CoverPlatformMarks(providers: [badge])
                    }
                }
                // One bitmap per cover instead of a masked layer stack; the
                // play control stays outside so it remains a live control.
                .drawingGroup()
                .overlay(alignment: .bottomLeading) {
                    if let onPlay, isHovering {
                        PlayOverlayButton(visible: true, action: onPlay)
                            .padding(Theme.Spacing.small)
                            .transition(.opacity.combined(with: .scale(scale: 0.7)))
                    }
                }
                .animation(AppAnimation.spring, value: isHovering)

            Text(title)
                .font(Theme.Typography.body.weight(.medium))
                .lineLimit(2, reservesSpace: reservesTitleSpace)
                .fixedSize(horizontal: false, vertical: true)
                .multilineTextAlignment(.leading)
                .foregroundStyle(.primary)
                .modifier(CoverCardWidth(size: flexibleWidth ? nil : size))
            if let subtitle, !subtitle.isEmpty {
                Text(subtitle)
                    .font(Theme.Typography.caption)
                    .lineLimit(1)
                    .foregroundStyle(.secondary)
                    .modifier(CoverCardWidth(size: flexibleWidth ? nil : size))
            }
        }
        .modifier(CoverCardWidth(size: flexibleWidth ? nil : size))
        .contentShape(Rectangle())
        #if os(macOS)
        .modifier(ConditionalHover(enabled: onPlay != nil) { isHovering = $0 })
        #endif
    }

    @ViewBuilder
    private var artwork: some View {
        if flexibleWidth {
            Color.clear
                .aspectRatio(1, contentMode: .fit)
                .overlay {
                    PlaylistArtwork(coverURL: coverURL, playlistID: playlistID, animated: false)
                }
        } else {
            PlaylistArtwork(coverURL: coverURL, playlistID: playlistID, animated: false)
                .frame(width: size, height: size)
        }
    }
}

#if os(macOS)
/// Attaches `scrollAwareHover` only when a card actually reacts to hover,
/// avoiding redundant tracking areas on shelves whose cards have no play overlay.
private struct ConditionalHover: ViewModifier {
    let enabled: Bool
    let action: (Bool) -> Void

    @ViewBuilder
    func body(content: Content) -> some View {
        if enabled {
            content.scrollAwareHover(perform: action)
        } else {
            content
        }
    }
}
#endif


/// Charts grouped by platform: one page per platform, its first four charts
/// stacked vertically, swiping sideways to switch platform.
struct HomeToplistsSection: View {
    @ObservedObject var model: HomeViewModel
    let contentInset: CGFloat
    /// Platform order for the pages; derived from the model when empty.
    var providers: [MusicProvider] = []
    @Environment(\.openDestination) private var openDestination
    private var phoneLayout = PhonePageLayout()

    init(model: HomeViewModel, contentInset: CGFloat, providers: [MusicProvider] = []) {
        self.model = model
        self.contentInset = contentInset
        self.providers = providers
    }

    /// One platform's page: its leading charts, at most four.
    struct Page: Identifiable {
        let provider: MusicProvider?
        let charts: [ToplistItem]
        var id: String { provider?.rawValue ?? "single" }
    }

    private var pages: [Page] {
        let ordered = providers.filter { $0.supports(.toplists) }
        let grouped = ordered.compactMap { provider -> Page? in
            guard let charts = model.toplistsByProvider[provider], !charts.isEmpty else { return nil }
            return Page(provider: provider, charts: Array(charts.prefix(4)))
        }
        if !grouped.isEmpty { return grouped }
        // One platform (or charts not grouped yet): a single page.
        return model.toplists.isEmpty ? [] : [Page(provider: nil, charts: Array(model.toplists.prefix(4)))]
    }

    private var pageHeight: CGFloat {
        let rows = max(1, pages.map { $0.charts.count }.max() ?? 0)
        return ToplistChartRow.height * CGFloat(rows) + Theme.Spacing.small * CGFloat(rows - 1)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: HomeLayout.headerSpacing) {
            NavigationLink(value: Destination.toplists) {
                HStack(spacing: Theme.Spacing.small) {
                    Text("排行榜").font(Theme.Typography.sectionTitle.bold())
                    DisclosureChevron()
                }
                .foregroundStyle(.primary)
                .frame(minHeight: HomeLayout.headerHeight)
                .contentShape(Rectangle())
            }
            .buttonStyle(.headerPress)
            .accessibilityHint("查看全部排行榜")
            .padding(.horizontal, contentInset)
            .aboveHorizontalScroller()

            if model.loadingModules.contains(.toplists), pages.isEmpty {
                MusicLibraryLoadingView(rowsPerColumn: 4, scrollsHorizontally: true,
                                        showsHorizontalPanel: false,
                                        horizontalInset: Theme.Layout.trackListInset)
            } else if !pages.isEmpty {
                GeometryReader { geometry in
                    let available = geometry.size.width - 2 * Theme.Layout.trackListInset
                    let peek: CGFloat = phoneLayout.isEnabled && pages.count > 1 ? 20 : 0
                    let width = Theme.Layout.songShelfColumnWidth(available: available, peek: peek)
                    HorizontalPagingScrollView(itemCount: pages.count,
                                               resetKey: pages.map(\.id).joined(separator: "|"),
                                               pageSize: 3,
                                               horizontalInset: Theme.Layout.trackListInset,
                                               spacing: Theme.Spacing.group) { visibleCount in
                        LazyHStack(alignment: .top, spacing: Theme.Spacing.group) {
                            ForEach(pages.prefix(visibleCount)) { page in
                                pageView(page)
                                    .frame(width: width, height: pageHeight, alignment: .topLeading)
                            }
                        }
                    } placeholder: {
                        EmptyView()
                    }
                }
                .frame(height: pageHeight)
            }
        }
    }

    private func pageView(_ page: Page) -> some View {
        VStack(alignment: .leading, spacing: Theme.Spacing.small) {
            ForEach(page.charts) { chart in
                ToplistChartRow(chart: chart, provider: page.provider) {
                    openDestination(.playlist(chart.id))
                }
            }
        }
    }
}

/// One chart as a compact row: cover, name, platform and update schedule.
struct ToplistChartRow: View {
    let chart: ToplistItem
    var provider: MusicProvider?
    let onOpen: () -> Void

    static let height: CGFloat = 64

    private var subtitle: String {
        [provider?.name, chart.updateFrequency].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: " · ")
    }

    var body: some View {
        Button(action: onOpen) {
            HStack(spacing: Theme.Spacing.control) {
                CachedAsyncImage(url: chart.coverImgUrl?.resizedImageURL(160), animated: false)
                    .frame(width: 48, height: 48)
                    .clipShape(RoundedRectangle(cornerRadius: Theme.Radius.small, style: .continuous))
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: Theme.Spacing.tight) {
                    HStack(spacing: Theme.Spacing.tight) {
                        if let provider {
                            PlatformMark(provider: provider, size: 16).accessibilityHidden(true)
                        }
                        Text(chart.name)
                            .font(Theme.Typography.trackTitle)
                            .lineLimit(1)
                    }
                    if !subtitle.isEmpty {
                        Text(subtitle)
                            .font(Theme.Typography.secondary)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                }
                Spacer(minLength: 8)
                DisclosureChevron()
            }
            .padding(.horizontal, Theme.Layout.trackRowHorizontalInset)
            .foregroundStyle(.primary)
            .frame(height: Self.height)
            .contentShape(Rectangle())
        }
        .buttonStyle(.rowPress)
        .accessibilityLabel(provider.map { "\($0.name) \(chart.name)" } ?? chart.name)
    }
}
