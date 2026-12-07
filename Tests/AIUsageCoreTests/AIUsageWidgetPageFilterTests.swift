import Foundation
import Testing
@testable import AIUsageCore

// TASK-028 — widget provider order/visibility and per-provider item filtering.
//
// The filter runs app-side when the widget payload is built, and the extension cannot tell a filtered payload from an
// unfiltered one — a mistake here renders as a wrong widget, not as an error. So the decision is pure Core, and this
// file is where it is pinned.
//
// Landed shape (Developer #44 + Anchor #47):
//   AIUsageWidgetContentSettings
//     var providerOrder: [String] = []
//     var hiddenProviderIDs: Set<String> = []
//     var hiddenItemIDsByProvider: [String: Set<String>] = [:]      // ring-group ids AND balance ids
//     func orderedProviderIDs(enabledProviderIDs: [String]) -> [String]
//     func filter(pages: [AIUsageWidgetProviderPage]) -> [AIUsageWidgetProviderPage]
//     static func balanceItemID(currency: String) -> String          // per provider + currency
// The balance is just another item in the provider's hidden set, which is why a hidden USD balance leaves a newly
// reported CNY balance visible.

// MARK: - fixtures

private func window(_ id: String) -> AIUsageWidgetWindow {
    AIUsageWidgetWindow(id: id, label: id, usedPercent: 10, detailText: nil, resetAt: nil, isEstimated: false)
}

private func group(_ id: String) -> AIUsageWidgetRingGroup {
    AIUsageWidgetRingGroup(id: id, label: id, outerWindow: window(id + ".outer"), innerWindow: nil)
}

private func balance(_ currency: String) -> AIUsageWidgetBalance {
    AIUsageWidgetBalance(
        currency: currency, remaining: 12, usedThisPeriod: 3, limit: 15,
        periodLabel: "month", formattedRemaining: "12", compactFormattedRemaining: "12",
        formattedBreakdown: nil
    )
}

private func page(
    _ id: String, groups: [String] = ["five_hour"], currency: String? = "USD"
) -> AIUsageWidgetProviderPage {
    AIUsageWidgetProviderPage(
        id: id, displayName: id.capitalized, shortName: id, iconAssetName: "", symbolName: "",
        accentRed: 0, accentGreen: 0, accentBlue: 0, innerRed: 0, innerGreen: 0, innerBlue: 0,
        planName: nil, accountLabel: nil, sourceLabel: nil, statusNote: nil, errorMessage: nil,
        updatedAt: nil, ringGroups: groups.map(group), balance: currency.map(balance)
    )
}

private let threeProviders = [
    page("claude", groups: ["five_hour", "seven_day"]),
    page("codex", groups: ["codex_weekly"]),
    page("copilot", groups: ["copilot_monthly"], currency: nil),
]

private func settings(
    order: [String] = [], hiddenProviders: Set<String> = [], hiddenItems: [String: Set<String>] = [:]
) -> AIUsageWidgetContentSettings {
    var value = AIUsageWidgetContentSettings()
    value.providerOrder = order
    value.hiddenProviderIDs = hiddenProviders
    value.hiddenItemIDsByProvider = hiddenItems
    return value
}

// MARK: - 1. default identity

struct WidgetFilterIdentityTests {
    /// No saved settings must be indistinguishable from "no filter": same providers, same order, same groups, same
    /// balance. Anyone who never opened Settings keeps exactly today's widget.
    @Test func noSettingsReturnsTheInputUntouched() {
        let output = AIUsageWidgetContentSettings().filter(pages: threeProviders)
        #expect(output == threeProviders, "the default filter changed the payload")
        #expect(output.map(\.id) == ["claude", "codex", "copilot"], "order changed: \(output.map(\.id))")
        #expect(output[0].ringGroups.map(\.id) == ["five_hour", "seven_day"], "groups changed")
        #expect(output[0].balance != nil && output[1].balance != nil && output[2].balance == nil, "balances changed")
    }

