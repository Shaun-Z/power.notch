import Darwin
import Foundation
import os

enum AIUsageRemoteDiagnostics {
    private static let subsystem = Bundle.main.bundleIdentifier ?? "com.powernotch.app"
    static let pull = Logger(subsystem: subsystem, category: "remote-pull")
    static let export = Logger(subsystem: subsystem, category: "remote-export")
}

enum AIUsageRemoteSnapshotStore {
    private final class ExportState: @unchecked Sendable {
        let lock = NSLock()
        var enabled = false
        var lastWrite: AIUsageDeviceSyncSnapshot?
    }

    private static let exportState = ExportState()
    private static let supportURL = URL(fileURLWithPath: AIUsageManager.realUserHomePath, isDirectory: true)
        .appendingPathComponent("Library/Application Support/powerNotch", isDirectory: true)

    private static let exportDirectory = supportURL.appendingPathComponent("export", isDirectory: true)
    private static let peerDirectory = supportURL.appendingPathComponent("peers", isDirectory: true)

    private static func peerName(_ id: UUID) -> String { "\(id.uuidString).json" }

    struct CachedPayload {
        let data: Data
        let receivedAt: Date?
    }

    static func cachedPayload(for id: UUID) -> CachedPayload? {
        let invalid = CachedPayload(data: Data(), receivedAt: nil)
        let fd = open(peerDirectory.appendingPathComponent(peerName(id)).path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK)
        guard fd >= 0 else { return errno == ENOENT ? nil : invalid }
        defer { close(fd) }
        var info = stat()
        let limit = AIUsageMultiDeviceSync.maxFileBytes
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
              info.st_uid == getuid(), (0...Int64(limit)).contains(info.st_size) else { return invalid }
        // Atomically replaced cache files record the hub receipt time in their mtime.
        // Use the same file descriptor as the data so a concurrent rename cannot mix generations.
        let receivedAt = Date(timeIntervalSince1970:
            Double(info.st_mtimespec.tv_sec) + Double(info.st_mtimespec.tv_nsec) / 1_000_000_000
        )
        var result = Data()
        var buffer = [UInt8](repeating: 0, count: 65536)
        while true {
            let count = Darwin.read(fd, &buffer, buffer.count)
            if count == 0 { return CachedPayload(data: result, receivedAt: receivedAt) }
            if count < 0 && errno == EINTR { continue }
            guard count > 0, count <= limit - result.count else { return invalid }
            result.append(contentsOf: buffer.prefix(count))
        }
    }

    static func writePeer(_ data: Data, for id: UUID) throws {
        try AIUsageMultiDeviceSync.writePrivateFile(data, named: peerName(id), in: peerDirectory)
    }

    static func deletePeer(_ id: UUID) throws {
        try AIUsageMultiDeviceSync.removePrivateFile(named: peerName(id), in: peerDirectory)
    }

    static func configureExport(enabled: Bool) throws {
        try exportState.lock.withLock {
            exportState.enabled = enabled
            if !enabled {
                exportState.lastWrite = nil
                var info = stat()
                let path = exportDirectory.appendingPathComponent("device-snapshot.json").path
                let existed = lstat(path, &info) == 0
                do {
                    try AIUsageMultiDeviceSync.removeExportSnapshot(in: exportDirectory)
                    if existed { AIUsageRemoteDiagnostics.export.info("Export removed") }
                } catch {
                    let details = error as NSError
                    AIUsageRemoteDiagnostics.export.error("Export removal failed domain=\(details.domain, privacy: .public) code=\(details.code, privacy: .public)")
                    throw error
                }
            }
        }
    }

    static func exportLocal(_ snapshot: AIUsageDeviceSyncSnapshot) throws {
        try exportState.lock.withLock {
            guard exportState.enabled else { return }
            do {
                if try AIUsageMultiDeviceSync.writeExportSnapshot(
                    snapshot, in: exportDirectory, previous: exportState.lastWrite, now: snapshot.updatedAt
                ) {
                    exportState.lastWrite = snapshot
                    AIUsageRemoteDiagnostics.export.debug("Export written")
                } else {
                    AIUsageRemoteDiagnostics.export.debug("Export skipped: unchanged within the write interval")
                }
            } catch {
                let details = error as NSError
                AIUsageRemoteDiagnostics.export.error("Export write failed domain=\(details.domain, privacy: .public) code=\(details.code, privacy: .public)")
                throw error
            }
        }
    }
}

enum AIUsageSSHRunner {
    // A short directory leaves room for both the OpenSSH connection hash and its bind suffix.
    private static let controlDirectory = URL(fileURLWithPath: "/tmp/pn-ssh-\(getuid())", isDirectory: true)

