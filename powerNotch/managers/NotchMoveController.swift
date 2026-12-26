//
//  NotchMoveController.swift
//  powerNotch
//
//  Runs Move mode: the only time a notch can be dragged to another place on its display.
//

import AppKit
import Carbon.HIToolbox
import Combine
import Defaults
import SwiftUI

/// Runs Move mode for one display at a time. Every way out goes through `end`.
@MainActor
final class NotchMoveController {
    static let shared = NotchMoveController()

    private var viewModel: BoringViewModel?
    private var press: NotchPointerDrag?
    private var monitors: [Any] = []
    private var hideObserver: AnyCancellable?
    /// As large as a display, so there is only one for the whole app.
    private var guideWindow: NSWindow?
    private let escapeKey = EscapeHotKey()
    private var didSetCursor = false

    private init() {}

    func begin(_ viewModel: BoringViewModel) {
        end()
        guard let screen = viewModel.screenUUID.flatMap({ NSScreen.screen(withUUID: $0) }) else { return }
        self.viewModel = viewModel
        viewModel.enterMoveMode()

        // The notch window never becomes key, and watching the keyboard would need Accessibility access.
        let canCancelWithEscape = escapeKey.register { [weak self] in self?.end() }
        // Creating it lets this app change the cursor while another app is in front, where supported.
        _ = SkyLightCursorController.shared
        installMonitors()
        showGuide(for: viewModel, on: screen, canCancelWithEscape: canCancelWithEscape)
        hideObserver = viewModel.$hideOnClosed
            .filter { $0 }
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in self?.end(animated: false) }
        updateCursor()
    }

    /// Leaves Move mode if `viewModel`'s display is in it, without saving.
    func cancel(for viewModel: BoringViewModel) {
        if self.viewModel === viewModel { end(animated: false) }
    }

    /// Leaves Move mode. Unless the new place is saved, the pill goes back to where it was.
    func end(saving: Bool = false, animated: Bool = true) {
        guard let viewModel else { return }
        self.viewModel = nil
        press = nil
        escapeKey.unregister()
        monitors.forEach(NSEvent.removeMonitor)
        monitors.removeAll()
        hideObserver = nil
        hideGuide()
        if didSetCursor { NSCursor.arrow.set() }
        didSetCursor = false

        if saving { viewModel.saveDrag() }
        viewModel.leaveMoveMode(animated: animated)
    }

    // MARK: - Pointer

    private func installMonitors() {
        // Clicks in other apps: they are only observed, so the app below still gets them.
        let elsewhere = NSEvent.addGlobalMonitorForEvents(
            matching: [.leftMouseDown, .rightMouseDown, .otherMouseDown, .mouseMoved]
        ) { [weak self] event in
            MainActor.assumeIsolated {
                if event.type == .mouseMoved { self?.pointerDidMove() } else { self?.end() }
            }
        }
        // Events on the pill are taken before SwiftUI sees them, so they cannot open the notch.
        let own = NSEvent.addLocalMonitorForEvents(matching: [
            .leftMouseDown, .leftMouseDragged, .leftMouseUp, .rightMouseDown, .otherMouseDown, .mouseMoved,
        ]) { [weak self] event in
            MainActor.assumeIsolated { self?.handle(event) == true } ? nil : event
        }
        monitors = [elsewhere, own].compactMap { $0 }
    }

    /// Returns true when the event was used up.
    private func handle(_ event: NSEvent) -> Bool {
        guard let viewModel else { return false }
        switch event.type {
        case .leftMouseDown:
            guard isPointerOnPill(event), let pill = viewModel.closedPillFrame, let pointer else {
                end()
                return false
            }
            press = NotchPointerDrag(start: pointer, pillCenter: CGPoint(x: pill.midX, y: pill.midY))
            updateCursor()
            return true
        case .leftMouseDragged:
            guard press != nil else { return false }
            followPointer()
            return true
        case .leftMouseUp:
            guard press != nil else { return false }
            followPointer()
            finishPress()
            return true
        case .rightMouseDown, .otherMouseDown:
            if press != nil || isPointerOnPill(event) { return true }
            end()
            return false
        default:
            pointerDidMove()
            return false
        }
    }

    private func pointerDidMove() {
        // The button was released without telling us, for example in Mission Control.
        if press != nil, NSEvent.pressedMouseButtons & 1 == 0 { finishPress() } else { updateCursor() }
    }

    /// The pointer in display-local coordinates. Global coordinates are the source, since the window
    /// moves during a drag.
    private var pointer: CGPoint? {
        viewModel?.screenUUID.flatMap { NSScreen.screen(withUUID: $0) }?.localPoint(fromGlobal: NSEvent.mouseLocation)
    }

    private func isPointerOnPill(_ event: NSEvent? = nil) -> Bool {
        if let event, !(event.window is PowerNotchSkyLightWindow) { return false }
        guard let pointer, let pill = viewModel?.closedPillFrame else { return false }
        return pill.contains(pointer)
    }

    private func followPointer() {
        guard let pointer, let center = press?.move(to: pointer) else { return }
        if viewModel?.dragPill(toCenter: center) == true { HapticFeedbackLevel.performConfigured() }
        updateCursor()
    }

    private func finishPress() {
        let wasDragging = press?.isDragging == true
        press = nil
        if wasDragging { end(saving: true) } else { updateCursor() }
    }

    /// The app is usually in the background, where this may have no effect; dragging works without it.
    private func updateCursor() {
        if press != nil {
            NSCursor.closedHand.set()
            didSetCursor = true
        } else if isPointerOnPill() {
            NSCursor.openHand.set()
            didSetCursor = true
        } else if didSetCursor {
            NSCursor.arrow.set()
            didSetCursor = false
        }
    }

    // MARK: - Guide

    private func showGuide(for viewModel: BoringViewModel, on screen: NSScreen, canCancelWithEscape: Bool) {
        let window = guideWindow ?? makeGuideWindow()
        guideWindow = window
        window.sharingType = Defaults[.hideFromScreenRecording] ? .none : .readOnly
        window.contentView = NSHostingView(rootView: NotchMoveGuideView(
            vm: viewModel,
            displaySize: screen.frame.size,
            physicalNotch: screen.localPhysicalNotchRect,
            hint: canCancelWithEscape
                ? String(localized: "Drag to move. Press Esc to cancel.")
                : String(localized: "Drag to move. Click elsewhere to exit.")
        ))
        window.setFrame(screen.frame, display: false)
        window.orderFrontRegardless()
        NotchSpaceManager.shared.notchSpace.windows.insert(window)
    }

    private func hideGuide() {
        guard let guideWindow else { return }
        NotchSpaceManager.shared.notchSpace.windows.remove(guideWindow)
        guideWindow.orderOut(nil)
        guideWindow.contentView = nil
    }

    private func makeGuideWindow() -> NSWindow {
        let window = NSPanel(
            contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false
        )
        window.isOpaque = false
        window.backgroundColor = .clear
        window.hasShadow = false
        window.isReleasedWhenClosed = false
        window.ignoresMouseEvents = true
        window.animationBehavior = .none
        // Below the notch window, so that a HUD covers the hint.
        window.level = .mainMenu + 2
        window.collectionBehavior = [.fullScreenAuxiliary, .stationary, .canJoinAllSpaces, .ignoresCycle]
        return window
    }
}

