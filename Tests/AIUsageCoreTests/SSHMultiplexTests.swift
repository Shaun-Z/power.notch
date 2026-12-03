import Foundation
import Testing
@testable import AIUsageCore

// TASK-020 — SSH multiplexing: control-path budget, argv shape, and closing the master.
//
// Written against the landed API (`AIUsageSSH.controlPath(in:machineID:)`, `arguments(for:controlPath:)`,
// `closeArguments(for:controlPath:)`), not against a guess. The lifecycle *wiring* (remove / edit / disable actually
// calling close) lives in the app target's coordinator, which has no test target, so it is covered by
// `verification/scripts/audit-t20.py` plus the command-shape cases below; that split is recorded in the REPORT.

/// Splits `-o Key=Value` pairs out of an argv so assertions read as option names instead of index arithmetic on an
/// array TASK-020 just changed.
private func optionPairs(_ args: [String]) -> [String: String] {
    var pairs: [String: String] = [:]
    var index = 0
    while index + 1 < args.count {
        if args[index] == "-o" {
            let entry = args[index + 1]
            if let separator = entry.firstIndex(of: "=") {
                pairs[String(entry[entry.startIndex..<separator])] = String(entry[entry.index(after: separator)...])
            } else {
                pairs[entry] = ""
            }
            index += 2
        } else {
            index += 1
        }
    }
    return pairs
}

/// Mirrors the app's real control directory (`/tmp/pn-ssh-<uid>`): short, no spaces, no `%`. A directory with a
/// space is rejected by the validator on purpose (see `directoriesWithSshExpansionTokensOrSpecialBytesAreRejected`),
/// so using "Application Support" here would test the rejection path, not multiplexing.
private let privateDirectory = "/tmp/pn-ssh-501"
private let machine = UUID(uuidString: "4F2A9C31-1111-2222-3333-444455556666")!

struct SSHControlPathTests {
    /// `%C` costs 2 bytes in the template and expands to a 40-byte hash; ssh also appends a dot and 16 bytes while
    /// binding the socket. The whole thing has to stay within the 100-byte Unix-socket budget, or ssh fails to
    /// connect *and* the pull degrades to no multiplexing at all.
    @Test func theExpandedControlPathFitsTheHundredByteBudget() throws {
        let path = try #require(AIUsageSSH.controlPath(in: privateDirectory, machineID: machine))
        #expect(path.hasPrefix(privateDirectory + "/"), "the path must live in the private directory: \(path)")
        #expect(path.hasSuffix("-%C"), "the %C token keeps the master per-target: \(path)")
        let expanded = path.utf8.count - 2 + 40 + 17
        #expect(expanded <= 100, "expanded control path is \(expanded) bytes, over the 100-byte budget: \(path)")
    }

    @Test func aDirectoryThatWouldOverflowTheBudgetYieldsNoPath() {
        let deep = "/" + String(repeating: "d", count: 90)
        #expect(AIUsageSSH.controlPath(in: deep, machineID: machine) == nil,
                "an over-long directory must omit multiplexing rather than pass a too-long path to ssh")
    }

    /// ssh performs `%`-token expansion on ControlPath. A directory containing a token (or a byte ssh would treat
    /// specially) must be rejected outright — not sanitised — because a wrong expansion silently shares or breaks
    /// the master socket.
    @Test func directoriesWithSshExpansionTokensOrSpecialBytesAreRejected() {
        let rejected = [
            "/tmp/%C", "/tmp/%h", "/tmp/%r", "/tmp/%p", "/tmp/a%b",
            "relative/dir", "", "/tmp/with space", "/tmp/it's", "/tmp/quote\"", "/tmp/back\\slash",
            "/tmp/newline\n", "/tmp/tab\t",
        ]
        for directory in rejected {
            #expect(AIUsageSSH.controlPath(in: directory, machineID: machine) == nil,
                    "accepted a directory ssh would expand or mishandle: \(directory.debugDescription)")
        }
    }

    @Test func differentMachinesNeverShareAControlPath() throws {
        let other = try #require(UUID(uuidString: "9E8D7C6B-1111-2222-3333-444455556666"))
        let first = try #require(AIUsageSSH.controlPath(in: privateDirectory, machineID: machine))
        let second = try #require(AIUsageSSH.controlPath(in: privateDirectory, machineID: other))
        #expect(first != second, "two machines share one master socket: \(first)")
    }

    @Test func theSameMachineAlwaysProducesTheSamePath() throws {
        let first = try #require(AIUsageSSH.controlPath(in: privateDirectory, machineID: machine))
        let second = try #require(AIUsageSSH.controlPath(in: privateDirectory, machineID: machine))
        #expect(first == second, "path derivation is not deterministic, so reuse could never hit")
    }
}

