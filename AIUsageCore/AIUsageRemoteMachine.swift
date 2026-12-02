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

    private static let connectionOptions = [
        "-T", "-o", "BatchMode=yes", "-o", "ConnectTimeout=10",
        "-o", "StrictHostKeyChecking=yes", "-o", "ServerAliveInterval=5",
        "-o", "ServerAliveCountMax=2",
    ]

    static func controlPath(in directory: String, machineID: UUID) -> String? {
        guard directory.hasPrefix("/"), !directory.contains("%"),
              directory.utf8.allSatisfy({ $0 > 32 && $0 < 127 && $0 != 34 && $0 != 39 && $0 != 92 }) else {
            return nil
        }
        let machine = machineID.uuidString.prefix(13).filter { $0 != "-" }.lowercased()
        let path = directory + "/" + machine + "-%C"
        // %C expands to a 40-byte hash. ssh also appends a dot and 16 bytes while binding.
        return path.utf8.count - 2 + 40 + 17 <= 100 ? path : nil
    }

    static func arguments(for target: String, controlPath: String? = nil) -> [String]? {
        guard isValidTarget(target) else { return nil }
        var options = connectionOptions
        if let controlPath {
            options += ["-o", "ControlMaster=auto", "-o", "ControlPersist=20m", "-o", "ControlPath=\(controlPath)"]
        }
        return options + ["--", target, remoteCommand]
    }

    static func closeArguments(for target: String, controlPath: String) -> [String]? {
        guard isValidTarget(target) else { return nil }
        return connectionOptions + ["-q", "-o", "ControlPath=\(controlPath)", "-O", "exit", "--", target]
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

    enum FailureCategory: String, Sendable {
        case hostKeyUnknown, hostKeyChanged, authDenied, connection, remotePythonMissing
        case exportMissing, deviceIDUnavailable, tailscaleCheck, outputTooLarge, timedOut, generic
    }

    static func classify(exitCode: Int32?, stderr: String, failure: Failure? = nil) -> FailureCategory {
        switch failure {
        case .timedOut: return .timedOut
        case .outputTooLarge: return .outputTooLarge
        case nil: break
        }
        if exitCode == 66 { return .exportMissing }
        if exitCode == 69 { return .remotePythonMissing }
        if exitCode == 70 { return .deviceIDUnavailable }

        let error = stderr.lowercased()
        if error.contains("remote host identification has changed") || error.contains("host key has changed") {
            return .hostKeyChanged
        }
        if error.contains("host key verification failed") || error.contains("no ") && error.contains("host key is known") {
            return .hostKeyUnknown
        }
        if error.contains("tailscale") && (error.contains("check mode") || error.contains("check-mode")
            || error.contains("auth") || error.contains("browser") || error.contains("login")) {
            return .tailscaleCheck
        }
        if error.contains("permission denied") || error.contains("password") {
            return .authDenied
        }
        if error.contains("connection refused") || error.contains("timed out") || error.contains("timeout")
            || error.contains("no route to host") || error.contains("could not resolve hostname") {
            return .connection
        }
        return .generic
    }

    /// Settings shows fixed action text rather than echoing remote output.
    static func message(for category: FailureCategory, target: String) -> String {
        switch category {
        case .hostKeyUnknown: return "Run `ssh \(target)` once in Terminal to verify the host key."
        case .hostKeyChanged: return "The SSH host key changed. Verify the host’s identity before reconnecting."
        case .authDenied: return "SSH authentication failed. Set up key or agent auth for this machine."
        case .connection: return "Couldn’t connect. Check that SSH, Remote Login, or Tailscale is on."
        case .remotePythonMissing: return "The remote Linux machine needs python3."
        case .deviceIDUnavailable:
            return "The remote collector couldn't create its device ID (check ~/.local/state/powernotch permissions)."
        case .exportMissing: return "Enable ‘Allow other Macs to pull’ in PowerNotch on that Mac."
        case .tailscaleCheck: return "Tailscale SSH requires browser authentication. Connect in Terminal and complete the check first."
        case .outputTooLarge: return "The remote usage snapshot is too large (limit: 10 MB)."
        case .timedOut: return "The SSH pull timed out after 120 seconds."
        case .generic: return "The SSH pull failed. Check the connection in Terminal."
        }
    }

    // Remote stderr can include credentials or authentication links. Keep only known SSH
    // diagnostics whose variable fields are from the configured target, never arbitrary text.
    static func safeStderrFirstLine(_ data: Data, target: String) -> String {
        let bytes = data.prefix(512).prefix { $0 != 0x0A && $0 != 0x0D }
        guard let line = String(bytes: bytes, encoding: .utf8) else { return "" }
        if line == "Host key verification failed." || line == "WARNING: REMOTE HOST IDENTIFICATION HAS CHANGED!" {
            return line
        }
        guard isValidTarget(target) else { return "" }
        let host = target.split(separator: "@").last.map(String.init) ?? target
        for key in ["ED25519", "ECDSA", "RSA", "DSA"] {
            if line == "No \(key) host key is known for \(host) and you have requested strict checking." {
                return line
            }
        }
        return ""
    }

    static func failureMessage(
        target: String, exitCode: Int32?, stderr: String, failure: Failure? = nil
    ) -> String {
        message(for: classify(exitCode: exitCode, stderr: stderr, failure: failure), target: target)
    }
}
