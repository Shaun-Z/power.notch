//
//  NotchShape.swift
//  powerNotch
//
// Created by Kai Azim on 2023-08-24.
// Original source: https://github.com/MrKai77/DynamicNotchKit
// Modified by Alexander on 2025-05-18.

import SwiftUI
import Defaults

extension NotchEdge {
    /// The middle of the surface's flat side, and the middle of the side across from it.
    var flatSide: UnitPoint {
        switch self {
        case .top: return .top
        case .bottom: return .bottom
        case .left: return .leading
        case .right: return .trailing
        }
    }

    var freeSide: UnitPoint { UnitPoint(x: 1 - flatSide.x, y: 1 - flatSide.y) }

    var flatSideAlignment: Alignment {
        switch self {
        case .top: return .top
        case .bottom: return .bottom
        case .left: return .leading
        case .right: return .trailing
        }
    }

    func flatSideInsets(_ length: CGFloat) -> EdgeInsets {
        EdgeInsets(
            top: self == .top ? length : 0, leading: self == .left ? length : 0,
            bottom: self == .bottom ? length : 0, trailing: self == .right ? length : 0
        )
    }

    /// The surface's size measured away from the flat side.
    func depth(of size: CGSize) -> CGFloat { isVertical ? size.width : size.height }

    /// Draws an outline that has its flat side up, so that the flat side ends up on this edge of `rect`.
    func orient(in rect: CGRect, _ outline: (CGRect) -> Path) -> Path {
        guard self != .top else { return outline(rect) }
        let canonical = CGRect(origin: .zero, size: NotchPlacementGeometry.canonicalSize(for: rect.size, edge: self))
        return outline(canonical).applying(NotchPlacementGeometry.edgeTransform(for: self, in: rect))
    }
}

/// The clickable area: the layout's rect plus ears that stand out above and below it.
struct NotchHitArea: Shape {
    var sideEar: CGFloat

    func path(in rect: CGRect) -> Path { Path(rect.insetBy(dx: 0, dy: -sideEar)) }
}

struct NotchShape: Shape {
    private var topCornerRadius: CGFloat
    private var bottomCornerRadius: CGFloat
    private var liquidCurve: Bool
    private var islandMorph: CGFloat
    /// Where the flat side lies. The "top" and "bottom" radii belong to the flat side and the one across.
    private var edge: NotchEdge
    /// How far the flat side goes past the line where the ears end.
    private var tuck: CGFloat

    init(
        topCornerRadius: CGFloat? = nil,
        bottomCornerRadius: CGFloat? = nil,
        liquidCurve: Bool = false,
        islandMorph: CGFloat = 0,
        edge: NotchEdge = .top,
        tuck: CGFloat = 0
    ) {
        self.topCornerRadius = topCornerRadius ?? 6
        self.bottomCornerRadius = bottomCornerRadius ?? 14
        self.liquidCurve = liquidCurve
        self.islandMorph = islandMorph
        self.edge = edge
        self.tuck = tuck
    }

    var animatableData: AnimatablePair<CGFloat, AnimatablePair<CGFloat, CGFloat>> {
        get {
            .init(
                topCornerRadius,
                .init(bottomCornerRadius, islandMorph)
            )
        }
        set {
            topCornerRadius = newValue.first
            bottomCornerRadius = newValue.second.first
            islandMorph = newValue.second.second
        }
    }

    func path(in rect: CGRect) -> Path {
        var path = edge.orient(in: rect) {
            Self.contourPath(
                in: $0,
                topCornerRadius: topCornerRadius,
                bottomCornerRadius: bottomCornerRadius,
                liquidCurve: liquidCurve,
                islandMorph: islandMorph,
                closeTopEdge: true,
                tuck: tuck
            )
        }
        path.closeSubpath()
        return path
    }

    private static func lerp(_ a: CGFloat, _ b: CGFloat, _ t: CGFloat) -> CGFloat {
        a + (b - a) * t
    }

    private static func lerpPoint(_ a: CGPoint, _ b: CGPoint, _ t: CGFloat) -> CGPoint {
        CGPoint(x: lerp(a.x, b.x, t), y: lerp(a.y, b.y, t))
    }

    /// Cubic Bezier handle factor for convex Dynamic Island corners:
    /// Uses the exact circular-arc handle (0.55228475) so the outer Dynamic Island arc
    /// (R_outer = R_inner + d) is a mathematically exact parallel offset curve to inner
    /// Capsule/Circle controls and concentric rounded cards with zero 45° diagonal bulge.
    private static func islandCornerHandle(radius: CGFloat, halfHeight: CGFloat) -> CGFloat {
        0.55228475
    }

    /// Traces the outer silhouette, smoothly morphing between:
    /// - `islandMorph == 0`: hanging notch with concave top meniscus ears & rounded bottom corners
    /// - `islandMorph == 1`: Dynamic Island continuous rounded capsule / superellipse card
    static func contourPath(
        in rect: CGRect,
        topCornerRadius: CGFloat,
        bottomCornerRadius: CGFloat,
        liquidCurve: Bool,
        islandMorph: CGFloat = 0,
        closeTopEdge: Bool = false,
        tuck: CGFloat = 0
    ) -> Path {
        var path = Path()
        let flatSide = rect.minY
        let rect = CGRect(x: rect.minX, y: rect.minY + tuck, width: rect.width, height: rect.height - tuck)
        guard rect.width > 0, rect.height > 0 else { return path }

        let m = min(1, max(0, islandMorph))

        // Hanging-notch clamped radii (m == 0)
        let rTN = max(0, min(topCornerRadius, rect.width / 4, rect.height / 2))
        let rBN = max(0, min(bottomCornerRadius, (rect.width - 2 * rTN) / 2, rect.height - rTN))

        // Dynamic-Island clamped radii (m == 1)
        let rTI = max(0, min(topCornerRadius, rect.width / 2, rect.height / 2))
        let rBI = max(0, min(bottomCornerRadius, rect.width / 2, rect.height - rTI))

        // Concave top meniscus ear handle (hanging notch) vs exact concentric circular-arc handle
        // (0.55228475) for convex bottom corners so both Hanging Notch and Dynamic Island modes
        // form exact parallel offset curves to inner R=14pt cards with zero 45° bulge.
        let topH: CGFloat = liquidCurve ? 0.68 : (2.0 / 3.0)
        let botH: CGFloat = 0.55228475

        let halfH = rect.height / 2
        let kT = islandCornerHandle(radius: rTI, halfHeight: halfH)
        let kB = islandCornerHandle(radius: rBI, halfHeight: halfH)

        // Segment 1: Top-left corner
        let tl0 = lerpPoint(
            CGPoint(x: rect.minX, y: rect.minY),
            CGPoint(x: rect.minX + rTI, y: rect.minY),
            m
        )
        let tlC1 = lerpPoint(
            CGPoint(x: rect.minX + rTN * topH, y: rect.minY),
            CGPoint(x: rect.minX + rTI * (1 - kT), y: rect.minY),
            m
        )
        let tlC2 = lerpPoint(
            CGPoint(x: rect.minX + rTN, y: rect.minY + rTN * (1 - topH)),
            CGPoint(x: rect.minX, y: rect.minY + rTI * (1 - kT)),
            m
        )
        let tl3 = lerpPoint(
            CGPoint(x: rect.minX + rTN, y: rect.minY + rTN),
            CGPoint(x: rect.minX, y: rect.minY + rTI),
            m
        )

        // Segment 3: Bottom-left corner
        let bl0 = lerpPoint(
            CGPoint(x: rect.minX + rTN, y: rect.maxY - rBN),
            CGPoint(x: rect.minX, y: rect.maxY - rBI),
            m
        )
        let blC1 = lerpPoint(
            CGPoint(x: rect.minX + rTN, y: rect.maxY - rBN * (1 - botH)),
            CGPoint(x: rect.minX, y: rect.maxY - rBI * (1 - kB)),
            m
        )
        let blC2 = lerpPoint(
            CGPoint(x: rect.minX + rTN + rBN * (1 - botH), y: rect.maxY),
            CGPoint(x: rect.minX + rBI * (1 - kB), y: rect.maxY),
            m
        )
        let bl3 = lerpPoint(
            CGPoint(x: rect.minX + rTN + rBN, y: rect.maxY),
            CGPoint(x: rect.minX + rBI, y: rect.maxY),
            m
        )

        // Segment 5: Bottom-right corner
        let br0 = lerpPoint(
            CGPoint(x: rect.maxX - rTN - rBN, y: rect.maxY),
            CGPoint(x: rect.maxX - rBI, y: rect.maxY),
            m
        )
        let brC1 = lerpPoint(
            CGPoint(x: rect.maxX - rTN - rBN * (1 - botH), y: rect.maxY),
            CGPoint(x: rect.maxX - rBI * (1 - kB), y: rect.maxY),
            m
        )
        let brC2 = lerpPoint(
            CGPoint(x: rect.maxX - rTN, y: rect.maxY - rBN * (1 - botH)),
            CGPoint(x: rect.maxX, y: rect.maxY - rBI * (1 - kB)),
            m
        )
        let br3 = lerpPoint(
            CGPoint(x: rect.maxX - rTN, y: rect.maxY - rBN),
            CGPoint(x: rect.maxX, y: rect.maxY - rBI),
            m
        )

        // Segment 7: Top-right corner
        let tr0 = lerpPoint(
            CGPoint(x: rect.maxX - rTN, y: rect.minY + rTN),
            CGPoint(x: rect.maxX, y: rect.minY + rTI),
            m
        )
        let trC1 = lerpPoint(
            CGPoint(x: rect.maxX - rTN, y: rect.minY + rTN * (1 - topH)),
            CGPoint(x: rect.maxX, y: rect.minY + rTI * (1 - kT)),
            m
        )
        let trC2 = lerpPoint(
            CGPoint(x: rect.maxX - rTN * topH, y: rect.minY),
            CGPoint(x: rect.maxX - rTI * (1 - kT), y: rect.minY),
            m
        )
        let tr3 = lerpPoint(
            CGPoint(x: rect.maxX, y: rect.minY),
            CGPoint(x: rect.maxX - rTI, y: rect.minY),
            m
        )

        path.move(to: tl0)
        path.addCurve(to: tl3, control1: tlC1, control2: tlC2)
        path.addLine(to: bl0)
        path.addCurve(to: bl3, control1: blC1, control2: blC2)
        path.addLine(to: br0)
        path.addCurve(to: br3, control1: brC1, control2: brC2)
        path.addLine(to: tr0)
        path.addCurve(to: tr3, control1: trC1, control2: trC2)

        if closeTopEdge {
            if tuck > 0 {
                path.addLine(to: CGPoint(x: tr0.x, y: flatSide))
                path.addLine(to: CGPoint(x: tl3.x, y: flatSide))
            }
            path.addLine(to: tl0)
        }

        return path
    }
}

