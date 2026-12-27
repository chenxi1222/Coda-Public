import SwiftUI

/// The same indexed rows are used in the directory search and the full controls page.
/// Keep aliases next to the feature, not on an entire section.
///
/// Ported from the enhanced build v1.6.0, trimmed to the switches this build
/// can actually bind: MV, Folia and navigation/reading-size controls have no
/// local backing store here, so their rows are omitted rather than shown as
/// dead switches. Playback-enhancement and storage-budget rows bind the same
/// stores as 音质与缓存 / 存储空间.
enum FeatureControl: String, CaseIterable {
    case enhanced = "增强版功能总开关 纯净原版 模式"
    case power = "轻量省电模式 低电量 耗电 发热"
    case effects = "专业音效与均衡器 EQ 预设"
    case stems = "AI 本地分轨 伴奏"
    case gapless = "无间隙播放 无缝衔接 歌曲过渡"
    case autoMix = "AutoMix 自动过渡 歌曲过渡 智能混音"
    case chorus = "高潮速听连播"
    case quickQuality = "音质快捷浮层 快速切换音质"
    case qualitySizes = "音质文件大小标签 显示大小"
    case splitQuality = "按网络分别设置音质 Wi-Fi 移动网络"
    case autoQueryCustom = "打开音源优选时查询自定义音源 自动查询"
    case customFallback = "自定义源未命中回退原平台"
    case liveClock = "系统播放进度跟随实时歌词 锁屏进度"
    case bufferRecovery = "连续卡顿自动换源降级 缓冲恢复"
    case unifiedControls = "统一播控 迷你播放器 播放模式"
    case storageBudget = "总占用上限 存储预算 自动清理"
    case storageBudgetAuto = "超出上限自动清理 存储" 
    case verbatim = "经典歌词逐字高亮"
    case localMusic = "本地音乐库"
    case playlists = "本地歌单"
    case merge = "跨平台融合收藏"
    case roaming = "聚合漫游"
    case playlistFiles = "M3U M3U8 本地歌单导入导出"
    case cue = "CUE 单文件无损分轨导入"
    case podcast = "长按网易云播客节目加入待播 插队"
    case ambient = "主界面跟随封面染色 强度 氛围色"
    case recenter = "封面流停留 5 秒回到当前歌 归位"
    #if os(macOS)
    case desktop = "桌面歌词"
    #else
    case resume = "从后台回来也自动续播 启动时继续播放"
    case focus = "再点探索自动聚焦搜索框 底栏"
    case artwork = "锁屏全屏动态封面"
    case lockLyrics = "锁屏文字歌词"
    case lockLeftStyle = "锁屏左键样式 红心 播放模式"
    case siri = "允许 Siri 和快捷指令控制播放"
    #endif

    struct Group {
        let title: String
        let symbol: String
        let summary: String
        let items: [FeatureControl]
    }

    static let modes: [Self] = [.enhanced, .power]
    static let groups: [Group] = {
        var sound: [Self] = [.gapless, .autoMix, .chorus, .effects, .stems, .quickQuality, .qualitySizes, .splitQuality, .autoQueryCustom, .customFallback, .bufferRecovery, .unifiedControls]
        var lyrics: [Self] = [.verbatim, .liveClock]
        var layout: [Self] = [.ambient, .recenter]
        #if os(macOS)
        lyrics.append(.desktop)
        #else
        sound += [.resume, .siri]
        lyrics += [.artwork, .lockLyrics, .lockLeftStyle]
        layout.append(.focus)
        #endif
        return [
            Group(title: "播放与音效", symbol: "waveform", summary: "歌曲过渡、均衡器、AI 分轨", items: sound),
            Group(title: "歌词与锁屏", symbol: "quote.bubble.fill", summary: "逐字歌词、锁屏封面与歌词", items: lyrics),
            Group(title: "界面与导航", symbol: "rectangle.3.group", summary: "封面染色、封面流归位", items: layout),
            Group(title: "音乐库与歌单", symbol: "music.note.list", summary: "本地导入、收藏、漫游、播客", items: [.localMusic, .playlists, .playlistFiles, .cue, .merge, .roaming, .podcast]),
            Group(title: "存储与缓存", symbol: "internaldrive", summary: "总占用上限与自动清理", items: [.storageBudget, .storageBudgetAuto])
        ]
    }()

    static func hasMatch(_ search: SettingsSearch) -> Bool {
        allCases.contains { search.matches($0.rawValue) }
    }
}
