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

struct SystemNowPlayingCapsuleDetectionTests {
    private func state(_ major: Int, _ minor: Int, _ patch: Int = 0) -> SystemNowPlayingCapsuleState {
        SystemNowPlayingCapsuleDetection.state(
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

    @Test func macOS27_3AndLaterHaveTheCapsule() {
        #expect(state(27, 3) == .present)
        #expect(state(27, 3, 1) == .present)
        #expect(state(27, 4) == .present)
        #expect(state(28, 0) == .present)
    }
}