/// Path tracing the hanging/island outer silhouette. Omits the flat top bezel edge by default
/// (for physical-notch and hanging-notch modes), or closes the full 360° perimeter when
/// `includeTopEdge` is true (floating Dynamic Island on non-notched displays).
struct NotchRimShape: Shape {
    enum Part { case all, flatSide, otherSides }

    private var topCornerRadius: CGFloat
    private var bottomCornerRadius: CGFloat
    private var liquidCurve: Bool
    private var islandMorph: CGFloat
    private var canvasBleed: CGFloat
    /// Positive values expand the stroke contour outward (outside the black/glass bezel so
    /// the physical hardware notch never occludes the specular edge); negative values inset inward.
    private var edgeOffset: CGFloat
    private var includeTopEdge: Bool
    /// What to draw of an outline that includes the top edge.
    private var part: Part
    private var edge: NotchEdge
    /// As in `NotchShape`.
    private var tuck: CGFloat

    init(
        topCornerRadius: CGFloat,
        bottomCornerRadius: CGFloat,
        liquidCurve: Bool = true,
        islandMorph: CGFloat = 0,
        canvasBleed: CGFloat = 0,
        edgeOffset: CGFloat = 0,
        includeTopEdge: Bool = false,
        part: Part = .all,
        edge: NotchEdge = .top,
        tuck: CGFloat = 0
    ) {
        self.topCornerRadius = topCornerRadius
        self.bottomCornerRadius = bottomCornerRadius
        self.liquidCurve = liquidCurve
        self.islandMorph = islandMorph
        self.canvasBleed = canvasBleed
        self.edgeOffset = edgeOffset
        self.includeTopEdge = includeTopEdge
        self.part = part
        self.edge = edge
        self.tuck = tuck
    }

    var animatableData: AnimatablePair<AnimatablePair<CGFloat, CGFloat>, AnimatablePair<CGFloat, CGFloat>> {
        get { .init(.init(topCornerRadius, bottomCornerRadius), .init(islandMorph, edgeOffset)) }
        set {
            topCornerRadius = newValue.first.first
            bottomCornerRadius = newValue.first.second
            islandMorph = newValue.second.first
            edgeOffset = newValue.second.second
        }
    }

    func path(in rect: CGRect) -> Path {
        edge.orient(in: rect, outline)
    }

    private func outline(in rect: CGRect) -> Path {
        let m = min(1, max(0, islandMorph))
        // On an unpadded interior canvas (canvasBleed == 0), gently bias Dynamic Island strokes
        // inward by 0.20pt so the clipped hairline sits flush on the exact 0.00pt outer glass edge
        // with zero visible gap or double rim; on an expanded exterior canvas, apply `edgeOffset`
        // directly from the outer bezel boundary.
        let effectiveOffset = canvasBleed > 0 ? edgeOffset : (edgeOffset - 0.20 * m)
        let horizontalInset = canvasBleed - effectiveOffset
        let topInset = includeTopEdge ? (canvasBleed - effectiveOffset) : 0
        let bottomInset = canvasBleed - effectiveOffset
        let drawRect = CGRect(
            x: rect.minX + horizontalInset,
            y: rect.minY + topInset,
            width: max(0, rect.width - 2 * horizontalInset),
            height: max(0, rect.height - topInset - bottomInset)
        )
        // Exact concentric parallel offset:
        // - Bottom arcs keep identical center point with radius = bottomCornerRadius + effectiveOffset.
        // - Top corners keep topCornerRadius for outward expansion (preserving both hanging ear wall
        //   alignment and Dynamic Island flush-top fit) and shrink by effectiveOffset when inset.
        let adjustedTopRadius = max(0, topCornerRadius + (effectiveOffset < 0 ? effectiveOffset : 0))
        let adjustedBottomRadius = max(0, bottomCornerRadius + effectiveOffset)
        var path = NotchShape.contourPath(
            in: drawRect,
            topCornerRadius: adjustedTopRadius,
            bottomCornerRadius: adjustedBottomRadius,
            liquidCurve: liquidCurve,
            islandMorph: m,
            closeTopEdge: includeTopEdge && part == .all,
            tuck: tuck
        )
        switch part {
        case .all:
            if includeTopEdge { path.closeSubpath() }
        case .otherSides: break
        case .flatSide:
            guard let end = path.currentPoint else { break }
            path = Path()
            path.move(to: end)
            path.addLine(to: CGPoint(x: drawRect.minX + drawRect.maxX - end.x, y: end.y))
        }
        return path
    }
}

/// Even-odd exterior clip shape covering the expanded halo/rim canvas OUTSIDE `NotchShape`,
/// ensuring outward glass highlights & music aura passes sit purely outside the bezel with
/// zero inward spill into the glass interior or behind the physical hardware notch.
struct NotchExteriorClipShape: Shape {
    private var topCornerRadius: CGFloat
    private var bottomCornerRadius: CGFloat
    private var liquidCurve: Bool
    private var islandMorph: CGFloat
    private var canvasBleed: CGFloat
    private var holeInset: CGFloat

    init(
        topCornerRadius: CGFloat,
        bottomCornerRadius: CGFloat,
        liquidCurve: Bool = true,
        islandMorph: CGFloat = 0,
        canvasBleed: CGFloat = 0,
        holeInset: CGFloat = 0.15
    ) {
        self.topCornerRadius = topCornerRadius
        self.bottomCornerRadius = bottomCornerRadius
        self.liquidCurve = liquidCurve
        self.islandMorph = islandMorph
        self.canvasBleed = canvasBleed
        self.holeInset = holeInset
    }

    var animatableData: AnimatablePair<CGFloat, AnimatablePair<CGFloat, CGFloat>> {
        get { .init(topCornerRadius, .init(bottomCornerRadius, islandMorph)) }
        set {
            topCornerRadius = newValue.first
            bottomCornerRadius = newValue.second.first
            islandMorph = newValue.second.second
        }
    }

