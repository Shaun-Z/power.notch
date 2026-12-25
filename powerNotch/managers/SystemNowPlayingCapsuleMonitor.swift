//
//  SystemNowPlayingCapsuleMonitor.swift
//  powerNotch
//

import Combine
import CoreFoundation
import Defaults
import Foundation

/// Reports, per screen, whether macOS shows its own Now Playing capsule in that screen's menu bar
/// (macOS 27.3 and later). The decision itself lives in `SystemNowPlayingCapsuleDetection`; this type
/// only gathers the signals:
/// - the OS version and whether music is in its playback window;
/// - the Now Playing switch in System Settings › Menu Bar › Live Activities, read on play, pause,
///   resume and track changes, and polled while duplicates may be hidden;
/// - whether a screen shows a native full-screen Space, with the menu bar auto-hide preferences
///   re-read whenever that changes.
///
/// The two preferences belong to other processes (`com.apple.liveactivitiesd`, `com.apple.controlcenter`
/// and the global domain) and are not public API. They are only read, and a missing or unexpected value
/// leaves the capsule assumed present, so duplicates stay hidden.
@MainActor
final class SystemNowPlayingCapsuleMonitor: ObservableObject {
    static let shared = SystemNowPlayingCapsuleMonitor()

    typealias PreferenceCopier = (_ key: String, _ domain: String) -> Any?

    /// While duplicates may be hidden the Now Playing switch is re-read this often, so turning it off
    /// in System Settings brings the artwork back within 5 seconds. macOS posts no change notification.
    static let authorizationPollInterval: Duration = .seconds(4)

    /// The running system shows the Now Playing capsule (macOS 27.3 or later).
    nonisolated static let systemShowsCapsule = SystemNowPlayingCapsuleDetection.isAtLeast(
        ProcessInfo.processInfo.operatingSystemVersion,
        SystemNowPlayingCapsuleDetection.minimumOSVersion
    )

    @Published private var nowPlayingAuthorization: SystemPreferenceValue = .missing
    @Published private var menuBar: SystemNowPlayingCapsuleDetection.MenuBarPreferences = .unread
    @Published private var fullscreenScreens: [String: Bool] = [:]

    private let osVersion: OperatingSystemVersion
    private let copyPreference: PreferenceCopier
    private var cancellables = Set<AnyCancellable>()
    private var pollTask: Task<Void, Never>?

    init(
        osVersion: OperatingSystemVersion = ProcessInfo.processInfo.operatingSystemVersion,
        copyPreference: @escaping PreferenceCopier = SystemNowPlayingCapsuleMonitor.copySystemPreference
    ) {
        self.osVersion = osVersion
        self.copyPreference = copyPreference
        // Before macOS 27.3 the answer is always `.absent`; nothing to read or observe.
        guard SystemNowPlayingCapsuleDetection.isAtLeast(osVersion, SystemNowPlayingCapsuleDetection.minimumOSVersion)
        else { return }
        refreshNowPlayingAuthorization()
        refreshMenuBarPreferences()
        observe()
    }

    deinit {
        pollTask?.cancel()
    }

    func capsuleState(forScreenUUID screenUUID: String?) -> SystemNowPlayingCapsuleState {
        SystemNowPlayingCapsuleDetection.state(for: signals(forScreenUUID: screenUUID))
    }

    private func signals(forScreenUUID screenUUID: String?) -> SystemNowPlayingCapsuleDetection.Signals {
        let music = MusicManager.shared
        return SystemNowPlayingCapsuleDetection.Signals(
            osVersion: osVersion,
            isInPlaybackWindow: music.isPlaying || !music.isPlayerIdle,
            nowPlayingAuthorization: nowPlayingAuthorization,
            isScreenFullscreen: screenUUID.flatMap { fullscreenScreens[$0] } ?? false,
            menuBar: menuBar
        )
    }

    private func observe() {
        FullscreenMediaDetector.shared.$anyFullscreenStatus
            .removeDuplicates()
            .receive(on: RunLoop.main)
            .sink { [weak self] status in
                guard let self else { return }
                // Menu bar preference changes take effect the next time a screen enters or leaves full screen.
                self.refreshMenuBarPreferences()
                self.fullscreenScreens = status
            }
            .store(in: &cancellables)

        let music = MusicManager.shared

        // Playback starts, pauses or resumes.
        music.$isPlaying
            .removeDuplicates()
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in self?.refreshNowPlayingAuthorization() }
            .store(in: &cancellables)

        // The track changes.
        Publishers.CombineLatest(music.$songTitle, music.$artistName)
            .map { "\($0)\u{1F}\($1)" }
            .removeDuplicates()
            .dropFirst()
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in self?.refreshNowPlayingAuthorization() }
            .store(in: &cancellables)

        // Poll only while duplicates may be hidden: the setting is on and music is in its playback window.
        Publishers.CombineLatest3(
            music.$isPlaying,
            music.$isPlayerIdle,
            Defaults.publisher(.hideNowPlayingDuplicatesInNotch).map(\.newValue)
        )
        .map { isPlaying, isPlayerIdle, hidesDuplicates in hidesDuplicates && (isPlaying || !isPlayerIdle) }
        .removeDuplicates()
        .receive(on: RunLoop.main)
        .sink { [weak self] shouldPoll in self?.setPolling(shouldPoll) }
        .store(in: &cancellables)
    }

    private func setPolling(_ shouldPoll: Bool) {
        pollTask?.cancel()
        pollTask = nil
        guard shouldPoll else { return }
        pollTask = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: Self.authorizationPollInterval)
                guard !Task.isCancelled else { return }
                self?.refreshNowPlayingAuthorization()
            }
        }
    }

    private func refreshNowPlayingAuthorization() {
        let value = SystemNowPlayingCapsuleDetection.readNowPlayingAuthorization(using: copyPreference)
        if value != nowPlayingAuthorization {
            nowPlayingAuthorization = value
        }
    }

    private func refreshMenuBarPreferences() {
        let value = SystemNowPlayingCapsuleDetection.readMenuBarPreferences(using: copyPreference)
        if value != menuBar {
            menuBar = value
        }
    }

    /// Reads another process's preference. Returns `nil` when the key is missing or cannot be read.
    nonisolated static func copySystemPreference(_ key: String, _ domain: String) -> Any? {
        let applicationID = domain as CFString
        // Another process writes these values; drop any cached copy before reading.
        CFPreferencesAppSynchronize(applicationID)
        return CFPreferencesCopyAppValue(key as CFString, applicationID)
    }
}
