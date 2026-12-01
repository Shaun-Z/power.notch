//
//  PrivateFileStoreTests.swift  [DRAFT for TASK-010 — verification/drafts/t10]
//
//  Anchor's blocking item: the private file writer moves back into AIUsageCore with an INJECTABLE directory so
//  the export-file contract becomes an executed test instead of a static inspection of an app-target store.
//
//      writePrivateFile(_ data: Data, named: String, in directory: URL) throws
//      removePrivateFile(named: String, in directory: URL) throws
//      writeExportSnapshot(_ snapshot: AIUsageDeviceSyncSnapshot, in directory: URL,
//                          previous: AIUsageDeviceSyncSnapshot?, now: Date) throws -> Bool
//      removeExportSnapshot(in directory: URL) throws
//
//  Covered here: symlink refusal, 0700/0600 with no widening on overwrite, atomicity with no temp residue on
//  failure, `named` validation, export write-skip, and export removal. The app store stays a thin caller and is
//  still covered by static audit X6/X7.
//

import Darwin
import Foundation
import Testing
@testable import AIUsageCore

// MARK: - ADAPTER (fill in the enclosing type once the seam lands; the function names are Anchor's)

private enum FileStoreAdapter {
    @discardableResult
    static func write(_ data: Data, named name: String, in directory: URL) throws -> URL {
        try AIUsageMultiDeviceSync.writePrivateFile(data, named: name, in: directory)
    }

    static func remove(named name: String, in directory: URL) throws {
        try AIUsageMultiDeviceSync.removePrivateFile(named: name, in: directory)
    }

    /// Returns true when the file was written (i.e. write-skip did not apply).
    @discardableResult
    static func writeExport(
        _ snapshot: AIUsageDeviceSyncSnapshot, in directory: URL,
        previous: AIUsageDeviceSyncSnapshot?, now: Date
    ) throws -> Bool {
        try AIUsageMultiDeviceSync.writeExportSnapshot(snapshot, in: directory, previous: previous, now: now)
    }

    static func removeExport(in directory: URL) throws {
        try AIUsageMultiDeviceSync.removeExportSnapshot(in: directory)
    }
}

struct PrivateFileStoreTests {
    private static let exportName = "device-snapshot.json"
    private let referenceNow = Date(timeIntervalSince1970: 1_800_000_000)

    // MARK: - Helpers

