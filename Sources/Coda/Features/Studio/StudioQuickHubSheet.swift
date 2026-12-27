import SwiftUI

/// Central presentation coordinator for Coda's Quick Plugin & Controls Hub.
/// 移植自增强版（裁剪版）：仅聚合已移植功能（专业音效 / 升降调 / AI 分轨伴奏 / K 歌 / 聚合漫游 /
/// 听歌识曲 / 音源优选 / 听歌报告 / 运行日志 / 播放页功能栏自定义）；Folia 舞台与投屏、
/// 本地音乐、锁屏/车机歌词、省电与音源仓库更新等
/// 未移植项已剔除。增强版的双指长按宿主（TwoFingerLongPressHost）依赖主窗口
/// 接线与 enhancedFeaturesEnabled 开关，本批未移植，入口走播放页更多菜单与设置。
@MainActor
final class StudioQuickHubController: ObservableObject {
    static let shared = StudioQuickHubController()
    @Published var isPresented = false

    func open() {
        isPresented = true
    }
}

/// Unified Quick Plugin & Controls Hub, opened from the Now Playing more menu
/// or from Settings.
struct StudioQuickHubSheet: View {
    @Environment(\.dismiss) private var dismiss
    @EnvironmentObject private var player: PlayerService
    @ObservedObject private var settings = SettingsManager.shared
    @ObservedObject private var studio = AudioStudioManager.shared
    @ObservedObject private var roaming = AggregateRoamingService.shared

    @State private var activeModal: ModalDestination?

    private enum ModalDestination: String, Identifiable {
        case effects
        case tuning
        case accompaniment
        case karaoke
        case recognition
        case stats
        case runLog
        case aggregateRoaming
        case playerActionBar
        case listenTogether
        case aiAssistant

        var id: String { rawValue }
    }

