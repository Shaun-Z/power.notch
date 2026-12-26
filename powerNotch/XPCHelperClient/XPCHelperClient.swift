import Foundation
import Cocoa
import ApplicationServices
import AsyncXPCConnection

final class XPCHelperClient: NSObject {
    nonisolated static let shared = XPCHelperClient()
    
    private let serviceName = "com.powernotch.app.PowerNotchXPCHelper"
    
    private var remoteService: RemoteXPCService<PowerNotchXPCHelperProtocol>?
    private var connection: NSXPCConnection?
    private var lastKnownAuthorization: Bool?
    private let monitoringLock = NSLock()
    private var monitoringTask: Task<Void, Never>?
    
    deinit {
        connection?.invalidate()
        stopMonitoringAccessibilityAuthorization()
    }
    
    // MARK: - Connection Management (Main Actor Isolated)
    
    @MainActor
    private func ensureRemoteService() -> RemoteXPCService<PowerNotchXPCHelperProtocol> {
        if let existing = remoteService {
            return existing
        }
        
        let conn = NSXPCConnection(serviceName: serviceName)
        
        conn.interruptionHandler = { [weak self] in
            Task { @MainActor in
                self?.connection = nil
                self?.remoteService = nil
            }
        }
        
        conn.invalidationHandler = { [weak self] in
            Task { @MainActor in
                self?.connection = nil
                self?.remoteService = nil
            }
        }
        
        conn.resume()
        
        let service = RemoteXPCService<PowerNotchXPCHelperProtocol>(
            connection: conn,
            remoteInterface: PowerNotchXPCHelperProtocol.self
        )
        
        connection = conn
        remoteService = service
        return service
    }
    
    @MainActor
    private func getRemoteService() -> RemoteXPCService<PowerNotchXPCHelperProtocol>? {
        remoteService
    }
    
    @MainActor
    private func notifyAuthorizationChange(_ granted: Bool) {
        guard lastKnownAuthorization != granted else { return }
        lastKnownAuthorization = granted
        NotificationCenter.default.post(
            name: .accessibilityAuthorizationChanged,
            object: nil,
            userInfo: ["granted": granted]
        )
    }

    // MARK: - Monitoring
    nonisolated func startMonitoringAccessibilityAuthorization(every interval: TimeInterval = 3.0) {
        // Ensure only one monitor exists
        monitoringLock.lock()
        defer { monitoringLock.unlock() }
        monitoringTask?.cancel()
        monitoringTask = Task.detached { [weak self] in
            while !Task.isCancelled {
                // Call the helper method periodically which will notify on change
                _ = await self?.isAccessibilityAuthorized()
                do {
                    try await Task.sleep(for: .seconds(interval))
                } catch { break }
            }
        }
    }

    nonisolated func stopMonitoringAccessibilityAuthorization() {
        monitoringLock.lock()
        defer { monitoringLock.unlock() }
        monitoringTask?.cancel()
        monitoringTask = nil
    }

    // Expose whether the client is actively monitoring (useful for tests/debug)
    var isMonitoring: Bool {
        monitoringLock.lock()
        defer { monitoringLock.unlock() }
        return monitoringTask != nil
    }
    
    // MARK: - Accessibility
    
    nonisolated func requestAccessibilityAuthorization() {
        Task { _ = await ensureAccessibilityAuthorization(promptIfNeeded: true) }
    }

    nonisolated func resetStaleHUDAuthorization() async {
        guard !AXIsProcessTrusted() else { return }
        _ = try? await SubprocessTimeoutRunner.run(
            executableURL: URL(fileURLWithPath: "/usr/bin/tccutil"),
            arguments: ["reset", "Accessibility", "com.powernotch.app"],
            timeout: .seconds(5)
        )
    }

    nonisolated func isAccessibilityAuthorized() async -> Bool {
        let result = AXIsProcessTrusted()
        await notifyAuthorizationChange(result)
        return result
    }

