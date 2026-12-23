import Combine
import SwiftUI

/// Focused bottom-bar settings slice so unrelated `SettingsManager` writes (EQ, Bluetooth,
/// custom sources, chorus preferences, etc.) never trigger bottom-bar SwiftUI re-diffs.
@MainActor
final class BottomBarPreferences: ObservableObject {
    static let shared = BottomBarPreferences()

    @Published private(set) var enhancedFeaturesEnabled: Bool
    @Published private(set) var appleMusicBarShowSearchTab: Bool
    @Published private(set) var appleMusicBarLiveLyricsEnabled: Bool
    @Published private(set) var titleMarqueeEnabled: Bool
    @Published private(set) var lowPowerMode: Bool

    private var cancellables: Set<AnyCancellable> = []

    private init() {
        let s = SettingsManager.shared
        self.enhancedFeaturesEnabled = s.enhancedFeaturesEnabled
        self.appleMusicBarShowSearchTab = s.appleMusicBarShowSearchTab
        self.appleMusicBarLiveLyricsEnabled = s.appleMusicBarLiveLyricsEnabled
        self.titleMarqueeEnabled = s.titleMarqueeEnabled
        self.lowPowerMode = s.lowPowerMode

        s.$enhancedFeaturesEnabled.removeDuplicates().sink { [weak self] in self?.enhancedFeaturesEnabled = $0 }.store(in: &cancellables)
        s.$appleMusicBarShowSearchTab.removeDuplicates().sink { [weak self] in self?.appleMusicBarShowSearchTab = $0 }.store(in: &cancellables)
        s.$appleMusicBarLiveLyricsEnabled.removeDuplicates().sink { [weak self] in self?.appleMusicBarLiveLyricsEnabled = $0 }.store(in: &cancellables)
        s.$titleMarqueeEnabled.removeDuplicates().sink { [weak self] in self?.titleMarqueeEnabled = $0 }.store(in: &cancellables)
        s.$lowPowerMode.removeDuplicates().sink { [weak self] in self?.lowPowerMode = $0 }.store(in: &cancellables)
    }
}

/// Leaf view that isolates `LyricsCursor` observation strictly to the bottom-bar title/subtitle
/// labels so lyric line advances never re-diff surrounding glass capsules, buttons, or geometry.
struct BottomBarLiveTrackLabels: View {
    let title: String
    let fallbackSubtitle: String
    let showsSubtitleWhenNoLyric: Bool
    let liveLyricsEnabled: Bool
    let marqueeEnabled: Bool
    let marqueePrefix: String
    let trackID: Int
    let lyrics: ParsedLyrics?
    var spacing: CGFloat = 1.5
    var titleFont: Font = .subheadline.weight(.semibold)
    var subtitleFont: Font = .caption
    var titleColor: Color = .primary
    var fallbackSubtitleColor: Color = .secondary
    var lyricColor: Color = Theme.accent
    var showsSearchBadge: Bool = false

    @ObservedObject private var lyricsCursor = PlayerService.shared.lyricsCursor

    static func resolvedLiveLyric(enabled: Bool, lyrics: ParsedLyrics?, activeIndex: Int?) -> String? {
        guard enabled,
              let lines = lyrics?.lines,
              !lines.isEmpty,
              let idx = activeIndex,
              lines.indices.contains(idx) else {
            return nil
        }
        let text = lines[idx].text.trimmingCharacters(in: .whitespacesAndNewlines)
        return text.isEmpty ? nil : text
    }