    var body: some View {
        NavigationStack {
            List {
                Section {
                    Button {
                        activeModal = .aggregateRoaming
                    } label: {
                        HStack {
                            Label("跨平台聚合漫游", systemImage: "dot.radiowaves.left.and.right")
                                .foregroundStyle(.primary)
                            Spacer()
                            Text(roaming.isActiveSession ? "漫游中" : "一键混播")
                                .font(.caption)
                                .foregroundStyle(roaming.isActiveSession ? Theme.accent : .secondary)
                            Image(systemName: "chevron.right")
                                .font(.caption2.weight(.semibold))
                                .foregroundStyle(.tertiary)
                        }
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                } header: {
                    Text("常用快捷入口")
                } footer: {
                    Text("完整外观与播放设置均已统一归口至「设置」，这里仅保留高频随手开关与工具。")
                }

                Section {
                    LazyVGrid(columns: [GridItem(.flexible(), spacing: 10), GridItem(.flexible(), spacing: 10)], spacing: 10) {
                        quickTile("专业音效", subtitle: studio.fxEnabled ? "已开启" : "原声直通", icon: "slider.vertical.3", tint: Theme.accent) {
                            activeModal = .effects
                        }
                        quickTile("升降调 / 调音", subtitle: studio.tuning.pitchSummary, icon: "tuningfork", tint: .orange) {
                            activeModal = .tuning
                        }
                        quickTile("伴奏与 AI 分轨", subtitle: "在线伴奏 / 本地 CoreML", icon: "waveform.and.mic", tint: .pink) {
                            activeModal = .accompaniment
                        }
                        quickTile("进入 K 歌房", subtitle: "伴奏 / 录音 / 混音", icon: "mic.fill", tint: .pink) {
                            if player.currentTrack != nil {
                                activeModal = .karaoke
                            } else {
                                ToastCenter.shared.show("请先播放一首歌曲后再进入 K 歌房")
                            }
                        }
                        quickTile("音源优选", subtitle: (settings.usesCellularQuality ? settings.cellularPlaybackQuality : settings.wifiPlaybackQuality).title, icon: "waveform.badge.plus", tint: .purple) {
                            if let track = player.currentTrack {
                                dismiss()
                                DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) {
                                    MeteredDownloadCenter.shared.playbackSourceRequest = DownloadSourceRequest(track: track)
                                }
                            } else {
                                ToastCenter.shared.show("请先播放一首歌曲后再打开音源优选")
                            }
                        }
                        quickTile("听歌识曲", subtitle: "全平台双引擎", icon: "waveform.badge.magnifyingglass", tint: .cyan) {
                            activeModal = .recognition
                        }
                        quickTile("听歌报告", subtitle: "时长统计 / 海报", icon: "chart.bar.fill", tint: .indigo) {
                            activeModal = .stats
                        }
                        quickTile("一起听", subtitle: ListenTogetherService.shared.isActive ? "房间中" : "局域网 / 远程同步", icon: "person.2.wave.2.fill", tint: .green) {
                            activeModal = .listenTogether
                        }
                        quickTile("7obuAI助手", subtitle: "功能问答 / 一键直达", icon: "sparkles", tint: .orange) {
                            activeModal = .aiAssistant
                        }
                        quickTile("播放页功能栏", subtitle: "已选 \(settings.playerActionBarItems.count) 项", icon: "square.grid.2x2", tint: .teal) {
                            activeModal = .playerActionBar
                        }
                    }
                    .listRowInsets(EdgeInsets(top: 10, leading: 12, bottom: 10, trailing: 12))
                } header: {
                    Text("快捷工具箱")
                }

                Section {
                    Button {
                        activeModal = .runLog
                    } label: {
                        HStack {
                            Label("运行日志与性能诊断", systemImage: "doc.text.magnifyingglass")
                                .foregroundStyle(.primary)
                            Spacer()
                            Image(systemName: "chevron.right")
                                .font(.caption2.weight(.semibold))
                                .foregroundStyle(.tertiary)
                        }
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                } header: {
                    Text("维护与诊断")
                } footer: {
                    Text("提示：可在播放页「更多」菜单或「设置 → 通用」中随时呼出本快捷面板。")
                }
            }
            .navigationTitle("快捷插件面板")
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("完成") { dismiss() }
                }
            }
        }
        #if os(macOS)
        .frame(minWidth: 500, idealWidth: 540, minHeight: 540, idealHeight: 620)
        #endif
        .sheet(item: $activeModal) { dest in
            switch dest {
            case .effects:
                AudioStudioSheet(initialTab: .effects).environmentObject(player)
            case .tuning:
                AudioStudioSheet(initialTab: .tuning).environmentObject(player)
            case .accompaniment:
                AudioStudioSheet(initialTab: .accompaniment).environmentObject(player)
            case .karaoke:
                if let track = player.currentTrack {
                    KaraokeStudioView(track: track).environmentObject(player)
                }
            case .recognition:
                SongRecognitionSheet().environmentObject(player)
            case .stats:
                NavigationStack {
                    ListeningReportView()
                        .toolbar {
                            ToolbarItem(placement: .confirmationAction) {
                                Button("完成") { activeModal = nil }
                            }
                        }
                }
                #if os(macOS)
                .frame(minWidth: 680, minHeight: 620)
                #endif
            case .runLog:
                NavigationStack {
                    RunLogView()
                        .toolbar {
                            ToolbarItem(placement: .confirmationAction) {
                                Button("完成") { activeModal = nil }
                            }
                        }
                }
                #if os(macOS)
                .frame(minWidth: 580, minHeight: 540)
                #endif
            case .aggregateRoaming:
                AggregateRoamingConfigSheet()
                    .environmentObject(player)
            case .playerActionBar:
                NavigationStack {
                    PlayerActionBarSettingsPage(showsDoneButton: true)
                }
            case .listenTogether:
                ListenTogetherSheet()
            case .aiAssistant:
                CodaAIAssistantSheet()
            }
        }
    }

    private func quickTile(
        _ title: String,
        subtitle: String,
        icon: String,
        tint: Color,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            HStack(spacing: 10) {
                Image(systemName: icon)
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundStyle(tint)
                    .frame(width: 32, height: 32)
                    .background(tint.opacity(0.16), in: RoundedRectangle(cornerRadius: 9, style: .continuous))
                VStack(alignment: .leading, spacing: 2) {
                    Text(title)
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                    Text(subtitle)
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                Spacer(minLength: 0)
            }
            .padding(10)
            .background(Color.primary.opacity(0.05), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        }
        .buttonStyle(.plain)
    }
}