    func path(in rect: CGRect) -> Path {
        var path = Path()
        guard rect.width > 0, rect.height > 0 else { return path }

        path.addRect(rect)

        let m = min(1, max(0, islandMorph))
        let notchRect = CGRect(
            x: rect.minX + canvasBleed + holeInset,
            y: rect.minY,
            width: max(0, rect.width - 2 * (canvasBleed + holeInset)),
            height: max(0, rect.height - (canvasBleed + holeInset))
        )
        var hole = NotchShape.contourPath(
            in: notchRect,
            topCornerRadius: max(0, topCornerRadius - holeInset),
            bottomCornerRadius: max(0, bottomCornerRadius - holeInset),
            liquidCurve: liquidCurve,
            islandMorph: m,
            closeTopEdge: true
        )
        hole.closeSubpath()
        path.addPath(hole)
        return path
    }
}

/// Measures the closed content, but gets every intermediate size from the surface's single driver.
private struct NotchSurfaceLayout: Layout {
    var progress: CGFloat
    let isOpen: Bool
    let openSize: CGSize
    let fallbackClosedSize: CGSize
    let closedWidthOverride: CGFloat?
    /// The point of the surface that stays in place while it changes size.
    let contentAnchor: UnitPoint
    /// Room above and below the content for the ears on the left and right edges.
    var sideEar: CGFloat = 0

    struct Cache {
        var closedSize: CGSize
    }

    func makeCache(subviews: Subviews) -> Cache {
        Cache(closedSize: fallbackClosedSize)
    }

    func updateCache(_ cache: inout Cache, subviews: Subviews) {
        // Retain the last closed measurement when the expanded content replaces it.
    }

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout Cache) -> CGSize {
        if !isOpen, let content = subviews.first {
            let measured = content.sizeThatFits(.unspecified)
            if measured.width.isFinite, measured.height.isFinite {
                cache.closedSize = measured
            }
        }
        let closedWidth = closedWidthOverride ?? cache.closedSize.width
        let p = min(1, max(0, progress))
        return CGSize(
            width: max(0, closedWidth + (openSize.width - closedWidth) * p),
            height: max(0, cache.closedSize.height + (openSize.height - cache.closedSize.height) * p) + 2 * sideEar
        )
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout Cache) {
        let bounds = bounds.insetBy(dx: 0, dy: sideEar)
        for content in subviews {
            content.place(
                at: CGPoint(
                    x: bounds.minX + bounds.width * contentAnchor.x,
                    y: bounds.minY + bounds.height * contentAnchor.y
                ),
                anchor: contentAnchor,
                proposal: ProposedViewSize(bounds.size)
            )
        }
    }
}

/// One animation vector owns layout, content clipping, glass, ink, and the exterior rim.
struct NotchCardSurface: AnimatableModifier {
    var openProgress: CGFloat
    var topCornerRadius: CGFloat
    var bottomCornerRadius: CGFloat
    var islandMorph: CGFloat
    var closedWidth: CGFloat
    var openWidth: CGFloat
    let useAnimatedClosedWidth: Bool
    let isOpen: Bool
    var contentAnchor: UnitPoint = .top
    let openHeight: CGFloat
    let fallbackClosedSize: CGSize
    let useLiquidGlass: Bool
    let physicalNotchSize: CGSize?
    let isVisible: Bool
    let showBaseGlassRim: Bool
    let showFluidMusicRim: Bool
    let themeColor: NSColor
    var showsMoveOutline = false
    var edge: NotchEdge = .top
    /// How far the flat side covers the Dock, which keeps the clicks there.
    var dockOverlap: CGFloat = 0
    /// 1 on the Dock, where the glass gives up its own color towards the Dock's glass.
    var dockFade: CGFloat = 0
    /// Where that begins, measured from the flat side.
    var dockFadeStart: CGFloat = 0
    /// How much of the band the glass may paint around the outline has to be left out.
    var glassOverhang = EdgeInsets()

    /// The ears of a left or right outline stand out above and below the content, growing as it morphs.
    private var sideEar: CGFloat { edge.isVertical ? topCornerRadius * (1 - islandMorph) : 0 }

    var animatableData: AnimatablePair<
        AnimatablePair<CGFloat, AnimatablePair<CGFloat, CGFloat>>,
        AnimatablePair<
            AnimatablePair<CGFloat, AnimatablePair<CGFloat, CGFloat>>,
            AnimatablePair<CGFloat, EdgeInsets.AnimatableData>
        >
    > {
        get {
            .init(
                .init(openProgress, .init(closedWidth, openWidth)),
                .init(
                    .init(topCornerRadius, .init(bottomCornerRadius, islandMorph)),
                    .init(dockFade, glassOverhang.animatableData)
                )
            )
        }
        set {
            openProgress = min(1, max(0, newValue.first.first))
            closedWidth = max(0, newValue.first.second.first)
            openWidth = max(0, newValue.first.second.second)
            topCornerRadius = max(0, newValue.second.first.first)
            bottomCornerRadius = max(0, newValue.second.first.second.first)
            islandMorph = min(1, max(0, newValue.second.first.second.second))
            dockFade = min(1, max(0, newValue.second.second.first))
            glassOverhang.animatableData = newValue.second.second.second
        }
    }

    func body(content: Content) -> some View {
        let dockTuck = NotchDisplayArea.dockTuck * dockFade
        let contour = NotchShape(
            topCornerRadius: topCornerRadius,
            bottomCornerRadius: bottomCornerRadius,
            liquidCurve: useLiquidGlass,
            islandMorph: islandMorph,
            edge: edge,
            tuck: dockTuck
        )

        // These decorations consume already-interpolated geometry. The original content keeps
        // its own transitions/matched geometry; none of the surface layers starts another animation.
        content.transaction { $0.animation = nil } body: { inner in
            NotchSurfaceLayout(
                progress: openProgress,
                isOpen: isOpen,
                openSize: CGSize(width: openWidth, height: openHeight),
                fallbackClosedSize: fallbackClosedSize,
                closedWidthOverride: useAnimatedClosedWidth ? closedWidth : nil,
                contentAnchor: contentAnchor,
                sideEar: sideEar
            ) {
                inner
            }
            .clipShape(contour)
            .background {
                if useLiquidGlass && isVisible {
                    // The window server only routes clicks to painted pixels, and the glass does not
                    // count: without this fill, clicks between the content land in the app below.
                    if dockOverlap > 0 {
                        contour.fill(.black.opacity(0.01))
                            .mask { Rectangle().padding(edge.flatSideInsets(dockOverlap)) }
                    } else {
                        contour.fill(.black.opacity(0.01))
                    }
                }
                NotchGlassBackground(
                    isOpen: isOpen,
                    useLiquidGlass: useLiquidGlass,
                    openProgress: openProgress,
                    topCornerRadius: topCornerRadius,
                    bottomCornerRadius: bottomCornerRadius,
                    islandMorph: islandMorph,
                    physicalNotchSize: physicalNotchSize,
                    isVisible: isVisible,
                    showRim: false,
                    edge: edge,
                    dockFade: dockFade,
                    dockFadeStart: dockFadeStart,
                    overhang: glassOverhang
                )
            }
            .overlay {
                if showBaseGlassRim || showFluidMusicRim {
                    NotchLiquidGlassRim(
                        isOpen: isOpen,
                        topCornerRadius: topCornerRadius,
                        bottomCornerRadius: bottomCornerRadius,
                        liquidCurve: useLiquidGlass,
                        islandMorph: islandMorph,
                        showBaseGlassRim: showBaseGlassRim,
                        showFluidMusicRim: showFluidMusicRim,
                        outwardMusicGlow: (physicalNotchSize?.height ?? 0) > 0,
                        themeColor: themeColor,
                        edge: edge,
                        dockFade: dockFade
                    )
                }
                if showsMoveOutline && isVisible {
                    // Twice the visible width: the outer half is clipped away.
                    contour.stroke(Color.effectiveAccent, lineWidth: 4).clipShape(contour)
                }
            }
            // The ears stand out of the layout, so that they do not push the content away.
            .padding(.vertical, -sideEar)
        }
    }
}

/// Shared geometry keeps the visible ink and the software-cursor mask aligned.
struct HardwareNotchInkGeometry {
    let physicalNotchSize: CGSize
    let surfaceSize: CGSize

    var notchSize: CGSize {
        CGSize(
            width: max(0, min(physicalNotchSize.width, surfaceSize.width)),
            height: max(0, min(physicalNotchSize.height, surfaceSize.height))
        )
    }

    var extentSize: CGSize {
        CGSize(
            width: max(0, surfaceSize.width),
            height: min(surfaceSize.height, physicalNotchSize.height * 3)
        )
    }
}

/// A dense contact edge spreads into a broad ink bloom around the hardware notch.
/// The full surface width lets the bloom reach both wings in the extended state.
struct HardwareNotchInkTransition: View, Animatable {
    let physicalNotchSize: CGSize
    let surfaceSize: CGSize
    var topCornerRadius: CGFloat = 0
    var bottomCornerRadius: CGFloat = 0
    var islandMorph: CGFloat = 0

