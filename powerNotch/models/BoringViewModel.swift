//
//  BoringViewModel.swift
//  powerNotch
//
//  Created by Harsh Vardhan  Goswami  on 04/08/24.
//

import Combine
import Defaults
import SwiftUI

/// The surface sizes `ContentView` lays out, for placing a moved notch.
struct NotchLayoutMetrics: Equatable {
    var closed: NotchSurfaceMetrics
    var card: NotchSurfaceMetrics

    init(closed: NotchSurfaceMetrics, card: NotchSurfaceMetrics) {
        self.closed = closed
        self.card = card
    }

    /// Used until the view reports its sizes.
    init(fallbackClosedSize size: CGSize) {
        self.init(
            closed: .init(islandSize: size, notchSize: size, sideEar: cornerRadiusInsets.closed.top),
            card: .init(
                islandSize: openNotchSize,
                notchSize: CGSize(width: openNotchSize.width + 2 * openNotchEarMaxInset, height: openNotchSize.height),
                sideEar: openNotchEarMaxInset
            )
        )
    }
}

class BoringViewModel: NSObject, ObservableObject {
    @ObservedObject var coordinator = BoringViewCoordinator.shared
    @ObservedObject var detector = FullscreenMediaDetector.shared

    let animationLibrary: BoringAnimations = .init()
    let animation: Animation?

    @Published var contentType: ContentType = .normal
    @Published private(set) var notchState: NotchState = .closed

    @Published var dragDetectorTargeting: Bool = false
    @Published var generalDropTargeting: Bool = false
    @Published var dropZoneTargeting: Bool = false
    @Published var dropEvent: Bool = false
    @Published var anyDropZoneTargeting: Bool = false
    var cancellables: Set<AnyCancellable> = []
    
    @Published var hideOnClosed: Bool = true
    @Published var isAnyFullscreen: Bool = false

    @Published var edgeAutoOpenActive: Bool = false
    @Published var isHoveringCalendar: Bool = false
    @Published var isBatteryPopoverActive: Bool = false

    @Published var screenUUID: String?

    @Published var notchSize: CGSize = getClosedNotchSize()
    @Published var closedNotchSize: CGSize = getClosedNotchSize()
    @Published var physicalNotchSize: CGSize? = getPhysicalNotchSize()
    /// The display's shape setting. The shape shown right now also depends on where the notch is.
    @Published private(set) var displayMode: NotchDisplayMode = .auto
    
    /// Set while the notch is somewhere else than its original place at the top center.
    @Published private(set) var windowLayout: NotchWindowLayout?
    /// Called after `windowLayout` changed, in the same run loop turn, so that the window and its
    /// content move in one frame.
    var onWindowLayoutChange: (() -> Void)?
    private var surfaceMetrics: NotchLayoutMetrics?
    private var glideTask: Task<Void, Never>?
    /// What a glide still has to do before it moves the notch.
    private var beforeGlide: (() -> Void)?
    /// The display and its Dock. Kept while the card is open, which stays where it is until it closes.
    private var displayArea: NotchDisplayArea?

    /// Called after the notch's window has to go below the Dock's or come back above it.
    var onDockLayerChange: (() -> Void)?
    private lazy var dockLayer = NotchDockLayer { [weak self] isBelowDock in
        self?.isBelowDock = isBelowDock
        self?.onDockLayerChange?()
    }
    @Published private(set) var isBelowDock = false
    /// Set until the card has closed.
    private var closingTask: Task<Void, Never>?
    /// Set until a moved pill has disappeared in full screen, or while it is about to come back.
    private var hidingTask: Task<Void, Never>?
    private var isDisappearing = false

    var isMoved: Bool { windowLayout != nil }

    /// True in Move mode, which `NotchMoveController` runs.
    @Published private(set) var isInMoveMode = false
    @Published private(set) var isDragging = false
    /// The pill's unsnapped center and what it holds on to, while it follows the pointer.
    private var drag: (center: CGPoint, update: NotchDragUpdate)?

