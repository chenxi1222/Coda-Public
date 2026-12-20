import SwiftUI

/// Every aggregated platform's charts: one page per platform with its first
/// four charts stacked vertically, swiping sideways to switch platform. The
/// page header opens that platform's full chart list.
struct ToplistsView: View {
    @EnvironmentObject private var account: AccountStore
    @Environment(\.openDestination) private var openDestination
    @ObservedObject private var aggregate = AggregateMode.shared
    @ObservedObject private var model = HomeViewModel.aggregateToplists

    var body: some View {
        let providers = aggregate.browsingProviders.filter { $0.supports(.toplists) }
        ScenePreservingScrollView {
            VStack(alignment: .leading, spacing: HomeLayout.sectionSpacing) {
                if providers.isEmpty {
                    Text("暂无内容").foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, minHeight: 180)
                } else {
                    GeometryReader { geometry in
                        let available = geometry.size.width - 2 * Theme.Layout.contentInset
                        let peek: CGFloat = providers.count > 1 ? 20 : 0
                        let width = max(1, min(420, available - peek))
                        HorizontalPagingScrollView(itemCount: providers.count,
                                                   resetKey: providers.map(\.rawValue).joined(separator: "|"),
                                                   pageSize: 3,
                                                   horizontalInset: Theme.Layout.contentInset,
                                                   spacing: Theme.Spacing.group) { visibleCount in
                            LazyHStack(alignment: .top, spacing: Theme.Spacing.group) {
                                ForEach(providers.prefix(visibleCount)) { provider in
                                    page(provider, providers: providers)
                                        .frame(width: width, alignment: .topLeading)
                                }
                            }
                        } placeholder: {
                            EmptyView()
                        }
                    }
                    .frame(height: pageHeight)
                }
                PlayerClearanceSpacer()
            }
            .padding(.top, Theme.Layout.contentInset)
        }
        .navigationTitle("排行榜")
        .panelRefresh(key: "aggregate-toplists:\(providers.map(\.rawValue).joined(separator: "|"))") { force in
            await model.loadToplists(of: providers, force: force)
        }
    }

    /// Header row, then up to four chart rows.
    private var pageHeight: CGFloat {
        HomeLayout.headerHeight + HomeLayout.headerSpacing
            + ToplistChartRow.height * 4 + Theme.Spacing.small * 3
    }

    private func page(_ provider: MusicProvider, providers: [MusicProvider]) -> some View {
        VStack(alignment: .leading, spacing: HomeLayout.headerSpacing) {
            HStack(spacing: Theme.Spacing.small) {
                PlatformMark(provider: provider, size: 24)
                SectionHeader(title: LocalizedStringKey(provider.name)) {
                    openDestination(.providerToplists(provider))
                }
            }
            .frame(maxWidth: .infinity, minHeight: HomeLayout.headerHeight, alignment: .leading)
            content(of: provider, providers: providers)
        }
        .frame(height: pageHeight, alignment: .topLeading)
    }

    @ViewBuilder
    private func content(of provider: MusicProvider, providers: [MusicProvider]) -> some View {
        if let charts = model.toplistsByProvider[provider], !charts.isEmpty {
            VStack(alignment: .leading, spacing: Theme.Spacing.small) {
                ForEach(charts.prefix(4)) { chart in
                    ToplistChartRow(chart: chart, provider: provider) {
                        openDestination(.playlist(chart.id))
                    }
                }
            }
        } else if model.failedToplistProviders.contains(provider) {
            ErrorStateView(message: String(localized: "网络连接失败")) {
                Task { await model.loadToplists(of: providers, force: true) }
            }
        } else if model.toplistsByProvider[provider] == nil {
            ProgressView().frame(maxWidth: .infinity, minHeight: 120)
        } else {
            Text("暂无内容").foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, minHeight: 120)
        }
    }
}

/// A chart as a cover card, titled by its name and update schedule.
struct ToplistCoverCard: View {
    let toplist: ToplistItem
    var size: CGFloat = Theme.Layout.cardSize
    var cornerRadius: CGFloat = Theme.Radius.cover

    var body: some View {
        CoverCardBody(coverURL: toplist.coverImgUrl?.resizedImageURL(384), playlistID: toplist.id,
                      title: toplist.name, subtitle: toplist.updateFrequency,
                      size: size, cornerRadius: cornerRadius, reservesTitleSpace: true)
    }
}

/// All charts of one platform, opened from its shelf header on the charts page.
struct ProviderToplistsView: View {
    let provider: MusicProvider
    @ObservedObject private var aggregate = AggregateMode.shared
    @ObservedObject private var model = HomeViewModel.aggregateToplists

    var body: some View {
        let providers = aggregate.browsingProviders
        ScenePreservingScrollView {
            VStack(alignment: .leading, spacing: Theme.Spacing.component) {
                HStack(spacing: Theme.Spacing.control) {
                    PlatformMark(provider: provider, size: 32)
                    Text(provider.name).font(Theme.Typography.detailTitle).lineLimit(1)
                }
                if let charts = model.toplistsByProvider[provider], !charts.isEmpty {
                    CardGrid {
                        ForEach(charts) { toplist in
                            NavigationLink(value: Destination.playlist(toplist.id)) {
                                ToplistCoverCard(toplist: toplist)
                            }
                            .buttonStyle(.cardPress)
                        }
                    }
                } else if model.failedToplistProviders.contains(provider) {
                    ErrorStateView(message: String(localized: "网络连接失败")) {
                        Task { await model.loadToplists(of: providers, force: true) }
                    }
                } else {
                    ProgressView().frame(maxWidth: .infinity, minHeight: 120)
                }
                PlayerClearanceSpacer()
            }
            .padding(.horizontal, Theme.Layout.contentInset)
            .padding(.top, Theme.Layout.contentInset)
        }
        .navigationTitle(provider.name)
        .panelRefresh(key: "aggregate-toplists:\(providers.map(\.rawValue).joined(separator: "|"))") { force in
            await model.loadToplists(of: providers, force: force)
        }
    }
}
