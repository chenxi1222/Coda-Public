import SwiftUI

/// A second-level settings page. Pushed as `Destination.settings(_:)` on every
/// platform: the main column's stack on Mac and iPad, the sheet's own on iPhone.
enum SettingsPage: Hashable {
    /// Theme and device behavior on iOS; theme and desktop lyrics on Mac.
    case general
    /// Enhanced-feature sub-pages reached from the general page.
    case chorus
    case roaming
    case audioStudio
    case playerActionBar
    case bluetoothDriving
    #if os(iOS)
    case lockScreenCoexistence
    case bottomBarGestures
    case experimentalFeatures
    #endif
    #if os(macOS)
    case shortcuts
    #endif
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
        case .audioStudio: AudioStudioSettingsPage()
        case .playerActionBar: PlayerActionBarSettingsPage()
        case .bluetoothDriving: BluetoothDrivingSettingsPage()
        #if os(iOS)
        case .lockScreenCoexistence: LockScreenCoexistenceSettingsPage()
        case .bottomBarGestures: BottomBarGesturesSettingsPage()
        case .experimentalFeatures: ExperimentalFeaturesSettingsPage()
        #endif
        #if os(macOS)
        case .shortcuts: ShortcutSettingsView()
        #endif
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
    let systemImage: String
    @ViewBuilder var status: Status

