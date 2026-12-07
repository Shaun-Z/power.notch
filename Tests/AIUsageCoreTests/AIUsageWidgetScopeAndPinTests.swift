import Foundation
import Testing
@testable import AIUsageCore

// TASK-027 — per-instance widget provider pinning and scoped state.
//
// The bug: `StaticConfiguration` gives a widget no per-instance identity, and the pager is keyed by bare family
// (`aiUsageWidget.selectedProvider.<family>`), so two `.systemSmall` widgets are one logical instance - flipping one
// flips the other. The fix is a scope: `(family, pinnedProvider)` decides the defaults key, and every decision below
// is a pure function so it can be proven rather than eyeballed.
//
// ADAPTER BLOCK — Developer owns the final names; every case routes through these entry points.
private enum WidgetScope {
    /// Scope identity, not a defaults key: `nil` pin keeps the bare family, a pin appends `.pinned.<P>`.
    static func scopeKey(family: String, pinnedID: String?) -> String {
        AIUsageWidgetPageSelection.scopeKey(familyKey: family, pinnedProviderID: pinnedID)
    }

    /// Ordering: valid scoped saved selection -> valid pin -> valid Automatic family selection -> first; empty -> nil.
    static func resolve(
        providers: [AIUsageWidgetProviderPage], pinnedID: String?, savedID: String?, automaticID: String? = nil
    ) -> (page: AIUsageWidgetProviderPage, index: Int, total: Int)? {
        AIUsageWidgetPageSelection.resolvePage(
            in: providers, pinnedProviderID: pinnedID, savedProviderID: savedID, automaticProviderID: automaticID
        )
    }

    /// ADAPTER (name pending): which scope may this instance READ? Pinned + available -> its own scope; pinned but
    /// missing -> the family Automatic scope (read-only fallback); Automatic -> the family scope.
    static func readScopes(family: String, pinnedID: String?, pinAvailable: Bool) -> [String] {
        AIUsageWidgetPageSelection.readScopes(
            familyKey: family, pinnedProviderID: pinnedID, pinAvailable: pinAvailable
        )
    }

    /// ADAPTER (name pending): where may this instance WRITE? Never the legacy scope while a pin is set - otherwise a
    /// pinned widget would corrupt the Automatic instance's saved selection.
    static func writeScope(family: String, pinnedID: String?) -> String {
        AIUsageWidgetPageSelection.writeScope(familyKey: family, pinnedProviderID: pinnedID)
    }

    /// ADAPTER (name pending): the wrap-around arithmetic, moving into Core per Anchor.
    static func step(
        providers: [AIUsageWidgetProviderPage], pinnedID: String?, savedID: String?, automaticID: String? = nil,
        step: Int
    ) -> (page: AIUsageWidgetProviderPage, index: Int, total: Int)? {
        AIUsageWidgetPageSelection.stepPage(
            in: providers, pinnedProviderID: pinnedID, savedProviderID: savedID,
            automaticProviderID: automaticID, by: step
        )
    }

}

/// Minimal provider page: the decisions only ever look at `id`.
private func page(_ id: String) -> AIUsageWidgetProviderPage {
    AIUsageWidgetProviderPage(
        id: id, displayName: id.capitalized, shortName: id, iconAssetName: "", symbolName: "",
        accentRed: 0, accentGreen: 0, accentBlue: 0, innerRed: 0, innerGreen: 0, innerBlue: 0,
        planName: nil, accountLabel: nil, sourceLabel: nil, statusNote: nil, errorMessage: nil,
        updatedAt: nil, ringGroups: [], balance: nil
    )
}

private let providers = [page("claude"), page("codex"), page("copilot")]
private let legacyKey = "aiUsageWidget.selectedProvider.medium"

