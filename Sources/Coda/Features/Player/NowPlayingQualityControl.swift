import SwiftUI

/// The served-quality badge under the scrubber. Tapping it toggles the
/// anchored quick quality popover above the badge (with 音源优选 one tap
/// further in its footer). While AutoMix hands over to the next song, the
/// badge gives way to MeloX's 混音中 status pill.
struct NowPlayingQualityControl: View {
    @EnvironmentObject private var player: PlayerService
    @ObservedObject private var autoMix = PlayerService.shared.autoMixStatus
    @ObservedObject private var qualityMenu = NowPlayingQualityMenuController.shared
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var isMenuOpen: Bool {
        guard let trackID = player.currentTrack?.id else { return false }
        return qualityMenu.presentedTrackID == trackID
    }

    private var currentQuality: AudioQuality? {
        player.servedQuality.flatMap(AudioQuality.init(rawValue:))
    }

    private var title: String {
        // KuGou can resolve a playable stream without reporting its encoding.
        // Keep the control available without presenting the preference as fact.
        if player.audioQualityBadgeState == nil, player.currentTrack != nil {
            return String(localized: "音质")
        }
        switch player.audioQualityBadgeState {
        case .quality(let level):
            return AudioQuality(rawValue: level).map(qualityTitle) ?? String(localized: "音质")
        case .externalSource:
            return currentQuality.map(qualityTitle) ?? String(localized: "音质")
        case nil:
            return ""
        }
    }

    /// The unified name alone: the badge is short, and every platform's
    /// tier reads the same here.
    private func qualityTitle(_ quality: AudioQuality) -> String {
        quality.displayName
    }

    private var badgeQuality: AudioQuality? {
        switch player.audioQualityBadgeState {
        case .quality(let level): return AudioQuality(rawValue: level)
        case .externalSource: return currentQuality
        case nil: return nil
        }
    }

    var body: some View {
        ZStack {
            if autoMix.isActive {
                AutoMixStatusPill(status: autoMix)
                    .transition(.opacity.combined(with: .scale(scale: 0.92)))
            } else if !title.isEmpty {
                // Keep the trigger separate from the scrubber gesture.
                qualityButton
                    .transition(.opacity.combined(with: .scale(scale: 0.92)))
            }
        }
        .animation(reduceMotion ? nil : .easeInOut(duration: 0.25), value: autoMix.isActive)
    }

    /// The scrubber row's coordinate space, in which `visibleFrame` is reported.
    static let rowSpace = "nowPlayingScrubberRow"
    /// The overlay slot the badge is centred in at the row's bottom edge.
    static let slotSize = CGSize(width: 148, height: 24)

    /// The drawn capsule's frame in `rowSpace`, so the scrubber row's finger
    /// fallback can match the visible badge exactly.
    var visibleFrame: Binding<CGRect>? = nil

    /// Toggles the anchored quick quality popover (falling back to 音源优选 if
    /// no popover host is mounted); shared with the scrubber row's finger
    /// fallback (see `NowPlayingScrubber`).
    @MainActor static func open(player: PlayerService) {
        // The 混音中 status is not a control: the scrubber row's finger
        // fallback, which still holds the badge's last frame, must not open
        // the quality menu through it mid-hand-over.
        NowPlayingQualityMenuController.shared.toggle(for: player)
    }

    private var qualityButton: some View {
        Button {
            Self.open(player: player)
        } label: {
            HStack(spacing: 4) {
                if player.isSwitchingAudioQuality {
                    ProgressView().controlSize(.mini).tint(.white)
                } else if player.playsDownloadedCopy {
                    Image(systemName: "arrow.down.circle.fill")
                        .font(.system(size: 10.5, weight: .medium))
                } else if let badgeQuality,
                          [AudioQuality.lossless, .hires, .jyeffect, .sky, .jymaster].contains(badgeQuality) {
                    QualityWaveMark()
                        .stroke(style: StrokeStyle(lineWidth: 0.85, lineCap: .round, lineJoin: .round))
                        .frame(width: 15, height: 11)
                }
                Text(title)
                    .lineLimit(1)
            }
            .font(.system(size: 10.5, weight: .medium))
            .foregroundStyle(.white.opacity(isMenuOpen ? 0.96 : 0.72))
            .padding(.horizontal, 8)
            .frame(height: 22)
            .background {
                Capsule().fill(.white.opacity(isMenuOpen ? 0.16 : 0.04))
            }
            .overlay {
                Capsule().strokeBorder(.white.opacity(isMenuOpen ? 0.52 : 0.30), lineWidth: 0.75)
            }
            .animation(reduceMotion ? nil : .easeOut(duration: 0.18), value: isMenuOpen)
            .fixedSize(horizontal: true, vertical: false)
            // Taps count only on the drawn capsule, not the wider slot.
            .contentShape(Capsule())
            .anchorPreference(key: NowPlayingQualityBadgeAnchorKey.self, value: .bounds) { $0 }
            .onGeometryChange(for: CGRect.self) { $0.frame(in: .named(Self.rowSpace)) } action: { frame in
                visibleFrame?.wrappedValue = frame
            }
            .frame(maxWidth: .infinity, minHeight: 24)
        }
        .buttonStyle(QualityBadgeButtonStyle())
        .disabled(player.currentTrack == nil || player.isSwitchingAudioQuality)
        .accessibilityLabel("当前音质")
        .accessibilityValue(title)
        .accessibilityHint("展开音质快速切换菜单")
        .accessibilityIdentifier("nowPlayingAudioQuality")
    }
}

