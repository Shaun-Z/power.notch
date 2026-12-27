import AppKit

enum NotchPlaybackPolicy {
    enum Feature { case rim, lyrics, slider }

    static let rimFrameInterval: TimeInterval = 1.0 / 18.0
    static let sliderFrameInterval: TimeInterval = 1

    static func frameInterval(
        isPlaying: Bool, isVisible: Bool, isScreenLocked: Bool, notchOpen: Bool, feature: Feature
    ) -> TimeInterval? {
        guard isPlaying, isVisible, !isScreenLocked else { return nil }
        switch feature {
        case .rim: return rimFrameInterval
        case .lyrics: return 0.1
        case .slider: return notchOpen ? sliderFrameInterval : nil
        }
    }

    /// - Parameter isOn: the Edge Light setting.
    static func showsEdgeLight(isOn: Bool, isPlaying: Bool, isVisible: Bool, isScreenLocked: Bool) -> Bool {
        isOn && frameInterval(
            isPlaying: isPlaying, isVisible: isVisible, isScreenLocked: isScreenLocked, notchOpen: false, feature: .rim
        ) != nil
    }
}

enum NotchLyricColor {
    enum Style: String {
        case systemDefault = "default"
        case albumArt
        case custom
    }

    static func resolve(style: Style, customData: Data?, albumColor: NSColor, fallbackColor: NSColor) -> NSColor {
        switch style {
        case .systemDefault: return .white
        case .albumArt: return albumColor
        case .custom:
            guard let customData else { return fallbackColor }
            return (try? NSKeyedUnarchiver.unarchivedObject(ofClass: NSColor.self, from: customData)) ?? fallbackColor
        }
    }
}
