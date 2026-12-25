//
//  SystemNowPlayingCapsuleMonitor.swift
//  powerNotch
//

import Combine
import Foundation

/// Reports, per screen, whether macOS shows its own Now Playing capsule in that screen's menu bar
/// (macOS 27.3 and later). The decision itself lives in `SystemNowPlayingCapsuleDetection`; this type
/// only gathers the signals.
///
/// Only the OS version is a confirmed signal today, so every screen gets the same answer. Signals that
/// vary by screen or over time (the system Now Playing setting, a hidden menu bar in full screen, the
/// playback source) are added to `signals(forScreenUUID:)` and published through `objectWillChange`.
@MainActor
final class SystemNowPlayingCapsuleMonitor: ObservableObject {
    static let shared = SystemNowPlayingCapsuleMonitor()

    private let osVersion: OperatingSystemVersion

    init(osVersion: OperatingSystemVersion = ProcessInfo.processInfo.operatingSystemVersion) {
        self.osVersion = osVersion
    }

    func capsuleState(forScreenUUID screenUUID: String?) -> SystemNowPlayingCapsuleState {
        SystemNowPlayingCapsuleDetection.state(for: signals(forScreenUUID: screenUUID))
    }

    private func signals(forScreenUUID screenUUID: String?) -> SystemNowPlayingCapsuleDetection.Signals {
        SystemNowPlayingCapsuleDetection.Signals(osVersion: osVersion)
    }
}
