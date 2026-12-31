import AppKit
import ApplicationServices
import Combine
import os

/// Finds out where the Dock ends along its edge. Only apps with Accessibility access can read that. Without it
/// the ends stay unknown: this never asks for access.
@MainActor
final class DockEndsObserver {
    static let shared = DockEndsObserver()

    /// Called after the ends changed. The parameter is `false` when the notch should not be seen moving.
    var onChange: ((_ animated: Bool) -> Void)?

    private static let logger = Logger(subsystem: "com.powernotch.app", category: "dock-ends")
    /// Right after launch the notch appears in its place at once.
    private static let launchPeriod: TimeInterval = 1

    private let reader = DockListReader()
    private var tracker = DockEndsTracker()
    private var series: Task<Void, Never>?
    private var pointerMonitors: [Any] = []
    private var cancellables: Set<AnyCancellable> = []
    private var startTime: TimeInterval = 0
    private var lastLogEntry = ""

    private struct Context {
        var place: DockEndsTracker.Place
        var area: NotchDisplayArea
        var edge: NotchEdge
        var screen: NSScreen

        var thickness: CGFloat { area.insets[edge] }
    }

    private init() {}

    func start() {
        guard cancellables.isEmpty else { return }
        startTime = Self.now
        let workspace = NSWorkspace.shared.notificationCenter
        let occasions = [
            workspace.publisher(for: NSWorkspace.didLaunchApplicationNotification),
            workspace.publisher(for: NSWorkspace.didTerminateApplicationNotification),
            workspace.publisher(for: NSWorkspace.didWakeNotification),
            NotificationCenter.default.publisher(for: .accessibilityAuthorizationChanged),
        ]
        Publishers.MergeMany(occasions)
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in self?.refresh() }
            .store(in: &cancellables)
        BoringViewCoordinator.shared.$isScreenLocked
            .dropFirst()
            .removeDuplicates()
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in self?.refresh() }
            .store(in: &cancellables)
        FullscreenMediaDetector.shared.$anyFullscreenStatus
            .dropFirst()
            .removeDuplicates()
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in self?.refresh() }
            .store(in: &cancellables)
        refresh()
    }

    /// The Dock's ends on a display, or `nil` when it is on another one or they are not known.
    func ends(onDisplay uuid: String?) -> ClosedRange<CGFloat>? {
        tracker.place?.display == uuid ? tracker.ends : nil
    }

    /// Call after the Dock may have moved, before anything is placed on it.
    func placeDidChange() {
        guard let context = context() else { return }
        tracker.update(place: context.place, thickness: context.thickness, now: Self.now)
    }

    /// Reads the ends now and again a little later. A new occasion starts over.
    func refresh() {
        series?.cancel()
        series = nil
        stopWaitingForPointer()
        placeDidChange()
        guard AXIsProcessTrusted() else {
            change(problem: "no access") { $0.forget() }
            return
        }
        // While the Dock hides, or behind a full-screen app, nothing rests on it. A locked screen has no Dock.
        guard context() != nil, !BoringViewCoordinator.shared.isScreenLocked else { return }
        tracker.begin(now: Self.now)
        series = Task { @MainActor [weak self] in
            while await self?.readOnce() == true {
                try? await Task.sleep(for: .seconds(DockEndsTracker.interval))
                if Task.isCancelled { return }
            }
        }
    }

    /// - Returns: whether to read again.
    private func readOnce() async -> Bool {
        guard !waitsForPointer() else { return false }
        let reading = await reader.read()
        // The Dock may have changed, and the pointer may have come to it, in the meantime.
        guard !Task.isCancelled, let context = context(), context.place == tracker.place, !waitsForPointer() else {
            return false
        }
        var goesOn = false
        switch reading {
        case .success(let global):
            // Accessibility counts from the top of the first display.
            let top = NSScreen.screens.first?.frame.maxY ?? 0
            let rect = context.screen.localRect(fromGlobal: CGRect(
                x: global.minX, y: top - global.maxY, width: global.width, height: global.height
            ))
            let ends = DockRect.ends(of: rect, in: context.area, tiles: DockObserver.shared.tiles)
            let problem: String? = if case .failure(let reason) = ends { "\(reason.rawValue) \(rect)" } else { nil }
            change(problem: problem) { goesOn = $0.take(ends, now: Self.now) }
        case .failure(let error):
            change(problem: "error \(error.code)") { goesOn = $0.take(nil, now: Self.now) }
        }
        return goesOn
    }

    private func change(problem: String?, _ update: (inout DockEndsTracker) -> Void) {
        let old = tracker.ends
        update(&tracker)
        log(problem: problem)
        if tracker.ends != old { onChange?(old != nil || Self.now - startTime >= Self.launchPeriod) }
    }

    /// The display that shows the Dock.
    private func context() -> Context? {
        let isHiding = DockObserver.shared.hidesAutomatically
        for screen in NSScreen.screens {
            guard let uuid = screen.displayUUID,
                  FullscreenMediaDetector.shared.anyFullscreenStatus[uuid] != true
            else { continue }
            let area = NotchDisplayArea(
                size: screen.frame.size, visibleFrame: screen.localRect(fromGlobal: screen.visibleFrame), dockHides: isHiding
            )
            guard let edge = area.dockEdge else { continue }
            return Context(place: .init(display: uuid, size: area.size, edge: edge), area: area, edge: edge, screen: screen)
        }
        return nil
    }

    private static var now: TimeInterval { ProcessInfo.processInfo.systemUptime }

    private func log(problem: String?) {
        guard let context = context() else { return }
        let ends = tracker.ends.map { "\($0.lowerBound)...\($0.upperBound)" } ?? "unknown"
        let minimum = DockObserver.shared.tiles?.minimumLength(thickness: context.thickness)
        let entry = "ends=\(ends) edge=\(context.edge.rawValue) thickness=\(context.thickness) "
            + "minimum=\(minimum.map { "\($0)" } ?? "unknown") problem=\(problem ?? "none")"
        guard entry != lastLogEntry else { return }
        lastLogEntry = entry
        Self.logger.notice("\(entry, privacy: .public)")
    }

    // MARK: - Enlarged icons

    /// Icons under the pointer make the Dock longer for a moment. Then the ends are read after it has left.
    private func waitsForPointer() -> Bool {
        guard isPointerOnDock(isWaiting: !pointerMonitors.isEmpty) else { return false }
        guard pointerMonitors.isEmpty else { return true }
        let events: NSEvent.EventTypeMask = [.mouseMoved, .leftMouseDragged]
        let elsewhere = NSEvent.addGlobalMonitorForEvents(matching: events) { [weak self] _ in
            MainActor.assumeIsolated { self?.pointerDidMove() }
        }
        let own = NSEvent.addLocalMonitorForEvents(matching: events) { [weak self] event in
            MainActor.assumeIsolated { self?.pointerDidMove() }
            return event
        }
        pointerMonitors = [elsewhere, own].compactMap { $0 }
        return true
    }

    private func pointerDidMove() {
        guard !pointerMonitors.isEmpty, !isPointerOnDock(isWaiting: true) else { return }
        stopWaitingForPointer()
        series = Task { @MainActor [weak self] in
            // The Dock gets shorter again.
            try? await Task.sleep(for: .seconds(DockEndsTracker.interval))
            if !Task.isCancelled { self?.refresh() }
        }
    }

    private func stopWaitingForPointer() {
        pointerMonitors.forEach(NSEvent.removeMonitor)
        pointerMonitors = []
    }

    private func isPointerOnDock(isWaiting: Bool) -> Bool {
        guard let iconSize = DockObserver.shared.magnifiedIconSize, let context = context() else { return false }
        let zones = DockLayering.magnificationZones(area: context.area, edge: context.edge, iconSize: iconSize)
        return (isWaiting ? zones.icons : zones.dock).insetBy(dx: -1, dy: -1)
            .contains(context.screen.localPoint(fromGlobal: NSEvent.mouseLocation))
    }
}

