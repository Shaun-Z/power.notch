import Foundation
import Testing
@testable import MediaCore

// macOS 27.3 shows its own Now Playing capsule (album art + waveform) in the menu bar.
// `ClosedNowPlayingPolicy` decides what the closed notch shows for media given that capsule.
//
// The team has no machine below macOS 27.3, so `capsule == .absent` must reproduce the closed notch
// exactly as it was. `legacyDecision` below is a literal transcription of the conditions ContentView
// used before the policy existed (dev @ e59558626); it is the reference, not the implementation.

private typealias Policy = ClosedNowPlayingPolicy

private let capsules: [SystemNowPlayingCapsuleState] = [.absent, .present, .unknown]
private let expandingViews: [Policy.ExpandingView] = [.none, .music, .other]

/// Every combination of the boolean inputs and the expanding view, for a given capsule state.
private func allInputs(capsule: SystemNowPlayingCapsuleState) -> [Policy.Input] {
    var inputs: [Policy.Input] = []
    let bools = [false, true]
    for hides in bools { for musicLA in bools { for playing in bools { for idle in bools {
        for expanding in expandingViews { for inline in bools { for hide in bools { for ai in bools {
            for lyricsEnabled in bools { for hasLyrics in bools { for physical in bools {
                inputs.append(Policy.Input(
                    capsule: capsule,
                    hidesDuplicates: hides,
                    musicLiveActivityEnabled: musicLA,
                    isPlaying: playing,
                    isPlayerIdle: idle,
                    expandingView: expanding,
                    sneakPeekStyleIsInline: inline,
                    hideOnClosed: hide,
                    aiUsageEnabled: ai,
                    lyricsEnabled: lyricsEnabled,
                    hasLyrics: hasLyrics,
                    hasPhysicalNotch: physical
                ))
            } } }
        } } } }
    } } } }
    return inputs
}

/// ContentView's closed-notch media conditions before macOS 27.3 support, transcribed literally.
private func legacyDecision(_ input: Policy.Input) -> Policy.Decision {
    let expandingShow = input.expandingView != .none
    let expandingIsMusic = input.expandingView == .music
    let isInlineMusicSneakPeekActive = expandingShow && expandingIsMusic && input.sneakPeekStyleIsInline

    // isShowingMusicClosedLiveActivity (also isClosedExpanded's and computedChinWidth's music clause)
    let isShowingMusic = (!expandingShow || expandingIsMusic)
        && (input.isPlaying || !input.isPlayerIdle)
        && (input.musicLiveActivityEnabled || isInlineMusicSneakPeekActive)
        && !input.hideOnClosed
    // isShowingAIUsageClosedLiveActivity
    let isShowingAIUsage = !expandingShow && input.aiUsageEnabled && !input.hideOnClosed && !isShowingMusic
    // hasActiveMusicLyrics
    let hasActiveLyrics = input.lyricsEnabled
        && input.isPlaying
        && input.hasLyrics
        && (input.musicLiveActivityEnabled || isInlineMusicSneakPeekActive)
        && !input.hideOnClosed
    // shouldShowClosedLyricsInNotch / shouldShowClosedLyricsBelowNotch
    let inNotch = !input.hasPhysicalNotch && hasActiveLyrics && (!expandingShow || expandingIsMusic)
    let belowNotch = input.hasPhysicalNotch && hasActiveLyrics
    // isShowingClosedAIUsageSummaryInCenter
    let summary = !input.hasPhysicalNotch
        && input.aiUsageEnabled
        && !input.hideOnClosed
        && (!expandingShow || isInlineMusicSneakPeekActive)
        && (isShowingAIUsage || (isShowingMusic && !input.lyricsEnabled))

    return Policy.Decision(
        isMusicActivityActive: isShowingMusic,
        isDeduplicating: false,
        row: isShowingMusic ? .music : (isShowingAIUsage ? .aiUsage : .none),
        hasActiveLyrics: hasActiveLyrics,
        lyrics: inNotch ? .inNotch : (belowNotch ? .belowNotch : .none),
        showsAIUsageSummaryInCenter: summary,
        // shouldShowFluidMusicRim
        showsFluidMusicRim: input.aiUsageEnabled && input.musicLiveActivityEnabled && input.isPlaying,
        // MusicLiveActivity's right wing: AI Usage ring when AI Usage is on, otherwise the visualizer
        showsVisualizer: isShowingMusic && !input.aiUsageEnabled
    )
}

