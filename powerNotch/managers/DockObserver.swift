import AppKit

/// Asks the window server where the Dock is and listens for changes. It needs no permission.
///
/// The functions are private and looked up at run time. On a macOS version where they have not been
/// checked, or when one of them is missing or fails, every display reports `.unknown`.
@MainActor
final class DockObserver: NSObject {
    static let shared = DockObserver()

    /// Called after the Dock moved, changed its size, or was shown or hidden.
    var onChange: (() -> Void)?

    /// Whether the Dock hides by itself, from its own preferences. Unreadable counts as no.
    private(set) var hidesAutomatically = false

    /// The size of icons under the pointer, or `nil` while the Dock does not enlarge them.
    private(set) var magnifiedIconSize: CGFloat?
    /// The Dock's edge from its preferences. Missing until the user has chosen one.
    private(set) var preferredEdge: NotchEdge?

    private static let autohideKey = "autohide", magnificationKey = "magnification"
    private static let iconSizeKey = "largesize", orientationKey = "orientation"
    private let dockDefaults = UserDefaults(suiteName: "com.apple.dock")

    private typealias MainConnection = @convention(c) () -> Int32
    private typealias GetDockRect = @convention(c) (
        Int32, UnsafeMutablePointer<CGRect>, UnsafeMutablePointer<Int32>, UnsafeMutablePointer<Int32>
    ) -> Int32
    private typealias NotifyProc = @convention(c) (UInt32, UnsafeRawPointer?, Int, UnsafeMutableRawPointer?) -> Void
    private typealias RegisterNotifyProc = @convention(c) (Int32, NotifyProc, UInt32, UnsafeMutableRawPointer?) -> Int32

    /// The Dock was restarted, and the Dock's rect changed.
    private static let events: [UInt32] = [1200, 1201]

    private var connection: Int32 = 0
    private var getDockRect: GetDockRect?
    /// In global coordinates with the origin at the top left of the main display.
    private var report: Report?
    private var trust = DockTrust(agrees: false)
    private var isReadDue = false
    /// Notices that belong together arrive within this many seconds.
    private static let noticeWindow = 0.02

    private struct Report: Equatable {
        var rect: CGRect
        var orientation: Int32
    }

    private override init() {
        super.init()
        // The Dock's rect can change before the preference does, so that has to be watched as well.
        for key in [Self.autohideKey, Self.magnificationKey, Self.iconSizeKey, Self.orientationKey] {
            dockDefaults?.addObserver(self, forKeyPath: key, options: [], context: nil)
        }
        setUpDockQuery()
        read()
        readPreferences()
        // While the Dock hides itself, neither number is used until it stops.
        trust = DockTrust(agrees: !hidesAutomatically && agreesWithVisibleFrames)
    }

    nonisolated override func observeValue(
        forKeyPath keyPath: String?, of object: Any?, change: [NSKeyValueChangeKey: Any]?, context: UnsafeMutableRawPointer?
    ) {
        DispatchQueue.main.async { DockObserver.shared.noticeDidArrive() }
    }

    private func setUpDockQuery() {
        #if DEBUG
        // For trying what the other macOS versions do: launch with `-ignoreDockQuery YES`.
        if UserDefaults.standard.bool(forKey: "ignoreDockQuery") { return }
        #endif
        let version = ProcessInfo.processInfo.operatingSystemVersion
        guard DockQuerySupport.isVerified(major: version.majorVersion, minor: version.minorVersion),
              let handle = dlopen("/System/Library/PrivateFrameworks/SkyLight.framework/Versions/A/SkyLight", RTLD_LAZY),
              let mainConnection = dlsym(handle, "SLSMainConnectionID"),
              let getDockRect = dlsym(handle, "SLSGetDockRectWithOrientation")
        else { return }
        connection = unsafeBitCast(mainConnection, to: MainConnection.self)()
        self.getDockRect = unsafeBitCast(getDockRect, to: GetDockRect.self)
        if let register = dlsym(handle, "SLSRegisterConnectionNotifyProc") {
            // The event carries the new rect too. Reading it again keeps one way in.
            let notify: NotifyProc = { _, _, _, _ in
                DispatchQueue.main.async { DockObserver.shared.noticeDidArrive() }
            }
            for event in Self.events {
                _ = unsafeBitCast(register, to: RegisterNotifyProc.self)(connection, notify, event, nil)
            }
        }
    }

