import SwiftUI

/// A second-level settings page. Pushed as `Destination.settings(_:)` on every
/// platform: the main column's stack on Mac and iPad, the sheet's own on iPhone.
enum SettingsPage: Hashable {
    /// Theme and device behavior on iOS; theme and desktop lyrics on Mac.
    case general
    /// Enhanced-feature sub-pages reached from the general page.
    case chorus
    case roaming
    case libraryPlaylists
    case audioStudio
    case playerActionBar
    case bluetoothDriving
    #if os(iOS)
    case experimentalFeatures
    #endif
    #if os(macOS)
    case shortcuts
    #endif
    case qualityCache
    case audioSourcePreferences
    case lyricsSourcePreferences
    case autoMix
    case customSources
    case plugins
    case storage
    case sync
    case runLog
    case about
    case licenses
}

/// The settings root: account management in place, everything else one level down.
///
/// iPad black-screen guard (upstream v1.7.4 hotfix 588d39e): never nest a
/// `NavigationStack` inside this view. On wide iPad layouts it already lives
/// in the main column's outer `NavigationStack` (and on iPhone in the sheet's
/// own stack); a nested stack blanks the screen and desyncs the outer path.
/// Sub-pages are pushed as `Destination.settings(_:)` values on that outer
/// stack via `SettingsPageLink`, exactly like the upstream fix.
struct SettingsView: View {
    @StateObject private var accountsPresentation = MusicAccountsPresentation()
    #if os(iOS)
    /// Edit mode for the Form, read by the account cards.
    @State private var editMode: EditMode = .inactive
    #endif

    var body: some View {
        // The login sheet hangs off this plain container, not the Form: a sheet on
        // the Form is rebuilt when iOS snapshots the app on the way to the
        // background, which reset a QR login the user was scanning elsewhere.
        VStack(spacing: 0) {
            settingsForm
                .accessibilityIdentifier("settingsForm")
        }
        .modifier(MusicAccountsPresenter(presentation: accountsPresentation))
    }

    private var settingsForm: some View {
        SettingsPageForm {
            MusicAccountsSection(presentation: accountsPresentation)

            Section {
                #if os(macOS)
                SettingsPageLink(page: .general, title: "外观", systemImage: "paintbrush")
                SettingsPageLink(page: .shortcuts, title: "快捷键", systemImage: "keyboard")
                #else
                SettingsPageLink(page: .general, title: "通用", systemImage: "gearshape")
                #endif
                QualityCacheSettingsLink()
                AutoMixSettingsLink()
            }

            Section {
                SettingsPageLink(page: .customSources, title: "自定义源管理", systemImage: "waveform.badge.plus")
                PluginsSettingsLink()
            }

            Section {
                SettingsPageLink(page: .storage, title: "存储空间", systemImage: "internaldrive")
                SyncSettingsLink()
            }

            Section {
                SettingsPageLink(page: .runLog, title: "运行日志", systemImage: "list.bullet.rectangle")
                SettingsPageLink(page: .about, title: "关于", systemImage: "info.circle")
            }
        }
        #if os(iOS)
        .environment(\.editMode, $editMode)
        #endif
        // Leaving settings ends any reordering.
        .onDisappear { SettingsReordering.shared.target = nil }
    }
}

/// The page behind `Destination.settings(_:)`.
struct SettingsPageView: View {
    let page: SettingsPage

    var body: some View {
        switch page {
        case .general: GeneralSettingsPage()
        case .chorus: ChorusSettingsPage()
        case .roaming: RoamingSettingsPage()
        case .libraryPlaylists: LibraryPlaylistsSettingsPage()
        case .audioStudio: AudioStudioSettingsPage()
        case .playerActionBar: PlayerActionBarSettingsPage()
        case .bluetoothDriving: BluetoothDrivingSettingsPage()
        #if os(iOS)
        case .experimentalFeatures: ExperimentalFeaturesSettingsPage()
        #endif
        #if os(macOS)
        case .shortcuts: ShortcutSettingsView()
        #endif
        case .qualityCache: QualityCacheSettingsPage()
        case .audioSourcePreferences: AudioSourcePreferencesPage()
        case .lyricsSourcePreferences: LyricsSourcePreferencesPage()
        case .autoMix: AutoMixSettingsPage()
        case .customSources: CustomSourcesSettingsPage()
        case .plugins: PluginsView()
        case .storage: StorageSettingsPage()
        case .sync: SyncSettingsPage()
        case .runLog: RunLogView()
        case .about: AboutSettingsPage()
        case .licenses: OpenSourceLicensesView()
        }
    }
}

// MARK: - Root rows

/// A root row that opens a settings page, with an optional state on the trailing side.
struct SettingsPageLink<Status: View>: View {
    let page: SettingsPage
    let title: LocalizedStringKey
    var systemImage: String? = nil
    @ViewBuilder var status: Status

    var body: some View {
        NavigationLink(value: Destination.settings(page)) {
            HStack {
                if let systemImage {
                    Label(title, systemImage: systemImage)
                } else {
                    Text(title)
                }
                Spacer()
                status.foregroundStyle(.secondary)
            }
        }
        .pageFormNavigationRow()
    }
}

extension SettingsPageLink where Status == EmptyView {
    init(page: SettingsPage, title: LocalizedStringKey, systemImage: String) {
        self.init(page: page, title: title, systemImage: systemImage) { EmptyView() }
    }
}

private struct QualityCacheSettingsLink: View {
    @EnvironmentObject private var settings: SettingsManager

    var body: some View {
        SettingsPageLink(page: .qualityCache, title: "音质与缓存", systemImage: "hifispeaker") {
            Text(settings.activePlaybackQuality.title)
        }
    }
}

private struct AutoMixSettingsLink: View {
    @EnvironmentObject private var settings: SettingsManager

    var body: some View {
        SettingsPageLink(page: .autoMix, title: "歌曲过渡", systemImage: "point.topleft.down.to.point.bottomright.curvepath") {
            Text(settings.automixEnabled ? "AutoMix" : "无缝播放")
        }
    }
}

/// Flags a sync problem, or plugins waiting for approval, that only the page itself can resolve.
private struct SyncSettingsLink: View {
    @ObservedObject private var sync = SyncService.shared
    @ObservedObject private var plugins = PluginManager.shared

    var body: some View {
        SettingsPageLink(page: .sync, title: "本地同步", systemImage: "externaldrive.badge.timemachine") {
            if sync.errorMessage != nil || (sync.connected && !plugins.pluginsAwaitingApproval.isEmpty) {
                Image(systemName: "exclamationmark.circle.fill")
                    .foregroundStyle(.orange)
                    .accessibilityLabel("需要处理")
            }
            Text(sync.enabled ? "已开启" : "已关闭")
        }
    }
}

// MARK: - Pages

/// The grouped form shared by the settings root and its pages.
struct SettingsPageForm<Content: View>: View {
    @ViewBuilder var content: Content

    var body: some View {
        Form {
            Group { content }
                .pageFormRows()
        }
        .pageFormStyle()
        .nativeTabBarScrolling()
    }
}

/// Names a page above its first section on Mac, where the window hides the
/// navigation title; iOS already shows it in the navigation bar.
struct SettingsPageHeader: View {
    let title: LocalizedStringKey

    init(_ title: LocalizedStringKey) { self.title = title }

    var body: some View {
        #if os(macOS)
        Text(title)
        #endif
    }
}

extension View {
    func settingsPageTitle(_ title: LocalizedStringKey) -> some View {
        navigationTitle(title)
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
    }
}

#if os(iOS)
private enum AutoPlayModeOption: Int, CaseIterable, Identifiable {
    case off = 0
    case firstLaunch = 1
    case everyOpen = 2

    var id: Int { rawValue }