private func describe(_ input: Policy.Input) -> String {
    "capsule=\(input.capsule) hides=\(input.hidesDuplicates) musicLA=\(input.musicLiveActivityEnabled) "
        + "playing=\(input.isPlaying) idle=\(input.isPlayerIdle) expanding=\(input.expandingView) "
        + "inline=\(input.sneakPeekStyleIsInline) hideOnClosed=\(input.hideOnClosed) ai=\(input.aiUsageEnabled) "
        + "lyrics=\(input.lyricsEnabled) hasLyrics=\(input.hasLyrics) physicalNotch=\(input.hasPhysicalNotch)"
}

private func withCapsule(_ input: Policy.Input, _ capsule: SystemNowPlayingCapsuleState) -> Policy.Input {
    var copy = input
    copy.capsule = capsule
    return copy
}

/// In the playback window with the music activity on and no inline preview: the case the capsule duplicates.
private func duplicatedInputs(capsule: SystemNowPlayingCapsuleState) -> [Policy.Input] {
    allInputs(capsule: capsule).filter {
        $0.hidesDuplicates
            && $0.musicLiveActivityEnabled
            && ($0.isPlaying || !$0.isPlayerIdle)
            && !$0.hideOnClosed
            && $0.expandingView != .other
            && !($0.expandingView == .music && $0.sneakPeekStyleIsInline)
    }
}

struct ClosedNowPlayingPolicyTests {
    /// The guarantee for systems before macOS 27.3: no input combination changes what the notch shows.
    @Test func absentCapsuleMatchesTheClosedNotchBeforeMacOS27_3() {
        for input in allInputs(capsule: .absent) {
            #expect(Policy.decide(input) == legacyDecision(input), "\(describe(input))")
        }
    }

    @Test func turningTheSettingOffMatchesAnAbsentCapsule() {
        for capsule in capsules {
            for input in allInputs(capsule: capsule) where !input.hidesDuplicates {
                #expect(Policy.decide(input) == Policy.decide(withCapsule(input, .absent)), "\(describe(input))")
            }
        }
    }

    @Test func musicLiveActivityOffIsNotAffectedByTheCapsule() {
        for capsule in capsules {
            for input in allInputs(capsule: capsule) where !input.musicLiveActivityEnabled {
                #expect(Policy.decide(input) == Policy.decide(withCapsule(input, .absent)), "\(describe(input))")
            }
        }
    }

    @Test func unknownCapsuleIsTreatedAsPresent() {
        for input in allInputs(capsule: .unknown) {
            #expect(Policy.decide(input) == Policy.decide(withCapsule(input, .present)), "\(describe(input))")
        }
    }

    @Test func duplicatesHideArtworkAndVisualizer() {
        for capsule: SystemNowPlayingCapsuleState in [.present, .unknown] {
            for input in duplicatedInputs(capsule: capsule) {
                let decision = Policy.decide(input)
                #expect(decision.isDeduplicating, "\(describe(input))")
                #expect(!decision.showsArtwork, "\(describe(input))")
                #expect(!decision.showsVisualizer, "\(describe(input))")
                #expect(decision.row != .music, "\(describe(input))")
            }
        }
    }

    @Test func outsideTheDuplicatedCaseNothingIsDeduplicated() {
        let duplicated = Set(duplicatedInputs(capsule: .present).map(describe))
        for input in allInputs(capsule: .present) where !duplicated.contains(describe(input)) {
            let decision = Policy.decide(input)
            #expect(!decision.isDeduplicating, "\(describe(input))")
            #expect(decision == Policy.decide(withCapsule(input, .absent)), "\(describe(input))")
        }
    }

