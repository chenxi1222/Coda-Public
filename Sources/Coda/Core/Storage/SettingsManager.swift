import Combine
import SwiftUI

enum AudioQuality: String, CaseIterable, Identifiable, Codable {
    case standard
    case higher
    case exhigh
    case lossless
    case hires
    case jyeffect
    case sky
    case jymaster

    var id: String { rawValue }

    /// The one name every platform's tier is shown by. A platform's own
    /// product name (超清母带, 蝰蛇全景声…) is only added beside it, through
    /// `brandName(_:)`, so one platform's brand never names another's file.
    var displayName: String {
        switch self {
        case .standard: return String(localized: "标准")
        case .higher: return String(localized: "较高")
        case .exhigh: return String(localized: "极高")
        case .lossless: return String(localized: "无损")
        case .hires: return "Hi-Res"
        case .jyeffect: return String(localized: "高清臻音")
        case .sky: return String(localized: "全景声")
        case .jymaster: return String(localized: "母带")
        }
    }

    /// The platform's own name for a tier the unified name covers for
    /// several different products; nil where the unified name is enough.
    func brandName(_ provider: MusicProvider) -> String? {
        switch (provider, self) {
        case (.netease, .jymaster): return String(localized: "超清母带")
        case (.netease, .sky): return String(localized: "沉浸环绕声")
        case (.kugou, .jymaster): return String(localized: "蝰蛇超清")
        case (.kugou, .sky): return String(localized: "蝰蛇全景声")
        default: return nil
        }
    }
}

/// Downloads come from custom sources, which offer the LX tiers.
enum DownloadQuality: String, CaseIterable, Identifiable {
    case followPlayback
    case standard
    case higher
    case exhigh
    case lossless
    case hires
    case master

    var id: String { rawValue }

    /// Nil follows the playback preference.
    var fixedQuality: AudioQuality? {
        switch self {
        case .followPlayback: return nil
        case .standard: return .standard
        case .higher: return .higher
        case .exhigh: return .exhigh
        case .lossless: return .lossless
        case .hires: return .hires
        case .master: return .jymaster
        }
    }

    var displayName: String {
        fixedQuality.map { AudioQualityOption.unifiedTitle(quality: $0) } ?? String(localized: "跟随播放音质")
    }

    static var fixedChoices: [DownloadQuality] { allCases.filter { $0 != .followPlayback } }
}

enum AppAppearance: String, CaseIterable, Identifiable {
    case auto, light, dark

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .auto: return String(localized: "跟随系统")
        case .light: return String(localized: "浅色")
        case .dark: return String(localized: "深色")
        }
    }

    var colorScheme: ColorScheme? {
        switch self {
        case .auto: return nil
        case .light: return .light
        case .dark: return .dark
        }
    }
}

/// What to show above Japanese lyrics.
enum LyricsAnnotation: String, CaseIterable, Identifiable {
    case off
    case romaji
    case furigana

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .off: return String(localized: "关闭")
        case .romaji: return String(localized: "罗马音")
        case .furigana: return String(localized: "汉字读音")
        }
    }
}

/// Where playback looks for a stream once nothing local plays.
enum PlaybackSourceMode: String, CaseIterable, Identifiable, Sendable {
    /// The platforms' own interfaces and the custom sources, asked at once.
    case auto
    /// Only the platforms' own interfaces.
    case official
    /// Only the imported custom sources.
    case custom

    var id: String { rawValue }

    var title: String {
        switch self {
        case .auto: return String(localized: "自动")
        case .official: return String(localized: "官方")
        case .custom: return String(localized: "自定义")
        }
    }

    var summary: String {
        switch self {
        case .auto: return String(localized: "同时查询所有已启用平台的官方接口与自定义音源，最先返回且满足期望音质的音源用于播放。")
        case .official: return String(localized: "同时查询所有已启用平台的官方接口（含登录与游客状态），最先返回且满足期望音质的平台用于播放。")
        case .custom: return String(localized: "只使用已启用的自定义音源，所有歌曲都从自定义音源获取。")
        }
    }

    var usesOfficial: Bool { self != .custom }
    var usesCustom: Bool { self != .official }
}

/// One stop on the expected-quality slider. Spatial audio is a separate
/// switch, since it is a different mix rather than a higher tier.
enum PlaybackQualityLevel: String, CaseIterable, Identifiable, Sendable {
    case standard, higher, exhigh, lossless, hires, master, highest

    var id: String { rawValue }

    var title: String {
        switch self {
        case .standard: return String(localized: "标准")
        case .higher: return String(localized: "较高")
        case .exhigh: return String(localized: "极高")
        case .lossless: return String(localized: "无损")
        case .hires: return String(localized: "Hi-Res")
        case .master: return String(localized: "母带")
        case .highest: return String(localized: "最高")
        }
    }

    /// What the stop asks for, for the label under the slider.
    var detail: String {
        switch self {
        case .standard: return String(localized: "128 kbps")
        case .higher: return String(localized: "192 kbps")
        case .exhigh: return String(localized: "320 kbps")
        case .lossless: return String(localized: "16 bit / 44.1 kHz")
        case .hires: return String(localized: "24 bit 及以上")
        case .master: return String(localized: "母带音质，没有时取最好的一档")
        case .highest: return String(localized: "取能播放的最高一档")
        }
    }

    /// The fixed tier, or nil for "always the highest".
    var quality: AudioQuality? {
        switch self {
        case .standard: return .standard
        case .higher: return .higher
        case .exhigh: return .exhigh
        case .lossless: return .lossless
        case .hires: return .hires
        case .master: return .jymaster
        case .highest: return nil
        }
    }

    init(quality: AudioQuality, alwaysHighest: Bool) {
        if alwaysHighest { self = .highest; return }
        switch quality {
        case .standard: self = .standard
        case .higher: self = .higher
        case .exhigh: self = .exhigh
        case .lossless: self = .lossless
        case .hires, .jyeffect, .sky: self = .hires
        case .jymaster: self = .master
        }
    }
}

/// Visual style of the chorus highlight overlay on the Now Playing progress scrubber.
enum ChorusHighlightStyle: String, CaseIterable, Identifiable, Sendable {
    case classicRed
    case subtleGray
    case startMarkerOnly
    case hidden

    var id: String { rawValue }

    var title: String {
        switch self {
        case .classicRed: return "经典红（高亮区间 + 起跳点）"
        case .subtleGray: return "低调灰白（半透明区间 + 白点）"
        case .startMarkerOnly: return "仅起跳点（极简小白点）"
        case .hidden: return "隐藏高潮进度标记"
        }
    }
}

/// Cover art transition style when switching tracks (1:1 Heartbeat Ripple & Ripple 2.0).
enum CoverTransitionStyle: String, CaseIterable, Identifiable, Sendable {
    case normal
    case ripple
    case ripple2

    var id: String { rawValue }

    var title: String {
        switch self {
        case .normal: return "默认"
        case .ripple: return "水波纹"
        case .ripple2: return "水波纹 2.0（自定义参数）"
        }
    }
}

/// Strategy used when automatic stall recovery switches playback for the current track.
enum PlaybackStallSwitchStrategy: String, CaseIterable, Identifiable, Sendable {
    /// Prefer the highest playable tier from another available source; fall back
    /// to a lower tier on the current source when no other source is available.
    case switchSourceFirst
    /// Prefer stepping down to the highest lower bitrate tier on the current source;
    /// switch to another available source once the current source hits its lowest tier.
    case downgradeCurrentFirst

    var id: String { rawValue }

    var title: String {
        switch self {
        case .switchSourceFirst: return String(localized: "优先切换其他音源最高音质")
        case .downgradeCurrentFirst: return String(localized: "优先当前音源降级")
        }
    }

    var detail: String {
        switch self {
        case .switchSourceFirst:
            return String(localized: "先找其他可用音源的最高音质；无其他可用音源时，再回退到当前音源更低一档")
        case .downgradeCurrentFirst:
            return String(localized: "先降至当前音源更低一档；已是最低档时，再切换到其他可用音源")
        }
    }
}

/// Where live synced lyrics are injected into Now Playing metadata
/// (Lock Screen / Dynamic Island title or artist field). Name kept from the
/// enhanced build, where the same mode also drove car Bluetooth lyrics.
enum CarBluetoothLyricsMode: String, CaseIterable, Identifiable {
    case title
    case artist

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .title: return String(localized: "歌名栏（推荐，兼容多数车机）")
        case .artist: return String(localized: "歌手栏（保留原歌名）")
        }
    }
}

/// User-assigned or auto-inferred category for a connected Bluetooth audio device.
enum BluetoothDeviceKind: String, CaseIterable, Identifiable, Codable, Sendable {
    case car
    case headphones

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .car: return String(localized: "车载蓝牙 / 车机")
        case .headphones: return String(localized: "耳机 / 音箱")
        }
    }

    var shortBadge: String {
        switch self {
        case .car: return "🚗 车载"
        case .headphones: return "🎧 耳机"
        }
    }

    var systemImage: String {
        switch self {
        case .car: return "car.fill"
        case .headphones: return "airpodspro"
        }
    }
}

/// Policy controlling whether connecting Bluetooth auto-opens Driving Mode.
enum BluetoothDrivingTriggerMode: String, CaseIterable, Identifiable, Codable, Sendable {
    case carDevicesOnly
    case allBluetooth
    case manualOnly

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .carDevicesOnly: return String(localized: "仅已标记的车载蓝牙自动弹出（推荐）")
        case .allBluetooth: return String(localized: "所有蓝牙设备连接时自动弹出")
        case .manualOnly: return String(localized: "关闭自动弹出（仅手动点 🚗 进入）")
        }
    }

    var shortTitle: String {
        switch self {
        case .carDevicesOnly: return String(localized: "仅车载蓝牙")
        case .allBluetooth: return String(localized: "全部蓝牙")
        case .manualOnly: return String(localized: "仅手动切换")
        }
    }
}

/// Pure, deterministic classifier for distinguishing car head units from headphones/speakers.
enum BluetoothDeviceClassifier {
    private static let headphoneKeywords: [String] = [
        "airpods", "beats", "earpods", "buds", "freebuds", "enco", "wh-1000", "wf-1000",
        "bose", "qc35", "qc45", "quietcomfort", "sony", "sennheiser", "headphone", "headset",
        "earphone", "earbud", "marshall", "jbl", "homepod", "speaker", "soundbar", "pod",
        "耳机", "音箱", "音响", "小爱", "天猫精灵"
    ]

    private static let carKeywords: [String] = [
        "car", "carplay", "mycar", "bmw", "benz", "mercedes", "audi", "tesla", "byd",
        "nio", "xpeng", "lixiang", "li auto", "zeekr", "xiaomi su7", "su7", "huawei",
        "hicar", "toyota", "honda", "nissan", "volkswagen", "vw ", "mazda", "ford",
        "porsche", "lexus", "volvo", "geely", "changan", "haval", "lynk", "sync",
        "handsfree", "hands-free", "mbux", "idrive", "uconnect", "mygig", "car_bt",
        "车载", "汽车", "车机", "比亚迪", "理想", "蔚来", "小鹏", "问界", "极氪", "奔驰", "宝马", "奥迪", "特斯拉"
    ]

    static func inferKind(name: String, isCarAudioPort: Bool) -> BluetoothDeviceKind {
        if isCarAudioPort { return .car }
        let normalized = name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !normalized.isEmpty else { return .headphones }
        if headphoneKeywords.contains(where: { normalized.contains($0) }) {
            return .headphones
        }
        if carKeywords.contains(where: { normalized.contains($0) }) {
            return .car
        }
        return .headphones
    }

    static func effectiveKind(
        deviceName: String,
        isCarAudioPort: Bool,
        overrides: [String: BluetoothDeviceKind]
    ) -> BluetoothDeviceKind {
        let trimmed = deviceName.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty, let explicit = overrides[trimmed] {
            return explicit
        }
        return inferKind(name: trimmed, isCarAudioPort: isCarAudioPort)
    }

    static func shouldAutoEnterDrivingMode(
        enhancedFeaturesEnabled: Bool,
        triggerMode: BluetoothDrivingTriggerMode,
        isBluetoothOrCarConnected: Bool,
        deviceKind: BluetoothDeviceKind,
        dismissedSessionKey: String?,
        currentSessionKey: String?
    ) -> Bool {
        guard enhancedFeaturesEnabled, isBluetoothOrCarConnected else { return false }
        if let currentSessionKey, !currentSessionKey.isEmpty, dismissedSessionKey == currentSessionKey {
            return false
        }
        switch triggerMode {
        case .manualOnly:
            return false
        case .allBluetooth:
            return true
        case .carDevicesOnly:
            return deviceKind == .car
        }
    }
}

/// Pure hysteresis state machine deciding whether the 3-tap version easter egg
/// in Settings › 关于 unlocks or restores Enhanced Studio Mode.
struct VanillaModeEasterEggTracker {
    static let requiredTaps = 3
    static let windowSeconds: TimeInterval = 2.5

    private(set) var tapTimestamps: [Date] = []

    mutating func registerTap(at now: Date = Date()) -> Bool {
        tapTimestamps = tapTimestamps.filter { now.timeIntervalSince($0) <= Self.windowSeconds }
        tapTimestamps.append(now)
        if tapTimestamps.count >= Self.requiredTaps {
            tapTimestamps.removeAll()
            return true
        }
        return false
    }

    mutating func reset() {
        tapTimestamps.removeAll()
    }
}

@MainActor
final class SettingsManager: ObservableObject {
    static let shared = SettingsManager()