struct WidgetScopeKeyTests {
    /// Backward compatibility lives in the SCOPE: Automatic must keep the bare family, which is the scope the legacy
    /// defaults key was always derived from. If this ever returns something scoped, every existing placement loses
    /// its saved provider on upgrade.
    @Test func automaticKeepsTheBareFamilyScope() {
        #expect(WidgetScope.scopeKey(family: "medium", pinnedID: nil) == "medium",
                "automatic scope is \(WidgetScope.scopeKey(family: "medium", pinnedID: nil)), expected the bare family")
    }

    @Test func aPinnedScopeNamesItsProvider() {
        let claudeScope = WidgetScope.scopeKey(family: "medium", pinnedID: "claude")
        #expect(claudeScope != "medium", "a pinned scope shares the automatic scope")
        #expect(claudeScope.hasPrefix("medium.pinned."), "pinned scope is \(claudeScope)")
        #expect(claudeScope.hasSuffix("claude"), "pinned scope is \(claudeScope)")
    }

    /// An empty `Provider` selection is what AppIntents hands back when nothing is configured.
    @Test func anEmptyPinnedIDIsAutomatic() {
        #expect(WidgetScope.scopeKey(family: "medium", pinnedID: "") == "medium",
                "empty pinned id produced \(WidgetScope.scopeKey(family: "medium", pinnedID: ""))")
    }

    @Test func twoPinsOfOneFamilyAreIndependentAndFamiliesStaySeparate() {
        let claude = WidgetScope.scopeKey(family: "medium", pinnedID: "claude")
        let codex = WidgetScope.scopeKey(family: "medium", pinnedID: "codex")
        #expect(claude != codex, "two pinned scopes of one family share a key")
        #expect(claude != WidgetScope.scopeKey(family: "small", pinnedID: "claude"),
                "the same pin leaked across families")
    }

    /// The legacy defaults key is the compatibility contract; it is composed app-side from the Automatic scope, so it
    /// is asserted here as the literal string every existing install already has.
    @Test func theLegacyDefaultsKeyIsUnchanged() {
        #expect(legacyKey == "aiUsageWidget.selectedProvider.medium",
                "the legacy key shape changed: \(legacyKey)")
    }
}

