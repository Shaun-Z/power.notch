import Foundation

/// Whether macOS draws its own Now Playing Live Activity capsule in the menu bar of a screen.
/// `.unknown` means the signal could not be read; it is treated like `.present`.
enum SystemNowPlayingCapsuleState: Equatable, Sendable {
    case absent
    case present
    case unknown
}

/// A preference read from another app's domain, reduced to what the capsule detection needs.
enum SystemPreferenceValue: Equatable, Sendable {
    /// The key is not set (CFPreferences also reports a failed read this way).
    case missing
    case integer(Int)
    /// Set, but not a whole number.
    case unreadable

    init(_ raw: Any?) {
        guard let raw else {
            self = .missing
            return
        }
        // Booleans and integers only; a fraction such as 0.5 must not read as 0.
        guard let number = raw as? NSNumber,
              number.doubleValue.isFinite,
              number.doubleValue == number.doubleValue.rounded(.towardZero)
        else {
            self = .unreadable
            return
        }
        self = .integer(number.intValue)
    }
}

/// Pure part of the capsule detection: turns the signals the app can read into one capsule state.
/// The app-side monitor gathers the signals; this type only decides.
enum SystemNowPlayingCapsuleDetection {
    /// macOS 27.3 is the first release that shows the Now Playing capsule in the menu bar.
    static let minimumOSVersion = OperatingSystemVersion(majorVersion: 27, minorVersion: 3, patchVersion: 0)

    /// Where macOS keeps the per-activity switches of System Settings › Menu Bar › Live Activities.
    /// Not a public API: read-only, and any unexpected shape falls back to keeping duplicates hidden.
    static let liveActivitiesDomain = "com.apple.liveactivitiesd"
    static let authorizationRecordsKey = "AppAuthorizationRecords"
    static let nowPlayingActivityID = "com.apple.MediaRemoteUIService"

    /// System Settings › Menu Bar › "Automatically hide and show the menu bar".
    static let controlCenterDomain = "com.apple.controlcenter"
    static let autoHideMenuBarKey = "AutoHideMenuBarOption"
    /// Observed value for "In Full Screen Only" on macOS 27.3.1 (26C91).
    static let autoHideMenuBarInFullScreenOnly = 2
    /// Read from the global domain.
    static let menuBarVisibleInFullscreenKey = "AppleMenuBarVisibleInFullscreen"
    static let globalDomain = kCFPreferencesAnyApplication as String

    struct MenuBarPreferences: Equatable, Sendable {
        var autoHide: SystemPreferenceValue
        var visibleInFullscreen: SystemPreferenceValue

        static let unread = MenuBarPreferences(autoHide: .missing, visibleInFullscreen: .missing)
    }

    struct Signals: Sendable {
        var osVersion: OperatingSystemVersion
        /// Music is playing, or paused within the inactivity timeout (`isPlaying || !isPlayerIdle`).
        var isInPlaybackWindow = true
        /// The Now Playing switch in System Settings › Menu Bar › Live Activities.
        var nowPlayingAuthorization: SystemPreferenceValue = .missing
        /// This screen shows a native full-screen Space.
        var isScreenFullscreen = false
        var menuBar: MenuBarPreferences = .unread
        // A playback-source signal belongs here if some source turns out not to get the capsule.
    }

    /// Checked in order, first match wins (design §2.1).
    static func state(for signals: Signals) -> SystemNowPlayingCapsuleState {
        guard isAtLeast(signals.osVersion, minimumOSVersion) else { return .absent }
        // No music activity to deduplicate outside the playback window.
        guard signals.isInPlaybackWindow else { return .absent }
        // Turning Now Playing off ends the activity at once; only `0` is trusted, as a negative signal.
        if signals.nowPlayingAuthorization == .integer(0) { return .absent }
        if signals.isScreenFullscreen && menuBarHidesInFullscreen(signals.menuBar) { return .absent }
        // `1` only means the capsule may be shown (it is not rebuilt right after turning it back on).
        return signals.nowPlayingAuthorization == .integer(1) ? .present : .unknown
    }

    /// Only the confirmed values count: auto-hide `2`, and the visibility key missing or `0`/`false`
    /// (a CFBoolean reads as `0`). Any other value keeps duplicates hidden.
    static func menuBarHidesInFullscreen(_ menuBar: MenuBarPreferences) -> Bool {
        menuBar.autoHide == .integer(autoHideMenuBarInFullScreenOnly)
            && (menuBar.visibleInFullscreen == .missing || menuBar.visibleInFullscreen == .integer(0))
    }

    /// Reads the Now Playing switch through `copyValue(key, domain)`.
    static func readNowPlayingAuthorization(
        using copyValue: (_ key: String, _ domain: String) -> Any?
    ) -> SystemPreferenceValue {
        guard let raw = copyValue(authorizationRecordsKey, liveActivitiesDomain) else { return .missing }
        guard let records = raw as? [String: Any] else { return .unreadable }
        return SystemPreferenceValue(records[nowPlayingActivityID])
    }

    /// Reads the menu bar auto-hide preferences through `copyValue(key, domain)`.
    static func readMenuBarPreferences(
        using copyValue: (_ key: String, _ domain: String) -> Any?
    ) -> MenuBarPreferences {
        MenuBarPreferences(
            autoHide: SystemPreferenceValue(copyValue(autoHideMenuBarKey, controlCenterDomain)),
            visibleInFullscreen: SystemPreferenceValue(copyValue(menuBarVisibleInFullscreenKey, globalDomain))
        )
    }