    /// Reads the Dock again after the displays or their visible frames changed.
    func refresh() {
        if read() { compareLater(trust.dockDidChange()) }
        readPreferences()
        guard !hidesAutomatically else { return trust.suspend() }
        if let check = trust.displaysDidChange(agrees: agreesWithVisibleFrames) { compareLater(check) }
    }

    /// After its size was changed the Dock sends two notices, a few milliseconds apart, and the first rect is
    /// not the final one. The notch would go to each of them in turn.
    private func noticeDidArrive() {
        guard !isReadDue else { return }
        isReadDue = true
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.noticeWindow) { [weak self] in
            self?.isReadDue = false
            self?.dockDidChange()
        }
    }

    private func dockDidChange() {
        let hasMoved = read(), hasNewPreferences = readPreferences()
        if hasMoved { compareLater(trust.dockDidChange()) }
        if hasMoved || hasNewPreferences { onChange?() }
    }

    /// What does not say anything about where the Dock is now.
    @discardableResult
    private func readPreferences() -> Bool {
        let old = (magnifiedIconSize, preferredEdge)
        magnifiedIconSize = dockDefaults?.bool(forKey: Self.magnificationKey) == true
            ? (dockDefaults?.object(forKey: Self.iconSizeKey) as? NSNumber).map { CGFloat($0.doubleValue) }
                ?? DockLayering.largestIcon
            : nil
        preferredEdge = switch dockDefaults?.string(forKey: Self.orientationKey) {
        case "bottom": .bottom
        case "left": .left
        case "right": .right
        default: nil
        }
        return old != (magnifiedIconSize, preferredEdge)
    }

    @discardableResult
    private func read() -> Bool {
        let old = (report, hidesAutomatically)
        hidesAutomatically = dockDefaults?.bool(forKey: Self.autohideKey) ?? false
        report = queryDock()
        return old != (report, hidesAutomatically)
    }

    private func queryDock() -> Report? {
        guard let getDockRect else { return nil }
        // More room than the function fills today, so that a later version which writes more cannot do harm.
        let room = 256
        let buffer = UnsafeMutableRawPointer.allocate(byteCount: 3 * room, alignment: 16)
        defer { buffer.deallocate() }
        buffer.initializeMemory(as: UInt8.self, repeating: 0, count: 3 * room)
        let rect = buffer.bindMemory(to: CGRect.self, capacity: 1)
        let reason = (buffer + room).bindMemory(to: Int32.self, capacity: 1)
        let orientation = (buffer + 2 * room).bindMemory(to: Int32.self, capacity: 1)
        guard getDockRect(connection, rect, reason, orientation) == 0 else { return nil }
        return Report(rect: rect.pointee, orientation: orientation.pointee)
    }

    private var agreesWithVisibleFrames: Bool {
        NSScreen.screens.allSatisfy {
            reportedState(on: $0).agrees(
                withVisibleFrame: $0.localRect(fromGlobal: $0.visibleFrame), displaySize: $0.frame.size
            )
        }
    }

    private func compareLater(_ check: DockTrust.Check) {
        DispatchQueue.main.asyncAfter(deadline: .now() + DockTrust.settlingTime) { [weak self] in
            guard let self, check == trust.pending else { return }
            guard !hidesAutomatically else { return trust.suspend() }
            let wasTrusted = trust.isTrusted
            trust.settled(check, agrees: agreesWithVisibleFrames)
            if trust.isTrusted != wasTrusted { onChange?() }
        }
    }

    func state(on screen: NSScreen) -> DockState {
        trust.isTrusted ? reportedState(on: screen) : .unknown
    }

    private func reportedState(on screen: NSScreen) -> DockState {
        guard let report,
              let number = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber
        else { return .unknown }
        if DockPanel.isHidden(reported: report.rect, orientation: report.orientation) { return .absent }
        let display = CGDisplayBounds(CGDirectDisplayID(number.uint32Value))
        // The Dock is on one display only.
        let center = CGPoint(x: report.rect.midX, y: report.rect.midY)
        let isElsewhere = NSScreen.screens.contains { other in
            guard other != screen,
                  let id = other.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber
            else { return false }
            return CGDisplayBounds(CGDirectDisplayID(id.uint32Value)).contains(center)
        }
        if isElsewhere { return .absent }
        return DockPanel.state(
            reported: report.rect.offsetBy(dx: -display.minX, dy: -display.minY),
            orientation: report.orientation, displaySize: display.size
        )
    }
}
