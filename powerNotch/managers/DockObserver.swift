import AppKit

/// Reads the Dock's own preferences and watches them. Where the Dock is comes from the public visible frame.
@MainActor
final class DockObserver: NSObject {
    static let shared = DockObserver()

    /// Called after one of the preferences below changed.
    var onChange: (() -> Void)?

    /// Whether the Dock hides by itself. Unreadable counts as no.
    private(set) var hidesAutomatically = false
    /// The size of icons under the pointer, or `nil` while the Dock does not enlarge them.
    private(set) var magnifiedIconSize: CGFloat?
    /// The Dock's edge. Missing until the user has chosen one.
    private(set) var preferredEdge: NotchEdge?
    /// What is always in the Dock, or `nil` when that cannot be read.
    private(set) var tiles: DockTiles?

    private static let domain = "com.apple.dock"
    private static let autohideKey = "autohide", magnificationKey = "magnification"
    private static let iconSizeKey = "largesize", orientationKey = "orientation"
    private static let tileSizeKey = "tilesize", appsKey = "persistent-apps", othersKey = "persistent-others"
    private static let onlyRunningAppsKey = "static-only"
    private let dockDefaults = UserDefaults(suiteName: domain)

    private override init() {
        super.init()
        for key in [
            Self.autohideKey, Self.magnificationKey, Self.iconSizeKey, Self.orientationKey,
            Self.tileSizeKey, Self.appsKey, Self.othersKey, Self.onlyRunningAppsKey,
        ] {
            dockDefaults?.addObserver(self, forKeyPath: key, options: [], context: nil)
        }
        read()
    }

    nonisolated override func observeValue(
        forKeyPath keyPath: String?, of object: Any?, change: [NSKeyValueChangeKey: Any]?, context: UnsafeMutableRawPointer?
    ) {
        DispatchQueue.main.async {
            let observer = DockObserver.shared
            if observer.read() { observer.onChange?() }
        }
    }

    /// - Returns: whether anything is different now.
    @discardableResult
    func read() -> Bool {
        let old = (hidesAutomatically, magnifiedIconSize, preferredEdge, tiles)
        hidesAutomatically = dockDefaults?.bool(forKey: Self.autohideKey) ?? false
        // A Dock that never enlarged its icons has no value for it. Without any values, assume that it does.
        let isMagnified = dockDefaults?.object(forKey: Self.magnificationKey) != nil
            ? dockDefaults?.bool(forKey: Self.magnificationKey) == true
            : UserDefaults.standard.persistentDomain(forName: Self.domain) == nil
        magnifiedIconSize = isMagnified
            ? (dockDefaults?.object(forKey: Self.iconSizeKey) as? NSNumber).map { CGFloat($0.doubleValue) }
                ?? DockLayering.largestIcon
            : nil
        preferredEdge = switch dockDefaults?.string(forKey: Self.orientationKey) {
        case "bottom": .bottom
        case "left": .left
        case "right": .right
        default: nil
        }
        // Such a Dock leaves out the apps the user keeps in it while they are not running.
        tiles = dockDefaults?.bool(forKey: Self.onlyRunningAppsKey) == true ? nil : DockTiles(
            apps: tileKinds(Self.appsKey), others: tileKinds(Self.othersKey),
            preferredIconSize: (dockDefaults?.object(forKey: Self.tileSizeKey) as? NSNumber).map { CGFloat($0.doubleValue) }
        )
        return old != (hidesAutomatically, magnifiedIconSize, preferredEdge, tiles)
    }

    /// Only what kind of tile each one is.
    private func tileKinds(_ key: String) -> [String?]? {
        (dockDefaults?.array(forKey: key) as? [[String: Any]])?.map { $0["tile-type"] as? String }
    }
}
