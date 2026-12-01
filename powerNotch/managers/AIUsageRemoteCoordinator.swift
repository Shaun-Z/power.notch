import Combine
import Defaults
import Foundation

@MainActor
final class AIUsageRemoteCoordinator: ObservableObject {
    static let shared = AIUsageRemoteCoordinator()

    struct Status: Codable {
        var lastAttempt: Date?
        var lastSuccess: Date?
        var lastError: String?
        var reportedDeviceID: String?
        var connectionMessage: String?
    }

    private enum Operation { case pull, test }

    @Published private(set) var machines: [AIUsageRemoteMachine] = []
    @Published private(set) var statuses: [UUID: Status] = [:]
    @Published private(set) var busyIDs: Set<UUID> = []
    var onCacheChange: (() -> Void)?
    var localDeviceID: (() -> String?)?

    private var queue: [(id: UUID, operation: Operation)] = []
    private var activeCount = 0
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
                statuses[machine.id] = nil
                revisions[machine.id] = UUID()
            } else if previous.isEnabled != machine.isEnabled {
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
        guard let machine = machines.first(where: { $0.id == id }),
              AIUsageSSH.shouldPull(lastAttempt: statuses[id]?.lastAttempt, now: Date(),
                                    manually: true, isEnabled: machine.isEnabled) else { return }
        enqueue(id, operation: .pull)
        drainQueue()
    }

    private func deleteCache(of id: UUID) -> Bool {
        do {
            try AIUsageRemoteSnapshotStore.deletePeer(id)
            return true
        } catch {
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
            }
        }
        drainQueue()
    }

    private func enqueue(_ id: UUID, operation: Operation) {
        guard busyIDs.insert(id).inserted else { return }
        queue.append((id, operation))
    }

    private func drainQueue() {
        while activeCount < 3, !queue.isEmpty {
            let request = queue.removeFirst()
            guard let machine = machines.first(where: { $0.id == request.id }),
                  request.operation == .test || machine.isEnabled else {
                busyIDs.remove(request.id)
                continue
            }
            activeCount += 1
            let revision = revisions[machine.id] ?? UUID()
            revisions[machine.id] = revision
            statuses[machine.id, default: Status()].connectionMessage = nil
            if request.operation == .pull {
                statuses[machine.id, default: Status()].lastAttempt = Date()
                persist()
            }
            Task(priority: .utility) { [weak self] in
                let result = await AIUsageSSHRunner.pull(target: machine.sshTarget)
                self?.finish(result, machine: machine, operation: request.operation, revision: revision)
            }
        }
    }

    private func finish(
        _ result: AIUsageSSHRunner.Result, machine: AIUsageRemoteMachine, operation: Operation, revision: UUID
    ) {
        let id = machine.id
        activeCount -= 1
        busyIDs.remove(id)
        defer { enqueueDueMachines() }
        // An edit or removal can invalidate an in-flight reply. Never cache it after that.
        guard revisions[id] == revision, machines.contains(where: { $0.id == id }) else { return }

        switch result {
        case .failure(let message):
            statuses[id, default: Status()].lastError = message
        case .snapshot(let data, let snapshot):
            let reportedID = AIUsageMultiDeviceSync.sanitizeDeviceID(snapshot.deviceID)
            statuses[id, default: Status()].reportedDeviceID = reportedID
            let hubDeviceID = localDeviceID?()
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
                    statuses[id, default: Status()].lastSuccess = Date()
                    statuses[id, default: Status()].lastError = nil
                    if operation == .test {
                        statuses[id, default: Status()].connectionMessage = "Connected. The remote usage snapshot is valid."
                    }
                    onCacheChange?()
                } catch {
                    statuses[id, default: Status()].lastError = "Couldn’t save the remote usage snapshot: \(error.localizedDescription)"
                }
            }
        }
        persist()
    }
}