    /// Internal rather than private: `AudioCache` reads its own limit straight
    /// from `UserDefaults` before any settings object exists, and must spell
    /// the key the same way.
    enum Keys {
        static let quality = "settings.audioQuality"
        static let highestQuality = "settings.alwaysHighestAudioQuality"
        static let preferSpatialAudio = "settings.preferSpatialAudio"
        static let stallAutoSwitchEnabled = "settings.stallAutoSwitchEnabled"
        static let stallAutoSwitchThreshold = "settings.stallAutoSwitchThreshold"
        static let stallAutoSwitchStrategy = "settings.stallAutoSwitchStrategy"
        static let autoPreferSource = "settings.autoPreferSource"  // replaced by `sourceMode`
        static let sourceMode = "settings.playbackSourceMode"
        static let wifiQuality = "settings.wifiPlaybackQuality"
        static let cellularQuality = "settings.cellularPlaybackQuality"
        static let downloadQuality = "settings.downloadQuality"
        static let unifiedMP3Download = "settings.unifiedMP3Download"
        static let autoSkipUnplayableInBackground = "settings.autoSkipUnplayableInBackground"
        static let backgroundTransitionKeepAlive = "settings.backgroundTransitionKeepAlive"
        static let directLikeToTrackPlatform = "settings.directLikeToTrackPlatform"
        static let preferOriginPlatformSource = "settings.preferOriginPlatformSource"
        static let wifiPrefetchCount = "settings.wifiPrefetchCount"
        static let cellularPrefetchCount = "settings.cellularPrefetchCount"
        static let appearance = "settings.appearance"
        static let showTranslation = "settings.showLyricsTranslation"
        static let showRomaji = "settings.showLyricsRomaji"  // migrated to `annotation`
        static let annotation = "settings.lyricsAnnotation"
        static let verbatimLyrics = "settings.verbatimLyrics"
        static let fmMode = "settings.fmMode"
        /// Removed settings from older builds, deleted at launch.
        static let legacySourceKeys = ["settings.enableUnblock", "settings.enabledUnblockSources"]
        static let autoCheckUpdates = "settings.autoCheckUpdates"
        static let desktopLyrics = "settings.showDesktopLyrics"
        static let automix = "settings.automixEnabled"
        static let gaplessPlaybackEnabled = "settings.gaplessPlaybackEnabled"
        /// Removed with the old macOS AutoMix stack, deleted at launch.
        static let legacyAutoMixKeys = [
            "settings.automixTransitions", "settings.automixOrder",
            "settings.loudnessCompensation", "settings.audioCacheLimit",
        ]
        #if os(iOS)
        static let motionCover = "settings.motionCover"
        static let keepNowPlayingAwake = "settings.keepNowPlayingAwake"
        static let mixWithOtherApps = "settings.mixWithOtherApps"
        static let mixWithOtherAppsMigratedV3 = "settings.mixWithOtherAppsMigratedV3"
        static let showLockScreenLyrics = "settings.showLockScreenLyrics"
        static let shakeToRotate = "settings.shakeToRotate"
        #endif
        static let motionCoverFallbackBreathingEnabled = "settings.motionCoverFallbackBreathingEnabled"
        static let motionCoverDataSaverEnabled = "settings.motionCoverDataSaverEnabled"
        static let desktopLyricsCentered = "settings.desktopLyricsCentered"
        static let wideCoverFlowEnabled = "settings.wideCoverFlowEnabled"
        static let mainWindowAmbientBackground = "settings.showMainWindowAmbientBackground"
        static let mainWindowAmbientBackgroundIntensity = "settings.mainWindowAmbientBackgroundIntensity"
        static let enableAudioCache = "settings.enableAudioCache"
        static let crossPlatformCacheReuseEnabled = "settings.crossPlatformCacheReuseEnabled"
        static let customAudioSourceOrderEnabled = "settings.customAudioSourceOrderEnabled"
        static let audioSourceOrder = "settings.audioSourceOrder"
        static let disabledAudioSourcePlatforms = "settings.disabledAudioSourcePlatforms"
        static let customLyricsSourceOrderEnabled = "settings.customLyricsSourceOrderEnabled"
        static let lyricsSourceOrder = "settings.lyricsSourceOrder"
        static let disabledLyricsSources = "settings.disabledLyricsSources"
        static let alphabetIndexBarEnabled = "settings.alphabetIndexBarEnabled"
        static let artistBioAndLatestReleaseEnabled = "settings.artistBioAndLatestReleaseEnabled"
        static let audioCacheSizeMB = "settings.audioCacheSizeMB"
        static let audioCacheAutomatic = "settings.audioCacheAutomatic"
        static let storageLimitIncludedCategories = "settings.storageLimitIncludedCategories"
        static let syncLikeToAllSignedInPlatforms = "settings.syncLikeToAllSignedInPlatforms"
        static let chorusPreviewModeEnabled = "settings.chorusPreviewModeEnabled"
        static let chorusPreviewDurationSeconds = "settings.chorusPreviewDurationSeconds"
        static let chorusPreviewScope = "settings.chorusPreviewScope"
        static let chorusHighlightStyle = "settings.chorusHighlightStyle"
        static let equalizerFeature = "settings.equalizerFeatureEnabled"
        static let aiStemsEnabled = "settings.aiStemsEnabled"
        static let aiStemsFloatingButtonEnabled = "settings.aiStemsFloatingButtonEnabled"
        static let coverTransitionStyle = "settings.coverTransitionStyle"
        static let coverRippleTransitionEnabled = "settings.coverRippleTransitionEnabled"
        static let localAudioLibraryEnabled = "settings.localAudioLibraryEnabled"
        static let ripple2Strength = "settings.ripple2Strength"
        static let ripple2Density = "settings.ripple2Density"
        static let ripple2Duration = "settings.ripple2Duration"
        static let ripple2Softness = "settings.ripple2Softness"
        static let aggregateRoamingEnabled = "settings.aggregateRoamingEnabled"
        static let aggregateRoamingProviders = "settings.aggregateRoamingProviders"
        static let aggregateRoamingModes = "settings.aggregateRoamingModes"
        static let aggregateRoamingSelections = "settings.aggregateRoamingSelections"
        static let aggregateRoamingWeights = "settings.aggregateRoamingWeights"
        static let aggregateRoamingTasteBoostEnabled = "settings.aggregateRoamingTasteBoostEnabled"
        static let lowPowerMode = "settings.lowPowerMode"
        static let preferHighestQualityOverSpeed = "settings.preferHighestQualityOverSpeed"
        static let embedAudioMetadataOnDownload = "settings.embedAudioMetadataOnDownload"
        static let enhancedFeaturesEnabled = "settings.enhancedFeaturesEnabled"
        static let enhancedEasterEggUnlocked = "settings.enhancedEasterEggUnlocked"
        static let autoResumeOnHeadphonesReconnect = "settings.autoResumeOnHeadphonesReconnect"
        static let autoPlayOnLaunchEnabled = "settings.autoPlayOnLaunchEnabled"
        static let playerActionBarItems = "settings.playerActionBarItems"
        static let titleMarqueeEnabled = "settings.titleMarqueeEnabled"
        static let bluetoothDrivingTriggerMode = "settings.bluetoothDrivingTriggerMode"
        static let bluetoothDeviceClassifications = "settings.bluetoothDeviceClassifications"
        static let knownBluetoothDevices = "settings.knownBluetoothDevices"
        static let autoDrivingModeOnBluetooth = "settings.autoDrivingModeOnBluetooth"
        static let drivingModeHideLyrics = "settings.drivingModeHideLyrics"
        static let drivingModeKeepAwake = "settings.drivingModeKeepAwake"
        static let carPlayNowPlayingLyricsEnabled = "settings.carPlayNowPlayingLyricsEnabled"
        static let carPlayDynamicLyricsPromptEnabled = "settings.carPlayDynamicLyricsPromptEnabled"
        static let enforceBluetoothCarControl = "settings.enforceBluetoothCarControl"
        static let bluetoothDeviceLyricsEnabled = "settings.bluetoothDeviceLyricsEnabled"
        static let carBluetoothLyricsEnabled = "settings.carBluetoothLyricsEnabled"
        static let carBluetoothLyricsMode = "settings.carBluetoothLyricsMode"
        static let carLyricOffset = "settings.carLyricOffset"
        static let lockScreenFullScreenArtworkEnabled = "settings.lockScreenFullScreenArtworkEnabled"
        static let lockScreenFaceFramingEnabled = "settings.lockScreenFaceFramingEnabled"
        static let detailMotionCoversEnabled = "settings.detailMotionCoversEnabled"
        static let duetLyricsRightAligned = "settings.duetLyricsRightAligned"
        static let compactIPhoneTrackSubtitle = "settings.compactIPhoneTrackSubtitle"
        static let lyricsTapMiniCoverReturnsToCover = "settings.lyricsTapMiniCoverReturnsToCover"
        static let lockPortraitLyricsControls = "settings.lockPortraitLyricsControls"
        static let lyricsAutoFullscreenSeconds = "settings.lyricsAutoFullscreenSeconds"
        static let dynamicIslandPullDownEnabled = "settings.dynamicIslandPullDownEnabled"
        static let listeningStatsEnabled = "settings.listeningStatsEnabled"
        static let volumeSyncMigratedV164 = "settings.volumeSyncMigratedV164"
        static let tapArtworkToToggleLyrics = "settings.tapArtworkToToggleLyrics"
        static let hiddenLibraryPlaylistIDs = "settings.hiddenLibraryPlaylistIDs"
        static let hiddenLibraryPodcastIDs = "settings.hiddenLibraryPodcastIDs"
        static let reportPosterAuthorName = "settings.reportPosterAuthorName"
        // MARK: 歌单/曲库/首页（mihua17 v1.5.1）
        static let compactFeaturedCards = "settings.compactFeaturedCards"
        static let featuredCardOrder = "settings.featuredCardOrder"
        static let collapsedLibraryProviders = "settings.collapsedLibraryProviders"
        static let mergedCollectionEnabled = "settings.mergedCollectionEnabled"
        static let mergedCollectionIncludeAllLiked = "settings.mergedCollectionIncludeAllLiked"
        static let mergedCollectionDedupSameSong = "settings.mergedCollectionDedupSameSong"
        static let mergedCollectionSortMode = "settings.mergedCollectionSortMode"
        static let localPlaylistsEnabled = "settings.localPlaylistsEnabled"
        static let homeSnapshotCacheEnabled = "settings.homeSnapshotCacheEnabled"
        static let showRecentCollectionsSection = "settings.showRecentCollectionsSection"
        static let showLibraryPlaylistsSection = "settings.showLibraryPlaylistsSection"
        static let showLibraryPodcastsSection = "settings.showLibraryPodcastsSection"
        static let showLibraryAlbumsSection = "settings.showLibraryAlbumsSection"
        static let hideHomePlaylistsAndRadios = "settings.hideHomePlaylistsAndRadios"
    }

    /// The tier the current network asks for. Set by the network's slider;
    /// a direct change (picking a tier while playing) becomes that slider's value.
    @Published var audioQuality: AudioQuality {
        didSet {
            RunLog.setting("播放音质", oldValue, audioQuality)
            UserDefaults.standard.set(audioQuality.rawValue, forKey: Keys.quality)
            if oldValue != audioQuality { AudioCache.invalidateBestOffers() }
            storeActiveLevel()
        }
    }

    @Published var alwaysHighestAudioQuality: Bool {
        didSet {
            RunLog.setting("始终最高音质", oldValue, alwaysHighestAudioQuality)
            UserDefaults.standard.set(alwaysHighestAudioQuality, forKey: Keys.highestQuality)
            if oldValue != alwaysHighestAudioQuality { AudioCache.invalidateBestOffers() }
            storeActiveLevel()
        }
    }

    /// Expected quality on Wi-Fi and wired networks.
    @Published var wifiPlaybackQuality: PlaybackQualityLevel {
        didSet {
            RunLog.setting("Wi-Fi 播放音质", oldValue, wifiPlaybackQuality)
            UserDefaults.standard.set(wifiPlaybackQuality.rawValue, forKey: Keys.wifiQuality)
            if !usesCellularQuality, !isApplyingLevel { applyActiveLevel() }
        }
    }

    /// Expected quality on cellular, a personal hotspot or Low Data Mode.
    @Published var cellularPlaybackQuality: PlaybackQualityLevel {
        didSet {
            RunLog.setting("蜂窝网络播放音质", oldValue, cellularPlaybackQuality)
            UserDefaults.standard.set(cellularPlaybackQuality.rawValue, forKey: Keys.cellularQuality)
            if usesCellularQuality, !isApplyingLevel { applyActiveLevel() }
        }
    }

    /// Whether the current network is metered, so the cellular slider applies.
    @Published private(set) var usesCellularQuality = false

    /// Asks for the spatial mix (Dolby Atmos and the like) first, whatever
    /// the slider says, and plays the slider's tier when a song has none.
    @Published var preferSpatialAudio: Bool {
        didSet { RunLog.setting("优先空间音频", oldValue, preferSpatialAudio); UserDefaults.standard.set(preferSpatialAudio, forKey: Keys.preferSpatialAudio); if oldValue != preferSpatialAudio { AudioCache.invalidateBestOffers() } }
    }

    nonisolated static let stallAutoSwitchThresholdRange = 2...5

    /// Automatically switches source or downgrades quality for the current track
    /// when repeated mid-playback rebuffering occurs. Disabled by default.
    @Published var stallAutoSwitchEnabled: Bool {
        didSet {
            RunLog.setting("卡顿自动换源", oldValue, stallAutoSwitchEnabled)
            UserDefaults.standard.set(stallAutoSwitchEnabled, forKey: Keys.stallAutoSwitchEnabled)
        }
    }

    /// Number of mid-playback rebuffers within 30 seconds required to trigger
    /// automatic source switching (2...5, default 3).
    @Published var stallAutoSwitchThreshold: Int {
        didSet {
            let clamped = min(max(stallAutoSwitchThreshold, Self.stallAutoSwitchThresholdRange.lowerBound),
                              Self.stallAutoSwitchThresholdRange.upperBound)
            if stallAutoSwitchThreshold != clamped {
                stallAutoSwitchThreshold = clamped
                return
            }
            RunLog.setting("连续卡顿触发次数", oldValue, stallAutoSwitchThreshold)
            UserDefaults.standard.set(stallAutoSwitchThreshold, forKey: Keys.stallAutoSwitchThreshold)
        }
    }

    /// Fallback ordering when stall auto-switch triggers for the current track.
    @Published var stallAutoSwitchStrategy: PlaybackStallSwitchStrategy {
        didSet {
            RunLog.setting("卡顿切换策略", oldValue, stallAutoSwitchStrategy)
            UserDefaults.standard.set(stallAutoSwitchStrategy.rawValue, forKey: Keys.stallAutoSwitchStrategy)
        }
    }

    @Published var playbackSourceMode: PlaybackSourceMode {
        didSet { RunLog.setting("音源模式", oldValue, playbackSourceMode); UserDefaults.standard.set(playbackSourceMode.rawValue, forKey: Keys.sourceMode); if oldValue != playbackSourceMode { AudioCache.invalidateBestOffers() } }
    }

    private var isApplyingLevel = false

    var activePlaybackQuality: PlaybackQualityLevel {
        usesCellularQuality ? cellularPlaybackQuality : wifiPlaybackQuality
    }

    /// Set once the first network report has arrived; until then the Wi-Fi
    /// slider is assumed.
    private var knowsNetwork = false

    /// Follows the network the device is on: the matching slider becomes the
    /// playback preference. The first report always applies, since the tier
    /// restored from the last session may belong to the other network.
    func updateNetwork(metered: Bool) {
        guard !knowsNetwork || metered != usesCellularQuality else { return }
        let previous = activePlaybackQuality
        knowsNetwork = true
        usesCellularQuality = metered
        applyActiveLevel()
        let level = activePlaybackQuality
        RunLog.info(.settings, "当前网络：\(metered ? "蜂窝/计费网络" : "Wi-Fi/常规网络")，期望音质 \(level.title)")
        if level != previous { networkQualityChanged.send(level) }
    }

    /// The expected tier changed because the device moved to another kind of
    /// network; the player moves the song that is playing to it.
    let networkQualityChanged = PassthroughSubject<PlaybackQualityLevel, Never>()

    private func applyActiveLevel() {
        let level = activePlaybackQuality
        isApplyingLevel = true
        defer { isApplyingLevel = false }
        if let quality = level.quality {
            if alwaysHighestAudioQuality { alwaysHighestAudioQuality = false }
            if audioQuality != quality { audioQuality = quality }
        } else if !alwaysHighestAudioQuality {
            alwaysHighestAudioQuality = true
        }
    }

    private func storeActiveLevel() {
        guard !isApplyingLevel else { return }
        let level = PlaybackQualityLevel(quality: audioQuality, alwaysHighest: alwaysHighestAudioQuality)
        isApplyingLevel = true
        defer { isApplyingLevel = false }
        if usesCellularQuality {
            if cellularPlaybackQuality != level { cellularPlaybackQuality = level }
        } else if wifiPlaybackQuality != level {
            wifiPlaybackQuality = level
        }
    }

    var preferredPlaybackQuality: AudioQuality {
        alwaysHighestAudioQuality ? .jymaster : audioQuality
    }

    /// Kept per device: what fits one device's storage may not fit another's.
    @Published var downloadQuality: DownloadQuality {
        didSet { RunLog.setting("下载音质", oldValue, downloadQuality); UserDefaults.standard.set(downloadQuality.rawValue, forKey: Keys.downloadQuality) }
    }

    /// Unifies user downloads to MP3 (320k / 128k) for smaller files and universal compatibility.
    @Published var unifiedMP3Download: Bool {
        didSet { RunLog.setting("统一 MP3 下载", oldValue, unifiedMP3Download); UserDefaults.standard.set(unifiedMP3Download, forKey: Keys.unifiedMP3Download) }
    }

    /// The level new downloads request. When `unifiedMP3Download` is enabled, requests MP3 tiers;
    /// otherwise following playback maps "always highest" to the best tier a
    /// custom source can serve.
    var preferredDownloadQuality: AudioQuality {
        if unifiedMP3Download {
            return downloadQuality == .standard ? .standard : .exhigh
        }
        if let fixed = downloadQuality.fixedQuality { return fixed }
        return alwaysHighestAudioQuality ? .hires : audioQuality
    }

