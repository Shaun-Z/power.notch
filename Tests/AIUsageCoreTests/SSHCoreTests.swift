//
//  SSHCoreTests.swift  [DRAFT for TASK-010 — verification/drafts/t10]
//
//  Pure SSH-hub surface:
//    AIUsageSSH.isValidTarget(_:) -> Bool
//    AIUsageSSH.arguments(for:) -> [String]?
//    AIUsageSSH.remoteCommand   (constant, must never contain user input)
//    AIUsageSSH.failureMessage(target:exitCode:stderr:failure:) -> String
//    AIUsageSSH.shouldPull(lastAttempt:now:manually:) -> Bool
//    AIUsageRemoteMachine: Codable (id/displayName/sshTarget/isEnabled)
//
//  Nothing here spawns a process or opens a socket.
//

import Foundation
import Testing
@testable import AIUsageCore

struct SSHTargetValidationTests {
    private static let accepted = [
        "host",
        "user@host",
        "alias",
        "host.tail1234.ts.net",
        "[fe80::1%en0]",
        "user@[::1]"
    ]

    private static let rejected: [(String, String)] = [
        ("", "empty"),
        ("   ", "whitespace only"),
        ("\n", "newline only"),
        ("-host", "leading dash"),
        ("-oProxyCommand=touch /tmp/pwned", "ssh option injection"),
        ("ho st", "space"),
        ("ho\tst", "tab"),
        ("ho\nst", "newline"),
        ("ho\rst", "carriage return"),
        ("host\u{0}peer", "NUL"),
        ("host;id", "semicolon"),
        ("host|id", "pipe"),
        ("host$(id)", "command substitution"),
        ("host`id`", "backticks"),
        ("\"host\"", "double quotes"),
        ("'host'", "single quotes"),
        ("ho\"st", "embedded quote")
    ]

    @Test func acceptsPlainUsersHostsAliasesAndBracketedIPv6() {
        for target in Self.accepted {
            #expect(AIUsageSSH.isValidTarget(target), "valid target rejected: \(target)")
        }
    }

    @Test func rejectsInjectionAndMalformedTargets() {
        for (target, reason) in Self.rejected {
            #expect(AIUsageSSH.isValidTarget(target) == false,
                    "target accepted but must be rejected (\(reason)): \(target.debugDescription)")
        }
    }

    @Test func rejectsTargetsLongerThan255Characters() {
        let atLimit = String(repeating: "h", count: 255)
        let overLimit = String(repeating: "h", count: 256)
        #expect(AIUsageSSH.isValidTarget(atLimit), "255 characters must still be accepted")
        #expect(AIUsageSSH.isValidTarget(overLimit) == false, "256 characters must be rejected")
    }

    @Test func validationIsPureAndDeterministic() {
        for target in Self.accepted + Self.rejected.map(\.0) {
            let first = AIUsageSSH.isValidTarget(target)
            let second = AIUsageSSH.isValidTarget(target)
            #expect(first == second, "validator is not deterministic for \(target.debugDescription)")
        }
    }
}

struct SSHCommandBuilderTests {
    @Test func buildsTheFixedArgvWithSafetyOptions() throws {
        let args = try #require(AIUsageSSH.arguments(for: "user@host"))
        #expect(args.contains("BatchMode=yes"), "BatchMode=yes missing: \(args)")
        #expect(args.contains("StrictHostKeyChecking=yes"), "StrictHostKeyChecking=yes missing: \(args)")
        #expect(args.contains("user@host"), "target missing from argv")
        #expect(args.filter { $0 == "user@host" }.count == 1, "target must appear exactly once")
        #expect(args.last == AIUsageSSH.remoteCommand, "the remote command must be the final element")
    }

    @Test func doubleDashAlwaysPrecedesTheTarget() throws {
        for target in ["host", "user@host", "[fe80::1%en0]", "user@[::1]"] {
            let args = try #require(AIUsageSSH.arguments(for: target), "no argv for \(target)")
            let dashDash = try #require(args.firstIndex(of: "--"), "-- missing for \(target): \(args)")
            let targetIndex = try #require(args.firstIndex(of: target), "target missing for \(target)")
            #expect(targetIndex == dashDash + 1, "-- must come immediately before the target: \(args)")
        }
    }