    var body: some View {
        NavigationLink(value: Destination.settings(page)) {
            HStack {
                Label(title, systemImage: systemImage)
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

private struct AutoMixSettingsLink: View {
    @EnvironmentObject private var settings: SettingsManager

    var body: some View {
        SettingsPageLink(page: .autoMix, title: "AutoMix", systemImage: "point.topleft.down.to.point.bottomright.curvepath") {
            Text(settings.automixEnabled ? "已开启" : "已关闭")
        }
    }
}

/// Flags a sync problem, or plugins waiting for approval, that only the page itself can resolve.
private struct SyncSettingsLink: View {
    @ObservedObject private var sync = SyncService.shared
    @ObservedObject private var plugins = PluginManager.shared

    var body: some View {
        SettingsPageLink(page: .sync, title: "iCloud 同步", systemImage: "icloud") {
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
private struct SettingsPageForm<Content: View>: View {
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

private extension View {
    func settingsPageTitle(_ title: LocalizedStringKey) -> some View {
        navigationTitle(title)
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
    }
}

private struct GeneralSettingsPage: View {
    @EnvironmentObject private var settings: SettingsManager

    var body: some View {
        content
    }

    /// Entry rows for the ported enhanced features; each opens its own
    /// sub-page under 通用 instead of expanding inline.
    private var enhancedFeatureLinks: some View {
        Section {
            SettingsPageLink(page: .chorus, title: "高潮速听连播", systemImage: "flame.fill") {
                Text(settings.chorusPreviewModeEnabled ? "已开启" : "已关闭")
            }
            SettingsPageLink(page: .roaming, title: "跨平台聚合漫游", systemImage: "dot.radiowaves.left.and.right") {
                Text(settings.aggregateRoamingEnabled ? "已开启" : "已关闭")
            }
            AudioStudioSettingsLink()
            SettingsPageLink(page: .playerActionBar, title: "播放页功能栏自定义", systemImage: "square.grid.2x2") {
                Text("已选 \(settings.playerActionBarItems.count) 项")
            }
            SettingsPageLink(page: .bluetoothDriving, title: "蓝牙分级、驾驶模式与 CarPlay", systemImage: "car.fill") {
                Text(settings.bluetoothDrivingTriggerMode.shortTitle)
            }
            Toggle(isOn: $settings.localAudioLibraryEnabled) {
                Label {
                    VStack(alignment: .leading, spacing: Theme.Spacing.tight) {
                        Text("显示本地音乐（扫描本机音频文件）")
                        Text("开启后在曲库页扫描 MP3/FLAC/M4A/WAV 与 .lrc 歌词；默认关闭")
                            .font(Theme.Typography.caption)
                            .foregroundStyle(.secondary)
                    }
                } icon: {
                    Image(systemName: "externaldrive.fill")
                }
            }
            Toggle(isOn: $settings.autoResumeOnHeadphonesReconnect) {
                Label {
                    VStack(alignment: .leading, spacing: Theme.Spacing.tight) {
                        Text("戴上耳机自动恢复播放")
                        Text("摘下或断开耳机自动暂停，15 分钟内戴回自动续播")
                            .font(Theme.Typography.caption)
                            .foregroundStyle(.secondary)
                    }
                } icon: {
                    Image(systemName: "headphones")
                }
            }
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
            Section {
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
                toggle("允许与其他应用智能切换播放", detail: "兼容锁屏与灵动岛；发微信/QQ 语音时绝不抢占麦克风，发完语音自动无缝恢复音乐", isOn: $settings.mixWithOtherApps)
                if UIDevice.current.userInterfaceIdiom == .phone {
                    toggle("摇一摇切换横竖屏", detail: "开启系统竖排方向锁定时也可切换", isOn: $settings.shakeToRotate)
                }
                toggle("点喜欢同步收藏到所有已登录平台", detail: "默认关闭；开启后每次点击红心会在后台自动尝试同步收藏到其他已登录的音乐平台（未登录平台静默跳过）", isOn: $settings.syncLikeToAllSignedInPlatforms)
            }
            if settings.enhancedFeaturesEnabled {
                Section {
                    SettingsPageLink(page: .lockScreenCoexistence, title: "锁屏、灵动岛与共存", systemImage: "lock.fill") {
                        Text(settings.lockScreenLyricsEnabled ? "歌词已开启" : "歌词已关闭")
                    }
                    if UIDevice.current.userInterfaceIdiom == .phone {
                        SettingsPageLink(page: .bottomBarGestures, title: "底部栏与手势", systemImage: "inset.filled.bottomthird.square") {
                            Text(bottomBarStyleShortTitle)
                        }
                    }
                }
                coverTransitionSection
                enhancedFeatureLinks
            }
            if UIDevice.current.userInterfaceIdiom != .phone {
                PureVanillaSettingsSection()
            }
            if UIDevice.current.userInterfaceIdiom == .phone {
                Section {
                    SettingsPageLink(page: .experimentalFeatures, title: "实验性功能", systemImage: "sparkles") {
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

    /// Short trailing status for the 底部栏与手势 entry row; the full
    /// style titles are too long to sit beside the row label.
    private var bottomBarStyleShortTitle: String {
        switch settings.iosBottomBarStyle {
        case .native: return "系统原生"
        case .appleMusicCollapsible: return "Apple Music"
        case .safariCompact: return "Safari 胶囊"
        }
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
                             ? "一键隐藏全部增强功能（专业音效、高潮速听、聚合漫游、收缩底栏、锁屏歌词等）并停用音效 DSP，回到原版极致省电；恢复方法：在「关于」页连点 3 次版本号"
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

/// 专业音效与升降调设置（移植自增强版，文案与摘要一致；AI 分轨 / K 歌属后续批次）。
private struct AudioStudioSettingsSection: View {
    @ObservedObject private var studio = AudioStudioManager.shared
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
        } header: {
            Label("专业音效与升降调", systemImage: "slider.vertical.3")
        } footer: {
            Text("38 套音效预设与 10 段均衡器、空间声场、环境混响、设备声学优化，以及升降调、变速与 A-B 段落循环，均在「音效均衡器与专业调节」中设置。")
        }
    }
}

private struct AudioStudioSettingsLink: View {
    @ObservedObject private var studio = AudioStudioManager.shared

    var body: some View {
        SettingsPageLink(page: .audioStudio, title: "专业音效与升降调", systemImage: "slider.vertical.3") {
            Text(studio.fxEnabled ? "已开启" : "原声直通")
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
private struct LockScreenCoexistenceSettingsPage: View {
    var body: some View {
        SettingsPageForm { LockScreenCoexistenceSettingsSection() }
            .settingsPageTitle("锁屏、灵动岛与共存")
    }
}

/// Lock Screen / Dynamic Island lyrics, cover lyrics, and the
/// long-press HUD. No sheet is presented from this section.
private struct LockScreenCoexistenceSettingsSection: View {
    @EnvironmentObject private var settings: SettingsManager

    var body: some View {
        Section {
            DetailedToggleRow("锁屏与灵动岛文字歌词",
                   detail: "仅在锁屏/灵动岛文字栏滚动显示当前歌词，不改动封面图标；关闭则只显示原歌名与静态高清封面",
                   isOn: $settings.lockScreenLyricsEnabled)
            if settings.lockScreenLyricsEnabled {
                Picker("锁屏歌词位置", selection: $settings.lockScreenLyricsMode) {
                    ForEach(CarBluetoothLyricsMode.allCases) { mode in
                        Text(mode.displayName).tag(mode)
                    }
                }
                Toggle("自动微调提前 (+0.18s)", isOn: Binding(
                    get: { settings.lockScreenLyricOffset == nil },
                    set: { settings.lockScreenLyricOffset = $0 ? nil : 0.18 }))
                if let lockOffset = settings.lockScreenLyricOffset {
                    VStack(alignment: .leading, spacing: 6) {
                        Text(abs(lockOffset) < 0.05
                             ? "锁屏歌词同步偏移  0.0 秒"
                             : String(format: "锁屏歌词同步偏移  %+.1f 秒", lockOffset))
                            .monospacedDigit()
                        Slider(value: Binding(get: { settings.lockScreenLyricOffset ?? 0.18 },
                                              set: { settings.lockScreenLyricOffset = $0 }),
                               in: -2.0...3.0, step: 0.1)
                        Text("若锁屏/灵动岛歌词与人声略有快慢，可在此 -2.0 ~ +3.0 秒微调（+ 为提前显示）。")
                            .font(Theme.Typography.caption)
                            .foregroundStyle(.secondary)
                    }
                }
            }
            DetailedToggleRow("锁屏全屏封面（Heartbeat 同款 · 3:4 人脸构图）",
                   detail: "iOS 26+ 锁屏界面铺满全屏专辑封面；任何静态封面都会自动按 3:4 人脸/主体智能构图生成高清全屏锁屏封面并预热下一首",
                   isOn: $settings.lockScreenFullScreenArtworkEnabled)
            if settings.lockScreenFullScreenArtworkEnabled {
                DetailedToggleRow("Vision 人脸/主体智能构图",
                       detail: "自动识别专辑封面中的人物面部或视觉主体，避免锁屏竖版裁剪切到人脸",
                       isOn: $settings.lockScreenFaceFramingEnabled)
            }
            DetailedToggleRow("锁屏封面三行歌词（独立可选）",
                   detail: "默认关闭以保持灵动岛封面稳定不刷新且更省电；开启后会在锁屏封面底部实时绘制三行同步歌词",
                   isOn: $settings.lockScreenCoverLyricsEnabled)
            if UIDevice.current.userInterfaceIdiom == .phone {
                DetailedToggleRow("灵动岛长按播控",
                       detail: "长按灵动岛区域展开悬浮播控（封面、歌词、进度与切歌）；播放页打开时不触发",
                       isOn: $settings.dynamicIslandPullDownEnabled)
            }
        } header: {
            Text("锁屏、灵动岛与共存")
        } footer: {
            Text("智能切换播放默认开启且不与控制中心/灵动岛冲突：播放其他应用时自动让出，对方播完后自动恢复本应用的锁屏、控制中心与灵动岛显示。")
        }
    }
}

private struct BottomBarGesturesSettingsPage: View {
    var body: some View {
        SettingsPageForm { BottomBarGesturesSettingsSection() }
            .settingsPageTitle("底部栏与手势")
    }
}

/// iPhone portrait bottom navigation style picker (enhanced only).
private struct BottomBarGesturesSettingsSection: View {
    @EnvironmentObject private var settings: SettingsManager

    var body: some View {
        Section {
            Picker("底部导航栏样式", selection: $settings.iosBottomBarStyle) {
                ForEach(IOSBottomBarStyle.allCases) { style in
                    Text(style.title).tag(style)
                }
            }
            Text(settings.iosBottomBarStyle.summary)
                .font(Theme.Typography.caption)
                .foregroundStyle(.secondary)
            if settings.iosBottomBarStyle == .appleMusicCollapsible || settings.iosBottomBarStyle == .safariCompact {
                DetailedToggleRow("底栏随页面滚动自动收缩",
                       detail: settings.iosBottomBarStyle == .safariCompact
                           ? "向下浏览页面时 Safari 极简胶囊平滑收窄贴底，向上轻滑或点按即展开恢复"
                           : "向下浏览页面时底栏丝滑收缩为单行悬浮胶囊（iOS 26 采用系统原生液态玻璃动态收缩），向上轻滑或点按即展开恢复",
                       isOn: $settings.safariBarScrollCollapseEnabled)
                if settings.iosBottomBarStyle == .appleMusicCollapsible {
                    if #unavailable(iOS 26.0) {
                        DetailedToggleRow("底栏显示独立「搜索」标签",
                               detail: "默认关闭仅显示「推荐 / 探索」避免重复；开启后底栏胶囊内恢复三标签",
                               isOn: $settings.appleMusicBarShowSearchTab)
                    }
                }
            }
            DetailedToggleRow("底栏播控实时显示同步歌词",
                   detail: "默认关闭；开启后在底栏迷你播放条中实时显示当前同步歌词",
                   isOn: $settings.appleMusicBarLiveLyricsEnabled)
        } header: {
            Text("底部栏与手势")
        }
    }
}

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
            }
        } header: {
            Text("实验性功能")
        } footer: {
            Text("每张专辑的视频约 10 MB，仅下载一次，低数据模式下不下载。匹配不到时显示静态封面。")
        }
    }
}

/// Toggle row with a secondary detail line, shared by the lock-screen and
/// bottom-bar sub-pages (same layout as the general page's `toggle` helper).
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

private struct AudioStudioSettingsPage: View {
    @StateObject private var presentation = GeneralSettingsPresentation()

    var body: some View {
        SettingsPageForm { AudioStudioSettingsSection(presentation: presentation) }
            .modifier(GeneralSettingsPresenter(presentation: presentation))
            .settingsPageTitle("专业音效与升降调")
    }
}

private struct AutoMixSettingsPage: View {
    var body: some View {
        SettingsPageForm { AutoMixSettingsSection() }
            .settingsPageTitle("AutoMix")
    }
}

private struct CustomSourcesSettingsPage: View {
    @StateObject private var presentation = CustomSourcesPresentation()
    @StateObject private var fileImporter = FilePicker()

    var body: some View {
        // Alerts hang off the container, not the Form, so they survive List updates.
        VStack(spacing: 0) {
            SettingsPageForm { CustomSourcesSection(presentation: presentation) }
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
            .settingsPageTitle("iCloud 同步")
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