    static let audioCacheSizeRangeMB = 100...10_000
    static let audioCacheSizeStepMB = 100

    /// Use locally stored audio files before resolving a remote source and
    /// retain completed remote playback for future requests.
    @Published var enableAudioCache: Bool {
        didSet { RunLog.setting("歌曲缓存", oldValue, enableAudioCache); UserDefaults.standard.set(enableAudioCache, forKey: Keys.enableAudioCache) }
    }

    /// Reuses cached or downloaded audio across different platforms when title, artist, album, version and duration match.
    @Published var crossPlatformCacheReuseEnabled: Bool {
        didSet {
            RunLog.setting("跨平台音频缓存与下载复用", oldValue, crossPlatformCacheReuseEnabled)
            UserDefaults.standard.set(crossPlatformCacheReuseEnabled, forKey: Keys.crossPlatformCacheReuseEnabled)
        }
    }

    /// Enables custom drag-reordered priority and per-source switches for official platforms & custom audio sources.
    @Published var customAudioSourceOrderEnabled: Bool {
        didSet {
            RunLog.setting("自定义音源优选顺序", oldValue, customAudioSourceOrderEnabled)
            UserDefaults.standard.set(customAudioSourceOrderEnabled, forKey: Keys.customAudioSourceOrderEnabled)
            AudioCache.invalidateBestOffers()
        }
    }

    /// Unified priority order (`platform:<rawValue>` / `custom:<id>`) used when `customAudioSourceOrderEnabled` is true.
    @Published var audioSourceOrder: [String] {
        didSet {
            UserDefaults.standard.set(audioSourceOrder, forKey: Keys.audioSourceOrder)
            AudioCache.invalidateBestOffers()
        }
    }

    /// Official platform rawValues disabled as audio playback sources (browsing unaffected).
    @Published var disabledAudioSourcePlatforms: Set<String> {
        didSet {
            UserDefaults.standard.set(Array(disabledAudioSourcePlatforms).sorted(), forKey: Keys.disabledAudioSourcePlatforms)
            AudioCache.invalidateBestOffers()
        }
    }

    /// Enables custom drag-reordered priority and per-source switches for automatic lyrics matching.
    @Published var customLyricsSourceOrderEnabled: Bool {
        didSet {
            RunLog.setting("自定义歌词优选顺序", oldValue, customLyricsSourceOrderEnabled)
            UserDefaults.standard.set(customLyricsSourceOrderEnabled, forKey: Keys.customLyricsSourceOrderEnabled)
            Task { await LyricsSelectionCache.shared.clear() }
        }
    }

    /// Ordered `LyricsSource.rawValue` list used when `customLyricsSourceOrderEnabled` is true.
    @Published var lyricsSourceOrder: [String] {
        didSet {
            UserDefaults.standard.set(lyricsSourceOrder, forKey: Keys.lyricsSourceOrder)
            Task { await LyricsSelectionCache.shared.clear() }
        }
    }

    /// Disabled `LyricsSource.rawValue` set for automatic lyrics lookup.
    @Published var disabledLyricsSources: Set<String> {
        didSet {
            UserDefaults.standard.set(Array(disabledLyricsSources).sorted(), forKey: Keys.disabledLyricsSources)
            Task { await LyricsSelectionCache.shared.clear() }
        }
    }

    /// Shows the A-Z quick alphabet index scrubber along the trailing edge of sorted song lists.
    @Published var alphabetIndexBarEnabled: Bool {
        didSet {
            RunLog.setting("列表右侧 A-Z 字母索引栏", oldValue, alphabetIndexBarEnabled)
            UserDefaults.standard.set(alphabetIndexBarEnabled, forKey: Keys.alphabetIndexBarEnabled)
        }
    }

    /// Shows the Artist biography sheet entry and the Latest Release card on Artist detail pages.
    @Published var artistBioAndLatestReleaseEnabled: Bool {
        didSet {
            RunLog.setting("歌手简介与最新发布卡片", oldValue, artistBioAndLatestReleaseEnabled)
            UserDefaults.standard.set(artistBioAndLatestReleaseEnabled, forKey: Keys.artistBioAndLatestReleaseEnabled)
        }
    }

    func isAudioSourcePlatformEnabled(_ provider: MusicProvider) -> Bool {
        guard customAudioSourceOrderEnabled else { return true }
        return !disabledAudioSourcePlatforms.contains(provider.rawValue)
    }

    func setAudioSourcePlatformEnabled(_ provider: MusicProvider, enabled: Bool) {
        if enabled {
            disabledAudioSourcePlatforms.remove(provider.rawValue)
        } else {
            disabledAudioSourcePlatforms.insert(provider.rawValue)
        }
    }

    func resolvedAudioSourceKeys(platforms: [MusicProvider], customSources: [CustomSource]) -> [String] {
        let defaultKeys = platforms.map(AudioSourcePreferenceKey.platform)
            + customSources.map { AudioSourcePreferenceKey.custom($0.id) }
        guard customAudioSourceOrderEnabled else { return defaultKeys }
        let valid = Set(defaultKeys)
        var ordered: [String] = []
        var seen = Set<String>()
        for key in audioSourceOrder where valid.contains(key) && seen.insert(key).inserted {
            ordered.append(key)
        }
        for key in defaultKeys where seen.insert(key).inserted {
            ordered.append(key)
        }
        return ordered
    }

    func resetAudioSourcePreferences() {
        audioSourceOrder = []
        disabledAudioSourcePlatforms = []
    }

    func isLyricsSourceEnabled(_ source: LyricsSource) -> Bool {
        guard customLyricsSourceOrderEnabled else { return true }
        return !disabledLyricsSources.contains(source.rawValue)
    }

    @discardableResult
    func setLyricsSourceEnabled(
        _ source: LyricsSource,
        enabled: Bool,
        active: [LyricsSource]? = nil
    ) -> Bool {
        if enabled {
            disabledLyricsSources.remove(source.rawValue)
            return true
        }
        let pool = active ?? LyricsSource.activeProviders
        let remainingEnabled = pool.filter { candidate in
            candidate != source && !disabledLyricsSources.contains(candidate.rawValue)
        }
        guard !remainingEnabled.isEmpty else {
            return false
        }
        disabledLyricsSources.insert(source.rawValue)
        return true
    }

    func resolvedLyricsSources(active: [LyricsSource]) -> [LyricsSource] {
        guard customLyricsSourceOrderEnabled else { return active }
        let byRaw = Dictionary(uniqueKeysWithValues: active.map { ($0.rawValue, $0) })
        var ordered: [LyricsSource] = []
        var seen = Set<LyricsSource>()
        for raw in lyricsSourceOrder {
            if let source = byRaw[raw], seen.insert(source).inserted {
                ordered.append(source)
            }
        }
        for source in active where seen.insert(source).inserted {
            ordered.append(source)
        }
        return ordered
    }

    func resetLyricsSourcePreferences() {
        lyricsSourceOrder = []
        disabledLyricsSources = []
    }

    /// Size the song cache from the device's free space instead of
    /// `audioCacheSizeMB`; see `AutomaticCacheLimit`.
    @Published var audioCacheAutomatic: Bool {
        didSet { RunLog.setting("自动缓存上限", oldValue, audioCacheAutomatic); UserDefaults.standard.set(audioCacheAutomatic, forKey: Keys.audioCacheAutomatic) }
    }

    static func normalizedAudioCacheSizeMB(_ value: Int) -> Int {
        let boundedValue = min(
            max(value, audioCacheSizeRangeMB.lowerBound),
            audioCacheSizeRangeMB.upperBound
        )
        let distanceFromLowerBound = boundedValue - audioCacheSizeRangeMB.lowerBound
        return audioCacheSizeRangeMB.lowerBound
            + Int((Double(distanceFromLowerBound) / Double(audioCacheSizeStepMB)).rounded())
                * audioCacheSizeStepMB
    }

    @Published var audioCacheSizeMB: Int {
        didSet {
            let normalizedValue = Self.normalizedAudioCacheSizeMB(audioCacheSizeMB)
            guard normalizedValue == audioCacheSizeMB else {
                audioCacheSizeMB = normalizedValue
                return
            }
            RunLog.setting("总占用上限 (MB)", oldValue, audioCacheSizeMB)
            UserDefaults.standard.set(audioCacheSizeMB, forKey: Keys.audioCacheSizeMB)
        }
    }

    /// Categories counted toward the total storage limit check. Only checked categories
    /// with `isAutoEvictable == true` can ever be evicted automatically.
    @Published var storageLimitIncludedCategories: Set<StorageLimitCategory> {
        didSet {
            guard storageLimitIncludedCategories != oldValue else { return }
            let rawValues = storageLimitIncludedCategories.map(\.rawValue).sorted()
            UserDefaults.standard.set(rawValues, forKey: Keys.storageLimitIncludedCategories)
            RunLog.info(.settings, "总占用上限计入项：\(rawValues.isEmpty ? "无" : rawValues.joined(separator: ", "))")
        }
    }

    var hasAutoEvictableStorageLimitCategory: Bool {
        storageLimitIncludedCategories.contains(where: \.isAutoEvictable)
    }

    func setStorageLimitCategory(_ category: StorageLimitCategory, included: Bool) {
        var updated = storageLimitIncludedCategories
        if included {
            updated.insert(category)
        } else {
            updated.remove(category)
        }
        storageLimitIncludedCategories = updated
    }

    /// Loads persisted included categories; returns `StorageLimitCategory.defaultIncluded`
    /// when the key is absent (fresh install or upgrading from older builds).
    nonisolated static func loadStorageLimitIncludedCategories(
        from defaults: UserDefaults = .standard
    ) -> Set<StorageLimitCategory> {
        guard let rawValues = defaults.stringArray(forKey: Keys.storageLimitIncludedCategories) else {
            return StorageLimitCategory.defaultIncluded
        }
        return Set(rawValues.compactMap(StorageLimitCategory.init(rawValue:)))
    }

    /// Light, dark, or following the system. Per device: never taken from sync.
    @Published var appearance: AppAppearance {
        didSet { RunLog.setting("主题", oldValue, appearance); UserDefaults.standard.set(appearance.rawValue, forKey: Keys.appearance) }
    }


    @Published var showLyricsTranslation: Bool {
        didSet { RunLog.setting("歌词翻译", oldValue, showLyricsTranslation); UserDefaults.standard.set(showLyricsTranslation, forKey: Keys.showTranslation) }
    }

    /// Check for updates on launch. When off, no update sheet appears
    /// automatically; the user can still check manually (#42).
    @Published var autoCheckUpdates: Bool {
        didSet {
            RunLog.setting("自动检查更新", oldValue, autoCheckUpdates)
            UserDefaults.standard.set(autoCheckUpdates, forKey: Keys.autoCheckUpdates)
            #if os(macOS)
            UpdaterManager.shared.setAutomaticChecks(autoCheckUpdates)
            #endif
        }
    }

    /// Reading shown for Japanese lyrics: a romaji line above, furigana over
    /// the kanji, or nothing.
    @Published var lyricsAnnotation: LyricsAnnotation {
        didSet { RunLog.setting("日语歌词注音", oldValue, lyricsAnnotation); UserDefaults.standard.set(lyricsAnnotation.rawValue, forKey: Keys.annotation) }
    }

    /// Karaoke-style word-by-word highlighting when the song has verbatim
    /// (yrc) lyrics; falls back to line highlighting when it doesn't.
    @Published var verbatimLyrics: Bool {
        didSet { UserDefaults.standard.set(verbatimLyrics, forKey: Keys.verbatimLyrics) }
    }

    /// Floating desktop lyrics window (LyricsX-style).
    @Published var showDesktopLyrics: Bool {
        didSet { RunLog.setting("桌面歌词", oldValue, showDesktopLyrics); UserDefaults.standard.set(showDesktopLyrics, forKey: Keys.desktopLyrics) }
    }

    /// The AutoMix master switch (MeloX AutoMix, both platforms). Opt-in:
    /// AutoMix analyzes the upcoming track's audio, which costs CPU and,
    /// for streamed tracks, an extra download. When off, playback defaults
    /// to gapless hand-over.
    @Published var automixEnabled: Bool {
        didSet {
            RunLog.setting("AutoMix", oldValue, automixEnabled)
            UserDefaults.standard.set(automixEnabled, forKey: Keys.automix)
            if automixEnabled, gaplessPlaybackEnabled { gaplessPlaybackEnabled = false }
            AudioStudioManager.shared.broadcast()
        }
    }

    /// Gapless (0ms) hand-over, mutually exclusive with AutoMix (#58).
    /// Missing key defaults to `!automixEnabled` to preserve legacy behavior.
    @Published var gaplessPlaybackEnabled: Bool {
        didSet {
            RunLog.setting("无间隙播放", oldValue, gaplessPlaybackEnabled)
            UserDefaults.standard.set(gaplessPlaybackEnabled, forKey: Keys.gaplessPlaybackEnabled)
            if gaplessPlaybackEnabled, automixEnabled { automixEnabled = false }
        }
    }

    /// When Motion Cover is ON and Apple Music has no official video for a release,
    /// gently animate the artwork with an Apple-like slow breathing zoom/drift.
    @Published var motionCoverFallbackBreathingEnabled: Bool {
        didSet {
            RunLog.setting("动态封面无官方视频轻呼吸兜底", oldValue, motionCoverFallbackBreathingEnabled)
            UserDefaults.standard.set(motionCoverFallbackBreathingEnabled, forKey: Keys.motionCoverFallbackBreathingEnabled)
        }
    }

    // MARK: - 音效 Studio 门控（第 6 批）

    /// Master switch for Studio enhanced features (audio FX / pitch-speed tuning).
    /// When `false`, `AudioStudioManager` returns a bypass render configuration
    /// so playback stays stock dry. Defaults to `true` (as in the enhanced
    /// build); the FX themselves still default to off / flat in
    /// `AudioStudioManager`, so default playback is unchanged.
    @Published var enhancedFeaturesEnabled: Bool {
        didSet {
            RunLog.setting("增强版功能模式", oldValue, enhancedFeaturesEnabled)
            UserDefaults.standard.set(enhancedFeaturesEnabled, forKey: Keys.enhancedFeaturesEnabled)
            AudioStudioManager.shared.broadcast()
            NowPlayingManager.shared.refreshBluetoothLyricsState(immediate: true)
            NotificationCenter.default.post(name: .codaEnhancedFeaturesChanged, object: enhancedFeaturesEnabled)
        }
    }

    /// Tracks whether the hidden enhanced toggle has been revealed via the
    /// 3-tap version easter egg.
    @Published var enhancedEasterEggUnlocked: Bool {
        didSet {
            UserDefaults.standard.set(enhancedEasterEggUnlocked, forKey: Keys.enhancedEasterEggUnlocked)
        }
    }

    /// Convenience alias for gating enhanced UI surfaces.
    var isEnhancedActive: Bool { enhancedFeaturesEnabled }

    /// Switches into Pure Vanilla Mode, bypassing all Studio DSP.
    func enterPureVanillaMode() {
        enhancedEasterEggUnlocked = false
        enhancedFeaturesEnabled = false
    }

    /// Restores Enhanced Mode after unlocking via the 3-tap version easter egg.
    func enableEnhancedFeaturesFromEasterEgg() {
        enhancedEasterEggUnlocked = true
        enhancedFeaturesEnabled = true
    }

    /// Smoothly scrolls overflowing track titles in the bottom bar instead
    /// of static ellipsis truncation. Default ON, as in the enhanced build.
    @Published var titleMarqueeEnabled: Bool {
        didSet {
            UserDefaults.standard.set(titleMarqueeEnabled, forKey: Keys.titleMarqueeEnabled)
        }
    }