    // Only the enclosing silhouette animates. The ink's dimensions and density stay fixed.
    var animatableData: AnimatablePair<CGFloat, AnimatablePair<CGFloat, CGFloat>> {
        get { .init(topCornerRadius, .init(bottomCornerRadius, islandMorph)) }
        set {
            topCornerRadius = max(0, newValue.first)
            bottomCornerRadius = max(0, newValue.second.first)
            islandMorph = min(1, max(0, newValue.second.second))
        }
    }

    var body: some View {
        let width = max(0, physicalNotchSize.width)
        let height = max(0, physicalNotchSize.height)

        ZStack(alignment: .top) {
            // A compact diffuse halo surrounds a denser, horizontal pill of ink.
            Capsule()
                .fill(.black.opacity(0.28))
                .frame(width: width + height * 3.2, height: height * 2.5)
                .blur(radius: height * 0.32)
                .offset(y: -height * 0.85)

            Capsule()
                .fill(.black)
                .frame(width: width + height * 2.4, height: height * 2)
                .blur(radius: height * 0.16)
                .offset(y: -height * 0.65)
        }
        .frame(width: surfaceSize.width, height: surfaceSize.height, alignment: .top)
        .clipShape(NotchShape(
            topCornerRadius: topCornerRadius,
            bottomCornerRadius: bottomCornerRadius,
            liquidCurve: true,
            islandMorph: islandMorph
        ))
        .transaction { $0.animation = nil }
        .allowsHitTesting(false)
    }
}

/// The last points of the ears on the Dock are too thin for glass: only its dark edge would be left on the
/// Dock's line. The light ends with the glass.
private struct NotchEarTipFade: View {
    let edge: NotchEdge
    /// 1 for the complete fade.
    let amount: CGFloat
    /// How far the view reaches past the outline.
    var bleed: CGFloat = 0

    var body: some View {
        GeometryReader { geometry in
            let length = max(1, edge.isVertical ? geometry.size.height : geometry.size.width)
            let start = min(0.5, bleed / length), end = min(0.5, (bleed + 3) / length)
            LinearGradient(
                stops: [
                    .init(color: .white.opacity(1 - amount), location: start), .init(color: .white, location: end),
                    .init(color: .white, location: 1 - end), .init(color: .white.opacity(1 - amount), location: 1 - start),
                ],
                startPoint: edge.isVertical ? .top : .leading, endPoint: edge.isVertical ? .bottom : .trailing
            )
        }
    }
}

private struct InsetRectangle: Shape {
    let insets: EdgeInsets

    func path(in rect: CGRect) -> Path {
        Path(CGRect(
            x: rect.minX + insets.leading, y: rect.minY + insets.top,
            width: max(0, rect.width - insets.leading - insets.trailing),
            height: max(0, rect.height - insets.top - insets.bottom)
        ))
    }
}

/// Native dark transparent Liquid Glass for the notch / Dynamic Island silhouette.
/// A localized ink bloom blends the physical notch into the glass. Side and bottom
/// refraction remain visible when top reflections are hidden.
struct NotchGlassBackground: View {
    @Default(.liquidGlassOpacity) private var liquidGlassOpacity
    @Default(.developerClearLiquidGlass) private var clearLiquidGlass
    @Default(.liquidGlassAppearanceMode) private var glassAppearanceMode
    @Default(.customGlassColorData) private var customGlassColorData

    private var glassTint: Color {
        if glassAppearanceMode == .custom {
            return Color(nsColor: LiquidGlassAppearance.customColor(from: customGlassColorData))
                .opacity(LiquidGlassAppearance.tintOpacity)
        }
        return clearLiquidGlass ? .clear : .black.opacity(LiquidGlassAppearance.tintOpacity)
    }

    let isOpen: Bool
    let useLiquidGlass: Bool
    var openProgress: CGFloat? = nil
    let topCornerRadius: CGFloat
    let bottomCornerRadius: CGFloat
    var islandMorph: CGFloat = 0
    var physicalNotchSize: CGSize? = nil
    var isVisible: Bool = true
    var showFluidMusicRim: Bool = false
    var themeColor: NSColor = .white
    var showRim: Bool = true
    var edge: NotchEdge = .top
    /// As in `NotchCardSurface`.
    var dockFade: CGFloat = 0
    var dockFadeStart: CGFloat = 0
    var overhang = EdgeInsets()

    /// How far the glass may paint around the outline.
    static let bleed: CGFloat = 16

    @State private var isSystemLight = LiquidGlassAppearance.isSystemLightMode

    /// The Dock's glass follows the system, but the notch's window is always dark. Glass that the user
    /// made light or dark against the system stays that way.
    private var matchesLightDock: Bool {
        // The light Dock measured darker on macOS 26 than on 27, and this glass was not compared with it there.
        guard #available(macOS 27.0, *) else { return false }
        return dockFade > 0 && isSystemLight && (clearLiquidGlass || glassAppearanceMode == .custom)
    }

    /// Continuous suppression factor (`0` = full 360° Dynamic Island glass edge, `1` = top bezel
    /// specular line suppressed against screen top edge / physical hardware notch).
    private var topSuppression: CGFloat {
        if (physicalNotchSize?.height ?? 0) > 0 {
            return 1
        }
        if clearLiquidGlass {
            return 0
        }
        // Next to the Dock's glass, a dark band on the flat side would show as a line.
        return (1 - min(1, max(0, islandMorph))) * (1 - dockFade)
    }

    private var activeNotchShape: NotchShape {
        NotchShape(
            topCornerRadius: topCornerRadius,
            bottomCornerRadius: bottomCornerRadius,
            liquidCurve: useLiquidGlass,
            islandMorph: islandMorph,
            edge: edge,
            tuck: NotchDisplayArea.dockTuck * dockFade
        )
    }

    /// Without any color the glass is a little brighter than the Dock's. This part also covers the overlap,
    /// where nothing may be painted: the glass itself does not take clicks.
    private var dockTint: Double {
        guard #available(macOS 27.0, *), !matchesLightDock else { return 0 }
        return 0.1
    }

    /// The color that is painted over it, so that both together are as dark as the glass away from the Dock.
    private var paintedTint: Color {
        guard glassAppearanceMode != .custom else { return glassTint }
        return .black.opacity(1 - (1 - LiquidGlassAppearance.tintOpacity) / (1 - dockTint))
    }