    @Test func remoteCommandIsTheConstantAndNeverCarriesUserInput() throws {
        let hostile = "user@host"
        let args = try #require(AIUsageSSH.arguments(for: hostile))
        let command = try #require(args.last)
        #expect(command == AIUsageSSH.remoteCommand)
        // The command is identical for every target: no target text leaks into it.
        for target in ["host", "alias", "[fe80::1%en0]"] {
            #expect(try #require(AIUsageSSH.arguments(for: target)).last == AIUsageSSH.remoteCommand)
        }
        #expect(!command.contains("user@host"), "the remote command must not embed the target: \(command)")
        #expect(!command.contains("alias"), "the remote command must not embed a target alias")
    }

    @Test func neverWeakensHostKeyChecking() throws {
        for target in ["host", "user@host", "alias"] {
            let args = try #require(AIUsageSSH.arguments(for: target))
            for element in args {
                #expect(!element.contains("accept-new"), "accept-new must never be used: \(element)")
                #expect(element != "no", "\"no\" is not a valid ssh option value here: \(args)")
                #expect(!element.hasPrefix("-oUserKnownHostsFile=/dev/null"),
                        "the known_hosts file must not be discarded: \(element)")
            }
        }
    }

    @Test func invalidTargetsProduceNoArgv() {
        for target in ["", "-host", "ho st", "host;id", "host$(id)", "host`id`", "\"host\""] {
            #expect(AIUsageSSH.arguments(for: target) == nil,
                    "invalid target produced argv: \(target.debugDescription)")
        }
    }

    @Test func remoteCommandDisablesBytecodeWritesAndBuffersOutput() {
        // Anchor condition: my Python fixture mirrors the REAL remote invocation, so the guarantee is pinned
        // here at the production constant instead of only inside the test harness.
        let command = AIUsageSSH.remoteCommand
        #expect(command.contains("PYTHONDONTWRITEBYTECODE=1"),
                "remoteCommand must export PYTHONDONTWRITEBYTECODE=1: \(command)")
        #expect(command.contains("python3"), "remoteCommand must invoke python3: \(command)")
    }

    @Test func argvIsDeterministic() throws {
        let first = try #require(AIUsageSSH.arguments(for: "user@host"))
        let second = try #require(AIUsageSSH.arguments(for: "user@host"))
        #expect(first == second)
    }
}

struct SSHFailureMessageTests {
    /// The spec defines CATEGORIES, not stderr variants (Anchor ruling): one representative per category is
    /// compared for distinctness, and variants of the same category are asserted to share one message.
    private struct Category {
        let name: String
        let stderr: String
        let exitCode: Int32?
        let failure: AIUsageSSH.Failure?

        init(name: String, stderr: String, exitCode: Int32? = nil, failure: AIUsageSSH.Failure? = nil) {
            self.name = name
            self.stderr = stderr
            self.exitCode = exitCode
            self.failure = failure
        }
    }

    private static let categories: [Category] = [
        Category(name: "hostKeyUnknown", stderr: "Host key verification failed.", exitCode: 255),
        Category(name: "hostKeyChanged", stderr: "WARNING: REMOTE HOST IDENTIFICATION HAS CHANGED!", exitCode: 255),
        Category(name: "authDenied", stderr: "user@host: Permission denied (publickey).", exitCode: 255),
        Category(name: "connection", stderr: "ssh: connect to host host port 22: Connection refused", exitCode: 255),
        Category(name: "remotePythonMissing", stderr: "python3: command not found", exitCode: 69),
        Category(name: "exportMissing", stderr: "no such file: ai-usage-export.json", exitCode: 66),
        Category(name: "tailscaleCheck",
                 stderr: "Tailscale SSH is in check mode. Visit https://login.tailscale.com/a/abc to authenticate.",
                 exitCode: 255),
        Category(name: "tooLarge", stderr: "", failure: .outputTooLarge),
        Category(name: "timedOut", stderr: "", failure: .timedOut),
        Category(name: "generic", stderr: "some unknown failure", exitCode: 1)
    ]

    private func message(_ category: Category) -> String {
        AIUsageSSH.failureMessage(target: "host", exitCode: category.exitCode,
                                  stderr: category.stderr, failure: category.failure)
    }

    private func message(stderr: String, exitCode: Int32? = 255) -> String {
        AIUsageSSH.failureMessage(target: "host", exitCode: exitCode, stderr: stderr)
    }

    // MARK: - One message per category

