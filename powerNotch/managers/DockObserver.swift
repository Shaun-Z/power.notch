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

    private static let autohideKey = "autohide"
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
    private var trust = DockTrust()
    private var comparison: Task<Void, Never>?

    private struct Report: Equatable {
        var rect: CGRect
        var orientation: Int32
    }

    private override init() {
        super.init()
        // The Dock's rect can change before the preference does, so that has to be watched as well.
        dockDefaults?.addObserver(self, forKeyPath: Self.autohideKey, options: [], context: nil)
        setUpDockQuery()
        read()
        compare(isFinal: true)
    }

    nonisolated override func observeValue(
        forKeyPath keyPath: String?, of object: Any?, change: [NSKeyValueChangeKey: Any]?, context: UnsafeMutableRawPointer?
    ) {
        DispatchQueue.main.async { DockObserver.shared.dockDidChange() }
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
                DispatchQueue.main.async { DockObserver.shared.dockDidChange() }
            }
            for event in Self.events {
                _ = unsafeBitCast(register, to: RegisterNotifyProc.self)(connection, notify, event, nil)
            }
        }
    }

    /// Reads the Dock again after the displays or their visible frames changed.
    func refresh() {
        read()
        compare(isFinal: false)
    }

    /// The visible frame follows the Dock's own notice a little later. A Dock that was right until now is
    /// followed at once and compared afterwards.
    private func dockDidChange() {
        guard read() else { return }
        compareLater()
        onChange?()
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
        let rect = (buffer + 0).assumingMemoryBound(to: CGRect.self)
        let reason = (buffer + room).assumingMemoryBound(to: Int32.self)
        let orientation = (buffer + 2 * room).assumingMemoryBound(to: Int32.self)
        guard getDockRect(connection, rect, reason, orientation) == 0 else { return nil }
        return Report(rect: rect.pointee, orientation: orientation.pointee)
    }

    /// Compares the report with the public visible frames.
    private func compare(isFinal: Bool) {
        // Neither number is used while the Dock hides itself.
        guard !hidesAutomatically else { return }
        let agrees = NSScreen.screens.allSatisfy {
            reportedState(on: $0).agrees(
                withVisibleFrame: $0.localRect(fromGlobal: $0.visibleFrame), displaySize: $0.frame.size
            )
        }
        if trust.compared(agrees: agrees, isFinal: isFinal), comparison == nil { compareLater() }
        if agrees || isFinal {
            comparison?.cancel()
            comparison = nil
        }
    }

    private func compareLater() {
        comparison?.cancel()
        comparison = Task { [weak self] in
            try? await Task.sleep(for: .seconds(DockTrust.settlingTime))
            guard !Task.isCancelled, let self else { return }
            let wasTrusted = trust.isTrusted
            compare(isFinal: true)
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
