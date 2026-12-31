import Foundation
import Testing
@testable import MediaCore

// TASK-021 — pure policy seam for the notch's per-frame work.
//
// `NotchPlaybackPolicy.frameInterval(isPlaying:isVisible:isScreenLocked:notchOpen:feature:) -> TimeInterval?`
// where `nil` means paused. Three features: `.rim` (samples the compositor keyframes), `.lyrics`, `.slider`.
//
// The matrix is derived from Anchor's spec, not from the implementation: nothing may animate unless it is playing,
// visible and unlocked; the slider additionally requires the notch to be open; and no feature may request a frame
// faster than 30 fps. If any cell disagrees, the test fails rather than the expectation being adjusted quietly.

private let features: [NotchPlaybackPolicy.Feature] = [.rim, .lyrics, .slider]
private let frameFloor = 1.0 / 30.0   // anything smaller is faster than 30 fps

private func interval(
    playing: Bool = true,
    visible: Bool = true,
    locked: Bool = false,
    open: Bool = false,
    feature: NotchPlaybackPolicy.Feature
) -> TimeInterval? {
    NotchPlaybackPolicy.frameInterval(
        isPlaying: playing, isVisible: visible, isScreenLocked: locked, notchOpen: open, feature: feature
    )
}

struct NotchPlaybackPolicyTests {
    /// The whole boolean space, so no single combination can be quietly wrong.
    @Test func onlyPlayingVisibleUnlockedStatesAnimate() {
        for playing in [true, false] {
            for visible in [true, false] {
                for locked in [true, false] {
                    for open in [true, false] {
                        for feature in features {
                            let value = interval(playing: playing, visible: visible, locked: locked, open: open, feature: feature)
                            let shouldAnimate = playing && visible && !locked && (feature != .slider || open)
                            let wanted = shouldAnimate ? "an interval" : "nil"
                            let observed = String(describing: value)
                            #expect(
                                (value != nil) == shouldAnimate,
                                "playing=\(playing) visible=\(visible) locked=\(locked) open=\(open) \(feature): got \(observed), expected \(wanted)"
                            )
                        }
                    }
                }
            }
        }
    }

    /// A paused track is the case the fix exists for: no feature may keep ticking while nothing is playing.
    @Test func pausedPlaybackPausesEveryFeatureInBothNotchStates() {
        for open in [true, false] {
            for feature in features {
                #expect(interval(playing: false, open: open, feature: feature) == nil,
                        "\(feature) still animates with playback paused (open: \(open))")
            }
        }
    }

    @Test func aLockedScreenPausesEveryFeature() {
        for open in [true, false] {
            for feature in features {
                #expect(interval(locked: true, open: open, feature: feature) == nil,
                        "\(feature) still animates while the screen is locked (open: \(open))")
            }
        }
    }

    @Test func aHiddenNotchPausesEveryFeature() {
        for open in [true, false] {
            #expect(interval(visible: false, open: open, feature: .rim) == nil)
            #expect(interval(visible: false, open: open, feature: .lyrics) == nil)
            #expect(interval(visible: false, open: open, feature: .slider) == nil)
        }
    }

    /// The rim samples compositor keyframes: it must not run at display rate (60/120 Hz), because the animation
    /// itself is already running on the render server and the sampling only exists to re-seed keyframe data.
    @Test func theRimSamplesAtEighteenFramesPerSecond() throws {
        let value = try #require(interval(feature: .rim))
        #expect(abs(value - 1.0 / 18.0) < 1e-9, "rim interval is \(value), expected 1/18 s")
        #expect(value >= frameFloor, "the rim asks for frames faster than 30 fps: \(value)")
    }

    @Test func lyricsPollAtTenHertz() throws {
        let value = try #require(interval(feature: .lyrics))
        #expect(abs(value - 0.1) < 1e-9, "lyrics interval is \(value), expected 0.1 s")
    }

    /// One sample per second, with Core Animation interpolating the fill between samples
    /// (\`PlaybackTrackFill\`). The cadence is deliberately coarse because the smoothness now comes from the layer
    /// animation, not from the clock.
    @Test func theSliderTicksOncePerSecondAndOnlyWhenOpen() throws {
        let open = try #require(interval(open: true, feature: .slider))
        #expect(abs(open - 1.0) < 1e-9, "slider interval is \(open), expected 1.0 s")
        #expect(interval(open: false, feature: .slider) == nil,
                "the slider keeps ticking while the notch is closed")
    }

    /// Single source of truth: the returned intervals must be the policy's own constants, so a rate cannot be
    /// changed in one place and silently disagree with the app.
    @Test func theIntervalsComeFromThePolicyConstants() throws {
        #expect(try #require(interval(feature: .rim)) == NotchPlaybackPolicy.rimFrameInterval)
        #expect(try #require(interval(open: true, feature: .slider)) == NotchPlaybackPolicy.sliderFrameInterval)
    }

    /// The slider is coarse *because* something else interpolates. If the constants ever let the slider fall behind
    /// the lyrics' rate while the interpolation is removed, the fill would visibly step.
    @Test func theSliderIsTheCoarsestFeatureAndTheRimTheFinest() throws {
        let rim = try #require(interval(open: true, feature: .rim))
        let lyrics = try #require(interval(open: true, feature: .lyrics))
        let slider = try #require(interval(open: true, feature: .slider))
        #expect(rim < lyrics && lyrics < slider,
                "expected rim < lyrics < slider, got \(rim), \(lyrics), \(slider)")
    }

    /// Opening the notch must not make the rim or the lyrics run faster: only the slider is notch-state dependent.
    @Test func onlyTheSliderDependsOnTheNotchState() throws {
        for feature in [NotchPlaybackPolicy.Feature.rim, .lyrics] {
            let closed = try #require(interval(open: false, feature: feature))
            let open = try #require(interval(open: true, feature: feature))
            #expect(closed == open, "\(feature) changed interval with the notch state: \(closed) vs \(open)")
        }
    }

    @Test func noFeatureRequestsAZeroNegativeOrSubThirtyFrameInterval() {
        for playing in [true, false] {
            for visible in [true, false] {
                for locked in [true, false] {
                    for open in [true, false] {
                        for feature in features {
                            guard let value = interval(playing: playing, visible: visible, locked: locked,
                                                       open: open, feature: feature) else { continue }
                            #expect(value > 0, "zero/negative interval for \(feature): \(value)")
                            #expect(value >= frameFloor, "\(feature) asks for frames faster than 30 fps: \(value)")
                        }
                    }
                }
            }
        }
    }

    /// Relative cost: the rim is the fastest of the three, the slider the slowest. If this ordering inverts, one of
    /// the features has been given a rate nobody argued for.
    @Test func theFrameRatesAreOrderedRimThenLyricsThenSlider() throws {
        let rim = try #require(interval(open: true, feature: .rim))
        let lyrics = try #require(interval(open: true, feature: .lyrics))
        let slider = try #require(interval(open: true, feature: .slider))
        #expect(rim < lyrics, "rim (\(rim)) is not faster than lyrics (\(lyrics))")
        #expect(lyrics < slider, "lyrics (\(lyrics)) is not faster than the slider (\(slider))")
    }

    /// The light needs its switch, playback, and a surface to draw on.
    @Test func theEdgeLightShowsOnlyWhilePlayingWithItsSwitchOn() {
        for isOn in [true, false] {
            for playing in [true, false] {
                for visible in [true, false] {
                    for locked in [true, false] {
                        let shows = NotchPlaybackPolicy.showsEdgeLight(
                            isOn: isOn, isPlaying: playing, isVisible: visible, isScreenLocked: locked
                        )
                        #expect(shows == (isOn && playing && visible && !locked),
                                "on \(isOn), playing \(playing), visible \(visible), locked \(locked)")
                    }
                }
            }
        }
    }

    @Test func thePolicyIsPure() {
        for feature in features {
            let first = interval(open: true, feature: feature)
            let second = interval(open: true, feature: feature)
            #expect(first == second, "\(feature) returned \(String(describing: first)) then \(String(describing: second))")
        }
    }
}
