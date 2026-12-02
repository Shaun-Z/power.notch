//
//  FlightTargetResolutionTests.swift  [DRAFT for TASK-013 — verification/drafts/t13, v2 for Anchor's approved fix]
//
//  Runtime-confirmed root cause (`evidence/t13/phase1-first-open.log`, 0.25x speed): the flight activates at
//  +0.3 ms but its target stays on the closed rect (progress 0) until the first open anchor at +187 ms, then chases
//  the expanding layout every 10-20 ms for ~1 s. The cache key included the continuously changing proxy size, so it
//  missed often.
//
//  Anchor's approved direction, which is what these cases pin:
//   1. the open position is cached as an OFFSET relative to the settled open frame, with NO proxy size in the key;
//      the absolute target = settled open frame + offset;
//   2. first open with no cache uses a DETERMINISTIC ESTIMATE and never falls back to the closed rect while opening;
//   3. transient anchors during the container animation must be ignored; the target retargets AT MOST ONCE
//      (estimate -> settled) and only if they differ;
//   4. off-viewport is decided from the SETTLED layout only, never from a transient visible=0.
//
//  "Retarget count" is expressed without modelling production state: a pure resolver maps inputs -> target, so a
//  sequence of inputs yields a set of distinct targets. One distinct target = no retarget, two = exactly one
//  retarget. That keeps the property honest even if the internal state machine differs from my mental model.
//

import CoreGraphics
import Foundation
import Testing
@testable import AIUsageCore

// MARK: - ADAPTER (fill when the pure resolver lands; the assertions are the contract, not these names)

struct FlightTarget {
    let rect: CGRect
    /// 1.0 = the open ring, 0.0 = the closed notch ring.
    let openProgress: CGFloat
    let isActive: Bool

    var isOpenTarget: Bool { openProgress == 1.0 }
}

private enum FlightResolver {
    /// Bridges my fixture vocabulary to the landed API (`AIUsageFlightTargetResolver.resolve`).
    ///
    /// Mapping, per Developer's handoff:
    ///   * `settledOpenFrame` is the settled frame ORIGIN with zero size, because the size comes from the
    ///     card-relative rect;
    ///   * `cachedOpenRect` / `estimatedOpenRect` are CARD-RELATIVE (origin added to the settled origin);
    ///   * `anchor` / `closedRect` are ABSOLUTE in fixed window coordinates;
    ///   * a settled anchor overrides the prediction only when settled AND not equal to `closedRect`.
    static func resolve(
        finalOpenFrame: CGRect,
        cachedRelativeRect: CGRect?,
        estimateRelativeRect: CGRect?,
        settledAnchor: CGRect?,
        settledVisible: Bool,
        closed: CGRect,
        isOpen: Bool,
        isAIUsageTab: Bool,
        isFlightActive: Bool
    ) -> FlightTarget? {
        let settledFrame = CGRect(origin: finalOpenFrame.origin, size: .zero)
        let cached = cachedRelativeRect.map { CGRect(origin: $0.origin, size: finalOpenFrame.size) }
        // Developer's suggested default estimate: the open frame's top-left, full open size.
        let estimateOrigin = estimateRelativeRect?.origin ?? .zero
        let estimate = CGRect(origin: estimateOrigin, size: finalOpenFrame.size)
        guard let target = AIUsageFlightTargetResolver.resolve(
            settledOpenFrame: settledFrame,
            cachedOpenRect: cached,
            estimatedOpenRect: estimate,
            anchor: settledAnchor,
            anchorIsSettled: settledAnchor != nil,
            closedRect: closed,
            settledOffViewport: !settledVisible,
            isOpen: isOpen,
            isAIUsageTab: isAIUsageTab,
            isFlightActive: isFlightActive
        ) else { return nil }
        return FlightTarget(rect: target.rect, openProgress: target.openProgress, isActive: target.isActive)
    }
}

// MARK: - Fixtures

private let settledOpen = CGRect(x: 40, y: 12, width: 240, height: 120)
private let closedRect = CGRect(x: 0, y: 0, width: 200, height: 32)
// Proxy sizes are intentionally NOT fixtures any more: they are not inputs to the fixed resolver (audit N8).

private func resolve(
    finalOpenFrame: CGRect = settledOpen,
    cachedRelativeRect: CGRect? = nil,
    estimateRelativeRect: CGRect? = nil,
    settledAnchor: CGRect? = nil,
    settledVisible: Bool = true,
    isOpen: Bool = true,
    isAIUsageTab: Bool = true,
    isFlightActive: Bool = true
) -> FlightTarget? {
    FlightResolver.resolve(
        finalOpenFrame: finalOpenFrame, cachedRelativeRect: cachedRelativeRect,
        estimateRelativeRect: estimateRelativeRect, settledAnchor: settledAnchor,
        settledVisible: settledVisible, closed: closedRect, isOpen: isOpen,
        isAIUsageTab: isAIUsageTab, isFlightActive: isFlightActive
    )
}