    @Test func emptyInputStaysEmpty() {
        #expect(AIUsageWidgetContentSettings().filter(pages: []).isEmpty)
    }
}

// MARK: - 2. order

struct WidgetFilterOrderTests {
    @Test func theSavedOrderIsAppliedToTheEnabledProviders() {
        let ids = settings(order: ["codex", "claude"]).orderedProviderIDs(enabledProviderIDs: ["claude", "codex", "copilot"])
        #expect(ids == ["codex", "claude", "copilot"],
                "order is \(ids) - enabled providers missing from the saved order must be appended, not dropped")
    }

    /// The most likely implementation mistake in the whole task: filtering the saved order to the payload silently
    /// deletes any provider added after the user last touched Settings.
    @Test func enabledProvidersMissingFromTheSavedOrderAreAppended() {
        let ids = settings(order: ["copilot"]).orderedProviderIDs(enabledProviderIDs: ["claude", "codex", "copilot"])
        #expect(ids == ["copilot", "claude", "codex"], "got \(ids)")
        #expect(ids.count == 3, "a provider vanished")
    }

    /// Anchor #47: a provider that is dormant keeps its saved slot, so re-enabling it restores the position instead
    /// of appending it at the end.
    @Test func dormantProvidersKeepTheirSlotForWhenTheyComeBack() {
        let stored = settings(order: ["codex", "claude", "copilot"])
        // `claude` is dormant right now (not enabled), so it must not appear in the output...
        let now = stored.orderedProviderIDs(enabledProviderIDs: ["codex", "copilot"])
        #expect(now == ["codex", "copilot"], "got \(now)")
        // ...but its slot must still be remembered, so coming back puts it in the middle, not at the end.
        let restored = stored.orderedProviderIDs(enabledProviderIDs: ["codex", "claude", "copilot"])
        #expect(restored == ["codex", "claude", "copilot"],
                "a re-enabled provider was appended instead of returning to its slot: \(restored)")
        #expect(stored.providerOrder == ["codex", "claude", "copilot"], "the stored order was mutated")
    }

    @Test func savedIDsThatAreNotEnabledAreIgnoredWithoutBeingStripped() {
        let stored = settings(order: ["codex", "ghost", "claude"])
        let ids = stored.orderedProviderIDs(enabledProviderIDs: ["claude", "codex", "copilot"])
        #expect(ids == ["codex", "claude", "copilot"], "got \(ids)")
        #expect(stored.providerOrder.contains("ghost"), "the unknown id was stripped from the model")
    }

    @Test func duplicateSavedIDsDoNotDuplicateProviders() {
        let ids = settings(order: ["codex", "codex", "claude", "codex"])
            .orderedProviderIDs(enabledProviderIDs: ["claude", "codex", "copilot"])
        #expect(ids == ["codex", "claude", "copilot"], "got \(ids)")
        #expect(ids.count == Set(ids).count, "duplicate providers emitted")
    }

    @Test func theFilteredPayloadFollowsTheOrder() {
        let output = settings(order: ["copilot", "codex"]).filter(pages: threeProviders)
        #expect(output.map(\.id) == ["copilot", "codex", "claude"], "got \(output.map(\.id))")
    }
}

// MARK: - 3. hiding providers and items

struct WidgetFilterHidingTests {
    @Test func aHiddenProviderIsRemoved() {
        let output = settings(hiddenProviders: ["codex"]).filter(pages: threeProviders)
        #expect(output.map(\.id) == ["claude", "copilot"], "got \(output.map(\.id))")
    }

    @Test func aHiddenRingGroupRemovesOnlyThatGroup() {
        let output = settings(hiddenItems: ["claude": ["seven_day"]]).filter(pages: threeProviders)
        #expect(output[0].ringGroups.map(\.id) == ["five_hour"], "groups are \(output[0].ringGroups.map(\.id))")
        #expect(output[1].ringGroups.map(\.id) == ["codex_weekly"], "another provider's groups changed")
        #expect(output.count == 3, "hiding a group removed a provider")
    }

