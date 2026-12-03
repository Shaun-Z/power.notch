//
//  ScanSchedulerTests.swift  [DRAFT for TASK-016 — verification/drafts/t16, wired to the landed API]
//
//  F2: `AIUsageHistoryScanSchedule` — debounced, generation-based coalescing, one in-flight scan, at most one
//  follow-up. All times are monotonic and supplied by the caller, so these tests never sleep.
//
//      init(debounce: TimeInterval = 1.25)
//      mutating func request(at: TimeInterval)
//      var nextDeadline: TimeInterval?
//      mutating func startIfDue(at: TimeInterval) -> UInt64?
//      mutating func finish(generation: UInt64) -> Bool   // true only if nothing newer was requested
//      var runningGeneration: UInt64?
//

import Foundation
import Testing
@testable import AIUsageCore

struct ScanSchedulerTests {
    /// Runs the loop the app runs: at each tick, start a scan if due, then finish it immediately.
    /// Returns the generations that started.
    private func pump(
        _ schedule: inout AIUsageHistoryScanSchedule,
        from start: TimeInterval,
        to end: TimeInterval,
        step: TimeInterval = 0.05
    ) -> [UInt64] {
        var started: [UInt64] = []
        var now = start
        while now <= end {
            if let generation = schedule.startIfDue(at: now) {
                started.append(generation)
                _ = schedule.finish(generation: generation)
            }
            now += step
        }
        return started
    }

    // MARK: - Debounce

    @Test func manyRequestsInsideTheDebounceWindowProduceOneScan() {
        var schedule = AIUsageHistoryScanSchedule(debounce: 1.25)
        for offset in stride(from: 0.0, to: 0.3, by: 0.05) {
            schedule.request(at: offset)
        }
        #expect(schedule.runningGeneration == nil, "requests alone must not start a scan")
        #expect(schedule.startIfDue(at: 1.0) == nil,
                "nothing may start before the debounce window has elapsed")

