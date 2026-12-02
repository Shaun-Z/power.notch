//
//  SSHClassifyTests.swift  [DRAFT for TASK-011 — verification/drafts/t11]
//
//  TASK-011 splits `AIUsageSSH.failureMessage` into a pure classifier plus a message formatter:
//      AIUsageSSH.classify(exitCode:stderr:failure:) -> AIUsageSSH.FailureCategory
//      AIUsageSSH.message(for: Category, target: String) -> String
//      AIUsageSSH.failureMessage(target:exitCode:stderr:failure:)   // stays a composition of the two
//
//  Three things are pinned here:
//    1. classification: every representative AND every variant used in `SSHCoreTests` lands in the right
//       category (the same stderr strings, so the two suites cannot drift apart);
//    2. byte-identical messages: the golden table below was transcribed from the pre-split implementation, so a
//       refactor that "improves" a single character fails this test;
//    3. category NAMES are stable, because they are public log fields: `String(describing:)` of each case is
//       asserted literally, so a rename breaks a test instead of silently changing the log vocabulary.
//
//  The existing message tests in `SSHCoreTests` stay untouched.
//

import Foundation
import Testing
@testable import AIUsageCore

// MARK: - ADAPTER (fill the case symbols once the enum lands; names are asserted, symbols are not)

private enum CategoryTable {
    static let hostKeyUnknown = AIUsageSSH.FailureCategory.hostKeyUnknown
    static let hostKeyChanged = AIUsageSSH.FailureCategory.hostKeyChanged
    static let authDenied = AIUsageSSH.FailureCategory.authDenied
    static let connection = AIUsageSSH.FailureCategory.connection
    static let exportMissing = AIUsageSSH.FailureCategory.exportMissing
    static let deviceIDUnavailable = AIUsageSSH.FailureCategory.deviceIDUnavailable
    static let remotePythonMissing = AIUsageSSH.FailureCategory.remotePythonMissing
    static let tailscaleCheck = AIUsageSSH.FailureCategory.tailscaleCheck
    static let outputTooLarge = AIUsageSSH.FailureCategory.outputTooLarge
    static let timedOut = AIUsageSSH.FailureCategory.timedOut
    static let generic = AIUsageSSH.FailureCategory.generic

    /// The log-facing name of each category. These are the strings that appear in `os.Logger` output, so they
    /// are a public contract, not an implementation detail.
    static let expectedNames: [(serverLabel: String, expected: String)] = [
        ("hostKeyUnknown", "hostKeyUnknown"),
        ("hostKeyChanged", "hostKeyChanged"),
        ("authDenied", "authDenied"),
        ("connection", "connection"),
        ("exportMissing", "exportMissing"),
        ("remotePythonMissing", "remotePythonMissing"),
        ("tailscaleCheck", "tailscaleCheck"),
        ("outputTooLarge", "outputTooLarge"),
        ("timedOut", "timedOut"),
        ("generic", "generic")
    ]
}

struct SSHClassifyTests {
    // MARK: - Inputs (identical to the strings used by SSHFailureMessageTests)

    private struct Sample {
        let stderr: String
        let exitCode: Int32?
        let failure: AIUsageSSH.Failure?
        let expected: AIUsageSSH.FailureCategory

        init(_ stderr: String, exitCode: Int32? = 255, failure: AIUsageSSH.Failure? = nil,
             expected: AIUsageSSH.FailureCategory) {
            self.stderr = stderr
            self.exitCode = exitCode
            self.failure = failure
            self.expected = expected
        }
    }