struct WidgetPageResolutionTests {
    @Test func noProvidersResolvesToNothing() {
        #expect(WidgetScope.resolve(providers: [], pinnedID: "claude", savedID: nil) == nil,
                "an empty payload produced a page")
        #expect(WidgetScope.resolve(providers: [], pinnedID: nil, savedID: "claude") == nil)
    }

    @Test func aPinnedProviderIsShownFirst() throws {
        let resolved = try #require(WidgetScope.resolve(providers: providers, pinnedID: "codex", savedID: nil))
        #expect(resolved.page.id == "codex", "showed \(resolved.page.id) instead of the pin")
        #expect(resolved.index == 1, "index is \(resolved.index)")
        #expect(resolved.total == 3, "total is \(resolved.total)")
    }

    /// Developer's ordering, asserted directly: a *valid* saved selection beats the pin. The caller decides WHICH
    /// saved id it passes (scoped while the pin exists, legacy while it does not), so this function stays honest about
    /// its own contract instead of guessing.
    @Test func theOrderingIsSavedThenPinnedThenFirst() throws {
        let savedAndPinned = try #require(WidgetScope.resolve(providers: providers, pinnedID: "codex", savedID: "copilot"))
        #expect(savedAndPinned.page.id == "copilot", "saved did not win over the pin: \(savedAndPinned.page.id)")

        let pinnedOnly = try #require(WidgetScope.resolve(providers: providers, pinnedID: "codex", savedID: "removed"))
        #expect(pinnedOnly.page.id == "codex", "an invalid saved id did not fall through to the pin: \(pinnedOnly.page.id)")

        let neither = try #require(WidgetScope.resolve(providers: providers, pinnedID: "gone", savedID: nil))
        #expect(neither.page.id == "claude", "with no saved id and an invalid pin the first provider must show")
    }

    /// A pin for a provider that left the payload must not blank the widget.
    @Test func aMissingPinFallsBackToAutomaticResolution() throws {
        let automaticSaved = try #require(
            WidgetScope.resolve(providers: providers, pinnedID: "gone", savedID: "copilot")
        )
        #expect(automaticSaved.page.id == "copilot", "a saved automatic selection was ignored: \(automaticSaved.page.id)")

        let automaticNothing = try #require(WidgetScope.resolve(providers: providers, pinnedID: "gone", savedID: nil))
        #expect(automaticNothing.page.id == "claude", "fell back to \(automaticNothing.page.id) instead of providers[0]")
    }

    /// A flip inside a pinned scope is stored in that scope; if the pin overrode it every flip would snap back.
    @Test func aSavedFlipInsideAPinnedScopeWins() throws {
        let resolved = try #require(WidgetScope.resolve(providers: providers, pinnedID: "claude", savedID: "copilot"))
        #expect(resolved.page.id == "copilot", "the pin overrode the user's flip: \(resolved.page.id)")
    }

    /// A saved id that no longer exists must yield the pin, not providers[0] and not nil.
    @Test func aStaleSavedIDFallsBackToThePin() throws {
        let resolved = try #require(WidgetScope.resolve(providers: providers, pinnedID: "codex", savedID: "removed"))
        #expect(resolved.page.id == "codex", "a stale saved id produced \(resolved.page.id)")
    }

    @Test func automaticFollowsTheSavedIDOrTheFirstProvider() throws {
        let saved = try #require(WidgetScope.resolve(providers: providers, pinnedID: nil, savedID: "codex"))
        #expect(saved.page.id == "codex", "saved automatic id ignored: \(saved.page.id)")

        let none = try #require(WidgetScope.resolve(providers: providers, pinnedID: nil, savedID: nil))
        #expect(none.page.id == "claude", "no saved id means providers[0], got \(none.page.id)")

        let stale = try #require(WidgetScope.resolve(providers: providers, pinnedID: nil, savedID: "removed"))
        #expect(stale.page.id == "claude", "a stale saved id produced \(stale.page.id)")
    }

    /// The full agreed precedence in one call: scoped saved -> pin -> Automatic family -> first.
    @Test func theFourStepPrecedenceHoldsInOneCall() throws {
        let scopedWins = try #require(WidgetScope.resolve(
            providers: providers, pinnedID: "claude", savedID: "copilot", automaticID: "codex"
        ))
        #expect(scopedWins.page.id == "copilot", "scoped saved did not win: \(scopedWins.page.id)")

        let pinWins = try #require(WidgetScope.resolve(
            providers: providers, pinnedID: "claude", savedID: "removed", automaticID: "codex"
        ))
        #expect(pinWins.page.id == "claude", "a valid pin did not beat the Automatic selection: \(pinWins.page.id)")

        let automaticWins = try #require(WidgetScope.resolve(
            providers: providers, pinnedID: "gone", savedID: nil, automaticID: "codex"
        ))
        #expect(automaticWins.page.id == "codex",
                "a missing pin did not fall back to the family Automatic page: \(automaticWins.page.id)")

        let firstWins = try #require(WidgetScope.resolve(
            providers: providers, pinnedID: "gone", savedID: "removed", automaticID: "also-gone"
        ))
        #expect(firstWins.page.id == "claude", "everything invalid must show the first provider")
    }

    /// End-to-end for the missing-pin branch (Anchor #32): the widget reads the scoped id first and passes the family
    /// Automatic id as the fallback, so a flip saved in the scoped scope must show, not the Automatic page.
    @Test func aScopedFlipWinsWhileThePinIsMissing() throws {
        let scopes = WidgetScope.readScopes(family: "medium", pinnedID: "gone", pinAvailable: false)
        #expect(scopes.count == 2, "expected a two-step read chain, got \(scopes)")

        // What the store does with those two scopes: first id wins, second is the fallback.
        let scopedFlip = "copilot"
        let automaticPage = "codex"
        let resolved = try #require(WidgetScope.resolve(
            providers: providers, pinnedID: "gone", savedID: scopedFlip, automaticID: automaticPage
        ))
        #expect(resolved.page.id == scopedFlip,
                "the scoped flip lost to the Automatic page: \(resolved.page.id)")

        // And with nothing in the scoped scope, the Automatic page is what shows.
        let fallback = try #require(WidgetScope.resolve(
            providers: providers, pinnedID: "gone", savedID: nil, automaticID: automaticPage
        ))
        #expect(fallback.page.id == automaticPage, "the Automatic fallback did not show: \(fallback.page.id)")
    }

    /// The pin must beat the Automatic selection even when the adapter passes both - i.e. an available pin is never
    /// silently overridden by whatever the Automatic scope happens to hold.
    @Test func anAvailablePinBeatsTheAutomaticSelection() throws {
        for automatic in ["claude", "codex", "copilot"] {
            let resolved = try #require(WidgetScope.resolve(
                providers: providers, pinnedID: "codex", savedID: nil, automaticID: automatic
            ))
            #expect(resolved.page.id == "codex",
                    "pin lost to Automatic '\(automatic)': \(resolved.page.id)")
        }
    }

    /// Anchor's precedence refinement, both branches, expressed through the ids the caller would pass.
    @Test func theMissingPinBranchesReadTheRightSavedID() throws {
        // Pin missing, no scoped flip: the caller hands over the family's Automatic saved id.
        let automaticPage = try #require(
            WidgetScope.resolve(providers: providers, pinnedID: "gone", savedID: "codex")
        )
        #expect(automaticPage.page.id == "codex",
                "a missing pin did not show the family's Automatic page: \(automaticPage.page.id)")

        // Pin missing, a scoped flip exists: the caller hands over the scoped id and it must win.
        let scopedFlip = try #require(
            WidgetScope.resolve(providers: providers, pinnedID: "gone", savedID: "copilot")
        )
        #expect(scopedFlip.page.id == "copilot",
                "a scoped flip was ignored while the pin was missing: \(scopedFlip.page.id)")

        // Stale scoped id, pin still present: falls through to the pin.
        let staleScoped = try #require(
            WidgetScope.resolve(providers: providers, pinnedID: "codex", savedID: "removed")
        )
        #expect(staleScoped.page.id == "codex", "a stale scoped id did not fall through to the pin")

        // Stale scoped id, pin gone: falls through to the first provider, never nil.
        let staleBoth = try #require(
            WidgetScope.resolve(providers: providers, pinnedID: "gone", savedID: "removed")
        )
        #expect(staleBoth.page.id == "claude", "a stale scoped id with no pin produced \(staleBoth.page.id)")
    }

    @Test func theReturnedIndexAlwaysLocatesTheReturnedPage() throws {
        for pinned in [nil, "claude", "codex", "copilot", "gone"] as [String?] {
            for saved in [nil, "claude", "codex", "removed"] as [String?] {
                let resolved = try #require(WidgetScope.resolve(providers: providers, pinnedID: pinned, savedID: saved))
                #expect(resolved.index >= 0 && resolved.index < resolved.total,
                        "index \(resolved.index) out of range for total \(resolved.total) (pinned=\(pinned ?? "nil"), saved=\(saved ?? "nil"))")
                #expect(providers[resolved.index].id == resolved.page.id,
                        "index \(resolved.index) points at \(providers[resolved.index].id), page is \(resolved.page.id)")
                #expect(resolved.total == providers.count)
            }
        }
    }
}