    var body: some View {
        let liveLyric = Self.resolvedLiveLyric(
            enabled: liveLyricsEnabled,
            lyrics: lyrics,
            activeIndex: lyricsCursor.activeIndex
        )
        let showsSecondary = liveLyric != nil || showsSubtitleWhenNoLyric
        let subtitleText = liveLyric ?? fallbackSubtitle
        let subtitleColor = liveLyric != nil ? lyricColor : fallbackSubtitleColor
        let effectiveSubtitleFont = liveLyric != nil ? subtitleFont.weight(.medium) : subtitleFont

        Group {
            if marqueeEnabled {
                SyncedMarqueePair(
                    resetKey: "\(marqueePrefix):\(trackID):\(title):\(subtitleText):\(showsSecondary)",
                    spacing: spacing,
                    alignment: .leading,
                    showsSecondary: showsSecondary,
                    pauseDuration: liveLyric != nil ? 0.9 : 1.6,
                    speed: liveLyric != nil ? 34 : 28
                ) {
                    titleRow
                } secondary: {
                    Text(subtitleText)
                        .font(effectiveSubtitleFont)
                        .foregroundStyle(subtitleColor)
                        .lineLimit(1)
                }
            } else {
                VStack(alignment: .leading, spacing: spacing) {
                    titleRow
                    if showsSecondary {
                        Text(subtitleText)
                            .font(effectiveSubtitleFont)
                            .foregroundStyle(subtitleColor)
                            .lineLimit(1)
                            .animation(.easeInOut(duration: 0.16), value: liveLyric)
                    }
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var titleRow: some View {
        HStack(spacing: 4) {
            if showsSearchBadge {
                Image(systemName: "safari.fill")
                    .font(.system(size: 10, weight: .bold))
                    .foregroundStyle(Color.accentColor)
            }
            Text(title)
                .font(titleFont)
                .foregroundStyle(titleColor)
                .lineLimit(1)
        }
    }
}

/// Pure hysteresis state machine deciding whether the Safari / Apple Music collapsible bottom bar
/// should collapse on downward scroll and expand on upward scroll / near top.
struct SafariBarScrollCollapsePolicy {
    static let topExpandThreshold: CGFloat = 12
    static let collapseMinOffset: CGFloat = 20
    static let collapseDistanceThreshold: CGFloat = 16
    static let expandDistanceThreshold: CGFloat = 12

    private(set) var isCollapsed: Bool = false
    private var lastOffset: CGFloat = 0
    private var directionAnchor: CGFloat = 0
    private var scrollingDown: Bool = false

    mutating func reset() {
        isCollapsed = false
        lastOffset = 0
        directionAnchor = 0
        scrollingDown = false
    }

    /// Updates state from vertical content offset relative to the top content inset (`>= 0` when scrolled down).
    /// When `maxScrollableOffset` is supplied, rubber-band bouncing past the bottom edge will not falsely re-expand the bar.
    @discardableResult
    mutating func update(relativeOffsetY: CGFloat, isUserInteracting: Bool, maxScrollableOffset: CGFloat? = nil) -> Bool {
        let rawClamped = max(0, relativeOffsetY)
        let clamped: CGFloat
        if let maxScrollableOffset, maxScrollableOffset > Self.topExpandThreshold {
            // Ignore bottom rubber-band bounce oscillations so the bar stays stably collapsed at the bottom.
            if rawClamped >= maxScrollableOffset - 2 && isCollapsed {
                lastOffset = min(rawClamped, maxScrollableOffset)
                directionAnchor = lastOffset
                return isCollapsed
            }
            clamped = min(rawClamped, maxScrollableOffset)
        } else {
            clamped = rawClamped
        }
        if clamped <= Self.topExpandThreshold {
            isCollapsed = false
            lastOffset = clamped
            directionAnchor = clamped
            scrollingDown = false
            return isCollapsed
        }
        guard isUserInteracting else {
            lastOffset = clamped
            directionAnchor = clamped
            return isCollapsed
        }
        let delta = clamped - lastOffset
        if abs(delta) < 0.5 { return isCollapsed }
        let nowDown = delta > 0
        if nowDown != scrollingDown {
            scrollingDown = nowDown
            directionAnchor = lastOffset
        }
        lastOffset = clamped
        let traveled = abs(clamped - directionAnchor)
        if nowDown && clamped >= Self.collapseMinOffset && traveled >= Self.collapseDistanceThreshold {
            isCollapsed = true
        } else if !nowDown && traveled >= Self.expandDistanceThreshold {
            isCollapsed = false
        }
        return isCollapsed
    }
}

#if os(iOS)
import UIKit

/// Shared scroll-collapse coordinator for the Safari compact bottom bar (all iOS versions)
/// and the iOS 16–18 fallback Apple Music collapsible bottom bar.
@MainActor
final class SafariBarScrollController: ObservableObject {
    static let shared = SafariBarScrollController()

    @Published private(set) var isCollapsed: Bool = false
    private var policy = SafariBarScrollCollapsePolicy()
    private var activeScrollID: ObjectIdentifier?
    /// Fast non-observed cache so 120Hz scroll-offset KVO exits in O(1) when collapse tracking is inactive.
    private(set) var isCollapseTrackingEnabled: Bool = false
    private var cancellables: Set<AnyCancellable> = []

    private init() {
        let s = SettingsManager.shared
        let sync: () -> Void = { [weak self] in
            guard let self else { return }
            // Scroll-collapse tracking only while the custom bottom bar
            // style is enabled in Settings (default off = 1.1.9 bar):
            // no KVO-driven publishing on the explore page's many shelves
            // in the default style.
            self.isCollapseTrackingEnabled = s.enhancedFeaturesEnabled && s.appleMusicBottomBarEnabled
            if !self.isCollapseTrackingEnabled, self.isCollapsed {
                self.expand()
            }
        }
        sync()
        s.$enhancedFeaturesEnabled.removeDuplicates()
        .sink { _ in sync() }
        .store(in: &cancellables)
        s.$appleMusicBottomBarEnabled.removeDuplicates()
        .sink { _ in sync() }
        .store(in: &cancellables)
    }

    func handleScroll(scrollView: UIScrollView) {
        guard isCollapseTrackingEnabled else { return }
        // Only track scrollable vertical pages (ignore tiny non-scrolling containers or horizontal shelves).
        guard scrollView.contentSize.height > scrollView.bounds.height + 60 else { return }
        let id = ObjectIdentifier(scrollView)
        let relativeY = scrollView.contentOffset.y + scrollView.adjustedContentInset.top
        if activeScrollID != id {
            activeScrollID = id
            policy.reset()
            if relativeY <= SafariBarScrollCollapsePolicy.topExpandThreshold && isCollapsed {
                isCollapsed = false
            }
            return
        }
        let interacting = scrollView.isDragging || scrollView.isDecelerating
        let maxScroll = max(0, scrollView.contentSize.height - scrollView.bounds.height
            + scrollView.adjustedContentInset.top + scrollView.adjustedContentInset.bottom)
        let next = policy.update(relativeOffsetY: relativeY, isUserInteracting: interacting, maxScrollableOffset: maxScroll)
        if next != isCollapsed {
            withAnimation(.spring(response: 0.44, dampingFraction: 0.84, blendDuration: 0.12)) {
                isCollapsed = next
            }
        }
    }

    func expand() {
        policy.reset()
        if isCollapsed {
            withAnimation(.spring(response: 0.34, dampingFraction: 0.86)) {
                isCollapsed = false
            }
        }
    }
}

#endif
