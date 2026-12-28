#if os(iOS)
import AVFAudio
import MediaPlayer
import SwiftUI
import UIKit


/// Shared observer tracking `AVAudioSession.outputVolume` reliably across route changes,
/// interruptions, background→foreground returns, and media-server resets.
@MainActor
final class IOSSystemVolumeMonitor: ObservableObject {
    static let shared = IOSSystemVolumeMonitor()

    @Published private(set) var fraction: Double = Double(AVAudioSession.sharedInstance().outputVolume)
    private var observation: NSKeyValueObservation?
    private var notifications: [NSObjectProtocol] = []

    private init() {
        installKVO()
        installNotifications()
    }

    func refresh() {
        let latest = Double(AVAudioSession.sharedInstance().outputVolume)
        if abs(latest - fraction) > 0.0005 {
            fraction = latest
        }
    }

    private func installKVO() {
        observation?.invalidate()
        observation = AVAudioSession.sharedInstance().observe(\.outputVolume, options: [.initial, .new]) {
            [weak self] session, _ in
            let next = Double(session.outputVolume)
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                if abs(next - self.fraction) > 0.0005 {
                    self.fraction = next
                }
            }
        }
    }

    private func installNotifications() {
        let center = NotificationCenter.default
        let routeObs = center.addObserver(
            forName: AVAudioSession.routeChangeNotification,
            object: AVAudioSession.sharedInstance(),
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.refresh()
                // Car Bluetooth AVRCP often publishes its synced absolute volume a beat after route switch.
                try? await Task.sleep(for: .milliseconds(250))
                self?.refresh()
            }
        }
        let interruptObs = center.addObserver(
            forName: AVAudioSession.interruptionNotification,
            object: AVAudioSession.sharedInstance(),
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in self?.refresh() }
        }
        let resetObs = center.addObserver(
            forName: AVAudioSession.mediaServicesWereResetNotification,
            object: AVAudioSession.sharedInstance(),
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                // Media server restart invalidates the old KVO registration; rebuild it.
                self?.installKVO()
                self?.refresh()
            }
        }
        let fgObs = center.addObserver(
            forName: UIApplication.willEnterForegroundNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in self?.refresh() }
        }
        let activeObs = center.addObserver(
            forName: UIApplication.didBecomeActiveNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in self?.refresh() }
        }
        notifications = [routeObs, interruptObs, resetObs, fgObs, activeObs]
    }
}

/// Native iOS system-volume slider backed by `MPVolumeView`, with the player's
/// existing compact artwork.
/// - Stays strictly synchronized with iPhone hardware buttons and car Bluetooth AVRCP absolute volume.
/// - Honestly detects when an external route forbids software control (fixed CarPlay / USB DAC / HDMI)
///   and shows a read-only notice instead of faking a writable slider.
struct IOSSystemVolumeSlider: View {
    var trackHeight: CGFloat = NowPlayingSliderStyle.trackHeight
    var showsLevelIcon = false
    var showsStepButtons = false
    var showsPercentage = false
    @ObservedObject private var volume = IOSSystemVolumeMonitor.shared
    @ObservedObject private var bluetooth = BluetoothAudioMonitor.shared
    @State private var nudgeDelta: Float = 0
    @State private var nudgeToken: Int = 0
    @State private var sliderAvailable = true
    @State private var sliderWidth: Double = 200

    private var capability: AudioVolumeControlCapability {
        BluetoothVolumeRoutingPolicy.evaluate(
            ports: bluetooth.activePortKinds,
            deviceName: bluetooth.outputDeviceName,
            sliderIsEnabled: sliderAvailable,
            sliderIsHidden: false,
            sliderWidth: sliderWidth
        )
    }