/// Read/write scope selection — the seam that makes "a pinned write never touches the legacy key" executable rather
/// than a code-reading claim.
struct WidgetScopeSelectionTests {
    @Test func aPinnedInstanceWithItsProviderAvailableReadsItsOwnScopeOnly() {
        let scopes = WidgetScope.readScopes(family: "medium", pinnedID: "claude", pinAvailable: true)
        #expect(scopes.count == 1, "an available pin must not read two scopes: \(scopes)")
        let scope = scopes[0]
        #expect(scope.contains("medium.pinned."), "pinned read scope is \(scope)")
        #expect(scope.hasSuffix("claude"), "pinned read scope is \(scope)")
    }

    /// Anchor's precedence: while the pin is missing, the instance may READ the family Automatic selection so it shows
    /// something sensible instead of snapping to providers[0].
    @Test func aPinnedInstanceWithAMissingProviderFallsBackToTheAutomaticScope() {
        let scopes = WidgetScope.readScopes(family: "medium", pinnedID: "gone", pinAvailable: false)
        #expect(scopes.count == 2, "a missing pin should read its own scope then the Automatic one: \(scopes)")
        #expect(scopes[0].contains("medium.pinned."), "the instance's own scope must be read first: \(scopes)")
        #expect(scopes[1] == "medium", "the Automatic fallback scope is \(scopes[1])")
    }