    /// Automatically resumes playback when AirPods / Bluetooth / wired headphones are
    /// put back on or reconnected after playback paused due to taking them off.
    @Published var autoResumeOnHeadphonesReconnect: Bool {
        didSet {
            RunLog.setting("戴上耳机自动恢复播放", oldValue, autoResumeOnHeadphonesReconnect)
            UserDefaults.standard.set(autoResumeOnHeadphonesReconnect, forKey: Keys.autoResumeOnHeadphonesReconnect)
        }
    }

    /// Automatically resumes playing the last saved track & timestamp when opening the app (default OFF).
    @Published var autoPlayOnLaunchEnabled: Bool {
        didSet {
            RunLog.setting("打开应用自动继续播放", oldValue, autoPlayOnLaunchEnabled)
            UserDefaults.standard.set(autoPlayOnLaunchEnabled, forKey: Keys.autoPlayOnLaunchEnabled)
        }
    }

    /// Customizable ordered list of quick-action icons shown in the Now Playing utility bar.
    @Published var playerActionBarItems: [PlayerActionBarItem] {
        didSet {
            let normalized = PlayerActionBarItem.normalized(playerActionBarItems)
            if normalized != playerActionBarItems {
                playerActionBarItems = normalized
                return
            }
            UserDefaults.standard.set(normalized.map(\.rawValue), forKey: Keys.playerActionBarItems)
        }
    }

    func resetPlayerActionBarItems() {
        playerActionBarItems = PlayerActionBarItem.defaultItems
        RunLog.info(.settings, "已恢复播放功能栏默认布局")
    }

    /// Lightweight Eco / Power Saver Mode: suspends optional EQ/Reverb/Spatial
    /// FX in `AudioStudioManager` (explicit pitch/speed tuning is still honored).
    /// Shows the Local Audio File Scanner & Player (MP3/FLAC/M4A/WAV). Default OFF.
    @Published var localAudioLibraryEnabled: Bool {
        didSet {
            RunLog.setting("显示本机本地音乐扫描", oldValue, localAudioLibraryEnabled)
            UserDefaults.standard.set(localAudioLibraryEnabled, forKey: Keys.localAudioLibraryEnabled)
        }
    }

    /// Embed title/artist/album/cover tags into downloaded files. Default ON.
    @Published var embedAudioMetadataOnDownload: Bool {
        didSet {
            RunLog.setting("写入标签与封面", oldValue, embedAudioMetadataOnDownload)
            UserDefaults.standard.set(embedAudioMetadataOnDownload, forKey: Keys.embedAudioMetadataOnDownload)
        }
    }

    /// Waits for custom/high-tier sources when auto-resolving lossless/Hi-Res/Master tracks instead of settling for fast low-bitrate official streams (default ON; Issue #29).
    @Published var preferHighestQualityOverSpeed: Bool {
        didSet {
            RunLog.setting("最高音质优先多源比对", oldValue, preferHighestQualityOverSpeed)
            UserDefaults.standard.set(preferHighestQualityOverSpeed, forKey: Keys.preferHighestQualityOverSpeed)
        }
    }

    /// Prefers the track's originating platform official API before racing other platforms/custom sources.
    @Published var preferOriginPlatformSource: Bool {
        didSet {
            RunLog.setting("优先使用歌曲所属原平台音源", oldValue, preferOriginPlatformSource)
            UserDefaults.standard.set(preferOriginPlatformSource, forKey: Keys.preferOriginPlatformSource)
        }
    }

    /// Prefetch queue count on Wi-Fi / wired networks (0...5).
    @Published var wifiPrefetchCount: Int {
        didSet {
            let clamped = min(max(wifiPrefetchCount, 0), 5)
            if clamped != wifiPrefetchCount { wifiPrefetchCount = clamped; return }
            RunLog.setting("Wi-Fi 自动预缓存首数", oldValue, wifiPrefetchCount)
            UserDefaults.standard.set(wifiPrefetchCount, forKey: Keys.wifiPrefetchCount)
        }
    }

    /// Prefetch queue count on cellular / metered networks (0...3).
    @Published var cellularPrefetchCount: Int {
        didSet {
            let clamped = min(max(cellularPrefetchCount, 0), 3)
            if clamped != cellularPrefetchCount { cellularPrefetchCount = clamped; return }
            RunLog.setting("蜂窝网络自动预缓存首数", oldValue, cellularPrefetchCount)
            UserDefaults.standard.set(cellularPrefetchCount, forKey: Keys.cellularPrefetchCount)
        }
    }

    func preferredPrefetchCount(expensiveNetwork: Bool) -> Int {
        if lowPowerMode { return 0 }
        return expensiveNetwork ? cellularPrefetchCount : wifiPrefetchCount
    }

    @Published var lowPowerMode: Bool {
        didSet {
            UserDefaults.standard.set(lowPowerMode, forKey: Keys.lowPowerMode)
            AudioStudioManager.shared.broadcast()
            NotificationCenter.default.post(name: .codaLowPowerModeChanged, object: lowPowerMode)
            RunLog.info(.settings, lowPowerMode ? "已开启轻量省电模式（已关闭实时音效 DSP）" : "已关闭轻量省电模式（已恢复常规音效配置）")
        }
    }

    #if os(iOS)
    /// Keep the screen from auto-locking while the now-playing page is shown.
    @Published var keepNowPlayingAwake: Bool {
        didSet { RunLog.setting("播放页常亮", oldValue, keepNowPlayingAwake); UserDefaults.standard.set(keepNowPlayingAwake, forKey: Keys.keepNowPlayingAwake) }
    }

    /// Play alongside other apps' audio. The system does not treat a mixable
    /// app as the Now Playing app, so the lock screen and CarPlay lose the song.
    @Published var mixWithOtherApps: Bool {
        didSet { RunLog.setting("与其他应用同时播放", oldValue, mixWithOtherApps); UserDefaults.standard.set(mixWithOtherApps, forKey: Keys.mixWithOtherApps) }
    }

    @Published var showLockScreenLyrics: Bool {
        didSet { RunLog.setting("锁屏歌词", oldValue, showLockScreenLyrics); UserDefaults.standard.set(showLockScreenLyrics, forKey: Keys.showLockScreenLyrics) }
    }

    /// Match albums with Apple Music's motion artwork and fill the iPhone
    /// player's artwork page with it. Experimental, so off until chosen.
    @Published var motionCoverEnabled: Bool {
        didSet {
            RunLog.setting("动态封面", oldValue, motionCoverEnabled)
            UserDefaults.standard.set(motionCoverEnabled, forKey: Keys.motionCover)
            if motionCoverEnabled && !oldValue {
                MotionCoverStore.shared.clearNegativeCache()
            }
        }
    }

    /// Motion-cover data saver: on cellular / Low Data Mode, only already
    /// downloaded motion covers play; nothing new is fetched.
    @Published var motionCoverDataSaverEnabled: Bool {
        didSet {
            RunLog.setting("动态封面省流模式", oldValue, motionCoverDataSaverEnabled)
            UserDefaults.standard.set(motionCoverDataSaverEnabled, forKey: Keys.motionCoverDataSaverEnabled)
        }
    }

    /// Shake the device to flip between portrait and landscape, even with
    /// the system orientation lock on.
    @Published var shakeToRotate: Bool {
        didSet { RunLog.setting("摇一摇切换横竖屏", oldValue, shakeToRotate); UserDefaults.standard.set(shakeToRotate, forKey: Keys.shakeToRotate) }
    }
    #endif

    /// Lock the desktop-lyrics capsule to the horizontal centre of the screen
    /// instead of the free-drag position (#48).
    @Published var desktopLyricsCentered: Bool {
        didSet { RunLog.setting("桌面歌词水平居中", oldValue, desktopLyricsCentered); UserDefaults.standard.set(desktopLyricsCentered, forKey: Keys.desktopLyricsCentered) }
    }

    /// When liking a track, also mirror the favorite to the matched song on
    /// every other signed-in platform (default off).
    @Published var syncLikeToAllSignedInPlatforms: Bool {
        didSet { RunLog.setting("点喜欢同步到所有已登录平台", oldValue, syncLikeToAllSignedInPlatforms); UserDefaults.standard.set(syncLikeToAllSignedInPlatforms, forKey: Keys.syncLikeToAllSignedInPlatforms) }
    }

    /// When enabled, clicking the heart/star button directly likes/unlikes the song on its
    /// own source platform (e.g. NetEase song → NetEase Liked, QQ song → QQ Liked).
    @Published var directLikeToTrackPlatform: Bool {
        didSet {
            RunLog.setting("按歌曲所属平台收藏喜欢", oldValue, directLikeToTrackPlatform)
            UserDefaults.standard.set(directLikeToTrackPlatform, forKey: Keys.directLikeToTrackPlatform)
        }
    }

    /// Automatically skips unplayable tracks while the app is in the background
    /// instead of pausing on the first failure.
    @Published var autoSkipUnplayableInBackground: Bool {
        didSet { UserDefaults.standard.set(autoSkipUnplayableInBackground, forKey: Keys.autoSkipUnplayableInBackground) }
    }

    /// Keeps a silent audio bridge plus a background task alive across track
    /// transitions while locked, so the next song can start without suspension.
    @Published var backgroundTransitionKeepAlive: Bool {
        didSet { UserDefaults.standard.set(backgroundTransitionKeepAlive, forKey: Keys.backgroundTransitionKeepAlive) }
    }

    // MARK: - 歌单/曲库/首页（mihua17 v1.5.1）

    /// Enables device-local offline playlists independent of any cloud music account.
    @Published var localPlaylistsEnabled: Bool {
        didSet {
            RunLog.setting("本地歌单功能", oldValue, localPlaylistsEnabled)
            UserDefaults.standard.set(localPlaylistsEnabled, forKey: Keys.localPlaylistsEnabled)
        }
    }

    /// Shows the "最近播放" playlists/albums horizontal shelf inside Library (default OFF for a clean library).
    @Published var showRecentCollectionsSection: Bool {
        didSet {
            RunLog.setting("音乐库显示最近播放歌单栏", oldValue, showRecentCollectionsSection)
            UserDefaults.standard.set(showRecentCollectionsSection, forKey: Keys.showRecentCollectionsSection)
        }
    }

    /// Shows the playlists section inside Library (default ON, #53).
    @Published var showLibraryPlaylistsSection: Bool {
        didSet {
            RunLog.setting("音乐库显示歌单分区", oldValue, showLibraryPlaylistsSection)
            UserDefaults.standard.set(showLibraryPlaylistsSection, forKey: Keys.showLibraryPlaylistsSection)
        }
    }

    /// Shows the NetEase podcasts shelf inside Library (default ON, #53).
    @Published var showLibraryPodcastsSection: Bool {
        didSet {
            RunLog.setting("音乐库显示播客分区", oldValue, showLibraryPodcastsSection)
            UserDefaults.standard.set(showLibraryPodcastsSection, forKey: Keys.showLibraryPodcastsSection)
        }
    }

    /// Shows the saved albums shelf inside Library (default ON, #53).
    @Published var showLibraryAlbumsSection: Bool {
        didSet {
            RunLog.setting("音乐库显示收藏专辑分区", oldValue, showLibraryAlbumsSection)
            UserDefaults.standard.set(showLibraryAlbumsSection, forKey: Keys.showLibraryAlbumsSection)
        }
    }

    /// Caches Home first-screen snapshot on disk so cold relaunch opens instantaneously without blank wait.
    @Published var homeSnapshotCacheEnabled: Bool {
        didSet {
            UserDefaults.standard.set(homeSnapshotCacheEnabled, forKey: Keys.homeSnapshotCacheEnabled)
        }
    }

    /// Hides recommended playlist & radio shelves on Home for a cleaner track-focused feed (default OFF).
    @Published var hideHomePlaylistsAndRadios: Bool {
        didSet {
            UserDefaults.standard.set(hideHomePlaylistsAndRadios, forKey: Keys.hideHomePlaylistsAndRadios)
        }
    }

    @Published var compactFeaturedCards: Bool {
        didSet { UserDefaults.standard.set(compactFeaturedCards, forKey: Keys.compactFeaturedCards) }
    }

    @Published var featuredCardOrder: [String] {
        didSet { UserDefaults.standard.set(featuredCardOrder, forKey: Keys.featuredCardOrder) }
    }

    func orderedFeatureSlots(_ slots: [AggregateFeatureSlot]) -> [AggregateFeatureSlot] {
        guard !featuredCardOrder.isEmpty else { return slots }
        let rankMap = Dictionary(uniqueKeysWithValues: featuredCardOrder.enumerated().map { ($0.element, $0.offset) })
        let baseUnordered = featuredCardOrder.count
        let basePlaceholder = featuredCardOrder.count + slots.count + 100
        return slots.enumerated().sorted { lhs, rhs in
            let lr: Int
            if let explicit = rankMap[lhs.element.id] {
                lr = explicit
            } else if lhs.element.feature != nil {
                lr = baseUnordered + lhs.offset
            } else {
                lr = basePlaceholder + lhs.offset
            }
            let rr: Int
            if let explicit = rankMap[rhs.element.id] {
                rr = explicit
            } else if rhs.element.feature != nil {
                rr = baseUnordered + rhs.offset
            } else {
                rr = basePlaceholder + rhs.offset
            }
            if lr != rr { return lr < rr }
            return lhs.offset < rhs.offset
        }.map(\.element)
    }

    func moveFeaturedCard(draggedID: String, toTargetID targetID: String, currentIDs: [String]) {
        guard draggedID != targetID else { return }
        var order = currentIDs
        for existing in featuredCardOrder where !order.contains(existing) {
            order.append(existing)
        }
        guard let fromIdx = order.firstIndex(of: draggedID),
              let toIdx = order.firstIndex(of: targetID) else { return }
        let item = order.remove(at: fromIdx)
        order.insert(item, at: toIdx)
        featuredCardOrder = order
    }

    func resetFeaturedCardOrder() {
        featuredCardOrder = []
    }

    /// Platforms whose Library playlist shelf the user collapsed (raw values).
    @Published private(set) var collapsedLibraryProviders: Set<String> {
        didSet {
            UserDefaults.standard.set(Array(collapsedLibraryProviders).sorted(), forKey: Keys.collapsedLibraryProviders)
        }
    }

    func isLibraryProviderCollapsed(_ provider: MusicProvider) -> Bool {
        collapsedLibraryProviders.contains(provider.rawValue)
    }

    func toggleLibraryProviderCollapsed(_ provider: MusicProvider) {
        if collapsedLibraryProviders.contains(provider.rawValue) {
            collapsedLibraryProviders.remove(provider.rawValue)
        } else {
            collapsedLibraryProviders.insert(provider.rawValue)
        }
    }

    // MARK: - 全平台收藏歌单（同步跟随）

    /// Shows the unified cross-platform collection playlist in Library and keeps it synced.
    @Published var mergedCollectionEnabled: Bool {
        didSet {
            RunLog.setting("全平台收藏歌单", oldValue, mergedCollectionEnabled)
            UserDefaults.standard.set(mergedCollectionEnabled, forKey: Keys.mergedCollectionEnabled)
        }
    }

    /// Automatically includes every signed-in platform's Liked Songs playlist and sync-follows changes.
    @Published var mergedCollectionIncludeAllLiked: Bool {
        didSet {
            RunLog.setting("全平台歌单默认融合全部喜欢", oldValue, mergedCollectionIncludeAllLiked)
            UserDefaults.standard.set(mergedCollectionIncludeAllLiked, forKey: Keys.mergedCollectionIncludeAllLiked)
        }
    }

    /// Deduplicates same-title + same-artist tracks across platforms (keeping highest-priority platform).
    @Published var mergedCollectionDedupSameSong: Bool {
        didSet {
            UserDefaults.standard.set(mergedCollectionDedupSameSong, forKey: Keys.mergedCollectionDedupSameSong)
        }
    }

    /// Ordering strategy for tracks inside the unified cross-platform playlist.
    @Published var mergedCollectionSortModeRaw: String {
        didSet {
            UserDefaults.standard.set(mergedCollectionSortModeRaw, forKey: Keys.mergedCollectionSortMode)
        }
    }