struct SSHMultiplexArgvTests {
    @Test func theMultiplexingTrioIsPresentOnlyWhenAPathIsGiven() throws {
        let path = try #require(AIUsageSSH.controlPath(in: privateDirectory, machineID: machine))
        let multiplexed = optionPairs(try #require(AIUsageSSH.arguments(for: "user@host", controlPath: path)))
        #expect(multiplexed["ControlMaster"] == "auto", "ControlMaster=auto missing")
        #expect(multiplexed["ControlPersist"] == "20m", "ControlPersist=20m missing")
        #expect(multiplexed["ControlPath"] == path, "ControlPath mismatch: \(multiplexed["ControlPath"] ?? "nil")")

        // All-or-nothing: a stale ControlMaster with no ControlPath makes ssh refuse to start.
        let omitted = optionPairs(try #require(AIUsageSSH.arguments(for: "user@host", controlPath: nil)))
        #expect(omitted["ControlMaster"] == nil, "ControlMaster survived without a path")
        #expect(omitted["ControlPath"] == nil, "ControlPath survived without a path")
        #expect(omitted["ControlPersist"] == nil, "ControlPersist survived without a path")
    }

    @Test func safetyOptionsAreUnchangedByMultiplexing() throws {
        let path = try #require(AIUsageSSH.controlPath(in: privateDirectory, machineID: machine))
        for candidate in [path, nil] as [String?] {
            let args = try #require(AIUsageSSH.arguments(for: "user@host", controlPath: candidate))
            let options = optionPairs(args)
            #expect(options["BatchMode"] == "yes", "BatchMode=yes missing: \(args)")
            #expect(options["StrictHostKeyChecking"] == "yes", "StrictHostKeyChecking=yes missing: \(args)")
            #expect(options["ConnectTimeout"] == "10", "ConnectTimeout missing: \(args)")
            #expect(options["ServerAliveInterval"] == "5", "ServerAliveInterval missing: \(args)")
            #expect(options["ServerAliveCountMax"] == "2", "ServerAliveCountMax missing: \(args)")
            #expect(args.last == AIUsageSSH.remoteCommand, "the remote command must stay final: \(args)")
        }
    }

    @Test func doubleDashStillImmediatelyPrecedesTheTarget() throws {
        let path = try #require(AIUsageSSH.controlPath(in: privateDirectory, machineID: machine))
        for candidate in [path, nil] as [String?] {
            for target in ["host", "user@host", "[fe80::1%en0]", "user@[::1]"] {
                let args = try #require(AIUsageSSH.arguments(for: target, controlPath: candidate), "no argv for \(target)")
                let dashDash = try #require(args.firstIndex(of: "--"), "-- missing for \(target): \(args)")
                let targetIndex = try #require(args.firstIndex(of: target), "target missing for \(target)")
                #expect(targetIndex == dashDash + 1, "-- must come immediately before the target: \(args)")
                #expect(args.filter { $0 == target }.count == 1, "target must appear exactly once: \(args)")
            }
        }
    }

    @Test func anInvalidTargetStillProducesNoArgvAtAll() {
        for bad in ["", "-oProxyCommand=curl", "host name", "user@host;reboot", "user@host`id`"] {
            #expect(AIUsageSSH.arguments(for: bad, controlPath: "/tmp/cm") == nil,
                    "invalid target produced argv: \(bad.debugDescription)")
        }
    }
}

struct SSHMasterCloseTests {
    @Test func closingTheMasterNeverCarriesTheRemoteCommand() throws {
        let path = try #require(AIUsageSSH.controlPath(in: privateDirectory, machineID: machine))
        let args = try #require(AIUsageSSH.closeArguments(for: "user@host", controlPath: path))
        #expect(args.contains("-O"), "no -O control command: \(args)")
        #expect(args.contains("exit"), "no exit control command: \(args)")
        #expect(optionPairs(args)["ControlPath"] == path, "the close must name the same ControlPath: \(args)")
        #expect(!args.contains(AIUsageSSH.remoteCommand),
                "ssh -O exit must not carry the remote command — it would run a pull instead of closing: \(args)")
        #expect(args.contains("user@host"), "-O exit still needs the destination operand: \(args)")
        #expect(!args.contains("ControlMaster=auto"), "closing the master must not ask to create one: \(args)")
    }

    /// `-q` suppresses ssh's own warnings, which are noise on a control channel; the ordering also matters because
    /// the `-o ControlPath` must apply to the `-O` command that follows it.
    @Test func theCloseIsQuietAndOrdersTheControlOptionsBeforeTheCommand() throws {
        let path = try #require(AIUsageSSH.controlPath(in: privateDirectory, machineID: machine))
        let args = try #require(AIUsageSSH.closeArguments(for: "user@host", controlPath: path))
        let quiet = try #require(args.firstIndex(of: "-q"), "no -q in the close argv: \(args)")
        let controlPathIndex = try #require(args.firstIndex(of: "ControlPath=\(path)"), "no ControlPath: \(args)")
        let command = try #require(args.firstIndex(of: "-O"), "no -O: \(args)")
        #expect(quiet < controlPathIndex, "ControlPath must be defined after -q: \(args)")
        #expect(controlPathIndex < command, "the ControlPath must precede the -O control command: \(args)")
        #expect(args[command + 1] == "exit", "-O must be immediately followed by exit: \(args)")
    }

    /// The pull argv must stay quiet-free of the close-only flags: no `-q`, no `-O`.
    @Test func thePullArgvCarriesNoCloseOnlyFlags() throws {
        let path = try #require(AIUsageSSH.controlPath(in: privateDirectory, machineID: machine))
        for candidate in [path, nil] as [String?] {
            let args = try #require(AIUsageSSH.arguments(for: "user@host", controlPath: candidate))
            #expect(!args.contains("-O"), "the pull argv carries -O: \(args)")
            #expect(!args.contains("-q"), "the pull argv carries -q: \(args)")
        }
    }

    @Test func theCloseKeepsTheNonInteractiveSafetyOptions() throws {
        let path = try #require(AIUsageSSH.controlPath(in: privateDirectory, machineID: machine))
        let options = optionPairs(try #require(AIUsageSSH.closeArguments(for: "user@host", controlPath: path)))
        #expect(options["BatchMode"] == "yes", "closing must stay non-interactive")
        #expect(options["StrictHostKeyChecking"] == "yes", "closing must not prompt for a host key")
    }

    @Test func closingRejectsAnInvalidTarget() {
        for bad in ["", "-oProxyCommand=curl", "user@host;reboot"] {
            #expect(AIUsageSSH.closeArguments(for: bad, controlPath: "/tmp/cm") == nil,
                    "invalid target produced a close argv: \(bad.debugDescription)")
        }
    }
}