    @Test func hidingTheBalanceAffectsOnlyItsProvider() {
        let balanceID = AIUsageWidgetContentSettings.balanceItemID(currency: "USD")
        let output = settings(hiddenItems: ["claude": [balanceID]]).filter(pages: threeProviders)
        #expect(output[0].balance == nil, "claude's balance survived")
        #expect(output[1].balance != nil, "codex's balance was removed too")
        #expect(!output[0].ringGroups.isEmpty, "hiding the balance also removed the rings")
    }

    @Test func unknownHiddenIDsAreIgnored() {
        let output = settings(
            hiddenProviders: ["ghost"], hiddenItems: ["claude": ["nope"], "phantom": ["anything"]]
        ).filter(pages: threeProviders)
        #expect(output == threeProviders, "an unknown hidden id changed the payload")
    }
}

// MARK: - 4. currency-scoped balance identity (Anchor #47)

struct WidgetBalanceItemIDTests {
    @Test func theBalanceItemIDIsCaseInsensitive() {
        let upper = AIUsageWidgetContentSettings.balanceItemID(currency: "USD")
        let lower = AIUsageWidgetContentSettings.balanceItemID(currency: "usd")
        #expect(upper == lower, "balance ids differ by case: \(upper) vs \(lower)")
    }

    @Test func differentCurrenciesHaveDifferentBalanceIDs() {
        #expect(AIUsageWidgetContentSettings.balanceItemID(currency: "USD")
                != AIUsageWidgetContentSettings.balanceItemID(currency: "CNY"))
    }

    /// Hiding the USD balance must not hide a balance that is now reported in CNY - the user hid one currency, not
    /// "the balance".
    @Test func hidingUSDLeavesANewlyReportedCNYBalanceVisible() {
        let cnyPage = [page("xiaomi", currency: "CNY")]
        let balanceID = AIUsageWidgetContentSettings.balanceItemID(currency: "USD")
        let output = settings(hiddenItems: ["xiaomi": [balanceID]]).filter(pages: cnyPage)
        #expect(output.count == 1)
        #expect(output[0].balance != nil, "hiding USD also hid a CNY balance")
        #expect(output[0].balance?.currency == "CNY")

        // And the same settings DO hide it once it reports USD.
        let usdPage = [page("xiaomi", currency: "USD")]
        let hidden = settings(hiddenItems: ["xiaomi": [balanceID]]).filter(pages: usdPage)
        #expect(hidden[0].balance == nil, "the USD balance was not hidden")
    }
}

// MARK: - 5. hidden-set semantics (new things show by default)

struct WidgetFilterDefaultVisibilityTests {
    /// With a *visible* set, every provider released after the user last opened Settings would silently not appear.
    @Test func aProviderTheModelHasNeverSeenIsVisibleAndAppended() {
        let withNewcomer = threeProviders + [page("newcomer")]
        let output = settings(hiddenProviders: ["codex"]).filter(pages: withNewcomer)
        #expect(output.map(\.id).contains("newcomer"), "a brand-new provider was hidden by default")
        #expect(output.last?.id == "newcomer", "a brand-new provider was not appended at the end")
    }

    @Test func aRingGroupTheModelHasNeverSeenIsVisible() {
        let extended = [page("claude", groups: ["five_hour", "brand_new"])]
        let output = settings(hiddenItems: ["claude": ["five_hour"]]).filter(pages: extended)
        #expect(output[0].ringGroups.map(\.id) == ["brand_new"],
                "a new ring group was hidden: \(output[0].ringGroups.map(\.id))")
    }
}

// MARK: - 6. safety: provider-level and item-level fallbacks