    /// Lyrics, the fluid rim and the width of the lyric strip below a hardware notch stay as they were.
    @Test func duplicatesKeepLyricsRimAndLyricStripWidth() {
        for input in duplicatedInputs(capsule: .present) {
            let decision = Policy.decide(input)
            let before = legacyDecision(input)
            #expect(decision.hasActiveLyrics == before.hasActiveLyrics, "\(describe(input))")
            #expect(decision.lyrics == before.lyrics, "\(describe(input))")
            #expect(decision.showsFluidMusicRim == before.showsFluidMusicRim, "\(describe(input))")
            #expect(decision.isMusicActivityActive == before.isMusicActivityActive, "\(describe(input))")
        }
    }

    /// The freed wings go to AI Usage; without it the notch looks idle, apart from a centered lyric slot.
    @Test func freedWingsGoToAIUsageOtherwiseIdleOrLyrics() {
        for input in duplicatedInputs(capsule: .present) {
            let decision = Policy.decide(input)
            let expected: Policy.Row
            if input.aiUsageEnabled && input.expandingView == .none {
                expected = .aiUsage
            } else if decision.lyrics == .inNotch {
                expected = .lyrics
            } else {
                expected = .none
            }
            #expect(decision.row == expected, "\(describe(input))")
            if decision.row == .lyrics {
                #expect(!input.hasPhysicalNotch, "\(describe(input))")
            }
        }
    }

    /// Without a hardware notch the AI Usage center shows lyrics when there are any, otherwise the summary.
    @Test func aiUsageCenterShowsLyricsOrSummary() {
        for input in duplicatedInputs(capsule: .present)
        where input.aiUsageEnabled && input.expandingView == .none && !input.hasPhysicalNotch {
            let decision = Policy.decide(input)
            #expect(decision.showsAIUsageSummaryInCenter == (decision.lyrics != .inNotch), "\(describe(input))")
        }
    }

    @Test func inlineSneakPeekKeepsItsPreview() {
        for input in allInputs(capsule: .present)
        where input.expandingView == .music && input.sneakPeekStyleIsInline && !input.hideOnClosed
            && (input.isPlaying || !input.isPlayerIdle) {
            let decision = Policy.decide(input)
            #expect(!decision.isDeduplicating, "\(describe(input))")
            #expect(decision.row == .music, "\(describe(input))")
        }
    }

    @Test func pausedWithinTheWaitIntervalStillDeduplicates() {
        let input = Policy.Input(
            capsule: .present, hidesDuplicates: true, musicLiveActivityEnabled: true,
            isPlaying: false, isPlayerIdle: false, expandingView: .none, sneakPeekStyleIsInline: false,
            hideOnClosed: false, aiUsageEnabled: false, lyricsEnabled: true, hasLyrics: true,
            hasPhysicalNotch: false
        )
        let decision = Policy.decide(input)
        #expect(decision.isDeduplicating)
        #expect(decision.row == .none)
        #expect(decision.lyrics == .none)
    }
}

private typealias Detection = SystemNowPlayingCapsuleDetection

private let macOS27_3_1 = OperatingSystemVersion(majorVersion: 27, minorVersion: 3, patchVersion: 1)
private let macOS26_6 = OperatingSystemVersion(majorVersion: 26, minorVersion: 6, patchVersion: 0)

/// A preference reader backed by a dictionary keyed by "domain/key", as the monitor injects CFPreferences.
private func reader(_ values: [String: Any]) -> (String, String) -> Any? {
    { key, domain in values["\(domain)/\(key)"] }
}

private let authorizationPath = "\(Detection.liveActivitiesDomain)/\(Detection.authorizationRecordsKey)"
private let autoHidePath = "\(Detection.controlCenterDomain)/\(Detection.autoHideMenuBarKey)"
private let visibleInFullscreenPath = "\(Detection.globalDomain)/\(Detection.menuBarVisibleInFullscreenKey)"

/// Raw values a preference could hold, by name, to read through the injected reader.
private var rawCandidates: [(name: String, value: Any?)] { [
    ("missing", nil), ("0", 0), ("1", 1), ("2", 2), ("3", 3), ("-1", -1), ("99", 99),
    ("true", true), ("false", false), ("string", "2"), ("array", [2]),
] }

struct SystemNowPlayingCapsuleDetectionTests {
    private func state(_ major: Int, _ minor: Int, _ patch: Int = 0) -> SystemNowPlayingCapsuleState {
        Detection.state(
            for: .init(osVersion: OperatingSystemVersion(majorVersion: major, minorVersion: minor, patchVersion: patch))
        )
    }