    var body: some View {
        let suppression = topSuppression
        ZStack(alignment: .top) {
            if useLiquidGlass {
                nativeGlassBackdrop
                    .mask {
                        // Keep native side/bottom refraction, and smoothly suppress the top 2pt
                        // specular band only while flush against the top bezel (`suppression -> 1`).
                        // On another edge the band follows the flat side.
                        GeometryReader { geometry in
                            let pad = Self.bleed
                            let depth = max(1, edge.depth(of: geometry.size) + pad * 2)
                            let cutStop = min(1, (pad + 2) / depth)
                            let edgeStop = max(0, cutStop - 0.5 / depth)
                            Rectangle()
                                .fill(
                                    LinearGradient(
                                        stops: suppression <= 0.001
                                            ? [
                                                .init(color: .white, location: 0.0),
                                                .init(color: .white, location: 1.0)
                                            ]
                                            : [
                                                .init(color: .white.opacity(1 - suppression), location: 0.0),
                                                .init(color: .white.opacity(1 - suppression), location: edgeStop),
                                                .init(color: .white, location: cutStop),
                                                .init(color: .white, location: 1.0)
                                            ],
                                        startPoint: edge.flatSide,
                                        endPoint: edge.freeSide
                                    )
                                )
                                // Over a deep surface the gradient is too coarse for this edge, and what is
                                // behind the glass would show as a line. The top edge keeps its look.
                                .overlay {
                                    Color.white.padding(edge.flatSideInsets(pad + 2)).opacity(edge == .top ? 0 : 1)
                                }
                                .frame(
                                    width: max(1, geometry.size.width + pad * 2),
                                    height: max(1, geometry.size.height + pad * 2)
                                )
                                .clipShape(InsetRectangle(insets: overhang))
                                .mask {
                                    if dockFade > 0 {
                                        NotchEarTipFade(edge: edge, amount: dockFade, bleed: Self.bleed)
                                    } else {
                                        Color.white
                                    }
                                }
                                .offset(x: -pad, y: -pad)
                        }
                    }
                    .overlay(alignment: .top) {
                        if suppression > 0.001 && isVisible {
                            Color.black
                                .opacity(suppression)
                                .frame(width: edge.isVertical ? 2 : nil, height: edge.isVertical ? nil : 2)
                                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: edge.flatSideAlignment)
                                .clipShape(activeNotchShape)
                        }
                    }

                if let physicalNotch = physicalNotchSize, physicalNotch.height > 0 {
                    // The surface itself morphs between the card and closed notch silhouettes.
                    // Its closed color stays solid black beneath the static ink.
                    activeNotchShape
                        .fill(.black)
                        .opacity(1 - (openProgress ?? (isOpen ? 1 : 0)))

                    GeometryReader { geometry in
                        HardwareNotchInkTransition(
                            physicalNotchSize: physicalNotch,
                            surfaceSize: geometry.size,
                            topCornerRadius: topCornerRadius,
                            bottomCornerRadius: bottomCornerRadius,
                            islandMorph: islandMorph
                        )
                    }
                        .opacity(isVisible ? 1.0 : 0.0)
                        .allowsHitTesting(false)
                }
            } else {
                // Classic solid black mode when Liquid Glass is disabled
                Color.black
                    .clipShape(activeNotchShape)
            }
        }
        .overlay {
            if showRim && (useLiquidGlass || showFluidMusicRim) {
                NotchLiquidGlassRim(
                    isOpen: isOpen,
                    topCornerRadius: topCornerRadius,
                    bottomCornerRadius: bottomCornerRadius,
                    liquidCurve: useLiquidGlass,
                    islandMorph: islandMorph,
                    showBaseGlassRim: useLiquidGlass && isVisible && !showFluidMusicRim,
                    showFluidMusicRim: showFluidMusicRim && isVisible,
                    outwardMusicGlow: (physicalNotchSize?.height ?? 0) > 0,
                    themeColor: themeColor,
                    edge: edge
                )
            }
        }
    }

    /// The glass color, gone where the Dock begins. What covers the Dock has to stay unpainted, because the
    /// window server would send the clicks there to the notch.
    private var fadingTint: some View {
        GeometryReader { geometry in
            LinearGradient(
                stops: DockSeam.stops(
                    depth: edge.depth(of: geometry.size), line: NotchDisplayArea.dockOverlap,
                    start: dockFadeStart, amount: dockFade
                ).map { .init(color: paintedTint.opacity($0.remaining), location: $0.location) },
                startPoint: edge.flatSide, endPoint: edge.freeSide
            )
        }
    }

    @ViewBuilder
    private var nativeGlassBackdrop: some View {
        if #available(macOS 26.0, *) {
            // Always drive macOS 26 Liquid Glass directly from `activeNotchShape` so the glass
            // body, content clip, and specular rim stay locked as one unified surface across
            // open/close and Hanging Notch <-> Dynamic Island morphing on all displays.
            let hasTint = glassAppearanceMode == .custom || !clearLiquidGlass
            Color.clear
                .glassEffect(
                    hasTint ? .clear.tint(dockFade == 0 ? glassTint : .black.opacity(dockTint)) : .clear,
                    in: activeNotchShape
                )
                .transformEnvironment(\.colorScheme) { if matchesLightDock { $0 = .light } }
                .overlay {
                    // The glass can only be tinted evenly.
                    if hasTint && dockFade > 0 { fadingTint.clipShape(activeNotchShape) }
                }
                .onReceive(NSApplication.shared.publisher(for: \.effectiveAppearance)) { _ in
                    isSystemLight = LiquidGlassAppearance.isSystemLightMode
                }
                .opacity(isVisible ? 1 : 0)
                .allowsHitTesting(false)
        } else {
            VisualEffectView(material: .hudWindow, blendingMode: .behindWindow)
                .overlay {
                    glassTint
                }
                .clipShape(activeNotchShape)
                .opacity(isVisible ? min(1, max(0, liquidGlassOpacity)) : 0)
        }
    }


}

/// Liquid Glass edge highlight tracing the full hanging `NotchRimShape` contour
/// (concave top-left/top-right meniscus shoulders, vertical walls, and continuous rounded bottom
/// corners).
/// - When idle/paused: renders the classic white directional Liquid Glass specular reflection.
/// - While media is playing: crossfades into a music-themed fluid spectrum rim driven by
///   multi-band harmonic light waves.
///
/// Keep shape transitions on the layout animation. The spectrum clock only supplies colors;
/// the scoped opacity animation fades the rim in and out independently.
struct NotchLiquidGlassRim: View {
    @Default(.developerClearLiquidGlass) private var clearLiquidGlass

    let isOpen: Bool
    let topCornerRadius: CGFloat
    let bottomCornerRadius: CGFloat
    var liquidCurve: Bool = true
    var islandMorph: CGFloat = 0
    var showBaseGlassRim: Bool = true
    var showFluidMusicRim: Bool = false
    /// When true (displays with a physical hardware notch), the music fluid halo diffuses
    /// strictly outward so the hardware notch bezel never occludes it. When false (non-notched
    /// displays), preserves the classic inward caustic glass-thickness rim glow.
    var outwardMusicGlow: Bool = false
    var themeColor: NSColor = .white
    /// Only the outline and its fade turn with the edge; the light keeps coming from above.
    var edge: NotchEdge = .top
    /// As in `NotchCardSurface`.
    var dockFade: CGFloat = 0

    private let haloBleed: CGFloat = 18
    private let glassRimBleed: CGFloat = 6

    /// As `tuck` in `NotchShape`. The outline and the Dock's are one then, without the flat side.
    private var dockTuck: CGFloat { NotchDisplayArea.dockTuck * dockFade }

    /// Continuous top-edge visibility (`0` in Hanging Notch / physical-notch modes, smoothly
    /// ramping to `1` in Dynamic Island mode on non-notched displays with zero mid-morph snap).
    private var topEdgePresence: CGFloat {
        outwardMusicGlow ? 0 : min(1, max(0, islandMorph))
    }

    /// Always close the top edge on non-notched displays so the path topology never snaps at
    /// `islandMorph == 0.5`; `topEdgeFadeMask` smoothly fades the top edge in/out with `islandMorph`.
    private var includeTopEdge: Bool {
        !outwardMusicGlow && dockTuck == 0
    }

    private var rimShape: NotchRimShape {
        NotchRimShape(
            topCornerRadius: topCornerRadius,
            bottomCornerRadius: bottomCornerRadius,
            liquidCurve: liquidCurve,
            islandMorph: islandMorph,
            includeTopEdge: includeTopEdge,
            edge: edge,
            tuck: dockTuck
        )
    }

    /// What the inward music light follows: the whole outline of an island, and a notch's without its flat
    /// side, up to the tips of the ears. The flat side comes and goes with the morph.
    private func musicLightStroke(lineWidth: CGFloat) -> some View {
        func side(_ part: NotchRimShape.Part) -> some View {
            NotchRimShape(
                topCornerRadius: topCornerRadius,
                bottomCornerRadius: bottomCornerRadius,
                liquidCurve: liquidCurve,
                islandMorph: islandMorph,
                includeTopEdge: true,
                part: part,
                edge: edge,
                tuck: dockTuck
            )
            .stroke(Color.white, style: StrokeStyle(lineWidth: lineWidth, lineCap: .round, lineJoin: .round))
        }
        return ZStack {
            side(.otherSides)
            side(.flatSide).opacity(topEdgePresence)
        }
        .compositingGroup()
    }

    /// No light on the Dock.
    @ViewBuilder
    private var musicLightMask: some View {
        if dockFade > 0 {
            NotchEarTipFade(edge: edge, amount: dockFade).padding(edge.flatSideInsets(dockTuck))
        } else if topEdgePresence < 0.999 || clearLiquidGlass {
            // Not quite even on purpose. Comparisons on macOS 27.3 suggest that SwiftUI leaves out an even white
            // mask. The light is then added to the glass directly instead of as one group, and gets brighter.
            // Added to light glass on a white background, no color of it could be seen.
            LinearGradient(colors: [.white, .white.opacity(0.998)], startPoint: .top, endPoint: .bottom)
        } else {
            Color.white
        }
    }

    /// Fine exterior specular rim contour for notched displays, sitting cleanly outside the black
    /// bezel (+0.45pt closed / +0.35pt open) so the physical hardware notch never occludes it.
    private var outwardGlassRimShape: NotchRimShape {
        NotchRimShape(
            topCornerRadius: topCornerRadius,
            bottomCornerRadius: bottomCornerRadius,
            liquidCurve: liquidCurve,
            islandMorph: islandMorph,
            canvasBleed: glassRimBleed,
            edgeOffset: isOpen ? 0.35 : 0.45
        )
    }