    var title: String {
        switch self {
        case .off: return "关闭"
        case .firstLaunch: return "首次进入自动播放"
        case .everyOpen: return "每次打开自动播放"
        }
    }

    var summary: String {
        switch self {
        case .off: return "打开应用后等待手动播放。"
        case .firstLaunch: return "仅杀掉重开那一次自动继续播放，切后台回来不触发。"
        case .everyOpen: return "杀掉重开或从后台回到前台时都会自动继续播放（通话或麦克风占用时跳过）。"
        }
    }
}

private struct AutoPlayModePickerRow: View {
    @ObservedObject var settings: SettingsManager
    @AppStorage(HostFeature.resumeOnReturn.key) private var resumeOnReturn = false

    private var selection: Binding<AutoPlayModeOption> {
        Binding {
            if !settings.autoPlayOnLaunchEnabled { return .off }
            return resumeOnReturn ? .everyOpen : .firstLaunch
        } set: { mode in
            switch mode {
            case .off:
                settings.autoPlayOnLaunchEnabled = false
                resumeOnReturn = false
            case .firstLaunch:
                settings.autoPlayOnLaunchEnabled = true
                resumeOnReturn = false
            case .everyOpen:
                settings.autoPlayOnLaunchEnabled = true
                resumeOnReturn = true
            }
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Picker("自动播放", selection: selection) {
                ForEach(AutoPlayModeOption.allCases) { option in
                    Text(option.title).tag(option)
                }
            }
            Text(selection.wrappedValue.summary)
                .font(Theme.Typography.caption)
                .foregroundStyle(.secondary)
        }
    }
}
#endif

private struct GeneralSettingsPage: View {
    @EnvironmentObject private var settings: SettingsManager
    @State private var showLibraryVisibility = false

    var body: some View {
        content
            .sheet(isPresented: $showLibraryVisibility) {
                LibraryVisibilitySheet()
                    .environmentObject(AccountStore.shared)
            }
    }

    private var libraryVisibilityEntry: some View {
        Button {
            showLibraryVisibility = true
        } label: {
            HStack {
                Label("管理歌单与分区显示", systemImage: "eye")
                Spacer()
                let count = settings.hiddenLibraryPlaylistIDs.count + settings.hiddenLibraryPodcastIDs.count
                if count > 0 {
                    Text("已隐藏 \(count) 项")
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.secondary)
                }
                Image(systemName: "chevron.right")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.tertiary)
            }
        }
    }

    /// Entry rows for the ported enhanced features; each opens its own
    /// sub-page under 通用 instead of expanding inline.
    private var enhancedFeatureLinks: some View {
        Section {
            SettingsPageLink(page: .chorus, title: "高潮速听连播") {
                Text(settings.chorusPreviewModeEnabled ? "已开启" : "已关闭")
            }
            SettingsPageLink(page: .roaming, title: "跨平台聚合漫游") {
                Text(settings.aggregateRoamingEnabled ? "已开启" : "已关闭")
            }
            SettingsPageLink(page: .libraryPlaylists, title: "歌单、曲库与首页") {
                Text(settings.mergedCollectionEnabled ? "聚合收藏已开启" : "已关闭")
            }
            AudioStudioSettingsLink()
            SettingsPageLink(page: .playerActionBar, title: "播放页功能栏自定义") {
                Text("已选 \(settings.playerActionBarItems.count) 项")
            }
            SettingsPageLink(page: .bluetoothDriving, title: "蓝牙分级、驾驶模式与 CarPlay") {
                Text(settings.bluetoothDrivingTriggerMode.shortTitle)
            }
            Toggle(isOn: $settings.localAudioLibraryEnabled) {
                VStack(alignment: .leading, spacing: Theme.Spacing.tight) {
                    Text("显示本地音乐（扫描本机音频文件）")
                    Text("开启后在曲库页扫描 MP3/FLAC/M4A/WAV 与 .lrc 歌词；默认关闭")
                        .font(Theme.Typography.caption)
                        .foregroundStyle(.secondary)
                }
            }
            Toggle(isOn: $settings.autoResumeOnHeadphonesReconnect) {
                VStack(alignment: .leading, spacing: Theme.Spacing.tight) {
                    Text("戴上耳机自动恢复播放")
                    Text("摘下或断开耳机自动暂停，15 分钟内戴回自动续播")
                        .font(Theme.Typography.caption)
                        .foregroundStyle(.secondary)
                }
            }
            #if os(iOS)
            Toggle(isOn: $settings.autoSkipUnplayableInBackground) {
                VStack(alignment: .leading, spacing: Theme.Spacing.tight) {
                    Text("后台自动跳过无法播放的歌曲")
                    Text("锁屏或切到后台时遇到无法播放的歌曲自动切下一首（连续多首失败才暂停）；关闭后后台遇到无法播放即暂停")
                        .font(Theme.Typography.caption)
                        .foregroundStyle(.secondary)
                }
            }
            Toggle(isOn: $settings.backgroundTransitionKeepAlive) {
                VStack(alignment: .leading, spacing: Theme.Spacing.tight) {
                    Text("切歌过渡后台保活")
                    Text("锁屏切歌、卡顿换源与远程命令期间用后台任务加静音桥保活，避免下一首还没开始就被系统挂起")
                        .font(Theme.Typography.caption)
                        .foregroundStyle(.secondary)
                }
            }
            #endif
            #if os(iOS)
            AutoPlayModePickerRow(settings: settings)
            #else
            Toggle(isOn: $settings.autoPlayOnLaunchEnabled) {
                VStack(alignment: .leading, spacing: Theme.Spacing.tight) {
                    Text("打开应用自动继续播放")
                    Text("默认关闭；开启后每次打开 App 会自动从上次听到的歌曲与进度无缝继续播放（通话或麦克风占用时自动避让）")
                        .font(Theme.Typography.caption)
                        .foregroundStyle(.secondary)
                }
            }
            #endif
        } header: {
            Text("增强功能")
        }
    }

    @ViewBuilder
    private var content: some View {
        #if os(macOS)
        SettingsPageForm {
            Section("外观") {
                themePicker
            }
            Section {
                Toggle("桌面歌词", isOn: $settings.showDesktopLyrics)
                if settings.showDesktopLyrics {
                    Toggle("桌面歌词水平居中", isOn: $settings.desktopLyricsCentered)
                }
            } footer: {
                Text("在屏幕上悬浮显示当前歌词，可拖动调整位置")
            }
            InterfaceSwitchesSection()
            Section {
                libraryVisibilityEntry
            }
            Section {
                Toggle("点喜欢默认收藏到歌曲所属平台", isOn: $settings.directLikeToTrackPlatform)
                Toggle("点喜欢同步收藏到所有已登录平台", isOn: $settings.syncLikeToAllSignedInPlatforms)
            } footer: {
                Text("默认关闭；开启后每次点击红心会在后台自动尝试同步收藏到其他已登录的音乐平台（未登录平台静默跳过）")
            }
            if settings.enhancedFeaturesEnabled {
                enhancedFeatureLinks
            }
            PureVanillaSettingsSection()
        }
        .settingsPageTitle("外观")
        #else
        SettingsPageForm {
            Section { themePicker }
            Section {
                toggle("播放页常亮", detail: "停留在播放页时屏幕不会自动锁定", isOn: $settings.keepNowPlayingAwake)
                toggle("锁屏歌词", detail: "在锁屏、控制中心与车载歌名位置实时显示当前歌词", isOn: $settings.showLockScreenLyrics)
                toggle("允许与其他应用同时播放", detail: "锁屏、控制中心与车载将不显示播放的歌曲", isOn: $settings.mixWithOtherApps)
                if UIDevice.current.userInterfaceIdiom == .phone {
                    toggle("摇一摇切换横竖屏", detail: "开启系统竖排方向锁定时也可切换", isOn: $settings.shakeToRotate)
                }
                toggle("点喜欢默认收藏到歌曲所属平台", detail: "点击红心直接收藏到该歌曲所属平台，长按可选择任意歌单；关闭后点击红心改为选择歌单", isOn: $settings.directLikeToTrackPlatform)
                toggle("点喜欢同步收藏到所有已登录平台", detail: "默认关闭；开启后每次点击红心会在后台自动尝试同步收藏到其他已登录的音乐平台（未登录平台静默跳过）", isOn: $settings.syncLikeToAllSignedInPlatforms)
            }
            InterfaceSwitchesSection()
            Section {
                libraryVisibilityEntry
                if !settings.hiddenLibraryPlaylistIDs.isEmpty || !settings.hiddenLibraryPodcastIDs.isEmpty {
                    let count = settings.hiddenLibraryPlaylistIDs.count + settings.hiddenLibraryPodcastIDs.count
                    Button {
                        settings.restoreAllHiddenLibraryItems()
                        ToastCenter.shared.show("已恢复全部 \(count) 项被隐藏的音乐库歌单与播客")
                    } label: {
                        HStack {
                            Label("恢复被隐藏的音乐库歌单与播客", systemImage: "arrow.uturn.backward")
                            Spacer()
                            Text("\(count) 项")
                                .font(.caption.monospacedDigit())
                                .foregroundStyle(.secondary)
                        }
                    }
                }
            }
            if settings.enhancedFeaturesEnabled {
                coverTransitionSection
                enhancedFeatureLinks
            }
            if UIDevice.current.userInterfaceIdiom != .phone {
                PureVanillaSettingsSection()
            }
            Section {
                let diagnostics = SiriCapabilityDiagnostics.shared
                HStack {
                    Text("控制中心媒体建议")
                    Spacer()
                    HStack(spacing: 6) {
                        Circle()
                            .fill(diagnostics.status == .ready ? Color.green : Color.orange)
                            .frame(width: 8, height: 8)
                        Text(diagnostics.statusLabel)
                            .foregroundStyle(.secondary)
                    }
                }
            } footer: {
                Text(SiriCapabilityDiagnostics.shared.detailMessage)
            }
            if UIDevice.current.userInterfaceIdiom == .phone {
                Section {
                    SettingsPageLink(page: .experimentalFeatures, title: "实验性功能") {
                        Text(settings.motionCoverEnabled ? "已开启" : "已关闭")
                    }
                }
            }
        }
        .settingsPageTitle("通用")
        #endif
    }

    private var themePicker: some View {
        Picker("主题", selection: $settings.appearance) {
            ForEach(AppAppearance.allCases) { appearance in
                Text(appearance.displayName).tag(appearance)
            }
        }
    }

    #if os(iOS)
    /// 切歌封面水波纹过渡：默认开启，只留一个开关（关 = 普通过渡）。
    /// No sheet is presented from this section.
    private var coverTransitionSection: some View {
        Section {
            toggle("切歌封面水波纹过渡",
                   detail: "切歌时新封面随水波纹一圈圈涟漪切入（省电模式自动跳过）；关闭后使用普通过渡",
                   isOn: Binding(
                       get: { settings.coverTransitionStyle != .normal },
                       set: { settings.coverTransitionStyle = $0 ? .ripple : .normal }
                   ))
        } header: {
            Text("播放页视觉与切歌过渡")
        }
    }

    private func toggle(_ title: LocalizedStringKey, detail: LocalizedStringKey, isOn: Binding<Bool>) -> some View {
        DetailedToggleRow(title, detail: detail, isOn: isOn)
    }
    #endif
}