    // MARK: - 音乐高潮速听连播模式

    nonisolated static let chorusPreviewDurationRange = 10...180
    nonisolated static let chorusPreviewDurationPresets = [15, 30, 45, 60, 90]

    nonisolated static func normalizedChorusPreviewDurationSeconds(_ value: Int) -> Int {
        min(max(value, chorusPreviewDurationRange.lowerBound), chorusPreviewDurationRange.upperBound)
    }

    /// When enabled, tracks automatically jump straight to their chorus / climax and auto-advance
    /// to the next song's chorus once `chorusPreviewDurationSeconds` elapses.
    @Published var chorusPreviewModeEnabled: Bool {
        didSet {
            RunLog.setting("高潮速听连播模式", oldValue, chorusPreviewModeEnabled)
            UserDefaults.standard.set(chorusPreviewModeEnabled, forKey: Keys.chorusPreviewModeEnabled)
        }
    }

    /// Custom duration (in seconds, 10...180) to listen to each song's chorus before auto-skipping.
    @Published var chorusPreviewDurationSeconds: Int {
        didSet {
            let clamped = Self.normalizedChorusPreviewDurationSeconds(chorusPreviewDurationSeconds)
            if clamped != chorusPreviewDurationSeconds {
                chorusPreviewDurationSeconds = clamped
                return
            }
            RunLog.setting("高潮速听时长（秒）", oldValue, chorusPreviewDurationSeconds)
            UserDefaults.standard.set(chorusPreviewDurationSeconds, forKey: Keys.chorusPreviewDurationSeconds)
        }
    }

    /// Scope raw value: `"all"` (everywhere) or `"recommendationsOnly"` (Recommendations / Explore / FM).
    @Published var chorusPreviewScopeRaw: String {
        didSet {
            RunLog.setting("高潮速听生效范围", oldValue, chorusPreviewScopeRaw)
            UserDefaults.standard.set(chorusPreviewScopeRaw, forKey: Keys.chorusPreviewScope)
        }
    }

    /// Progress bar chorus highlight visual style.
    @Published var chorusHighlightStyle: ChorusHighlightStyle {
        didSet {
            UserDefaults.standard.set(chorusHighlightStyle.rawValue, forKey: Keys.chorusHighlightStyle)
        }
    }

    /// Master switch for the native AI stem separation engine (default OFF).
    @Published var aiStemsEnabled: Bool {
        didSet {
            RunLog.setting("AI 本地分轨伴奏开关", oldValue, aiStemsEnabled)
            UserDefaults.standard.set(aiStemsEnabled, forKey: Keys.aiStemsEnabled)
            NotificationCenter.default.post(name: .codaAIStemsEnabledChanged, object: nil)
        }
    }

    /// Optional draggable floating "伴奏" pill on the Now Playing page when AI Stems is enabled (default OFF).
    @Published var aiStemsFloatingButtonEnabled: Bool {
        didSet {
            UserDefaults.standard.set(aiStemsFloatingButtonEnabled, forKey: Keys.aiStemsFloatingButtonEnabled)
        }
    }

    /// Experimental feature switch for the audio equalizer (zhay1 v0.1.703):
    /// controls the player EQ entry and bypasses EQ/reverb/spatial FX when
    /// off, preserving the user's curve and presets. Defaults ON here because
    /// the professional EQ already shipped in this build (upstream, where EQ
    /// is new in v0.1.703, defaults OFF).
    @Published var equalizerFeatureEnabled: Bool {
        didSet {
            RunLog.setting("音效均衡器", oldValue, equalizerFeatureEnabled)
            UserDefaults.standard.set(equalizerFeatureEnabled, forKey: Keys.equalizerFeature)
            AudioStudioManager.shared.broadcast()
        }
    }

    /// Cover transition style on song change. The settings UI only exposes
    /// an on/off switch (on = 水波纹 `.ripple`, the default; off = `.normal`);
    /// `.ripple2` is no longer selectable and is normalized to `.ripple`.
    @Published var coverTransitionStyle: CoverTransitionStyle {
        didSet {
            if coverTransitionStyle == .ripple2 {
                coverTransitionStyle = .ripple
            }
            UserDefaults.standard.set(coverTransitionStyle.rawValue, forKey: Keys.coverTransitionStyle)
            UserDefaults.standard.set(coverTransitionStyle != .normal, forKey: Keys.coverRippleTransitionEnabled)
        }
    }

    /// Ripple 2.0 tuning parameters (Heartbeat 1:1 ranges & defaults).
    @Published var ripple2Strength: Double {
        didSet { UserDefaults.standard.set(ripple2Strength, forKey: Keys.ripple2Strength) }
    }

    @Published var ripple2Density: Double {
        didSet { UserDefaults.standard.set(ripple2Density, forKey: Keys.ripple2Density) }
    }

    @Published var ripple2Duration: Double {
        didSet { UserDefaults.standard.set(ripple2Duration, forKey: Keys.ripple2Duration) }
    }

    @Published var ripple2Softness: Double {
        didSet { UserDefaults.standard.set(ripple2Softness, forKey: Keys.ripple2Softness) }
    }

    // MARK: - 跨平台聚合漫游 2.0

    /// Enables Cross-Platform Aggregate Roaming Radio ("聚合漫游").
    @Published var aggregateRoamingEnabled: Bool {
        didSet {
            RunLog.setting("跨平台聚合漫游", oldValue, aggregateRoamingEnabled)
            UserDefaults.standard.set(aggregateRoamingEnabled, forKey: Keys.aggregateRoamingEnabled)
        }
    }

    /// Empty array = use all signed-in platforms; non-empty = explicit subset of `MusicProvider.rawValue`.
    @Published var aggregateRoamingProviders: [String] {
        didSet {
            UserDefaults.standard.set(aggregateRoamingProviders, forKey: Keys.aggregateRoamingProviders)
        }
    }

    /// Per-provider roaming mode raw identifier (legacy single-mode map kept for migration).
    @Published var aggregateRoamingModes: [String: String] {
        didSet {
            UserDefaults.standard.set(aggregateRoamingModes, forKey: Keys.aggregateRoamingModes)
        }
    }

    /// Multi-lane selection per platform (`provider.rawValue -> [modeID]`), ported from myMusic.
    @Published var aggregateRoamingSelections: [String: [String]] {
        didSet {
            if let data = try? JSONEncoder().encode(aggregateRoamingSelections) {
                UserDefaults.standard.set(data, forKey: Keys.aggregateRoamingSelections)
            }
        }
    }

    /// Per-lane recommendation frequency (`1 = 普通`, `2 = 较多`, `3 = 更多`), keyed by `AggregateRoamingLane.key`.
    @Published var aggregateRoamingWeights: [String: Int] {
        didSet {
            if let data = try? JSONEncoder().encode(aggregateRoamingWeights) {
                UserDefaults.standard.set(data, forKey: Keys.aggregateRoamingWeights)
            }
        }
    }

    /// Uses local cross-platform taste profile (liked songs + completion + skip feedback) to re-rank roaming feeds.
    @Published var aggregateRoamingTasteBoostEnabled: Bool {
        didSet {
            RunLog.setting("聚合漫游口味画像精准加权", oldValue, aggregateRoamingTasteBoostEnabled)
            UserDefaults.standard.set(aggregateRoamingTasteBoostEnabled, forKey: Keys.aggregateRoamingTasteBoostEnabled)
        }
    }

    /// Whether Mac and iPad wide windows present supported library/song pages in Cover Flow.
    /// Defaults to true and persists across launches; iPhone landscape always shows Cover Flow.
    @Published var wideCoverFlowEnabled: Bool {
        didSet { RunLog.setting("宽屏封面流", oldValue, wideCoverFlowEnabled); UserDefaults.standard.set(wideCoverFlowEnabled, forKey: Keys.wideCoverFlowEnabled) }
    }

    static let mainWindowAmbientBackgroundIntensityRange = 0.5...1.5

    /// Kept local so legacy sync records cannot reset the user's choice.
    @Published var showMainWindowAmbientBackground: Bool {
        didSet { UserDefaults.standard.set(showMainWindowAmbientBackground, forKey: Keys.mainWindowAmbientBackground) }
    }

    /// Multiplier applied to the main interface's artwork tint.
    @Published var mainWindowAmbientBackgroundIntensity: Double {
        didSet {
            UserDefaults.standard.set(
                mainWindowAmbientBackgroundIntensity,
                forKey: Keys.mainWindowAmbientBackgroundIntensity
            )
        }
    }

    // MARK: - 智能蓝牙分级 / 驾驶模式 / CarPlay 实时歌词

    /// Controls which Bluetooth devices trigger Driving Mode automatically.
    /// Default `.carDevicesOnly`, as in the enhanced build.
    @Published var bluetoothDrivingTriggerMode: BluetoothDrivingTriggerMode {
        didSet {
            RunLog.setting("蓝牙车载触发策略", oldValue, bluetoothDrivingTriggerMode)
            UserDefaults.standard.set(bluetoothDrivingTriggerMode.rawValue, forKey: Keys.bluetoothDrivingTriggerMode)
            let legacyAuto = bluetoothDrivingTriggerMode != .manualOnly
            if autoDrivingModeOnBluetooth != legacyAuto {
                autoDrivingModeOnBluetooth = legacyAuto
            }
        }
    }

    /// Legacy mirror of `bluetoothDrivingTriggerMode != .manualOnly`, kept in
    /// sync for compatibility with the enhanced build's stored value.
    @Published var autoDrivingModeOnBluetooth: Bool {
        didSet { UserDefaults.standard.set(autoDrivingModeOnBluetooth, forKey: Keys.autoDrivingModeOnBluetooth) }
    }

    /// User-tagged classification (`car` vs `headphones`) keyed by Bluetooth output device name.
    @Published var bluetoothDeviceClassifications: [String: BluetoothDeviceKind] {
        didSet {
            if let data = try? JSONEncoder().encode(bluetoothDeviceClassifications) {
                UserDefaults.standard.set(data, forKey: Keys.bluetoothDeviceClassifications)
            }
        }
    }

    /// Recently seen Bluetooth output device names so users can classify each device in Settings.
    @Published var knownBluetoothDevices: [String] {
        didSet {
            UserDefaults.standard.set(knownBluetoothDevices, forKey: Keys.knownBluetoothDevices)
        }
    }

    func recordBluetoothDevice(_ rawName: String, isCarAudioPort: Bool) {
        let name = rawName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else { return }
        if !knownBluetoothDevices.contains(name) {
            var updated = knownBluetoothDevices
            updated.insert(name, at: 0)
            if updated.count > 20 { updated = Array(updated.prefix(20)) }
            knownBluetoothDevices = updated
        }
        if bluetoothDeviceClassifications[name] == nil {
            bluetoothDeviceClassifications[name] = BluetoothDeviceClassifier.inferKind(name: name, isCarAudioPort: isCarAudioPort)
        }
    }

    func classification(forBluetoothDevice rawName: String, isCarAudioPort: Bool) -> BluetoothDeviceKind {
        BluetoothDeviceClassifier.effectiveKind(
            deviceName: rawName,
            isCarAudioPort: isCarAudioPort,
            overrides: bluetoothDeviceClassifications
        )
    }

    /// Manual override: the user explicitly marks a device as car head unit
    /// or headphones/speaker; this always wins over keyword inference.
    func setBluetoothDeviceKind(_ kind: BluetoothDeviceKind, for rawName: String) {
        let name = rawName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else { return }
        var updated = bluetoothDeviceClassifications
        updated[name] = kind
        bluetoothDeviceClassifications = updated
        if !knownBluetoothDevices.contains(name) {
            knownBluetoothDevices.insert(name, at: 0)
        }
        RunLog.info(.settings, "已将蓝牙设备「\(name)」设为 \(kind.displayName)")
    }

    func removeKnownBluetoothDevice(_ rawName: String) {
        knownBluetoothDevices.removeAll { $0 == rawName }
        bluetoothDeviceClassifications.removeValue(forKey: rawName)
    }

    /// Hide full-screen scrolling lyrics in Driving Mode (default ON).
    @Published var drivingModeHideLyrics: Bool {
        didSet { UserDefaults.standard.set(drivingModeHideLyrics, forKey: Keys.drivingModeHideLyrics) }
    }

    /// Keep the screen awake while Driving Mode is shown (default ON, iOS).
    @Published var drivingModeKeepAwake: Bool {
        didSet { UserDefaults.standard.set(drivingModeKeepAwake, forKey: Keys.drivingModeKeepAwake) }
    }

    /// Shows live synced lyrics inside Apple CarPlay Now Playing and adds a
    /// lyrics button on CarPlay (default ON, as in the enhanced build).
    @Published var carPlayNowPlayingLyricsEnabled: Bool {
        didSet {
            RunLog.setting("CarPlay 播放页实时歌词", oldValue, carPlayNowPlayingLyricsEnabled)
            UserDefaults.standard.set(carPlayNowPlayingLyricsEnabled, forKey: Keys.carPlayNowPlayingLyricsEnabled)
            NowPlayingManager.shared.refreshBluetoothLyricsState(immediate: true)
            NotificationCenter.default.post(name: .codaCarPlaySettingsChanged, object: nil)
        }
    }

    /// Prompt on the phone when CarPlay connects and CarPlay live lyrics are
    /// off, offering to turn them on (default ON). The enhanced build's
    /// Folia-stage prompt is not ported; this drives the lyrics prompt.
    @Published var carPlayDynamicLyricsPromptEnabled: Bool {
        didSet {
            RunLog.setting("连接 CarPlay 提醒开启实时歌词", oldValue, carPlayDynamicLyricsPromptEnabled)
            UserDefaults.standard.set(carPlayDynamicLyricsPromptEnabled, forKey: Keys.carPlayDynamicLyricsPromptEnabled)
        }
    }

    /// Keep the long-form audio channel asserted for car Bluetooth steering
    /// controls / head-unit metadata (default ON, as in the enhanced build).
    @Published var enforceBluetoothCarControl: Bool {
        didSet {
            UserDefaults.standard.set(enforceBluetoothCarControl, forKey: Keys.enforceBluetoothCarControl)
            // Turning it on while a car/Bluetooth route is already active
            // re-asserts remote commands + metadata at once; turning it off
            // stops the extra re-asserts on future route changes.
            if enforceBluetoothCarControl, BluetoothAudioMonitor.shared.isRouteBluetoothOrCar {
                NowPlayingManager.shared.reassertRemoteCommands()
                NowPlayingManager.shared.forceRefresh(player: PlayerService.shared)
            }
        }
    }

    /// Independent switch for synced lyrics over Bluetooth AVRCP (#53/蓝牙歌词);
    /// kept in sync with the legacy `carBluetoothLyricsEnabled` alias below.
    /// Toggling refreshes Now Playing at once so residual lyric titles clear.
    @Published var bluetoothDeviceLyricsEnabled: Bool {
        didSet {
            RunLog.setting("蓝牙设备显示歌词", oldValue, bluetoothDeviceLyricsEnabled)
            UserDefaults.standard.set(bluetoothDeviceLyricsEnabled, forKey: Keys.bluetoothDeviceLyricsEnabled)
            UserDefaults.standard.set(bluetoothDeviceLyricsEnabled, forKey: Keys.carBluetoothLyricsEnabled)
            if carBluetoothLyricsEnabled != bluetoothDeviceLyricsEnabled {
                carBluetoothLyricsEnabled = bluetoothDeviceLyricsEnabled
            }
            NowPlayingManager.shared.handleBluetoothLyricsToggleChanged(enabled: bluetoothDeviceLyricsEnabled)
            NotificationCenter.default.post(name: .codaCarPlaySettingsChanged, object: nil)
        }
    }