    private var glassExteriorClipShape: NotchExteriorClipShape {
        NotchExteriorClipShape(
            topCornerRadius: topCornerRadius,
            bottomCornerRadius: bottomCornerRadius,
            liquidCurve: liquidCurve,
            islandMorph: islandMorph,
            canvasBleed: glassRimBleed,
            holeInset: 0.05
        )
    }

    private var outwardRimShape: NotchRimShape {
        NotchRimShape(
            topCornerRadius: topCornerRadius,
            bottomCornerRadius: bottomCornerRadius,
            liquidCurve: liquidCurve,
            islandMorph: islandMorph,
            canvasBleed: haloBleed
        )
    }

    private var outwardMusicEdgeRimShape: NotchRimShape {
        NotchRimShape(
            topCornerRadius: topCornerRadius,
            bottomCornerRadius: bottomCornerRadius,
            liquidCurve: liquidCurve,
            islandMorph: islandMorph,
            canvasBleed: haloBleed,
            edgeOffset: isOpen ? 0.35 : 0.45
        )
    }

    private var exteriorClipShape: NotchExteriorClipShape {
        NotchExteriorClipShape(
            topCornerRadius: topCornerRadius,
            bottomCornerRadius: bottomCornerRadius,
            liquidCurve: liquidCurve,
            islandMorph: islandMorph,
            canvasBleed: haloBleed
        )
    }

    private var clipNotchShape: NotchShape {
        NotchShape(
            topCornerRadius: topCornerRadius,
            bottomCornerRadius: bottomCornerRadius,
            liquidCurve: liquidCurve,
            islandMorph: islandMorph,
            edge: edge,
            tuck: dockTuck
        )
    }

    @ViewBuilder
    private var topEdgeFadeMask: some View {
        let presence = topEdgePresence
        if presence >= 0.999 {
            // Floating Dynamic Island on non-notched displays: illuminate the entire 360° perimeter
            // including the top edge with zero top-edge fade suppression.
            Color.white
        } else {
            GeometryReader { geometry in
                // Smoothly interpolate top-bezel fade from `0` (Hanging Notch) to `1` (Dynamic
                // Island) so the top specular rim glides in/out continuously during morphing.
                let depth = max(1, edge.depth(of: geometry.size))
                let clearStop = min(0.02, 1.0 / depth)
                let fadeDistance: CGFloat = isOpen ? 6.0 : 3.0
                let fullStop = max(clearStop + 0.01, min(0.14, fadeDistance / depth))
                LinearGradient(
                    stops: [
                        .init(color: .white.opacity(presence), location: 0.0),
                        .init(color: .white.opacity(presence), location: clearStop),
                        .init(color: .white, location: fullStop),
                        .init(color: .white, location: 1.0)
                    ],
                    startPoint: edge.flatSide,
                    endPoint: edge.freeSide
                )
            }
        }
    }

    private struct ThemeRimPalette: Equatable {
        let primary: Color
        let harmonic: Color
        let highlight: Color
        let deepGlow: Color

        init(nsColor: NSColor) {
            let srgb = nsColor.usingColorSpace(.sRGB) ?? nsColor
            var h: CGFloat = 0
            var s: CGFloat = 0
            var b: CGFloat = 0
            var a: CGFloat = 0
            srgb.getHue(&h, saturation: &s, brightness: &b, alpha: &a)

            let isNearMonochrome = s < 0.08
            let primarySat: CGFloat = isNearMonochrome ? s : min(1.0, max(s * 1.15, 0.58))
            let primaryBri: CGFloat = max(b, 0.90)

            let harmonicHue = (h + 0.075).truncatingRemainder(dividingBy: 1.0)
            let harmonicSat: CGFloat = isNearMonochrome ? s : min(1.0, max(primarySat * 0.92, 0.48))
            let harmonicBri: CGFloat = max(b, 0.94)

            let highlightSat: CGFloat = isNearMonochrome ? 0.0 : min(primarySat * 0.34, 0.30)
            let deepSat: CGFloat = isNearMonochrome ? s : min(1.0, max(primarySat * 1.10, 0.72))

            self.primary = Color(hue: Double(h), saturation: Double(primarySat), brightness: Double(primaryBri))
            self.harmonic = Color(hue: Double(harmonicHue), saturation: Double(harmonicSat), brightness: Double(harmonicBri))
            self.highlight = Color(hue: Double(h), saturation: Double(highlightSat), brightness: 1.0)
            self.deepGlow = Color(hue: Double(h), saturation: Double(deepSat), brightness: max(Double(b), 0.78))
        }
    }

    var body: some View {
        let palette = ThemeRimPalette(nsColor: themeColor)

        ZStack {
            // MARK: A. Refined Liquid Glass Specular Rim (widget-matched hairline, shown when idle)
            Group {
                if outwardMusicGlow {
                    // Notched displays: render the delicate glass hairline on the exterior canvas
                    // strictly outside the black/glass bezel so the physical hardware notch never
                    // occludes it (even in fullscreen when closed height == physical notch height).
                    baseGlassRimLayers(shape: outwardGlassRimShape, clipExterior: true)
                        .mask { topEdgeFadeMask }
                        .padding(
                            EdgeInsets(
                                top: 0,
                                leading: -glassRimBleed,
                                bottom: -glassRimBleed,
                                trailing: -glassRimBleed
                            )
                        )
                } else {
                    baseGlassRimLayers(shape: rimShape, clipExterior: false)
                        .mask { topEdgeFadeMask }
                }
            }
            .animation(.easeInOut(duration: 0.32)) { view in
                view.opacity(showBaseGlassRim ? (isOpen ? 0.82 : 0.90) : 0.0)
            }

            // The masks retain their SwiftUI shape animations. The light fields use a
            // common Core Animation phase and do not invalidate layout on every frame.
            ZStack {
                if outwardMusicGlow {
                    // Notched displays: outward-only ambient halo, near-rim bloom, and fine outer
                    // specular hairline rendered on an expanded (W + 2*haloBleed, H + haloBleed)
                    // exterior canvas so light diffuses purely outward and is never occluded by
                    // the physical hardware notch.
                    ZStack {
                        // 1. Wide soft outward ambient aura (normal alpha blend stays vivid on both
                        //    light and dark wallpapers without washing out)
                        fluidSpectrumLightField(palette: palette, isCausticPass: true, canvasBleed: haloBleed)
                            .mask {
                                outwardRimShape
                                    .stroke(
                                        Color.white,
                                        style: StrokeStyle(
                                            lineWidth: isOpen ? 11.0 : 9.0,
                                            lineCap: .round,
                                            lineJoin: .round
                                        )
                                    )
                                    .blur(radius: isOpen ? 7.0 : 5.5)
                            }
                            .clipShape(exteriorClipShape, style: FillStyle(eoFill: true))
                            .opacity(isOpen ? 0.62 : 0.74)

                        // 2. Energetic luminous outward bloom hugging the outer bezel edge
                        fluidSpectrumLightField(palette: palette, isCausticPass: false, canvasBleed: haloBleed)
                            .mask {
                                outwardRimShape
                                    .stroke(
                                        Color.white,
                                        style: StrokeStyle(
                                            lineWidth: isOpen ? 5.0 : 4.2,
                                            lineCap: .round,
                                            lineJoin: .round
                                        )
                                    )
                                    .blur(radius: isOpen ? 2.8 : 2.2)
                            }
                            .clipShape(exteriorClipShape, style: FillStyle(eoFill: true))
                            .opacity(isOpen ? 0.78 : 0.86)
                            .blendMode(.plusLighter)

                        // 3. Delicate continuous exterior specular hairline keeping the contour crisp
                        fluidSpectrumLightField(palette: palette, isCausticPass: false, canvasBleed: haloBleed)
                            .mask {
                                outwardMusicEdgeRimShape
                                    .stroke(
                                        Color.white,
                                        style: StrokeStyle(
                                            lineWidth: isOpen ? 0.90 : 0.80,
                                            lineCap: .round,
                                            lineJoin: .round
                                        )
                                    )
                            }
                            .clipShape(exteriorClipShape, style: FillStyle(eoFill: true))
                            .blendMode(.plusLighter)
                    }
                    .mask { topEdgeFadeMask }
                    .padding(
                        EdgeInsets(
                            top: 0,
                            leading: -haloBleed,
                            bottom: -haloBleed,
                            trailing: -haloBleed
                        )
                    )
                } else {
                    // Non-notched displays: preserve the classic inward caustic glass-thickness rim glow
                    ZStack {
                        // 1. Internal caustic glass-thickness glow masked by the synchronously animated outline
                        fluidSpectrumLightField(palette: palette, isCausticPass: true, canvasBleed: 0)
                            .mask { musicLightStroke(lineWidth: 4.4).blur(radius: 2.3) }
                            .clipShape(clipNotchShape)
                            .blendMode(.plusLighter)

                        // 2. Soft radiant fluid spectrum shimmer riding along the glass edge
                        let radiantShimmer = fluidSpectrumLightField(palette: palette, isCausticPass: false, canvasBleed: 0)
                            .mask { musicLightStroke(lineWidth: 2.5).blur(radius: 1.5) }
                            .opacity(0.62)
                            .blendMode(.plusLighter)

                        radiantShimmer.clipShape(clipNotchShape)

                        // 3. Crisp continuous specular edge keeping the Liquid Glass contour razor-sharp
                        let specularEdge = fluidSpectrumLightField(palette: palette, isCausticPass: false, canvasBleed: 0)
                            .mask { musicLightStroke(lineWidth: 1.15) }
                            .blendMode(.plusLighter)

                        specularEdge.clipShape(clipNotchShape)
                    }
                    .mask { musicLightMask }
                }
            }
            .animation(.easeInOut(duration: 0.32)) { view in
                view.opacity(showFluidMusicRim ? (isOpen ? 1.0 : (outwardMusicGlow ? 0.94 : 0.92)) : 0.0)
            }
        }
        .allowsHitTesting(false)
    }