struct WidgetFilterSafetyTests {
    /// A widget must never render empty while data exists.
    @Test func hidingEveryProviderFallsBackToTheUnfilteredList() {
        let output = settings(hiddenProviders: ["claude", "codex", "copilot"]).filter(pages: threeProviders)
        #expect(output == threeProviders,
                "hiding every provider produced \(output.map(\.id)) instead of the unfiltered list")
    }

    /// Anchor #47, item level: if every item PRESENT in a page is hidden, the page keeps all its unfiltered items.
    @Test func hidingEveryPresentItemFallsBackToTheUnfilteredPage() {
        let balanceID = AIUsageWidgetContentSettings.balanceItemID(currency: "USD")
        let output = settings(hiddenItems: ["claude": ["five_hour", "seven_day", balanceID]])
            .filter(pages: threeProviders)
        #expect(output.count == 3, "the page disappeared instead of falling back")
        #expect(output[0].ringGroups.count == 2, "the ring groups did not fall back: \(output[0].ringGroups.map(\.id))")
        #expect(output[0].balance != nil, "the balance did not fall back")
    }

    /// Hidden ids for items that are NOT present must not count toward "everything hidden" - otherwise hiding a group
    /// that later disappears would silently resurrect it.
    @Test func aHiddenAbsentGroupDoesNotTriggerTheFallback() {
        let output = settings(hiddenItems: ["claude": ["five_hour", "not_in_this_page"]])
            .filter(pages: threeProviders)
        #expect(output[0].ringGroups.map(\.id) == ["seven_day"],
                "the fallback fired because of an absent hidden id: \(output[0].ringGroups.map(\.id))")
        #expect(output[0].balance != nil, "the balance was touched")
    }

    @Test func hidingOnlyThePresentBalanceLeavesTheRingsIntact() {
        let balanceID = AIUsageWidgetContentSettings.balanceItemID(currency: "USD")
        let output = settings(hiddenItems: ["claude": [balanceID]]).filter(pages: threeProviders)
        #expect(output[0].balance == nil, "the balance survived")
        #expect(output[0].ringGroups.count == 2, "the rings were replaced by the item-level fallback")
    }
}

// MARK: - 7. Codable

struct WidgetContentSettingsCodableTests {
    @Test func theSettingsModelRoundTrips() throws {
        let original = settings(
            order: ["codex", "claude"], hiddenProviders: ["copilot"],
            hiddenItems: ["claude": ["seven_day", AIUsageWidgetContentSettings.balanceItemID(currency: "USD")]]
        )
        let data = try JSONEncoder().encode(original)
        let decoded = try JSONDecoder().decode(AIUsageWidgetContentSettings.self, from: data)
        #expect(decoded == original, "round trip changed the model")
    }