    private func makeTempDir() throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("powernotch-t10-fs-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private func cleanup(_ dir: URL) {
        try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: dir.path)
        try? FileManager.default.removeItem(at: dir)
    }

    private func mode(_ url: URL) throws -> mode_t {
        var info = stat()
        guard lstat(url.path, &info) == 0 else {
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
        }
        return info.st_mode & 0o777
    }

    private func listing(_ dir: URL) -> [String] {
        (try? FileManager.default.contentsOfDirectory(atPath: dir.path))?.sorted() ?? []
    }

    private func snapshot(tokens: Int64 = 100, updatedAt: Date? = nil) -> AIUsageDeviceSyncSnapshot {
        AIUsageMultiDeviceSync.makeSnapshot(
            deviceID: "mac-local",
            deviceName: "Studio",
            updatedAt: updatedAt ?? referenceNow,
            utcHourBucketsByProvider: [
                "claude": ["2026-12-01T10": AIUsageDailyBucket(tokens: tokens, cost: 0.1, requests: 1)]
            ]
        )
    }

    // MARK: - Symlink refusal

    @Test func symlinkTargetIsRefusedAndNotFollowed() throws {
        let dir = try makeTempDir()
        defer { cleanup(dir) }

        let victim = dir.appendingPathComponent("victim.txt")
        try Data("original".utf8).write(to: victim)
        let link = dir.appendingPathComponent(Self.exportName)
        #expect(symlink(victim.path, link.path) == 0)

        var threw = false
        do {
            try FileStoreAdapter.write(Data("attacker".utf8), named: Self.exportName, in: dir)
        } catch {
            threw = true
        }
        #expect(threw, "writing onto a symlink must be refused")
        let victimContents = try String(contentsOf: victim, encoding: .utf8)
        #expect(victimContents == "original", "the symlink target was overwritten: \(victimContents)")
    }

    // MARK: - Permissions

    @Test func createdDirectoryIs0700AndFileIs0600() throws {
        let parent = try makeTempDir()
        defer { cleanup(parent) }
        let dir = parent.appendingPathComponent("export", isDirectory: true)

        try FileStoreAdapter.write(Data("{}".utf8), named: Self.exportName, in: dir)

        let dirMode = try mode(dir)
        #expect(dirMode == 0o700, "directory mode is 0\(String(dirMode, radix: 8))")
        let file = dir.appendingPathComponent(Self.exportName)
        let fileMode = try mode(file)
        #expect(fileMode == 0o600, "file mode is 0\(String(fileMode, radix: 8))")
    }

    @Test func overwritingAPreCreated0644FileDoesNotWidenPermissions() throws {
        let dir = try makeTempDir()
        defer { cleanup(dir) }

        let file = dir.appendingPathComponent(Self.exportName)
        try Data("old".utf8).write(to: file)
        try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: file.path)
        let decoyMode = try mode(file)
        #expect(decoyMode == 0o644, "precondition: the decoy file is 0644")

        try FileStoreAdapter.write(Data("new".utf8), named: Self.exportName, in: dir)

        let rewrittenMode = try mode(file)
        #expect(rewrittenMode == 0o600, "the rewrite left the file at 0\(String(rewrittenMode, radix: 8))")
        let rewritten = try String(contentsOf: file, encoding: .utf8)
        #expect(rewritten == "new")
    }

    // MARK: - Atomicity

    @Test func writeIsAtomicAndLeavesNoTempResidueOnSuccess() throws {
        let dir = try makeTempDir()
        defer { cleanup(dir) }

        try FileStoreAdapter.write(Data("payload".utf8), named: Self.exportName, in: dir)

        #expect(listing(dir) == [Self.exportName],
                "unexpected files left behind: \(listing(dir))")
        let contents = try String(contentsOf: dir.appendingPathComponent(Self.exportName), encoding: .utf8)
        #expect(contents == "payload", "torn write: got \(contents)")
    }

    @Test func failedWriteLeavesNoTempResidueAndDoesNotClobberTheExistingFile() throws {
        guard geteuid() != 0 else { return }   // directory permissions are advisory for root
        let dir = try makeTempDir()
        defer { cleanup(dir) }

        let file = dir.appendingPathComponent(Self.exportName)
        try Data("previous".utf8).write(to: file)
        // Make the directory unwritable so staging the temp file fails.
        try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: dir.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: dir.path) }

        var threw = false
        do {
            try FileStoreAdapter.write(Data("new".utf8), named: Self.exportName, in: dir)
        } catch {
            threw = true
        }
        #expect(threw, "a write into an unwritable directory must throw")
        let preserved = try String(contentsOf: file, encoding: .utf8)
        #expect(preserved == "previous", "the previous export was clobbered by a failed write")
        #expect(listing(dir) == [Self.exportName], "temp residue after failure: \(listing(dir))")
    }

    // MARK: - `named` validation

    @Test func rejectsUnsafeNames() throws {
        let dir = try makeTempDir()
        defer { cleanup(dir) }

        for name in ["", "../x", "a/b", ".hidden", "..", "a\u{0}b", "/etc/passwd", "a\\b"] {
            var threw = false
            do {
                try FileStoreAdapter.write(Data("x".utf8), named: name, in: dir)
            } catch {
                threw = true
            }
            #expect(threw, "unsafe name accepted: \(name.debugDescription)")
        }
        #expect(listing(dir).isEmpty, "an unsafe name still produced a file: \(listing(dir))")
        // Nothing escaped into the parent either.
        let parent = dir.deletingLastPathComponent()
        #expect(!FileManager.default.fileExists(atPath: parent.appendingPathComponent("x").path),
                "a rejected name wrote outside the directory")
    }

    @Test func acceptsAPlainFileName() throws {
        let dir = try makeTempDir()
        defer { cleanup(dir) }
        try FileStoreAdapter.write(Data("ok".utf8), named: Self.exportName, in: dir)
        #expect(listing(dir) == [Self.exportName])
    }

    // MARK: - Export write-skip

    @Test func exportWriteIsSkippedWhenNothingChangedInsideTheWindow() throws {
        let dir = try makeTempDir()
        defer { cleanup(dir) }

        let first = snapshot(tokens: 100)
        let wrote = try FileStoreAdapter.writeExport(first, in: dir, previous: nil, now: referenceNow)
        #expect(wrote, "the first export must always be written")
        #expect(listing(dir) == [Self.exportName])

        let unchanged = snapshot(tokens: 100)
        let second = try FileStoreAdapter.writeExport(
            unchanged, in: dir, previous: first, now: referenceNow.addingTimeInterval(60))
        #expect(second == false, "an unchanged payload inside the 10-minute window must be skipped")

        let changed = snapshot(tokens: 101)
        let third = try FileStoreAdapter.writeExport(
            changed, in: dir, previous: first, now: referenceNow.addingTimeInterval(60))
        #expect(third, "a changed payload must be written immediately")

        let heartbeat = try FileStoreAdapter.writeExport(
            unchanged, in: dir, previous: first, now: referenceNow.addingTimeInterval(900))
        #expect(heartbeat, "the 15-minute heartbeat must rewrite")
    }

    // MARK: - Export removal

    @Test func exportRemovalDeletesTheFileAndIsIdempotent() throws {
        let dir = try makeTempDir()
        defer { cleanup(dir) }

        try FileStoreAdapter.writeExport(snapshot(), in: dir, previous: nil, now: referenceNow)
        #expect(listing(dir) == [Self.exportName])

        try FileStoreAdapter.removeExport(in: dir)
        #expect(listing(dir).isEmpty, "the export file was not removed")

        // Already absent: must not throw, must not remove anything else.
        let other = dir.appendingPathComponent("keep.txt")
        try Data("keep".utf8).write(to: other)
        try FileStoreAdapter.removeExport(in: dir)
        #expect(listing(dir) == ["keep.txt"], "removal touched an unrelated file: \(listing(dir))")
    }

    @Test func exportContainsLocalUsageOnly() throws {
        let dir = try makeTempDir()
        defer { cleanup(dir) }
        try FileStoreAdapter.writeExport(snapshot(tokens: 4242), in: dir, previous: nil, now: referenceNow)

        let text = try String(contentsOf: dir.appendingPathComponent(Self.exportName), encoding: .utf8)
        #expect(text.contains("4242") || text.contains("4_242"),
                "the exported payload does not contain the local usage count")
        #expect(!text.contains("\"peer"), "peer device IDs must never appear in the export")
    }
}