    @Test func systemsBeforeMacOS27_3HaveNoCapsule() {
        #expect(state(15, 0) == .absent)
        #expect(state(15, 7, 3) == .absent)
        #expect(state(26, 6) == .absent)
        #expect(state(27, 0) == .absent)
        #expect(state(27, 2, 9) == .absent)
    }

    /// Without any readable preference the capsule cannot be ruled out, so duplicates stay hidden.
    @Test func macOS27_3AndLaterAssumeTheCapsule() {
        for version in [(27, 3, 0), (27, 3, 1), (27, 4, 0), (28, 0, 0)] {
            #expect(state(version.0, version.1, version.2) != .absent, "\(version)")
        }
    }

    @Test func preferenceValuesAreReducedToIntegersOrUnreadable() {
        #expect(SystemPreferenceValue(nil) == .missing)
        #expect(SystemPreferenceValue(0) == .integer(0))
        #expect(SystemPreferenceValue(-1) == .integer(-1))
        #expect(SystemPreferenceValue(NSNumber(value: 2)) == .integer(2))
        #expect(SystemPreferenceValue(kCFBooleanTrue as Any) == .integer(1))
        #expect(SystemPreferenceValue("2") == .unreadable)
        #expect(SystemPreferenceValue([2]) == .unreadable)
    }

    /// A fraction is unexpected and must not be truncated into a value the rules trust (`0`, `2`).
    @Test func fractionalNumbersAreUnreadable() {
        for fraction in [0.5, 2.7, -0.5, Double.nan, Double.infinity] {
            #expect(SystemPreferenceValue(fraction) == .unreadable, "\(fraction)")
            #expect(SystemPreferenceValue(NSNumber(value: fraction)) == .unreadable, "\(fraction)")
        }
        #expect(SystemPreferenceValue(2.0) == .integer(2))
    }

    /// Neither the Now Playing switch nor the full-screen rule may restore the artwork on a fraction.
    @Test func fractionsNeverMakeTheCapsuleAbsent() {
        for fraction in [0.5, 2.7] {
            let authorization = Detection.readNowPlayingAuthorization(using: reader([
                authorizationPath: [Detection.nowPlayingActivityID: fraction],
            ]))
            #expect(authorization == .unreadable, "\(fraction)")
            #expect(Detection.state(for: .init(osVersion: macOS27_3_1, nowPlayingAuthorization: authorization))
                    != .absent, "\(fraction)")

            for (autoHide, visible) in [(fraction, 0.0), (2.0, fraction)] {
                let menuBar = Detection.readMenuBarPreferences(using: reader([
                    autoHidePath: autoHide, visibleInFullscreenPath: visible,
                ]))
                #expect(Detection.state(for: .init(
                    osVersion: macOS27_3_1, nowPlayingAuthorization: .integer(1),
                    isScreenFullscreen: true, menuBar: menuBar
                )) != .absent, "autoHide=\(autoHide) visible=\(visible)")
            }
        }
    }
}

/// Q5 — the Now Playing switch in System Settings › Menu Bar › Live Activities (design R9).
struct NowPlayingSwitchDetectionTests {
    private func authorization(records: Any?) -> SystemPreferenceValue {
        var values: [String: Any] = [:]
        if let records { values[authorizationPath] = records }
        return Detection.readNowPlayingAuthorization(using: reader(values))
    }

    private func state(_ authorization: SystemPreferenceValue, os: OperatingSystemVersion = macOS27_3_1)
        -> SystemNowPlayingCapsuleState
    {
        Detection.state(for: .init(osVersion: os, nowPlayingAuthorization: authorization))
    }

    @Test func readsTheNowPlayingEntryOfTheAuthorizationRecords() {
        #expect(authorization(records: [Detection.nowPlayingActivityID: 0]) == .integer(0))
        #expect(authorization(records: [Detection.nowPlayingActivityID: 1]) == .integer(1))
        #expect(authorization(records: ["com.example.other": 0]) == .missing)
        #expect(authorization(records: nil) == .missing)
        #expect(authorization(records: [Detection.nowPlayingActivityID: "0"]) == .unreadable)
        #expect(authorization(records: [0, 1]) == .unreadable)
        #expect(authorization(records: "records") == .unreadable)
    }