/// Asks the Dock for the rect of its list of icons, in global coordinates counted from the top.
///
/// The questions go to another process and can take until the timeout, so they stay off the main thread. The
/// system does not document from which threads they may be asked. All of them, and everything they return, stay
/// on one serial queue; only numbers leave it.
private final class DockListReader: Sendable {
    struct Failure: Error {
        var code: Int32
    }

    private static let timeout: Float = 0.1
    private let queue = DispatchQueue(label: "com.powernotch.app.dock-ends", qos: .userInitiated)

    func read() async -> Result<CGRect, Failure> {
        let dock = NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.dock").first
        guard let pid = dock?.processIdentifier else { return .failure(Failure(code: AXError.invalidUIElement.rawValue)) }
        return await withCheckedContinuation { continuation in
            queue.async { continuation.resume(returning: Result { try Self.listFrame(pid: pid) }.mapError {
                $0 as? Failure ?? Failure(code: AXError.failure.rawValue)
            }) }
        }
    }

    private static func listFrame(pid: pid_t) throws -> CGRect {
        let children = try value(kAXChildrenAttribute, of: AXUIElementCreateApplication(pid)) as? [AXUIElement] ?? []
        for child in children where try value(kAXRoleAttribute, of: child) as? String == kAXListRole {
            var origin = CGPoint.zero, size = CGSize.zero
            let position = try value(kAXPositionAttribute, of: child), extent = try value(kAXSizeAttribute, of: child)
            guard CFGetTypeID(position) == AXValueGetTypeID(), CFGetTypeID(extent) == AXValueGetTypeID(),
                  AXValueGetValue(position as! AXValue, .cgPoint, &origin),
                  AXValueGetValue(extent as! AXValue, .cgSize, &size)
            else { throw Failure(code: AXError.failure.rawValue) }
            return CGRect(origin: origin, size: size)
        }
        throw Failure(code: AXError.noValue.rawValue)
    }

    private static func value(_ attribute: String, of element: AXUIElement) throws -> CFTypeRef {
        // The timeout only counts for this very object.
        AXUIElementSetMessagingTimeout(element, timeout)
        var value: CFTypeRef?
        let error = AXUIElementCopyAttributeValue(element, attribute as CFString, &value)
        guard error == .success, let value else { throw Failure(code: error.rawValue) }
        return value
    }
}