/// Subtle tactile press feedback for the scrubber's quality capsule without
/// adding any drag gesture that could contend with `PlayerSlider`.
private struct QualityBadgeButtonStyle: ButtonStyle {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .scaleEffect(configuration.isPressed && !reduceMotion ? 0.93 : 1.0)
            .opacity(configuration.isPressed ? 0.78 : 1.0)
            .animation(
                reduceMotion ? nil : (configuration.isPressed
                    ? .easeOut(duration: 0.08)
                    : .spring(response: 0.24, dampingFraction: 0.72)),
                value: configuration.isPressed
            )
    }
}

/// Three flowing strokes identify lossless/high-resolution audio without a
/// disclosure arrow. The mark remains crisp at the compact badge size.
private struct QualityWaveMark: Shape {
    func path(in rect: CGRect) -> Path {
        var path = Path()
        let width = rect.width * 0.72
        for wave in 0..<3 {
            let offset = CGFloat(wave) * rect.width * 0.14
            for step in 0...32 {
                let t = CGFloat(step) / 32
                let point = CGPoint(
                    x: rect.minX + offset + width * t,
                    y: rect.midY - sin(t * .pi * 2) * rect.height * 0.38
                )
                if step == 0 { path.move(to: point) } else { path.addLine(to: point) }
            }
        }
        return path
    }
}

/// MeloX's AutoMix status: a waveform that keeps pulsing, 混音中, a short
/// progress bar and the percentage, in the quality badge's place.
private struct AutoMixStatusPill: View {
    @ObservedObject var status: AutoMixTransitionStatus

    private var percent: Int { status.percent ?? 0 }

    var body: some View {
        HStack(spacing: 5) {
            Image(systemName: "waveform")
                .font(.system(size: 9, weight: .semibold))
                .modifier(AutoMixWaveformPulse())
            Text("混音中")
                .lineLimit(1)
            AutoMixProgressBar(fraction: Double(percent) / 100)
                .frame(width: 30, height: 3)
            Text(verbatim: "\(percent)%")
                .monospacedDigit()
                .lineLimit(1)
                .frame(minWidth: 24, alignment: .trailing)
        }
        .font(.system(size: 10.5, weight: .medium))
        .foregroundStyle(.white.opacity(0.86))
        .padding(.horizontal, 8)
        .frame(height: 21)
        .background(Capsule().fill(.white.opacity(0.16)))
        .overlay { Capsule().strokeBorder(.white.opacity(0.28), lineWidth: 0.75) }
        .fixedSize(horizontal: true, vertical: false)
        .frame(maxWidth: .infinity, minHeight: 24)
        .allowsHitTesting(false)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("自动混音中")
        .accessibilityValue(accessibilityValue)
        .accessibilityIdentifier("nowPlayingAutoMixStatus")
    }

    private var accessibilityValue: String {
        if let title = status.incomingTitle, !title.isEmpty {
            return String(localized: "正在过渡到\(title)，\(percent)%")
        }
        return "\(percent)%"
    }
}

/// A thin track the same on every OS; the system linear `ProgressView`
/// draws differently on macOS and iPadOS 16.
private struct AutoMixProgressBar: View {
    let fraction: Double

    var body: some View {
        GeometryReader { geo in
            ZStack(alignment: .leading) {
                Capsule().fill(.white.opacity(0.25))
                Capsule().fill(.white.opacity(0.9))
                    .frame(width: geo.size.width * min(max(fraction, 0), 1))
            }
        }
        .animation(.linear(duration: 0.12), value: fraction)
    }
}

/// The waveform's iterative variable-colour pulse (MeloX); on iPadOS 16,
/// which has no symbol effects, a gentle opacity breath stands in.
private struct AutoMixWaveformPulse: ViewModifier {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var dimmed = false

    @ViewBuilder
    func body(content: Content) -> some View {
        if #available(iOS 17.0, macOS 14.0, *) {
            content
                .symbolEffect(.variableColor.iterative, options: .repeating.speed(1.2), isActive: !reduceMotion)
        } else {
            content
                .opacity(reduceMotion ? 1 : (dimmed ? 0.35 : 1))
                .onAppear {
                    guard !reduceMotion else { return }
                    withAnimation(.easeInOut(duration: 0.6).repeatForever(autoreverses: true)) { dimmed = true }
                }
        }
    }
}