    /// Push the live lyric line into car Bluetooth AVRCP metadata (default
    /// OFF). The metadata injection itself lives in `NowPlayingManager`;
    /// toggling refreshes it at once so the head unit picks up (or drops)
    /// the lyric line without waiting for the next track or route change.
    @Published var carBluetoothLyricsEnabled: Bool {
        didSet {
            UserDefaults.standard.set(carBluetoothLyricsEnabled, forKey: Keys.carBluetoothLyricsEnabled)
            UserDefaults.standard.set(carBluetoothLyricsEnabled, forKey: Keys.bluetoothDeviceLyricsEnabled)
            if bluetoothDeviceLyricsEnabled != carBluetoothLyricsEnabled {
                bluetoothDeviceLyricsEnabled = carBluetoothLyricsEnabled
            }
            NowPlayingManager.shared.refreshBluetoothLyricsState(immediate: true)
            NotificationCenter.default.post(name: .codaCarPlaySettingsChanged, object: nil)
        }
    }

    /// Which AVRCP text field carries the car Bluetooth lyric line.
    @Published var carBluetoothLyricsMode: CarBluetoothLyricsMode {
        didSet {
            UserDefaults.standard.set(carBluetoothLyricsMode.rawValue, forKey: Keys.carBluetoothLyricsMode)
            NowPlayingManager.shared.refreshBluetoothLyricsState(immediate: true)
            NotificationCenter.default.post(name: .codaCarPlaySettingsChanged, object: nil)
        }
    }

    /// Manual car Bluetooth lyric timing offset in seconds; nil = automatic.
    @Published var carLyricOffset: Double? {
        didSet {
            UserDefaults.standard.set(carLyricOffset, forKey: Keys.carLyricOffset)
            NowPlayingManager.shared.refreshBluetoothLyricsState(immediate: true)
            NotificationCenter.default.post(name: .codaCarPlaySettingsChanged, object: nil)
        }
    }

    // MARK: - UI/歌词/锁屏/其他（mihua17 v1.5.1）