    static func isAtLeast(_ version: OperatingSystemVersion, _ minimum: OperatingSystemVersion) -> Bool {
        (version.majorVersion, version.minorVersion, version.patchVersion)
            >= (minimum.majorVersion, minimum.minorVersion, minimum.patchVersion)
    }
}

/// Decides what the closed notch shows for media, given whether macOS already shows Now Playing.
///
/// With `capsule == .absent` every output matches the closed notch before macOS 27.3. Otherwise, when
/// the user keeps duplicates hidden, the artwork and visualizer wings give way: AI Usage takes the
/// wings if it is on, the lyrics keep their slot, and the rest of the notch looks idle.
enum ClosedNowPlayingPolicy {
    /// `BoringViewCoordinator.expandingView`, reduced to what the closed media layout depends on.
    enum ExpandingView: Sendable {
        case none
        case music
        case other
    }

    /// The media-or-usage row of the closed notch. Higher-priority rows (hello, battery, inline HUD)
    /// are decided by the view before this one.
    enum Row: Equatable, Sendable {
        /// Artwork on the left, visualizer or AI Usage ring on the right.
        case music
        /// Provider icon on the left, AI Usage ring on the right.
        case aiUsage
        /// Only the centered lyric slot (screens without a hardware notch).
        case lyrics
        /// Nothing from this policy; the view falls through to the face animation or the idle shape.
        case none
    }

    enum LyricsPlacement: Equatable, Sendable {
        case none
        /// In the center slot of the notch or island (screens without a hardware notch).
        case inNotch
        /// In a strip below the hardware notch.
        case belowNotch
    }

    struct Input: Sendable {
        var capsule: SystemNowPlayingCapsuleState
        /// The "hide duplicates" setting.
        var hidesDuplicates: Bool
        var musicLiveActivityEnabled: Bool
        var isPlaying: Bool
        var isPlayerIdle: Bool
        var expandingView: ExpandingView
        var sneakPeekStyleIsInline: Bool
        var hideOnClosed: Bool
        /// AI Usage in the closed notch, already off while the screen is locked.
        var aiUsageEnabled: Bool
        var lyricsEnabled: Bool
        var hasLyrics: Bool
        var hasPhysicalNotch: Bool
    }

    struct Decision: Equatable, Sendable {
        /// The music activity would show if macOS did not already show Now Playing. The lyric strip
        /// below a hardware notch keeps the width it has with the wings.
        var isMusicActivityActive: Bool
        /// The artwork and visualizer are left out because macOS shows them.
        var isDeduplicating: Bool
        var row: Row
        var hasActiveLyrics: Bool
        var lyrics: LyricsPlacement
        var showsAIUsageSummaryInCenter: Bool
        var showsFluidMusicRim: Bool

        /// Album art in the left wing.
        var showsArtwork: Bool { row == .music }
        /// Spectrum or custom visualizer in the right wing (AI Usage takes that wing when it is on).
        var showsVisualizer: Bool
    }

    static func decide(_ input: Input) -> Decision {
        let isInlineMusicSneakPeekActive = input.expandingView == .music && input.sneakPeekStyleIsInline
        let musicAllowed = input.musicLiveActivityEnabled || isInlineMusicSneakPeekActive

        let isMusicActivityActive = input.expandingView != .other
            && (input.isPlaying || !input.isPlayerIdle)
            && musicAllowed
            && !input.hideOnClosed

        let hasActiveLyrics = input.lyricsEnabled
            && input.isPlaying
            && input.hasLyrics
            && musicAllowed
            && !input.hideOnClosed

        let lyrics: LyricsPlacement
        if input.hasPhysicalNotch {
            lyrics = hasActiveLyrics ? .belowNotch : .none
        } else {
            lyrics = hasActiveLyrics && input.expandingView != .other ? .inNotch : .none
        }

        // The inline sneak peek keeps its artwork, title and artist preview (design R2).
        let isDeduplicating = input.capsule != .absent
            && input.hidesDuplicates
            && isMusicActivityActive
            && input.musicLiveActivityEnabled
            && !isInlineMusicSneakPeekActive

        let showsAIUsageWings = input.expandingView == .none && input.aiUsageEnabled && !input.hideOnClosed

        let row: Row
        if isMusicActivityActive && !isDeduplicating {
            row = .music
        } else if showsAIUsageWings {
            row = .aiUsage
        } else if isDeduplicating && lyrics == .inNotch {
            row = .lyrics
        } else {
            row = .none
        }

        let showsAIUsageSummaryInCenter = !input.hasPhysicalNotch
            && input.aiUsageEnabled
            && !input.hideOnClosed
            && (input.expandingView == .none || isInlineMusicSneakPeekActive)
            && ((row == .aiUsage && lyrics != .inNotch) || (row == .music && !input.lyricsEnabled))

        return Decision(
            isMusicActivityActive: isMusicActivityActive,
            isDeduplicating: isDeduplicating,
            row: row,
            hasActiveLyrics: hasActiveLyrics,
            lyrics: lyrics,
            showsAIUsageSummaryInCenter: showsAIUsageSummaryInCenter,
            showsFluidMusicRim: input.aiUsageEnabled && input.musicLiveActivityEnabled && input.isPlaying,
            showsVisualizer: row == .music && !input.aiUsageEnabled
        )
    }
}
