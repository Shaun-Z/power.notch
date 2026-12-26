import AppKit

/// Decides whether a moved notch's window is below the Dock's, and watches the pointer when that depends on it.
@MainActor
final class NotchDockLayer {
    static let normalLevel = NSWindow.Level.mainMenu + 3
    /// Still above the windows of other apps. The window's private Space does not have to change for this.
    static let levelBelowDock = NSWindow.Level(rawValue: Int(CGWindowLevelForKey(.dockWindow)) - 1)

    private(set) var isBelowDock = false {
        didSet { if isBelowDock != oldValue { onChange(isBelowDock) } }
    }

    private let onChange: (Bool) -> Void
    private var magnification: DockLayering.Magnification?
    private var screen: NSScreen?
    private var monitors: [Any] = []

    init(onChange: @escaping (Bool) -> Void) { self.onChange = onChange }

    deinit { monitors.forEach(NSEvent.removeMonitor) }

    /// - Parameter pill: the closed notch in display-local coordinates, or `nil` while the notch has to be above
    ///   the Dock: at the origin, open, or in Move mode.
    func update(pill: CGRect?, area: NotchDisplayArea?, dockHides: Bool, on screen: NSScreen?) {
        self.screen = screen
        magnification = nil
        guard let pill, let area, let screen else { return settle(false) }

        let menuBarHeight = max(DisplayNotchSettings.menuBarHeight(for: screen), NSStatusBar.system.thickness)
        let dock = DockObserver.shared
        if dockHides {
            settle(DockLayering.isBelowHidingDock(
                pill: pill, displaySize: area.size, menuBarHeight: menuBarHeight, dockEdge: dock.preferredEdge
            ))
        } else if let iconSize = dock.magnifiedIconSize,
                  let magnification = DockLayering.Magnification(
                      pill: pill, area: area, iconSize: iconSize, menuBarHeight: menuBarHeight
                  )
        {
            self.magnification = magnification
            installMonitors()
            pointerDidMove()
        } else {
            settle(false)
        }
    }

    private func settle(_ isBelow: Bool) {
        monitors.forEach(NSEvent.removeMonitor)
        monitors = []
        isBelowDock = isBelow
    }

    private func pointerDidMove() {
        guard let magnification, let screen else { return }
        let pointer = screen.localPoint(fromGlobal: NSEvent.mouseLocation)
        isBelowDock = magnification.isBelow(pointer: pointer, wasBelow: isBelowDock)
    }

    private func installMonitors() {
        guard monitors.isEmpty else { return }
        // Files can be dragged to the Dock as well.
        let events: NSEvent.EventTypeMask = [.mouseMoved, .leftMouseDragged]
        let elsewhere = NSEvent.addGlobalMonitorForEvents(matching: events) { [weak self] _ in
            MainActor.assumeIsolated { self?.pointerDidMove() }
        }
        let own = NSEvent.addLocalMonitorForEvents(matching: events) { [weak self] event in
            MainActor.assumeIsolated { self?.pointerDidMove() }
            return event
        }
        monitors = [elsewhere, own].compactMap { $0 }
    }
}