/// Pure Vanilla Mode switch. Turning it off hides every enhanced
/// surface; recovery is the 3-tap version easter egg in 关于 (the
/// toggle there appears once unlocked). Lives in the 实验性功能
/// sub-page on iPhone; Mac and iPad keep it on the general page
/// (no experimental entry there).
private struct PureVanillaSettingsSection: View {
    @EnvironmentObject private var settings: SettingsManager

    @ViewBuilder
    var body: some View {
        if settings.enhancedFeaturesEnabled || settings.enhancedEasterEggUnlocked {
            Section {
                Toggle(isOn: Binding(
                    get: { !settings.enhancedFeaturesEnabled },
                    set: { pure in
                        if pure {
                            settings.enterPureVanillaMode()
                        } else {
                            settings.enableEnhancedFeaturesFromEasterEgg()
                        }
                    }
                )) {
                    VStack(alignment: .leading, spacing: Theme.Spacing.tight) {
                        Text("纯净原版模式")
                        Text(settings.enhancedFeaturesEnabled
                             ? "一键隐藏全部增强功能（专业音效、高潮速听、聚合漫游等）并停用音效 DSP，回到原版极致省电；恢复方法：在「关于」页连点 3 次版本号"
                             : "当前为纯净原版模式，增强功能已全部隐藏；在「关于」页连点 3 次版本号即可恢复")
                            .font(Theme.Typography.caption)
                            .foregroundStyle(.secondary)
                    }
                }
            } header: {
                Text("纯净原版")
            }
        }
    }
}

/// Sheet presenter for the general settings page, attached outside the `Form`.
/// A `.sheet` hung off a Form `Section` is dropped/flashes closed when iOS
/// rebuilds the section, so roaming/audio/quick-hub sheets all present from
/// this single stable ancestor instead (same pattern as the enhanced build).
@MainActor
private final class GeneralSettingsPresentation: ObservableObject {
    enum Sheet: String, Identifiable {
        case roamingConfig
        case audioStudio
        case stemModels
        case karaokeRecordings
        case quickHub

        var id: String { rawValue }
    }

    @Published var activeSheet: Sheet?
}

private struct GeneralSettingsPresenter: ViewModifier {
    @ObservedObject var presentation: GeneralSettingsPresentation
    @EnvironmentObject private var player: PlayerService

    func body(content: Content) -> some View {
        content
            .sheet(item: $presentation.activeSheet) { sheet in
                switch sheet {
                case .roamingConfig:
                    AggregateRoamingConfigSheet().environmentObject(player)
                case .audioStudio:
                    AudioStudioSheet().environmentObject(player)
                case .stemModels:
                    NavigationStack {
                        StemModelsManagementPage()
                            .toolbar {
                                ToolbarItem(placement: .confirmationAction) {
                                    Button("完成") { presentation.activeSheet = nil }
                                }
                            }
                    }
                    #if os(macOS)
                    .frame(minWidth: 520, minHeight: 460)
                    #endif
                case .karaokeRecordings:
                    NavigationStack {
                        KaraokeRecordingsListView()
                            .environmentObject(player)
                            .toolbar {
                                ToolbarItem(placement: .confirmationAction) {
                                    Button("完成") { presentation.activeSheet = nil }
                                }
                            }
                    }
                    #if os(macOS)
                    .frame(minWidth: 520, minHeight: 460)
                    #endif
                case .quickHub:
                    StudioQuickHubSheet().environmentObject(player)
                }
            }
    }
}

/// 高潮定位与速听连播设置（移植自增强版，文案与默认值一致）。
private struct ChorusSettingsSection: View {
    @EnvironmentObject private var settings: SettingsManager

