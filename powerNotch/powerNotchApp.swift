//
//  powerNotchApp.swift
//  powerNotchApp
//
//  Created by Harsh Vardhan  Goswami  on 02/08/24.
//

import AVFoundation
import Combine
import Defaults
import KeyboardShortcuts
import Sparkle
import SwiftUI

private var isRunningForXcodePreviews: Bool {
    let env = ProcessInfo.processInfo.environment
    return env["XCODE_RUNNING_FOR_PREVIEWS"] == "1"
        || env["XCODE_RUNNING_FOR_PLAYGROUNDS"] == "1"
}

@main
struct DynamicNotchApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) var appDelegate
    @Default(.menubarIcon) var showMenuBarIcon
    @Environment(\.openWindow) var openWindow

    let updaterController: SPUStandardUpdaterController?

    init() {
        if isRunningForXcodePreviews {
            updaterController = nil
            return
        }
        LiquidGlassAppearance.configure()
        let controller = SPUStandardUpdaterController(
            startingUpdater: true, updaterDelegate: nil, userDriverDelegate: nil)
        updaterController = controller

        // Initialize the settings window controller with the updater controller
        SettingsWindowController.shared.setUpdaterController(controller)
    }

    var body: some Scene {
        MenuBarExtra("powerNotch", image: "MenuBarIcon", isInserted: isRunningForXcodePreviews ? .constant(false) : $showMenuBarIcon) {
            Button("Settings") {
                DispatchQueue.main.async {
                    SettingsWindowController.shared.showWindow()
                }
            }
            .keyboardShortcut(KeyEquivalent(","), modifiers: .command)
            if let updaterController {
                CheckForUpdatesView(updater: updaterController.updater)
            }
            Divider()
            Button("Restart powerNotch") {
                ApplicationRelauncher.restart()
            }
            Button("Quit", role: .destructive) {
                NSApplication.shared.terminate(self)
            }
            .keyboardShortcut(KeyEquivalent("Q"), modifiers: .command)
        }
    }
}