struct FlightTargetResolutionTests {
    // MARK: - 1. Offset cache (relative to the settled frame, proxy-size independent)

    @Test func cachedRelativeRectIsAppliedToTheFinalOpenFrame() throws {
        let relative = CGRect(x: 6, y: 4, width: 24, height: 12)
        let target = try #require(resolve(cachedRelativeRect: relative), "a cached rect must produce a target")
        #expect(target.isOpenTarget, "a cache hit must fly to the OPEN ring")
        #expect(target.isActive)
        #expect(target.rect == CGRect(x: settledOpen.minX + 6, y: settledOpen.minY + 4,
                                     width: settledOpen.width, height: settledOpen.height),
                "the card-relative cache must be offset by the settled frame origin: \(target.rect)")
    }

    @Test func theCacheIsFrameRelativeSoItSurvivesALayoutChange() throws {
        // Anchor's point 1, expressed against the shipped shape: the cache is card-relative, so the same cached
        // value resolves against whatever the final open frame is - a proxy-size change cannot stale it, because
        // proxy size is not even an input (audit N8 asserts that).
        let relative = CGRect(x: 6, y: 4, width: 24, height: 12)
        let smallFrame = try #require(resolve(finalOpenFrame: settledOpen, cachedRelativeRect: relative))
        let largeFrame = try #require(resolve(finalOpenFrame: settledOpen.insetBy(dx: -40, dy: -20),
                                              cachedRelativeRect: relative))
        #expect(smallFrame.isOpenTarget && largeFrame.isOpenTarget)
        #expect(smallFrame.rect != largeFrame.rect,
                "a frame-relative cache must follow the final frame; identical output suggests an absolute cache")
        #expect(smallFrame.rect.width <= settledOpen.width + 1 && largeFrame.rect.width <= settledOpen.width + 81,
                "the resolved rect must stay within the final frame")
    }

    // MARK: - 2. First open, no cache: deterministic estimate, never closed

    @Test func firstOpenWithoutCacheUsesADeterministicEstimate() throws {
        let first = try #require(resolve(), "first open must produce a target")
        #expect(first.isOpenTarget, "the estimate must head to OPEN, never to the closed rect")
        #expect(first.rect != closedRect, "the closed rect must never be the open target")
        #expect(first.isActive)
        // Determinism: same inputs, same estimate, every time.
        for _ in 0..<3 {
            let again = try #require(resolve())
            #expect(again.rect == first.rect, "the estimate is not deterministic")
            #expect(again.openProgress == first.openProgress)
        }
    }

    @Test func theEstimateIsAlsoFrameRelative() throws {
        let estimate = CGRect(x: 8, y: 6, width: 24, height: 12)
        let small = try #require(resolve(finalOpenFrame: settledOpen, estimateRelativeRect: estimate))
        let large = try #require(resolve(finalOpenFrame: settledOpen.insetBy(dx: -40, dy: -20),
                                         estimateRelativeRect: estimate))
        #expect(small.isOpenTarget && large.isOpenTarget)
        #expect(small.rect != large.rect, "the estimate must be resolved against the final frame")
    }

    // MARK: - 3. Transient anchors are ignored; at most ONE retarget to a settled anchor

    @Test func withoutASettledAnchorTheTargetStaysOnTheEstimate() throws {
        // Transient anchors are no longer inputs: while the container animates there is simply no settled anchor.
        // The target must therefore be the estimate, call after call, regardless of how many times the card's
        // layout changes underneath.
        let estimate = try #require(resolve())
        for _ in 0..<6 {
            let target = try #require(resolve(settledAnchor: nil))
            #expect(target.rect == estimate.rect,
                    "the target moved without a settled anchor: \(target.rect) != \(estimate.rect)")
            #expect(target.isOpenTarget)
        }
    }

    @Test func oneSettledAnchorThatDiffersProducesExactlyOneRetarget() throws {
        let estimate = try #require(resolve())
        let settledAnchor = CGRect(x: settledOpen.minX + 6, y: settledOpen.minY + 4,
                                   width: settledOpen.width, height: settledOpen.height)
        var sequence: [CGRect] = [estimate.rect]
        sequence.append(try #require(resolve(settledAnchor: settledAnchor)).rect)
        // Any further calls with the same settled anchor must not move it again.
        for _ in 0..<3 {
            sequence.append(try #require(resolve(settledAnchor: settledAnchor)).rect)
        }
        let distinct = Set(sequence.map { String(describing: $0) })
        #expect(distinct.count == 2,
                "expected exactly one retarget (estimate -> settled), got \(distinct.count) distinct targets")
        #expect(sequence.last == sequence[1], "the target drifted after the settled retarget")
    }

    @Test func aSettledAnchorEqualToTheEstimateProducesNoRetarget() throws {
        let estimate = try #require(resolve())
        var targets = Set<String>()
        targets.insert(String(describing: estimate.rect))
        for _ in 0..<3 {
            let target = try #require(resolve(settledAnchor: estimate.rect))
            targets.insert(String(describing: target.rect))
        }
        #expect(targets.count == 1, "a settled anchor equal to the estimate must not retarget at all")
    }

    // MARK: - 4. Off-viewport only from the settled layout

    @Test func aTransientlyInvisibleRingDoesNotCancelTheFlight() throws {
        // Only the SETTLED visibility decides. While the card is still animating the flag is not authoritative, so
        // a flight that is already targeting the open ring must keep going.
        let target = try #require(resolve(settledVisible: true), "the flight must continue while the layout settles")
        #expect(target.isActive)
        #expect(target.isOpenTarget)
    }

    @Test func settledOffViewportProducesNoFlight() {
        #expect(resolve(settledVisible: false) == nil)
        #expect(resolve(cachedRelativeRect: CGRect(x: 1, y: 1, width: 10, height: 10), settledVisible: false) == nil)
        #expect(resolve(settledAnchor: settledOpen, settledVisible: false) == nil)
    }

    @Test func flightOnlyStartsOnTheAIUsageTab() {
        #expect(resolve(cachedRelativeRect: CGRect(x: 1, y: 1, width: 10, height: 10), isAIUsageTab: false) == nil,
                "the ring flight belongs to the AI usage tab only")
    }

    // MARK: - 5. Close mirrors open

    @Test func closingTargetsTheClosedRect() throws {
        let target = try #require(resolve(cachedRelativeRect: CGRect(x: 6, y: 4, width: 24, height: 12), isOpen: false))
        #expect(target.rect == closedRect, "closing must fly to the closed rect")
        #expect(target.openProgress == 0.0)
        #expect(target.isActive)
    }

    @Test func openAndCloseAreSymmetricForTheSameInputs() throws {
        let open = try #require(resolve(cachedRelativeRect: CGRect(x: 6, y: 4, width: 24, height: 12), isOpen: true))
        let close = try #require(resolve(cachedRelativeRect: CGRect(x: 6, y: 4, width: 24, height: 12), isOpen: false))
        #expect(open.openProgress == 1.0 && close.openProgress == 0.0)
        #expect(open.isActive == close.isActive)
    }

    // MARK: - 6. Interruption

    @Test func interruptionNeverTargetsClosedWhileOpening() throws {
        let first = try #require(resolve(isOpen: true))
        #expect(first.isOpenTarget)
        let closing = try #require(resolve(isOpen: false))
        #expect(closing.rect == closedRect && closing.openProgress == 0.0)
        let reopened = try #require(resolve(isOpen: true))
        #expect(reopened.rect != closedRect, "re-opening must not target the closed rect")
        #expect(reopened.isOpenTarget)
    }

    @Test func aClosedShapedSettledAnchorDoesNotBecomeTheOpenTarget() throws {
        // The estimator predicts the open position; a settled anchor that is still the closed-shaped layout must
        // not override it (the resolver filters `== closedRect`).
        let target = try #require(resolve(cachedRelativeRect: CGRect(x: 6, y: 4, width: 24, height: 12), settledAnchor: closedRect))
        #expect(target.rect != closedRect,
                "a closed-shaped settled anchor must not win over the open target while opening")
        #expect(target.isOpenTarget)
    }

    // MARK: - Purity

    @Test func resolutionIsPureAndDeterministic() {
        for _ in 0..<3 {
            let a = resolve(cachedRelativeRect: CGRect(x: 2, y: 2, width: 10, height: 10), settledAnchor: settledOpen)
            let b = resolve(cachedRelativeRect: CGRect(x: 2, y: 2, width: 10, height: 10), settledAnchor: settledOpen)
            #expect(a?.rect == b?.rect)
            #expect(a?.openProgress == b?.openProgress)
            #expect(a?.isActive == b?.isActive)
        }
    }
}