    /// A corrupt settings blob must not take the widget down: decoding fails to defaults, i.e. everything visible.
    @Test func decodingFailureYieldsDefaults() {
        for garbage in [Data(), Data("not json".utf8), Data("{}".utf8), Data("[1,2,3]".utf8)] {
            guard let decoded = try? JSONDecoder().decode(AIUsageWidgetContentSettings.self, from: garbage) else {
                // Failing to decode is acceptable as long as the caller gets defaults; the store is what must not
                // propagate an empty/garbage model. Asserted via the default-instance behaviour instead.
                let fallback = AIUsageWidgetContentSettings()
                #expect(fallback.filter(pages: threeProviders) == threeProviders)
                continue
            }
            #expect(decoded.filter(pages: threeProviders) == threeProviders,
                    "garbage settings produced a filtered payload: \(decoded)")
        }
    }

    /// TASK-028 round 2 tightened this (Anchor #54): the model now has a custom `init(from:)` using
    /// `decodeIfPresent`, so `{}` decodes through the RAW decoder as well. That matters beyond tidiness: with only
    /// `decode(_:)` defaulting, any blob missing a field would silently reset every setting to defaults instead of
    /// keeping the fields it does carry.
    @Test func anEmptyJSONObjectDecodesThroughTheRawDecoder() throws {
        let raw = try JSONDecoder().decode(AIUsageWidgetContentSettings.self, from: Data("{}".utf8))
        #expect(raw == AIUsageWidgetContentSettings(), "an empty object is not the default model")
        #expect(AIUsageWidgetContentSettings.decode(Data("{}".utf8)) == raw, "the store path disagrees with the raw decoder")
        #expect(raw.filter(pages: threeProviders) == threeProviders)
    }

    /// The reason `decodeIfPresent` matters: a partial blob must keep what it has. A custom `init(from:)` that
    /// required every key would reset the user's saved order on any payload missing a newer field.
    @Test func aPartialBlobKeepsTheFieldsItCarries() throws {
        let partial = Data(#"{"providerOrder":["copilot","codex"]}"#.utf8)
        let decoded = try JSONDecoder().decode(AIUsageWidgetContentSettings.self, from: partial)

        #expect(decoded.providerOrder == ["copilot", "codex"], "the saved order was reset: \(decoded.providerOrder)")
        #expect(decoded.hiddenProviderIDs.isEmpty, "a missing hidden set should default to empty")
        #expect(decoded.hiddenItemIDsByProvider.isEmpty, "a missing item map should default to empty")

        // And the filter honours that order with everything else default.
        #expect(decoded.filter(pages: threeProviders).map(\.id) == ["copilot", "codex", "claude"],
                "the partial blob did not order the payload: \(decoded.filter(pages: threeProviders).map(\.id))")
        // The store path must agree.
        #expect(AIUsageWidgetContentSettings.decode(partial) == decoded)
    }

    /// A blob carrying only one of the hidden collections must not lose the others either.
    @Test func aBlobWithOnlyHiddenProvidersKeepsThem() throws {
        let partial = Data(#"{"hiddenProviderIDs":["codex"]}"#.utf8)
        let decoded = try JSONDecoder().decode(AIUsageWidgetContentSettings.self, from: partial)
        #expect(decoded.hiddenProviderIDs == ["codex"], "the hidden set was reset")
        #expect(decoded.providerOrder.isEmpty, "the order should default to empty, not be invented")
        #expect(decoded.filter(pages: threeProviders).map(\.id) == ["claude", "copilot"],
                "the partial blob did not hide anything")
    }
}

// MARK: - 8. landed helper seams (Developer #49)
//
// These helpers are the pieces the Settings UI calls directly, so a bug in them is a bug even when `filter(pages:)`
// is perfect. The most useful assertion is CONSISTENCY: the helper results and the filtered payload must describe the
// same world, or the UI will show one thing while the widget renders another.

struct WidgetContentSettingsHelperTests {
    private let enabled = ["claude", "codex", "copilot"]