    private var samples: [Sample] {
        [
            // representatives
            Sample("Host key verification failed.", expected: CategoryTable.hostKeyUnknown),
            Sample("WARNING: REMOTE HOST IDENTIFICATION HAS CHANGED!", expected: CategoryTable.hostKeyChanged),
            Sample("user@host: Permission denied (publickey).", expected: CategoryTable.authDenied),
            Sample("ssh: connect to host host port 22: Connection refused", expected: CategoryTable.connection),
            Sample("no such file: ai-usage-export.json", exitCode: 66, expected: CategoryTable.exportMissing),
            Sample("python3: command not found", exitCode: 69, expected: CategoryTable.remotePythonMissing),
            Sample("Tailscale SSH is in check mode. Visit https://login.tailscale.com/a/abc to authenticate.",
                   expected: CategoryTable.tailscaleCheck),
            Sample("", exitCode: nil, failure: .outputTooLarge, expected: CategoryTable.outputTooLarge),
            Sample("", exitCode: nil, failure: .timedOut, expected: CategoryTable.timedOut),
            Sample("some unknown failure", exitCode: 1, expected: CategoryTable.generic),
            // variants that must collapse into the same category
            Sample("No ED25519 host key is known for [host]:22 and you have requested strict checking.",
                   expected: CategoryTable.hostKeyUnknown),
            Sample("ssh: connect to host host port 22: Operation timed out", expected: CategoryTable.connection),
            Sample("ssh: Could not resolve hostname host: nodename nor servname provided",
                   expected: CategoryTable.connection),
            Sample("ssh: connect to host host port 22: No route to host", expected: CategoryTable.connection)
        ]
    }

