//
//  WidgetDeviceSelectionTests.swift
//
//  TASK-009 spec 5/6 — the device switcher's ordering, cycle and privacy labels
//  (`AIUsageWidgetDeviceSelection`). All pure functions; no widget target needed.
//
//  Ordering contract: This Mac first, then peers by case-insensitive display name, tie-broken by device ID.
//  That single order is used by BOTH the cycle control and the `"Device N"` numbering, which is why the
//  numbering is stable even when privacy redaction is enabled.
//

import Foundation
import Testing
@testable import AIUsageCore

struct WidgetDeviceSelectionTests {
    private let stamp = Date(timeIntervalSince1970: 1_800_000_000)

    private func history(_ id: String, _ name: String, local: Bool = false, tokens: Int64 = 1)
        -> AIUsageWidgetDeviceHistory
    {
        AIUsageWidgetDeviceHistory(
            deviceID: id,
            displayName: name,
            platform: local ? "macos" : "linux",
            isLocal: local,
            updatedAt: stamp,
            dailyHistory: [
                AIUsageWidgetDailyPoint(dayKey: "2026-11-30", tokens: tokens, cost: 0.1, requests: 1)
            ],
            hourlyHistory: []
        )
    }

    /// Deliberately unsorted input: peers first, This Mac last.
    private var unsorted: [AIUsageWidgetDeviceHistory] {
        [
            history("peer-z", "Zeta"),
            history("peer-a", "alpha"),
            history("mac-local", "Studio", local: true),
            history("peer-b", "Beta")
        ]
    }

    // MARK: - Ordering