    @ViewBuilder
    private func baseGlassRimLayers(
        shape: NotchRimShape,
        clipExterior: Bool
    ) -> some View {
        let topSheenOpacity = 0.03 + 0.12 * (edge == .top ? topEdgePresence : 1)
        let rimContent = ZStack {
            // 1. Whisper-fine optical glass edge refraction (replaces heavy inner caustic band)
            let sheen = shape
                .stroke(
                    LinearGradient(
                        stops: [
                            .init(color: Color.white.opacity(topSheenOpacity), location: 0.0),
                            .init(color: Color.white.opacity(0.085), location: 0.50),
                            .init(color: Color.white.opacity(0.16), location: 1.0)
                        ],
                        startPoint: .top,
                        endPoint: .bottom
                    ),
                    style: StrokeStyle(
                        lineWidth: isOpen ? 1.35 : 1.15,
                        lineCap: .round,
                        lineJoin: .round
                    )
                )
                .blur(radius: isOpen ? 1.0 : 0.85)
                .blendMode(.plusLighter)

            if clipExterior {
                sheen
            } else {
                sheen.clipShape(clipNotchShape)
            }

            // 2. Subtle neutral crystal hairline so the glass rim stays naturally legible on both
            //    bright and dark desktop wallpapers, matching macOS 26 desktop widget glass
            shape
                .stroke(
                    LinearGradient(
                        stops: [
                            .init(color: Color.white.opacity(0.22), location: 0.0),
                            .init(color: Color.white.opacity(0.10), location: 0.35),
                            .init(color: Color.white.opacity(0.10), location: 0.65),
                            .init(color: Color.white.opacity(0.24), location: 1.0)
                        ],
                        startPoint: .topLeading,
                        endPoint: .bottomTrailing
                    ),
                    style: StrokeStyle(lineWidth: 0.55, lineCap: .round, lineJoin: .round)
                )

            // 3. Delicate overhead diagonal specular glint strongest along the curved corners
            shape
                .stroke(
                    LinearGradient(
                        stops: [
                            .init(color: Color.white.opacity(0.48), location: 0.0),
                            .init(color: Color.white.opacity(0.20), location: 0.16),
                            .init(color: Color.white.opacity(0.06), location: 0.45),
                            .init(color: Color.white.opacity(0.12), location: 0.72),
                            .init(color: Color.white.opacity(0.42), location: 0.90),
                            .init(color: Color.white.opacity(0.56), location: 1.0)
                        ],
                        startPoint: .topLeading,
                        endPoint: .bottomTrailing
                    ),
                    style: StrokeStyle(
                        lineWidth: isOpen ? 0.72 : 0.65,
                        lineCap: .round,
                        lineJoin: .round
                    )
                )
                .blendMode(.plusLighter)

            // 4. Soft cross-diagonal bounce catchlight on opposite curved corners
            shape
                .stroke(
                    LinearGradient(
                        stops: [
                            .init(color: Color.white.opacity(0.30), location: 0.0),
                            .init(color: Color.white.opacity(0.05), location: 0.24),
                            .init(color: Color.white.opacity(0.0), location: 0.55),
                            .init(color: Color.white.opacity(0.16), location: 0.84),
                            .init(color: Color.white.opacity(0.28), location: 1.0)
                        ],
                        startPoint: .bottomLeading,
                        endPoint: .topTrailing
                    ),
                    style: StrokeStyle(lineWidth: 0.52, lineCap: .round, lineJoin: .round)
                )
                .blendMode(.plusLighter)
        }

        if clipExterior {
            rimContent.clipShape(glassExteriorClipShape, style: FillStyle(eoFill: true))
        } else if !outwardMusicGlow {
            rimContent.clipShape(clipNotchShape)
        } else {
            rimContent
        }
    }

    private func fluidSpectrumLightField(
        palette: ThemeRimPalette,
        isCausticPass: Bool,
        canvasBleed: CGFloat = 0
    ) -> some View {
        SpectrumLightField(
            palette: palette, isCaustic: isCausticPass, isPlaying: showFluidMusicRim,
            topPresence: edge == .top ? topEdgePresence : 1, bleed: canvasBleed
        )
    }

    private struct SpectrumLightField: NSViewRepresentable {
        let palette: ThemeRimPalette
        let isCaustic: Bool
        let isPlaying: Bool
        let topPresence: CGFloat
        let bleed: CGFloat

        func makeNSView(context: Context) -> SpectrumLightView {
            SpectrumLightView()
        }

        func updateNSView(_ view: SpectrumLightView, context: Context) {
            view.configure(
                palette: palette, isCaustic: isCaustic, isPlaying: isPlaying,
                topPresence: topPresence, bleed: bleed
            )
        }
    }

    private final class SpectrumLightView: NSView {
        private struct Wave {
            let center: CGPoint
            let opacity: Double
            let radius: Double
        }

        private struct Frame {
            let baseOpacity: [Double]
            let stops: [NSNumber]
            let waves: [Wave]
        }

        // All harmonics are rounded to complete periods within the loop. This keeps
        // the movement continuous through repeat boundaries on the render server.
        private static let loopDuration: Double = 16
        private static let sampleCount = Int((loopDuration / NotchPlaybackPolicy.rimFrameInterval).rounded())
        private static let frames: [Frame] = (0...sampleCount).map { frame in
            let fraction = Double(frame) / Double(sampleCount)
            func phase(_ speed: Double, _ offset: Double = 0) -> Double {
                2 * .pi * fraction * (speed * loopDuration / (2 * .pi)).rounded() + offset
            }
            let phrasing = 0.72 + 0.28 * sin(phase(0.65))
            let bass = max(0.18, min(1.0, (0.5 + 0.5 *
                (0.62 * sin(phase(3.7)) + 0.38 * sin(phase(5.9, 1.1)))) * phrasing))
            let low = 0.5 + 0.5 * (0.58 * sin(phase(4.9, 0.7)) + 0.42 * cos(phase(7.3, 2.1)))
            let mid = 0.5 + 0.5 * (0.55 * sin(phase(6.3, 2.4)) + 0.45 * sin(phase(9.1, 0.4)))
            let high = 0.5 + 0.5 * (0.58 * cos(phase(5.4, 1.8)) + 0.42 * sin(phase(8.6, 3)))
            let treble = 0.5 + 0.5 * (0.50 * sin(phase(8.1, 0.9)) + 0.50 * cos(phase(11.7, 1.5)))
            let drift = 0.22 * sin(phase(1.15))
            let stop1 = min(0.42, max(0.08, 0.25 + drift * 0.6))
            let stop3 = max(0.58, min(0.92, 0.75 + drift * 0.6))
            let stop2 = min(stop3 - 0.01, max(stop1 + 0.01, 0.50 - drift * 0.45))

            func wave(_ x: Double, _ y: Double, _ opacity: Double, _ radius: Double) -> Wave {
                Wave(center: CGPoint(x: x, y: y), opacity: opacity, radius: radius)
            }
            return Frame(
                baseOpacity: [0.70 + mid * 0.24, 0.54 + bass * 0.38],
                stops: [0, stop1, stop2, stop3, 1].map { NSNumber(value: $0) },
                waves: [
                    wave(0.50 + 0.08 * sin(phase(1.4)), 1, 0.48 + bass * 0.50, 0.20 + bass * 0.22),
                    wave(0.14 + 0.14 * sin(phase(1.85, 0.6)), 0.72 + 0.22 * cos(phase(1.55)),
                         0.38 + low * 0.55, 0.16 + low * 0.16),
                    wave(0.86 + 0.14 * sin(phase(2.05, 2.8)), 0.72 + 0.22 * cos(phase(1.65, 1.1)),
                         0.38 + high * 0.55, 0.16 + high * 0.16),
                    wave(0.50 + 0.38 * sin(phase(1.35, 1.2)), 0.96,
                         0.42 + treble * 0.54, 0.12 + treble * 0.12),
                    wave(0.50 - 0.12 * cos(phase(1.55, 0.5)), 0,
                         0.44 + mid * 0.48, 0.18 + mid * 0.20),
                    wave(0.50 - 0.36 * sin(phase(1.25, 0.9)), 0.04,
                         0.38 + treble * 0.50, 0.12 + treble * 0.12),
                ]
            )
        }

