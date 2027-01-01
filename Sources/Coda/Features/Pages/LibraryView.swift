import SwiftUI

// The same library page is used by phone tabs and compact windows.

struct LibraryView: View {
    @Binding var showLogin: Bool
    @Environment(\.openDestination) private var openDestination
    @EnvironmentObject private var account: AccountStore
    @ObservedObject private var aggregate = AggregateMode.shared
    @ObservedObject private var settings = SettingsManager.shared
    @State private var showSettings = false
    @State private var showLibraryVisibility = false

    var phoneLayout = PhonePageLayout()
    private var isPhone: Bool { phoneLayout.isEnabled }

    var body: some View {
        libraryPage
        .textCase(nil)
        .appTabRootNavigationTitle(String(localized: "音乐库"))
        .panelRefresh(key: "ios-library:\(account.sessionRevision):\(account.libraryRevision):\(SidebarResources.playbackRevision)") { force in
            async let saved: Void = AggregateCollections.shared.refresh(force: force)
            await refresh(force: force)
            await saved
        }
        .task(id: account.authenticatedAccountID) {
            guard account.isLoggedIn, account.userPlaylists.isEmpty, !account.isRefreshingLibrary else { return }
            await account.refreshLibrary(force: true)
        }
        .toolbar {
            if isPhone {
                ToolbarItem(placement: .primaryAction) {
                    Button {
                        showSettings = true
                    } label: {
                        Image(systemName: "gearshape.fill")
                            .font(.system(size: 19, weight: .semibold))
                            .foregroundStyle(Theme.accent)
                            .frame(width: 44, height: 44)
                            .libraryGlass(in: Circle(), interactive: true)
                    }
                    .tint(.primary)
                    .accessibilityLabel("设置")
                }
            }
        }
        .sheet(isPresented: $showSettings) {
            NavigationStack {
                SettingsView()
                    .navigationTitle("设置")
                    .navigationDestination(for: Destination.self) { destination in
                        // Settings only links to its own pages; the rest goes through openDestination below.
                        if case .settings(let page) = destination { SettingsPageView(page: page) }
                    }
                    .toolbar {
                        ToolbarItem(placement: .confirmationAction) {
                            Button("完成") {
                                showSettings = false
                            }
                        }
                    }
            }
            .modifier(SettingsDestinationRouting { destination in
                showSettings = false
                openDestination(destination)
            })
        }
        .sheet(isPresented: $showLibraryVisibility) {
            LibraryVisibilitySheet()
                .environmentObject(account)
        }
    }

    private func refresh(force: Bool) async {
        // Always refresh playlists for the active + aggregated platforms (including NetEase on iPhone);
        // never skip `refreshLibrary` just because the provider also supports profile statistics.
        await account.refreshLibrary(force: force || account.userPlaylists.isEmpty)
        if account.provider.supports(.collectionArtists)
            || (isPhone && account.provider.supports(.profileStatistics) && account.authenticatedAccountID != nil) {
            await account.refreshSublists(force: force)
        }
    }

    private var libraryPage: some View {
        let entries = LibraryAccountEntry.enabled
        let activeAvatar = LibraryAccountEntry.activeAvatarURL(in: entries, activeProvider: account.provider)
        return ProfileDetailPage(artworkBackdropURL: isPhone ? nil : activeAvatar,
                                 usesArtworkBackdrop: !isPhone) {
            // Its own stack, so the title can lift it on phone/compact; same spacing as the page's.
            VStack(alignment: .leading, spacing: Theme.Spacing.section) {
                // The section spacing, then the account header's top padding.
                AppTabRootTitleHeader(pageGapBelow: Theme.Spacing.section + Theme.Spacing.component)
                accountHeader
                    .padding(.horizontal, phoneLayout.contentInset)
                    .padding(.top, Theme.Spacing.component)
                if isPhone {
                    if !aggregate.providers.isEmpty {
                        AggregateLibrarySections(phoneRedesign: true)
                    }
                    localSections
                } else {
                    localSections
                    if !aggregate.providers.isEmpty { AggregateLibrarySections() }
                }
                PlayerClearanceSpacer()
            }
            .appTabRootTitleLift()
        }
    }

    @ViewBuilder
    private var localSections: some View {
        LocalAudioLibrarySection()
        LocalPlaylistsLibrarySection()
            .padding(.horizontal, phoneLayout.contentInset)
        LocalFavoritesLibrarySection()
            .padding(.horizontal, phoneLayout.contentInset)
    }

    private var accountHeader: some View {
        LibraryAccountHeader(
            entries: LibraryAccountEntry.enabled,
            hasCollections: !aggregate.providers.isEmpty,
            onLogin: { showLogin = true },
            onRecents: { openPhoneShortcut(.recents, requiresLogin: false) },
            onDownloads: { openPhoneShortcut(.downloaded, requiresLogin: false) },
            onCollections: { openPhoneShortcut(.collections, requiresLogin: false) },
            extras: profileExtras,
            activeProvider: account.provider,
            onSelectProvider: LibraryAccountEntry.switchPrimaryProvider,
            onLiked: { openPhoneShortcut(.likedSongs, requiresLogin: false) },
            hasLiked: !aggregate.providers.isEmpty,
            menuExtras: profileMenuExtras,
            phoneRedesign: isPhone
        )
    }

    private var profileMenuExtras: [LibraryShortcut] {
        var extras: [LibraryShortcut] = []
        if aggregate.providers.contains(where: { $0.supports(.playRanking) }) {
            extras.append(LibraryShortcut(title: String(localized: "排行"), icon: "chart.bar") {
                openPhoneShortcut(.playRanking)
            })
        }
        // #53: manage Library section / playlist / podcast visibility.
        extras.append(LibraryShortcut(title: String(localized: "管理歌单与分区显示"), icon: "eye") {
            showLibraryVisibility = true
        })
        return extras
    }

    private func openPhoneShortcut(_ destination: Destination, requiresLogin: Bool = true) {
        if requiresLogin && !account.hasAuthCookie {
            showLogin = true
        } else {
            openDestination(destination)
        }
    }

    private var profileExtras: [LibraryShortcut] {
        var extras: [LibraryShortcut] = [
            LibraryShortcut(title: String(localized: "云盘"), icon: "icloud", isDisabled: !aggregate.hasCloud) {
                openPhoneShortcut(.cloud)
            },
            LibraryShortcut(title: String(localized: "报告"), icon: "chart.pie") {
                openPhoneShortcut(.listeningReport, requiresLogin: false)
            }
        ]
        if settings.enhancedFeaturesEnabled && settings.socialDiscoveryEnabled {
            extras.append(LibraryShortcut(title: String(localized: "动态与关注"), icon: "sparkles.rectangle.stack") {
                openPhoneShortcut(.socialFeed, requiresLogin: false)
            })
        }
        return extras
    }
}

/// Hands the settings sheet a navigation action that stays equal across body
/// passes. The router is held here, not as `LibraryView`'s own `@State`:
/// `LibraryView` is a tab root rebuilt on every window body pass, and a fresh
/// reference-typed initial value made each copy differ from the last. The
/// iOS 26 TabView then reconfigured itself on every pass, swapping in a new,
/// still empty mini player accessory, so opening the player found no zoom
/// source and grew it out of the middle of the screen.
private struct SettingsDestinationRouting: ViewModifier {
    let handler: (Destination) -> Void
    @State private var router = DestinationRouter()

    func body(content: Content) -> some View {
        content.environment(\.openDestination, router.action(handler))
    }
}
