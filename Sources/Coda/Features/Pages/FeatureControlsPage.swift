import SwiftUI

/// Ported from the enhanced build v1.6.0, trimmed to locally bindable
/// switches (see `FeatureControl`). The opt-in count/reset therefore covers
/// the `HostFeature` extensions plus the ambient-background tint, which are
/// the opt-ins this page owns.
struct FeatureControlsPage: View {
    @EnvironmentObject private var settings: SettingsManager
    @State private var query = ""
    @State private var confirmReset = false
    @State private var defaultsRevision = 0

    static func countEnabledOptIn(defaults: UserDefaults = .standard) -> Int {
        var count = HostFeature.optInExtensions.filter { $0.enabled(in: defaults) }.count
        if SettingsManager.shared.showMainWindowAmbientBackground { count += 1 }
        return count
    }

    private var enabledOptInCount: Int {
        _ = defaultsRevision
        return Self.countEnabledOptIn()
    }

    private func resetAllOptInExtensions() {
        HostFeature.resetOptInExtensions()
        settings.showMainWindowAmbientBackground = false
        defaultsRevision &+= 1
        ToastCenter.shared.show("已关闭全部新增扩展，恢复清爽默认")
    }

    var body: some View {
        let search = SettingsSearch(query)
        let showReset = search.matches("新增扩展 恢复清爽默认 重置 关闭全部")
        let links = Self.links.filter { search.matches($0.terms) }
        SettingsPageForm {
            Section { SettingsSearchField(placeholder: "搜索开关，如音质、字号", query: $query) }
            FeatureSwitchSections(search: search)

            if !links.isEmpty {
                Section("更多设置") {
                    ForEach(links, id: \.page) { link in
                        SettingsPageLink(page: link.page, title: link.title, systemImage: link.symbol)
                    }
                }
            }
            if showReset {
                resetSection
            } else if links.isEmpty && !FeatureControl.hasMatch(search) {
                Section { SettingsNoResults() }
            }
        }
        .settingsPageTitle("功能开关")
        #if os(iOS)
        .scrollDismissesKeyboard(.interactively)
        #endif
        .onReceive(NotificationCenter.default.publisher(for: UserDefaults.didChangeNotification)) { _ in
            defaultsRevision &+= 1
        }
        .confirmationDialog("恢复清爽默认？", isPresented: $confirmReset, titleVisibility: .visible) {
            Button("关闭全部新增扩展", role: .destructive) { resetAllOptInExtensions() }
            Button("取消", role: .cancel) {}
        } message: {
            Text("只会关闭所有新增扩展开关，不会删你的账号、插件、歌单、下载或核心偏好。")
        }
    }

    private struct Link {
        let page: SettingsPage
        let title: LocalizedStringKey
        let symbol: String
        let terms: String
    }

    private static let links = [
        Link(page: .plugins, title: "插件与权限", symbol: "puzzlepiece.extension", terms: "插件与权限 来源 登录"),
        Link(page: .customSources, title: "自定义音源与优先级", symbol: "waveform", terms: "自定义音源与优先级 自定义源"),
        Link(page: .storage, title: "存储空间", symbol: "internaldrive", terms: "下载与存储 存储空间 缓存 上限 自动清理"),
        Link(page: .sync, title: "iCloud 同步", symbol: "icloud", terms: "跨设备同步与接续播放 iCloud")
    ]

    private var resetSection: some View {
        Section {
            LabeledContent("已开启的新增扩展", value: "\(enabledOptInCount) 项")
                .monospacedDigit()
            Button(role: .destructive) {
                confirmReset = true
            } label: {
                Label("关闭全部新增扩展", systemImage: "arrow.counterclockwise")
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .contentShape(Rectangle())
            }
            .disabled(enabledOptInCount == 0)
            .accessibilityIdentifier("resetOptInExtensions")
        } header: {
            Text("恢复默认")
        } footer: {
            Text("仅关闭新增扩展，保留账号、插件、歌单和下载。")
        }
    }
}

/// Search bypasses the disclosures without changing their state. The same live
/// bindings and dependency callbacks serve both search surfaces.
struct FeatureSwitchSections: View {
    let search: SettingsSearch
    @State private var expanded = Set<String>()
    @EnvironmentObject private var settings: SettingsManager
    @ObservedObject private var studio = AudioStudioManager.shared
    @AppStorage(HostFeature.playlistFiles.key) private var playlistFiles = false
    @AppStorage(HostFeature.cueImport.key) private var cueImport = false
    @AppStorage(HostFeature.podcastLibrary.key) private var podcasts = true
    @AppStorage(PlaybackEnhancements.quickQuality) private var quickQuality = false
    @AppStorage(PlaybackEnhancements.sizeLabels) private var qualitySizes = false
    @AppStorage(PlaybackEnhancements.networkQuality) private var splitQuality = true
    @AppStorage(PlaybackEnhancements.automaticQueries) private var autoQueryCustom = false
    @AppStorage(PlaybackEnhancements.customFallbackOfficial) private var customFallback = true
    @AppStorage(PlaybackEnhancements.liveClock) private var liveClock = true
    @AppStorage(PlaybackEnhancements.recovery) private var bufferRecovery = false
    @AppStorage("settings.unifiedPlaybackControlsEnabled") private var unifiedControls = true
    @AppStorage("settings.lockScreenLeftActionStyle") private var lockLeftStyle = "likeAndModeMenu"
    @ObservedObject private var budget = StorageBudgetController.shared

