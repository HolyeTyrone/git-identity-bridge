import Foundation
import Observation
import GitBridgeCore

public enum FlowPhase: Equatable, Sendable { case checking, blocked, review, running, done, failed(String) }

/// 「从 B 取回」: check → (blocked | review) → apply → done. Every step runs in the task center's write slot.
@MainActor @Observable
public final class ReceiveFlow: Identifiable {
    public nonisolated let id = UUID()
    public let scope: HandoffScope
    public let peerID: UUID
    public let library: LibraryStore
    public let tasks: TaskCenter
    public private(set) var phase: FlowPhase = .checking
    public private(set) var batch: ReceiveBatch?
    /// planID → plan
    public private(set) var plans: [UUID: SyncPlan] = [:]
    /// ReceiveItem ids; unchecking only means "not this time".
    public var selection: Set<UUID> = []
    public private(set) var excluded: Set<UUID> = []
    public private(set) var results: [ReceiveResult] = []
    @ObservationIgnored private var names: [ReceiveBranchKey: String] = [:]
    @ObservationIgnored private var baselines: [ReceiveBranchKey: ReceiveBaseline] = [:]
    @ObservationIgnored private var ignoredItems: Set<UUID> = []
    @ObservationIgnored private var skippedItems: Set<UUID> = []
    @ObservationIgnored private var stoppedTargets: Set<UUID> = []

    public init(scope: HandoffScope, peerID: UUID, library: LibraryStore, tasks: TaskCenter) {
        self.scope = scope; self.peerID = peerID; self.library = library; self.tasks = tasks
    }

    private var engine: BridgeEngine { library.engine }
    public var peerName: String { library.peers.first { $0.id == peerID }?.name ?? "另一台电脑" }

    public func start() async {
        phase = .checking; results = []; skippedItems = []
        baselines.removeAll()
        let ok = await tasks.perform("从 \(peerName) 取回") {
            let batch = try await self.engine.prepareReceive(scope: self.scope, peerID: self.peerID, excluding: self.excluded,
                                                             localBranchNames: self.names, progress: self.tasks.progressSink)
            try await self.adopt(batch, reanalyzed: nil)
        }
        guard ok, let batch else { phase = .failed(tasks.lastError ?? "检查失败"); return }
        phase = batch.blocked.isEmpty ? .review : .blocked
    }

    /// 「本次跳过」 a blocked repository: leave it out and check again.
    public func skip(_ repositoryID: UUID) async {
        excluded.insert(repositoryID)
        await start()
    }

    /// 「本次跳过」 a single conflicting branch in review: leave it out of this batch without ignoring it permanently.
    public func skipItem(_ item: ReceiveItem) {
        skippedItems.insert(item.id)
        batch?.items.removeAll { $0.id == item.id }
        selection.remove(item.id)
    }

    public func rename(_ item: ReceiveItem, to branch: String) async {
        let name = branch.trimmingCharacters(in: .whitespaces)
        guard let batch, !name.isEmpty else { return }
        names[item.branchKey] = name.hasPrefix("refs/") ? name : "refs/heads/\(name)"
        _ = await tasks.perform("改本机分支名") {
            try await self.reanalyze(batchID: batch.id, repositoryID: item.repositoryID)
        }
    }

    public func chooseBaseline(_ baseline: ReceiveBaseline, for item: ReceiveItem) async {
        guard let batch else { return }
        _ = await tasks.perform("按所选起点分支重新预览") {
            self.baselines[item.branchKey] = baseline
            try await self.reanalyze(batchID: batch.id, repositoryID: item.repositoryID)
        }
    }

    public func chosenBaseline(for item: ReceiveItem) -> ReceiveBaseline? { baselines[item.branchKey] }

    private func reanalyze(batchID: UUID, repositoryID: UUID) async throws {
        let updated = try await engine.reanalyzeReceive(batchID: batchID, repositoryID: repositoryID, localBranchNames: names,
                                                       baselines: baselines, progress: tasks.progressSink)
        try await adopt(updated, reanalyzed: repositoryID)
    }

