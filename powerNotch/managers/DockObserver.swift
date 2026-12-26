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
    private var report: (rect: CGRect, orientation: Int32)?

    private override init() {
        super.init()
        // The Dock's rect can change before the preference does, so that has to be watched as well.
        dockDefaults?.addObserver(self, forKeyPath: Self.autohideKey, options: [], context: nil)
        setUpDockQuery()
        refresh()
    }

    nonisolated override func observeValue(
        forKeyPath keyPath: String?, of object: Any?, change: [NSKeyValueChangeKey: Any]?, context: UnsafeMutableRawPointer?
    ) {
        DispatchQueue.main.async { DockObserver.shared.refresh(notifying: true) }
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
                DispatchQueue.main.async { DockObserver.shared.refresh(notifying: true) }
            }
            for event in Self.events {
                _ = unsafeBitCast(register, to: RegisterNotifyProc.self)(connection, notify, event, nil)
            }
        }
    }

    /// Reads the Dock again, for example after the displays changed.
    func refresh() { refresh(notifying: false) }

    private func refresh(notifying: Bool) {
        let old = report, wasHiding = hidesAutomatically
        hidesAutomatically = dockDefaults?.bool(forKey: Self.autohideKey) ?? false
        defer {
            if notifying, old?.rect != report?.rect || old?.orientation != report?.orientation || wasHiding != hidesAutomatically {
                onChange?()
            }
        }
        guard let getDockRect else { return }
        var rect = CGRect.null, reason: Int32 = 0, orientation: Int32 = 0
        let status = getDockRect(connection, &rect, &reason, &orientation)
        report = status == 0 ? (rect, orientation) : nil
    }

    func state(on screen: NSScreen) -> DockState {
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
