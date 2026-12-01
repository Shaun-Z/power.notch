import Foundation

struct AIUsageRemoteMachine: Codable, Identifiable, Sendable, Equatable {
    let id: UUID
    var displayName: String
    var sshTarget: String
    var isEnabled: Bool

    init(id: UUID = UUID(), displayName: String, sshTarget: String, isEnabled: Bool = true) {
        self.id = id
        self.displayName = displayName
        self.sshTarget = sshTarget
        self.isEnabled = isEnabled
    }
}

enum AIUsageSSH {
    // SSH passes this through the login shell. csh and tcsh reject multiline single quotes.
    static let remoteCommand = #"sh -c 'if [ "$(uname -s)" = Darwin ]; then path="$HOME/Library/Application Support/powerNotch/export/device-snapshot.json"; [ -f "$path" ] || exit 66; exec cat "$path"; fi; command -v python3 >/dev/null 2>&1 || exit 69; export PYTHONDONTWRITEBYTECODE=1; exec python3 - --stdout'"#

    static func isValidTarget(_ target: String) -> Bool {
        guard !target.isEmpty, target.utf8.count <= 255, target.utf8.first != 45 else { return false }
        return target.utf8.allSatisfy { byte in
            switch byte {
            case 48...57, 65...90, 97...122, 37, 45, 46, 58, 64, 91, 93, 95: return true
            default: return false
            }
        }
    }

    static func arguments(for target: String) -> [String]? {
        guard isValidTarget(target) else { return nil }
        return [
            "-T", "-o", "BatchMode=yes", "-o", "ConnectTimeout=10",
            "-o", "StrictHostKeyChecking=yes", "-o", "ServerAliveInterval=5",
            "-o", "ServerAliveCountMax=2", "--", target, remoteCommand
        ]
    }

    static func shouldPull(lastAttempt: Date?, now: Date, manually: Bool = false, isEnabled: Bool = true) -> Bool {
        guard isEnabled else { return false }
        guard !manually, let lastAttempt else { return true }
        let elapsed = now.timeIntervalSince(lastAttempt)
        return elapsed < 0 || elapsed >= 15 * 60
    }

    static func shouldCacheTestResult(isEnabled: Bool, reportedDeviceID: String, localDeviceID: String?) -> Bool {
        guard isEnabled else { return false }
        guard let localDeviceID else { return true }
        return AIUsageMultiDeviceSync.sanitizeDeviceID(localDeviceID)
            != AIUsageMultiDeviceSync.sanitizeDeviceID(reportedDeviceID)
    }

    enum Failure: Error, Equatable { case timedOut, outputTooLarge }

    /// Only fixed messages leave the classifier. Remote output can contain private data.
    static func failureMessage(
        target: String, exitCode: Int32?, stderr: String, failure: Failure? = nil
    ) -> String {
        switch failure {
        case .timedOut: return "The SSH pull timed out after 120 seconds."
        case .outputTooLarge: return "The remote usage snapshot is too large (limit: 10 MB)."
        case nil: break
        }
        if exitCode == 66 { return "Enable ‘Allow other Macs to pull’ in PowerNotch on that Mac." }
        if exitCode == 69 { return "The remote Linux machine needs python3." }

        let error = stderr.lowercased()
        if error.contains("remote host identification has changed") || error.contains("host key has changed") {
            return "The SSH host key changed. Verify the host’s identity before reconnecting."
        }
        if error.contains("host key verification failed") || error.contains("no ") && error.contains("host key is known") {
            return "Run `ssh \(target)` once in Terminal to verify the host key."
        }
        if error.contains("tailscale") && (error.contains("check mode") || error.contains("check-mode")
            || error.contains("auth") || error.contains("browser") || error.contains("login")) {
            return "Tailscale SSH requires browser authentication. Connect in Terminal and complete the check first."
        }
        if error.contains("permission denied") || error.contains("password") {
            return "SSH authentication failed. Set up key or agent auth for this machine."
        }
        if error.contains("connection refused") || error.contains("timed out") || error.contains("timeout")
            || error.contains("no route to host") || error.contains("could not resolve hostname") {
            return "Couldn’t connect. Check that SSH, Remote Login, or Tailscale is on."
        }
        return "The SSH pull failed. Check the connection in Terminal."
    }
}
