//
//  StderrAllowlistTests.swift
//
//  TASK-011 review: `safeStderrFirstLine` moved into AIUsageCore as a pure function, so the privacy properties of
//  the stderr allowlist are EXECUTED here rather than only inspected by `audit-t11` L7 (which stays as
//  supplementary coverage of the app-target call site).
//
//  Contract:
//    * the three recognised OpenSSH first lines pass through unchanged;
//    * anything else - arbitrary text, a token-like string, an auth URL, a filesystem path - returns "";
//    * the candidate is cut at the first CR/LF;
//    * the candidate is bounded at 512 bytes, so nothing longer can ever match.
//

import Foundation
import Testing
@testable import AIUsageCore

// MARK: - ADAPTER (one line when the helper lands in AIUsageCore)

private enum StderrAllowlist {
    static func sanitized(_ raw: String, target: String = "user@host") -> String {
        AIUsageSSH.safeStderrFirstLine(Data(raw.utf8), target: target)
    }
}

struct StderrAllowlistTests {
    // MARK: - Recognised lines pass

    @Test func recognisedHostKeyLinesPassThrough() {
        #expect(StderrAllowlist.sanitized("Host key verification failed.") == "Host key verification failed.")
        #expect(StderrAllowlist.sanitized("WARNING: REMOTE HOST IDENTIFICATION HAS CHANGED!")
                == "WARNING: REMOTE HOST IDENTIFICATION HAS CHANGED!")
    }

    @Test func recognisedNoHostKeyLinePassesForTheConfiguredHost() {
        let line = "No ED25519 host key is known for host and you have requested strict checking."
        #expect(StderrAllowlist.sanitized(line, target: "user@host") == line)
        // A different key type is equally recognised.
        let ecdsa = "No ECDSA host key is known for host and you have requested strict checking."
        #expect(StderrAllowlist.sanitized(ecdsa, target: "user@host") == ecdsa)
    }

    // MARK: - Everything else is omitted

    @Test func arbitraryRemoteTextIsOmitted() {
        #expect(StderrAllowlist.sanitized("some random remote output") == "")
        #expect(StderrAllowlist.sanitized("Permission denied (publickey).") == "",
                "an auth failure line must not become a log payload")
    }

    @Test func tokenLikeStringsAreOmitted() {
        #expect(StderrAllowlist.sanitized("sk-ant-oat01-abcdefghijklmnop") == "")
        #expect(StderrAllowlist.sanitized("Authorization: Bearer eyJhbGciOiJIUzI1NiIsInR5cCI6") == "")
    }

    @Test func authURLsAreOmitted() {
        #expect(StderrAllowlist.sanitized("Visit https://login.tailscale.com/a/abc123 to authenticate") == "")
        #expect(StderrAllowlist.sanitized("open https://github.com/login/device?code=1234") == "")
    }

    @Test func pathsAreOmitted() {
        #expect(StderrAllowlist.sanitized("/Users/someone/Library/Application Support/powerNotch/export/x.json") == "")
        #expect(StderrAllowlist.sanitized("cat: /etc/passwd: Permission denied") == "")
    }

    @Test func aRecognisedPrefixWithInjectedSuffixIsOmitted() {
        // The allowlist is an EXACT match, not a prefix match: appending data must disqualify the line.
        #expect(StderrAllowlist.sanitized("Host key verification failed. token=sk-ant-oat01-secret") == "")
    }

    // MARK: - CR/LF cut

    @Test func candidateStopsAtTheFirstLineBreak() {
        let multi = "Host key verification failed.\nssh: something else happened\r\nand more"
        #expect(StderrAllowlist.sanitized(multi) == "Host key verification failed.",
                "only the first line may survive")
        // A first line that is not allowlisted stays omitted even when a later line is recognised.
        #expect(StderrAllowlist.sanitized("noise\nHost key verification failed.") == "")
    }

    // MARK: - 512-byte bound

    @Test func overlongInputCanNeverMatch() {
        let padded = "Host key verification failed." + String(repeating: " ", count: 600)
        #expect(StderrAllowlist.sanitized(padded) == "",
                "a >512-byte line must be truncated before matching, so it cannot pass the allowlist")
        #expect(StderrAllowlist.sanitized(String(repeating: "A", count: 1_024)) == "")
    }

    @Test func binaryAndNonUTF8InputIsOmitted() {
        #expect(AIUsageSSH.safeStderrFirstLine(Data([0xff, 0xfe, 0x00, 0x01]), target: "user@host") == "",
                "invalid UTF-8 must not reach the log")
    }
}
