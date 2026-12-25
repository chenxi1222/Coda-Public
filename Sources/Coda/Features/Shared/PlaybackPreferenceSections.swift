import SwiftUI

/// Where playback looks for audio: automatic (the platforms and the custom
/// sources at once), official only, or the custom sources only. Shown only in
/// 音源优选.
struct PlaybackSourceModeSection: View {
    @ObservedObject private var settings = SettingsManager.shared
    @ObservedObject private var customSources = CustomSourceStore.shared

    var body: some View {
        Section {
            Picker("音源", selection: $settings.playbackSourceMode) {
                ForEach(PlaybackSourceMode.allCases) { mode in
                    Text(mode.title).tag(mode)
                }
            }
            .pickerStyle(.segmented)
            .accessibilityIdentifier("playbackSourceMode")
        } header: {
            Text("音源")
        } footer: {
            Text(footer)
        }
    }

    private var footer: String {
        var text = settings.playbackSourceMode.summary
        if settings.playbackSourceMode.usesCustom, !customSources.hasEnabledSources {
            text += settings.playbackSourceMode == .custom
                ? String(localized: "当前没有启用的自定义音源，歌曲将无法播放。")
                : String(localized: "当前没有启用的自定义音源，只会使用官方接口。")
        }
        return text + String(localized: "已下载和已缓存的歌曲优先从本地播放。")
    }
}

/// The expected quality on each kind of network, picked from a menu. The
/// row of the network the device is on is the playback preference; changing
/// it switches the song that is playing.
struct PlaybackQualitySection: View {
    @ObservedObject private var settings = SettingsManager.shared

    var body: some View {
        Section {
            QualityMenuRow(metered: false)
            QualityMenuRow(metered: true)
            Toggle(isOn: $settings.preferSpatialAudio) {
                Label("优先全景声", systemImage: "headphones")
            }
            .tint(Theme.accent)
            .accessibilityIdentifier("preferSpatialAudio")
            Toggle(isOn: $settings.stallAutoSwitchEnabled) {
                Label("卡顿自动换源", systemImage: "arrow.triangle.2.circlepath")
            }
            .tint(Theme.accent)
            .accessibilityIdentifier("stallAutoSwitchEnabled")
            if settings.stallAutoSwitchEnabled {
                StallThresholdPickerRow()
                StallStrategyPickerRow()
            }
        } header: {
            Text("播放音质")
        } footer: {
            Text("按当前网络使用对应的期望音质：标准 128k、较高 192k、高品质 320k、无损 16bit、Hi-Res 24bit；“母带”只在找不到母带时降级，“最高”为音源可提供的最高音质。音源达不到期望音质时，使用能找到的最高音质。开启“优先全景声”后先查找杜比全景声等全景声版本，没有时按期望音质播放，从下一首歌开始生效。开启“卡顿自动换源”后，播放中 30 秒内连续触发二次缓冲达到设定次数时，自动为当前歌曲切换其他音源或降级并断点续播，不修改全局期望音质。")
        }
    }
}

private struct StallThresholdPickerRow: View {
    @ObservedObject private var settings = SettingsManager.shared

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                Label("连续卡顿触发次数", systemImage: "waveform.path.ecg")
                Spacer(minLength: 8)
                Text(String(localized: "\(settings.stallAutoSwitchThreshold) 次"))
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(Theme.accent)
                    .monospacedDigit()
            }
            HStack(spacing: 8) {
                ForEach(Array(SettingsManager.stallAutoSwitchThresholdRange), id: \.self) { count in
                    let selected = settings.stallAutoSwitchThreshold == count
                    Button {
                        settings.stallAutoSwitchThreshold = count
                    } label: {
                        Text(String(localized: "\(count) 次"))
                            .font(.caption.weight(selected ? .semibold : .regular))
                            .monospacedDigit()
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 6)
                            .foregroundStyle(selected ? Color.white : Color.secondary)
                            .background(
                                selected ? Theme.accent : Color.primary.opacity(0.06),
                                in: RoundedRectangle(cornerRadius: 8, style: .continuous)
                            )
                            .contentShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(String(localized: "连续卡顿 \(count) 次触发"))
                    .accessibilityAddTraits(selected ? .isSelected : [])
                }
            }
        }
        .padding(.vertical, 4)
        .accessibilityIdentifier("stallAutoSwitchThreshold")
    }
}

