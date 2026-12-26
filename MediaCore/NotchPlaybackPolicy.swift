import AppKit

enum NotchPlaybackPolicy {
    enum Feature { case rim, lyrics, slider }

    static let rimFrameInterval: TimeInterval = 1.0 / 18.0
    static let sliderFrameInterval: TimeInterval = 1

    /// - Parameter isOn: playback for the lyrics and the slider, the Edge Light setting for the rim.
    static func frameInterval(
        isOn: Bool, isVisible: Bool, isScreenLocked: Bool, notchOpen: Bool, feature: Feature
    ) -> TimeInterval? {
        guard isOn, isVisible, !isScreenLocked else { return nil }
        switch feature {
        case .rim: return rimFrameInterval
        case .lyrics: return 0.1
        case .slider: return notchOpen ? sliderFrameInterval : nil
        }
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