    var body: some View {
        let modes = FeatureControl.modes.filter { search.matches($0.rawValue) }
        if !modes.isEmpty {
            Section("运行模式") {
                ForEach(modes, id: \.self) { item in control(item) }
            }
        }
        ForEach(FeatureControl.groups, id: \.title) { group in
            let matches = group.items.filter { search.matches($0.rawValue) }
            if !matches.isEmpty {
                Section {
                    if search.isEmpty { disclosure(group) }
                    if !search.isEmpty || expanded.contains(group.title) {
                        ForEach(matches, id: \.self) { item in control(item) }
                    }
                } header: {
                    if !search.isEmpty { Text(group.title) }
                }
            }
        }
    }

    private func disclosure(_ group: FeatureControl.Group) -> some View {
        let isOpen = expanded.contains(group.title)
        return Button {
            if isOpen {
                expanded.remove(group.title)
            } else {
                expanded.insert(group.title)
            }
        } label: {
            HStack {
                Label {
                    VStack(alignment: .leading, spacing: 3) {
                        Text(group.title).fontWeight(.medium)
                        Text(group.summary).font(.caption).foregroundStyle(.secondary)
                    }
                } icon: {
                    Image(systemName: group.symbol)
                }
                .labelStyle(SettingsIconStyle(Theme.accent))
                Spacer(minLength: 6)
                Image(systemName: isOpen ? "chevron.up" : "chevron.down")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
            }
            .frame(minHeight: 36)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityValue(isOpen ? "已展开" : "已收起")
    }

    @ViewBuilder
    private func control(_ item: FeatureControl) -> some View {
        switch item {
        case .enhanced:
            // Route through the pure-vanilla entry/exit so the easter-egg
            // unlock state stays consistent with the general page's switch.
            Toggle(isOn: Binding(
                get: { settings.enhancedFeaturesEnabled },
                set: { $0 ? settings.enableEnhancedFeaturesFromEasterEgg() : settings.enterPureVanillaMode() }
            )) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("增强版功能总开关")
                    Text("关闭后隐藏增强功能，切回纯净版。")
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
        case .power:
            Toggle(isOn: $settings.lowPowerMode) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("轻量省电模式")
                    Text("临时停用重动效和高负载音效。")
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
        case .ambient:
            Toggle(isOn: $settings.showMainWindowAmbientBackground) {
                switchLabel("主界面跟随封面染色", "正在播放歌曲时生效，给背景染上封面氛围色。")
            }
            if settings.showMainWindowAmbientBackground {
                Slider(value: $settings.mainWindowAmbientBackgroundIntensity,
                       in: SettingsManager.mainWindowAmbientBackgroundIntensityRange, step: 0.05) {
                    Text("染色强度")
                }
            }
        case .recenter:
            HostSwitch(.returnToTrack, "封面流停留 5 秒回到当前歌", "滑动 Browse 后松手 5 秒自动归位。")
        #if os(iOS)
        case .resume:
            HostSwitch(.resumeOnReturn, "从后台回来也自动续播", "需开启增强版和「打开应用自动继续播放」。")
                .disabled(!settings.autoPlayOnLaunchEnabled || !settings.enhancedFeaturesEnabled)
        case .focus:
            HostSwitch(.exploreFocus, "再点探索自动聚焦搜索框", "适用于 iPhone 自定义底栏。")
        #endif
        case .playlistFiles:
            HostSwitch(.playlistFiles, "M3U / M3U8 本地歌单导入导出", "同时开启增强版、本地音乐库和本地歌单。")
                .onChange(of: playlistFiles) { isOn in
                    if isOn {
                        if !settings.enhancedFeaturesEnabled { settings.enableEnhancedFeaturesFromEasterEgg() }
                        if !settings.localAudioLibraryEnabled { settings.localAudioLibraryEnabled = true }
                        if !settings.localPlaylistsEnabled { settings.localPlaylistsEnabled = true }
                    }
                }
        case .cue:
            HostSwitch(.cueImport, "CUE 单文件无损分轨导入", "同时开启增强版和本地音乐库，保留原文件。")
                .onChange(of: cueImport) { isOn in
                    if isOn {
                        if !settings.enhancedFeaturesEnabled { settings.enableEnhancedFeaturesFromEasterEgg() }
                        if !settings.localAudioLibraryEnabled { settings.localAudioLibraryEnabled = true }
                    }
                }
        case .podcast:
            HostSwitch(.podcastQueue, "长按网易云播客节目加入待播", "在播客详情页长按单期节目即可插队下一首。")
                .disabled(!podcasts)
        case .effects:
            Toggle(isOn: $studio.fxEnabled) {
                switchLabel("专业音效与均衡器 (EQ)", "控制均衡器和音效预设。")
            }
        case .gapless:
            // This build has no separate gapless switch: AutoMix off is the
            // gapless hand-over, so the two rows are one binding seen from
            // both sides.
            Toggle(isOn: Binding(
                get: { !settings.automixEnabled },
                set: { settings.automixEnabled = !$0 }
            )) {
                if settings.automixEnabled {
                    switchLabel("无间隙播放", "开启后会关闭 AutoMix。")
                } else {
                    Text("无间隙播放")
                }
            }
        case .autoMix:
            Toggle(isOn: $settings.automixEnabled) {
                if !settings.automixEnabled {
                    switchLabel("AutoMix 自动过渡", "开启后会关闭无间隙播放。")
                } else {
                    Text("AutoMix 自动过渡")
                }
            }
        case .verbatim:
            Toggle("经典歌词逐字高亮", isOn: $settings.verbatimLyrics)
        case .chorus:
            Toggle("高潮速听连播", isOn: $settings.chorusPreviewModeEnabled)
                .disabled(!settings.enhancedFeaturesEnabled)
        case .quickQuality:
            Toggle("音质快捷浮层", isOn: $quickQuality)
        case .qualitySizes:
            Toggle("显示音质对应的文件大小", isOn: $qualitySizes)
        case .splitQuality:
            Toggle("按网络分别设置音质", isOn: $splitQuality)
        case .autoQueryCustom:
            Toggle(isOn: $autoQueryCustom) {
                switchLabel("打开音源优选时查询自定义音源", "会向已启用的自定义源发送歌曲信息，可能消耗查询额度。")
            }
        case .customFallback:
            Toggle("自定义源未命中时回退原平台", isOn: $customFallback)
        case .liveClock:
            Toggle("系统播放进度跟随实时歌词", isOn: $liveClock)
        case .bufferRecovery:
            Toggle(isOn: $bufferRecovery) {
                switchLabel("连续卡顿时自动换源或降级", "触发次数与恢复策略在「音质与缓存」里设置。")
            }
        case .unifiedControls:
            Toggle(isOn: $unifiedControls) {
                switchLabel("统一播控", "迷你播放器与播放页共用同一套播放模式与播控逻辑。")
            }
        case .storageBudget:
            Toggle(isOn: $budget.policy.enabled) {
                switchLabel("启用总占用上限", "上限数值与计入分类在「存储空间」里设置。")
            }
        case .storageBudgetAuto:
            Toggle("超出上限时自动清理", isOn: $budget.policy.automatic)
                .disabled(!budget.policy.enabled)
        case .stems:
            Toggle("AI 本地分轨", isOn: $settings.aiStemsEnabled)
                .disabled(!settings.enhancedFeaturesEnabled)
        case .localMusic:
            Toggle("本地音乐库", isOn: $settings.localAudioLibraryEnabled)
                .disabled(!settings.enhancedFeaturesEnabled)
        case .playlists:
            Toggle("本地歌单", isOn: $settings.localPlaylistsEnabled)
                .disabled(!settings.enhancedFeaturesEnabled)
        case .merge:
            Toggle("跨平台融合收藏", isOn: $settings.mergedCollectionEnabled)
                .disabled(!settings.enhancedFeaturesEnabled)
        case .roaming:
            Toggle("聚合漫游", isOn: $settings.aggregateRoamingEnabled)
                .disabled(!settings.enhancedFeaturesEnabled)
        #if os(macOS)
        case .desktop:
            Toggle("桌面歌词", isOn: $settings.showDesktopLyrics)
        #else
        case .artwork:
            Toggle("锁屏全屏动态封面", isOn: $settings.lockScreenFullScreenArtworkEnabled)
        case .lockLyrics:
            Toggle("锁屏文字歌词", isOn: $settings.showLockScreenLyrics)
                .disabled(!settings.enhancedFeaturesEnabled)
        case .lockLeftStyle:
            Picker("锁屏左键样式", selection: $lockLeftStyle) {
                Text("红心 + 播放模式").tag("likeAndModeMenu")
                Text("仅播放模式").tag("modeCycleOnly")
                Text("仅红心").tag("likeOnly")
            }
            .onChange(of: lockLeftStyle) { _ in
                Task { @MainActor in NowPlayingManager.shared.reassertRemoteCommands() }
            }
        case .siri:
            HostSwitch(.shortcuts, "允许 Siri 和快捷指令控制播放")
        #endif
        }
    }

    private func switchLabel(_ title: String, _ detail: String) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(title)
            Text(detail).font(.caption).foregroundStyle(.secondary)
        }
    }
}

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