    nonisolated func ensureAccessibilityAuthorization(promptIfNeeded: Bool) async -> Bool {
        let result = promptIfNeeded
            ? AXIsProcessTrustedWithOptions([kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary)
            : AXIsProcessTrusted()
        await notifyAuthorizationChange(result)
        return result
    }

    // MARK: - Dock Query Trial

    /// Uses a connection of its own: the call may take the helper down, and whether it did matters here.
    nonisolated func tryDockQuery() async -> DockQueryTrial.Answer {
        let connection = NSXPCConnection(serviceName: serviceName)
        connection.remoteObjectInterface = NSXPCInterface(with: (any PowerNotchXPCHelperProtocol).self)
        connection.resume()
        defer { connection.invalidate() }
        return await withCheckedContinuation { continuation in
            let first = FirstAnswer(continuation)
            let helper = connection.remoteObjectProxyWithErrorHandler { error in
                let error = error as NSError
                let wasInterrupted = error.domain == NSCocoaErrorDomain && error.code == NSXPCConnectionInterrupted
                first.give(wasInterrupted ? .crashed : .none)
            } as? PowerNotchXPCHelperProtocol
            guard let helper else { return first.give(.none) }
            DispatchQueue.global().asyncAfter(deadline: .now() + DockQueryTrial.timeLimit) { first.give(.none) }
            #if DEBUG
            if let fault = UserDefaults.standard.string(forKey: "dockQueryFault") { helper.setDockQueryFault(fault) }
            #endif
            helper.tryDockQuery { numbers in
                first.give(.reply(numbers.flatMap(DockQuery.Reply.init(numbers:))))
            }
        }
    }

    /// The reply, an error and the time limit can all arrive. Only the first one counts.
    private final class FirstAnswer: @unchecked Sendable {
        private let lock = NSLock()
        private var continuation: CheckedContinuation<DockQueryTrial.Answer, Never>?

        init(_ continuation: CheckedContinuation<DockQueryTrial.Answer, Never>) { self.continuation = continuation }

        func give(_ answer: DockQueryTrial.Answer) {
            lock.lock()
            defer { lock.unlock() }
            continuation?.resume(returning: answer)
            continuation = nil
        }
    }

    // MARK: - Keyboard Brightness
    
    nonisolated func isKeyboardBrightnessAvailable() async -> Bool {
        do {
            let service = await MainActor.run {
                ensureRemoteService()
            }
            return try await service.withContinuation { service, continuation in
                service.isKeyboardBrightnessAvailable { available in
                    continuation.resume(returning: available)
                }
            }
        } catch {
            return false
        }
    }
    
    nonisolated func currentKeyboardBrightness() async -> Float? {
        do {
            let service = await MainActor.run {
                ensureRemoteService()
            }
            let result: NSNumber? = try await service.withContinuation { service, continuation in
                service.currentKeyboardBrightness { value in
                    continuation.resume(returning: value)
                }
            }
            return result?.floatValue
        } catch {
            return nil
        }
    }
    
    nonisolated func setKeyboardBrightness(_ value: Float) async -> Bool {
        do {
            let service = await MainActor.run {
                ensureRemoteService()
            }
            return try await service.withContinuation { service, continuation in
                service.setKeyboardBrightness(value) { success in
                    continuation.resume(returning: success)
                }
            }
        } catch {
            return false
        }
    }
    
    // MARK: - Screen Brightness
    
    nonisolated func isScreenBrightnessAvailable() async -> Bool {
        do {
            let service = await MainActor.run {
                ensureRemoteService()
            }
            return try await service.withContinuation { service, continuation in
                service.isScreenBrightnessAvailable { available in
                    continuation.resume(returning: available)
                }
            }
        } catch {
            return false
        }
    }
    
    nonisolated func currentScreenBrightness() async -> Float? {
        do {
            let service = await MainActor.run {
                ensureRemoteService()
            }
            let result: NSNumber? = try await service.withContinuation { service, continuation in
                service.currentScreenBrightness { value in
                    continuation.resume(returning: value)
                }
            }
            return result?.floatValue
        } catch {
            return nil
        }
    }
    
    nonisolated func setScreenBrightness(_ value: Float) async -> Bool {
        do {
            let service = await MainActor.run {
                ensureRemoteService()
            }
            return try await service.withContinuation { service, continuation in
                service.setScreenBrightness(value) { success in
                    continuation.resume(returning: success)
                }
            }
        } catch {
            return false
        }
    }

    // MARK: - Antigravity CLI Probe

    nonisolated func runAntigravityUsageProbe() async -> String? {
        do {
            let service = await MainActor.run {
                ensureRemoteService()
            }
            return try await service.withContinuation { service, continuation in
                service.runAntigravityUsageProbe { output in
                    continuation.resume(returning: output)
                }
            }
        } catch {
            return nil
        }
    }

    // MARK: - Apple Music Local TTML Cache

    nonisolated func fetchAppleMusicCachedTTML(
        title: String,
        artist: String,
        album: String,
        duration: Double
    ) async -> String? {
        do {
            let service = await MainActor.run {
                ensureRemoteService()
            }
            return try await service.withContinuation { service, continuation in
                service.fetchAppleMusicCachedTTML(
                    title: title,
                    artist: artist,
                    album: album,
                    duration: duration
                ) { ttml in
                    continuation.resume(returning: ttml)
                }
            }
        } catch {
            return nil
        }
    }

    // MARK: - Codex Local Workspace Credit Snapshot

    nonisolated func fetchCodexLocalCreditSnapshot(
        accountId: String,
        email: String
    ) async -> String? {
        do {
            let service = await MainActor.run {
                ensureRemoteService()
            }
            return try await service.withContinuation { service, continuation in
                service.fetchCodexLocalCreditSnapshot(
                    accountId: accountId,
                    email: email
                ) { json in
                    continuation.resume(returning: json)
                }
            }
        } catch {
            return nil
        }
    }
}

extension Notification.Name {
    static let accessibilityAuthorizationChanged = Notification.Name("accessibilityAuthorizationChanged")
}
