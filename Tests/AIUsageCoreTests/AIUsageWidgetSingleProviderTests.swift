import Foundation
import Testing
@testable import AIUsageCore

// TASK-030 — Split desktop widgets:
// - Paging `AI Usage` widget (`com.powernotch.app.aiUsageWidget`) stays on `StaticConfiguration`
//   with legacy family-scoped Automatic keys.
// - Single-provider `AI Provider` widget (`com.powernotch.app.aiUsageSingleProviderWidget`) uses
//   `AppIntentConfiguration` per placement, resolves a chosen provider (or first visible when
//   unchosen, or explicit `.unavailable` when missing/hidden), and isolates chart state by
//   `family + provider`.

private func makePage(_ id: String, displayName: String? = nil) -> AIUsageWidgetProviderPage {
    AIUsageWidgetProviderPage(
        id: id,
        displayName: displayName ?? id.capitalized,
        shortName: id,
        iconAssetName: "",
        symbolName: "",
        accentRed: 0,
        accentGreen: 0,
        accentBlue: 0,
        innerRed: 0,
        innerGreen: 0,
        innerBlue: 0,
        planName: nil,
        accountLabel: nil,
        sourceLabel: nil,
        statusNote: nil,
        errorMessage: nil,
        updatedAt: nil,
        ringGroups: [],
        balance: nil
    )
}

private let sampleProviders = [
    makePage("claude"),
    makePage("codex"),
    makePage("copilot"),
]

struct WidgetKindsContractTests {
    @Test func widgetKindsIncludeBothPagingAndSingleProvider() {
        #expect(AIUsageWidgetSharedConstants.widgetKind == "com.powernotch.app.aiUsageWidget")
        #expect(AIUsageWidgetSharedConstants.singleProviderWidgetKind == "com.powernotch.app.aiUsageSingleProviderWidget")
        #expect(AIUsageWidgetSharedConstants.allWidgetKinds.count == 2)
        #expect(Set(AIUsageWidgetSharedConstants.allWidgetKinds) == [
            "com.powernotch.app.aiUsageWidget",
            "com.powernotch.app.aiUsageSingleProviderWidget",
        ])
    }
}

struct SingleProviderResolutionTests {
    @Test func unchosenProviderShowsFirstVisibleProvider() throws {
        let selection = AIUsageWidgetSingleProviderSelection.resolve(
            in: sampleProviders,
            configuredProviderID: nil
        )
        guard case let .page(page) = selection else {
            Issue.record("Expected .page for unchosen provider, got \(selection)")
            return
        }
        #expect(page.id == "claude")
    }

    @Test func unchosenProviderRespectsVisibleProviderOrdering() {
        let reordered = [makePage("copilot"), makePage("claude")]
        let selection = AIUsageWidgetSingleProviderSelection.resolve(
            in: reordered,
            configuredProviderID: nil
        )
        guard case let .page(page) = selection else {
            Issue.record("Expected .page for reordered providers, got \(selection)")
            return
        }
        #expect(page.id == "copilot")
    }

    @Test func unchosenProviderWithEmptyPayloadReturnsNoProviders() {
        let selection = AIUsageWidgetSingleProviderSelection.resolve(
            in: [],
            configuredProviderID: nil
        )
        guard case .noProviders = selection else {
            Issue.record("Expected .noProviders for empty payload with nil configuration, got \(selection)")
            return
        }
    }

    @Test func chosenProviderResolvesExactMatchRegardlessOfPosition() {
        for id in ["claude", "codex", "copilot"] {
            let selection = AIUsageWidgetSingleProviderSelection.resolve(
                in: sampleProviders,
                configuredProviderID: id
            )
            guard case let .page(page) = selection else {
                Issue.record("Expected .page(\(id)), got \(selection)")
                continue
            }
            #expect(page.id == id)
        }
    }

    @Test func missingChosenProviderReturnsUnavailableAndNeverFallsBack() {
        let selection = AIUsageWidgetSingleProviderSelection.resolve(
            in: sampleProviders,
            configuredProviderID: "antigravity"
        )
        guard case .unavailable = selection else {
            Issue.record("Expected .unavailable when chosen provider is missing, got \(selection)")
            return
        }
    }

    @Test func chosenProviderMissingWithEmptyPayloadReturnsUnavailableNotNoProviders() {
        let selection = AIUsageWidgetSingleProviderSelection.resolve(
            in: [],
            configuredProviderID: "codex"
        )
        guard case .unavailable = selection else {
            Issue.record("Expected .unavailable when configured provider is missing on empty payload, got \(selection)")
            return
        }
    }

    @Test func emptyStringConfiguredIDNeverFallsBackToFirstProvider() {
        let selection = AIUsageWidgetSingleProviderSelection.resolve(
            in: sampleProviders,
            configuredProviderID: ""
        )
        guard case .unavailable = selection else {
            Issue.record("Expected .unavailable for non-matching empty ID, got \(selection)")
            return
        }
    }