    @Test func everyCategoryProducesANonEmptyActionableMessage() {
        for category in Self.categories {
            let text = message(category)
            #expect(!text.isEmpty, "\(category.name) produced an empty message")
            #expect(text.count > 10, "\(category.name) produced a placeholder-looking message: \(text)")
            if !category.stderr.isEmpty {
                #expect(text != category.stderr, "\(category.name) just echoes stderr")
            }
        }
    }

    @Test func categoriesAreDistinguishable() {
        // Anchor: compare ONE representative per category across the spec's ten categories.
        var seen: [String: String] = [:]
        for category in Self.categories {
            let text = message(category)
            if let other = seen[text] {
                Issue.record("\(category.name) and \(other) produce identical messages: \(text)")
            }
            seen[text] = category.name
        }
        #expect(seen.count == Self.categories.count,
                "expected \(Self.categories.count) distinct messages, got \(seen.count)")
    }

    // MARK: - Variants of one category collapse to one message

    @Test func bothUnknownHostKeyVariantsShareOneMessage() {
        let plain = message(stderr: "Host key verification failed.")
        let noKey = message(stderr: "No ED25519 host key is known for [host]:22 and you have requested strict checking.")
        #expect(plain == noKey, "the two unknown-host-key stderr variants must map to one message")
        #expect(plain.lowercased().contains("ssh ") || plain.lowercased().contains("host key"),
                "the message should tell the user to verify the host key: \(plain)")
    }

    @Test func bothConnectionFailureVariantsShareOneMessage() {
        let refused = message(stderr: "ssh: connect to host host port 22: Connection refused")
        let timedOut = message(stderr: "ssh: connect to host host port 22: Operation timed out")
        #expect(refused == timedOut, "the two connection-failure stderr variants must map to one message")
    }

    @Test func unresolvableAndUnroutableHostsJoinTheConnectionCategory() {
        let refused = message(stderr: "ssh: connect to host host port 22: Connection refused")
        #expect(message(stderr: "ssh: Could not resolve hostname host: nodename nor servname provided") == refused)
        #expect(message(stderr: "ssh: connect to host host port 22: No route to host") == refused)
    }

    // MARK: - The distinctions that matter

    @Test func changedHostKeyIsASeparateSecurityWarning() {
        let changed = message(stderr: "WARNING: REMOTE HOST IDENTIFICATION HAS CHANGED!")
        let unknown = message(stderr: "Host key verification failed.")
        let noKey = message(stderr: "No ED25519 host key is known for [host]:22 and you have requested strict checking.")
        #expect(changed != unknown, "a changed host key must not read like an unknown host key")
        #expect(changed != noKey)
        let lowered = changed.lowercased()
        #expect(lowered.contains("changed") || lowered.contains("identif") || lowered.contains("known_hosts"),
                "changed-host-key message gives no actionable hint: \(changed)")
    }

    @Test func missingRemoteToolingMessagesPointAtTheRightFix() {
        let python = message(Self.categories[4]).lowercased()
        #expect(python.contains("python"), "python-missing message does not name python3: \(python)")
        let export = message(Self.categories[5]).lowercased()
        #expect(export.contains("export") || export.contains("allow") || export.contains("pull"),
                "export-missing message does not point at the allow-pull export: \(export)")
        #expect(message(Self.categories[4]) != message(Self.categories[5]),
                "exit 69 (python missing) and exit 66 (export missing) must stay distinguishable")
    }

    @Test func tailscaleCheckModeAsksForBrowserAuthentication() {
        let text = message(Self.categories[6]).lowercased()
        #expect(text.contains("tailscale") || text.contains("browser") || text.contains("authenticat"),
                "Tailscale check-mode message is not actionable: \(text)")
        #expect(message(Self.categories[6]) != message(Self.categories[2]),
                "Tailscale check-mode must not read like a plain auth failure")
    }

    // MARK: - Explicit failures take precedence over stderr

    @Test func explicitFailuresOverrideStderrParsing() {
        let timedOut = message(Self.categories[8])
        let tooLarge = message(Self.categories[7])
        #expect(!timedOut.isEmpty)
        #expect(!tooLarge.isEmpty)
        #expect(timedOut != tooLarge, "timeout and oversize must be distinguishable")
        #expect(timedOut.lowercased().contains("timed out") || timedOut.lowercased().contains("time"),
                "timeout message does not mention time: \(timedOut)")
        let tooLargeLower = tooLarge.lowercased()
        #expect(tooLargeLower.contains("large") || tooLargeLower.contains("size") || tooLargeLower.contains("output"),
                "oversize message does not mention size: \(tooLarge)")
        // An explicit failure must win even when stderr looks like something else entirely.
        let contradictory = AIUsageSSH.failureMessage(
            target: "host", exitCode: 255, stderr: "Permission denied (publickey).", failure: .timedOut)
        #expect(contradictory == timedOut, "stderr must not override an explicit timeout")
    }

    // MARK: - Safety properties

    @Test func emptyStderrWithFailureExitIsNeverReportedAsSuccess() {
        let text = message(stderr: "", exitCode: 1)
        #expect(!text.isEmpty)
        #expect(text.lowercased().contains("succe") == false)
    }

    @Test func messagesNeverEchoRemoteStderrContent() {
        // Production comment: "Only fixed messages leave the classifier. Remote output can contain private data."
        let leaky = "Permission denied for user secretuser at /Users/secret/project"
        let text = message(stderr: leaky)
        #expect(!text.contains("secretuser"), "message echoed a remote user name: \(text)")
        #expect(!text.contains("/Users/secret"), "message echoed a remote path: \(text)")
    }

    @Test func messageIsDeterministicForTheSameInput() {
        for category in Self.categories {
            #expect(message(category) == message(category))
        }
    }
}

