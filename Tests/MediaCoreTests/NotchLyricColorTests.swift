import AppKit
import Foundation
import Testing
@testable import MediaCore

// TASK-021 — pure lyric colour resolution.
//
// `NotchLyricColor.resolve(style:customData:albumColor:fallbackColor:) -> NSColor` with modes
// `.systemDefault`, `.albumArt`, `.custom`. Per Developer: "mode and input alone determine the raw selected NSColor,
// the app retains existing brightness adjustment" — so this seam must NOT apply any minimum-brightness clamp, and a
// very dark album colour must come back unchanged. Applying the clamp twice would silently brighten the lyric text.
//
// Landed shapes: `NotchLyricColor.Style: String` (`.systemDefault` = "default", `.albumArt`, `.custom`) and
// `customData: Data?` holding an `NSKeyedArchiver` archive of an `NSColor`.
private typealias Style = NotchLyricColor.Style

private let red = NSColor(srgbRed: 1, green: 0, blue: 0, alpha: 1)
private let green = NSColor(srgbRed: 0, green: 1, blue: 0, alpha: 1)
private let white = NSColor(srgbRed: 1, green: 1, blue: 1, alpha: 1)
private let nearBlack = NSColor(srgbRed: 0.02, green: 0.02, blue: 0.03, alpha: 1)

/// `customData` for a colour: ADAPTER — replace with whatever serialisation `NotchLyricColor` expects.
private func customData(for color: NSColor) throws -> Data {
    try NSKeyedArchiver.archivedData(withRootObject: color, requiringSecureCoding: false)
}

/// Component comparison in sRGB: NSColor equality is not reliable across colour spaces.
private func matches(_ lhs: NSColor, _ rhs: NSColor, tolerance: CGFloat = 0.004) -> Bool {
    guard let left = lhs.usingColorSpace(.sRGB), let right = rhs.usingColorSpace(.sRGB) else { return false }
    return abs(left.redComponent - right.redComponent) <= tolerance
        && abs(left.greenComponent - right.greenComponent) <= tolerance
        && abs(left.blueComponent - right.blueComponent) <= tolerance
        && abs(left.alphaComponent - right.alphaComponent) <= tolerance
}

struct NotchLyricColorTests {
    /// `systemDefault` is white, not "whatever the caller passed as fallback": the fallback exists for unusable
    /// *custom* data, and conflating the two would make the default style follow an unrelated colour.
    @Test func systemDefaultIsWhiteRegardlessOfAlbumCustomOrFallback() throws {
        let data = try customData(for: green)
        for album in [red, green, nearBlack] {
            for fallback in [red, green, nearBlack] {
                let resolved = NotchLyricColor.resolve(
                    style: .systemDefault, customData: data, albumColor: album, fallbackColor: fallback
                )
                let description = "album \(album), fallback \(fallback)"
                #expect(matches(resolved, white),
                        "systemDefault returned \(resolved) instead of white (\(description))")
            }
        }
    }

    @Test func albumArtReturnsTheAlbumColour() throws {
        let resolved = NotchLyricColor.resolve(
            style: .albumArt, customData: try customData(for: green), albumColor: red, fallbackColor: white
        )
        #expect(matches(resolved, red), "albumArt returned \(resolved), expected the album colour")
    }

    @Test func customReturnsTheConfiguredColour() throws {
        let resolved = NotchLyricColor.resolve(
            style: .custom, customData: try customData(for: green), albumColor: red, fallbackColor: white
        )
        #expect(matches(resolved, green), "custom returned \(resolved), expected the configured colour")
    }

    /// The seam must return the raw colour: the app applies `ensureMinimumBrightness` afterwards. If this ever fails
    /// because the clamp moved *into* the policy, the text would be brightened twice.
    @Test func theRawColourIsReturnedWithoutABrightnessClamp() throws {
        let resolved = NotchLyricColor.resolve(
            style: .albumArt, customData: nil, albumColor: nearBlack, fallbackColor: white
        )
        #expect(matches(resolved, nearBlack),
                "a dark album colour came back brightened to \(resolved); the brightness adjustment must stay in the app")
    }

    @Test func corruptCustomDataFallsBackInsteadOfCrashing() {
        for payload in [Data(), Data([0x00, 0xFF, 0x10]), Data("not a colour".utf8)] as [Data?] {
            let resolved = NotchLyricColor.resolve(
                style: .custom, customData: payload, albumColor: red, fallbackColor: white
            )
            #expect(matches(resolved, white),
                    "unusable custom data returned \(resolved) instead of the fallback")
        }
        let missing = NotchLyricColor.resolve(
            style: .custom, customData: nil, albumColor: red, fallbackColor: white
        )
        #expect(matches(missing, white), "missing custom data returned \(missing) instead of the fallback")
    }

    /// Mode alone decides which input matters: varying the *other* inputs must not move the result.
    @Test func onlyTheSelectedModeContributes() throws {
        let fixed = try customData(for: green)
        let albumA = NotchLyricColor.resolve(
            style: .albumArt, customData: fixed, albumColor: red, fallbackColor: white
        )
        let albumB = NotchLyricColor.resolve(
            style: .albumArt, customData: try customData(for: nearBlack), albumColor: red, fallbackColor: nearBlack
        )
        #expect(matches(albumA, albumB), "albumArt changed when irrelevant inputs changed: \(albumA) vs \(albumB)")

        let customA = NotchLyricColor.resolve(
            style: .custom, customData: fixed, albumColor: red, fallbackColor: white
        )
        let customB = NotchLyricColor.resolve(
            style: .custom, customData: fixed, albumColor: nearBlack, fallbackColor: nearBlack
        )
        #expect(matches(customA, customB), "custom changed when irrelevant inputs changed: \(customA) vs \(customB)")
    }

    @Test func theSameInputsAlwaysProduceTheSameColour() {
        let first = NotchLyricColor.resolve(style: .albumArt, customData: nil, albumColor: red, fallbackColor: white)
        let second = NotchLyricColor.resolve(style: .albumArt, customData: nil, albumColor: red, fallbackColor: white)
        #expect(matches(first, second), "resolution is not deterministic: \(first) vs \(second)")
    }

    /// A transparent or greyscale input must survive the round trip: a colour that loses its alpha would render the
    /// lyric text at full opacity behind a translucent notch.
    @Test func alphaIsPreserved() throws {
        let translucent = NSColor(srgbRed: 0, green: 0, blue: 1, alpha: 0.35)
        let resolved = NotchLyricColor.resolve(
            style: .albumArt, customData: nil, albumColor: translucent, fallbackColor: white
        )
        #expect(matches(resolved, translucent, tolerance: 0.01),
                "alpha was not preserved: \(resolved) vs \(translucent)")
    }
}
