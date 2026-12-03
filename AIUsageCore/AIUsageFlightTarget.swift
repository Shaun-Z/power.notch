import Foundation

/// Endpoints live in a fixed coordinate space. Animated layout probes are never destinations.
enum AIUsageFlightTargetResolver {
    struct Visibility {
        let showOverlay: Bool
        var showNativeRings: Bool { !showOverlay }
    }

    /// Native rings keep their existing container transitions whenever the flight cannot render.
    static func visibility(isFlightActive: Bool, hasRenderableTarget: Bool) -> Visibility {
        Visibility(showOverlay: isFlightActive && hasRenderableTarget)
    }

    struct Target {
        let rect: CGRect
        let openProgress: CGFloat
        let isActive: Bool
    }

    static func resolve(
        settledOpenFrame: CGRect,
        cachedOpenRect: CGRect?,
        estimatedOpenRect: CGRect?,
        anchor: CGRect?,
        anchorIsSettled: Bool,
        closedRect: CGRect,
        settledOffViewport: Bool,
        isOpen: Bool,
        isAIUsageTab: Bool,
        isFlightActive: Bool
    ) -> Target? {
        guard isAIUsageTab, !settledOffViewport else { return nil }
        if !isOpen {
            guard valid(closedRect) else { return nil }
            return Target(rect: closedRect, openProgress: 0, isActive: isFlightActive)
        }
        let settled = anchorIsSettled ? anchor : nil
        let relative = cachedOpenRect ?? estimatedOpenRect
        let predicted = relative.map { relativeRect in
            var rect = relativeRect
            rect.origin.x += settledOpenFrame.origin.x
            rect.origin.y += settledOpenFrame.origin.y
            return rect
        }
        // A preference can still describe the outgoing, closed-shaped layout on insertion.
        let destination = [settled, predicted].compactMap { $0 }.first {
            valid($0) && !sameRect($0, closedRect)
        }
        guard let destination else { return nil }
        return Target(rect: destination, openProgress: 1, isActive: isFlightActive)
    }

    private static func sameRect(_ lhs: CGRect, _ rhs: CGRect) -> Bool {
        lhs.origin.x == rhs.origin.x && lhs.origin.y == rhs.origin.y
            && lhs.size.width == rhs.size.width && lhs.size.height == rhs.size.height
    }

    private static func valid(_ rect: CGRect) -> Bool {
        rect.origin.x.isFinite && rect.origin.y.isFinite && rect.size.width.isFinite && rect.size.height.isFinite
            && rect.size.width > 0 && rect.size.height > 0
    }
}
