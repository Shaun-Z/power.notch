import AppKit
import Combine
import Defaults
import SwiftUI

/// The music light around a Dock that the notch rests on.
struct DockGlow: Equatable {
    var fusion: DockFusion
    var ear: CGFloat
    var bottomCornerRadius: CGFloat
    /// As in `NotchShape`.
    var liquidCurve: Bool
    var color: NSColor
}

/// Shows the light in a window of its own, below the Dock, so that the Dock's glass lets it through and the
/// icons stay clear. The notch draws the light around itself.
@MainActor
final class DockGlowController {
    static let shared = DockGlowController()

    fileprivate final class Model: ObservableObject {
        @Published var glow: DockGlow?
        @Published var isVisible = false
        /// The window's place on the display, in display-local coordinates.
        @Published var windowRect = CGRect.zero
    }

    private static let fadeDuration = 0.32
    /// Follows the notch's own way to a new place.
    private static let followAnimation = NotchLyricMotion.openAnimation
    /// How far the light may reach past the outline.
    private static let reach: CGFloat = 18

    private let model = Model()
    private var window: NSPanel?
    private var displayUUID: String?
    private var hideTask: Task<Void, Never>?
    private var sharingObserver: AnyCancellable?

    private init() {}

    /// Shows the light, or lets it fade out for `nil`.
    /// - Parameter followsPointer: the notch is being dragged, and the light must not lag behind it.
    func update(_ glow: DockGlow?, on uuid: String?, followsPointer: Bool) {
        guard let uuid else { return }
        guard let glow, let screen = NSScreen.screen(withUUID: uuid) else {
            // The Dock is on one display at a time. Others have nothing to hide.
            if uuid == displayUUID { hide() }
            return
        }
        hideTask?.cancel()
        hideTask = nil
        displayUUID = uuid

        let window = window ?? makeWindow()
        self.window = window
        let rect = windowRect(for: glow.fusion.dock, displaySize: screen.frame.size)
        let frame = screen.globalRect(fromLocal: rect)
        if window.frame != frame { window.setFrame(frame, display: false) }
        if model.windowRect != rect { model.windowRect = rect }

        let isMoving = !followsPointer && model.isVisible && model.glow?.fusion.dock.edge == glow.fusion.dock.edge
        withAnimation(isMoving ? Self.followAnimation : nil) { model.glow = glow }
        if !model.isVisible {
            window.orderFrontRegardless()
            withAnimation(.easeInOut(duration: Self.fadeDuration)) { model.isVisible = true }
        }
    }

    private func hide() {
        guard hideTask == nil, model.glow != nil else { return }
        withAnimation(.easeInOut(duration: Self.fadeDuration)) { model.isVisible = false }
        hideTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(Self.fadeDuration))
            guard !Task.isCancelled else { return }
            self?.clear()
        }
    }

    /// Takes the light away at once, for example together with the notch's window: the display may be gone.
    /// - Parameter uuid: the display, or `nil` for all of them.
    func remove(on uuid: String? = nil) {
        guard uuid == nil || uuid == displayUUID else { return }
        hideTask?.cancel()
        clear()
    }

    private func clear() {
        window?.orderOut(nil)
        model.isVisible = false
        model.glow = nil
        displayUUID = nil
        hideTask = nil
    }

    /// The Dock's whole edge, so that the window stays put while the Dock grows and shrinks. It ends where
    /// the display does: the next one must not show any light.
    private func windowRect(for dock: DockPanel, displaySize: CGSize) -> CGRect {
        let depth = dock.thickness + Self.reach
        switch dock.edge {
        case .left: return CGRect(x: 0, y: 0, width: depth, height: displaySize.height)
        case .right: return CGRect(x: displaySize.width - depth, y: 0, width: depth, height: displaySize.height)
        case .bottom, .top:
            return CGRect(x: 0, y: displaySize.height - depth, width: displaySize.width, height: depth)
        }
    }

    private func makeWindow() -> NSPanel {
        let window = NSPanel(
            contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false
        )
        window.isOpaque = false
        window.backgroundColor = .clear
        window.hasShadow = false
        window.isReleasedWhenClosed = false
        window.animationBehavior = .none
        // The clicks around the Dock belong to whatever is there.
        window.ignoresMouseEvents = true
        window.level = NSWindow.Level(rawValue: Int(CGWindowLevelForKey(.dockWindow)) - 1)
        // Without `.fullScreenAuxiliary`: there is no Dock next to a full screen app.
        window.collectionBehavior = [.canJoinAllSpaces, .stationary, .ignoresCycle]
        window.contentView = NSHostingView(rootView: DockGlowRoot(model: model))
        sharingObserver = Defaults.publisher(.hideFromScreenRecording).sink { [weak window] change in
            window?.sharingType = change.newValue ? .none : .readOnly
        }
        return window
    }
}

