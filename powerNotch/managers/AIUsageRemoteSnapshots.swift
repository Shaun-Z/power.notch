import Darwin
import Foundation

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

    static func cachedPayload(for id: UUID) -> Data? {
        let fd = open(peerDirectory.appendingPathComponent(peerName(id)).path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK)
        guard fd >= 0 else { return errno == ENOENT ? nil : Data() }
        defer { close(fd) }
        var info = stat()
        let limit = AIUsageMultiDeviceSync.maxFileBytes
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
              info.st_uid == getuid(), (0...Int64(limit)).contains(info.st_size) else { return Data() }
        var result = Data()
        var buffer = [UInt8](repeating: 0, count: 65536)
        while true {
            let count = Darwin.read(fd, &buffer, buffer.count)
            if count == 0 { return result }
            if count < 0 && errno == EINTR { continue }
            guard count > 0, count <= limit - result.count else { return Data() }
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
                try AIUsageMultiDeviceSync.removeExportSnapshot(in: exportDirectory)
            }
        }
    }

    static func exportLocal(_ snapshot: AIUsageDeviceSyncSnapshot) throws {
        try exportState.lock.withLock {
            guard exportState.enabled else { return }
            if try AIUsageMultiDeviceSync.writeExportSnapshot(
                snapshot, in: exportDirectory, previous: exportState.lastWrite, now: snapshot.updatedAt
            ) {
                exportState.lastWrite = snapshot
            }
        }
    }
}

enum AIUsageSSHRunner {
    enum Result: Sendable {
        case snapshot(Data, AIUsageDeviceSyncSnapshot)
        case failure(String)
    }

    private enum Event: Sendable {
        case exit(Int32)
        case stdout(Data)
        case stderr(Data)
    }

    static func pull(target: String) async -> Result {
        guard let arguments = AIUsageSSH.arguments(for: target) else {
            return .failure("Enter a valid SSH host, alias, or user@host.")
        }
        guard let scriptURL = Bundle.main.url(forResource: "powernotch-usage-sync", withExtension: "py"),
              let script = try? FileHandle(forReadingFrom: scriptURL) else {
            return .failure("The bundled usage collector could not be opened.")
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
                return .failure(AIUsageSSH.failureMessage(
                    target: target, exitCode: code, stderr: String(decoding: diagnostics, as: UTF8.self)
                ))
            }
            guard let snapshot = AIUsageMultiDeviceSync.decodePeerPayload(data) else {
                return .failure("The remote machine did not return a supported usage snapshot.")
            }
            return .snapshot(data, snapshot)
        } catch {
            let failure: AIUsageSSH.Failure?
            if let classified = error as? AIUsageSSH.Failure {
                failure = classified
            } else {
                failure = (error as? SubprocessTimeoutError) == .timedOut ? .timedOut : nil
            }
            return .failure(AIUsageSSH.failureMessage(target: target, exitCode: nil, stderr: "", failure: failure))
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
