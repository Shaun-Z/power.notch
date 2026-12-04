//
//  BoringViewCoordinator.swift
//  powerNotch
//
//  Created by Alexander on 2024-11-20.
//

import AppKit
import Combine
import Defaults
import Security
import SwiftUI

enum SneakContentType {
    case brightness
    case volume
    case backlight
    case music
    case mic
    case battery
    case download
}

struct sneakPeek {
    var show: Bool = false
    var type: SneakContentType = .music
    var value: CGFloat = 0
    var icon: String = ""
}

struct SharedSneakPeek: Codable {
    var show: Bool
    var type: String
    var value: String
    var icon: String
}

enum BrowserType {
    case chromium
    case safari
}

struct ExpandedItem {
    var show: Bool = false
    var type: SneakContentType = .battery
    var value: CGFloat = 0
    var browser: BrowserType = .chromium
}

struct HUDAuthorizedBuild: Codable, Equatable, Defaults.Serializable {
    let path: String
    let codeHash: Data

    func replaces(_ previous: Self) -> Bool {
        path == previous.path && codeHash != previous.codeHash
    }

    static func installedAdHocBuild() -> Self? {
#if DEBUG
        return nil
#else
        let bundle = Bundle.main
        guard bundle.bundleIdentifier == "com.powernotch.app" else { return nil }
        let url = bundle.bundleURL.resolvingSymlinksInPath()
        // A translocated launch does not represent an in-place update.
        guard !url.pathComponents.contains("AppTranslocation") else { return nil }

        var code: SecStaticCode?
        var signingInfo: CFDictionary?
        guard SecStaticCodeCreateWithPath(url as CFURL, [], &code) == errSecSuccess,
              let code,
              SecCodeCopySigningInformation(code, SecCSFlags(rawValue: kSecCSSigningInformation), &signingInfo) == errSecSuccess,
              let info = signingInfo as? [String: Any],
              info[kSecCodeInfoCertificates as String] == nil,
              let hash = info[kSecCodeInfoUnique as String] as? Data,
              !hash.isEmpty else { return nil }
        return Self(path: url.path, codeHash: hash)
#endif
    }
}

@MainActor
class BoringViewCoordinator: ObservableObject {
    @Published var isScreenLocked = (CGSessionCopyCurrentDictionary() as? [String: Any])?["CGSSessionScreenIsLocked"] as? Bool ?? false
    static let shared = BoringViewCoordinator()

    @Published var currentView: NotchViews = .home
    @Published var helloAnimationRunning: Bool = false
    private var sneakPeekDispatch: DispatchWorkItem?
    private var expandingViewDispatch: DispatchWorkItem?
    @Published private(set) var hudAccessibilityAuthorized = false
    @Published private(set) var hudAuthorizationResetInProgress = false
    private let hudBuild = HUDAuthorizedBuild.installedAdHocBuild()
    private var hudAuthorizationInitialized = false

    @AppStorage("firstLaunch") var firstLaunch: Bool = true
    @AppStorage("showWhatsNew") var showWhatsNew: Bool = true
    @AppStorage("musicLiveActivityEnabled") var musicLiveActivityEnabled: Bool = true
    @AppStorage("currentMicStatus") var currentMicStatus: Bool = true

    @AppStorage("alwaysShowTabs") var alwaysShowTabs: Bool = true {
        didSet {
            if !alwaysShowTabs {
                openLastTabByDefault = false
                if ShelfStateViewModel.shared.isEmpty || !Defaults[.openShelfByDefault] {
                    currentView = .home
                }
            }
        }
    }

    @AppStorage("openLastTabByDefault") var openLastTabByDefault: Bool = false {
        didSet {
            if openLastTabByDefault {
                alwaysShowTabs = true
            }
        }
    }
    
    @Default(.hudReplacement) var hudReplacement: Bool

    @Published var selectedScreenUUID: String = NSScreen.main?.displayUUID ?? ""

    @Published var optionKeyPressed: Bool = true
    private var accessibilityObserver: Any?
    private var hudReplacementCancellable: AnyCancellable?

    private init() {
        selectedScreenUUID = NSScreen.main?.displayUUID ?? ""
        accessibilityObserver = NotificationCenter.default.addObserver(
            forName: Notification.Name.accessibilityAuthorizationChanged,
            object: nil,
            queue: .main
        ) { [weak self] notification in
            guard let granted = notification.userInfo?["granted"] as? Bool else { return }
            Task { @MainActor in
                self?.applyHUDAuthorization(granted)
            }
        }

        hudReplacementCancellable = Defaults.publisher(.hudReplacement, options: [])
            .sink { [weak self] _ in
                Task { @MainActor in
                    guard let self, self.hudAuthorizationInitialized else { return }
                    self.updateHUDAuthorizationMonitoring()
                    await self.refreshHUDAuthorization()
                }
            }

        Task { @MainActor in
            helloAnimationRunning = firstLaunch
            await initializeHUDAuthorization()
        }
    }