    var body: some View {
        let scopeBinding = Binding<ChorusPreviewScope>(
            get: { ChorusPreviewScope(rawValue: settings.chorusPreviewScopeRaw) ?? .all },
            set: { settings.chorusPreviewScopeRaw = $0.rawValue }
        )
        let durationDoubleBinding = Binding<Double>(
            get: { Double(settings.chorusPreviewDurationSeconds) },
            set: { settings.chorusPreviewDurationSeconds = Int($0.rounded()) }
        )

        return Section {
            Toggle(isOn: $settings.chorusPreviewModeEnabled) {
                VStack(alignment: .leading, spacing: 3) {
                    Text("开启高潮速听连播模式")
                    Text("切歌或听推荐时直接跳到歌曲高潮段落，播满设定时长后自动切到下一首歌的高潮继续播放")
                        .font(Theme.Typography.caption)
                        .foregroundStyle(.secondary)
                }
            }
            .tint(Theme.accent)

            Picker("生效范围", selection: scopeBinding) {
                ForEach(ChorusPreviewScope.allCases) { scope in
                    Text(scope.title).tag(scope)
                }
            }

            VStack(alignment: .leading, spacing: 10) {
                HStack {
                    Text("自定义高潮播放时长")
                    Spacer()
                    Text("\(settings.chorusPreviewDurationSeconds) 秒")
                        .font(.subheadline.weight(.semibold).monospacedDigit())
                        .foregroundStyle(Theme.accent)
                }

                HStack(spacing: 8) {
                    ForEach(SettingsManager.chorusPreviewDurationPresets, id: \.self) { sec in
                        let selected = settings.chorusPreviewDurationSeconds == sec
                        Button {
                            settings.chorusPreviewDurationSeconds = sec
                        } label: {
                            Text(sec == 60 ? "1 分钟" : "\(sec) 秒")
                                .font(.caption.weight(.semibold).monospacedDigit())
                                .foregroundStyle(selected ? .white : .primary)
                                .frame(maxWidth: .infinity)
                                .padding(.vertical, 7)
                                .background(
                                    selected ? Theme.accent : Color.primary.opacity(0.08),
                                    in: RoundedRectangle(cornerRadius: 9, style: .continuous)
                                )
                        }
                        .buttonStyle(.plain)
                    }
                }

                HStack(spacing: 12) {
                    Text("10s")
                        .font(.caption2.monospacedDigit())
                        .foregroundStyle(.secondary)
                    Slider(value: durationDoubleBinding, in: 10...180, step: 5)
                        .tint(Theme.accent)
                    Text("180s")
                        .font(.caption2.monospacedDigit())
                        .foregroundStyle(.secondary)
                }

                Stepper(
                    "微调时长（每次 ±5 秒）",
                    value: $settings.chorusPreviewDurationSeconds,
                    in: SettingsManager.chorusPreviewDurationRange,
                    step: 5
                )
                .font(Theme.Typography.caption)
            }
            .padding(.vertical, 2)

            Picker("高潮区间进度条样式", selection: $settings.chorusHighlightStyle) {
                ForEach(ChorusHighlightStyle.allCases) { style in
                    Text(style.title).tag(style)
                }
            }

            VStack(alignment: .leading, spacing: 6) {
                Label("播放页「🔥 火苗」快捷手势说明", systemImage: "hand.tap.fill")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(Theme.accent)
                VStack(alignment: .leading, spacing: 4) {
                    Text("• 轻点 🔥 火苗：一键直达当前歌曲高潮段落")
                    Text("• 手机长按 / 电脑右键 🔥 火苗：直接弹出快捷列表，可一键开关「高潮速听连播」、切换「本首听完整版」，或快速切换 15 秒 / 30 秒 / 45 秒 / 1 分钟 / 90 秒连播时长")
                }
                .font(Theme.Typography.caption)
                .foregroundStyle(.secondary)
            }
            .padding(.vertical, 4)
        } header: {
            Label("音乐高潮速听连播", systemImage: "flame.fill")
        } footer: {
            Text("\(scopeBinding.wrappedValue.subtitle)。速听中途如果听中某首歌，把进度条拖离高潮段或长按/右键 🔥 火苗点「本首听完整版」即可安心听完这首，切下一首自动恢复高潮速听。")
        }
    }
}

/// 跨平台聚合漫游 2.0 设置（移植自增强版，文案与默认值一致）。
private struct AggregateRoamingSettingsSection: View {
    @EnvironmentObject private var settings: SettingsManager
    @ObservedObject private var roaming = AggregateRoamingService.shared
    @ObservedObject var presentation: GeneralSettingsPresentation

