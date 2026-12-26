import AppKit
import Defaults

/// Asks the window server where the Dock is and listens for changes. It needs no permission.
///
/// The functions are private. Where they may not be used, or when one of them is missing or fails, every
/// display reports `.unknown`.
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

    /// Reads the Dock again at this pace where nothing private tells of its changes.
    private static let readInterval = 2.0

    private var query: DockQuery?
    /// False where the system's private notices are not used.
    private var hasNotices = false
    private var report: DockQuery.Reply?
    /// The displays on which a notch is on the Dock.
    private var followers: Set<String> = []
    private var displaysAreAsleep = false
    private var readTimer: Timer?
    private var trust = DockTrust(agrees: false)
    private var isReadDue = false
    /// Notices that belong together arrive within this many seconds.
    private static let noticeWindow = 0.02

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
        let version = ProcessInfo.processInfo.operatingSystemVersion
        var support = DockQuerySupport.support(major: version.majorVersion, minor: version.minorVersion)
        #if DEBUG
        // For trying what the other macOS versions do: launch with `-ignoreDockQuery YES` or `-tryDockQuery YES`.
        if UserDefaults.standard.bool(forKey: "ignoreDockQuery") { return }
        if UserDefaults.standard.bool(forKey: "tryDockQuery"), support == .verified { support = .afterTrial }
        #endif
        switch support {
        case .unsupported: return
        case .verified:
            query = DockQuery()
            hasNotices = true
            // The event carries the new rect too. Reading it again keeps one way in.
            query?.registerForChanges { _, _, _, _ in
                DispatchQueue.main.async { DockObserver.shared.noticeDidArrive() }
            }
        case .afterTrial:
            observeDisplaySleep()
            let system = Self.systemBuild, app = Self.appVersion
            switch Defaults[.dockQueryTrial]?.result(system: system, app: app) {
            case true?: query = DockQuery()
            case false?: return
            case nil: Task { await tryDockQuery(system: system, app: app) }
            }
        }
    }

    /// Lets the helper make the call once. Until it has, the app does not.
    private func tryDockQuery(system: String, app: String) async {
        let answer = await XPCHelperClient.shared.tryDockQuery()
        let displays = NSScreen.screens.compactMap(Self.bounds)
        let passed = DockQueryTrial.passes(answer, displays: displays)
        NSLog("Dock query trial: \(passed.map { $0 ? "passed" : "failed" } ?? "no answer")")
        guard let passed else { return }
        Defaults[.dockQueryTrial] = DockQueryTrial(system: system, app: app, passed: passed)
        guard passed else { return }
        query = DockQuery()
        dockDidChange()
    }

    private static var systemBuild: String {
        var size = 0
        guard sysctlbyname("kern.osversion", nil, &size, nil, 0) == 0, size > 0 else { return "" }
        var build = [CChar](repeating: 0, count: size)
        guard sysctlbyname("kern.osversion", &build, &size, nil, 0) == 0 else { return "" }
        return String(cString: build)
    }

    private static var appVersion: String {
        let info = Bundle.main.infoDictionary
        return "\(info?["CFBundleShortVersionString"] ?? "") (\(info?["CFBundleVersion"] ?? ""))"
    }

    // MARK: - Without private notices

    /// The public notice may not come when only the Dock's length changes, so it is read now and then while a
    /// notch is on it.
    func follow(on uuid: String, _ isOnDock: Bool) {
        if isOnDock { followers.insert(uuid) } else { followers.remove(uuid) }
        updateReadTimer()
    }

    /// For the start of a drag.
    func readWithoutNotice() {
        if query != nil, !hasNotices { dockDidChange() }
    }

    private func updateReadTimer() {
        let isNeeded = query != nil && !hasNotices && !followers.isEmpty && !displaysAreAsleep && !hidesAutomatically
        guard isNeeded != (readTimer != nil) else { return }
        readTimer?.invalidate()
        readTimer = nil
        guard isNeeded else { return }
        let timer = Timer(timeInterval: Self.readInterval, repeats: true) { _ in
            MainActor.assumeIsolated { DockObserver.shared.dockDidChange() }
        }
        timer.tolerance = Self.readInterval / 4
        RunLoop.main.add(timer, forMode: .common)
        readTimer = timer
        // The Dock may have changed while nobody looked. The caller is still busy with its own layout.
        DispatchQueue.main.async { DockObserver.shared.dockDidChange() }
    }

    private func observeDisplaySleep() {
        let center = NSWorkspace.shared.notificationCenter
        for (name, isAsleep) in [(NSWorkspace.screensDidSleepNotification, true), (NSWorkspace.screensDidWakeNotification, false)] {
            center.addObserver(forName: name, object: nil, queue: .main) { _ in
                MainActor.assumeIsolated {
                    DockObserver.shared.displaysAreAsleep = isAsleep
                    DockObserver.shared.updateReadTimer()
                }
            }
        }
    }

    // MARK: - Reading

    /// Reads the Dock again after the displays or their visible frames changed.
    func refresh() {
        if read() { compareLater(trust.dockDidChange()) }
        readPreferences()
        updateReadTimer()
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
        updateReadTimer()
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
        report = query?.read()
        return old != (report, hidesAutomatically)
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

    /// In the coordinates of the reports.
    private static func bounds(of screen: NSScreen) -> CGRect? {
        (screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)
            .map { CGDisplayBounds(CGDirectDisplayID($0.uint32Value)) }
    }

    private func reportedState(on screen: NSScreen) -> DockState {
        guard let report, let display = Self.bounds(of: screen) else { return .unknown }
        if DockPanel.isHidden(reported: report.rect, orientation: report.orientation) { return .absent }
        // The Dock is on one display only.
        let center = CGPoint(x: report.rect.midX, y: report.rect.midY)
        let isElsewhere = NSScreen.screens.contains { other in
            other != screen && Self.bounds(of: other)?.contains(center) == true
        }
        if isElsewhere { return .absent }
        return DockPanel.state(
            reported: report.rect.offsetBy(dx: -display.minX, dy: -display.minY),
            orientation: report.orientation, displaySize: display.size
        )
    }
}
