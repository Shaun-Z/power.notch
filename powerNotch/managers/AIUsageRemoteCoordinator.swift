import Combine
import Defaults
import Foundation

@MainActor
final class AIUsageRemoteCoordinator: ObservableObject {
    static let shared = AIUsageRemoteCoordinator()

    struct Status: Codable {
        var lastAttempt: Date?
        var lastSuccess: Date?
        var snapshotUpdatedAt: Date?
        var snapshotPlatform: String?
        var lastError: String?
        var reportedDeviceID: String?
        var connectionMessage: String?
    }

    private enum Operation: String { case pull, test }

    @Published private(set) var machines: [AIUsageRemoteMachine] = []
    @Published private(set) var statuses: [UUID: Status] = [:]
    @Published private(set) var busyIDs: Set<UUID> = []
    var onCacheChange: (() -> Void)?
    var localDeviceID: (() -> String?)?

    private var queue: [(id: UUID, operation: Operation)] = []
    private var activeCount = 0
    private var activeIDs: Set<UUID> = []
    private var closingIDs: Set<UUID> = []
    private var closeAfterPull: Set<UUID> = []
    private var revisions: [UUID: UUID] = [:]
    private var timer: Task<Void, Never>?

    private init() {
        let decoder = JSONDecoder()
        if let data = Defaults[.aiUsageRemoteMachinesData],
           let saved = try? decoder.decode([AIUsageRemoteMachine].self, from: data) {
            machines = saved
        }
        if let data = Defaults[.aiUsageRemoteStatusesData],
           let saved = try? decoder.decode([UUID: Status].self, from: data) {
            statuses = saved.filter { entry in machines.contains { $0.id == entry.key } }
        }
    }