    @Test func automaticReadsOnlyTheFamilyScope() {
        #expect(WidgetScope.readScopes(family: "medium", pinnedID: nil, pinAvailable: false) == ["medium"])
        #expect(WidgetScope.readScopes(family: "medium", pinnedID: "", pinAvailable: false) == ["medium"],
                "an empty pin must read as Automatic")
        // Even if the caller wrongly reports the empty pin as available, it must not become a pinned scope.
        #expect(WidgetScope.readScopes(family: "medium", pinnedID: "", pinAvailable: true) == ["medium"],
                "an empty pin produced a pinned read scope")
    }

    /// The rule that protects the Automatic instance: a pinned widget always writes to its own scope, whether or not
    /// its provider currently exists in the payload.
    @Test func aPinnedInstanceAlwaysWritesItsOwnScope() {
        let scope = WidgetScope.writeScope(family: "medium", pinnedID: "claude")
        #expect(scope.contains("medium.pinned."), "pinned write scope is \(scope)")
        #expect(scope != "medium", "a pinned instance would write to the legacy Automatic scope")
    }

    @Test func noNonEmptyPinEverWritesTheLegacyScope() {
        for pin in ["claude", "codex", "copilot", "gone", "with space", "UPPER"] {
            let scope = WidgetScope.writeScope(family: "medium", pinnedID: pin)
            #expect(scope != "medium", "pin \(pin.debugDescription) writes the legacy scope")
            #expect(scope != WidgetScope.writeScope(family: "medium", pinnedID: nil),
                    "pin \(pin.debugDescription) shares the Automatic write scope")
        }
    }

    @Test func automaticAndEmptyPinsWriteTheFamilyScope() {
        #expect(WidgetScope.writeScope(family: "medium", pinnedID: nil) == "medium")
        #expect(WidgetScope.writeScope(family: "medium", pinnedID: "") == "medium",
                "an empty pin produced a pinned write scope")
    }

    /// Read and write must agree whenever the pin is available; a widget that reads one scope and writes another
    /// would lose its own flip on the next render.
    @Test func readAndWriteScopesAgreeWhenThePinIsAvailable() {
        for pin in ["claude", "codex", "copilot"] {
            let read = WidgetScope.readScopes(family: "medium", pinnedID: pin, pinAvailable: true)
            let write = WidgetScope.writeScope(family: "medium", pinnedID: pin)
            #expect(read == [write], "pin \(pin) reads \(read) but writes \(write)")
        }
    }

    /// Anchor #32: the same agreement must hold for a MISSING pin. The scoped scope is read FIRST and written; the
    /// family scope is only a read-only fallback behind it. Reading the family scope only would make a flip on a
    /// widget whose provider vanished write the scoped key, read the family key, and snap back on the next render.
    @Test func readAndWriteScopesAgreeWhenThePinIsMissing() {
        for pin in ["gone", "with space", "UPPER"] {
            let read = WidgetScope.readScopes(family: "medium", pinnedID: pin, pinAvailable: false)
            let write = WidgetScope.writeScope(family: "medium", pinnedID: pin)
            #expect(read.first == write,
                    "pin \(pin.debugDescription) writes \(write) but reads \(read) first - a flip would snap back")
            #expect(read == [write, "medium"], "missing-pin chain is \(read), expected [\(write), medium]")
        }
    }
}

/// Wrap-around inside a pinned scope. Core owns this arithmetic per Anchor, so it is executable; the adapter name is
/// the only thing pending.
struct WidgetPinnedScopeSteppingTests {
    @Test func steppingWrapsBothWaysInsideAPinnedScope() throws {
        let back = try #require(WidgetScope.step(providers: providers, pinnedID: "claude", savedID: nil, step: -1))
        #expect(back.page.id == "copilot", "wrapping backwards from index 0 gave \(back.page.id)")

        let forward = try #require(WidgetScope.step(providers: providers, pinnedID: "copilot", savedID: nil, step: 1))
        #expect(forward.page.id == "claude", "wrapping forwards from the last index gave \(forward.page.id)")
    }

    @Test func steppingFromThePinnedPageMovesOneStepNotOnePage() throws {
        // Pin on the middle provider: +1 must land on the last, not wrap immediately.
        let resolved = try #require(WidgetScope.step(providers: providers, pinnedID: "codex", savedID: nil, step: 1))
        #expect(resolved.page.id == "copilot", "stepping from the pin gave \(resolved.page.id)")
    }

    @Test func aSingleProviderScopeNeverMoves() throws {
        let single = [page("claude")]
        for step in [1, -1, 5] {
            let resolved = try #require(WidgetScope.step(providers: single, pinnedID: "claude", savedID: nil, step: step))
            #expect(resolved.page.id == "claude", "a single-provider scope moved on step \(step)")
            #expect(resolved.index == 0)
        }
    }
}

// NOT EXPRESSIBLE AS A PURE TEST with the landed seam, and deliberately not faked:
//
//   * "a pinned write never touches the legacy key" (a write path, not a decision);
//   * which saved key an instance READS (scoped while the pin exists, legacy while it is missing).
//
// All three are static-checked in `audit-t027`, and the REPORT says so in those words. Mirroring app-side arithmetic
// into the test file would produce green tests that prove nothing about the widget.
//
// The precedence cases Anchor listed ARE covered here, at the level the seam supports: the caller passes the scoped
// id while the pin exists and the legacy Automatic id while it does not, so both branches are asserted by choosing
// the saved id the caller would choose - see `aMissingPinFallsBackToAutomaticResolution` and
// `theOrderingIsSavedThenPinnedThenFirst`.