    @Test func switchedOffMeansNoCapsule() {
        #expect(state(.integer(0)) == .absent)
    }

    @Test func switchedOnMeansTheCapsuleMayShow() {
        #expect(state(.integer(1)) == .present)
    }

    @Test func anythingElseIsUnknown() {
        for value: SystemPreferenceValue in [.missing, .unreadable, .integer(-1), .integer(2), .integer(99)] {
            #expect(state(value) == .unknown, "\(value)")
        }
    }

    @Test func systemsBeforeMacOS27_3IgnoreTheSwitch() {
        for value: SystemPreferenceValue in [.missing, .unreadable, .integer(0), .integer(1), .integer(2)] {
            #expect(state(value, os: macOS26_6) == .absent, "\(value)")
        }
    }
}

/// F8 — full screen with the menu bar hidden (design R8).
struct FullscreenMenuBarDetectionTests {
    private func menuBar(autoHide: Any?, visibleInFullscreen: Any?) -> Detection.MenuBarPreferences {
        var values: [String: Any] = [:]
        if let autoHide { values[autoHidePath] = autoHide }
        if let visibleInFullscreen { values[visibleInFullscreenPath] = visibleInFullscreen }
        return Detection.readMenuBarPreferences(using: reader(values))
    }

    private func state(
        fullscreen: Bool, autoHide: Any?, visibleInFullscreen: Any?, os: OperatingSystemVersion = macOS27_3_1,
        authorization: SystemPreferenceValue = .integer(1)
    ) -> SystemNowPlayingCapsuleState {
        Detection.state(for: .init(
            osVersion: os,
            nowPlayingAuthorization: authorization,
            isScreenFullscreen: fullscreen,
            menuBar: menuBar(autoHide: autoHide, visibleInFullscreen: visibleInFullscreen)
        ))
    }

    @Test func fullscreenOnlyAutoHideWithoutVisibleMenuBarMeansNoCapsule() {
        #expect(state(fullscreen: true, autoHide: 2, visibleInFullscreen: 0) == .absent)
        #expect(state(fullscreen: true, autoHide: 2, visibleInFullscreen: nil) == .absent)
        #expect(state(fullscreen: true, autoHide: 2, visibleInFullscreen: false) == .absent)
    }

    @Test func menuBarVisibleInFullscreenKeepsTheCapsule() {
        #expect(state(fullscreen: true, autoHide: 2, visibleInFullscreen: 1) != .absent)
        #expect(state(fullscreen: true, autoHide: 2, visibleInFullscreen: true) != .absent)
        #expect(state(fullscreen: true, autoHide: 2, visibleInFullscreen: "0") != .absent)
    }

    /// Only a missing key or `0`/`false` is confirmed; every other visibility value keeps the capsule.
    @Test func unconfirmedVisibilityValuesKeepTheCapsule() {
        for visible in rawCandidates where !["missing", "0", "false"].contains(visible.name) {
            #expect(state(fullscreen: true, autoHide: 2, visibleInFullscreen: visible.value) != .absent,
                    "visibleInFullscreen=\(visible.name)")
        }
        #expect(state(fullscreen: true, autoHide: 2, visibleInFullscreen: kCFBooleanFalse as Any) == .absent)
        #expect(state(fullscreen: true, autoHide: 2, visibleInFullscreen: kCFBooleanTrue as Any) != .absent)
    }

    /// Every auto-hide value other than the confirmed `2`, with every visibility value.
    @Test func otherAutoHideValuesKeepTheCapsule() {
        for autoHide in rawCandidates where autoHide.name != "2" {
            for visible in rawCandidates {
                #expect(
                    state(fullscreen: true, autoHide: autoHide.value, visibleInFullscreen: visible.value) != .absent,
                    "autoHide=\(autoHide.name) visibleInFullscreen=\(visible.name)"
                )
            }
        }
    }

    @Test func notInFullscreenKeepsTheCapsule() {
        for autoHide in rawCandidates {
            for visible in rawCandidates {
                #expect(
                    state(fullscreen: false, autoHide: autoHide.value, visibleInFullscreen: visible.value) != .absent,
                    "autoHide=\(autoHide.name) visibleInFullscreen=\(visible.name)"
                )
            }
        }
    }

    /// When the full-screen rule does not apply, the screen keeps what the Now Playing switch says.
    @Test func unmetRuleKeepsTheSwitchResult() {
        #expect(state(fullscreen: false, autoHide: 2, visibleInFullscreen: 0, authorization: .integer(1)) == .present)
        #expect(state(fullscreen: false, autoHide: 2, visibleInFullscreen: 0, authorization: .missing) == .unknown)
        #expect(state(fullscreen: true, autoHide: 0, visibleInFullscreen: 0, authorization: .integer(0)) == .absent)
    }

    @Test func systemsBeforeMacOS27_3AreAlwaysAbsent() {
        for fullscreen in [false, true] {
            for autoHide in rawCandidates {
                for visible in rawCandidates {
                    #expect(
                        state(fullscreen: fullscreen, autoHide: autoHide.value, visibleInFullscreen: visible.value,
                              os: macOS26_6) == .absent,
                        "fullscreen=\(fullscreen) autoHide=\(autoHide.name) visibleInFullscreen=\(visible.name)"
                    )
                }
            }
        }
    }
}