    let webcamManager = WebcamManager.shared
    @Published var isCameraExpanded: Bool = false
    @Published var isRequestingAuthorization: Bool = false
    
    deinit {
        destroy()
    }

    func destroy() {
        cancellables.forEach { $0.cancel() }
        cancellables.removeAll()
    }

    init(screenUUID: String? = nil) {
        animation = animationLibrary.animation

        super.init()
        
        self.screenUUID = screenUUID
        notchSize = getClosedNotchSize(screenUUID: screenUUID)
        closedNotchSize = notchSize
        physicalNotchSize = getPhysicalNotchSize(screenUUID: screenUUID)
        displayMode = DisplayNotchSettings.mode(forUUID: screenUUID)
        refreshPlacement()

        Defaults.publisher(.displayNotchPlacement, options: [])
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in self?.refreshPlacement() }
            .store(in: &cancellables)

        Defaults.publisher(keys: .displayNotchMode, .defaultNotchMode, options: [])
            .receive(on: RunLoop.main)
            .sink { [weak self] in self?.updateDisplayMode() }
            .store(in: &cancellables)

        Publishers.CombineLatest3($dropZoneTargeting, $dragDetectorTargeting, $generalDropTargeting)
            .map { shelf, drag, general in
                shelf || drag || general
            }
            .assign(to: \.anyDropZoneTargeting, on: self)
            .store(in: &cancellables)
        