        let started = pump(&schedule, from: 0, to: 3)
        #expect(started.count == 1, "N requests inside the window must coalesce to 1 scan, got \(started.count)")
        #expect(Set(started).count == 1, "generations must not be reused")
    }

    @Test func aRequestAfterTheWindowStartsAFreshScanWithANewGeneration() {
        var schedule = AIUsageHistoryScanSchedule(debounce: 1.25)
        schedule.request(at: 0)
        let first = pump(&schedule, from: 0, to: 2)
        #expect(first.count == 1)

        schedule.request(at: 2.5)
        let second = pump(&schedule, from: 2.5, to: 5)
        #expect(second.count == 1, "a later change deserves exactly one more scan")
        #expect(second.first != first.first, "each scan gets a fresh generation")
    }

    @Test func repeatedRequestsKeepPushingTheDeadline() {
        var schedule = AIUsageHistoryScanSchedule(debounce: 1.25)
        schedule.request(at: 0)
        let firstDeadline = schedule.nextDeadline
        schedule.request(at: 1.0)
        let secondDeadline = schedule.nextDeadline
        #expect(firstDeadline != nil && secondDeadline != nil)
        #expect(secondDeadline ?? 0 > firstDeadline ?? 0,
                "a request inside the window must extend the deadline (debounce, not throttle)")
    }

    // MARK: - One in-flight scan, at most one follow-up

    @Test func aRequestDuringAScanProducesExactlyOneFollowUp() {
        var schedule = AIUsageHistoryScanSchedule(debounce: 1.25)
        schedule.request(at: 0)
        let generation = schedule.startIfDue(at: 1.3)
        #expect(generation != nil, "the scan should be due after the debounce")
        #expect(schedule.runningGeneration == generation)
        #expect(schedule.runningGeneration != nil, "a second scan must not start while one is in flight")

        // Several changes arrive while the scan is running.
        for offset in stride(from: 0.1, to: 0.6, by: 0.1) {
            schedule.request(at: 1.3 + offset)
            #expect(schedule.runningGeneration == generation, "the in-flight scan keeps its generation")
        }

        guard let generation else { return }
        #expect(schedule.finish(generation: generation) == false,
                "finishing a superseded scan must report false so the caller knows a follow-up is owed")
        #expect(schedule.runningGeneration == nil, "finishing always releases the slot")

        let followUps = pump(&schedule, from: 2.0, to: 6)
        #expect(followUps.count == 1,
                "exactly one follow-up regardless of how many changes arrived mid-scan, got \(followUps.count)")
    }

    @Test func noFollowUpWhenNothingChangedDuringTheScan() {
        var schedule = AIUsageHistoryScanSchedule(debounce: 1.25)
        schedule.request(at: 0)
        let generation = schedule.startIfDue(at: 1.3)
        guard let generation else { Issue.record("scan was not due"); return }
        #expect(schedule.finish(generation: generation) == true,
                "a clean finish must report true (nothing newer is pending)")
        #expect(schedule.runningGeneration == nil)

        let extra = pump(&schedule, from: 1.4, to: 6)
        #expect(extra.isEmpty, "a clean scan must not trigger another one")
    }

    /// Developer's ruling: an old completion must never release a worker it does not own.
    @Test func finishingWithAnUnknownGenerationLeavesTheLiveWorkerAlone() {
        var schedule = AIUsageHistoryScanSchedule(debounce: 1.25)
        schedule.request(at: 0)
        guard let generation = schedule.startIfDue(at: 1.3) else { Issue.record("scan was not due"); return }
        #expect(schedule.finish(generation: generation &+ 999) == false,
                "a mismatched generation must be rejected")
        #expect(schedule.runningGeneration == generation,
                "a foreign completion must NOT clear the slot; the live worker still owns it")
        #expect(schedule.startIfDue(at: 5.0) == nil,
                "and it must not let a second scan start while the live one runs")
        #expect(schedule.nextDeadline == nil, "a live worker has no pending deadline to hand out")
    }

    /// ...while a matching completion that has been superseded does release the slot, so the follow-up can start.
    @Test func finishingASupersededMatchingGenerationReleasesTheSlot() {
        var schedule = AIUsageHistoryScanSchedule(debounce: 1.25)
        schedule.request(at: 0)
        guard let generation = schedule.startIfDue(at: 1.3) else { Issue.record("scan was not due"); return }
        schedule.request(at: 1.4)                       // supersede while running
        #expect(schedule.finish(generation: generation) == false,
                "a superseded finish reports false so the caller knows to run the follow-up")
        #expect(schedule.runningGeneration == nil,
                "a matching (superseded) finish must release the slot — otherwise the follow-up can never start")
        let followUps = pump(&schedule, from: 1.5, to: 6)
        #expect(followUps.count == 1, "the released slot must allow exactly one follow-up, got \(followUps.count)")
    }

    @Test func aCancelledScanCanBeReplacedByExactlyOneNewScan() {
        var schedule = AIUsageHistoryScanSchedule(debounce: 1.25)
        schedule.request(at: 0)
        guard let generation = schedule.startIfDue(at: 1.3) else { Issue.record("scan was not due"); return }
        schedule.request(at: 1.4)                    // dirty during the scan
        _ = schedule.finish(generation: generation)  // superseded
        schedule.request(at: 1.5)                    // the app re-requests after cancelling
        let replacements = pump(&schedule, from: 1.6, to: 6)
        #expect(replacements.count == 1, "one replacement, not a storm: got \(replacements.count)")
    }

    @Test func startIfDueYieldsNothingWhileARunningWorkerIsLive() {
        var schedule = AIUsageHistoryScanSchedule(debounce: 1.25)
        schedule.request(at: 0)
        let first = schedule.startIfDue(at: 1.3)
        #expect(first != nil)
        // While a worker is live there is no deadline to hand out, so a second scan can never start - the single
        // worker slot is the invariant, not generation idempotence.
        #expect(schedule.nextDeadline == nil)
        #expect(schedule.startIfDue(at: 2.0) == nil, "asking again while running must not mint a second scan")
        #expect(schedule.startIfDue(at: 30.0) == nil)
        #expect(schedule.runningGeneration == first)
    }

    @Test func theScheduleIsDeterministicForTheSameRequestSequence() {
        func run() -> [UInt64] {
            var schedule = AIUsageHistoryScanSchedule(debounce: 1.25)
            for offset in stride(from: 0.0, to: 1.0, by: 0.1) { schedule.request(at: offset) }
            return pump(&schedule, from: 0, to: 8)
        }
        #expect(run() == run())
    }
}