    /// iOS 26+ full-screen animated lock screen cover (3:4) and high-res
    /// full-screen static cover (default ON).
    @Published var lockScreenFullScreenArtworkEnabled: Bool {
        didSet {
            RunLog.setting("锁屏全屏封面与动态封面", oldValue, lockScreenFullScreenArtworkEnabled)
            UserDefaults.standard.set(lockScreenFullScreenArtworkEnabled, forKey: Keys.lockScreenFullScreenArtworkEnabled)
            #if os(iOS)
            if #available(iOS 26.0, *) {
                NowPlayingManager.shared.applyLockScreenArtworkPreference()
            }
            #endif
            NowPlayingManager.shared.refreshBluetoothLyricsState(immediate: true)
        }
    }

    /// Vision face/saliency framing for full-screen Lock Screen artwork (default ON).
    @Published var lockScreenFaceFramingEnabled: Bool {
        didSet {
            UserDefaults.standard.set(lockScreenFaceFramingEnabled, forKey: Keys.lockScreenFaceFramingEnabled)
            #if os(iOS)
            if #available(iOS 26.0, *) {
                NowPlayingManager.shared.applyLockScreenArtworkPreference()
            }
            #endif
        }
    }

    /// Plays Apple Music motion covers at the top of Album and Artist
    /// detail pages when `motionCoverEnabled` is on (default ON).
    @Published var detailMotionCoversEnabled: Bool {
        didSet {
            RunLog.setting("专辑/歌手页动态封面", oldValue, detailMotionCoversEnabled)
            UserDefaults.standard.set(detailMotionCoversEnabled, forKey: Keys.detailMotionCoversEnabled)
        }
    }

    /// Right-aligns secondary/duet vocal lines in Apple Music style
    /// verbatim lyrics (default ON).
    @Published var duetLyricsRightAligned: Bool {
        didSet { UserDefaults.standard.set(duetLyricsRightAligned, forKey: Keys.duetLyricsRightAligned) }
    }

    /// Cleaner artist-only subtitles in iPhone song lists, hiding the
    /// redundant album name on narrow screens (default ON).
    @Published var compactIPhoneTrackSubtitle: Bool {
        didSet { UserDefaults.standard.set(compactIPhoneTrackSubtitle, forKey: Keys.compactIPhoneTrackSubtitle) }
    }

    /// Tapping the compact mini-cover in portrait Lyrics view switches
    /// back to the large cover artwork view (default ON).
    @Published var lyricsTapMiniCoverReturnsToCover: Bool {
        didSet {
            RunLog.setting("歌词页点小封面切回大封面", oldValue, lyricsTapMiniCoverReturnsToCover)
            UserDefaults.standard.set(lyricsTapMiniCoverReturnsToCover, forKey: Keys.lyricsTapMiniCoverReturnsToCover)
        }
    }

    /// Prevents scrolling lyrics upward from hiding bottom transport
    /// controls (default OFF).
    @Published var lockPortraitLyricsControls: Bool {
        didSet { UserDefaults.standard.set(lockPortraitLyricsControls, forKey: Keys.lockPortraitLyricsControls) }
    }

    nonisolated static let lyricsAutoFullscreenOptions = [3, 5, 10, 15, 20, 30, 45, 60, 0]

    nonisolated static func normalizedLyricsAutoFullscreenSeconds(_ value: Int) -> Int {
        if value <= 0 { return 0 }
        return min(max(value, 3), 300)
    }

    nonisolated static func lyricsAutoFullscreenLabel(_ seconds: Int) -> String {
        switch seconds {
        case ...0: return "永不自动全屏"
        case 15: return "15 秒（默认）"
        case 60: return "60 秒（1 分钟）"
        default: return "\(seconds) 秒"
        }
    }

    /// Idle delay in seconds before portrait lyrics playback collapses
    /// bottom controls into full-screen lyrics. `0` disables automatic
    /// collapsing (manual tap still toggles). Default is 15 seconds.
    @Published var lyricsAutoFullscreenSeconds: Int {
        didSet {
            let clamped = Self.normalizedLyricsAutoFullscreenSeconds(lyricsAutoFullscreenSeconds)
            if clamped != lyricsAutoFullscreenSeconds {
                lyricsAutoFullscreenSeconds = clamped
                return
            }
            RunLog.setting("歌词播放页自动全屏时间（秒）", oldValue, lyricsAutoFullscreenSeconds)
            UserDefaults.standard.set(lyricsAutoFullscreenSeconds, forKey: Keys.lyricsAutoFullscreenSeconds)
        }
    }

    /// Long-pressing the Dynamic Island expands the floating player HUD
    /// (default ON on iOS).
    @Published var dynamicIslandPullDownEnabled: Bool {
        didSet { UserDefaults.standard.set(dynamicIslandPullDownEnabled, forKey: Keys.dynamicIslandPullDownEnabled) }
    }

    /// Records listening time for the listening report (default ON).
    @Published var listeningStatsEnabled: Bool {
        didSet {
            RunLog.setting("听歌时长统计", oldValue, listeningStatsEnabled)
            UserDefaults.standard.set(listeningStatsEnabled, forKey: Keys.listeningStatsEnabled)
        }
    }

    /// Tapping the large artwork on the player toggles to the lyrics page (default OFF).
    @Published var tapArtworkToToggleLyrics: Bool {
        didSet {
            RunLog.setting("点击大封面切换歌词页", oldValue, tapArtworkToToggleLyrics)
            UserDefaults.standard.set(tapArtworkToToggleLyrics, forKey: Keys.tapArtworkToToggleLyrics)
        }
    }

    /// Library playlists hidden via long-press, keyed as "provider:id".
    @Published var hiddenLibraryPlaylistIDs: Set<String> {
        didSet {
            UserDefaults.standard.set(Array(hiddenLibraryPlaylistIDs).sorted(), forKey: Keys.hiddenLibraryPlaylistIDs)
        }
    }

    /// NetEase podcasts hidden via long-press in the library.
    @Published var hiddenLibraryPodcastIDs: Set<Int> {
        didSet {
            UserDefaults.standard.set(Array(hiddenLibraryPodcastIDs).sorted(), forKey: Keys.hiddenLibraryPodcastIDs)
        }
    }

    func isLibraryPlaylistHidden(provider: MusicProvider, id: Int) -> Bool {
        hiddenLibraryPlaylistIDs.contains("\(provider.rawValue):\(id)")
    }

    func setLibraryPlaylistHidden(_ hidden: Bool, provider: MusicProvider, id: Int) {
        let key = "\(provider.rawValue):\(id)"
        if hidden {
            hiddenLibraryPlaylistIDs.insert(key)
        } else {
            hiddenLibraryPlaylistIDs.remove(key)
        }
    }

    func isLibraryPodcastHidden(id: Int) -> Bool {
        hiddenLibraryPodcastIDs.contains(id)
    }

    func setLibraryPodcastHidden(_ hidden: Bool, id: Int) {
        if hidden {
            hiddenLibraryPodcastIDs.insert(id)
        } else {
            hiddenLibraryPodcastIDs.remove(id)
        }
    }

    func restoreAllHiddenLibraryItems() {
        hiddenLibraryPlaylistIDs.removeAll()
        hiddenLibraryPodcastIDs.removeAll()
    }

    /// Editable signature on the listening-report share poster.
    @Published var reportPosterAuthorName: String {
        didSet {
            let trimmed = reportPosterAuthorName.trimmingCharacters(in: .whitespacesAndNewlines)
            UserDefaults.standard.set(trimmed.isEmpty ? "7obu" : trimmed, forKey: Keys.reportPosterAuthorName)
        }
    }

    var effectiveReportPosterAuthorName: String {
        let trimmed = reportPosterAuthorName.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? "7obu" : trimmed
    }

    /// Reloads portable published settings after a local backup import so UI
    /// updates immediately without requiring a cold relaunch. Only settings
    /// that exist in this build are re-read; the rest apply on next launch.
    func reloadFromDefaults(_ defaults: UserDefaults = .standard) {
        if let v = defaults.string(forKey: Keys.wifiQuality).flatMap(PlaybackQualityLevel.init) {
            wifiPlaybackQuality = v
        }
        if let v = defaults.string(forKey: Keys.cellularQuality).flatMap(PlaybackQualityLevel.init) {
            cellularPlaybackQuality = v
        }
        if let v = defaults.object(forKey: Keys.preferSpatialAudio) as? Bool { preferSpatialAudio = v }
        if let v = defaults.object(forKey: Keys.stallAutoSwitchEnabled) as? Bool { stallAutoSwitchEnabled = v }
        if let v = defaults.object(forKey: Keys.stallAutoSwitchThreshold) as? Int {
            stallAutoSwitchThreshold = min(max(v, Self.stallAutoSwitchThresholdRange.lowerBound),
                                           Self.stallAutoSwitchThresholdRange.upperBound)
        }
        if let v = defaults.string(forKey: Keys.stallAutoSwitchStrategy).flatMap(PlaybackStallSwitchStrategy.init) {
            stallAutoSwitchStrategy = v
        }
        if let v = defaults.string(forKey: Keys.sourceMode).flatMap(PlaybackSourceMode.init) { playbackSourceMode = v }
        if let v = defaults.string(forKey: Keys.downloadQuality).flatMap(DownloadQuality.init) { downloadQuality = v }
        if let v = defaults.object(forKey: Keys.unifiedMP3Download) as? Bool { unifiedMP3Download = v }
        if let v = defaults.string(forKey: Keys.appearance).flatMap(AppAppearance.init) { appearance = v }
        if let v = defaults.object(forKey: Keys.showTranslation) as? Bool { showLyricsTranslation = v }
        if let v = defaults.string(forKey: Keys.annotation).flatMap(LyricsAnnotation.init) { lyricsAnnotation = v }
        if let v = defaults.object(forKey: Keys.enhancedFeaturesEnabled) as? Bool { enhancedFeaturesEnabled = v }
        if let v = defaults.object(forKey: Keys.autoPlayOnLaunchEnabled) as? Bool { autoPlayOnLaunchEnabled = v }
        if let v = defaults.object(forKey: Keys.automix) as? Bool { automixEnabled = v }
        if let v = defaults.object(forKey: Keys.gaplessPlaybackEnabled) as? Bool { gaplessPlaybackEnabled = v }
        if let v = defaults.object(forKey: Keys.localAudioLibraryEnabled) as? Bool { localAudioLibraryEnabled = v }
        if let v = defaults.object(forKey: Keys.localPlaylistsEnabled) as? Bool { localPlaylistsEnabled = v }
        if let v = defaults.object(forKey: Keys.mainWindowAmbientBackgroundIntensity) as? Double {
            mainWindowAmbientBackgroundIntensity = v
        }
        if let v = defaults.object(forKey: Keys.chorusPreviewModeEnabled) as? Bool { chorusPreviewModeEnabled = v }
        if let v = defaults.object(forKey: Keys.mergedCollectionEnabled) as? Bool { mergedCollectionEnabled = v }
        if let v = defaults.object(forKey: Keys.aggregateRoamingEnabled) as? Bool { aggregateRoamingEnabled = v }
        if let v = defaults.object(forKey: Keys.lowPowerMode) as? Bool { lowPowerMode = v }
        if let v = defaults.object(forKey: Keys.desktopLyrics) as? Bool { showDesktopLyrics = v }
        if let v = defaults.object(forKey: Keys.tapArtworkToToggleLyrics) as? Bool { tapArtworkToToggleLyrics = v }
        if let v = defaults.object(forKey: Keys.showLibraryPlaylistsSection) as? Bool { showLibraryPlaylistsSection = v }
        if let v = defaults.object(forKey: Keys.showLibraryPodcastsSection) as? Bool { showLibraryPodcastsSection = v }
        if let v = defaults.object(forKey: Keys.showLibraryAlbumsSection) as? Bool { showLibraryAlbumsSection = v }
        if let v = defaults.object(forKey: Keys.bluetoothDeviceLyricsEnabled) as? Bool
            ?? defaults.object(forKey: Keys.carBluetoothLyricsEnabled) as? Bool { bluetoothDeviceLyricsEnabled = v }
        customAudioSourceOrderEnabled = defaults.object(forKey: Keys.customAudioSourceOrderEnabled) as? Bool ?? false
        audioSourceOrder = defaults.stringArray(forKey: Keys.audioSourceOrder) ?? []
        disabledAudioSourcePlatforms = Set(defaults.stringArray(forKey: Keys.disabledAudioSourcePlatforms) ?? [])
        customLyricsSourceOrderEnabled = defaults.object(forKey: Keys.customLyricsSourceOrderEnabled) as? Bool ?? false
        lyricsSourceOrder = defaults.stringArray(forKey: Keys.lyricsSourceOrder) ?? []
        disabledLyricsSources = Set(defaults.stringArray(forKey: Keys.disabledLyricsSources) ?? [])
        alphabetIndexBarEnabled = defaults.object(forKey: Keys.alphabetIndexBarEnabled) as? Bool ?? true
        artistBioAndLatestReleaseEnabled = defaults.object(forKey: Keys.artistBioAndLatestReleaseEnabled) as? Bool ?? true
        hiddenLibraryPlaylistIDs = Set(defaults.stringArray(forKey: Keys.hiddenLibraryPlaylistIDs) ?? [])
        hiddenLibraryPodcastIDs = Set((defaults.array(forKey: Keys.hiddenLibraryPodcastIDs) as? [Int]) ?? [])
        objectWillChange.send()
    }

    private init() {
        let defaults = UserDefaults.standard
        let storedQuality = defaults.string(forKey: Keys.quality).flatMap(AudioQuality.init) ?? .exhigh
        let storedHighest = defaults.bool(forKey: Keys.highestQuality)
        audioQuality = storedQuality
        alwaysHighestAudioQuality = storedHighest
        // Both networks start from the single preference older versions kept.
        let legacyLevel = PlaybackQualityLevel(quality: storedQuality, alwaysHighest: storedHighest)
        let wifiLevel = defaults.string(forKey: Keys.wifiQuality).flatMap(PlaybackQualityLevel.init) ?? legacyLevel
        wifiPlaybackQuality = wifiLevel
        cellularPlaybackQuality = defaults.string(forKey: Keys.cellularQuality).flatMap(PlaybackQualityLevel.init) ?? legacyLevel
        // The stored tier is whichever network was last active; start from the
        // Wi-Fi slider until the network monitor reports.
        if let quality = wifiLevel.quality {
            audioQuality = quality
            alwaysHighestAudioQuality = false
        } else {
            alwaysHighestAudioQuality = true
        }
        preferSpatialAudio = defaults.bool(forKey: Keys.preferSpatialAudio)
        stallAutoSwitchEnabled = defaults.object(forKey: Keys.stallAutoSwitchEnabled) as? Bool ?? false
        let storedStallThreshold = defaults.object(forKey: Keys.stallAutoSwitchThreshold) as? Int ?? 3
        stallAutoSwitchThreshold = min(max(storedStallThreshold, Self.stallAutoSwitchThresholdRange.lowerBound),
                                       Self.stallAutoSwitchThresholdRange.upperBound)
        stallAutoSwitchStrategy = defaults.string(forKey: Keys.stallAutoSwitchStrategy)
            .flatMap(PlaybackStallSwitchStrategy.init) ?? .switchSourceFirst
        playbackSourceMode = defaults.string(forKey: Keys.sourceMode).flatMap(PlaybackSourceMode.init) ?? .auto
        defaults.removeObject(forKey: Keys.autoPreferSource)
        downloadQuality = defaults.string(forKey: Keys.downloadQuality).flatMap(DownloadQuality.init) ?? .followPlayback
        unifiedMP3Download = defaults.object(forKey: Keys.unifiedMP3Download) as? Bool ?? true
        preferOriginPlatformSource = defaults.object(forKey: Keys.preferOriginPlatformSource) as? Bool ?? false
        wifiPrefetchCount = min(max(defaults.object(forKey: Keys.wifiPrefetchCount) as? Int ?? 2, 0), 5)
        cellularPrefetchCount = min(max(defaults.object(forKey: Keys.cellularPrefetchCount) as? Int ?? 0, 0), 3)
        directLikeToTrackPlatform = defaults.object(forKey: Keys.directLikeToTrackPlatform) as? Bool ?? true
        autoSkipUnplayableInBackground = defaults.object(forKey: Keys.autoSkipUnplayableInBackground) as? Bool ?? true
        backgroundTransitionKeepAlive = defaults.object(forKey: Keys.backgroundTransitionKeepAlive) as? Bool ?? true
        enableAudioCache = defaults.object(forKey: Keys.enableAudioCache) as? Bool ?? true
        crossPlatformCacheReuseEnabled = defaults.object(forKey: Keys.crossPlatformCacheReuseEnabled) as? Bool ?? true
        customAudioSourceOrderEnabled = defaults.object(forKey: Keys.customAudioSourceOrderEnabled) as? Bool ?? false
        audioSourceOrder = defaults.stringArray(forKey: Keys.audioSourceOrder) ?? []
        disabledAudioSourcePlatforms = Set(defaults.stringArray(forKey: Keys.disabledAudioSourcePlatforms) ?? [])
        customLyricsSourceOrderEnabled = defaults.object(forKey: Keys.customLyricsSourceOrderEnabled) as? Bool ?? false
        lyricsSourceOrder = defaults.stringArray(forKey: Keys.lyricsSourceOrder) ?? []
        disabledLyricsSources = Set(defaults.stringArray(forKey: Keys.disabledLyricsSources) ?? [])
        alphabetIndexBarEnabled = defaults.object(forKey: Keys.alphabetIndexBarEnabled) as? Bool ?? true
        artistBioAndLatestReleaseEnabled = defaults.object(forKey: Keys.artistBioAndLatestReleaseEnabled) as? Bool ?? true
        // A size somebody chose stays chosen; the untouched default becomes automatic.
        audioCacheAutomatic = defaults.object(forKey: Keys.audioCacheAutomatic) as? Bool
            ?? (defaults.object(forKey: Keys.audioCacheSizeMB) as? Int).map { $0 == AudioCache.defaultMaximumSizeMB } ?? true
        let storedAudioCacheSizeMB = defaults.object(forKey: Keys.audioCacheSizeMB) as? Int
            ?? AudioCache.defaultMaximumSizeMB
        let normalizedAudioCacheSizeMB = Self.normalizedAudioCacheSizeMB(storedAudioCacheSizeMB)
        audioCacheSizeMB = normalizedAudioCacheSizeMB
        defaults.set(normalizedAudioCacheSizeMB, forKey: Keys.audioCacheSizeMB)
        storageLimitIncludedCategories = Self.loadStorageLimitIncludedCategories(from: defaults)
        appearance = defaults.string(forKey: Keys.appearance).flatMap(AppAppearance.init) ?? .auto
        defaults.removeObject(forKey: "settings.nowPlayingMode")
        showLyricsTranslation = defaults.object(forKey: Keys.showTranslation) as? Bool ?? true
        // Carry over the old on/off romaji toggle for anyone who had it on.
        let storedAnnotation = defaults.string(forKey: Keys.annotation).flatMap(LyricsAnnotation.init)
            ?? (defaults.bool(forKey: Keys.showRomaji) ? .romaji : .off)
        // Furigana no longer has a settings entry; keep only the romaji toggle.
        let annotation = storedAnnotation == .furigana ? LyricsAnnotation.off : storedAnnotation
        lyricsAnnotation = annotation
        defaults.set(annotation.rawValue, forKey: Keys.annotation)
        verbatimLyrics = defaults.object(forKey: Keys.verbatimLyrics) as? Bool ?? true
        Keys.legacySourceKeys.forEach(defaults.removeObject(forKey:))
        autoCheckUpdates = defaults.object(forKey: Keys.autoCheckUpdates) as? Bool ?? true
        showDesktopLyrics = defaults.object(forKey: Keys.desktopLyrics) as? Bool ?? false
        let storedAutomix = defaults.object(forKey: Keys.automix) as? Bool ?? false
        automixEnabled = storedAutomix
        gaplessPlaybackEnabled = defaults.object(forKey: Keys.gaplessPlaybackEnabled) as? Bool ?? !storedAutomix
        motionCoverFallbackBreathingEnabled = defaults.object(forKey: Keys.motionCoverFallbackBreathingEnabled) as? Bool ?? true
        let storedEnhanced = defaults.object(forKey: Keys.enhancedFeaturesEnabled) as? Bool ?? true
        enhancedFeaturesEnabled = storedEnhanced
        enhancedEasterEggUnlocked = defaults.object(forKey: Keys.enhancedEasterEggUnlocked) as? Bool ?? storedEnhanced
        localAudioLibraryEnabled = defaults.object(forKey: Keys.localAudioLibraryEnabled) as? Bool ?? false
        localPlaylistsEnabled = defaults.object(forKey: Keys.localPlaylistsEnabled) as? Bool ?? false
        showRecentCollectionsSection = defaults.object(forKey: Keys.showRecentCollectionsSection) as? Bool ?? false
        showLibraryPlaylistsSection = defaults.object(forKey: Keys.showLibraryPlaylistsSection) as? Bool ?? true
        showLibraryPodcastsSection = defaults.object(forKey: Keys.showLibraryPodcastsSection) as? Bool ?? true
        showLibraryAlbumsSection = defaults.object(forKey: Keys.showLibraryAlbumsSection) as? Bool ?? true
        homeSnapshotCacheEnabled = defaults.object(forKey: Keys.homeSnapshotCacheEnabled) as? Bool ?? true
        hideHomePlaylistsAndRadios = defaults.object(forKey: Keys.hideHomePlaylistsAndRadios) as? Bool ?? false
        compactFeaturedCards = defaults.object(forKey: Keys.compactFeaturedCards) as? Bool ?? false
        featuredCardOrder = defaults.stringArray(forKey: Keys.featuredCardOrder) ?? []
        collapsedLibraryProviders = Set(defaults.stringArray(forKey: Keys.collapsedLibraryProviders) ?? [])
        mergedCollectionEnabled = defaults.object(forKey: Keys.mergedCollectionEnabled) as? Bool ?? true
        mergedCollectionIncludeAllLiked = defaults.object(forKey: Keys.mergedCollectionIncludeAllLiked) as? Bool ?? true
        mergedCollectionDedupSameSong = defaults.object(forKey: Keys.mergedCollectionDedupSameSong) as? Bool ?? true
        mergedCollectionSortModeRaw = defaults.string(forKey: Keys.mergedCollectionSortMode) ?? "interleaved"
        lowPowerMode = defaults.object(forKey: Keys.lowPowerMode) as? Bool ?? false
        preferHighestQualityOverSpeed = defaults.object(forKey: Keys.preferHighestQualityOverSpeed) as? Bool ?? true
        embedAudioMetadataOnDownload = defaults.object(forKey: Keys.embedAudioMetadataOnDownload) as? Bool ?? true
        titleMarqueeEnabled = defaults.object(forKey: Keys.titleMarqueeEnabled) as? Bool ?? true

        Keys.legacyAutoMixKeys.forEach(defaults.removeObject(forKey:))
        #if os(iOS)
        keepNowPlayingAwake = defaults.bool(forKey: Keys.keepNowPlayingAwake)
        // Simple mixing defaults off (upstream). The enhanced build's V2
        // migration forced this on, so reset it once (V3); afterwards the
        // stored value is the user's choice.
        if !defaults.bool(forKey: Keys.mixWithOtherAppsMigratedV3) {
            defaults.set(true, forKey: Keys.mixWithOtherAppsMigratedV3)
            defaults.set(false, forKey: Keys.mixWithOtherApps)
            mixWithOtherApps = false
        } else {
            mixWithOtherApps = defaults.bool(forKey: Keys.mixWithOtherApps)
        }
        // Carry over the enhanced build's lock-screen lyrics switch when the
        // upstream key has no value yet; otherwise default on.
        if let storedShowLockScreenLyrics = defaults.object(forKey: Keys.showLockScreenLyrics) as? Bool {
            showLockScreenLyrics = storedShowLockScreenLyrics
        } else if let legacyLockScreenLyrics = defaults.object(forKey: "settings.lockScreenLyricsEnabled") as? Bool {
            showLockScreenLyrics = legacyLockScreenLyrics
            defaults.set(legacyLockScreenLyrics, forKey: Keys.showLockScreenLyrics)
        } else {
            showLockScreenLyrics = true
        }
        motionCoverEnabled = defaults.bool(forKey: Keys.motionCover)
        motionCoverDataSaverEnabled = defaults.bool(forKey: Keys.motionCoverDataSaverEnabled)
        shakeToRotate = defaults.bool(forKey: Keys.shakeToRotate)
        #endif
        syncLikeToAllSignedInPlatforms = defaults.object(forKey: Keys.syncLikeToAllSignedInPlatforms) as? Bool ?? false
        chorusPreviewModeEnabled = defaults.object(forKey: Keys.chorusPreviewModeEnabled) as? Bool ?? false
        let storedChorusDuration = defaults.object(forKey: Keys.chorusPreviewDurationSeconds) as? Int ?? 30
        chorusPreviewDurationSeconds = Self.normalizedChorusPreviewDurationSeconds(storedChorusDuration)
        chorusPreviewScopeRaw = defaults.string(forKey: Keys.chorusPreviewScope) ?? "all"
        chorusHighlightStyle = defaults.string(forKey: Keys.chorusHighlightStyle).flatMap(ChorusHighlightStyle.init) ?? .classicRed
        aiStemsEnabled = defaults.object(forKey: Keys.aiStemsEnabled) as? Bool ?? false
        aiStemsFloatingButtonEnabled = defaults.object(forKey: Keys.aiStemsFloatingButtonEnabled) as? Bool ?? false
        equalizerFeatureEnabled = defaults.object(forKey: Keys.equalizerFeature) as? Bool ?? true
        // Default is the ripple transition; only an explicitly stored
        // `.normal` (switch turned off) stays off. A stored `.ripple2`
        // from the old three-way picker migrates to plain `.ripple`.
        if let rawTransition = defaults.string(forKey: Keys.coverTransitionStyle),
           let parsedTransition = CoverTransitionStyle(rawValue: rawTransition) {
            coverTransitionStyle = parsedTransition == .ripple2 ? .ripple : parsedTransition
        } else {
            coverTransitionStyle = .ripple
        }
        ripple2Strength = min(max(defaults.object(forKey: Keys.ripple2Strength) as? Double ?? 25, 5), 60)
        ripple2Density = min(max(defaults.object(forKey: Keys.ripple2Density) as? Double ?? 20, 5), 45)
        ripple2Duration = min(max(defaults.object(forKey: Keys.ripple2Duration) as? Double ?? 2.0, 0.6), 4.0)
        ripple2Softness = min(max(defaults.object(forKey: Keys.ripple2Softness) as? Double ?? 100, 20), 240)
        aggregateRoamingEnabled = defaults.object(forKey: Keys.aggregateRoamingEnabled) as? Bool ?? true
        aggregateRoamingProviders = defaults.stringArray(forKey: Keys.aggregateRoamingProviders) ?? []
        aggregateRoamingModes = (defaults.dictionary(forKey: Keys.aggregateRoamingModes) as? [String: String]) ?? [:]
        if let selData = defaults.data(forKey: Keys.aggregateRoamingSelections),
           let decoded = try? JSONDecoder().decode([String: [String]].self, from: selData) {
            aggregateRoamingSelections = decoded
        } else {
            aggregateRoamingSelections = [:]
        }
        if let wtData = defaults.data(forKey: Keys.aggregateRoamingWeights),
           let decoded = try? JSONDecoder().decode([String: Int].self, from: wtData) {
            aggregateRoamingWeights = decoded
        } else {
            aggregateRoamingWeights = [:]
        }
        aggregateRoamingTasteBoostEnabled = defaults.object(forKey: Keys.aggregateRoamingTasteBoostEnabled) as? Bool ?? true
        autoResumeOnHeadphonesReconnect = defaults.object(forKey: Keys.autoResumeOnHeadphonesReconnect) as? Bool ?? true
        autoPlayOnLaunchEnabled = defaults.object(forKey: Keys.autoPlayOnLaunchEnabled) as? Bool ?? false
        if let rawActionItems = defaults.stringArray(forKey: Keys.playerActionBarItems) {
            playerActionBarItems = PlayerActionBarItem.decoded(from: rawActionItems)
        } else {
            playerActionBarItems = PlayerActionBarItem.defaultItems
        }
        desktopLyricsCentered = defaults.object(forKey: Keys.desktopLyricsCentered) as? Bool ?? false
        wideCoverFlowEnabled = defaults.object(forKey: Keys.wideCoverFlowEnabled) as? Bool ?? true
        showMainWindowAmbientBackground = defaults.bool(forKey: Keys.mainWindowAmbientBackground)
        let storedAmbientBackgroundIntensity = defaults.object(
            forKey: Keys.mainWindowAmbientBackgroundIntensity
        ) as? Double ?? 1
        mainWindowAmbientBackgroundIntensity = min(
            max(storedAmbientBackgroundIntensity, Self.mainWindowAmbientBackgroundIntensityRange.lowerBound),
            Self.mainWindowAmbientBackgroundIntensityRange.upperBound
        )
        let legacyAutoDriving = defaults.object(forKey: Keys.autoDrivingModeOnBluetooth) as? Bool ?? true
        autoDrivingModeOnBluetooth = legacyAutoDriving
        if let rawTrigger = defaults.string(forKey: Keys.bluetoothDrivingTriggerMode),
           let parsedTrigger = BluetoothDrivingTriggerMode(rawValue: rawTrigger) {
            bluetoothDrivingTriggerMode = parsedTrigger
        } else {
            bluetoothDrivingTriggerMode = legacyAutoDriving ? .carDevicesOnly : .manualOnly
        }
        if let data = defaults.data(forKey: Keys.bluetoothDeviceClassifications),
           let decoded = try? JSONDecoder().decode([String: BluetoothDeviceKind].self, from: data) {
            bluetoothDeviceClassifications = decoded
        } else {
            bluetoothDeviceClassifications = [:]
        }
        knownBluetoothDevices = defaults.stringArray(forKey: Keys.knownBluetoothDevices) ?? []
        drivingModeHideLyrics = defaults.object(forKey: Keys.drivingModeHideLyrics) as? Bool ?? true
        drivingModeKeepAwake = defaults.object(forKey: Keys.drivingModeKeepAwake) as? Bool ?? true
        carPlayNowPlayingLyricsEnabled = defaults.object(forKey: Keys.carPlayNowPlayingLyricsEnabled) as? Bool ?? true
        carPlayDynamicLyricsPromptEnabled = defaults.object(forKey: Keys.carPlayDynamicLyricsPromptEnabled) as? Bool ?? true
        enforceBluetoothCarControl = defaults.object(forKey: Keys.enforceBluetoothCarControl) as? Bool ?? true
        let storedBluetoothLyrics = defaults.object(forKey: Keys.bluetoothDeviceLyricsEnabled) as? Bool
            ?? defaults.object(forKey: Keys.carBluetoothLyricsEnabled) as? Bool
            ?? false
        bluetoothDeviceLyricsEnabled = storedBluetoothLyrics
        carBluetoothLyricsEnabled = storedBluetoothLyrics
        carBluetoothLyricsMode = defaults.string(forKey: Keys.carBluetoothLyricsMode)
            .flatMap(CarBluetoothLyricsMode.init) ?? .title
        carLyricOffset = (defaults.object(forKey: Keys.carLyricOffset) as? Double)
            .flatMap { $0.isFinite ? min(5, max(-2, $0)) : nil }

        lockScreenFullScreenArtworkEnabled = defaults.object(forKey: Keys.lockScreenFullScreenArtworkEnabled) as? Bool ?? true
        lockScreenFaceFramingEnabled = defaults.object(forKey: Keys.lockScreenFaceFramingEnabled) as? Bool ?? true
        detailMotionCoversEnabled = defaults.object(forKey: Keys.detailMotionCoversEnabled) as? Bool ?? true
        duetLyricsRightAligned = defaults.object(forKey: Keys.duetLyricsRightAligned) as? Bool ?? true
        compactIPhoneTrackSubtitle = defaults.object(forKey: Keys.compactIPhoneTrackSubtitle) as? Bool ?? true
        lyricsTapMiniCoverReturnsToCover = defaults.object(forKey: Keys.lyricsTapMiniCoverReturnsToCover) as? Bool ?? true
        lockPortraitLyricsControls = defaults.object(forKey: Keys.lockPortraitLyricsControls) as? Bool ?? false
        lyricsAutoFullscreenSeconds = Self.normalizedLyricsAutoFullscreenSeconds(
            defaults.object(forKey: Keys.lyricsAutoFullscreenSeconds) as? Int ?? 15)
        #if os(iOS)
        dynamicIslandPullDownEnabled = defaults.object(forKey: Keys.dynamicIslandPullDownEnabled) as? Bool ?? true
        #else
        dynamicIslandPullDownEnabled = defaults.object(forKey: Keys.dynamicIslandPullDownEnabled) as? Bool ?? false
        #endif
        listeningStatsEnabled = defaults.object(forKey: Keys.listeningStatsEnabled) as? Bool ?? true
        // v1.6.4 volume-sync migration: iOS playback now follows the real system
        // media volume with unity (1.0) software gain, so drop the legacy persisted
        // in-app gain (default 0.8) that used to stack underneath hardware volume.
        if !defaults.bool(forKey: Keys.volumeSyncMigratedV164) {
            defaults.set(true, forKey: Keys.volumeSyncMigratedV164)
            #if os(iOS) && !targetEnvironment(simulator)
            defaults.removeObject(forKey: "player.volume")
            #endif
        }
        tapArtworkToToggleLyrics = defaults.object(forKey: Keys.tapArtworkToToggleLyrics) as? Bool ?? false
        hiddenLibraryPlaylistIDs = Set(defaults.stringArray(forKey: Keys.hiddenLibraryPlaylistIDs) ?? [])
        hiddenLibraryPodcastIDs = Set((defaults.array(forKey: Keys.hiddenLibraryPodcastIDs) as? [Int]) ?? [])
        let storedReportAuthor = defaults.string(forKey: Keys.reportPosterAuthorName)?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        reportPosterAuthorName = (storedReportAuthor?.isEmpty == false) ? storedReportAuthor! : "7obu"
    }
}