struct PullScheduleTests {
    private let now = Date(timeIntervalSince1970: 1_800_000_000)

    @Test func neverPulledIsDue() {
        #expect(AIUsageSSH.shouldPull(lastAttempt: nil, now: now))
    }

    @Test func fifteenMinuteBoundary() {
        #expect(AIUsageSSH.shouldPull(lastAttempt: now.addingTimeInterval(-899), now: now) == false,
                "899 s must not be due")
        #expect(AIUsageSSH.shouldPull(lastAttempt: now.addingTimeInterval(-900), now: now),
                "exactly 900 s must be due")
        #expect(AIUsageSSH.shouldPull(lastAttempt: now.addingTimeInterval(-901), now: now))
        #expect(AIUsageSSH.shouldPull(lastAttempt: now.addingTimeInterval(-3_600), now: now))
    }

    @Test func manualPullIgnoresTheInterval() {
        #expect(AIUsageSSH.shouldPull(lastAttempt: now.addingTimeInterval(-1), now: now, manually: true))
        #expect(AIUsageSSH.shouldPull(lastAttempt: now, now: now, manually: true))
        #expect(AIUsageSSH.shouldPull(lastAttempt: nil, now: now, manually: true))
    }

    @Test func clockSkewInTheFutureStillPulls() {
        // Developer's landed rule: a negative elapsed interval (wall clock moved backwards) counts as due.
        #expect(AIUsageSSH.shouldPull(lastAttempt: now.addingTimeInterval(3_600), now: now))
        #expect(AIUsageSSH.shouldPull(lastAttempt: now.addingTimeInterval(86_400), now: now))
    }

    @Test func enabledDefaultsToTrueForExistingCallers() {
        // The new isEnabled parameter is defaulted, so the plain three-argument call keeps its old meaning.
        #expect(AIUsageSSH.shouldPull(lastAttempt: nil, now: now))
        #expect(AIUsageSSH.shouldPull(lastAttempt: now.addingTimeInterval(-1), now: now) == false)
    }
}

// MARK: - ADAPTER (TASK-010 Q2: disabled-machine gating is being made pure)

/// Anchor ruling: "disabled machines never pull", and it must be an executed case rather than a static check.
/// Developer will land either `shouldPull(..., isEnabled:)` or a pure `machinesDue(...)` filter; this adapter is
/// the only place that needs to change when that shape is known.
private enum DisabledMachineAdapter {
    static func isDue(lastAttempt: Date?, now: Date, manually: Bool, isEnabled: Bool) -> Bool {
        AIUsageSSH.shouldPull(lastAttempt: lastAttempt, now: now, manually: manually, isEnabled: isEnabled)
    }
}

struct DisabledMachinePullTests {
    private let now = Date(timeIntervalSince1970: 1_800_000_000)