        private let unit = CALayer()
        private let base = CAGradientLayer()
        private let bottom = CALayer()
        private let top = CALayer()
        private let waves = (0..<6).map { _ in CAGradientLayer() }
        private var palette: ThemeRimPalette?
        private var isCaustic = false
        private var isPlaying = false
        private var bleed: CGFloat = 0

        override var isFlipped: Bool { true }

        init() {
            super.init(frame: .zero)
            wantsLayer = true
            layer?.masksToBounds = true
            for group in [unit, bottom, top] {
                group.anchorPoint = .zero
                group.bounds = CGRect(x: 0, y: 0, width: 1, height: 1)
            }
            layer?.addSublayer(unit)
            base.frame = unit.bounds
            base.startPoint = .zero
            base.endPoint = CGPoint(x: 1, y: 1)
            unit.addSublayer(base)
            unit.addSublayer(bottom)
            unit.addSublayer(top)
            for (index, wave) in waves.enumerated() {
                wave.type = .radial
                wave.startPoint = CGPoint(x: 0.5, y: 0.5)
                wave.endPoint = CGPoint(x: 1, y: 1)
                (index < 4 ? bottom : top).addSublayer(wave)
            }
        }

        required init?(coder: NSCoder) { nil }

        func configure(
            palette: ThemeRimPalette, isCaustic: Bool, isPlaying: Bool,
            topPresence: CGFloat, bleed: CGFloat
        ) {
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            if self.palette != palette || self.isCaustic != isCaustic {
                let restart = self.isCaustic != isCaustic
                self.palette = palette
                self.isCaustic = isCaustic
                updateColors(palette)
                if restart && self.isPlaying && isPlaying { startAnimation() }
            }
            if top.opacity != Float(topPresence) { top.opacity = Float(topPresence) }
            if self.bleed != bleed {
                self.bleed = bleed
                needsLayout = true
            }
            if self.isPlaying != isPlaying {
                self.isPlaying = isPlaying
                if isPlaying {
                    startAnimation()
                } else {
                    stopAnimation()
                }
            }
            CATransaction.commit()
        }

        override func layout() {
            super.layout()
            guard bounds.width > 0, bounds.height > 0 else { return }
            let width = bounds.width
            let height = bounds.height
            let diameter = 2 * max(width, height)
            let bottomY = max(0.45, (height - bleed) / height)
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            unit.setAffineTransform(CGAffineTransform(scaleX: width, y: height))
            bottom.setAffineTransform(CGAffineTransform(scaleX: 1, y: bottomY))
            for (index, wave) in waves.enumerated() {
                let yScale = index < 4 ? bottomY : 1
                wave.bounds = CGRect(x: 0, y: 0, width: diameter / width, height: diameter / (height * yScale))
            }
            CATransaction.commit()
        }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            if window == nil {
                stopAnimation()
            } else if isPlaying {
                startAnimation()
            }
        }

        private func updateColors(_ palette: ThemeRimPalette) {
            func color(_ value: Color, alpha: CGFloat) -> CGColor {
                let rgb = NSColor(value).usingColorSpace(.sRGB) ?? NSColor(value)
                return rgb.withAlphaComponent(alpha).cgColor
            }
            let edge = isCaustic ? palette.deepGlow : palette.highlight
            base.colors = [
                color(edge, alpha: isCaustic ? 0.34 : 0.54),
                color(palette.primary, alpha: isCaustic ? 0.58 : 0.42),
                color(palette.harmonic, alpha: isCaustic ? 0.72 : 0.56),
                color(palette.primary, alpha: isCaustic ? 0.58 : 0.44),
                color(edge, alpha: isCaustic ? 0.34 : 0.68),
            ]
            base.locations = Self.frames[0].stops
            let colors = [palette.primary, palette.harmonic, palette.harmonic,
                          palette.highlight, palette.primary, palette.highlight]
            for (wave, value) in zip(waves, colors) {
                wave.colors = [color(value, alpha: 1), color(value, alpha: 0)]
            }
        }

        private func startAnimation() {
            let frames = Self.frames
            let origin = CACurrentMediaTime()
            let start = origin - origin.truncatingRemainder(dividingBy: Self.loopDuration)
            func animate(_ layer: CALayer, _ path: String, _ values: [Any]) {
                let animation = CAKeyframeAnimation(keyPath: path)
                animation.values = values
                animation.duration = Self.loopDuration
                animation.beginTime = layer.convertTime(start, from: nil)
                animation.repeatCount = .infinity
                layer.add(animation, forKey: path)
            }
            let variant = isCaustic ? 1 : 0
            animate(base, "locations", frames.map(\.stops))
            animate(base, "opacity", frames.map { $0.baseOpacity[variant] })
            for (index, wave) in waves.enumerated() {
                animate(wave, "position", frames.map { NSValue(point: $0.waves[index].center) })
                animate(wave, "opacity", frames.map { $0.waves[index].opacity })
                animate(wave, "transform.scale", frames.map { $0.waves[index].radius })
            }
        }

        private func stopAnimation() {
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            if let displayed = base.presentation() {
                base.locations = displayed.locations
                base.opacity = displayed.opacity
            }
            base.removeAllAnimations()
            for wave in waves {
                if let displayed = wave.presentation() {
                    wave.position = displayed.position
                    wave.opacity = displayed.opacity
                    wave.transform = displayed.transform
                }
                wave.removeAllAnimations()
            }
            CATransaction.commit()
        }
    }
}

#Preview("Liquid Glass Extended Notch") {
    HardwareNotchGlassPreview(isOpen: false)
}

#Preview("Liquid Glass Expanded Notch") {
    HardwareNotchGlassPreview(isOpen: true)
}

#Preview("Notched Island Closed") {
    HardwareNotchGlassPreview(isOpen: false, islandMorph: 1)
}

#Preview("Notched Island Expanded") {
    HardwareNotchGlassPreview(isOpen: true, islandMorph: 1)
}

private struct HardwareNotchGlassPreview: View {
    let isOpen: Bool
    var islandMorph: CGFloat = 0

    var body: some View {
        ZStack(alignment: .top) {
            LinearGradient(
                colors: [
                    Color(red: 0.22, green: 0.28, blue: 0.42),
                    Color(red: 0.40, green: 0.44, blue: 0.56),
                    Color(red: 0.62, green: 0.54, blue: 0.48)
                ],
                startPoint: .topLeading,
                endPoint: .bottomTrailing
            )
            if isOpen {
                HStack(spacing: 32) {
                    ForEach(0..<16, id: \.self) { _ in
                        Rectangle().fill(.white.opacity(0.30)).frame(width: 8)
                    }
                }
            }

            NotchGlassBackground(
                isOpen: isOpen,
                useLiquidGlass: true,
                topCornerRadius: islandMorph == 1 ? (isOpen ? 34 : 16) : (isOpen ? 22 : 6),
                bottomCornerRadius: isOpen ? 34 : (islandMorph == 1 ? 16 : 14),
                islandMorph: islandMorph,
                physicalNotchSize: CGSize(width: 185, height: isOpen ? 38 : 32),
                showFluidMusicRim: isOpen,
                themeColor: .systemOrange
            )
            .frame(width: isOpen ? 640 : 315, height: isOpen ? 226 : 32)
        }
        .preferredColorScheme(.dark)
        .frame(width: isOpen ? 720 : 360, height: isOpen ? 280 : 80)
    }
}