@MainActor
class AppDelegate: NSObject, NSApplicationDelegate {
    var statusItem: NSStatusItem?
    var windows: [String: NSWindow] = [:] // UUID -> NSWindow
    var viewModels: [String: BoringViewModel] = [:] // UUID -> BoringViewModel
    private lazy var coordinator = BoringViewCoordinator.shared
    private lazy var quickShareService = QuickShareService.shared
    var whatsNewWindow: NSWindow?
    var timer: Timer?
    var closeNotchTask: Task<Void, Never>?
    private var previousScreens: [NSScreen]?
    private var onboardingWindowController: NSWindowController?
    private var screenLockedObserver: Any?
    private var screenUnlockedObserver: Any?
    private var isScreenLocked: Bool = false
    private var windowScreenDidChangeObservers: [String: Any] = [:]
    private var dragDetectors: [String: DragDetector] = [:] // UUID -> DragDetector

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        return false
    }

    func applicationWillTerminate(_ notification: Notification) {
        guard !isRunningForXcodePreviews else { return }
        LiquidGlassAppearance.stop()
        NotificationCenter.default.removeObserver(self)
        if let observer = screenLockedObserver {
            DistributedNotificationCenter.default().removeObserver(observer)
            screenLockedObserver = nil
        }
        if let observer = screenUnlockedObserver {
            DistributedNotificationCenter.default().removeObserver(observer)
            screenUnlockedObserver = nil
        }
        MusicManager.shared.destroy()
        cleanupDragDetectors()
        cleanupWindows()
        XPCHelperClient.shared.stopMonitoringAccessibilityAuthorization()
    }

    @MainActor
    func onScreenLocked(_ notification: Notification) {
        isScreenLocked = true
        coordinator.isScreenLocked = true
        coordinator.currentView = .home
        closeNotchTask?.cancel()
        NotchMoveController.shared.end(animated: false)
        viewModels.values.forEach {
            $0.close()
            $0.refreshPlacement()
        }
        WebcamManager.shared.stopSession()
        SettingsWindowController.shared.closeWindow()
        cleanupDragDetectors()
        if !Defaults[.showOnLockScreen] {
            cleanupWindows()
        } else {
            enableSkyLightOnAllWindows()
        }
    }

    @MainActor
    func onScreenUnlocked(_ notification: Notification) {
        isScreenLocked = false
        coordinator.isScreenLocked = false
        viewModels.values.forEach { $0.refreshPlacement() }
        setupDragDetectors()
        if !Defaults[.showOnLockScreen] {
            adjustWindowPosition(changeAlpha: true)
        } else {
            disableSkyLightOnAllWindows()
        }
    }
    
    @MainActor
    private func enableSkyLightOnAllWindows() {
        windows.values.forEach { window in
            if let skyWindow = window as? PowerNotchSkyLightWindow {
                skyWindow.enableSkyLight()
            }
        }
    }
    
    @MainActor
    private func disableSkyLightOnAllWindows() {
        // Delay disabling SkyLight to avoid flicker during unlock transition
        Task {
            try? await Task.sleep(for: .milliseconds(150))
            await MainActor.run {
                self.windows.values.forEach { window in
                    if let skyWindow = window as? PowerNotchSkyLightWindow {
                        skyWindow.disableSkyLight()
                    }
                }
            }
        }
    }

    private func removeWindow(forUUID uuid: String) {
        if let viewModel = viewModels[uuid] { NotchMoveController.shared.cancel(for: viewModel) }
        if let window = windows.removeValue(forKey: uuid) {
            window.close()
            NotchSpaceManager.shared.notchSpace.windows.remove(window)
        }
        if let observer = windowScreenDidChangeObservers.removeValue(forKey: uuid) {
            NotificationCenter.default.removeObserver(observer)
        }
        viewModels.removeValue(forKey: uuid)
    }

    private func cleanupWindows() {
        for uuid in Array(windows.keys) {
            removeWindow(forUUID: uuid)
        }
        for observer in windowScreenDidChangeObservers.values {
            NotificationCenter.default.removeObserver(observer)
        }
        windowScreenDidChangeObservers.removeAll()
        viewModels.removeAll()
    }

    private func cleanupDragDetectors() {
        dragDetectors.values.forEach { detector in
            detector.stopMonitoring()
        }
        dragDetectors.removeAll()
    }

    private func setupDragDetectors() {
        guard !isScreenLocked else { return }
        cleanupDragDetectors()

        guard Defaults[.expandedDragDetection] else { return }

        for screen in DisplayNotchSettings.enabledScreens() {
            setupDragDetectorForScreen(screen)
        }
    }

    private func setupDragDetectorForScreen(_ screen: NSScreen) {
        guard let uuid = screen.displayUUID else { return }
        
        // At the origin this is where an open notch would be; elsewhere it hugs the closed notch.
        let notchRegion = viewModels[uuid]?.dropRegion(on: screen)
            ?? screen.globalRect(fromLocal: NotchPlacementGeometry.dropRegion(
                closed: nil, area: .init(size: screen.frame.size), openSize: openNotchSize
            ))

        let detector = DragDetector(notchRegion: notchRegion)
        
        detector.onDragEntersNotchRegion = { [weak self] in
            Task { @MainActor in
                self?.handleDragEntersNotchRegion(onScreen: screen)
            }
        }
        
        dragDetectors[uuid] = detector
        detector.startMonitoring()
    }

    private func handleDragEntersNotchRegion(onScreen screen: NSScreen) {
        guard !isScreenLocked else { return }
        guard let uuid = screen.displayUUID, let viewModel = viewModels[uuid], !viewModel.isInMoveMode else { return }
        viewModel.open()
        coordinator.currentView = .shelf
    }

    private func createPowerNotchWindow(for screen: NSScreen, with viewModel: BoringViewModel) -> NSWindow {
        let rect = NSRect(x: 0, y: 0, width: windowSize.width, height: windowSize.height)
        let styleMask: NSWindow.StyleMask = [.borderless, .nonactivatingPanel, .utilityWindow, .hudWindow]
        
        let window = PowerNotchSkyLightWindow(contentRect: rect, styleMask: styleMask, backing: .buffered, defer: false)
        
        // Enable SkyLight only when screen is locked
        if isScreenLocked {
            window.enableSkyLight()
        } else {
            window.disableSkyLight()
        }

        window.contentView = NSHostingView(
            rootView: ContentView()
                .environmentObject(viewModel)
        )

        viewModel.onWindowLayoutChange = { [weak self, weak window, weak viewModel] in
            guard let self, let window, let viewModel,
                  let uuid = viewModel.screenUUID,
                  let screen = NSScreen.screen(withUUID: uuid)
            else { return }
            self.positionWindow(window, on: screen, with: viewModel)
            self.dragDetectors[uuid]?.notchRegion = viewModel.dropRegion(on: screen)
        }

        let updateLevel = { [weak self, weak window, weak viewModel] in
            guard let window, let viewModel else { return }
            window.level = viewModel.isBelowDock ? NotchDockLayer.levelBelowDock : NotchDockLayer.normalLevel
            self?.updateDropRegion(of: viewModel)
        }
        viewModel.onDockLayerChange = updateLevel
        updateLevel()

        window.orderFrontRegardless()
        NotchSpaceManager.shared.notchSpace.windows.insert(window)

        // Observe when the window's screen changes so we can update drag detectors
        if let uuid = screen.displayUUID {
            if let oldObserver = windowScreenDidChangeObservers.removeValue(forKey: uuid) {
                NotificationCenter.default.removeObserver(oldObserver)
            }
            windowScreenDidChangeObservers[uuid] = NotificationCenter.default.addObserver(
                forName: NSWindow.didChangeScreenNotification,
                object: window,
                queue: .main) { [weak self] _ in
                    Task { @MainActor in
                        self?.setupDragDetectors()
                    }
            }
        }
        return window
    }

    @MainActor
    private func positionWindow(
        _ window: NSWindow, on screen: NSScreen, with viewModel: BoringViewModel, changeAlpha: Bool = false
    ) {
        if changeAlpha {
            window.alphaValue = 0
        }

        window.setFrame(viewModel.windowFrame(on: screen), display: false)
        window.alphaValue = 1
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        guard !isRunningForXcodePreviews else { return }
        Task.detached(priority: .utility) {
            AIUsageWidgetExtensionLifecycle.reconcileBeforeReload()
        }
        _ = quickShareService
        isScreenLocked = coordinator.isScreenLocked

        NotificationCenter.default.addObserver(
            self,
            selector: #selector(screenConfigurationDidChange),
            name: NSApplication.didChangeScreenParametersNotification,
            object: nil
        )

        NotificationCenter.default.addObserver(
            forName: Notification.Name.displayNotchVisibilityChanged, object: nil, queue: nil
        ) { [weak self] _ in
            Task { @MainActor in
                self?.adjustWindowPosition(changeAlpha: true)
                self?.setupDragDetectors()
            }
        }

        NotificationCenter.default.addObserver(
            forName: Notification.Name.expandedDragDetectionChanged, object: nil, queue: nil
        ) { [weak self] _ in
            Task { @MainActor in
                self?.setupDragDetectors()
            }
        }

        // Use closure-based observers for DistributedNotificationCenter and keep tokens for removal
        screenLockedObserver = DistributedNotificationCenter.default().addObserver(
            forName: NSNotification.Name(rawValue: "com.apple.screenIsLocked"),
            object: nil, queue: .main) { [weak self] notification in
                Task { @MainActor in
                    self?.onScreenLocked(notification)
                }
        }

        screenUnlockedObserver = DistributedNotificationCenter.default().addObserver(
            forName: NSNotification.Name(rawValue: "com.apple.screenIsUnlocked"),
            object: nil, queue: .main) { [weak self] notification in
                Task { @MainActor in
                    self?.onScreenUnlocked(notification)
                }
        }

        KeyboardShortcuts.onKeyDown(for: .toggleSneakPeek) { [weak self] in
            guard let self = self else { return }
            if Defaults[.sneakPeekStyles] == .inline {
                let newStatus = !self.coordinator.expandingView.show
                self.coordinator.toggleExpandingView(status: newStatus, type: .music)
            } else {
                self.coordinator.toggleSneakPeek(
                    status: !self.coordinator.sneakPeek.show,
                    type: .music,
                    duration: 3.0
                )
            }
        }

        KeyboardShortcuts.onKeyDown(for: .toggleNotchOpen) { [weak self] in
            Task { [weak self] in
                guard let self = self else { return }

                let mouseLocation = NSEvent.mouseLocation

                var targetViewModel: BoringViewModel?
                for screen in NSScreen.screens {
                    if screen.frame.contains(mouseLocation),
                       let uuid = screen.displayUUID,
                       let screenViewModel = self.viewModels[uuid]
                    {
                        targetViewModel = screenViewModel
                        break
                    }
                }

                if targetViewModel == nil {
                    targetViewModel = self.viewModels[self.coordinator.selectedScreenUUID]
                        ?? self.viewModels.values.first
                }

                guard let viewModel = targetViewModel, !viewModel.isInMoveMode else { return }

                self.closeNotchTask?.cancel()
                self.closeNotchTask = nil

                switch viewModel.notchState {
                case .closed:
                    await MainActor.run {
                        viewModel.open()
                    }

                    let task = Task { [weak viewModel] in
                        do {
                            try await Task.sleep(for: .seconds(3))
                            await MainActor.run {
                                viewModel?.close()
                            }
                        } catch { }
                    }
                    self.closeNotchTask = task
                case .open:
                    await MainActor.run {
                        viewModel.close()
                    }
                }
            }
        }

        adjustWindowPosition(changeAlpha: true)
        setupDragDetectors()

        if coordinator.firstLaunch {
            DispatchQueue.main.async {
                self.showOnboardingWindow()
            }
            playWelcomeSound()
        } else if MusicManager.shared.isNowPlayingDeprecated
            && Defaults[.mediaController] == .nowPlaying
        {
            DispatchQueue.main.async {
                self.showOnboardingWindow(step: .musicPermission)
            }
        }

        previousScreens = NSScreen.screens
        DockObserver.shared.onChange = { [weak self] in
            self?.dockDidChange()
            DockEndsObserver.shared.refresh()
        }
        DockEndsObserver.shared.onChange = { [weak self] animated in self?.dockDidChange(animated: animated) }
        DockEndsObserver.shared.start()
    }

    func playWelcomeSound() {
        let audioPlayer = AudioPlayer()
        audioPlayer.play(fileName: "boring", fileExtension: "m4a")
    }

    func deviceHasNotch() -> Bool {
        if #available(macOS 12.0, *) {
            for screen in NSScreen.screens {
                if screen.safeAreaInsets.top > 0 {
                    return true
                }
            }
        }
        return false
    }

    private func dockDidChange(animated: Bool = true) {
        DockEndsObserver.shared.placeDidChange()
        viewModels.values.forEach {
            $0.displayAreaDidChange(animated: animated)
            // The Dock can change without moving the notch.
            updateDropRegion(of: $0)
        }
    }

    private func updateDropRegion(of viewModel: BoringViewModel) {
        guard let uuid = viewModel.screenUUID, let screen = NSScreen.screen(withUUID: uuid) else { return }
        dragDetectors[uuid]?.notchRegion = viewModel.dropRegion(on: screen)
    }

    private func frames(of screens: [NSScreen]) -> [String: CGRect] {
        Dictionary(screens.compactMap { screen in screen.displayUUID.map { ($0, screen.frame) } }) { first, _ in first }
    }

    @objc func screenConfigurationDidChange() {
        DockObserver.shared.read()
        let currentScreens = NSScreen.screens

        let screensChanged =
            currentScreens.count != previousScreens?.count
            // By display, so that two displays of the same size trading places count as well.
            || frames(of: currentScreens) != frames(of: previousScreens ?? [])
            || Set(currentScreens.map { $0.frame }) != Set(previousScreens?.map { $0.frame } ?? [])

        previousScreens = currentScreens

        if !screensChanged {
            // The Dock changes the space it reserves with the same notification.
            dockDidChange()
            DockEndsObserver.shared.refresh()
        } else {
            NotchMoveController.shared.end(animated: false)
            DispatchQueue.main.async { [weak self] in
                self?.cleanupWindows()
                self?.adjustWindowPosition()
                self?.setupDragDetectors()
                DockEndsObserver.shared.refresh()
            }
        }
    }

    @objc func adjustWindowPosition(changeAlpha: Bool = false) {
        if isScreenLocked && !Defaults[.showOnLockScreen] {
            cleanupWindows()
            return
        }

        let targetScreens = DisplayNotchSettings.enabledScreens()
        let targetUUIDs = Set(targetScreens.compactMap { $0.displayUUID })

        // Remove windows for screens that are disabled or no longer connected
        for uuid in Array(windows.keys) where !targetUUIDs.contains(uuid) {
            removeWindow(forUUID: uuid)
        }

        // Create or update windows for every enabled display
        for screen in targetScreens {
            guard let uuid = screen.displayUUID else { continue }
            let isNewWindow = windows[uuid] == nil

            if isNewWindow {
                let viewModel = BoringViewModel(screenUUID: uuid)
                let window = createPowerNotchWindow(for: screen, with: viewModel)

                windows[uuid] = window
                viewModels[uuid] = viewModel
            }

            if let window = windows[uuid], let viewModel = viewModels[uuid] {
                viewModel.refreshPlacement()
                positionWindow(window, on: screen, with: viewModel, changeAlpha: isNewWindow && changeAlpha)
                dragDetectors[uuid]?.notchRegion = viewModel.dropRegion(on: screen)

                if viewModel.notchState == .closed {
                    viewModel.close()
                }
            }
        }

        if let mainUUID = NSScreen.main?.displayUUID, targetUUIDs.contains(mainUUID) {
            coordinator.selectedScreenUUID = mainUUID
        } else if let firstEnabledUUID = targetScreens.first?.displayUUID {
            coordinator.selectedScreenUUID = firstEnabledUUID
        } else {
            coordinator.selectedScreenUUID = ""
        }
    }

    @objc func togglePopover(_ sender: Any?) {
        let anyVisible = windows.values.contains(where: { $0.isVisible })
        for window in windows.values {
            if anyVisible {
                window.orderOut(nil)
            } else {
                window.orderFrontRegardless()
            }
        }
    }

    @objc func showMenu() {
        statusItem?.menu?.popUp(positioning: nil, at: NSEvent.mouseLocation, in: nil)
    }

    @objc func quitAction() {
        NSApplication.shared.terminate(self)
    }

    private func showOnboardingWindow(step: OnboardingStep = .welcome) {
        if onboardingWindowController == nil {
            let window = NSWindow(
                contentRect: NSRect(x: 0, y: 0, width: 400, height: 600),
                styleMask: [.titled, .fullSizeContentView],
                backing: .buffered,
                defer: false
            )
            window.center()
            window.title = "Onboarding"
            window.titlebarAppearsTransparent = true
            window.titleVisibility = .hidden
            window.contentView = NSHostingView(
                rootView: OnboardingView(
                    step: step,
                    onFinish: {
                        window.orderOut(nil)
//                        NSApp.setActivationPolicy(.accessory)
                        window.close()
                        NSApp.deactivate()
                    },
                    onOpenSettings: {
                        window.close()
                        SettingsWindowController.shared.showWindow()
                    }
                ))
            window.isRestorable = false
            window.identifier = NSUserInterfaceItemIdentifier("OnboardingWindow")

            onboardingWindowController = NSWindowController(window: window)
        }

//        NSApp.setActivationPolicy(.regular)
        NSApp.activate(ignoringOtherApps: true)
        onboardingWindowController?.window?.makeKeyAndOrderFront(nil)
        onboardingWindowController?.window?.orderFrontRegardless()
    }
}

extension Notification.Name {
    static let expandedDragDetectionChanged = Notification.Name("expandedDragDetectionChanged")
}

extension CGRect: @retroactive Hashable {
    public func hash(into hasher: inout Hasher) {
        hasher.combine(origin.x)
        hasher.combine(origin.y)
        hasher.combine(size.width)
        hasher.combine(size.height)
    }

    public static func == (lhs: CGRect, rhs: CGRect) -> Bool {
        return lhs.origin == rhs.origin && lhs.size == rhs.size
    }
}