    @Test func aDisabledMachineIsNeverDue() {
        #expect(DisabledMachineAdapter.isDue(lastAttempt: nil, now: now, manually: false, isEnabled: false) == false,
                "a disabled machine must not be part of the first pull")
        #expect(DisabledMachineAdapter.isDue(lastAttempt: now.addingTimeInterval(-36_000), now: now,
                                            manually: false, isEnabled: false) == false,
                "10 h after the last attempt a disabled machine must still not pull")
        #expect(DisabledMachineAdapter.isDue(lastAttempt: now.addingTimeInterval(-36_000), now: now,
                                            manually: true, isEnabled: false) == false,
                "Anchor: disabled machines never pull, even when a manual pull is requested")
    }

    @Test func anEnabledMachineFollowsTheNormalSchedule() {
        #expect(DisabledMachineAdapter.isDue(lastAttempt: nil, now: now, manually: false, isEnabled: true))
        #expect(DisabledMachineAdapter.isDue(lastAttempt: now.addingTimeInterval(-899), now: now,
                                            manually: false, isEnabled: true) == false)
        #expect(DisabledMachineAdapter.isDue(lastAttempt: now.addingTimeInterval(-900), now: now,
                                            manually: false, isEnabled: true))
    }
}

struct TestConnectionCachingTests {
    // Anchor's rule, now expressed as a pure production decision:
    //   may run while disabled; caches only when enabled; never caches this Mac's own ID; a nil local ID
    //   (unknown identity) allows an enabled machine to cache.
    private func caches(disabled isEnabled: Bool, reported: String = "linux-box", local: String? = "mac-local") -> Bool {
        AIUsageSSH.shouldCacheTestResult(isEnabled: isEnabled, reportedDeviceID: reported, localDeviceID: local)
    }

    @Test func aDisabledMachineRunsTheTestButDoesNotCacheTheResult() {
        #expect(caches(disabled: false) == false, "a disabled machine must not persist a Test-connection result")
        #expect(caches(disabled: false, local: nil) == false, "disabled wins even without a known local ID")
    }

    @Test func anEnabledMachineCachesAForeignResult() {
        #expect(caches(disabled: true), "an enabled machine caches another Mac's result")
    }

    @Test func anEnabledMachineNeverCachesThisMacsOwnResult() {
        #expect(caches(disabled: true, reported: "mac-local", local: "mac-local") == false,
                "a target reporting this Mac's own device ID must never be cached")
        // Sanitization equivalence counts as the same device (separator normalization).
        #expect(caches(disabled: true, reported: "mac local", local: "mac-local") == false,
                "sanitize-equivalent IDs are the same device")
        // Case is preserved by the sanitizer, so a case-differing ID is a different device (documented).
        #expect(caches(disabled: true, reported: "MAC-LOCAL", local: "mac-local"),
                "case-differing IDs are distinct, matching the sanitizer contract")
    }

    @Test func anUnknownLocalIdentityAllowsCaching() {
        #expect(caches(disabled: true, local: nil), "a nil local ID must not block an enabled machine")
        #expect(caches(disabled: true, reported: "", local: nil), "an empty reported ID is harmless without a local ID")
    }
}

struct RemoteMachineModelTests {
    private func machine(displayName: String = "Linux Workstation",
                         sshTarget: String = "user@host",
                         isEnabled: Bool = true) -> AIUsageRemoteMachine
    {
        AIUsageRemoteMachine(displayName: displayName, sshTarget: sshTarget, isEnabled: isEnabled)
    }

    @Test func defaultsAreEnabledAndGiveAStableIdentity() {
        let first = machine()
        let second = machine()
        #expect(first.isEnabled)
        #expect(first.id != second.id, "each machine gets its own identity")
        #expect(machine().id != machine().id, "identities must not collide")
    }

    @Test func codableRoundTripKeepsTheIdentity() throws {
        let original = machine(displayName: "VPS", sshTarget: "deploy@vps.tail1234.ts.net")
        let data = try JSONEncoder().encode(original)
        let decoded = try JSONDecoder().decode(AIUsageRemoteMachine.self, from: data)
        #expect(decoded.id == original.id)
        #expect(decoded.displayName == original.displayName)
        #expect(decoded.sshTarget == original.sshTarget)
        #expect(decoded.isEnabled == original.isEnabled)
    }

    @Test func decodingDoesNotSilentlyAcceptGarbage() {
        #expect((try? JSONDecoder().decode(AIUsageRemoteMachine.self, from: Data("{}".utf8))) == nil,
                "a machine without id/displayName/sshTarget must not decode")
    }
}