private struct DockGlowRoot: View {
    @ObservedObject var model: DockGlowController.Model

    var body: some View {
        ZStack {
            if let glow = model.glow {
                DockGlowView(
                    notch: glow.fusion.notch, dockFrame: glow.fusion.dock.frame, dock: glow.fusion.dock,
                    ear: glow.ear, bottomCornerRadius: glow.bottomCornerRadius, liquidCurve: glow.liquidCurve,
                    color: glow.color, windowRect: model.windowRect
                )
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .opacity(model.isVisible ? 1 : 0)
        .ignoresSafeArea()
    }
}

/// Both rects animate together, so the outline is joined again for every frame of a move.
private struct DockGlowView: View, Animatable {
    var notch: CGRect
    var dockFrame: CGRect
    let dock: DockPanel
    let ear: CGFloat
    let bottomCornerRadius: CGFloat
    let liquidCurve: Bool
    let color: NSColor
    let windowRect: CGRect

    var animatableData: AnimatablePair<CGRect.AnimatableData, CGRect.AnimatableData> {
        get { .init(notch.animatableData, dockFrame.animatableData) }
        set {
            notch.animatableData = newValue.first
            dockFrame.animatableData = newValue.second
        }
    }

    private var fusion: DockFusion {
        var dock = dock
        dock.frame = dockFrame
        return DockFusion(movingNotch: notch, dock: dock)
    }

    var body: some View {
        let fusion = fusion
        let outline = fusion.outline(
            notchOutline: NotchShape(
                topCornerRadius: ear, bottomCornerRadius: bottomCornerRadius, liquidCurve: liquidCurve, edge: dock.edge,
                tuck: NotchDisplayArea.dockTuck
            ).path(in: notch)
        ).offsetBy(dx: -windowRect.minX, dy: -windowRect.minY)
        // The light takes its colors from the notch's own, so that they match where the ears end.
        let field = notch.offsetBy(dx: -windowRect.minX, dy: -windowRect.minY)

        // The same three passes as around the notch.
        ZStack {
            light(isCaustic: true, field: field)
                .mask { stroke(outline, width: 4.4).blur(radius: 2.3) }
                .blendMode(.plusLighter)
            light(isCaustic: false, field: field)
                .mask { stroke(outline, width: 2.5).blur(radius: 1.5) }
                .opacity(0.62)
                .blendMode(.plusLighter)
            light(isCaustic: false, field: field)
                .mask { stroke(outline, width: 1.15) }
                .blendMode(.plusLighter)
        }
        .mask { fade(fusion) }
        .opacity(0.92)
    }

    private func light(isCaustic: Bool, field: CGRect) -> some View {
        NotchLiquidGlassRim.SpectrumLightField(
            palette: .init(nsColor: color), isCaustic: isCaustic, isPlaying: true, topPresence: 1, bleed: 0, field: field
        )
    }

    private func stroke(_ outline: Path, width: CGFloat) -> some View {
        outline.stroke(Color.white, style: StrokeStyle(lineWidth: width, lineCap: .round, lineJoin: .round))
    }

    /// One course of brightness for each long side of the Dock, blended into each other at its ends.
    private func fade(_ fusion: DockFusion) -> some View {
        ZStack {
            course(fusion.nearStops).mask { side(near: true) }
            course(fusion.farStops).mask { side(near: false) }.blendMode(.plusLighter)
        }
        .compositingGroup()
    }

    private func course(_ stops: [DockFusion.Stop]) -> some View {
        let isVertical = dock.edge.isVertical
        let start = isVertical ? windowRect.minY : windowRect.minX
        let length = max(1, isVertical ? windowRect.height : windowRect.width)
        return LinearGradient(
            stops: stops.map { .init(color: .white.opacity($0.brightness), location: ($0.position - start) / length) },
            startPoint: isVertical ? .top : .leading, endPoint: isVertical ? .bottom : .trailing
        )
    }

    private func side(near: Bool) -> some View {
        let isVertical = dock.edge.isVertical
        let size = isVertical ? windowRect.width : windowRect.height
        let gap = max(0, size - dock.thickness) / max(1, size)
        // From the side towards the notch to the display's edge.
        return LinearGradient(
            stops: [
                .init(color: .white.opacity(near ? 1 : 0), location: gap),
                .init(color: .white.opacity(near ? 0 : 1), location: 1),
            ],
            startPoint: dock.edge.freeSide, endPoint: dock.edge.flatSide
        )
    }
}
