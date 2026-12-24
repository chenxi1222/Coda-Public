import Combine
import Foundation

/// One kind of playlist, gathered from every platform that offers it.
struct ExploreCategory: Identifiable, Equatable {
    struct Source: Hashable {
        let provider: MusicProvider
        let feed: ExploreFeed
    }

    let title: String
    var sources: [Source]
    /// The earliest tier any platform gave this kind; decides its explore group.
    var tier: ExploreTier = .curated
    var id: String { title }

    var group: ExploreShelfGroup { ExploreShelfGroup.of(title: title, tier: tier) }

    /// Platforms name the same kind differently; the shelf uses one name for all.
    private static let aliases = [
        "国语": "华语", "电音": "电子", "嘻哈": "说唱", "动漫": "ACG", "老歌": "怀旧", "官方歌单": "官方",
    ]

    /// Each platform's shelves (`PlatformExplore`), tier by tier; shelves with one name join.
    @MainActor
    static func all(of providers: [MusicProvider]) -> [ExploreCategory] {
        let shelves = providers.flatMap { provider in
            ((provider.platform as? any PlatformExplore)?.exploreShelves ?? []).map { (provider, $0) }
        }
        var result: [ExploreCategory] = []
        for tier in [ExploreTier.recommended, .popular, .curated, .styles] {
            for (provider, shelf) in shelves where shelf.tier == tier {
                // Radios are not part of explore anymore.
                guard !shelf.title.contains("电台"),
                      !shelf.feed.id.lowercased().contains("radio") else { continue }
                let title = aliases[shelf.title] ?? shelf.title
                let source = Source(provider: provider, feed: shelf.feed)
                if let index = result.firstIndex(where: { $0.title == title }) {
                    // Two of one platform's kinds may share a name here; the first one stands.
                    if !result[index].sources.contains(where: { $0.provider == provider }) { result[index].sources.append(source) }
                } else {
                    result.append(.init(title: title, sources: [source], tier: tier))
                }
            }
        }
        return result
    }
}

/// The explore page's four groups. Only the chosen group's shelves are built,
/// so their playlists load on demand instead of all at once.
enum ExploreShelfGroup: String, CaseIterable, Identifiable {
    case featured = "精选"
    case styles = "风格"
    case scenes = "场景"
    case more = "更多"
    var id: String { rawValue }

    private static let sceneWords = ["场景", "心情", "时段", "清晨", "夜晚", "深夜", "午后", "运动",
                                     "健身", "跑步", "学习", "工作", "办公", "睡眠", "助眠", "驾驶",
                                     "开车", "派对", "聚会", "旅行", "咖啡", "雨天", "放松", "治愈",
                                     "冥想", "专注"]
    private static let styleWords = ["华语", "欧美", "日语", "韩语", "粤语", "电子", "说唱", "摇滚",
                                     "民谣", "爵士", "古典", "ACG", "怀旧", "流行", "乡村", "蓝调",
                                     "金属", "朋克", "R&B", "独立", "小语种", "轻音乐", "纯音乐",
                                     "影视", "游戏"]

    /// Scene names win over tier: a platform may file 「运动」 under styles.
    static func of(title: String, tier: ExploreTier) -> ExploreShelfGroup {
        if sceneWords.contains { title.contains($0) } { return .scenes }
        switch tier {
        case .recommended, .popular: return .featured
        case .styles: return .styles
        case .curated:
            return styleWords.contains { title.contains($0) } ? .styles : .more
        }
    }
}

/// The categories of the aggregated platforms. Some platforms list theirs on request.
@MainActor
final class ExploreCatalog: ObservableObject {
    static let shared = ExploreCatalog()
    /// Changes when a platform's categories arrive.
    @Published private var revision = 0
    private let gate = PanelRefreshGate()

    /// Guests browse the platform they chose.
    static var providers: [MusicProvider] {
        let mode = AggregateMode.shared
        if !mode.browsingProviders.isEmpty { return mode.browsingProviders }
        return AccountStore.shared.hasAuthCookie ? [] : [AccountStore.shared.provider]
    }

    private var cachedCategories: (key: String, revision: Int, value: [ExploreCategory])?

    /// Cached: recomputing in every `body` pass re-reads every plugin
    /// platform's shelf registration and rebuilds the category list while
    /// the explore page is being built, amplifying the first-open load.
    var categories: [ExploreCategory] {
        let providers = Self.providers
        let key = providers.map(\.rawValue).joined(separator: "|")
        if let cachedCategories, cachedCategories.key == key, cachedCategories.revision == revision {
            return cachedCategories.value
        }
        let value = ExploreCategory.all(of: providers)
        cachedCategories = (key, revision, value)
        return value
    }

    func category(titled title: String) -> ExploreCategory? { categories.first { $0.title == title } }

    /// Without the answer a platform still takes part in 「推荐歌单」; the next visit asks again.
    func load() async {
        for provider in Self.providers {
            guard let explore = provider.platform as? any PlatformExplore,
                  let ticket = gate.begin(key: provider.rawValue, lifetime: 3600) else { continue }
            await Task {
                let changed = await MusicProviderContext.scope(provider) { await explore.refreshExploreShelves() }
                if changed == true, gate.accepts(ticket) { revision += 1 }
                gate.finish(ticket, success: changed != nil)
            }.value
        }
    }
}

/// One category's playlists, page by page from all its platforms at once.
@MainActor
final class ExploreCategoryModel: ObservableObject {
    typealias Fetch = @MainActor (ExploreCategory.Source, ExploreCursor) async throws -> ExplorePage

    struct Item: Identifiable {
        let playlist: PlaylistSummary
        let provider: MusicProvider
        var id: Int { playlist.id }
    }