    @Test func labeledHistoriesPutThisMacFirstThenPeersByCaseInsensitiveName() {
        let ordered = AIUsageWidgetDeviceSelection.labeledHistories(unsorted, hideDeviceNames: false)
        #expect(ordered.map(\.deviceID) == ["mac-local", "peer-a", "peer-b", "peer-z"],
                "unexpected order: \(ordered.map(\.displayName))")
        #expect(ordered.first?.isLocal == true)
        #expect(ordered.dropFirst().allSatisfy { !$0.isLocal })
    }

    @Test func equalNamesAreOrderedByDeviceID() {
        let twins = [
            history("peer-2", "Same"),
            history("mac-local", "Studio", local: true),
            history("peer-1", "Same")
        ]
        let ordered = AIUsageWidgetDeviceSelection.labeledHistories(twins, hideDeviceNames: false)
        #expect(ordered.map(\.deviceID) == ["mac-local", "peer-1", "peer-2"])
    }

    @Test func orderingIsIndependentOfInputPermutation() {
        let first = AIUsageWidgetDeviceSelection.labeledHistories(unsorted, hideDeviceNames: false).map(\.deviceID)
        let reversed = AIUsageWidgetDeviceSelection.labeledHistories(Array(unsorted.reversed()), hideDeviceNames: false)
            .map(\.deviceID)
        let rotated = AIUsageWidgetDeviceSelection.labeledHistories(
            Array(unsorted.dropFirst()) + [unsorted[0]], hideDeviceNames: false).map(\.deviceID)
        #expect(first == reversed)
        #expect(first == rotated)
    }

    // MARK: - Privacy labels (spec 6)

    @Test func privacyModeUsesGenericLabelsInTheSameOrder() {
        let ordered = AIUsageWidgetDeviceSelection.labeledHistories(unsorted, hideDeviceNames: true)
        #expect(ordered.map(\.displayName) == ["This Mac", "Device 2", "Device 3", "Device 4"],
                "labels must be \"This Mac\", \"Device 2\", … in cycle order: \(ordered.map(\.displayName))")
        // No real device name may survive redaction.
        let joined = ordered.map(\.displayName).joined(separator: "|")
        for name in ["Studio", "Zeta", "alpha", "Beta"] {
            #expect(!joined.contains(name), "label leaked the device name \(name)")
        }
        // Identity and ordering must be untouched by redaction.
        #expect(ordered.map(\.deviceID) == ["mac-local", "peer-a", "peer-b", "peer-z"])
    }

    @Test func privacyOffShowsRealDeviceNames() {
        let ordered = AIUsageWidgetDeviceSelection.labeledHistories(unsorted, hideDeviceNames: false)
        #expect(ordered.map(\.displayName) == ["Studio", "alpha", "Beta", "Zeta"])
    }

    @Test func numberingIsStableAcrossCallsAndIndependentOfInputOrder() {
        let first = AIUsageWidgetDeviceSelection.labeledHistories(unsorted, hideDeviceNames: true).map(\.displayName)
        let second = AIUsageWidgetDeviceSelection.labeledHistories(unsorted, hideDeviceNames: true).map(\.displayName)
        let shuffled = AIUsageWidgetDeviceSelection.labeledHistories(Array(unsorted.reversed()), hideDeviceNames: true)
            .map(\.displayName)
        #expect(first == second, "numbering must not drift between calls")
        #expect(first == shuffled, "numbering must not depend on input order")
    }

    @Test func duplicatePeerNamesStayDistinguishableAfterRedaction() {
        let twins = [
            history("peer-2", "Same"),
            history("mac-local", "Studio", local: true),
            history("peer-1", "Same")
        ]
        let labels = AIUsageWidgetDeviceSelection.labeledHistories(twins, hideDeviceNames: true).map(\.displayName)
        #expect(labels == ["This Mac", "Device 2", "Device 3"])
        #expect(Set(labels).count == labels.count, "two devices ended up with the same label")
    }

    @Test func emptyHistoryListProducesNoLabels() {
        #expect(AIUsageWidgetDeviceSelection.labeledHistories([], hideDeviceNames: true).isEmpty)
    }

    // MARK: - Selection (spec 5)

    @Test func selectedDeviceReturnsTheStoredDeviceOrFallsBackToAll() {
        let ordered = AIUsageWidgetDeviceSelection.labeledHistories(unsorted, hideDeviceNames: true)
        #expect(AIUsageWidgetDeviceSelection.selectedDevice("peer-b", in: ordered)?.deviceID == "peer-b")
        #expect(AIUsageWidgetDeviceSelection.selectedDevice("mac-local", in: ordered)?.isLocal == true)
        // nil means "All devices".
        #expect(AIUsageWidgetDeviceSelection.selectedDevice(nil, in: ordered) == nil)
        // A device that disappeared (peer removed / sync off) falls back to All instead of crashing.
        #expect(AIUsageWidgetDeviceSelection.selectedDevice("peer-gone", in: ordered) == nil)
        #expect(AIUsageWidgetDeviceSelection.selectedDevice("peer-gone", in: []) == nil)
    }

    @Test func cycleGoesAllThenEveryDeviceThenBackToAll() {
        let ordered = AIUsageWidgetDeviceSelection.labeledHistories(unsorted, hideDeviceNames: true)
        let ids = ordered.map(\.deviceID)

        var visited: [String?] = []
        var current: String? = nil
        for _ in 0...ids.count {
            visited.append(current)
            current = AIUsageWidgetDeviceSelection.nextDeviceID(after: current, in: ordered)
        }
        #expect(visited == [nil] + ids.map { Optional($0) },
                "cycle must be All -> devices in order, got \(visited)")
        #expect(current == nil, "the cycle must wrap back to All")
    }

    @Test func cycleLengthMatchesTheDeviceCount() {
        let ordered = AIUsageWidgetDeviceSelection.labeledHistories(unsorted, hideDeviceNames: true)
        var current: String? = nil
        var steps = 0
        repeat {
            current = AIUsageWidgetDeviceSelection.nextDeviceID(after: current, in: ordered)
            steps += 1
        } while current != nil && steps <= ordered.count + 1
        // The cycle is All + N devices, so returning to All takes N + 1 transitions.
        #expect(steps == ordered.count + 1,
                "expected \(ordered.count + 1) steps around the cycle, got \(steps)")
    }

    @Test func cycleWithNoDevicesStaysOnAll() {
        #expect(AIUsageWidgetDeviceSelection.nextDeviceID(after: nil, in: []) == nil)
        #expect(AIUsageWidgetDeviceSelection.nextDeviceID(after: "peer-a", in: []) == nil)
    }

    @Test func cycleFromAnUnknownIDRestartsAtTheFirstDevice() {
        // Documented cycle behaviour: an unknown "current" entry restarts the cycle at the first device.
        // (The stored SELECTION path is `selectedDevice`, which falls back to All — asserted above.)
        let ordered = AIUsageWidgetDeviceSelection.labeledHistories(unsorted, hideDeviceNames: true)
        #expect(AIUsageWidgetDeviceSelection.nextDeviceID(after: "peer-gone", in: ordered)
                == ordered.first?.deviceID)
    }

    @Test func cycleFollowsTheLabeledOrderNotTheInputOrder() {
        let ordered = AIUsageWidgetDeviceSelection.labeledHistories(unsorted, hideDeviceNames: true)
        let cycle = [
            AIUsageWidgetDeviceSelection.nextDeviceID(after: nil, in: ordered),
            AIUsageWidgetDeviceSelection.nextDeviceID(after: ordered[0].deviceID, in: ordered),
            AIUsageWidgetDeviceSelection.nextDeviceID(after: ordered[1].deviceID, in: ordered)
        ]
        #expect(cycle == [ordered[0].deviceID, ordered[1].deviceID, ordered[2].deviceID])
    }
}