    var body: some View {
        ZStack {
            // Keep MPVolumeView mounted even when reporting external control so iOS updates it
            // immediately if the route switches back to a controllable Bluetooth/speaker device.
            sliderRow
                .opacity(isExternalControlled ? 0.01 : 1)
                .allowsHitTesting(!isExternalControlled)
                .accessibilityHidden(isExternalControlled)

            if case let .externalHardwareControlled(deviceName, reason) = capability {
                HStack(spacing: 8) {
                    Image(systemName: bluetooth.isCarAudioConnected ? "car.fill" : "hifispeaker.fill")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.white.opacity(0.9))
                    VStack(alignment: .leading, spacing: 1) {
                        Text("音量由外设控制 · \(deviceName)")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.white)
                            .lineLimit(1)
                        Text(reason)
                            .font(.system(size: 10))
                            .foregroundStyle(.white.opacity(0.72))
                            .lineLimit(1)
                    }
                    Spacer(minLength: 0)
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 6)
                .background(.white.opacity(0.12), in: Capsule())
                .accessibilityElement(children: .combine)
                .accessibilityLabel("音量由 \(deviceName) 控制，\(reason)")
            }
        }
        .onAppear {
            volume.refresh()
            bluetooth.refreshRoute(notifyIfActivated: false)
        }
    }

    private var isExternalControlled: Bool {
        if case .externalHardwareControlled = capability { return true }
        return false
    }

    private var routeBadge: String? {
        if case let .systemControllable(label) = capability { return label }
        return nil
    }

    private var sliderRow: some View {
        HStack(spacing: Theme.Spacing.control) {
            if let badge = routeBadge {
                Text(badge)
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(.white.opacity(0.9))
                    .padding(.horizontal, 6)
                    .padding(.vertical, 3)
                    .background(.white.opacity(0.15), in: Capsule())
                    .fixedSize()
            }

            if showsStepButtons {
                stepButton(systemName: "minus", label: "减小系统音量") { nudge(by: -0.0625) }
            }

            SystemVolumeBridge(
                trackHeight: trackHeight,
                nudgeDelta: nudgeDelta,
                nudgeToken: nudgeToken,
                onAvailabilityChange: { enabled, width in
                    if sliderAvailable != enabled { sliderAvailable = enabled }
                    if abs(sliderWidth - width) > 2 { sliderWidth = width }
                }
            )
            .frame(maxWidth: .infinity)
            .layoutPriority(1)

            if showsStepButtons {
                stepButton(systemName: "plus", label: "增大系统音量") { nudge(by: 0.0625) }
            }

            if showsLevelIcon {
                PlayerVolumeIcon(volume: volume.fraction)
            }

            if showsPercentage {
                Text("\(Int((volume.fraction * 100).rounded()))%")
                    .font(.caption.monospacedDigit().weight(.medium))
                    .foregroundStyle(.white.opacity(0.85))
                    .frame(minWidth: 34, alignment: .trailing)
            }
        }
    }

    private func stepButton(systemName: String, label: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: systemName)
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

    private struct SystemVolumeBridge: UIViewRepresentable {
        let trackHeight: CGFloat
        let nudgeDelta: Float
        let nudgeToken: Int
        let onAvailabilityChange: (Bool, Double) -> Void

        final class Coordinator {
            var lastToken = 0
        }

        func makeCoordinator() -> Coordinator { Coordinator() }

        func makeUIView(context: Context) -> CompactVolumeView {
            let view = CompactVolumeView(trackHeight: trackHeight)
            view.onAvailabilityChange = onAvailabilityChange
            return view
        }

        func updateUIView(_ view: CompactVolumeView, context: Context) {
            view.onAvailabilityChange = onAvailabilityChange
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
        var onAvailabilityChange: ((Bool, Double) -> Void)?
        private var lastReportedEnabled: Bool?
        private var lastReportedWidth: Double = -1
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
            // Skip the pre-layout pass (zero bounds) so a not-yet-sized slider
            // is not misreported as a fixed-volume external route.
            if bounds.width > 1 {
                if let slider = volumeSlider {
                    reportAvailability(enabled: slider.isEnabled && !slider.isHidden,
                                       width: Double(slider.bounds.width))
                } else {
                    reportAvailability(enabled: false, width: 0)
                }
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

        private func reportAvailability(enabled: Bool, width: Double) {
            guard lastReportedEnabled != enabled || abs(lastReportedWidth - width) > 2 else { return }
            lastReportedEnabled = enabled
            lastReportedWidth = width
            DispatchQueue.main.async { [weak self] in
                self?.onAvailabilityChange?(enabled, width)
            }
        }

        func nudgeVolume(by delta: Float) {
            guard let slider = volumeSlider, slider.isEnabled, !slider.isHidden else { return }
            let next = min(max(slider.value + delta, 0), 1)
            // Use `animated: false` so MPVolumeSlider commits programmatic adjustments immediately to iOS/AVRCP.
            slider.setValue(next, animated: false)
            slider.sendActions(for: .valueChanged)
            IOSSystemVolumeMonitor.shared.refresh()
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