    private static func controlPath(for machineID: UUID) -> String? {
        guard let path = AIUsageSSH.controlPath(in: controlDirectory.path, machineID: machineID) else { return nil }
        do {
            try AIUsageMultiDeviceSync.preparePrivateDirectory(controlDirectory)
            return path
        } catch {
            return nil
        }
    }

    static func closeMaster(target: String, machineID: UUID) async {
        guard let path = controlPath(for: machineID),
              let arguments = AIUsageSSH.closeArguments(for: target, controlPath: path) else { return }
        _ = try? await SubprocessTimeoutRunner.run(
            executableURL: URL(fileURLWithPath: "/usr/bin/ssh"), arguments: arguments, timeout: .seconds(3)
        )
    }

    enum Result: Sendable {
        case snapshot(Data, AIUsageDeviceSyncSnapshot)
        case failure(FailedPull)
    }

    struct FailedPull: Sendable {
        let category: AIUsageSSH.FailureCategory
        let exitCode: Int32?
        let stderrFirstLine: String
        let message: String
    }

    private enum Event: Sendable {
        case exit(Int32)
        case stdout(Data)
        case stderr(Data)
    }

    static func pull(target: String, machineID: UUID) async -> Result {
        func failed(
            exitCode: Int32? = nil,
            diagnostics: Data = Data(),
            failure: AIUsageSSH.Failure? = nil,
            messageOverride: String? = nil
        ) -> Result {
            let category = AIUsageSSH.classify(
                exitCode: exitCode, stderr: String(decoding: diagnostics, as: UTF8.self), failure: failure
            )
            return .failure(FailedPull(
                category: category, exitCode: exitCode,
                stderrFirstLine: AIUsageSSH.safeStderrFirstLine(diagnostics, target: target),
                message: messageOverride ?? AIUsageSSH.message(for: category, target: target)
            ))
        }

        guard let arguments = AIUsageSSH.arguments(for: target, controlPath: controlPath(for: machineID)) else {
            return failed(messageOverride: "Enter a valid SSH host, alias, or user@host.")
        }
        guard let scriptURL = Bundle.main.url(forResource: "powernotch-usage-sync", withExtension: "py"),
              let script = try? FileHandle(forReadingFrom: scriptURL) else {
            return failed(messageOverride: "The bundled usage collector could not be opened.")
        }
        defer { try? script.close() }

        let stdout = JSONLinesPipeHandler()
        let stderr = JSONLinesPipeHandler()
        do {
            let (code, data, diagnostics) = try await withThrowingTaskGroup(of: Event.self) { group in
                defer { group.cancelAll() }
                group.addTask {
                    let exit = try await SubprocessTimeoutRunner.run(
                        executableURL: URL(fileURLWithPath: "/usr/bin/ssh"),
                        arguments: arguments, timeout: .seconds(120),
                        standardInput: script, standardOutput: stdout.getPipe(), standardError: stderr.getPipe()
                    )
                    return .exit(exit)
                }
                group.addTask {
                    try await .stdout(read(stdout, limit: AIUsageMultiDeviceSync.maxFileBytes, failOnLimit: true))
                }
                group.addTask {
                    try await .stderr(read(stderr, limit: 64 * 1024, failOnLimit: false))
                }
                group.addTask {
                    try await Task.sleep(for: .seconds(120))
                    throw AIUsageSSH.Failure.timedOut
                }

                var code: Int32?
                var data: Data?
                var diagnostics: Data?
                for try await event in group {
                    switch event {
                    case .exit(let value): code = value
                    case .stdout(let value): data = value
                    case .stderr(let value): diagnostics = value
                    }
                    if let code, let data, let diagnostics { return (code, data, diagnostics) }
                }
                throw SubprocessTimeoutError.executionFailed
            }
            guard code == 0 else {
                return failed(exitCode: code, diagnostics: diagnostics)
            }
            guard let snapshot = AIUsageMultiDeviceSync.decodePeerPayload(data) else {
                return failed(
                    exitCode: code, messageOverride: "The remote machine did not return a supported usage snapshot."
                )
            }
            return .snapshot(data, snapshot)
        } catch {
            let failure: AIUsageSSH.Failure?
            if let classified = error as? AIUsageSSH.Failure {
                failure = classified
            } else {
                failure = (error as? SubprocessTimeoutError) == .timedOut ? .timedOut : nil
            }
            return failed(failure: failure)
        }
    }

    private static func read(_ stream: JSONLinesPipeHandler, limit: Int, failOnLimit: Bool) async throws -> Data {
        var data = Data()
        while !Task.isCancelled {
            let chunk = try await stream.readData()
            if chunk.isEmpty { return data }
            let available = limit - data.count
            if failOnLimit && chunk.count > available { throw AIUsageSSH.Failure.outputTooLarge }
            data.append(contentsOf: chunk.prefix(available))
        }
        throw CancellationError()
    }
}