extension Notification.Name {
    static let codaLowPowerModeChanged = Notification.Name("coda.lowPowerModeChanged")
    static let codaEnhancedFeaturesChanged = Notification.Name("coda.enhancedFeaturesChanged")
    static let codaAIStemsEnabledChanged = Notification.Name("coda.aiStemsEnabledChanged")
    static let codaCarPlayDidConnect = Notification.Name("coda.carPlayDidConnect")
    static let codaCarPlaySettingsChanged = Notification.Name("coda.carPlaySettingsChanged")
}

/// Pure policy governing smart audio coexistence with third-party apps (Douyin, Bilibili,
/// WeChat voice, Safari videos, games) while preserving Lock Screen, Control Center, and
/// Dynamic Island playback controls.
/// Ported from mihua17 v1.5.1; locally `smartCoexistence` is fed by the existing
/// `mixWithOtherApps` setting (its meaning/default are unchanged).
enum AudioInterruptionRecoveryPolicy {
    static let maxImplicitAutoResumeSeconds: TimeInterval = 180
    static let requiredSilentWatcherTicks: Int = 2

    static func shouldReclaimNowPlaying(
        smartCoexistence: Bool,
        hasCurrentTrack: Bool,
        otherAudioPlaying: Bool,
        isAudioSessionInterrupted: Bool = false,
        isAppActive: Bool = true,
        hasVoiceMicRoute: Bool = false
    ) -> Bool {
        guard smartCoexistence,
              hasCurrentTrack,
              isAppActive,
              !otherAudioPlaying,
              !isAudioSessionInterrupted,
              !hasVoiceMicRoute else { return false }
        return true
    }

    static func shouldAutoResume(
        smartCoexistence: Bool,
        wasPlayingBeforeInterruption: Bool,
        hasShouldResumeOption: Bool,
        interruptionDuration: TimeInterval,
        otherAudioPlaying: Bool
    ) -> Bool {
        guard wasPlayingBeforeInterruption, !otherAudioPlaying else { return false }
        if hasShouldResumeOption { return true }
        guard smartCoexistence else { return false }
        return interruptionDuration >= 0 && interruptionDuration <= maxImplicitAutoResumeSeconds
    }

    /// Watcher fallback ONLY recovers when another app was genuinely observed outputting audio
    /// (`sawOtherAudioActive == true`) and then stopped without sending `.ended`.
    /// When `sawOtherAudioActive == false` (e.g. WeChat/QQ voice message recording, phone call,
    /// Siri, dictation where `isOtherAudioPlaying` remains `false`), the watcher MUST stay silent
    /// so Coda never hijacks or cuts off the user's microphone recording; recovery happens cleanly
    /// upon `.interruptionNotification(.ended)`.
    static func shouldTriggerWatcherRecovery(
        consecutiveSilentTicks: Int,
        otherAudioPlaying: Bool,
        smartCoexistence: Bool,
        sawOtherAudioActive: Bool = true,
        isAudioSessionInterrupted: Bool = false
    ) -> Bool {
        guard smartCoexistence, sawOtherAudioActive, !otherAudioPlaying, !isAudioSessionInterrupted else {
            return false
        }
        return consecutiveSilentTicks >= requiredSilentWatcherTicks
    }
}

/// Pure policy preventing Coda from ever stealing or blocking iOS microphone sessions
/// (WeChat/QQ voice messages, voice-to-text input, system keyboard dictation, phone calls, Siri)
/// whether music is paused, idle, or playing in the background.
enum AudioSessionActivationPolicy {
    enum RouteChangeKind: Equatable {
        case newDeviceAvailable
        case oldDeviceUnavailable
        case categoryChange
        case override
        case other
    }

    /// Reacting to `.categoryChange` or `.override` by calling `setCategory(.playback)` + `setActive(true)`
    /// immediately hijacks WeChat/QQ/dictation `.playAndRecord` microphone sessions even when Coda is paused.
    static func shouldReactivateOnRouteChange(
        kind: RouteChangeKind,
        isPlaying: Bool,
        isInterrupted: Bool,
        hasVoiceMicRoute: Bool
    ) -> Bool {
        guard kind == .newDeviceAvailable else { return false }
        return isPlaying && !isInterrupted && !hasVoiceMicRoute
    }

    /// Deactivate the iOS audio session cleanly when entering background while not playing
    /// (unless temporarily paused by headphone ear-detection waiting for automatic ear-in resume).
    static func shouldDeactivateOnBackground(
        isPlaying: Bool,
        hasPendingHeadphoneAutoResume: Bool
    ) -> Bool {
        !isPlaying && !hasPendingHeadphoneAutoResume
    }

    /// Automatic car/Bluetooth metadata refreshes may only re-activate `AVAudioSession` while
    /// actively playing and uninterrupted; user-initiated refreshes require foreground and no active mic route.
    static func shouldActivateOnCarRefresh(
        userInitiated: Bool,
        isPlaying: Bool,
        isInterrupted: Bool,
        isAppActive: Bool,
        hasVoiceMicRoute: Bool
    ) -> Bool {
        guard !isInterrupted, !hasVoiceMicRoute else { return false }
        if userInitiated {
            return isAppActive
        }
        return isPlaying
    }

    /// Guard interruption-end resumption against active secondary-audio silence hints or active voice-mic routes.
    static func shouldResumeAfterInterruptionEnd(
        smartCoexistence: Bool,
        wasPlayingBeforeInterruption: Bool,
        hasShouldResumeOption: Bool,
        interruptionDuration: TimeInterval,
        otherAudioPlaying: Bool,
        secondaryAudioShouldBeSilenced: Bool,
        hasVoiceMicRoute: Bool
    ) -> Bool {
        guard !secondaryAudioShouldBeSilenced, !hasVoiceMicRoute else { return false }
        return AudioInterruptionRecoveryPolicy.shouldAutoResume(
            smartCoexistence: smartCoexistence,
            wasPlayingBeforeInterruption: wasPlayingBeforeInterruption,
            hasShouldResumeOption: hasShouldResumeOption,
            interruptionDuration: interruptionDuration,
            otherAudioPlaying: otherAudioPlaying
        )
    }
}

/// Pure policy governing automatic resume when AirPods / Bluetooth / wired headphones
/// are worn back or reconnected after playback paused due to removing/disconnecting them.
enum HeadphoneAutoResumePolicy {
    /// Maximum time after taking headphones off during which putting them back on resumes automatically (15 min).
    static let maxAutoResumeWindowSeconds: TimeInterval = 900

    static func shouldAutoResume(
        enabled: Bool,
        pausedByHeadphoneRemovalAt: Date?,
        now: Date = Date(),
        hasCurrentTrack: Bool,
        isPlaying: Bool,
        isHeadphoneRoute: Bool,
        otherAudioPlaying: Bool
    ) -> Bool {
        guard enabled,
              hasCurrentTrack,
              !isPlaying,
              isHeadphoneRoute,
              !otherAudioPlaying,
              let pausedAt = pausedByHeadphoneRemovalAt else { return false }
        let elapsed = now.timeIntervalSince(pausedAt)
        return elapsed >= 0 && elapsed <= maxAutoResumeWindowSeconds
    }
}

/// Customizable items available for the Now Playing bottom action/utility bar.
/// Users can add, remove, and drag-reorder any combination in Settings.
/// (Folia / driving mode / karaoke / lyric-share items are not ported.)
enum PlayerActionBarItem: String, CaseIterable, Identifiable, Codable, Sendable {
    case chorus
    case driving
    case comments
    case queue
    case lyrics
    case quickHub
    case sleepTimer
    case similarSongs
    case playbackSpeed
    case abLoop
    case download
    case addToPlaylist
    case transition

    var id: String { rawValue }

    /// Familiar default toolbar matching the stock Now Playing bar.
    static let defaultItems: [PlayerActionBarItem] = [
        .chorus, .comments, .queue, .lyrics,
    ]

    var title: String {
        switch self {
        case .chorus: return "高潮直达 / 速听"
        case .driving: return "车载驾驶模式"
        case .comments: return "歌曲评论"
        case .queue: return "待播清单 / 历史"
        case .lyrics: return "经典歌词"
        case .quickHub: return "快捷插件面板"
        case .sleepTimer: return "睡眠定时"
        case .similarSongs: return "相似歌曲"
        case .playbackSpeed: return "倍速调节"
        case .abLoop: return "A-B 片段循环"
        case .download: return "一键下载"
        case .addToPlaylist: return "收藏到歌单"
        case .transition: return "歌曲过渡"
        }
    }

    var subtitle: String {
        switch self {
        case .chorus: return "短按跳高潮，长按/右键开启高潮速听连播"
        case .driving: return "大字大按钮防误触驾驶模式"
        case .comments: return "查看当前歌曲热门评论"
        case .queue: return "查看待播队列、定位歌曲与播放历史"
        case .lyrics: return "在专辑封面与滚动歌词之间快速切换"
        case .quickHub: return "一键打开快捷插件面板（音效、伴奏、K歌等）"
        case .sleepTimer: return "快捷设置倒计时或本曲播完停止"
        case .similarSongs: return "发现同风格曲目，试听不打断歌词页"
        case .playbackSpeed: return "快捷切换 0.75x – 1.5x 变速不变调"
        case .abLoop: return "点选 A/B 两点自动复读练唱或扒谱"
        case .download: return "一键缓存离线播放（已下载绿色高亮）"
        case .addToPlaylist: return "快速将当前歌曲收入个人歌单"
        case .transition: return "快捷切换普通切歌、无间隙播放与 AutoMix 智能混音/交叉淡化"
        }
    }

    var systemImage: String {
        switch self {
        case .chorus: return "flame.fill"
        case .driving: return "car.fill"
        case .comments: return "text.bubble"
        case .queue: return "list.bullet"
        case .lyrics: return "quote.bubble"
        case .quickHub: return "puzzlepiece.extension.fill"
        case .sleepTimer: return "moon.zzz.fill"
        case .similarSongs: return "sparkles"
        case .playbackSpeed: return "gauge.with.dots.needle.67percent"
        case .abLoop: return "repeat.1.circle"
        case .download: return "arrow.down.circle"
        case .addToPlaylist: return "text.badge.plus"
        case .transition: return "arrow.triangle.merge"
        }
    }

    /// Deduplicates while preserving order; falls back to defaults if empty so the user is never stranded.
    static func normalized(_ items: [PlayerActionBarItem]) -> [PlayerActionBarItem] {
        var seen: Set<PlayerActionBarItem> = []
        var result: [PlayerActionBarItem] = []
        for item in items where seen.insert(item).inserted {
            result.append(item)
        }
        return result.isEmpty ? defaultItems : result
    }

    static func decoded(from rawValues: [String]) -> [PlayerActionBarItem] {
        let parsed = rawValues.compactMap(PlayerActionBarItem.init(rawValue:))
        return normalized(parsed)
    }
}

/// Stable keys for unified ordering of official music platforms and imported custom sources.
enum AudioSourcePreferenceKey {
    static func platform(_ provider: MusicProvider) -> String {
        "platform:\(provider.rawValue)"
    }

    static func custom(_ scriptID: String) -> String {
        "custom:\(scriptID)"
    }

    static func provider(from key: String) -> MusicProvider? {
        guard key.hasPrefix("platform:") else { return nil }
        return MusicProvider(rawValue: String(key.dropFirst("platform:".count)))
    }

    static func customID(from key: String) -> String? {
        guard key.hasPrefix("custom:") else { return nil }
        return String(key.dropFirst("custom:".count))
    }

    static func rank(for key: String, order: [String]) -> Int {
        order.firstIndex(of: key) ?? Int.max
    }
}
