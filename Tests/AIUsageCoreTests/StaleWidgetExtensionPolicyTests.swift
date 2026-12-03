import Foundation
import Testing
@testable import AIUsageCore

// TASK-026 — pure "which widget-extension processes are stale" decision (RC1).
//
// The live bug: an in-place upgrade to 0.2.0 (build 277) left the 276 `PowerNotchWidgetsExtension` suspended in
// `runningboardd`, so `chronod` rejected every reload with `bundleStubNotSupported("Bundle version did not match")`
// while the app looked healthy. The app-side half (LSRegisterURL, libproc, SIGTERM, delayed reload) is static-checked;
// THIS file covers the decision that must be right, because a wrong decision either kills healthy processes at
// launch or leaves the stale one alive forever.
//
// Landed signing (Developer, in flight):
//   AIUsageWidgetStaleExtensionPolicy.ExpectedBinary(expectedPath:expectedDev:expectedIno:diskChangedAt:)
//   AIUsageWidgetStaleExtensionPolicy.Candidate(pid:uid:executablePath:mappedDev:mappedIno:startedAt:)
//   static stalePIDs(expected:candidates:currentPID:currentUID:) -> [Int32]
// The local fixtures below exist only to keep the cases readable; the adapter maps them one-to-one.
struct StaleProcessFixture {
    var pid: Int32
    var uid: UInt32
    var executablePath: String
    var startedAt: TimeInterval?
    var mappedDev: Int32?
    var mappedIno: UInt64?
}

struct ExpectedInstallFixture {
    var path: String
    var dev: Int32
    var ino: UInt64
    var diskChangedAt: TimeInterval
}

private enum StalePolicy {
    static func stalePIDs(
        processes: [StaleProcessFixture],
        expected: ExpectedInstallFixture,
        currentPID: Int32,
        currentUID: UInt32
    ) -> [Int32] {
        AIUsageWidgetStaleExtensionPolicy.stalePIDs(
            expected: .init(
                expectedPath: expected.path, expectedDev: expected.dev,
                expectedIno: expected.ino, diskChangedAt: expected.diskChangedAt
            ),
            candidates: processes.map {
                .init(
                    pid: $0.pid, uid: $0.uid, executablePath: $0.executablePath,
                    mappedDev: $0.mappedDev, mappedIno: $0.mappedIno, startedAt: $0.startedAt
                )
            },
            currentPID: currentPID,
            currentUID: currentUID
        )
    }
}

private let widgetPath = "/Applications/powerNotch.app/Contents/PlugIns/PowerNotchWidgetsExtension.appex/Contents/MacOS/PowerNotchWidgetsExtension"
private let diskChanged: TimeInterval = 1_800_000_000
private let expectedDev: Int32 = 16_777_220
private let expectedIno: UInt64 = 999_001

private func expected(diskChangedAt: TimeInterval = diskChanged) -> ExpectedInstallFixture {
    ExpectedInstallFixture(path: widgetPath, dev: expectedDev, ino: expectedIno, diskChangedAt: diskChangedAt)
}

private func process(
    pid: Int32 = 4_242,
    uid: UInt32 = 501,
    path: String? = nil,
    startedAt: TimeInterval? = diskChanged + 60,
    dev: Int32? = expectedDev,
    ino: UInt64? = expectedIno
) -> StaleProcessFixture {
    StaleProcessFixture(
        pid: pid, uid: uid, executablePath: path ?? widgetPath, startedAt: startedAt,
        mappedDev: dev, mappedIno: ino
    )
}

private func stale(
    _ processes: [StaleProcessFixture],
    currentPID: Int32 = 1_000,
    currentUID: UInt32 = 501,
    diskChangedAt: TimeInterval = diskChanged
) -> [Int32] {
    StalePolicy.stalePIDs(
        processes: processes, expected: expected(diskChangedAt: diskChangedAt),
        currentPID: currentPID, currentUID: currentUID
    )
}