    @Test func everyRepresentativeAndVariantClassifiesToItsCategory() throws {
        for sample in samples {
            let expected = sample.expected
            let actual = AIUsageSSH.classify(exitCode: sample.exitCode, stderr: sample.stderr,
                                             failure: sample.failure)
            #expect(actual == expected,
                    "\(sample.stderr.prefix(60).debugDescription) classified as \(actual), expected \(expected)")
        }
    }

    @Test func explicitFailuresWinOverStderr() throws {
        let timedOut = CategoryTable.timedOut
        let tooLarge = CategoryTable.outputTooLarge
        #expect(AIUsageSSH.classify(exitCode: 255, stderr: "Permission denied (publickey).",
                                    failure: .timedOut) == timedOut,
                "an explicit timeout must beat a stderr that looks like an auth failure")
        #expect(AIUsageSSH.classify(exitCode: 66, stderr: "Host key verification failed.",
                                    failure: .outputTooLarge) == tooLarge,
                "an explicit oversize must beat a stderr that looks like a host-key failure")
    }

    @Test func exitCodesBeatStderrText() throws {
        // 66/69 come from the remote script's own contract, not from ssh's wording.
        #expect(AIUsageSSH.classify(exitCode: 66, stderr: "Host key verification failed.")
                == CategoryTable.exportMissing)
        #expect(AIUsageSSH.classify(exitCode: 69, stderr: "Host key verification failed.")
                == CategoryTable.remotePythonMissing)
    }

    // MARK: - Category names are a public log contract

    @Test func categoryNamesAreStable() {
        // `FailureCategory` is a String-backed enum whose values appear in `os.Logger` output, so both the raw
        // value AND the case spelling are a public contract: a rename must fail here rather than silently change
        // the log vocabulary that users and support scripts grep for.
        let pairs: [(AIUsageSSH.FailureCategory, String)] = [
            (CategoryTable.hostKeyUnknown, "hostKeyUnknown"),
            (CategoryTable.hostKeyChanged, "hostKeyChanged"),
            (CategoryTable.authDenied, "authDenied"),
            (CategoryTable.connection, "connection"),
            (CategoryTable.exportMissing, "exportMissing"),
            (CategoryTable.deviceIDUnavailable, "deviceIDUnavailable"),
            (CategoryTable.remotePythonMissing, "remotePythonMissing"),
            (CategoryTable.tailscaleCheck, "tailscaleCheck"),
            (CategoryTable.outputTooLarge, "outputTooLarge"),
            (CategoryTable.timedOut, "timedOut"),
            (CategoryTable.generic, "generic")
        ]
        for (category, expected) in pairs {
            #expect(category.rawValue == expected,
                    "rawValue changed to \(category.rawValue); log fields would change vocabulary")
            #expect(String(describing: category) == expected,
                    "case name changed to \(String(describing: category))")
        }
    }

    @Test func allTenCategoriesAreDistinct() throws {
        let wired: [AIUsageSSH.FailureCategory] = [
            CategoryTable.hostKeyUnknown, CategoryTable.hostKeyChanged, CategoryTable.authDenied,
            CategoryTable.connection, CategoryTable.exportMissing, CategoryTable.remotePythonMissing,
            CategoryTable.deviceIDUnavailable, CategoryTable.tailscaleCheck,
            CategoryTable.outputTooLarge, CategoryTable.timedOut, CategoryTable.generic
        ]
        #expect(wired.count == 11, "eleven pinned categories incl. exit-70 deviceIDUnavailable")
        #expect(Set(wired.map(\.rawValue)).count == 11, "two categories share a raw value")
    }

    // MARK: - Messages are byte-identical to the pre-split implementation

    /// Golden table transcribed from `failureMessage` BEFORE the split (TASK-010 tree). Any change here is a
    /// behaviour change for the user, so it must be a deliberate edit to this table.
    private static let goldenMessages: [(name: String, category: AIUsageSSH.FailureCategory, expected: String)] = [
        ("timedOut", CategoryTable.timedOut, "The SSH pull timed out after 120 seconds."),
        ("tooLarge", CategoryTable.outputTooLarge, "The remote usage snapshot is too large (limit: 10 MB)."),
        ("exportMissing", CategoryTable.exportMissing, "Enable ‘Allow other Macs to pull’ in PowerNotch on that Mac."),
        ("pythonMissing", CategoryTable.remotePythonMissing, "The remote Linux machine needs python3."),
        ("hostKeyChanged", CategoryTable.hostKeyChanged,
         "The SSH host key changed. Verify the host’s identity before reconnecting."),
        ("hostKeyUnknown", CategoryTable.hostKeyUnknown,
         "Run `ssh host` once in Terminal to verify the host key."),
        ("tailscaleCheck", CategoryTable.tailscaleCheck,
         "Tailscale SSH requires browser authentication. Connect in Terminal and complete the check first."),
        ("authFailed", CategoryTable.authDenied, "SSH authentication failed. Set up key or agent auth for this machine."),
        ("connection", CategoryTable.connection, "Couldn’t connect. Check that SSH, Remote Login, or Tailscale is on."),
        ("generic", CategoryTable.generic, "The SSH pull failed. Check the connection in Terminal.")
    ]

    @Test func messageForCategoryIsByteIdenticalToThePreSplitOutput() throws {
        for row in Self.goldenMessages {
            let category = row.category
            let produced = AIUsageSSH.message(for: category, target: "host")
            #expect(produced == row.expected,
                    "\(row.name) message changed.\n  got: \(produced)\n  expected: \(row.expected)")
        }
    }

    @Test func hostKeyMessageInterpolatesTheTargetExactlyOnce() throws {
        let category = CategoryTable.hostKeyUnknown
        let produced = AIUsageSSH.message(for: category, target: "user@example.ts.net")
        #expect(produced == "Run `ssh user@example.ts.net` once in Terminal to verify the host key.")
        // One occurrence of a separator yields two components, so "exactly once" is 2 (Anchor-approved).
        #expect(produced.components(separatedBy: "user@example.ts.net").count == 2,
                "the target should appear exactly once: \(produced)")
    }

    // MARK: - `failureMessage` is exactly the composition

    @Test func failureMessageIsTheCompositionOfClassifyAndMessage() throws {
        for sample in samples {
            let category = sample.expected
            let composed = AIUsageSSH.failureMessage(target: "host", exitCode: sample.exitCode,
                                                     stderr: sample.stderr, failure: sample.failure)
            let direct = AIUsageSSH.message(for: category, target: "host")
            #expect(composed == direct,
                    "failureMessage diverged from message(for:classify()): \(composed) != \(direct)")
        }
    }

    @Test func classificationIsPureAndDeterministic() throws {
        for sample in samples {
            let first = AIUsageSSH.classify(exitCode: sample.exitCode, stderr: sample.stderr,
                                           failure: sample.failure)
            let second = AIUsageSSH.classify(exitCode: sample.exitCode, stderr: sample.stderr,
                                            failure: sample.failure)
            #expect(first == second)
        }
    }
}