    /// 「忽略这个分支」: remembered in the binding; no longer offered or counted.
    public func ignore(_ item: ReceiveItem) async {
        let ok = await tasks.perform("忽略分支") {
            try await self.engine.setRemoteBranchIgnored(repositoryID: item.repositoryID, peerID: self.peerID, remoteRef: item.remoteRef, ignored: true)
            try await self.library.reload()
        }
        guard ok else { return }
        ignoredItems.insert(item.id)
        batch?.items.removeAll { $0.id == item.id }
        selection.remove(item.id)
    }

    /// Changes how this repository's received commits are restored, then re-checks only this repository.
    public func changeRestore(_ repositoryID: UUID, to mode: RestoreMode?) async {
        guard let batch else { return }
        _ = await tasks.perform("修改还原身份") {
            // Handoff settings are saved per scope as a whole; the other repositories keep their current drafts unchanged.
            var drafts: [HandoffRepositoryDraft] = []
            for repository in try await self.engine.repositories(in: self.scope) {
                var draft = try await self.engine.handoffDraft(repositoryID: repository.id, peerID: self.peerID)
                if repository.id == repositoryID { draft.restore = mode }
                drafts.append(draft)
            }
            let defaults = try await self.engine.handoffDefaults(scope: self.scope, peerID: self.peerID)
            _ = try await self.library.saveHandoff(scope: self.scope, peerID: self.peerID, defaults: defaults, repositories: drafts)
            try await self.reanalyze(batchID: batch.id, repositoryID: repositoryID)
        }
    }

    /// 「我已解决」: verifies the manual resolution in the isolated copy.
    public func markResolved(_ item: ReceiveItem) async {
        guard let planID = item.planID else { return }
        _ = await tasks.perform("核对冲突处理") {
            let plan = try await self.engine.readResolvedConflict(planID: planID)
            self.plans[planID] = plan
            if plan.canApply { self.selection.insert(item.id) }
        }
    }

    /// 「停止交接」 for a branch deleted on the peer; maps and baseline stay.
    public func stopHandoff(_ targetID: UUID) async {
        let ok = await tasks.perform("停止交接") {
            try await self.engine.stopHandoff(targetID: targetID)
            try await self.library.reload()
        }
        guard ok else { return }
        stoppedTargets.insert(targetID)
        batch?.remoteDeletedTargetIDs.removeAll { $0 == targetID }
    }

    public func isApplicable(_ item: ReceiveItem) -> Bool {
        guard item.failure == nil, let id = item.planID, let plan = plans[id] else { return false }
        return plan.canApply
    }

    /// Repositories touched by the checked, applicable items.
    public var confirmCount: Int {
        Set((batch?.items ?? []).filter { selection.contains($0.id) && isApplicable($0) }.map(\.repositoryID)).count
    }

    public func apply() async {
        guard let batch else { return }
        let chosen = batch.items.filter { selection.contains($0.id) && isApplicable($0) }
        guard !chosen.isEmpty else { return }
        phase = .running
        let ok = await tasks.perform("合入本机") {
            self.results = try await self.engine.applyReceive(batchID: batch.id, selection: Set(chosen.map(\.id)), progress: self.tasks.progressSink)
        }
        try? await library.reload()
        for repositoryID in Set(chosen.map(\.repositoryID)) { try? await library.inspect(repositoryID) }
        phase = ok ? .done : .failed(tasks.lastError ?? "合入失败")
    }

    private func adopt(_ incoming: ReceiveBatch, reanalyzed repositoryID: UUID?) async throws {
        var batch = incoming
        batch.items.removeAll { ignoredItems.contains($0.id) || skippedItems.contains($0.id) }
        batch.remoteDeletedTargetIDs.removeAll { stoppedTargets.contains($0) }
        var plans: [UUID: SyncPlan] = [:]
        for item in batch.items {
            if let id = item.planID { plans[id] = try await engine.store.plan(SyncPlan.self, id: id) }
        }
        let previous = self.batch, kept = selection
        self.batch = batch; self.plans = plans
        let applicable = batch.items.filter(isApplicable)
        if let repositoryID {
            let others = kept.filter { id in previous?.items.first { $0.id == id }?.repositoryID != repositoryID }
            selection = others.intersection(Set(batch.items.map(\.id))).union(applicable.filter { $0.repositoryID == repositoryID }.map(\.id))
        } else {
            selection = Set(applicable.map(\.id))
        }
    }
}