        setupDetectorObserver()
    }
    
    private func setupDetectorObserver() {
        // Publisher for the user’s fullscreen detection setting
        let enabledPublisher = Defaults
            .publisher(.hideNotchOption)
            .map(\.newValue)
            .map { $0 != .never }
            .removeDuplicates()

        // Publisher for the current screen UUID (non-nil, distinct)
        let screenPublisher = $screenUUID
            .compactMap { $0 }
            .removeDuplicates()

        // Publisher for fullscreen status dictionary
        let fullscreenStatusPublisher = detector.$fullscreenStatus
            .removeDuplicates()

        // Combine all three: screen UUID, fullscreen status, and enabled setting
        Publishers.CombineLatest3(screenPublisher, fullscreenStatusPublisher, enabledPublisher)
            .map { screenUUID, fullscreenStatus, enabled in
                let isFullscreen = fullscreenStatus[screenUUID] ?? false
                return enabled && isFullscreen
            }
            .removeDuplicates()
            .receive(on: RunLoop.main)
            .sink { [weak self] shouldHide in self?.setHidden(shouldHide) }
            .store(in: &cancellables)

        // Track native fullscreen Space status on this display regardless of hideNotchOption
        Publishers.CombineLatest(screenPublisher, detector.$anyFullscreenStatus.removeDuplicates())
            .map { screenUUID, anyFullscreenStatus in
                anyFullscreenStatus[screenUUID] ?? false
            }
            .removeDuplicates()
            .receive(on: RunLoop.main)
            .sink { [weak self] isFullscreen in
                guard let self, isFullscreen != self.isAnyFullscreen else { return }
                withAnimation(.smooth) {
                    self.isAnyFullscreen = isFullscreen
                }
                self.displayAreaDidChange()
            }
            .store(in: &cancellables)
    }

    /// Hides the closed notch in full screen, or shows it again. A moved one changes its place only while
    /// nobody can see it.
    private func setHidden(_ isHidden: Bool) {
        hidingTask?.cancel()
        hidingTask = nil
        isDisappearing = isHidden && isMoved && notchState == .closed
        guard isMoved, notchState == .closed else {
            withAnimation(.smooth) { hideOnClosed = isHidden }
            return
        }
        if isHidden {
            // Otherwise it could move once more while it disappears.
            finishGlide()
            withAnimation(.smooth) { hideOnClosed = true }
        } else {
            // The subscription for this value has not run yet.
            isAnyFullscreen = screenUUID.flatMap { detector.anyFullscreenStatus[$0] } ?? false
            displayAreaDidChange()
        }
        hidingTask = Task { @MainActor [weak self] in
            // Showing it in the same update as the new place would animate the way there.
            try? await Task.sleep(for: isHidden ? .seconds(NotchLyricMotion.closeFlightDuration) : .milliseconds(20))
            guard !Task.isCancelled, let self else { return }
            self.hidingTask = nil
            if isHidden {
                self.isDisappearing = false
                self.displayAreaDidChange()
            } else {
                withAnimation(.smooth) { self.hideOnClosed = false }
            }
        }
    }

    // Computed property for effective notch height
    var effectiveClosedNotchHeight: CGFloat {
        let currentScreen = screenUUID.flatMap { NSScreen.screen(withUUID: $0) }
        // A moved notch leaves no shell behind, whatever hardware the display has.
        let noNotchAndFullscreen = hideOnClosed
            && (isMoved || currentScreen?.safeAreaInsets.top ?? 0 <= 0 || currentScreen == nil)
        return noNotchAndFullscreen ? 0 : closedNotchSize.height
    }

    var chinHeight: CGFloat {
        if !Defaults[.hideTitleBar] {
            return 0
        }

        guard let currentScreen = screenUUID.flatMap({ NSScreen.screen(withUUID: $0) }) else {
            return 0
        }

        if notchState == .open || isMoved { return 0 }

        let menuBarHeight = currentScreen.frame.maxY - currentScreen.visibleFrame.maxY
        let currentHeight = effectiveClosedNotchHeight

        if currentHeight == 0 { return 0 }

        return max(0, menuBarHeight - currentHeight)
    }

    func toggleCameraPreview() {
        if isRequestingAuthorization {
            return
        }

        switch webcamManager.authorizationStatus {
        case .authorized:
            if webcamManager.isSessionRunning {
                webcamManager.stopSession()
                isCameraExpanded = false
            } else if webcamManager.cameraAvailable {
                webcamManager.startSession()
                isCameraExpanded = true
            }

        case .denied, .restricted:
            DispatchQueue.main.async {
                NSApp.setActivationPolicy(.regular)
                NSApp.activate(ignoringOtherApps: true)

                let alert = NSAlert()
                alert.messageText = "Camera Access Required"
                alert.informativeText = "Please allow camera access in System Settings."
                alert.addButton(withTitle: "Open Settings")
                alert.addButton(withTitle: "Cancel")

                if alert.runModal() == .alertFirstButtonReturn {
                    if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Camera") {
                        NSWorkspace.shared.open(url)
                    }
                }

                NSApp.setActivationPolicy(.accessory)
                NSApp.deactivate()
            }

        case .notDetermined:
            isRequestingAuthorization = true
            webcamManager.checkAndRequestVideoAuthorization()
            DispatchQueue.main.asyncAfter(deadline: .now() + 2) {
                self.isRequestingAuthorization = false
            }

        default:
            break
        }
    }
    
    private func updateDisplayMode() {
        let mode = DisplayNotchSettings.mode(forUUID: screenUUID)
        guard mode != displayMode else { return }
        displayMode = mode
        // Notch mode takes a floating pill to an edge, which can be far away.
        if notchState == .closed { displayAreaDidChange() } else { refreshPlacement() }
    }

    // MARK: - Placement

    /// Sizes for the display's current state. A moved notch behaves as if the display had no hardware notch.
    private func currentClosedNotchSize() -> CGSize {
        var size = getClosedNotchSize(screenUUID: screenUUID)
        if isMoved { size.width = defaultClosedNotchWidth }
        return size
    }

    private func currentPhysicalNotchSize() -> CGSize? {
        isMoved ? nil : getPhysicalNotchSize(screenUUID: screenUUID)
    }

    func updateSurfaceMetrics(_ metrics: NotchLayoutMetrics) {
        guard surfaceMetrics != metrics else { return }
        surfaceMetrics = metrics
        refreshPlacement()
    }

    /// Recomputes where the notch belongs from the stored record, the current sizes and the display.
    func refreshPlacement() {
        if coordinator.isScreenLocked { cancelGlide() }
        // A pill that is disappearing goes to its new place once nobody can see it.
        guard glideTask == nil, !isDisappearing || coordinator.isScreenLocked else { return }
        if let drag, !coordinator.isScreenLocked {
            dragPill(toCenter: drag.center)
        } else {
            apply(currentWindowLayout())
        }
    }

    /// Follows the Dock after it moved, changed its size or was hidden.
    func displayAreaDidChange(animated: Bool = true) {
        guard notchState == .closed else { return }
        let reaction = NotchPlaceChange.reaction(
            isDisappearing: isDisappearing, isHidden: hideOnClosed,
            isGliding: glideTask != nil, isDragging: drag != nil
        )
        if reaction == .wait { return }
        updateDisplayArea()
        // What the Dock does with its icons may have changed without moving the notch.
        updateDockLayer()
        switch reaction {
        case .wait, .leaveToGlide:
            break
        case .drag:
            refreshPlacement()
        case .jump:
            finishGlide()
            apply(currentWindowLayout(), animated: false)
        case .glide:
            if !animated {
                apply(currentWindowLayout(), animated: false)
            } else if coordinator.isScreenLocked || windowLayout == nil
                || isSamePlace(windowLayout?.closed, currentWindowLayout()?.closed)
            {
                refreshPlacement()
            } else {
                glideToStoredPlace()
            }
        }
    }

    /// In full screen the Dock only comes out for the pointer, as if it hid by itself.
    private var dockHides: Bool { isAnyFullscreen || DockObserver.shared.hidesAutomatically }

    /// An open card, and a pill that can be dragged, stay above the Dock.
    private func updateDockLayer() {
        let isRaised = notchState == .open || closingTask != nil || isInMoveMode
        let screen = isMoved ? NSScreen.screens.first { $0.displayUUID == screenUUID } : nil
        dockLayer.update(
            pill: isRaised ? nil : windowLayout?.closed.frame, area: displayArea, dockHides: dockHides, on: screen
        )
    }

    private func updateDisplayArea() {
        // `NSScreen.screen(withUUID:)` may still have the screen from before the change.
        guard let uuid = screenUUID, let screen = NSScreen.screens.first(where: { $0.displayUUID == uuid }) else {
            displayArea = nil
            return
        }
        displayArea = NotchDisplayArea(
            size: screen.frame.size, visibleFrame: screen.localRect(fromGlobal: screen.visibleFrame),
            dockHides: dockHides,
            dockEnds: DockEndsObserver.shared.ends(onDisplay: uuid), tiles: DockObserver.shared.tiles
        )
    }

    private func currentDisplayArea(on screen: NSScreen) -> NotchDisplayArea {
        if displayArea?.size != screen.frame.size { updateDisplayArea() }
        return displayArea ?? NotchDisplayArea(size: screen.frame.size)
    }

    private func apply(_ layout: NotchWindowLayout?, animated: Bool = true) {
        guard layout != windowLayout else { return }
        withTransaction(\.disablesAnimations, !animated) {
            let wasMoved = isMoved
            windowLayout = layout
            if isMoved != wasMoved {
                closedNotchSize = currentClosedNotchSize()
                physicalNotchSize = currentPhysicalNotchSize()
                if notchState == .closed { notchSize = closedNotchSize }
            }
        }
        updateDockLayer()
        onWindowLayoutChange?()
    }

    /// Closes the notch if needed, glides it back to the top center and forgets its stored place.
    func returnToOrigin() {
        guard isMoved, !isInMoveMode, glideTask == nil, let uuid = screenUUID else { return }
        let wasOpen = notchState == .open
        if wasOpen { close() }
        guard notchState == .closed else { return }
        cancelGlide()
        glideToStoredPlace(delay: wasOpen ? NotchLyricMotion.closeFlightDuration : 0) {
            Defaults[.displayNotchPlacement][uuid] = nil
        }
    }

    /// Glides the closed notch to where the stored record puts it.
    private func glideToStoredPlace(delay: TimeInterval = 0, beforeGliding: @escaping () -> Void = {}) {
        beforeGlide = beforeGliding
        glideTask = Task { @MainActor [weak self] in
            if delay > 0 { try? await Task.sleep(for: .seconds(delay)) }
            guard !Task.isCancelled, let self else { return }
            self.beforeGlide = nil
            beforeGliding()
            let target = self.currentWindowLayout()
            guard let destination = target?.closed ?? self.originPlacement else {
                self.glideTask = nil
                self.refreshPlacement()
                return
            }
            // From the origin there is no layout yet: start from the target's, pinned as at the origin.
            if let start = self.windowLayout ?? target?.pinned(like: nil),
               let screen = self.screenUUID.flatMap({ NSScreen.screen(withUUID: $0) })
            {
                let originWindow = NotchPlacementGeometry.originFrame(
                    displaySize: screen.frame.size, surfaceSize: windowSize
                )
                var gliding = start.gliding(
                    to: destination,
                    windowFrame: target?.windowFrame ?? originWindow
                )
                if !self.isMoved { gliding.windowFrame = gliding.windowFrame.union(originWindow) }
                self.apply(gliding)
                try? await Task.sleep(for: .seconds(NotchLyricMotion.closeFlightDuration))
                guard !Task.isCancelled else { return }
                let settled = gliding.pinned(like: target)
                if settled != gliding {
                    // The surface changes the side it is pinned to without moving: do not animate that.
                    self.apply(settled, animated: false)
                    try? await Task.sleep(for: .milliseconds(20))
                    guard !Task.isCancelled else { return }
                }
            }
            self.glideTask = nil
            if target == nil, destination.frame.minY != 0 {
                // At the origin the view adds the island's vertical offset itself. Swap both at once.
                self.apply(nil, animated: false)
            }
            self.refreshPlacement()
        }
    }

    private func cancelGlide() {
        glideTask?.cancel()
        glideTask = nil
        beforeGlide = nil
    }

    /// Ends a glide that nobody can see any more, without losing what it was started for.
    private func finishGlide() {
        beforeGlide?()
        cancelGlide()
    }

    private var layoutMetrics: NotchLayoutMetrics {
        surfaceMetrics ?? NotchLayoutMetrics(
            fallbackClosedSize: CGSize(
                width: defaultClosedNotchWidth, height: getClosedNotchSize(screenUUID: screenUUID).height
            )
        )
    }

    private func currentWindowLayout() -> NotchWindowLayout? {
        // The lock screen always shows the notch at the origin: elsewhere it could cover the password field.
        guard !coordinator.isScreenLocked,
              let uuid = screenUUID,
              let record = Defaults[.displayNotchPlacement][uuid],
              let screen = NSScreen.screen(withUUID: uuid)
        else { return nil }
        return NotchPlacementGeometry.windowLayout(
            record: record,
            mode: displayMode,
            closedMetrics: layoutMetrics.closed,
            cardMetrics: layoutMetrics.card,
            area: currentDisplayArea(on: screen),
            physicalNotch: screen.localPhysicalNotchRect,
            windowMargin: movedWindowMargin,
            wasOffDock: windowLayout?.closed.dockRelation == .offDock
        )
    }

    // MARK: - Move mode

    var canEnterMoveMode: Bool {
        !coordinator.isScreenLocked
            && !coordinator.helloAnimationRunning
            && !SharingStateManager.shared.preventNotchClose
            && !hideOnClosed
    }

    /// Closes an open card first; the pill can be dragged once that animation has ended.
    func requestMoveMode() {
        guard canEnterMoveMode, !isInMoveMode else { return }
        let wasOpen = notchState == .open
        if wasOpen { close() }
        guard notchState == .closed else { return }
        Task { @MainActor [weak self] in
            if wasOpen { try? await Task.sleep(for: .seconds(NotchLyricMotion.closeFlightDuration)) }
            guard let self, self.canEnterMoveMode, self.notchState == .closed else { return }
            NotchMoveController.shared.begin(self)
        }
    }

    /// Only `NotchMoveController` calls this and the functions below.
    func enterMoveMode() {
        cancelGlide()
        refreshPlacement()
        isInMoveMode = true
        updateDockLayer()
        DockEndsObserver.shared.refresh()
    }

    /// The closed notch at the origin, in display-local coordinates.
    var originPlacement: NotchClosedPlacement? {
        guard let uuid = screenUUID, let screen = NSScreen.screen(withUUID: uuid) else { return nil }
        let silhouette = NotchSilhouette.resolve(isAtOrigin: true, attachedEdge: nil, mode: displayMode)
        let offset = silhouette == .island
            ? DisplayNotchSettings.defaultDynamicIslandTopInset(for: screen)
                + CGFloat(DisplayNotchSettings.tuning(forUUID: uuid).verticalOffset)
            : 0
        return NotchClosedPlacement(
            frame: NotchPlacementGeometry.originFrame(
                displaySize: screen.frame.size,
                surfaceSize: layoutMetrics.closed.outerSize(for: silhouette),
                verticalOffset: offset
            ),
            silhouette: silhouette
        )
    }

    /// The closed notch where it is now, in display-local coordinates.
    var closedPillFrame: CGRect? { windowLayout?.closed.frame ?? originPlacement?.frame }

    /// Moves the pill with the pointer. Returns true when it caught or left a magnetic place, or jumped on
    /// or off the Dock.
    @discardableResult
    func dragPill(toCenter center: CGPoint) -> Bool {
        guard isInMoveMode,
              let screen = screenUUID.flatMap({ NSScreen.screen(withUUID: $0) }),
              let origin = originPlacement
        else { return false }
        // The Dock may have sent the pill on its way before it was grabbed.
        cancelGlide()
        let metrics = layoutMetrics
        let area = currentDisplayArea(on: screen)
        let previous = drag?.update.anchor ?? startAnchor
        let update = NotchPlacementGeometry.dragUpdate(
            center: center, previous: previous, mode: displayMode,
            metrics: metrics.closed, area: area, origin: origin
        )
        drag = (center, update)
        if !isDragging { isDragging = true }
        // Edges do not hold on to an island.
        let jumped = displayMode == .island
            ? (previous == .origin) != (update.anchor == .origin)
            : previous != update.anchor
        // Following the pointer must not lag behind it; only the magnet animates.
        apply(
            update.anchor == .origin ? nil : NotchPlacementGeometry.dragLayout(
                update.placement, cardMetrics: metrics.card,
                area: area, physicalNotch: screen.localPhysicalNotchRect, windowSize: windowSize
            ),
            animated: jumped
        )
        return jumped
    }

    /// How much of a band around the dragged pill would show on the next display.
    func dragOverhang(reach: CGFloat) -> EdgeInsets {
        guard isDragging, let pill = windowLayout?.closed.frame,
              let screen = screenUUID.flatMap({ NSScreen.screen(withUUID: $0) })
        else { return EdgeInsets() }
        let overhang = NotchPlacementGeometry.overhang(around: pill, reach: reach, displaySize: screen.frame.size)
        return EdgeInsets(
            top: overhang.top, leading: overhang.left, bottom: overhang.bottom, trailing: overhang.right
        )
    }

    private var startAnchor: NotchDragAnchor {
        guard let closed = windowLayout?.closed else { return .origin }
        guard let edge = closed.edge else { return .free }
        return closed.dockRelation == .besideDock ? .besideDock(edge) : .edge(edge)
    }

    /// In Notch mode, the edge place a floating pill would go to if it were released now.
    var settlePreview: NotchClosedPlacement? {
        guard let update = drag?.update, let screen = screenUUID.flatMap({ NSScreen.screen(withUUID: $0) }) else {
            return nil
        }
        return NotchPlacementGeometry.settlePreview(
            update, mode: displayMode, metrics: layoutMetrics.closed, area: currentDisplayArea(on: screen),
            physicalNotch: screen.localPhysicalNotchRect
        )
    }

    /// Stores where the pill was dropped.
    func saveDrag() {
        guard let update = drag?.update, let uuid = screenUUID,
              let screen = NSScreen.screen(withUUID: uuid)
        else { return }
        let record = NotchPlacementGeometry.releaseRecord(
            update, mode: displayMode, metrics: layoutMetrics.closed, area: currentDisplayArea(on: screen),
            physicalNotch: screen.localPhysicalNotchRect
        )
        if Defaults[.displayNotchPlacement][uuid] != record { Defaults[.displayNotchPlacement][uuid] = record }
    }

    /// Ends Move mode and puts the pill where the stored record says.
    func leaveMoveMode(animated: Bool) {
        guard isInMoveMode else { return }
        let wasDragged = drag != nil
        drag = nil
        isDragging = false
        isInMoveMode = false
        updateDockLayer()
        let current = windowLayout?.closed
        let target = currentWindowLayout()?.closed
        if animated, wasDragged, notchState == .closed, !coordinator.isScreenLocked, !isSamePlace(current, target) {
            glideToStoredPlace()
        } else {
            refreshPlacement()
        }
    }

    private func isSamePlace(_ a: NotchClosedPlacement?, _ b: NotchClosedPlacement?) -> Bool {
        guard let a, let b else { return a == nil && b == nil }
        return abs(a.frame.midX - b.frame.midX) < 0.5 && abs(a.frame.midY - b.frame.midY) < 0.5
            && a.silhouette == b.silhouette
    }

    /// The window's frame in global coordinates.
    func windowFrame(on screen: NSScreen) -> CGRect {
        screen.globalRect(fromLocal: windowLayout?.windowFrame
            ?? NotchPlacementGeometry.originFrame(displaySize: screen.frame.size, surfaceSize: windowSize))
    }

    /// Where a file drag opens the notch, in global coordinates.
    func dropRegion(on screen: NSScreen) -> CGRect {
        // Below the Dock only the window itself can tell whether a file is on the pill or on the Dock.
        isBelowDock ? .null : screen.globalRect(fromLocal: NotchPlacementGeometry.dropRegion(
            closed: windowLayout?.closed, area: displayArea ?? .init(size: screen.frame.size), openSize: openNotchSize
        ))
    }

    /// Where a moved notch's window takes files, in its own coordinates.
    var windowDropRegion: CGRect? {
        guard let layout = windowLayout, let screen = screenUUID.flatMap({ NSScreen.screen(withUUID: $0) })
        else { return nil }
        return NotchPlacementGeometry.dropRegion(
            closed: layout.closed, area: displayArea ?? .init(size: screen.frame.size), openSize: openNotchSize,
            isBelowDock: isBelowDock
        )
        .intersection(layout.windowFrame)
        .offsetBy(dx: -layout.windowFrame.minX, dy: -layout.windowFrame.minY)
    }

    /// How far the surface is from the top center of the display.
    var surfaceOffset: CGSize { offset(windowLayout?.surfacePin(isOpen: notchState == .open)) }

    /// How far the window is from the top center of the display.
    var windowOffset: CGSize { offset(windowLayout?.windowPin) }

    private func offset(_ pin: CGPoint?) -> CGSize {
        guard let pin, let screen = screenUUID.flatMap({ NSScreen.screen(withUUID: $0) }) else { return .zero }
        return CGSize(width: pin.x - screen.frame.width / 2, height: pin.y)
    }

    func isMouseHovering(position: NSPoint = NSEvent.mouseLocation) -> Bool {
        if let layout = windowLayout, let screen = screenUUID.flatMap({ NSScreen.screen(withUUID: $0) }) {
            return NotchPlacementGeometry.isInsideHoverRegion(
                screen.localPoint(fromGlobal: position), pill: layout.closed.frame, card: layout.open.hoverFrame
            )
        }

        let screenFrame = getScreenFrame(screenUUID)
        if let frame = screenFrame {
            var topOffset: CGFloat = 0
            if let uuid = screenUUID,
               displayMode == .island,
               let screen = NSScreen.screen(withUUID: uuid)
            {
                let defaultInset = DisplayNotchSettings.defaultDynamicIslandTopInset(for: screen)
                let customOffset = CGFloat(DisplayNotchSettings.tuning(forUUID: uuid).verticalOffset)
                topOffset = max(0, defaultInset + customOffset)
            }

            let baseY = frame.maxY - topOffset - notchSize.height
            let baseX = frame.midX - notchSize.width / 2
            
            return position.y >= baseY && position.y <= frame.maxY + 1 && position.x >= baseX && position.x <= baseX + notchSize.width
        }
        
        return false
    }

    func open() {
        guard !isInMoveMode else { return }
        if glideTask != nil {
            cancelGlide()
            refreshPlacement()
        }
        self.physicalNotchSize = currentPhysicalNotchSize()
        self.notchSize = openNotchSize
        self.notchState = .open
        closingTask?.cancel()
        closingTask = nil
        updateDockLayer()
        
        // Force music information update when notch is opened
        MusicManager.shared.forceUpdate()
    }

    func close() {
        // Do not close while a share picker or sharing service is active
        if SharingStateManager.shared.preventNotchClose && !coordinator.isScreenLocked {
            return
        }
        let wasOpen = notchState == .open

        self.notchSize = currentClosedNotchSize()
        self.closedNotchSize = self.notchSize
        self.physicalNotchSize = currentPhysicalNotchSize()
        self.notchState = .closed
        if wasOpen {
            closingTask = Task { @MainActor [weak self] in
                try? await Task.sleep(for: .seconds(NotchLyricMotion.closeFlightDuration))
                guard !Task.isCancelled, let self else { return }
                self.closingTask = nil
                self.updateDockLayer()
            }
            followDockAfterClosing()
        }
        self.isBatteryPopoverActive = false
        self.coordinator.sneakPeek.show = false
        self.edgeAutoOpenActive = false

        // Preserve the last tab when "Remember last tab" is enabled.
        // Otherwise, switch to shelf if it contains files and openShelfByDefault is enabled,
        // or reset to home.
        if coordinator.isScreenLocked {
            coordinator.currentView = .home
        } else if !coordinator.openLastTabByDefault {
            if !ShelfStateViewModel.shared.isEmpty && Defaults[.openShelfByDefault] {
                coordinator.currentView = .shelf
            } else {
                coordinator.currentView = .home
            }
        }
    }

    /// The Dock may have changed while the card was open.
    private func followDockAfterClosing() {
        guard isMoved, glideTask == nil, !coordinator.isScreenLocked else { return }
        updateDisplayArea()
        if isSamePlace(windowLayout?.closed, currentWindowLayout()?.closed) {
            refreshPlacement()
        } else {
            glideToStoredPlace(delay: NotchLyricMotion.closeFlightDuration)
        }
    }

    func closeHello() {
        Task { @MainActor in
            withAnimation(animationLibrary.animation) {
                coordinator.helloAnimationRunning = false
                close()
            }
        }
    }
}