    @Published private(set) var items: [Item] = []
    @Published private(set) var isLoading = false
    /// Whether the category has answered once, successfully or not.
    @Published private(set) var isSettled = false
    @Published private var states: [Key: State] = [:]

    private struct Key: Hashable {
        let source: ExploreCategory.Source
        let userID: String?
    }
    private struct State {
        var next: ExploreCursor? = .init()
        var error: String?
    }

    private var keys: [Key] = []
    /// Each round holds one page of every platform that still has one, so later
    /// pages never move the cards already shown.
    private var rounds: [[Key: [PlaylistSummary]]] = []
    private let gate = PanelRefreshGate()
    private var generation = UUID()
    private let fetch: Fetch

    init(fetch: @escaping Fetch = ExploreCategoryModel.request) { self.fetch = fetch }

    /// A shelf and the page behind its header share what is already loaded.
    private static var models: [String: ExploreCategoryModel] = [:]
    static func shared(_ title: String) -> ExploreCategoryModel {
        if let model = models[title] { return model }
        let model = ExploreCategoryModel()
        models[title] = model
        return model
    }

    private var eligible: [Key] { keys.filter { states[$0]?.next != nil && states[$0]?.error == nil } }
    private var failed: [Key] { keys.filter { states[$0]?.error != nil } }
    var hasMore: Bool { !eligible.isEmpty }
    /// A failed platform only interrupts once the others have nothing left.
    var errorMessage: String? { !isLoading && eligible.isEmpty ? failed.first.flatMap { states[$0]?.error } : nil }
    /// Not the shown count: a page of known playlists must still let the next one load.
    private(set) var revision = 0

    static func refreshKey(of category: ExploreCategory) -> String {
        category.sources.map { "\($0.provider.rawValue):\(AggregateMode.shared.userID(of: $0.provider) ?? "")" }
            .joined(separator: "|") + ":\(MusicProviderContext.shared.ticket)"
    }

    /// Not cancelled by the shelf that asked for it, which may scroll away.
    func refresh(_ category: ExploreCategory, force: Bool = false) async {
        await Task {
            let key = Self.refreshKey(of: category)
            guard let ticket = gate.begin(key: key, lifetime: 900, force: force) else { return }
            // Dedupe defensively: a duplicated source (e.g. a platform
            // registered twice) must never trap on duplicate dictionary keys.
            var seenKeys = Set<Key>()
            keys = category.sources
                .map { Key(source: $0, userID: AggregateMode.shared.userID(of: $0.provider)) }
                .filter { seenKeys.insert($0).inserted }
            generation = UUID()
            states = Dictionary(keys.map { ($0, State()) }, uniquingKeysWith: { first, _ in first })
            // The first cards stay until their platform answers again.
            rounds = [(rounds.first ?? [:]).filter { keys.contains($0.key) }]
            mix()
            await run(keys, round: 0)
            gate.finish(ticket, success: failed.isEmpty)
        }.value
    }

    func loadMore() async {
        guard !isLoading else { return }
        let targets = eligible.isEmpty ? failed : eligible
        guard !targets.isEmpty else { return }
        rounds.append([:])
        await run(targets, round: rounds.count - 1)
    }

    private func run(_ targets: [Key], round: Int) async {
        let request = generation
        isLoading = true
        for key in targets { states[key]?.error = nil }
        await Task {
            // Sequential per source, not a task group: on iOS 27 the
            // MainActor-isolated task-group children crash in
            // swift::TaskGroup::offer (EXC_BAD_ACCESS at 0x20) when a child
            // completes, which is exactly the explore-open crash. Shelves
            // still load in parallel with each other; only one category's
            // few platform sources now answer one after another.
            for key in targets {
                let cursor = states[key]?.next ?? .init()
                let result: Result<ExplorePage, Error>
                do { result = .success(try await fetch(key.source, cursor)) }
                catch { result = .failure(error) }
                guard generation == request else { continue }
                switch result {
                    case .success(let page):
                        // A page with no new playlists ends this source even
                        // if the plugin still claims hasMore (empty page, or
                        // the same page repeated ignoring the offset), so
                        // the shelf's auto-paging sentinel cannot loop
                        // loadMore forever and grow rounds without bound.
                        var seenIDs = Set(rounds.enumerated().filter { $0.offset != round }
                            .flatMap { $0.element.values.flatMap { $0.map(\.id) } })
                        let newCount = page.playlists.filter { seenIDs.insert($0.id).inserted }.count
                        rounds[round][key] = page.playlists
                        states[key]?.next = newCount == 0 ? nil : page.next
                        mix()
                    case .failure(let error):
                        states[key]?.error = error.localizedDescription
                }
            }
        }.value
        guard generation == request else { return }
        revision += 1
        isSettled = true
        isLoading = false
    }

    /// Platforms take turns, so each appears near the start.
    private func mix() {
        var seen = Set<Int>()
        items = rounds.flatMap { round -> [Item] in
            let groups = keys.map { key in (round[key] ?? []).map { Item(playlist: $0, provider: key.source.provider) } }
            return (0..<(groups.map(\.count).max() ?? 0)).flatMap { index in
                groups.compactMap { $0.indices.contains(index) ? $0[index] : nil }
            }
        }.filter { seen.insert($0.id).inserted }
    }

    static func request(_ source: ExploreCategory.Source, _ cursor: ExploreCursor) async throws -> ExplorePage {
        guard let explore = source.provider.platform as? any PlatformExplore else { throw MusicProviderError.unsupported }
        return try await MusicProviderContext.scope(source.provider) { try await explore.explorePage(source.feed, cursor: cursor) }
    }
}
