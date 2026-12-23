import SwiftUI
#if os(iOS)
import AVFAudio
import MediaPlayer
#endif

/// Cross-platform in-app volume bar with explicit `-` / slider / `+`
/// buttons and a visible percentage. On iOS this view does NOT mount an
/// `MPVolumeView`, so pressing the physical volume buttons always
/// displays the native system volume HUD (mihua17 v1.5.1).
struct InAppVolumeControlBar: View {
    @ObservedObject var player: PlayerService
    var trackHeight: CGFloat = NowPlayingSliderStyle.trackHeight
    var fillColor: Color = .white
    var trackColor: Color = .white.opacity(NowPlayingSliderStyle.trackOpacity)
    var buttonTint: Color = .white.opacity(0.88)
    var showsPercentage = true
    var buttonSize: CGFloat = 28

    private let step: Float = 0.08

    var body: some View {
        HStack(spacing: 10) {
            Button {
                adjust(by: -step)
            } label: {
                Image(systemName: player.volume <= 0.001 ? "speaker.slash.fill" : "speaker.wave.1.fill")
                    .font(.system(size: max(13, buttonSize * 0.48), weight: .semibold))
                    .foregroundStyle(buttonTint)
                    .frame(width: buttonSize, height: buttonSize)
                    .background(fillColor.opacity(0.12), in: Circle())
                    .contentShape(Circle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("减小音量")

            PlayerSlider(
                fraction: Double(player.volume),
                fillColor: fillColor,
                trackColor: trackColor,
                trackHeight: trackHeight,
                onChanged: { value in
                    player.volume = Float(min(max(value, 0), 1))
                }
            )
            .frame(height: max(28, buttonSize))
            .frame(maxWidth: .infinity)
            .layoutPriority(1)

            Button {
                adjust(by: step)
            } label: {
                Image(systemName: "speaker.wave.3.fill")
                    .font(.system(size: max(13, buttonSize * 0.48), weight: .semibold))
                    .foregroundStyle(buttonTint)
                    .frame(width: buttonSize, height: buttonSize)
                    .background(fillColor.opacity(0.12), in: Circle())
                    .contentShape(Circle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("增大音量")

            if showsPercentage {
                Text("\(Int((player.volume * 100).rounded()))%")
                    .font(.caption.monospacedDigit().weight(.medium))
                    .foregroundStyle(buttonTint.opacity(0.85))
                    .frame(minWidth: 34, alignment: .trailing)
            }
        }
    }

    private func adjust(by delta: Float) {
        let clamped = min(max(player.volume + delta, 0), 1)
        player.volume = (clamped * 100).rounded() / 100
    }
}

#if os(iOS)
/// Native volume interaction with the player's existing compact artwork.
/// Mounting `MPVolumeView` replaces the system volume HUD while on
/// screen; when `preferSystemVolumeHUD` is on, `InAppVolumeControlBar`
/// is used instead so hardware keys always show the system HUD.
struct IOSSystemVolumeSlider: View {
    var trackHeight: CGFloat = NowPlayingSliderStyle.trackHeight
    var showsLevelIcon = false
    var showsStepButtons = false
    @StateObject private var volume = SystemVolume()
    @State private var nudgeDelta: Float = 0
    @State private var nudgeToken: Int = 0

    var body: some View {
        HStack(spacing: Theme.Spacing.control) {
            if showsStepButtons {
                stepButton(icon: "minus", label: "减小系统音量") { nudge(by: -0.0625) }
            }
            SystemVolumeBridge(trackHeight: trackHeight, nudgeDelta: nudgeDelta, nudgeToken: nudgeToken)
                .frame(maxWidth: .infinity)
                .layoutPriority(1)
            if showsStepButtons {
                stepButton(icon: "plus", label: "增大系统音量") { nudge(by: 0.0625) }
            }
            if showsLevelIcon {
                PlayerVolumeIcon(volume: volume.fraction)
            }
        }
    }

    private func stepButton(icon: String, label: LocalizedStringKey,
                            action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: icon)
                .font(.system(size: 12, weight: .bold))
                .foregroundStyle(.white.opacity(0.88))
                .frame(width: 26, height: 26)
                .background(.white.opacity(0.14), in: Circle())
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(label)
    }

    private func nudge(by delta: Float) {
        nudgeDelta = delta
        nudgeToken &+= 1
    }

    /// Observation only drives the adjacent icon. MPVolumeView owns the slider's
    /// value, accessibility adjustments and complete touch sequence.
    private final class SystemVolume: ObservableObject {
        @Published private(set) var fraction = Double(AVAudioSession.sharedInstance().outputVolume)
        private var observation: NSKeyValueObservation?

        init() {
            observation = AVAudioSession.sharedInstance().observe(\.outputVolume, options: [.initial, .new]) {
                [weak self] _, _ in
                DispatchQueue.main.async { [weak self] in
                    self?.fraction = Double(AVAudioSession.sharedInstance().outputVolume)
                }
            }
        }
    }

    private struct SystemVolumeBridge: UIViewRepresentable {
        let trackHeight: CGFloat
        var nudgeDelta: Float = 0
        var nudgeToken: Int = 0

        final class Coordinator {
            var lastToken = 0
        }

        func makeCoordinator() -> Coordinator { Coordinator() }

        func makeUIView(context: Context) -> CompactVolumeView {
            CompactVolumeView(trackHeight: trackHeight)
        }

        func updateUIView(_ view: CompactVolumeView, context: Context) {
            view.applyStyle(trackHeight: trackHeight)
            if context.coordinator.lastToken != nudgeToken {
                context.coordinator.lastToken = nudgeToken
                view.nudgeVolume(by: nudgeDelta)
            }
        }

        func sizeThatFits(_ proposal: ProposedViewSize, uiView: CompactVolumeView,
                         context: Context) -> CGSize? {
            CGSize(width: proposal.width ?? 200, height: proposal.height ?? 44)
        }
    }

    /// MPVolumeView keeps the native slider, touch sequence and VoiceOver; the rail
    /// is drawn here like `PlayerSliderRail`. UIKit's own track images run to the
    /// hidden thumb's centre, which left a stub at volume 0 and squashed the rounded
    /// caps at low volume, so they are transparent and the slider is widened by half
    /// a thumb on each side to put the thumb centre at `value * width`.
    private final class CompactVolumeView: MPVolumeView {
        private static let thumbInset: CGFloat = 3
        private static var thumbWidth: CGFloat {
            NowPlayingSliderStyle.draggingThumbDiameter + thumbInset * 2
        }

        private let rail = UIView()
        private let trackLayer = CALayer()
        private let fillLayer = CALayer()
        private var trackHeight: CGFloat
        private var styledTrackHeight: CGFloat?
        private weak var trackedSlider: UISlider?
        private var volumeObservation: NSKeyValueObservation?
        private var lastSliderChange = Date.distantPast

        init(trackHeight: CGFloat) {
            self.trackHeight = trackHeight
            super.init(frame: CGRect(x: 0, y: 0, width: 200, height: 44))
            backgroundColor = .clear
            showsRouteButton = false
            showsVolumeSlider = true
            rail.isUserInteractionEnabled = false
            rail.backgroundColor = .clear
            trackLayer.backgroundColor = UIColor.white
                .withAlphaComponent(NowPlayingSliderStyle.trackOpacity).cgColor
            fillLayer.backgroundColor = UIColor.white.cgColor
            rail.layer.addSublayer(trackLayer)
            rail.layer.addSublayer(fillLayer)
            addSubview(rail)
            applyStyle(trackHeight: trackHeight)
            volumeObservation = AVAudioSession.sharedInstance().observe(\.outputVolume, options: [.new]) {
                [weak self] _, _ in
                DispatchQueue.main.async { self?.updateRail() }
            }
        }

        required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

        override func volumeSliderRect(forBounds bounds: CGRect) -> CGRect {
            bounds.insetBy(dx: -Self.thumbWidth / 2, dy: 0)
        }

        override func layoutSubviews() {
            super.layoutSubviews()
            sendSubviewToBack(rail)
            rail.frame = bounds
            if let slider = volumeSlider, slider !== trackedSlider {
                trackedSlider = slider
                slider.addTarget(self, action: #selector(sliderValueChanged), for: .valueChanged)
                slider.accessibilityLabel = "音量"
            }
            updateRail()
        }

        func applyStyle(trackHeight: CGFloat) {
            let height = max(1, trackHeight)
            guard styledTrackHeight != height else { return }
            styledTrackHeight = height
            self.trackHeight = height
            let clearTrack = Self.clearTrackImage()
            let thumb = Self.thumbImage(visible: true)
            let hiddenThumb = Self.thumbImage(visible: false)
            for state: UIControl.State in [.normal, .highlighted, .disabled] {
                setMinimumVolumeSliderImage(clearTrack, for: state)
                setMaximumVolumeSliderImage(clearTrack, for: state)
                setVolumeThumbImage(state == .highlighted ? thumb : hiddenThumb, for: state)
            }
            // Keep VoiceOver on the native adjustable control.
            volumeSlider?.accessibilityLabel = "音量"
            setNeedsLayout()
        }

        private var volumeSlider: UISlider? {
            subviews.compactMap { $0 as? UISlider }.first
        }

        func nudgeVolume(by delta: Float) {
            guard let slider = volumeSlider else { return }
            let span = slider.maximumValue - slider.minimumValue
            guard span > 0 else { return }
            slider.value = min(max(slider.value + delta * span, slider.minimumValue), slider.maximumValue)
            slider.sendActions(for: .valueChanged)
            lastSliderChange = Date()
            updateRail()
        }

        @objc private func sliderValueChanged() {
            lastSliderChange = Date()
            updateRail()
        }

        private func updateRail() {
            let width = bounds.width
            let height = min(trackHeight, bounds.height)
            let y = (bounds.height - height) / 2
            // While dragging (and briefly after, until the session catches up) the
            // slider leads the system volume; otherwise follow the session so
            // hardware buttons and Control Center stay in sync.
            let value: Float
            if let slider = volumeSlider,
               slider.isTracking || Date().timeIntervalSince(lastSliderChange) < 0.5 {
                let span = slider.maximumValue - slider.minimumValue
                value = span > 0 ? (slider.value - slider.minimumValue) / span : 0
            } else {
                value = AVAudioSession.sharedInstance().outputVolume
            }
            let fraction = CGFloat(value.isFinite ? min(max(value, 0), 1) : 0)
            let filled = fillEnd(fraction: fraction, width: width)
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            trackLayer.frame = CGRect(x: 0, y: y, width: width, height: height)
            trackLayer.cornerRadius = height / 2
            fillLayer.frame = CGRect(x: 0, y: y, width: filled, height: height)
            fillLayer.cornerRadius = min(filled, height) / 2
            fillLayer.isHidden = fraction <= 0 || filled <= 0
            CATransaction.commit()
        }

        /// Ends the fill under the native thumb's centre, which the widened slider
        /// rect places at `fraction * width`; falls back to that when unavailable.
        private func fillEnd(fraction: CGFloat, width: CGFloat) -> CGFloat {
            guard let slider = volumeSlider, slider.bounds.width > 0 else { return width * fraction }
            let span = slider.maximumValue - slider.minimumValue
            let value = slider.minimumValue + Float(fraction) * span
            let thumb = slider.thumbRect(forBounds: slider.bounds,
                                         trackRect: slider.trackRect(forBounds: slider.bounds),
                                         value: value)
            let centre = slider.convert(CGPoint(x: thumb.midX, y: thumb.midY), to: self).x
            return min(max(centre, 0), width)
        }

        private static func clearTrackImage() -> UIImage {
            UIGraphicsImageRenderer(size: CGSize(width: 3, height: 1)).image { _ in }
                .resizableImage(withCapInsets: UIEdgeInsets(top: 0, left: 1, bottom: 0, right: 1))
        }

        private static func thumbImage(visible: Bool) -> UIImage {
            let diameter = NowPlayingSliderStyle.draggingThumbDiameter
            let inset = thumbInset
            let size = CGSize(width: diameter + inset * 2, height: diameter + inset * 2)
            return UIGraphicsImageRenderer(size: size).image { renderer in
                guard visible else { return }
                renderer.cgContext.setShadow(
                    offset: CGSize(width: 0, height: NowPlayingSliderStyle.thumbShadowOffset),
                    blur: NowPlayingSliderStyle.thumbShadowRadius,
                    color: UIColor.black.withAlphaComponent(NowPlayingSliderStyle.thumbShadowOpacity).cgColor)
                UIColor.white.setFill()
                UIBezierPath(ovalIn: CGRect(x: inset, y: inset, width: diameter, height: diameter)).fill()
            }
        }
    }
}
#endif
