import Foundation
import Observation
import GitBridgeCore

/// 「交给 B」: check and rewrite in isolation → (blocked | review) → push → done.
@MainActor @Observable
public final class SendFlow: Identifiable {
    public nonisolated let id = UUID()
    public let scope: HandoffScope
    public let peerID: UUID
    public let library: LibraryStore
    public let tasks: TaskCenter
    public private(set) var phase: FlowPhase = .checking
    /// The scope summary from `prepareSend`; nil when a saved plan was reopened.
    public private(set) var batch: SendBatch?
    public private(set) var publish: PublishBatch?
    /// Target ids to push; unchecking only means "not this time".
    public var selection: Set<UUID> = []
    public private(set) var excluded: Set<UUID> = []
    /// Branches whose peer history the user asked to replace; each still needs `approve`.
    public private(set) var replacements: Set<UUID>
    public private(set) var approved: Set<UUID> = []
    public private(set) var results: [BridgeTask] = []
    /// Reopened plans: only these may run (the others already ran).
    @ObservationIgnored private var runnable: Set<UUID>?

    public init(scope: HandoffScope, peerID: UUID, library: LibraryStore, tasks: TaskCenter, replacing: Set<UUID> = []) {
        self.scope = scope; self.peerID = peerID; self.library = library; self.tasks = tasks; replacements = replacing
    }

    /// Reopens a saved, not yet executed plan from the task center. Only prepared or failed plans may run again;
    /// cancelled ones (discarded in the task center, or stopped mid-run) need a fresh check.
    public static func resuming(_ publish: PublishBatch, scope: HandoffScope, peerID: UUID, library: LibraryStore, tasks: TaskCenter) async -> SendFlow {
        let flow = SendFlow(scope: scope, peerID: peerID, library: library, tasks: tasks, replacing: Set(publish.replacementTargetIDs ?? []))
        var runnable: Set<UUID> = []
        for plan in publish.plans {
            if let state = try? await library.engine.store.task(plan.id).state, [.prepared, .failed].contains(state) { runnable.insert(plan.target.id) }
        }
        flow.runnable = runnable
        flow.publish = publish
        flow.selection = Set(publish.plans.filter(flow.isSelectable).map(\.target.id))
        flow.phase = .review
        return flow
    }

    private var engine: BridgeEngine { library.engine }
    public var peerName: String { library.peers.first { $0.id == peerID }?.name ?? "另一台电脑" }

    public func start() async {
        phase = .checking; results = []; runnable = nil
        let ok = await tasks.perform("交给 \(peerName)") {
            let batch = try await self.engine.prepareSend(scope: self.scope, peerID: self.peerID, excluding: self.excluded,
                                                          replacementTargetIDs: self.replacements, progress: self.tasks.progressSink)
            self.batch = batch; self.publish = batch.publish
            try await self.library.reload()
        }
        guard ok, let batch else { phase = .failed(tasks.lastError ?? "检查失败"); return }
        let migrations = Set(publish?.plans.filter { $0.mode == .migration }.map(\.target.id) ?? [])
        approved.formIntersection(migrations)
        selection = Set(publish?.plans.filter(isSelectable).map(\.target.id) ?? [])
        phase = batch.blocked.isEmpty ? .review : .blocked
    }

    public func skip(_ repositoryID: UUID) async {
        excluded.insert(repositoryID)
        await start()
    }

    /// 「覆盖远端历史…」 / 「重新推送到 B…」: plans a lease migration for this branch.
    public func requestReplacement(_ targetID: UUID) async {
        replacements.insert(targetID)
        await start()
    }

    /// The per-branch confirmation of a history replacement.
    public func approve(_ targetID: UUID) {
        guard publish?.plans.contains(where: { $0.target.id == targetID && $0.mode == .migration }) == true else { return }
        approved.insert(targetID)
        selection.insert(targetID)
    }

    public func stopHandoff(_ targetID: UUID) async {
        let ok = await tasks.perform("停止交接") {
            try await self.engine.stopHandoff(targetID: targetID)
            try await self.library.reload()
        }
        guard ok else { return }
        batch?.localDeletedTargetIDs.removeAll { $0 == targetID }
        batch?.remoteDeletedTargetIDs.removeAll { $0 == targetID }
    }

    public func isSelectable(_ plan: PublishPlan) -> Bool {
        (runnable?.contains(plan.target.id) ?? true) && (plan.mode != .migration || approved.contains(plan.target.id))
    }

    public var confirmCount: Int {
        Set((publish?.plans ?? []).filter { selection.contains($0.target.id) && isSelectable($0) }.map(\.target.repositoryID)).count
    }

    public func push() async {
        guard let publish else { return }
        let chosen = Set(publish.plans.filter { selection.contains($0.target.id) && isSelectable($0) }.map(\.target.id))
        guard !chosen.isEmpty else { return }
        phase = .running
        let ok = await tasks.perform("推送到 \(peerName)") {
            self.results = try await self.engine.executePublish(publish, approvedMigrations: self.approved.intersection(chosen), only: chosen,
                                                                progress: self.tasks.progressSink)
        }
        try? await library.reload()
        phase = ok ? .done : .failed(tasks.lastError ?? "推送失败")
    }
}