    @Test func hidingConfiguredProviderViaContentSettingsTriggersUnavailable() {
        var settings = AIUsageWidgetContentSettings()
        settings.hiddenProviderIDs = ["codex"]
        let filtered = settings.filter(pages: sampleProviders)

        // Chosen hidden provider must show unavailable, never another visible provider.
        let chosenHidden = AIUsageWidgetSingleProviderSelection.resolve(
            in: filtered,
            configuredProviderID: "codex"
        )
        guard case .unavailable = chosenHidden else {
            Issue.record("Expected .unavailable for hidden provider codex, got \(chosenHidden)")
            return
        }

        // Unchosen placement shows the first remaining visible provider.
        let unchosen = AIUsageWidgetSingleProviderSelection.resolve(
            in: filtered,
            configuredProviderID: nil
        )
        guard case let .page(page) = unchosen else {
            Issue.record("Expected .page for unchosen provider after filtering, got \(unchosen)")
            return
        }
        #expect(page.id == "claude")
    }

    @Test func hidingFirstProviderShiftsUnchosenToNextVisible() {
        var settings = AIUsageWidgetContentSettings()
        settings.hiddenProviderIDs = ["claude"]
        let filtered = settings.filter(pages: sampleProviders)

        let unchosen = AIUsageWidgetSingleProviderSelection.resolve(
            in: filtered,
            configuredProviderID: nil
        )
        guard case let .page(page) = unchosen else {
            Issue.record("Expected .page for unchosen provider when first is hidden, got \(unchosen)")
            return
        }
        #expect(page.id == "codex")
    }
}

struct SingleProviderScopeIsolationTests {
    private let families = ["small", "medium", "large"]
    private let chartStates = ["selectedChartMetric", "selectedChartRange", "selectedChartDevice"]

    private func chartDefaultsKey(scopeKey: String, state: String) -> String {
        "aiUsageWidget.\(scopeKey).\(state)"
    }

    private func pagingDefaultsKey(familyKey: String) -> String {
        "aiUsageWidget.selectedProvider.\(familyKey)"
    }

    @Test func differentProvidersInSameFamilyHaveDistinctScopesAndChartKeys() {
        for family in families {
            let claudeScope = AIUsageWidgetSingleProviderSelection.scopeKey(familyKey: family, providerID: "claude")
            let codexScope = AIUsageWidgetSingleProviderSelection.scopeKey(familyKey: family, providerID: "codex")
            let similarScope = AIUsageWidgetSingleProviderSelection.scopeKey(familyKey: family, providerID: "claude-code")

            #expect(claudeScope != codexScope)
            #expect(claudeScope != similarScope)

            for state in chartStates {
                let k1 = chartDefaultsKey(scopeKey: claudeScope, state: state)
                let k2 = chartDefaultsKey(scopeKey: codexScope, state: state)
                let k3 = chartDefaultsKey(scopeKey: similarScope, state: state)
                #expect(Set([k1, k2, k3]).count == 3)
            }
        }
    }

    @Test func sameProviderAcrossFamiliesHaveDistinctScopesAndChartKeys() {
        let scopes = families.map {
            AIUsageWidgetSingleProviderSelection.scopeKey(familyKey: $0, providerID: "claude")
        }
        #expect(Set(scopes).count == families.count)

        for state in chartStates {
            let keys = scopes.map { chartDefaultsKey(scopeKey: $0, state: state) }
            #expect(Set(keys).count == families.count)
        }
    }

    @Test func singleProviderScopesNeverCollideWithLegacyPagingKeys() {
        for family in families {
            let legacyScope = AIUsageWidgetPageSelection.writeScope(familyKey: family, pinnedProviderID: nil)
            #expect(legacyScope == family)
            #expect(pagingDefaultsKey(familyKey: legacyScope) == "aiUsageWidget.selectedProvider.\(family)")

            for provider in ["claude", "codex", "copilot", ""] {
                let singleScope = AIUsageWidgetSingleProviderSelection.scopeKey(familyKey: family, providerID: provider)
                #expect(singleScope != legacyScope)
                #expect(pagingDefaultsKey(familyKey: singleScope) != pagingDefaultsKey(familyKey: legacyScope))

                for state in chartStates {
                    let singleChartKey = chartDefaultsKey(scopeKey: singleScope, state: state)
                    let legacyChartKey = chartDefaultsKey(scopeKey: legacyScope, state: state)
                    #expect(singleChartKey != legacyChartKey)
                    #expect(legacyChartKey == "aiUsageWidget.\(family).\(state)")
                }
            }
        }
    }

    @Test func pagingWidgetLegacySelectionAndFlipRemainUnchanged() throws {
        for family in families {
            let scope = AIUsageWidgetPageSelection.writeScope(familyKey: family, pinnedProviderID: nil)
            #expect(scope == family)
        }

        let initial = try #require(
            AIUsageWidgetPageSelection.resolvePage(in: sampleProviders, pinnedProviderID: nil, savedProviderID: nil)
        )
        #expect(initial.page.id == "claude")
        #expect(initial.index == 0)
        #expect(initial.total == 3)

        let next = try #require(
            AIUsageWidgetPageSelection.stepPage(in: sampleProviders, pinnedProviderID: nil, savedProviderID: "copilot", by: 1)
        )
        #expect(next.page.id == "claude")
        #expect(next.index == 0)

        let prev = try #require(
            AIUsageWidgetPageSelection.stepPage(in: sampleProviders, pinnedProviderID: nil, savedProviderID: "claude", by: -1)
        )
        #expect(prev.page.id == "copilot")
        #expect(prev.index == 2)
    }
}