private struct StallStrategyPickerRow: View {
    @ObservedObject private var settings = SettingsManager.shared

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Label("切换策略", systemImage: "arrow.left.arrow.right")
            VStack(spacing: 6) {
                ForEach(PlaybackStallSwitchStrategy.allCases) { strategy in
                    let selected = settings.stallAutoSwitchStrategy == strategy
                    Button {
                        settings.stallAutoSwitchStrategy = strategy
                    } label: {
                        HStack(spacing: 8) {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(strategy.title)
                                    .font(.subheadline.weight(selected ? .semibold : .regular))
                                    .foregroundStyle(selected ? Theme.accent : .primary)
                                Text(strategy.detail)
                                    .font(.caption2)
                                    .foregroundStyle(.secondary)
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                            Spacer(minLength: 8)
                            Image(systemName: selected ? "checkmark.circle.fill" : "circle")
                                .font(.body)
                                .foregroundStyle(selected ? Theme.accent : Color.secondary.opacity(0.45))
                        }
                        .padding(.horizontal, 10)
                        .padding(.vertical, 8)
                        .background(
                            selected ? Theme.accent.opacity(0.12) : Color.primary.opacity(0.04),
                            in: RoundedRectangle(cornerRadius: 8, style: .continuous)
                        )
                        .overlay {
                            RoundedRectangle(cornerRadius: 8, style: .continuous)
                                .strokeBorder(selected ? Theme.accent.opacity(0.45) : Color.clear, lineWidth: 1)
                        }
                        .contentShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                    }
                    .buttonStyle(.plain)
                    .accessibilityAddTraits(selected ? .isSelected : [])
                }
            }
        }
        .padding(.vertical, 4)
        .accessibilityIdentifier("stallAutoSwitchStrategy")
    }
}

private struct QualityMenuRow: View {
    let metered: Bool
    @ObservedObject private var settings = SettingsManager.shared

    private var stored: PlaybackQualityLevel {
        metered ? settings.cellularPlaybackQuality : settings.wifiPlaybackQuality
    }

    private var isActive: Bool { settings.usesCellularQuality == metered }

    private var title: String {
        #if os(iOS)
        metered ? String(localized: "移动网络播放音质") : String(localized: "Wi-Fi 播放音质")
        #else
        metered ? String(localized: "个人热点与低数据模式播放音质") : String(localized: "常规网络播放音质")
        #endif
    }

    var body: some View {
        Picker(selection: Binding(
            get: { stored },
            set: { commit($0) }
        )) {
            ForEach(PlaybackQualityLevel.allCases) { level in
                Text(menuTitle(level)).tag(level)
            }
        } label: {
            HStack(spacing: 6) {
                Label {
                    Text(title)
                } icon: {
                    Image(systemName: metered ? "antenna.radiowaves.left.and.right" : "wifi")
                        .foregroundStyle(Theme.accent)
                }
                if isActive {
                    Text("当前网络")
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(Theme.accent)
                        .padding(.horizontal, 5).padding(.vertical, 1)
                        .background(Theme.accent.opacity(0.12), in: Capsule())
                }
            }
        }
        .pickerStyle(.menu)
        .tint(Theme.accent)
        .accessibilityIdentifier(metered ? "cellularPlaybackQuality" : "wifiPlaybackQuality")
    }

    private func menuTitle(_ level: PlaybackQualityLevel) -> String {
        level == .exhigh ? String(localized: "高品质") : level.title
    }

    private func commit(_ level: PlaybackQualityLevel) {
        guard level != stored else { return }
        let player = PlayerService.shared
        if isActive, player.currentTrack != nil {
            // Writes the active row through the preference and moves the
            // song that is playing to it.
            Task { await player.switchAudioQuality(to: level.quality, alwaysHighest: level == .highest) }
        } else if metered {
            settings.cellularPlaybackQuality = level
        } else {
            settings.wifiPlaybackQuality = level
        }
    }
}
