import Foundation
import Observation
import GitBridgeCore

public struct RecentHandoff: Identifiable, Hashable, Sendable {
    public var id: UUID
    public var date: Date
    public var incoming: Bool
    public var repositoryCount: Int
}

/// Read-only status checks per scope × peer; they run beside browsing, outside the write slot.
@MainActor @Observable
public final class HandoffController {
    public struct CheckKey: Hashable, Sendable {
        public var scope: HandoffScope
        public var peerID: UUID
        public init(scope: HandoffScope, peerID: UUID) { self.scope = scope; self.peerID = peerID }
    }

    public let library: LibraryStore
    public let tasks: TaskCenter
    public private(set) var activeChecks: Set<CheckKey> = []
    public var checking: Set<HandoffScope> { Set(activeChecks.map(\.scope)) }
    public private(set) var checkError: String?

    public init(library: LibraryStore, tasks: TaskCenter) { self.library = library; self.tasks = tasks }

    public func isChecking(_ scope: HandoffScope, peerID: UUID) -> Bool {
        activeChecks.contains(CheckKey(scope: scope, peerID: peerID))
    }

    public func check(_ scope: HandoffScope, peerID: UUID) async {
        let key = CheckKey(scope: scope, peerID: peerID)
        guard !activeChecks.contains(key) else { return }
        activeChecks.insert(key)
        let drainer = Task { @MainActor [weak tasks] in
            while !Task.isCancelled {
                tasks?.drainProgress()
                try? await Task.sleep(for: .milliseconds(150))
            }
        }
        defer {
            drainer.cancel()
            tasks.drainProgress()
            activeChecks.remove(key)
        }
        do {
            let status = try await library.engine.handoffStatus(scope: scope, peerID: peerID, progress: tasks.progressSink)
            library.record(status)
            checkError = nil
        } catch {
            checkError = Redactor.clean(error.localizedDescription)
        }
    }

    /// No result yet, or the configuration changed after the last check.
    public func isStale(_ scope: HandoffScope, peerID: UUID) -> Bool {
        guard let status = library.status(scope, peerID: peerID) else { return true }
        return status.checkedAt < library.configurationChanged
    }

    /// Executed receive and send batches of this scope and peer, newest first.
    public func recent(_ scope: HandoffScope, peerID: UUID, limit: Int = 2) async -> [RecentHandoff] {
        let store = library.engine.store
        var result: [RecentHandoff] = []
        for batch in (try? await store.plans(ReceiveBatch.self, kind: "receive-batch")) ?? [] where batch.scope == scope && batch.peerID == peerID {
            guard let results = batch.results, !results.isEmpty else { continue }
            result.append(RecentHandoff(id: batch.id, date: batch.created, incoming: true, repositoryCount: Set(results.map(\.repositoryID)).count))
        }
        let members = Set(library.repositories(in: scope).map(\.id))
        let groups = Set(library.peers.first { $0.id == peerID }?.bindings.filter { members.contains($0.repositoryID) }.map(\.groupID) ?? [])
        for batch in (try? await store.plans(PublishBatch.self, kind: "publish-batch")) ?? [] {
            var repositories: Set<UUID> = []
            for plan in batch.plans where groups.contains(plan.target.presentationID) {
                guard let state = try? await store.task(plan.id).state, state != .prepared, state != .cancelled else { continue }
                repositories.insert(plan.target.repositoryID)
            }
            if !repositories.isEmpty { result.append(RecentHandoff(id: batch.id, date: batch.created, incoming: false, repositoryCount: repositories.count)) }
        }
        return Array(result.sorted { $0.date > $1.date }.prefix(limit))
    }
}