    /// The read-only order and the filtered payload must agree on which providers survive, in which order.
    @Test func visibleProviderIDsAgreesWithTheFilteredPayload() {
        let cases: [AIUsageWidgetContentSettings] = [
            AIUsageWidgetContentSettings(),
            settings(order: ["copilot", "claude"]),
            settings(hiddenProviders: ["codex"]),
            settings(order: ["copilot"], hiddenProviders: ["claude"]),
        ]
        for model in cases {
            let viaHelper = model.visibleProviderIDs(enabledProviderIDs: enabled)
            let viaFilter = model.filter(pages: threeProviders).map(\.id)
            #expect(viaHelper == viaFilter,
                    "helper says \(viaHelper), payload says \(viaFilter) for order=\(model.providerOrder) hidden=\(model.hiddenProviderIDs)")
        }
    }

    /// Hiding everything must not make the helper return an empty list while the payload falls back to the full set -
    /// that mismatch would render an empty Settings list next to a full widget.
    @Test func visibleProviderIDsDoesNotGoEmptyWhenEverythingIsHidden() {
        let ids = settings(hiddenProviders: ["claude", "codex", "copilot"]).visibleProviderIDs(enabledProviderIDs: enabled)
        #expect(!ids.isEmpty, "the helper returned an empty list while the payload falls back to the full set")
        #expect(ids == enabled, "the fallback should restore the enabled order, got \(ids)")
    }

    /// Item-level helper: same "everything hidden falls back" rule, and unknown ids must not count.
    @Test func visibleItemIDsAppliesTheItemFallbackAndIgnoresUnknownIDs() {
        let items = ["five_hour", "seven_day", AIUsageWidgetContentSettings.balanceItemID(currency: "USD")]

        let partial = settings(hiddenItems: ["claude": ["seven_day"]]).visibleItemIDs(providerID: "claude", itemIDs: items)
        #expect(partial == ["five_hour", AIUsageWidgetContentSettings.balanceItemID(currency: "USD")],
                "got \(partial)")

        let unknownAbsent = settings(hiddenItems: ["claude": ["five_hour", "not_present"]])
            .visibleItemIDs(providerID: "claude", itemIDs: items)
        #expect(unknownAbsent.count == 2, "an absent hidden id changed the result: \(unknownAbsent)")

        let everything = settings(hiddenItems: ["claude": Set(items)])
            .visibleItemIDs(providerID: "claude", itemIDs: items)
        #expect(everything == items, "hiding every present item did not fall back: \(everything)")

        // Another provider's hidden ids must not affect this one.
        let crossProvider = settings(hiddenItems: ["codex": Set(items)])
            .visibleItemIDs(providerID: "claude", itemIDs: items)
        #expect(crossProvider == items, "another provider's hidden ids leaked: \(crossProvider)")
    }

    /// The mutating reorder must move the enabled ids and leave a dormant provider's slot intact.
    @Test func reorderMovesEnabledIDsAndKeepsDormantSlots() {
        var model = settings(order: ["codex", "claude", "copilot"])
        model.reorderProviderIDs(["copilot", "codex"], enabledProviderIDs: ["codex", "copilot"])

        let after = model.orderedProviderIDs(enabledProviderIDs: ["codex", "claude", "copilot"])
        // The dormant provider keeps its INDEX, not merely its membership: `claude` was second, stays second, and the
        // enabled ids are re-slotted around it. Appending it at the end would also "keep" it, and would be wrong.
        #expect(after == ["copilot", "claude", "codex"], "reorder produced \(after)")
        #expect(after.firstIndex(of: "claude") == 1,
                "the dormant provider moved to index \(String(describing: after.firstIndex(of: "claude")))")
        #expect(model.providerOrder.contains("claude"), "the dormant provider was dropped from the stored order")
    }

    @Test func reorderIgnoresIDsThatAreNotEnabled() {
        var model = settings(order: ["codex", "claude"])
        model.reorderProviderIDs(["ghost", "codex"], enabledProviderIDs: ["codex", "copilot"])
        let after = model.orderedProviderIDs(enabledProviderIDs: ["codex", "claude", "copilot"])
        #expect(!after.contains("ghost"), "an unknown id entered the order: \(after)")
        #expect(after.contains("codex"), "the enabled id was lost: \(after)")
    }

    /// `decode(_:)` is the store's entry point: nil and garbage must both produce defaults, and a valid blob must
    /// survive intact.
    @Test func decodeHandlesNilGarbageAndValidData() throws {
        #expect(AIUsageWidgetContentSettings.decode(nil) == AIUsageWidgetContentSettings(),
                "nil data did not produce the default model")
        for garbage in [Data(), Data("not json".utf8), Data("[1,2,3]".utf8)] {
            let decoded = AIUsageWidgetContentSettings.decode(garbage)
            #expect(decoded.filter(pages: threeProviders) == threeProviders,
                    "garbage \(String(decoding: garbage, as: UTF8.self).debugDescription) filtered the payload")
        }

        let original = settings(order: ["codex", "claude"], hiddenProviders: ["copilot"], hiddenItems: ["claude": ["seven_day"]])
        let decoded = AIUsageWidgetContentSettings.decode(try JSONEncoder().encode(original))
        #expect(decoded == original, "a valid blob did not survive decode")
    }

    /// Balance ids have a documented shape and a normalized suffix, so they can be compared across cases.
    @Test func balanceItemIDHasTheDocumentedShape() {
        let upper = AIUsageWidgetContentSettings.balanceItemID(currency: "USD")
        #expect(upper.hasPrefix("balance:"), "balance id is \(upper), expected a balance: prefix")
        #expect(upper == AIUsageWidgetContentSettings.balanceItemID(currency: "usd"),
                "the suffix is not case-normalized: \(upper)")
        #expect(upper == AIUsageWidgetContentSettings.balanceItemID(currency: "Usd"))
    }
}

