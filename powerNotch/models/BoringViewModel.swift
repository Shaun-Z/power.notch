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
    
    /// Set while the notch is somewhere else than its original place at the top center.
    @Published private(set) var windowLayout: NotchWindowLayout?
    /// Called after `windowLayout` changed, in the same run loop turn, so that the window and its
    /// content move in one frame.
    var onWindowLayoutChange: (() -> Void)?
    private var surfaceMetrics: NotchLayoutMetrics?
    private var returnToOriginTask: Task<Void, Never>?

    var isMoved: Bool { windowLayout != nil }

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
        refreshPlacement()

        Defaults.publisher(.displayNotchPlacement, options: [])
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in self?.refreshPlacement() }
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
            .sink { [weak self] shouldHide in
                withAnimation(.smooth) {
                    self?.hideOnClosed = shouldHide
                }
            }
            .store(in: &cancellables)

        // Track native fullscreen Space status on this display regardless of hideNotchOption
        Publishers.CombineLatest(screenPublisher, detector.$anyFullscreenStatus.removeDuplicates())
            .map { screenUUID, anyFullscreenStatus in
                anyFullscreenStatus[screenUUID] ?? false
            }
            .removeDuplicates()
            .receive(on: RunLoop.main)
            .sink { [weak self] isFullscreen in
                withAnimation(.smooth) {
                    self?.isAnyFullscreen = isFullscreen
                }
            }
            .store(in: &cancellables)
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
        if coordinator.isScreenLocked { cancelReturnToOrigin() }
        guard returnToOriginTask == nil else { return }
        let layout = currentWindowLayout()
        guard layout != windowLayout else { return }
        let wasMoved = isMoved
        windowLayout = layout
        if isMoved != wasMoved {
            closedNotchSize = currentClosedNotchSize()
            physicalNotchSize = currentPhysicalNotchSize()
            if notchState == .closed { notchSize = closedNotchSize }
        }
        onWindowLayoutChange?()
    }

    /// Closes the notch if needed, glides it back to the top center and forgets its stored place.
    func returnToOrigin() {
        guard isMoved, returnToOriginTask == nil, let uuid = screenUUID else { return }
        let wasOpen = notchState == .open
        if wasOpen { close() }
        guard notchState == .closed else { return }

        returnToOriginTask = Task { @MainActor [weak self] in
            if wasOpen {
                try? await Task.sleep(for: .seconds(NotchLyricMotion.closeFlightDuration))
            }
            guard !Task.isCancelled, let self else { return }
            Defaults[.displayNotchPlacement][uuid] = nil
            if let layout = self.windowLayout, let screen = NSScreen.screen(withUUID: uuid) {
                let returning = layout.returning(
                    toOrigin: NotchPlacementGeometry.originFrame(
                        displaySize: screen.frame.size, surfaceSize: layout.closed.frame.size
                    ),
                    windowFrame: NotchPlacementGeometry.originFrame(
                        displaySize: screen.frame.size, surfaceSize: windowSize
                    )
                )
                self.windowLayout = returning
                self.onWindowLayoutChange?()
                try? await Task.sleep(for: .seconds(NotchLyricMotion.closeFlightDuration))
                guard !Task.isCancelled else { return }
                if returning.surfacePin(isOpen: false) != .init(x: screen.frame.width / 2, y: 0) {
                    // The surface changes the side it is pinned to without moving: do not animate that.
                    var pinnedToTop = returning
                    pinnedToTop.closed.edge = nil
                    pinnedToTop.open.growth = .down
                    withTransaction(\.disablesAnimations, true) { self.windowLayout = pinnedToTop }
                    self.onWindowLayoutChange?()
                    try? await Task.sleep(for: .milliseconds(20))
                    guard !Task.isCancelled else { return }
                }
            }
            self.returnToOriginTask = nil
            self.refreshPlacement()
        }
    }

    private func cancelReturnToOrigin() {
        returnToOriginTask?.cancel()
        returnToOriginTask = nil
    }

    private func currentWindowLayout() -> NotchWindowLayout? {
        // The lock screen always shows the notch at the origin: elsewhere it could cover the password field.
        guard !coordinator.isScreenLocked,
              let uuid = screenUUID,
              let record = Defaults[.displayNotchPlacement][uuid],
              let screen = NSScreen.screen(withUUID: uuid)
        else { return nil }
        let metrics = surfaceMetrics ?? NotchLayoutMetrics(
            fallbackClosedSize: CGSize(
                width: defaultClosedNotchWidth, height: getClosedNotchSize(screenUUID: uuid).height
            )
        )
        return NotchPlacementGeometry.windowLayout(
            record: record,
            mode: .island,
            closedMetrics: metrics.closed,
            cardMetrics: metrics.card,
            area: NotchDisplayArea(size: screen.frame.size),
            physicalNotch: screen.localPhysicalNotchRect,
            windowMargin: movedWindowMargin
        )
    }

    /// The window's frame in global coordinates.
    func windowFrame(on screen: NSScreen) -> CGRect {
        screen.globalRect(fromLocal: windowLayout?.windowFrame
            ?? NotchPlacementGeometry.originFrame(displaySize: screen.frame.size, surfaceSize: windowSize))
    }

    /// Where a file drag opens the notch, in global coordinates.
    func dropRegion(on screen: NSScreen) -> CGRect {
        screen.globalRect(fromLocal: NotchPlacementGeometry.dropRegion(
            pill: windowLayout?.closed.frame, displaySize: screen.frame.size, openSize: openNotchSize
        ))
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
                screen.localPoint(fromGlobal: position), pill: layout.closed.frame, card: layout.open.cardFrame
            )
        }

        let screenFrame = getScreenFrame(screenUUID)
        if let frame = screenFrame {
            var topOffset: CGFloat = 0
            if let uuid = screenUUID,
               DisplayNotchSettings.usesDynamicIsland(forUUID: uuid),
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
        if returnToOriginTask != nil {
            cancelReturnToOrigin()
            refreshPlacement()
        }
        self.physicalNotchSize = currentPhysicalNotchSize()
        self.notchSize = openNotchSize
        self.notchState = .open
        
        // Force music information update when notch is opened
        MusicManager.shared.forceUpdate()
    }

    func close() {
        // Do not close while a share picker or sharing service is active
        if SharingStateManager.shared.preventNotchClose && !coordinator.isScreenLocked {
            return
        }

        self.notchSize = currentClosedNotchSize()
        self.closedNotchSize = self.notchSize
        self.physicalNotchSize = currentPhysicalNotchSize()
        self.notchState = .closed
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

    func closeHello() {
        Task { @MainActor in
            withAnimation(animationLibrary.animation) {
                coordinator.helloAnimationRunning = false
                close()
            }
        }
    }
}
