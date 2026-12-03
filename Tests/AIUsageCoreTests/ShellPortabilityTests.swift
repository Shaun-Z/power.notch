//
//  ShellPortabilityTests.swift  [DRAFT for TASK-010 review fix — installs on handoff]
//
//  Anchor's CODE_REVIEW blocking item: `AIUsageSSH.remoteCommand` used to span several lines inside single
//  quotes, so a remote user whose login shell is csh/tcsh got "Unmatched '''." (exit 1) instead of the intended
//  exit 66. These tests make that class of breakage impossible to reintroduce:
//
//    1. the constant must be a SINGLE LINE and free of `!` (csh history expansion);
//    2. the exact constant must parse and report exit 66 under every shell installed on this host, executed
//       for real with HOME pointed at an empty temp directory and stdin from /dev/null.
//
//  A shell that is not installed is skipped and SAID SO in the output — never silently ignored.
//

import Darwin
import Foundation
import Testing
@testable import AIUsageCore

struct ShellPortabilityTests {
    /// `/bin/csh` and `/bin/tcsh` ship with macOS; `fish` is optional and probed.
    private static let requiredShells = ["/bin/sh", "/bin/bash", "/bin/zsh", "/bin/csh", "/bin/tcsh"]

    // MARK: - Source-level contract

    @Test func remoteCommandIsSingleLineAndHistorySafe() {
        let command = AIUsageSSH.remoteCommand
        #expect(!command.contains("\n"), "remoteCommand must be one line (csh/tcsh reject multi-line single-quoted commands)")
        #expect(!command.contains("\r"), "remoteCommand must not contain a carriage return")
        #expect(!command.contains("!"), "remoteCommand must not contain `!` (csh history expansion)")
        #expect(command.contains("PYTHONDONTWRITEBYTECODE=1"),
                "remoteCommand must still export PYTHONDONTWRITEBYTECODE=1: \(command)")
        #expect(command.contains("python3"), "remoteCommand must still invoke python3: \(command)")
        // A single line plus the two exports above is the whole contract; guard against accidental quoting.
        #expect(!command.contains("\"\"\""), "remoteCommand looks like a raw multi-line literal")
    }

    // MARK: - Executed portability

    @Test func remoteCommandExits66UnderEveryInstalledShell() async {
        var checked: [String] = []
        var skipped: [String] = []

        for shell in Self.requiredShells + fishShells() {
            guard FileManager.default.isExecutableFile(atPath: shell) else {
                skipped.append(shell)
                continue
            }
            do {
                let status = try await exitStatus(of: shell)
                checked.append("\(shell)=\(status)")
                #expect(status == 66,
                        "\(shell) exited \(status) instead of 66 running: \(AIUsageSSH.remoteCommand)")
            } catch {
                Issue.record("\(shell) could not be executed: \(error)")
            }
        }

        // Visible in the test output, as Anchor asked.
        print("[shell portability] checked: \(checked.joined(separator: ", "))")
        if !skipped.isEmpty {
            print("[shell portability] skipped (not installed): \(skipped.joined(separator: ", "))")
        }
        #expect(!checked.isEmpty, "no shell could be executed, so portability is unverified")
        for shell in Self.requiredShells where !FileManager.default.isExecutableFile(atPath: shell) {
            print("[shell portability] WARNING: required shell missing on this host: \(shell)")
        }
    }

    @Test func remoteCommandDoesNotDependOnAnExistingExport() async throws {
        // Same run twice: with an empty HOME the command must fail with 66 both times (deterministic, no state).
        let first = try await exitStatus(of: "/bin/sh")
        let second = try await exitStatus(of: "/bin/sh")
        #expect(first == 66 && second == 66, "expected 66 both times, got \(first) and \(second)")
    }

    // MARK: - Helpers

    /// Optional fish locations, probed in order (Homebrew is not on the default PATH here).
    private func fishShells() -> [String] {
        ["/opt/homebrew/bin/fish", "/usr/local/bin/fish", "/usr/bin/fish"]
    }

    /// Runs `<shell> -c "<remoteCommand>"` with HOME pointed at an empty temp dir and stdin from /dev/null.
    private func exitStatus(of shell: String) async throws -> Int32 {
        let home = FileManager.default.temporaryDirectory
            .appendingPathComponent("powernotch-shell-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: home) }

        let devNull = FileHandle(forReadingAtPath: "/dev/null")
        defer { try? devNull?.close() }
        let stdout = Pipe()
        let stderr = Pipe()

        // HOME is set for the CHILD only, via /usr/bin/env. Mutating the test process environment would leak
        // into sibling tests, which Swift Testing runs in parallel.
        let status = try await SubprocessTimeoutRunner.run(
            executableURL: URL(fileURLWithPath: "/usr/bin/env"),
            arguments: ["HOME=\(home.path)", shell, "-c", AIUsageSSH.remoteCommand],
            timeout: .seconds(30),
            standardInput: devNull,
            standardOutput: stdout,
            standardError: stderr
        )
        return status
    }
}