struct StaleWidgetExtensionPolicyTests {
    @Test func aMatchingInodeIsNeverStale() {
        #expect(stale([process()]).isEmpty, "the running current build was flagged as stale")
        // Identity is authoritative when present: even an old start time cannot make a matching inode stale.
        #expect(stale([process(startedAt: diskChanged - 600)]).isEmpty,
                "a matching (dev, ino) was flagged stale because of its start time")
    }

    /// The live bug: the pre-upgrade inode is unlinked on disk but its process is still running.
    @Test func aSamePathProcessWithTheOldInodeIsStale() {
        let old = process(startedAt: diskChanged - 3_600, ino: expectedIno &- 1)
        #expect(stale([old]) == [4_242], "the surviving pre-upgrade inode was not flagged")
    }

    @Test func aForeignPathWithADifferentInodeIsStale() {
        let derivedData = process(
            pid: 4_243,
            path: "/Users/dev/Library/Developer/Xcode/DerivedData/pn/Build/Products/Debug/powerNotch.app/Contents/PlugIns/PowerNotchWidgetsExtension.appex/Contents/MacOS/PowerNotchWidgetsExtension",
            dev: 1, ino: 12_345
        )
        #expect(stale([derivedData]) == [4_243], "a foreign DerivedData extension was not flagged")
    }

    @Test func aDifferentDeviceWithTheExpectedInodeIsStale() {
        // Same inode number on a different filesystem is a different file, which is why dev is part of the key.
        let otherVolume = process(dev: expectedDev + 1, ino: expectedIno)
        #expect(stale([otherVolume]) == [4_242], "dev was ignored when comparing identity")
    }

    /// Dead, sentinel, self and other-user processes are never ours to kill.
    @Test func deadSelfAndOtherUserProcessesAreIgnored() {
        #expect(stale([process(pid: 0, ino: 1)]).isEmpty, "pid 0 was considered")
        #expect(stale([process(pid: -5, ino: 1)]).isEmpty, "a negative pid was considered")
        #expect(stale([process(pid: 1_000, ino: 1)], currentPID: 1_000).isEmpty, "the app itself was flagged")
        #expect(stale([process(uid: 0, ino: 1)]).isEmpty, "another user's process was flagged")
    }

    @Test func processesThatAreNotTheWidgetExtensionAreIgnored() {
        let others = [
            process(pid: 11, path: "/usr/bin/perl", ino: 1),
            process(pid: 12, path: "/Applications/powerNotch.app/Contents/MacOS/powerNotch", ino: 1),
            process(pid: 13, path: "/Applications/Other.app/Contents/MacOS/OtherWidgetExtension", ino: 1),
        ]
        #expect(stale(others).isEmpty, "a non-widget process was flagged: \(stale(others))")
    }

    /// When the mapped inode is unavailable (nil or 0 — 0 means "unknown" on macOS, not inode zero), the decision
    /// falls back to path + start time.
    @Test func withoutAnInodeAForeignPathIsStale() {
        #expect(stale([process(path: "/tmp/powerNotch.app/Contents/PlugIns/PowerNotchWidgetsExtension.appex/Contents/MacOS/PowerNotchWidgetsExtension", startedAt: diskChanged + 60, ino: nil)]).count == 1,
                "a foreign path was kept when the inode was unknown")
        #expect(stale([process(pid: 5_001, startedAt: diskChanged + 60, ino: 0)]).isEmpty,
                "a same-path process started after the disk change was flagged when the inode was 0")
    }

    @Test func withoutAnInodeASamePathProcessFromBeforeTheUpgradeIsStale() {
        let preUpgrade = process(startedAt: diskChanged - 1, ino: nil)
        #expect(stale([preUpgrade]) == [4_242], "a same-path process started before the upgrade was kept")

        let postUpgrade = process(pid: 4_244, startedAt: diskChanged, ino: nil)
        #expect(stale([postUpgrade]).isEmpty, "a process started exactly at the disk change was flagged (boundary)")
    }

    /// Anchor: unknown vnode identity is `mappedDev == nil || mappedIno == nil || mappedIno == 0`. A missing *dev*
    /// is as unknown as a missing inode - treating it as "matches by default" would keep a foreign binary alive.
    @Test func aMissingMappedDeviceIsAlsoUnknownIdentity() {
        let foreignNoDev = process(path: "/tmp/Elsewhere.app/Contents/PlugIns/PowerNotchWidgetsExtension.appex/Contents/MacOS/PowerNotchWidgetsExtension", dev: nil, ino: expectedIno)
        #expect(stale([foreignNoDev]).count == 1, "a foreign path with no mapped dev was kept")

        let samePathOldStart = process(startedAt: diskChanged - 60, dev: nil, ino: expectedIno)
        #expect(stale([samePathOldStart]).count == 1,
                "with no mapped dev the start time must decide, and this process predates the install")
    }

    /// Anchor: the time fallback only applies when there is a disk-change time to compare against
    /// (`diskChangedAt > 0`). With no such time the policy must NOT guess staleness from `startedAt`.
    @Test func anAbsentDiskChangeTimeDisablesTheTimeFallback() {
        let ancient = process(startedAt: 1_000.0, ino: nil)
        #expect(stale([ancient], diskChangedAt: 0.0).isEmpty,
                "a process was flagged stale using a start time with nothing to compare it to")
        // And the same process IS stale once a real install time is known - proving the guard, not luck.
        #expect(stale([ancient]).count == 1, "the same process was not flagged once diskChangedAt is real")
    }

    @Test func theResultIsDeduplicatedAndDeterministic() {
        let processes = [
            process(pid: 900, ino: 1), process(pid: 900, ino: 1),
            process(pid: 700, ino: 2), process(pid: 800, ino: 3),
        ]
        let first = stale(processes)
        let second = stale(processes)
        #expect(first == second, "the policy is not deterministic: \(first) vs \(second)")
        #expect(first.count == Set(first).count, "duplicate PIDs in \(first)")
        #expect(first == first.sorted(), "the output order is not stable: \(first)")
        #expect(Set(first) == Set([900, 700, 800]), "wrong set of stale PIDs: \(first)")
    }

    @Test func anEmptyProcessListYieldsNothing() {
        #expect(stale([]).isEmpty)
    }
}