// MARK: - 9. last-visible guards in the Core mutation helpers (Developer #50)
//
// The UI also disables the final toggles, but the helpers are what actually write the model, and they are reachable
// from anywhere. If the guard lived only in the UI, any other caller (a future Settings path, a script, a migration)
// could hide the last provider and produce a widget that renders the fallback while the UI claims everything is off.

struct WidgetContentSettingsGuardTests {
    private let enabled = ["claude", "codex"]

    @Test func hidingTheLastVisibleProviderIsRefused() {
        var model = settings(hiddenProviders: ["codex"])          // claude is the only visible one
        model.setProviderVisibility(false, providerID: "claude", enabledProviderIDs: enabled)
        let visible = model.visibleProviderIDs(enabledProviderIDs: enabled)
        #expect(visible == ["claude"], "the last visible provider was hidden: \(visible)")
    }

    @Test func hidingWhenAnotherProviderIsVisibleIsAllowed() {
        var model = AIUsageWidgetContentSettings()
        model.setProviderVisibility(false, providerID: "claude", enabledProviderIDs: enabled)
        #expect(model.visibleProviderIDs(enabledProviderIDs: enabled) == ["codex"],
                "hiding a provider with a visible peer was refused")
        model.setProviderVisibility(true, providerID: "claude", enabledProviderIDs: enabled)
        #expect(model.visibleProviderIDs(enabledProviderIDs: enabled) == ["claude", "codex"],
                "re-showing did not restore the provider in order")
    }

    @Test func hidingTheLastItemOnAVisibleProviderIsRefused() {
        let items = ["five_hour", "seven_day"]
        var model = settings(hiddenItems: ["claude": ["seven_day"]])   // five_hour is the only visible item
        model.setItemVisibility(false, itemID: "five_hour", providerID: "claude",
                                itemIDs: items, providerVisible: true)
        let visible = model.visibleItemIDs(providerID: "claude", itemIDs: items)
        #expect(visible == ["five_hour"], "the last visible item was hidden: \(visible)")
    }

    @Test func hidingAnItemWhenAnotherIsVisibleIsAllowed() {
        let items = ["five_hour", "seven_day"]
        var model = AIUsageWidgetContentSettings()
        model.setItemVisibility(false, itemID: "seven_day", providerID: "claude",
                                itemIDs: items, providerVisible: true)
        #expect(model.visibleItemIDs(providerID: "claude", itemIDs: items) == ["five_hour"],
                "hiding one of two visible items was refused")
    }

    /// The guard is scoped to VISIBLE providers on purpose: a hidden provider has no items to keep, so the last item
    /// of a hidden provider may be hidden (otherwise the user would have to re-show it first to tidy up).
    @Test func theItemGuardDoesNotApplyToAHiddenProvider() {
        let items = ["five_hour"]
        var model = settings(hiddenProviders: ["claude"])
        model.setItemVisibility(false, itemID: "five_hour", providerID: "claude",
                                itemIDs: items, providerVisible: false)
        #expect(model.hiddenItemIDsByProvider["claude"]?.contains("five_hour") == true,
                "hiding the only item of a hidden provider was refused")
    }

    /// `keepOne: false` is the documented opt-out, used when the caller wants the raw filter (e.g. to compute how many
    /// items are hidden for a badge) rather than the display list.
    @Test func keepOneFalseReturnsTheRawFilteredList() {
        let items = ["five_hour", "seven_day"]
        let model = settings(hiddenItems: ["claude": Set(items)])
        #expect(model.visibleItemIDs(providerID: "claude", itemIDs: items, keepOne: true) == items,
                "keepOne should fall back to the full list")
        #expect(model.visibleItemIDs(providerID: "claude", itemIDs: items, keepOne: false).isEmpty,
                "keepOne: false should return the raw (empty) list")
    }
}