/// The dashed outline of the original place and the hint next to the pill.
private struct NotchMoveGuideView: View {
    @ObservedObject var vm: BoringViewModel
    let displaySize: CGSize
    let physicalNotch: CGRect?
    let hint: String

    private static let hintFont = NSFont.systemFont(ofSize: 12, weight: .medium)

    private var hintSize: CGSize {
        let text = (hint as NSString).size(withAttributes: [.font: Self.hintFont])
        return CGSize(width: ceil(text.width) + 24, height: ceil(text.height) + 12)
    }

    var body: some View {
        ZStack(alignment: .topLeading) {
            Color.clear
            if vm.isMoved, let outline = originOutline { dashed(outline) }
            if let settled = vm.settlePreview { dashed(outline(of: settled)) }
            if !vm.isDragging, let pill = vm.closedPillFrame {
                let frame = NotchPlacementGeometry.hintFrame(
                    pill: pill, size: hintSize, growth: vm.windowLayout?.open.growth ?? .down, displaySize: displaySize
                )
                Text(hint)
                    .font(Font(Self.hintFont))
                    .foregroundStyle(.white)
                    .lineLimit(1)
                    .fixedSize()
                    .frame(width: frame.width, height: frame.height)
                    .background(.black.opacity(0.8), in: Capsule())
                    .offset(x: frame.minX, y: frame.minY)
            }
        }
        .frame(width: displaySize.width, height: displaySize.height)
        .ignoresSafeArea()
    }