    func start() {
        guard timer == nil else { return }
        enqueueDueMachines()
        timer = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(60))
                guard !Task.isCancelled, let self else { return }
                self.enqueueDueMachines()
            }
        }
    }

    // Returns false if the new target could not replace the old cache safely.
    @discardableResult
    func save(_ machine: AIUsageRemoteMachine) -> Bool {
        guard AIUsageSSH.isValidTarget(machine.sshTarget) else { return false }
        if let index = machines.firstIndex(where: { $0.id == machine.id }) {
            let previous = machines[index]
            if previous.sshTarget != machine.sshTarget {
                guard deleteCache(of: machine.id) else { return false }
                closeConnection(for: previous)
                statuses[machine.id] = nil
                revisions[machine.id] = UUID()
            } else if previous.isEnabled != machine.isEnabled {
                if !machine.isEnabled { closeConnection(for: previous) }
                revisions[machine.id] = UUID()
            }
            machines[index] = machine
        } else {
            machines.append(machine)
        }
        persist()
        onCacheChange?()
        enqueueDueMachines()
        return true
    }

    func remove(_ id: UUID) {
        guard deleteCache(of: id) else { return }
        if let machine = machines.first(where: { $0.id == id }) { closeConnection(for: machine) }
        machines.removeAll { $0.id == id }
        statuses[id] = nil
        revisions[id] = nil
        persist()
        onCacheChange?()
    }

    func testConnection(_ id: UUID) {
        enqueue(id, operation: .test)
        drainQueue()
    }

    func pullNow(_ id: UUID) {
        guard let machine = machines.first(where: { $0.id == id }) else { return }
        guard AIUsageSSH.shouldPull(lastAttempt: statuses[id]?.lastAttempt, now: Date(),
                                    manually: true, isEnabled: machine.isEnabled) else {
            logSkip(id, operation: .pull, reason: "disabled")
            return
        }
        enqueue(id, operation: .pull)
        drainQueue()
    }

    private func deleteCache(of id: UUID) -> Bool {
        do {
            try AIUsageRemoteSnapshotStore.deletePeer(id)
            return true
        } catch {
            let details = error as NSError
            AIUsageRemoteDiagnostics.pull.error("Cache delete failed domain=\(details.domain, privacy: .public) code=\(details.code, privacy: .public)")
            statuses[id, default: Status()].lastError = "Couldn’t delete the cached usage snapshot: \(error.localizedDescription)"
            persist()
            return false
        }
    }

    private func persist() {
        let encoder = JSONEncoder()
        Defaults[.aiUsageRemoteMachinesData] = try? encoder.encode(machines)
        Defaults[.aiUsageRemoteStatusesData] = try? encoder.encode(statuses)
    }

    private func enqueueDueMachines() {
        let now = Date()
        for machine in machines {
            if AIUsageSSH.shouldPull(lastAttempt: statuses[machine.id]?.lastAttempt, now: now,
                                     isEnabled: machine.isEnabled) {
                enqueue(machine.id, operation: .pull)
            } else {
                logSkip(machine.id, operation: .pull, reason: machine.isEnabled ? "not due" : "disabled")
            }
        }
        drainQueue()
    }

    private func enqueue(_ id: UUID, operation: Operation) {
        guard busyIDs.insert(id).inserted else {
            logSkip(id, operation: operation, reason: "busy")
            return
        }
        queue.append((id, operation))
    }

    private func drainQueue() {
        while activeCount < 3, let next = queue.firstIndex(where: { !closingIDs.contains($0.id) }) {
            let request = queue.remove(at: next)
            guard let machine = machines.first(where: { $0.id == request.id }) else {
                logSkip(request.id, operation: request.operation, reason: "removed")
                busyIDs.remove(request.id)
                continue
            }
            guard request.operation == .test || machine.isEnabled else {
                logSkip(request.id, operation: request.operation, reason: "disabled")
                busyIDs.remove(request.id)
                continue
            }
            activeCount += 1
            activeIDs.insert(machine.id)
            let revision = revisions[machine.id] ?? UUID()
            revisions[machine.id] = revision
            statuses[machine.id, default: Status()].connectionMessage = nil
            if request.operation == .pull {
                statuses[machine.id, default: Status()].lastAttempt = Date()
                persist()
            }
            AIUsageRemoteDiagnostics.pull.info("Started machine=\(machine.id.uuidString, privacy: .public) operation=\(request.operation.rawValue, privacy: .public) target=\(machine.sshTarget, privacy: .private)")
            Task(priority: .utility) { [weak self] in
                let start = ContinuousClock.now
                let result = await AIUsageSSHRunner.pull(target: machine.sshTarget, machineID: machine.id)
                let elapsed = start.duration(to: .now).components
                let durationMS = elapsed.seconds * 1_000 + elapsed.attoseconds / 1_000_000_000_000_000
                // A retired pull may have installed a master just before it completed.
                // Reap it before allowing another pull with the same machine ID.
                if self?.closeAfterPull.remove(machine.id) != nil {
                    await AIUsageSSHRunner.closeMaster(target: machine.sshTarget, machineID: machine.id)
                    self?.closeAfterPull.remove(machine.id)
                }
                self?.finish(result, machine: machine, operation: request.operation, revision: revision, durationMS: durationMS)
            }
        }
    }

    private func finish(
        _ result: AIUsageSSHRunner.Result, machine: AIUsageRemoteMachine, operation: Operation, revision: UUID,
        durationMS: Int64
    ) {
        let id = machine.id
        activeCount -= 1
        activeIDs.remove(id)
        busyIDs.remove(id)
        defer { enqueueDueMachines() }
        // An edit or removal can invalidate an in-flight reply. Never cache it after that.
        guard revisions[id] == revision, machines.contains(where: { $0.id == id }) else {
            logSkip(id, operation: operation, reason: "stale revision")
            return
        }

        switch result {
        case .failure(let failure):
            let exitCode = failure.exitCode.map { String($0) } ?? "unavailable"
            AIUsageRemoteDiagnostics.pull.error("Failed machine=\(id.uuidString, privacy: .public) operation=\(operation.rawValue, privacy: .public) durationMS=\(durationMS, privacy: .public) exitCode=\(exitCode, privacy: .public) category=\(failure.category.rawValue, privacy: .public) stderr=\(failure.stderrFirstLine, privacy: .private)")
            statuses[id, default: Status()].lastError = failure.message
        case .snapshot(let data, let snapshot):
            let reportedID = AIUsageMultiDeviceSync.sanitizeDeviceID(snapshot.deviceID)
            statuses[id, default: Status()].reportedDeviceID = reportedID
            let hubDeviceID = localDeviceID?()
            var cacheWrite = "skipped"
            if reportedID == hubDeviceID {
                statuses[id, default: Status()].lastError = "This target reports this Mac’s device ID. Its usage is excluded."
                onCacheChange?()
            } else if operation == .test && !AIUsageSSH.shouldCacheTestResult(
                isEnabled: machine.isEnabled, reportedDeviceID: reportedID, localDeviceID: hubDeviceID
            ) {
                statuses[id, default: Status()].lastError = nil
                statuses[id, default: Status()].connectionMessage = "Connected. The remote usage snapshot is valid."
            } else {
                do {
                    try AIUsageRemoteSnapshotStore.writePeer(data, for: id)
                    cacheWrite = "ok"
                    statuses[id, default: Status()].lastSuccess = Date()
                    statuses[id, default: Status()].snapshotUpdatedAt = snapshot.updatedAt
                    statuses[id, default: Status()].snapshotPlatform = snapshot.platform
                    statuses[id, default: Status()].lastError = nil
                    if operation == .test {
                        statuses[id, default: Status()].connectionMessage = "Connected. The remote usage snapshot is valid."
                    }
                    onCacheChange?()
                } catch {
                    cacheWrite = "failed"
                    let details = error as NSError
                    AIUsageRemoteDiagnostics.pull.error("Cache write failed domain=\(details.domain, privacy: .public) code=\(details.code, privacy: .public)")
                    statuses[id, default: Status()].lastError = "Couldn’t save the remote usage snapshot: \(error.localizedDescription)"
                }
            }
            AIUsageRemoteDiagnostics.pull.info("Received snapshot machine=\(id.uuidString, privacy: .public) operation=\(operation.rawValue, privacy: .public) durationMS=\(durationMS, privacy: .public) bytes=\(data.count, privacy: .public) deviceID=\(reportedID, privacy: .public) providers=\(snapshot.providers.count, privacy: .public) cacheWrite=\(cacheWrite, privacy: .public)")
        }
        persist()
    }

    private func closeConnection(for machine: AIUsageRemoteMachine) {
        let id = machine.id
        if activeIDs.contains(id) {
            closeAfterPull.insert(id)
            return
        }
        guard closingIDs.insert(id).inserted else { return }
        Task(priority: .utility) { [weak self] in
            await AIUsageSSHRunner.closeMaster(target: machine.sshTarget, machineID: id)
            self?.closingIDs.remove(id)
            self?.drainQueue()
        }
    }

    private func logSkip(_ id: UUID, operation: Operation, reason: String) {
        AIUsageRemoteDiagnostics.pull.debug("Skipped machine=\(id.uuidString, privacy: .public) operation=\(operation.rawValue, privacy: .public) reason=\(reason, privacy: .public)")
    }
}