    var body: some View {
        Section {
            Toggle(isOn: $settings.aggregateRoamingEnabled) {
                VStack(alignment: .leading, spacing: 3) {
                    Text("启用跨平台聚合漫游电台")
                    Text("把已启用平台的私人 FM、日推与猜你喜欢自动去重混合，在首页一键开启跨平台无限随机漫游")
                        .font(Theme.Typography.caption)
                        .foregroundStyle(.secondary)
                }
            }
            .tint(Theme.accent)

            if settings.aggregateRoamingEnabled {
                Button {
                    presentation.activeSheet = .roamingConfig
                } label: {
                    HStack {
                        Label("配置漫游平台与模式", systemImage: "dot.radiowaves.left.and.right")
                            .foregroundStyle(.primary)
                        Spacer()
                        Text(roaming.activeSourcesSummary)
                            .font(Theme.Typography.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                        Image(systemName: "chevron.right")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.tertiary)
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
        } header: {
            Text("跨平台聚合漫游")
        }
    }
}

/// 专业音效、AI 分轨与 K 歌设置（移植自增强版）。
private struct AudioStudioSettingsSection: View {
    @ObservedObject private var studio = AudioStudioManager.shared
    @ObservedObject private var stemModels = StemModelManager.shared
    @ObservedObject private var recordings = KaraokeRecordingStore.shared
    @ObservedObject var presentation: GeneralSettingsPresentation

    var body: some View {
        Section {
            Toggle(isOn: $studio.fxEnabled) {
                VStack(alignment: .leading, spacing: 3) {
                    Text("专业音效引擎")
                    Text(studio.fxEnabled ? "实时本地 DSP 处理中 · 零网络依赖" : "当前直通原声播放 · 零额外 CPU / 耗电")
                        .font(Theme.Typography.caption)
                        .foregroundStyle(.secondary)
                }
            }
            .tint(Theme.accent)

            Button {
                presentation.activeSheet = .audioStudio
            } label: {
                HStack {
                    Label("音效均衡器与专业调节", systemImage: "slider.horizontal.3")
                        .foregroundStyle(.primary)
                    Spacer()
                    Text(studio.fxEnabled ? "已开启" : "原声直通")
                        .font(Theme.Typography.caption)
                        .foregroundStyle(studio.fxEnabled ? Theme.accent : .secondary)
                    Image(systemName: "chevron.right")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.tertiary)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            Button {
                presentation.activeSheet = .quickHub
            } label: {
                HStack {
                    Label("快捷插件面板", systemImage: "puzzlepiece.extension.fill")
                        .foregroundStyle(.primary)
                    Spacer()
                    Text(studio.tuning.pitchSummary)
                        .font(Theme.Typography.caption)
                        .foregroundStyle(.secondary)
                    Image(systemName: "chevron.right")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.tertiary)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            Button {
                presentation.activeSheet = .stemModels
            } label: {
                HStack {
                    Label("本地 AI 分轨模型（可选）", systemImage: "cpu")
                        .foregroundStyle(.primary)
                    Spacer()
                    Text(stemModels.activeInstalledModel != nil ? "已就绪" : "未下载")
                        .font(Theme.Typography.caption)
                        .foregroundStyle(stemModels.activeInstalledModel != nil ? .green : .secondary)
                    Image(systemName: "chevron.right")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.tertiary)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            Button {
                presentation.activeSheet = .karaokeRecordings
            } label: {
                HStack {
                    Label("K 歌录音作品管理", systemImage: "mic.fill")
                        .foregroundStyle(.primary)
                    Spacer()
                    Text("\(recordings.recordings.count) 首")
                        .font(Theme.Typography.caption)
                        .foregroundStyle(.secondary)
                    Image(systemName: "chevron.right")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.tertiary)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
        } header: {
            Label("专业音效、AI 分轨与 K 歌", systemImage: "slider.vertical.3")
        } footer: {
            Text("38 套音效预设与 10 段均衡器、空间声场、环境混响、设备声学优化，以及升降调、变速与 A-B 段落循环，均在「音效均衡器与专业调节」中设置。")
        }
    }
}

private struct AudioStudioSettingsLink: View {
    @ObservedObject private var studio = AudioStudioManager.shared
    @ObservedObject private var stemModels = StemModelManager.shared
    @EnvironmentObject private var settings: SettingsManager

    var body: some View {
        SettingsPageLink(page: .audioStudio, title: "专业音效、AI 分轨与 K 歌") {
            Text(settings.lowPowerMode ? "省电暂挂" : (studio.fxEnabled ? "已开启" : (stemModels.aiStemsEnabled ? "AI 分轨就绪" : "原声直通")))
        }
    }
}

/// 智能蓝牙分级 + 驾驶模式 + CarPlay 实时歌词设置（移植自增强版
/// `PlaybackConvenienceSettingsSection` 的蓝牙/车载部分；音量、听歌统计、
/// 锁屏等其余部分已在其它设置页，不在此重复）。
private struct BluetoothDrivingSettingsPage: View {
    var body: some View {
        SettingsPageForm {
            BluetoothDrivingSettingsSection()
        }
        .settingsPageTitle("蓝牙分级、驾驶模式与 CarPlay")
    }
}

private struct BluetoothDrivingSettingsSection: View {
    @EnvironmentObject private var settings: SettingsManager
    @EnvironmentObject private var player: PlayerService
    @ObservedObject private var bluetooth = BluetoothAudioMonitor.shared

    var body: some View {
        Section {
            HStack {
                Label("当前音频输出", systemImage: bluetooth.isRouteBluetoothOrCar ? bluetooth.activeDeviceKind.systemImage : "speaker.wave.2.fill")
                Spacer()
                Text(bluetooth.isRouteBluetoothOrCar
                     ? "\(bluetooth.activeDeviceKind.shortBadge) · \(bluetooth.outputDeviceName)"
                     : (bluetooth.outputDeviceName.isEmpty ? "本机扬声器" : bluetooth.outputDeviceName))
                    .font(Theme.Typography.caption)
                    .foregroundStyle(bluetooth.isRouteBluetoothOrCar ? .green : .secondary)
            }

            Picker("车载驾驶模式触发策略", selection: $settings.bluetoothDrivingTriggerMode) {
                ForEach(BluetoothDrivingTriggerMode.allCases) { mode in
                    Text(mode.displayName).tag(mode)
                }
            }

            if !settings.knownBluetoothDevices.isEmpty {
                VStack(alignment: .leading, spacing: 8) {
                    Text("已识别蓝牙设备分类（区分车载与耳机）")
                        .font(Theme.Typography.caption.weight(.semibold))
                        .foregroundStyle(.secondary)
                    ForEach(settings.knownBluetoothDevices, id: \.self) { device in
                        let currentKind = settings.classification(forBluetoothDevice: device, isCarAudioPort: false)
                        HStack(spacing: 8) {
                            Image(systemName: currentKind.systemImage)
                                .foregroundStyle(currentKind == .car ? .green : .secondary)
                            Text(device)
                                .font(.subheadline)
                                .lineLimit(1)
                            Spacer()
                            Picker("", selection: Binding(
                                get: { currentKind },
                                set: { settings.setBluetoothDeviceKind($0, for: device) }
                            )) {
                                Text("🚗 车载").tag(BluetoothDeviceKind.car)
                                Text("🎧 耳机").tag(BluetoothDeviceKind.headphones)
                            }
                            .pickerStyle(.segmented)
                            .frame(width: 146)
                        }
                        .contextMenu {
                            Button(role: .destructive) {
                                settings.removeKnownBluetoothDevice(device)
                            } label: {
                                Label("移除该设备记录", systemImage: "trash")
                            }
                        }
                    }
                }
                .padding(.vertical, 2)
            } else {
                Text("连上你的车机或耳机蓝牙后，设备会自动出现在这里，你可以手动指定它是「🚗 车载」还是「🎧 耳机」。")
                    .font(Theme.Typography.caption)
                    .foregroundStyle(.secondary)
            }

            Toggle(isOn: $settings.drivingModeHideLyrics) {
                VStack(alignment: .leading, spacing: 4) {
                    Text("车载模式下隐藏全屏歌词")
                    Text("去掉全屏滚动歌词减少驾驶分心；关闭后将在顶部保留单行精简歌词")
                        .font(Theme.Typography.caption)
                        .foregroundStyle(.secondary)
                }
            }
            .tint(Theme.accent)

            #if os(iOS)
            Toggle(isOn: $settings.drivingModeKeepAwake) {
                VStack(alignment: .leading, spacing: 4) {
                    Text("车载模式下屏幕保持常亮")
                    Text("处于车载驾驶模式页面时避免自动息屏")
                        .font(Theme.Typography.caption)
                        .foregroundStyle(.secondary)
                }
            }
            .tint(Theme.accent)
            #endif
        } header: {
            Text("蓝牙设备分级、耳机与驾驶模式")
        } footer: {
            Text("耳机（如 AirPods）默认归类为「🎧 耳机」不会误弹车载界面；在车载界面点「普通界面」后，本次蓝牙连接期间不会再强行弹回，断开重连后才重新自动进入。")
                .font(Theme.Typography.caption)
                .foregroundStyle(.secondary)
        }

        Section("Apple CarPlay 与车载蓝牙歌词") {
            #if os(iOS)
            Toggle(isOn: $settings.carPlayNowPlayingLyricsEnabled) {
                VStack(alignment: .leading, spacing: 4) {
                    Text("Apple CarPlay 播放页实时歌词与「词」按钮")
                    Text("连接 CarPlay 时在车机「正在播放」控制栏新增歌词按钮，一键展开实时滚动歌词页，点按歌词行可跳转")
                        .font(Theme.Typography.caption)
                        .foregroundStyle(.secondary)
                }
            }
            .tint(Theme.accent)

            Toggle(isOn: $settings.carPlayDynamicLyricsPromptEnabled) {
                VStack(alignment: .leading, spacing: 4) {
                    Text("连接 CarPlay 时提醒开启实时歌词")
                    Text("CarPlay 实时歌词关闭时，连接车机后在手机端弹出快捷提示，一键开启")
                        .font(Theme.Typography.caption)
                        .foregroundStyle(.secondary)
                }
            }
            .tint(Theme.accent)
            #endif

            Toggle(isOn: $settings.enforceBluetoothCarControl) {
                VStack(alignment: .leading, spacing: 4) {
                    Text("车机 / 蓝牙切歌与歌名显示保护")
                    Text("连接车机或蓝牙时保持长音频通道，确保方向盘切歌与中控屏歌名显示稳定")
                        .font(Theme.Typography.caption)
                        .foregroundStyle(.secondary)
                }
            }
            .tint(Theme.accent)

            Toggle(isOn: $settings.carBluetoothLyricsEnabled) {
                VStack(alignment: .leading, spacing: 4) {
                    Text("车载蓝牙 AVRCP 实时歌词")
                    Text("连接蓝牙或车机播放时，通过 AVRCP 实时推送同步歌词到中控屏 / 仪表盘；暂停或断开蓝牙自动恢复原歌名")
                        .font(Theme.Typography.caption)
                        .foregroundStyle(.secondary)
                }
            }
            .tint(Theme.accent)

            if settings.carBluetoothLyricsEnabled {
                Toggle("自动预补偿", isOn: Binding(
                    get: { settings.carLyricOffset == nil },
                    set: { settings.carLyricOffset = $0 ? nil : 0.5 }))
                    .tint(Theme.accent)
                if let offset = settings.carLyricOffset {
                    VStack(alignment: .leading, spacing: 6) {
                        Text(String(format: "蓝牙歌词提前量  %+.1f 秒", offset)).monospacedDigit()
                        Slider(value: Binding(get: { settings.carLyricOffset ?? 0.5 },
                                              set: { settings.carLyricOffset = $0 }),
                               in: -2...5, step: 0.1)
                        Text("歌词慢就往右调，快就往左调。仅影响车载元数据，停车后校准。")
                            .font(Theme.Typography.caption).foregroundStyle(.secondary)
                    }
                } else {
                    Text("按音频输出延迟自动估算提前量；不同车机刷新速度不同，可关闭自动后手动微调。")
                        .font(Theme.Typography.caption).foregroundStyle(.secondary)
                }
                Picker("蓝牙歌词显示位置", selection: $settings.carBluetoothLyricsMode) {
                    ForEach(CarBluetoothLyricsMode.allCases) { mode in
                        Text(mode.displayName).tag(mode)
                    }
                }
            }

            Button {
                player.refreshCarBluetoothNowPlaying()
                ToastCenter.shared.show("已重新激活音频会话并同步锁屏 / 灵动岛 / 车机控制")
            } label: {
                HStack {
                    Label("立即恢复锁屏 / 灵动岛与车机显示", systemImage: "arrow.triangle.2.circlepath")
                        .foregroundStyle(.primary)
                    Spacer()
                    Text("手动修复")
                        .font(Theme.Typography.caption)
                        .foregroundStyle(Theme.accent)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
        }
        .onAppear {
            bluetooth.refreshRoute(notifyIfActivated: false)
        }
    }
}

#if os(iOS)
private struct ExperimentalFeaturesSettingsPage: View {
    var body: some View {
        SettingsPageForm {
            ExperimentalFeaturesSettingsSection()
            PureVanillaSettingsSection()
        }
        .settingsPageTitle("实验性功能")
    }
}

/// Experimental motion-cover options (iPhone only, as on the general page).
/// No sheet is presented from this section.
private struct ExperimentalFeaturesSettingsSection: View {
    @EnvironmentObject private var settings: SettingsManager

    var body: some View {
        Section {
            DetailedToggleRow("动态封面",
                   detail: "用歌名、歌手与专辑名在 Apple Music 网页匹配动态封面，在播放页大封面中全屏显示",
                   isOn: $settings.motionCoverEnabled)
            if settings.motionCoverEnabled {
                DetailedToggleRow("无官方视频时轻呼吸动效兜底",
                       detail: "对于 Apple Music 未制作官方动态视频的老歌或冷门专辑，自动启用柔和呼吸缩放微动效，每首歌都能灵动展示",
                       isOn: $settings.motionCoverFallbackBreathingEnabled)
                DetailedToggleRow("动态封面省流模式",
                       detail: "开启后蜂窝网络或低数据模式下不再下载新的动态封面，只播放已缓存的；Wi-Fi 下照常加载",
                       isOn: $settings.motionCoverDataSaverEnabled)
            }
            if settings.motionCoverEnabled {
                DetailedToggleRow("专辑与歌手详情页动态头图",
                       detail: "在专辑页与歌手页顶部全幅封面自动播放动态视频封面，滚出屏幕或切入播放页时自动暂停",
                       isOn: $settings.detailMotionCoversEnabled)
            }
            DetailedToggleRow("锁屏全屏封面（3:4 人脸构图）",
                   detail: "iOS 26+ 锁屏界面铺满全屏专辑封面；静态封面自动按 3:4 人脸/主体智能构图生成高清全屏锁屏封面并预热下一首，有动态封面时优先播放动态视频",
                   isOn: $settings.lockScreenFullScreenArtworkEnabled)
            if settings.lockScreenFullScreenArtworkEnabled {
                DetailedToggleRow("Vision 人脸/主体智能构图",
                       detail: "自动识别专辑封面中的人物面部或视觉主体，避免锁屏竖版裁剪切到人脸",
                       isOn: $settings.lockScreenFaceFramingEnabled)
            }
            DetailedToggleRow("长按灵动岛下拉播控",
                   detail: "长按顶部灵动岛区域展开悬浮播控卡片（封面、实时歌词、进度与切歌），上滑或点空白收起",
                   isOn: $settings.dynamicIslandPullDownEnabled)
            DetailedToggleRow("对唱 / 副歌自动右对齐",
                   detail: "解析到男女对唱或多声部标注时，自动将第二演唱者歌词靠右排列（Apple Music 风格）",
                   isOn: $settings.duetLyricsRightAligned)
            DetailedToggleRow("歌词页点小封面切回大封面",
                   detail: "在播放页查看歌词时点击左上角小封面直接切回大封面视图；关闭后点小封面跳转专辑详情页",
                   isOn: $settings.lyricsTapMiniCoverReturnsToCover)
            DetailedToggleRow("大封面页点封面切换至歌词页",
                   detail: "开启后点击大封面直接进入歌词页（与歌词页点小封面返回对称）；关闭后点大封面保持收起播放页",
                   isOn: $settings.tapArtworkToToggleLyrics)
            DetailedToggleRow("iPhone 歌单列表精简副标题",
                   detail: "竖屏窄屏下歌曲副标题仅显示歌手名；关闭后同时显示「歌手 - 专辑」",
                   isOn: $settings.compactIPhoneTrackSubtitle)
            DetailedToggleRow("锁定歌词页底部播控栏（上滑不隐藏）",
                   detail: "默认关闭；开启后无论上下滑动歌词还是静置等待，底部进度条和播放控制栏都始终固定显示",
                   isOn: $settings.lockPortraitLyricsControls)
            if !settings.lockPortraitLyricsControls {
                Picker("歌词播放页自动全屏时间", selection: $settings.lyricsAutoFullscreenSeconds) {
                    ForEach(SettingsManager.lyricsAutoFullscreenOptions, id: \.self) { sec in
                        Text(SettingsManager.lyricsAutoFullscreenLabel(sec)).tag(sec)
                    }
                }
            }
            DetailedToggleRow("记录听歌统计",
                   detail: "记录听歌时长生成听歌报告；关闭后暂停新增记录（省电），已有报告仍可浏览",
                   isOn: $settings.listeningStatsEnabled)
            DetailedToggleRow("音效均衡器",
                   detail: "在播放页底部显示音效入口，支持 3 段 / 10 段调节、内置与自定义预设、前置防削波及空间混响；关闭后还原原声，保留已有预设",
                   isOn: $settings.equalizerFeatureEnabled)
            DetailedToggleRow("轻量省电模式",
                   detail: "开启后旁路实时音效 DSP 以省电，专业音效暂不生效；关闭后恢复常规音效配置",
                   isOn: $settings.lowPowerMode)
        } header: {
            Text("实验性功能")
        } footer: {
            Text("每张专辑的视频约 10 MB，仅下载一次，低数据模式下不下载。匹配不到时显示静态封面。")
        }
    }
}

/// Toggle row with a secondary detail line (same layout as the general
/// page's `toggle` helper).
private struct DetailedToggleRow: View {
    let title: LocalizedStringKey
    let detail: LocalizedStringKey
    @Binding var isOn: Bool

    init(_ title: LocalizedStringKey, detail: LocalizedStringKey, isOn: Binding<Bool>) {
        self.title = title
        self.detail = detail
        self._isOn = isOn
    }

    var body: some View {
        Toggle(isOn: $isOn) {
            VStack(alignment: .leading, spacing: Theme.Spacing.tight) {
                Text(title)
                Text(detail)
                    .font(Theme.Typography.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .accessibilityLabel(title)
        .accessibilityHint(detail)
    }
}
#endif

/// Switches whose only home used to be a consolidated controls page,
/// kept on the general page next to the appearance settings they affect.
private struct InterfaceSwitchesSection: View {
    @EnvironmentObject private var settings: SettingsManager

    var body: some View {
        Section {
            Toggle(isOn: $settings.showMainWindowAmbientBackground) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("主界面跟随封面染色")
                    Text("正在播放歌曲时生效，给背景染上封面氛围色。")
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
            if settings.showMainWindowAmbientBackground {
                Slider(value: $settings.mainWindowAmbientBackgroundIntensity,
                       in: SettingsManager.mainWindowAmbientBackgroundIntensityRange, step: 0.05) {
                    Text("染色强度")
                }
            }
            Toggle("经典歌词逐字高亮", isOn: $settings.verbatimLyrics)
            Toggle(isOn: $settings.alphabetIndexBarEnabled) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("列表右侧 A-Z 字母索引栏")
                    Text("在歌单、我喜欢、下载、最近播放与云盘等长列表右侧显示字母索引，滑动快速定位。")
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
            Toggle(isOn: $settings.artistBioAndLatestReleaseEnabled) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("歌手简介与最新发布卡片")
                    Text("歌手页显示最新发布卡片，并在更多菜单中提供歌手简介。")
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
            HostSwitch(.returnToTrack, "封面流停留 5 秒回到当前歌", "滑动 Browse 后松手 5 秒自动归位。")
            #if os(iOS)
            HostSwitch(.exploreFocus, "再点探索自动聚焦搜索框", "适用于 iPhone 自定义底栏。")
            HostSwitch(.shortcuts, "允许 Siri 和快捷指令控制播放")
            #endif
        } header: {
            Text("界面与歌词")
        }
    }
}

/// One `HostFeature` flag as a settings toggle, bound to its defaults key.
struct HostSwitch: View {
    private let feature: HostFeature
    private let title: String
    private let detail: String?
    @AppStorage private var enabled: Bool

    init(_ feature: HostFeature, _ title: String, _ detail: String? = nil) {
        self.feature = feature
        self.title = title
        self.detail = detail
        _enabled = AppStorage(wrappedValue: feature.initial, feature.key)
    }

    var body: some View {
        Toggle(isOn: $enabled) {
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                if let detail { Text(detail).font(.caption).foregroundStyle(.secondary) }
            }
        }
        .accessibilityIdentifier(feature.key)
    }
}

private struct ChorusSettingsPage: View {
    var body: some View {
        SettingsPageForm { ChorusSettingsSection() }
            .settingsPageTitle("高潮速听连播")
    }
}

private struct RoamingSettingsPage: View {
    @StateObject private var presentation = GeneralSettingsPresentation()

    var body: some View {
        SettingsPageForm { AggregateRoamingSettingsSection(presentation: presentation) }
            .modifier(GeneralSettingsPresenter(presentation: presentation))
            .settingsPageTitle("跨平台聚合漫游")
    }
}

/// 歌单/曲库/首页（mihua17 v1.5.1）：离线自建本地歌单、跨平台聚合收藏、
/// 最近播放货架、隐藏首页歌单与电台、精选卡紧凑模式与排序、首页快照秒开。
private struct LibraryPlaylistsSettingsPage: View {
    @EnvironmentObject private var settings: SettingsManager
    @EnvironmentObject private var player: PlayerService
    @ObservedObject private var localPlaylists = LocalPlaylistStore.shared
    @State private var showLocalManager = false
    @AppStorage(HostFeature.playlistFiles.key) private var playlistFiles = false
    @AppStorage(HostFeature.cueImport.key) private var cueImport = false
    @AppStorage(HostFeature.podcastLibrary.key) private var podcasts = true

    var body: some View {
        SettingsPageForm {
            Section {
                toggle("显示离线自建本地歌单",
                       detail: "不依赖平台账号把各平台在线/已下载歌曲自由拼成自建歌单；关闭后音乐库保持清爽隐藏",
                       isOn: $settings.localPlaylistsEnabled)
                if settings.localPlaylistsEnabled {
                    Button {
                        showLocalManager = true
                    } label: {
                        HStack {
                            Label("管理离线自建歌单", systemImage: "folder.badge.plus")
                                .foregroundStyle(.primary)
                            Spacer()
                            Text("\(localPlaylists.playlists.count) 个")
                                .font(Theme.Typography.caption)
                                .foregroundStyle(.secondary)
                            Image(systemName: "chevron.right")
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(.tertiary)
                        }
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                }
            } header: {
                Text("本地歌单")
            }

            Section {
                HostSwitch(.playlistFiles, "M3U / M3U8 本地歌单导入导出", "同时开启增强版、本地音乐库和本地歌单。")
                    .onChange(of: playlistFiles) { isOn in
                        if isOn {
                            if !settings.enhancedFeaturesEnabled { settings.enableEnhancedFeaturesFromEasterEgg() }
                            if !settings.localAudioLibraryEnabled { settings.localAudioLibraryEnabled = true }
                            if !settings.localPlaylistsEnabled { settings.localPlaylistsEnabled = true }
                        }
                    }
                HostSwitch(.cueImport, "CUE 单文件无损分轨导入", "同时开启增强版和本地音乐库，保留原文件。")
                    .onChange(of: cueImport) { isOn in
                        if isOn {
                            if !settings.enhancedFeaturesEnabled { settings.enableEnhancedFeaturesFromEasterEgg() }
                            if !settings.localAudioLibraryEnabled { settings.localAudioLibraryEnabled = true }
                        }
                    }
                HostSwitch(.podcastQueue, "长按网易云播客节目加入待播", "在播客详情页长按单期节目即可插队下一首。")
                    .disabled(!podcasts)
            } header: {
                Text("歌单文件与播客")
            }

            MergedCollectionSettingsSections(includeChorusSection: false)

            Section("界面显示与列表排版") {
                toggle("音乐库显示「最近播放」歌单/专辑栏",
                       detail: "默认关闭，保持音乐库页面干爽；开启后在歌单上方展示最近听过的歌单与专辑卡片",
                       isOn: $settings.showRecentCollectionsSection)
                toggle("首页本地秒开缓存",
                       detail: "将首页推荐模块缓存到本地，退出重进软件瞬间呈现内容不再白屏等待，同时后台静默刷新最新推荐",
                       isOn: $settings.homeSnapshotCacheEnabled)
                Button {
                    HomeSnapshotCache.clearAll()
                    ToastCenter.shared.show("已清空首页本地快照缓存")
                } label: {
                    Label("清空首页快照缓存", systemImage: "trash")
                        .foregroundStyle(.secondary)
                }
            }
        }
        .sheet(isPresented: $showLocalManager) {
            LocalPlaylistsManagerSheet().environmentObject(player)
        }
        .settingsPageTitle("歌单、曲库与首页")
    }

    private func toggle(_ title: LocalizedStringKey, detail: LocalizedStringKey, isOn: Binding<Bool>) -> some View {
        Toggle(isOn: isOn) {
            VStack(alignment: .leading, spacing: Theme.Spacing.tight) {
                Text(title)
                Text(detail)
                    .font(Theme.Typography.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .accessibilityLabel(title)
        .accessibilityHint(detail)
    }
}

private struct AudioStudioSettingsPage: View {
    @StateObject private var presentation = GeneralSettingsPresentation()

    var body: some View {
        SettingsPageForm { AudioStudioSettingsSection(presentation: presentation) }
            .modifier(GeneralSettingsPresenter(presentation: presentation))
            .settingsPageTitle("专业音效、AI 分轨与 K 歌")
    }
}

/// 音质与缓存：音源模式、按网络的播放音质与自动预缓存，整合原散落在
/// 音源优选与存储空间的设置项。
private struct QualityCacheSettingsPage: View {
    @EnvironmentObject private var settings: SettingsManager
    @AppStorage("settings.lockScreenLeftActionStyle") private var lockScreenLeftStyle = "likeAndModeMenu"
    @AppStorage("settings.unifiedPlaybackControlsEnabled") private var unifiedPlaybackControls = true

    var body: some View {
        SettingsPageForm {
            PlaybackSourceModeSection()

            Section {
                SettingsPageLink(page: .audioSourcePreferences, title: "音源优选顺序", systemImage: "list.number") {
                    Text(settings.customAudioSourceOrderEnabled ? "已开启" : "自动")
                }
                SettingsPageLink(page: .lyricsSourcePreferences, title: "歌词优选顺序", systemImage: "quote.bubble") {
                    Text(settings.customLyricsSourceOrderEnabled ? "已开启" : "自动")
                }
            } header: {
                Text("优选顺序")
            } footer: {
                Text("拖动调整音源与歌词来源的优先顺序，并可单独开关每个来源；关闭后恢复自动竞速与默认策略。")
            }

            PlaybackQualitySection()

            PlaybackEnhancementSettingsSection()

            Section {
                Picker("播放模式样式", selection: $unifiedPlaybackControls) {
                    Text("合并按钮（轻点切换 · 长按选模式）").tag(true)
                    Text("经典样式（随机 + 循环分开）").tag(false)
                }
                Text(unifiedPlaybackControls
                    ? "右边一个按钮管五种模式：轻点依次切换，长按弹出模式菜单；左边长按快捷切换歌单。"
                    : "左边随机、右边循环，恢复经典双按钮；五种模式仍可在播放页菜单里选。")
                    .font(Theme.Typography.caption)
                    .foregroundStyle(.secondary)
                #if os(iOS)
                Picker("锁屏左键样式", selection: $lockScreenLeftStyle) {
                    ForEach(LockScreenLeftActionStyle.allCases) { style in
                        Text(style.title).tag(style.rawValue)
                    }
                }
                .onChange(of: lockScreenLeftStyle) { _ in
                    Task { @MainActor in NowPlayingManager.shared.reassertRemoteCommands() }
                }
                #endif
            } header: {
                Text("播控与锁屏")
            } footer: {
                Text("锁屏左键样式切换后立即重新注册远程命令；若锁屏卡片未刷新，暂停再播放一次即可。")
            }

            Section {
                Toggle(isOn: $settings.enableAudioCache) {
                    Label("歌曲缓存", systemImage: "slider.horizontal.3")
                }
                .tint(Theme.accent)
                if settings.enableAudioCache {
                    prefetchPicker("Wi-Fi 预缓存", systemImage: "wifi", selection: $settings.wifiPrefetchCount, range: 0...5)
                    prefetchPicker("移动网络预缓存", systemImage: "antenna.radiowaves.left.and.right", selection: $settings.cellularPrefetchCount, range: 0...3)
                }
            } header: {
                Text("自动预缓存")
            } footer: {
                Text("播放时按队列顺序提前缓存接下来的歌曲；关闭音频缓存或低电量模式下不触发。")
            }
        }
        .settingsPageTitle("音质与缓存")
    }

    private func prefetchPicker(_ title: LocalizedStringKey, systemImage: String, selection: Binding<Int>, range: ClosedRange<Int>) -> some View {
        Picker(selection: selection) {
            ForEach(Array(range), id: \.self) { count in
                Text(count == 0 ? String(localized: "关闭") : String(localized: "\(count) 首")).tag(count)
            }
        } label: {
            Label {
                Text(title)
            } icon: {
                Image(systemName: systemImage)
                    .foregroundStyle(Theme.accent)
            }
        }
        .tint(Theme.accent)
    }
}

private struct AutoMixSettingsPage: View {
    var body: some View {
        SettingsPageForm { AutoMixSettingsSection() }
            .settingsPageTitle("歌曲过渡")
    }
}

private struct CustomSourcesSettingsPage: View {
    @EnvironmentObject private var settings: SettingsManager
    @ObservedObject private var trackSourcePrefs = TrackSourcePreferenceStore.shared
    @StateObject private var presentation = CustomSourcesPresentation()
    @StateObject private var fileImporter = FilePicker()

    var body: some View {
        // Alerts hang off the container, not the Form, so they survive List updates.
        VStack(spacing: 0) {
            SettingsPageForm {
                if settings.enhancedFeaturesEnabled {
                    Section("音源解析策略") {
                        Toggle(isOn: $settings.preferHighestQualityOverSpeed) {
                            VStack(alignment: .leading, spacing: Theme.Spacing.tight) {
                                Text("最高音质优先（多源比对择优 + 单曲记忆）")
                                Text("自动模式请求无损/Hi-Res/母带时，耐心等待自定义源返回更高音质而不被官方 320K 抢先截胡；并自动记住你手动切过的高音质音源，下次播放直接沿用")
                                    .font(Theme.Typography.caption)
                                    .foregroundStyle(.secondary)
                            }
                        }
                        Toggle(isOn: $settings.preferOriginPlatformSource) {
                            VStack(alignment: .leading, spacing: Theme.Spacing.tight) {
                                Text("优先使用歌曲所属原平台音源")
                                Text("开启后先请求歌曲原属平台的官方高清流，满足期望音质则直接秒播、不额外消耗自定义源额度；不满足时再并发竞速其他平台与自定义源")
                                    .font(Theme.Typography.caption)
                                    .foregroundStyle(.secondary)
                            }
                        }
                        if trackSourcePrefs.count > 0 {
                            Button(role: .destructive) {
                                trackSourcePrefs.clearAll()
                                ToastCenter.shared.show("已清除所有单曲音源记忆")
                            } label: {
                                Label("清除单曲音源记忆（\(trackSourcePrefs.count) 首）", systemImage: "arrow.counterclockwise")
                            }
                        }
                    }
                }
                CustomSourcesSection(presentation: presentation)
                SourceRepositorySection()
            }
                .filePickerHost(fileImporter)
        }
        .modifier(CustomSourcesPresenter(presentation: presentation))
        .settingsPageTitle("自定义源管理")
    }
}

private struct StorageSettingsPage: View {
    @StateObject private var model = StorageSpaceModel()
    @State private var pendingDeletion: StorageItem?
    @State private var showsClearAllConfirmation = false
    @State private var automaticLimitMB: Int?
    @Environment(\.openDestination) private var openDestination

    var body: some View {
        SettingsPageForm {
            // On iPhone the sheet's openDestination closes settings first.
            StorageSpaceSections(model: model, pendingDeletion: $pendingDeletion,
                                 showsClearAllConfirmation: $showsClearAllConfirmation,
                                 automaticLimitMB: automaticLimitMB) {
                openDestination(.downloaded)
            }
        }
        .storageSpaceHost(model: model, pendingDeletion: $pendingDeletion,
                          showsClearAllConfirmation: $showsClearAllConfirmation,
                          automaticLimitMB: $automaticLimitMB)
        .settingsPageTitle("存储空间")
    }
}

private struct SyncSettingsPage: View {
    @StateObject private var fileImporter = FilePicker()

    var body: some View {
        SettingsPageForm { SyncSettingsSection() }
            .filePickerHost(fileImporter)
            .settingsPageTitle("本地同步")
    }
}

private struct AboutSettingsPage: View {
    @State private var showsDisclaimer = false

    var body: some View {
        SettingsPageForm { AboutSections(showsDisclaimer: $showsDisclaimer) }
            .sheet(isPresented: $showsDisclaimer) { DisclaimerView() }
            .settingsPageTitle("关于")
    }
}