/// U6 / U9 — the detection order of design §2.1: OS version, playback window, Now Playing switch,
/// full screen, unreadable switch, otherwise present.
struct CapsuleDetectionOrderTests {
    private let hiddenMenuBar = Detection.MenuBarPreferences(autoHide: .integer(2), visibleInFullscreen: .integer(0))
    private let shownMenuBar = Detection.MenuBarPreferences(autoHide: .integer(0), visibleInFullscreen: .integer(1))
    private let authorizations: [SystemPreferenceValue] = [.missing, .unreadable, .integer(0), .integer(1), .integer(2)]

    private func state(
        os: OperatingSystemVersion = macOS27_3_1, playing: Bool = true, authorization: SystemPreferenceValue,
        fullscreen: Bool, menuBar: Detection.MenuBarPreferences
    ) -> SystemNowPlayingCapsuleState {
        Detection.state(for: .init(
            osVersion: os, isInPlaybackWindow: playing, nowPlayingAuthorization: authorization,
            isScreenFullscreen: fullscreen, menuBar: menuBar
        ))
    }

    @Test func beforeMacOS27_3EveryInputIsAbsent() {
        for playing in [false, true] { for authorization in authorizations { for fullscreen in [false, true] {
            for menuBar in [hiddenMenuBar, shownMenuBar, .unread] {
                #expect(state(os: macOS26_6, playing: playing, authorization: authorization,
                              fullscreen: fullscreen, menuBar: menuBar) == .absent)
            }
        } } }
    }

    @Test func outsideThePlaybackWindowIsAbsent() {
        for authorization in authorizations { for fullscreen in [false, true] {
            for menuBar in [hiddenMenuBar, shownMenuBar, .unread] {
                #expect(state(playing: false, authorization: authorization,
                              fullscreen: fullscreen, menuBar: menuBar) == .absent)
            }
        } }
    }

    @Test func switchedOffWinsWithoutTheFullscreenRule() {
        #expect(state(authorization: .integer(0), fullscreen: false, menuBar: hiddenMenuBar) == .absent)
        #expect(state(authorization: .integer(0), fullscreen: true, menuBar: shownMenuBar) == .absent)
    }

    @Test func fullscreenRuleWinsOverAnUnreadableSwitch() {
        for authorization: SystemPreferenceValue in [.missing, .unreadable, .integer(2), .integer(1)] {
            #expect(state(authorization: authorization, fullscreen: true, menuBar: hiddenMenuBar) == .absent,
                    "\(authorization)")
        }
    }

    @Test func otherwiseUnknownOrPresent() {
        #expect(state(authorization: .missing, fullscreen: false, menuBar: hiddenMenuBar) == .unknown)
        #expect(state(authorization: .unreadable, fullscreen: true, menuBar: shownMenuBar) == .unknown)
        #expect(state(authorization: .integer(1), fullscreen: true, menuBar: shownMenuBar) == .present)
        #expect(state(authorization: .integer(1), fullscreen: false, menuBar: hiddenMenuBar) == .present)
    }
}