    private func initializeHUDAuthorization() async {
        let granted = await XPCHelperClient.shared.isAccessibilityAuthorized()
        // Consume the previous grant before launching tccutil, including when it fails.
        if let hudBuild, !granted {
            let previous = Defaults[.hudLastAuthorizedBuild]
            Defaults[.hudLastAuthorizedBuild] = nil
            if Defaults[.hudReplacement], let previous, hudBuild.replaces(previous) {
                hudAuthorizationResetInProgress = true
                await XPCHelperClient.shared.resetStaleHUDAuthorization()
                hudAuthorizationResetInProgress = false
            }
        }
        hudAuthorizationInitialized = true
        updateHUDAuthorizationMonitoring()
        await refreshHUDAuthorization()
    }

    func refreshHUDAuthorization() async {
        applyHUDAuthorization(await XPCHelperClient.shared.isAccessibilityAuthorized())
    }

    private func updateHUDAuthorizationMonitoring() {
        if Defaults[.hudReplacement] {
            XPCHelperClient.shared.startMonitoringAccessibilityAuthorization()
        } else {
            XPCHelperClient.shared.stopMonitoringAccessibilityAuthorization()
        }
    }

    private func applyHUDAuthorization(_ granted: Bool) {
        if hudAccessibilityAuthorized != granted { hudAccessibilityAuthorized = granted }
        guard hudAuthorizationInitialized else { return }

        let enabled = Defaults[.hudReplacement]
        if let hudBuild {
            let authorizedBuild = enabled && granted ? hudBuild : nil
            if Defaults[.hudLastAuthorizedBuild] != authorizedBuild {
                Defaults[.hudLastAuthorizedBuild] = authorizedBuild
            }
        }
        guard enabled && granted else {
            MediaKeyInterceptor.shared.stop()
            return
        }
        Task { @MainActor in
            await MediaKeyInterceptor.shared.start()
        }
    }
    
    @objc func sneakPeekEvent(_ notification: Notification) {
        guard let data = (notification.userInfo?["data"] as? Data) ?? notification.userInfo?.values.compactMap({ $0 as? Data }).first else { return }
        let decoder = JSONDecoder()
        if let decodedData = try? decoder.decode(
            SharedSneakPeek.self, from: data)
        {
            let contentType =
                decodedData.type == "brightness"
                ? SneakContentType.brightness
                : decodedData.type == "volume"
                    ? SneakContentType.volume
                    : decodedData.type == "backlight"
                        ? SneakContentType.backlight
                        : decodedData.type == "mic"
                            ? SneakContentType.mic : SneakContentType.brightness

            let formatter = NumberFormatter()
            formatter.locale = Locale(identifier: "en_US_POSIX")
            formatter.numberStyle = .decimal
            let value = CGFloat((formatter.number(from: decodedData.value) ?? 0.0).floatValue)
            let icon = decodedData.icon

            print("Decoded: \(decodedData), Parsed value: \(value)")

            toggleSneakPeek(status: decodedData.show, type: contentType, value: value, icon: icon)

        } else {
            print("Failed to decode JSON data")
        }
    }

    func toggleSneakPeek(
        status: Bool, type: SneakContentType, duration: TimeInterval = 1.5, value: CGFloat = 0,
        icon: String = ""
    ) {
        sneakPeekDuration = duration
        if type != .music {
            // close()
            if !Defaults[.hudReplacement] {
                return
            }
        }
        Task { @MainActor in
            withAnimation(.smooth) {
                self.sneakPeek.show = status
                self.sneakPeek.type = type
                self.sneakPeek.value = value
                self.sneakPeek.icon = icon
            }
        }

        if type == .mic {
            currentMicStatus = value == 1
        }
    }

    private var sneakPeekDuration: TimeInterval = 1.5
    private var sneakPeekTask: Task<Void, Never>?

    // Helper function to manage sneakPeek timer using Swift Concurrency
    private func scheduleSneakPeekHide(after duration: TimeInterval) {
        sneakPeekTask?.cancel()

        sneakPeekTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(duration))
            guard let self = self, !Task.isCancelled else { return }
            await MainActor.run {
                withAnimation {
                    self.toggleSneakPeek(status: false, type: .music)
                    self.sneakPeekDuration = 1.5
                }
            }
        }
    }

    @Published var sneakPeek: sneakPeek = .init() {
        didSet {
            if sneakPeek.show {
                scheduleSneakPeekHide(after: sneakPeekDuration)
            } else {
                sneakPeekTask?.cancel()
            }
        }
    }

    func toggleExpandingView(
        status: Bool,
        type: SneakContentType,
        value: CGFloat = 0,
        browser: BrowserType = .chromium
    ) {
        Task { @MainActor in
            withAnimation(.smooth) {
                self.expandingView.show = status
                self.expandingView.type = type
                self.expandingView.value = value
                self.expandingView.browser = browser
            }
        }
    }

    private var expandingViewTask: Task<Void, Never>?

    @Published var expandingView: ExpandedItem = .init() {
        didSet {
            if expandingView.show {
                expandingViewTask?.cancel()
                let duration: TimeInterval = (expandingView.type == .download ? 2 : 3)
                let currentType = expandingView.type
                expandingViewTask = Task { [weak self] in
                    try? await Task.sleep(for: .seconds(duration))
                    guard let self = self, !Task.isCancelled else { return }
                    self.toggleExpandingView(status: false, type: currentType)
                }
            } else {
                expandingViewTask?.cancel()
            }
        }
    }
    
    func showEmpty() {
        currentView = .home
    }
}