    private var originOutline: (shape: NotchShape, frame: CGRect)? {
        if let physicalNotch {
            // Just outside the hardware notch, whose own area shows nothing.
            let gap: CGFloat = 3, ear = cornerRadiusInsets.closed.top
            return (NotchShape(), CGRect(
                x: physicalNotch.minX - gap - ear, y: physicalNotch.minY,
                width: physicalNotch.width + 2 * (gap + ear), height: physicalNotch.height + gap
            ))
        }
        return vm.originPlacement.map(outline)
    }

    private func outline(of placement: NotchClosedPlacement) -> (shape: NotchShape, frame: CGRect) {
        let radius = placement.bodyFrame.height / 2
        guard let edge = placement.silhouette.edge else {
            return (NotchShape(topCornerRadius: radius, bottomCornerRadius: radius, islandMorph: 1), placement.frame)
        }
        let shape = NotchShape(
            topCornerRadius: placement.dockRest == .dock
                ? NotchSurfaceMetrics.dockEar(height: placement.bodyFrame.height) : nil,
            bottomCornerRadius: edge.isVertical ? radius : nil, edge: edge,
            tuck: placement.dockRest == .dock ? NotchDisplayArea.dockTuck : 0
        )
        return (shape, placement.frame)
    }

    private func dashed(_ outline: (shape: NotchShape, frame: CGRect)) -> some View {
        outline.shape
            .stroke(Color.effectiveAccent, style: StrokeStyle(lineWidth: 1.5, dash: [5, 4]))
            .frame(width: outline.frame.width, height: outline.frame.height)
            .offset(x: outline.frame.minX, y: outline.frame.minY)
    }
}

/// Esc as a system hotkey for as long as Move mode lasts. Unlike a keyboard monitor it needs no
/// Accessibility access. Other apps do not get Esc in the meantime.
@MainActor
private final class EscapeHotKey {
    private static let signature: OSType = 0x504E_4D56 // "PNMV"

    private var hotKey: EventHotKeyRef?
    private var handler: EventHandlerRef?
    private var onPress: (() -> Void)?

    /// Returns false when the system refuses the hotkey.
    func register(onPress: @escaping () -> Void) -> Bool {
        unregister()
        var eventType = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
        let installed = InstallEventHandler(
            GetEventDispatcherTarget(),
            { _, event, context in
                var id = EventHotKeyID()
                let status = GetEventParameter(
                    event, EventParamName(kEventParamDirectObject), EventParamType(typeEventHotKeyID),
                    nil, MemoryLayout<EventHotKeyID>.size, nil, &id
                )
                // Other hotkeys, such as the user's shortcuts, go on to their own handler.
                guard status == noErr, let context, id.signature == EscapeHotKey.signature else {
                    return OSStatus(eventNotHandledErr)
                }
                MainActor.assumeIsolated {
                    Unmanaged<EscapeHotKey>.fromOpaque(context).takeUnretainedValue().onPress?()
                }
                return noErr
            },
            1, &eventType, Unmanaged.passUnretained(self).toOpaque(), &handler
        )
        guard installed == noErr else {
            unregister()
            return false
        }
        let registered = RegisterEventHotKey(
            UInt32(kVK_Escape), 0, EventHotKeyID(signature: Self.signature, id: 1),
            GetEventDispatcherTarget(), 0, &hotKey
        )
        guard registered == noErr, hotKey != nil else {
            unregister()
            return false
        }
        self.onPress = onPress
        return true
    }

    func unregister() {
        if let hotKey { UnregisterEventHotKey(hotKey) }
        if let handler { RemoveEventHandler(handler) }
        hotKey = nil
        handler = nil
        onPress = nil
    }
}
