import Foundation

public struct ReceiveBranchKey: Codable, Hashable, Sendable {
    public var repositoryID: UUID
    public var remoteRef: String
    public init(repositoryID: UUID, remoteRef: String) { self.repositoryID = repositoryID; self.remoteRef = remoteRef }
}

public struct ReceiveBaseline: Codable, Hashable, Sendable, Identifiable {
    public let id: UUID
    public let sourceRef: String
    public let remoteRef: String
    public let canonicalAnchor: String
    let epochID: UUID
    let remoteHead: String

    init(target: PublishTarget, checkpoint: SyncCheckpoint) {
        id = target.id; sourceRef = target.sourceRef; remoteRef = target.targetRef
        canonicalAnchor = checkpoint.canonicalAnchor; epochID = checkpoint.epochID; remoteHead = checkpoint.remoteHead
    }
}

public struct ReceiveItem: Codable, Hashable, Sendable, Identifiable {
    /// Equals `planID` when the analysis succeeded.
    public var id: UUID
    public var repositoryID: UUID
    public var targetID: UUID?
    public var remoteRef: String
    public var localRef: String
    public var isNewBranch: Bool
    public var planID: UUID?
    /// Set when this branch cannot be received automatically; other branches are unaffected.
    public var failure: String?
    public var baselineChoices: [ReceiveBaseline]? = nil
    public var branchKey: ReceiveBranchKey { ReceiveBranchKey(repositoryID: repositoryID, remoteRef: remoteRef) }
}

public struct ReceiveResult: Codable, Hashable, Sendable, Identifiable {
    public enum State: String, Codable, Sendable { case applied, failed, needsRecovery, skipped }
    public var id: UUID
    public var repositoryID: UUID
    public var localRef: String
    public var state: State
    public var detail: String
    public var recoveryID: UUID?
}

public struct ReceiveBatch: Codable, Sendable, Identifiable {
    public var id: UUID
    public var scope: HandoffScope
    public var peerID: UUID
    public var created: Date
    public var excluded: [UUID]
    /// Non-empty: a workspace in the batch is not clean; nothing was analyzed.
    public var blocked: [PreflightIssue]
    /// In apply order: per repository, new branches, then other branches, the checked-out one last.
    public var items: [ReceiveItem]
    public var remoteDeletedTargetIDs: [UUID]
    public var unchangedRepositoryIDs: [UUID]
    public var results: [ReceiveResult]? = nil
}

extension BridgeEngine {
    static let receiveBatchKind = "receive-batch"

    /// Checks the scope, blocks the whole batch on any unclean workspace, then analyzes every
    /// incoming branch in isolation. Nothing in the source repositories is written.
    public func prepareReceive(scope: HandoffScope, peerID: UUID, excluding: Set<UUID> = [], localBranchNames: [ReceiveBranchKey: String] = [:],
                               progress: ProgressSink? = nil) async throws -> ReceiveBatch {
        let peer = try await peer(peerID)
        let repositories = try await repositories(in: scope)
        // Repositories are independent (own common directory, stores and remote): check them in parallel.
        let statuses = try await boundedConcurrentMap(repositories, limit: Self.receiveConcurrency) { repository in
            let status = await self.repositoryStatus(repository, peer: peer)
            progress?(ProgressEvent(stage: "交接检查", message: repository.name))
            return status
        }
        try await store.savePlan(HandoffStatus(scope: scope, peerID: peerID, checkedAt: Date(), repositories: statuses),
                                 id: HandoffStatus.planID(scope: scope, peerID: peerID), kind: Self.handoffStatusKind)
        var batch = ReceiveBatch(id: UUID(), scope: scope, peerID: peerID, created: Date(), excluded: excluding.sorted { $0.uuidString < $1.uuidString },
                                 blocked: [], items: [], remoteDeletedTargetIDs: [], unchangedRepositoryIDs: [])
        let bound = statuses.filter { $0.groupID != nil && !excluding.contains($0.repositoryID) }
        let candidates = bound.filter { $0.hasIncoming || $0.branches.contains { Self.isReceiveOnlyRow($0.state) } }
        batch.unchangedRepositoryIDs = bound.filter { status in !candidates.contains { $0.repositoryID == status.repositoryID } }.map(\.repositoryID)
        let records = candidates.filter(\.hasIncoming).compactMap { status in
            repositories.first { $0.id == status.repositoryID }.map { receiveCheckRecord($0, status: status) }
        }
        do {
            if !records.isEmpty { _ = try await withLocks(records.map(\.commonDirectory)) { try await self.inspector.preflight(records, progress: progress) } }
            let analyzed = try await boundedConcurrentMap(candidates, limit: Self.receiveConcurrency) { status -> (items: [ReceiveItem], remoteDeleted: [UUID]) in
                guard let repository = repositories.first(where: { $0.id == status.repositoryID }) else { return ([], []) }
                return try await self.receiveItems(repository: repository, status: status, peer: peer, localBranchNames: localBranchNames, baselines: [:], progress: progress)
            }
            for result in analyzed {
                batch.items += try await receiveOrder(result.items)
                batch.remoteDeletedTargetIDs += result.remoteDeleted
            }
        } catch BridgeError.blocked(let issues) {
            batch.blocked = issues; batch.items = []; batch.remoteDeletedTargetIDs = []
        }
        try await store.savePlan(batch, id: batch.id, kind: Self.receiveBatchKind)
        return batch
    }

    /// Re-checks one repository (e.g. after its restore identity changed) and replaces only its items.
    public func reanalyzeReceive(batchID: UUID, repositoryID: UUID, localBranchNames: [ReceiveBranchKey: String] = [:], baselines: [ReceiveBranchKey: ReceiveBaseline] = [:],
                                 progress: ProgressSink? = nil) async throws -> ReceiveBatch {
        var batch = try await store.plan(ReceiveBatch.self, id: batchID)
        let peer = try await peer(batch.peerID)
        guard let repository = try await repositories(in: batch.scope).first(where: { $0.id == repositoryID }) else {
            throw BridgeError.invalid("仓库不在这次取回的范围内")
        }
        let status = await repositoryStatus(repository, peer: peer)
        let ownTargets = Set(try await store.targets(repositoryID: repositoryID).map(\.id))
        do {
            if status.hasIncoming {
                let record = receiveCheckRecord(repository, status: status)
                _ = try await withLocks([record.commonDirectory]) { try await self.inspector.preflight([record], progress: progress) }
            }
            let analyzed = try await receiveItems(repository: repository, status: status, peer: peer, localBranchNames: localBranchNames, baselines: baselines, progress: progress)
            let ordered = try await receiveOrder(analyzed.items)
            var merged: [ReceiveItem] = [], inserted = false
            for item in batch.items {
                if item.repositoryID == repositoryID {
                    if !inserted { merged += ordered; inserted = true }
                } else { merged.append(item) }
            }
            if !inserted { merged += ordered }
            batch.items = merged
            batch.remoteDeletedTargetIDs = batch.remoteDeletedTargetIDs.filter { !ownTargets.contains($0) } + analyzed.remoteDeleted
            batch.unchangedRepositoryIDs.removeAll { $0 == repositoryID }
            if analyzed.items.isEmpty && analyzed.remoteDeleted.isEmpty { batch.unchangedRepositoryIDs.append(repositoryID) }
        } catch BridgeError.blocked(let issues) {
            batch.blocked = issues
        }
        batch.results = nil
        try await store.savePlan(batch, id: batch.id, kind: Self.receiveBatchKind)
        return batch
    }

    /// Applies the selected items in batch order. A repository stops at its first unsuccessful
    /// branch; other repositories continue. Every selected workspace is checked before any write.
    public func applyReceive(batchID: UUID, selection: Set<UUID>, progress: ProgressSink? = nil) async throws -> [ReceiveResult] {
        var batch = try await store.plan(ReceiveBatch.self, id: batchID)
        guard batch.blocked.isEmpty else { throw BridgeError.blocked(batch.blocked) }
        let chosen = batch.items.filter { selection.contains($0.id) }
        guard chosen.count == selection.count, chosen.allSatisfy({ $0.planID != nil }) else { throw BridgeError.invalid("所选分支不在这次取回中，请重新检查") }
        let names = Dictionary(uniqueKeysWithValues: try await store.repositories(includeHidden: true).map { ($0.id, $0.name) })
        var plans: [UUID: SyncPlan] = [:]
        for item in chosen {
            let plan = try await store.plan(SyncPlan.self, id: item.planID!)
            guard plan.target.repositoryID == item.repositoryID else { throw BridgeError.invalid("取回计划与仓库不一致，请重新检查") }
            guard plan.canApply else {
                let label = "\(names[item.repositoryID] ?? "") \(plan.target.sourceBranch)"
                throw BridgeError.invalid(plan.outcome == .conflicts ? "\(label) 还有未解决的冲突" : "\(label) 没有需要合入的内容")
            }
            plans[item.id] = plan
        }
        var checkRecords: [RepositoryRecord] = []
        for plan in plans.values {
            for record in try await records(for: plan.snapshots) where !checkRecords.contains(where: { $0.id == record.id && $0.sourceRef == record.sourceRef }) {
                checkRecords.append(record)
            }
        }
        let preflightRecords = checkRecords
        _ = try await withLocks(preflightRecords.map(\.commonDirectory)) { try await self.inspector.preflight(preflightRecords, progress: progress) }
        var results: [ReceiveResult] = [], stopped: Set<UUID> = []
        for item in chosen {
            guard let plan = plans[item.id] else { continue }
            func result(_ state: ReceiveResult.State, _ detail: String, _ recovery: UUID? = nil) -> ReceiveResult {
                ReceiveResult(id: item.id, repositoryID: item.repositoryID, localRef: plan.target.sourceRef, state: state, detail: detail, recoveryID: recovery)
            }
            if Task.isCancelled { results.append(result(.skipped, "已取消")); continue }
            if stopped.contains(item.repositoryID) { results.append(result(.skipped, "同仓库前一分支未成功")); continue }
            do {
                let applied = try await applySync(planID: plan.id, progress: progress)
                let state: ReceiveResult.State = switch applied.task.state {
                case .succeeded: .applied
                case .needsRecovery: .needsRecovery
                default: .failed
                }
                results.append(result(state, applied.task.detail, applied.recovery.id))
                if state != .applied { stopped.insert(item.repositoryID) }
            } catch {
                results.append(result(.failed, Redactor.clean(error.localizedDescription) + "；请重新取回"))
                stopped.insert(item.repositoryID)
            }
        }
        batch.results = results
        try await store.savePlan(batch, id: batch.id, kind: Self.receiveBatchKind)
        return results
    }

    public func setRemoteBranchIgnored(repositoryID: UUID, peerID: UUID, remoteRef: String, ignored: Bool) async throws {
        try await validateRef(remoteRef)
        try await withLocks(["configuration"]) {
            var peer = try await self.peer(peerID)
            guard let index = peer.bindings.firstIndex(where: { $0.repositoryID == repositoryID }) else {
                throw BridgeError.invalid("这个仓库还没有交给「\(peer.name)」")
            }
            var refs = Set(peer.bindings[index].ignoredRemoteBranches)
            if ignored { refs.insert(remoteRef) } else { refs.remove(remoteRef) }
            peer.bindings[index].ignoredRemoteBranches = refs.sorted()
            try await self.store.savePlan(peer, id: peer.id, kind: Self.peerKind)
        }
    }

    /// Rows a receive shows even though nothing can be applied for them.
    static func isReceiveOnlyRow(_ state: BranchHandoffState) -> Bool {
        switch state { case .remoteRewritten, .localRewritten, .remoteDeleted: true; default: false }
    }

    /// Whole-workspace check record: the checked-out branch, else a handed-off branch that still exists.
    func receiveCheckRecord(_ repository: RepositoryRecord, status: RepositoryHandoffStatus) -> RepositoryRecord {
        var record = repository
        let existing = status.branches.filter { if case .localDeleted = $0.state { false } else { true } }.map(\.sourceRef)
        record.sourceRef = status.currentBranch ?? existing.first ?? repository.sourceRef
        return record
    }

    func receiveItems(repository: RepositoryRecord, status: RepositoryHandoffStatus, peer: PeerProfile, localBranchNames: [ReceiveBranchKey: String], baselines: [ReceiveBranchKey: ReceiveBaseline],
                      progress: ProgressSink?) async throws -> (items: [ReceiveItem], remoteDeleted: [UUID]) {
        guard let binding = peer.binding(for: repository.id) else { return ([], []) }
        var items: [ReceiveItem] = [], deleted: [UUID] = []
        for branch in status.branches {
            try Task.checkCancellation()
            func failed(_ text: String) -> ReceiveItem {
                ReceiveItem(id: UUID(), repositoryID: repository.id, targetID: branch.targetID, remoteRef: branch.targetRef, localRef: branch.sourceRef,
                            isNewBranch: false, planID: nil, failure: text)
            }
            switch branch.state {
            case .remoteAhead, .diverged:
                items.append(try await analyzedItem(repository: repository, targetID: branch.targetID, remoteRef: branch.targetRef, localRef: branch.sourceRef, isNew: false) {
                    try await self.analyzeBranchForBatch(targetID: branch.targetID, observedRemote: branch.remoteHead, progress: progress)
                })
            case .remoteRewritten:
                items.append(failed("B 上的 \(branch.targetRef.dropFirst("refs/heads/".count)) 历史被改写（force push / rebase），不能自动合入"))
            case .localRewritten:
                items.append(failed("本机 \(branch.sourceRef.dropFirst("refs/heads/".count)) 的历史与上次交接不连续（reset / rebase），不能自动合入"))
            case .remoteDeleted:
                deleted.append(branch.targetID)
            default:
                break
            }
        }
        guard !status.newRemoteBranches.isEmpty else { return (items, deleted) }
        let members = try await store.targets(repositoryID: repository.id).filter { $0.presentationID == binding.groupID }
        var donor: (id: UUID, updated: Date)?
        for member in members where member.enabled {
            if let checkpoint = try await store.checkpoint(member.id), checkpoint.updated > (donor?.updated ?? .distantPast) { donor = (member.id, checkpoint.updated) }
        }
        for remoteRef in status.newRemoteBranches {
            try Task.checkCancellation()
            // A member with this remote branch has no baseline (else it would not be new): keep its local name.
            let pending = members.first { $0.targetRef == remoteRef }
            let key = ReceiveBranchKey(repositoryID: repository.id, remoteRef: remoteRef)
            let localRef = localBranchNames[key] ?? pending?.sourceRef ?? remoteRef
            guard let donorID = donor?.id else {
                items.append(ReceiveItem(id: UUID(), repositoryID: repository.id, targetID: pending?.id, remoteRef: remoteRef, localRef: localRef, isNewBranch: true,
                                         planID: nil, failure: "这个仓库还没有交接成功过的分支，不能取回 \(peer.name) 上的新分支"))
                continue
            }
            items.append(try await analyzedItem(repository: repository, targetID: pending?.id, remoteRef: remoteRef, localRef: localRef, isNew: true) {
                try await self.analyzeRemoteBranch(donorTargetID: donorID, remoteRef: remoteRef, localRef: localRef, baseline: baselines[key], snapshot: true, progress: progress)
            })
        }
        return (items, deleted)
    }

    private func analyzedItem(repository: RepositoryRecord, targetID: UUID?, remoteRef: String, localRef: String, isNew: Bool,
                              analyze: () async throws -> SyncPlan) async throws -> ReceiveItem {
        do {
            let plan = try await analyze()
            return ReceiveItem(id: plan.id, repositoryID: repository.id, targetID: plan.target.id, remoteRef: remoteRef, localRef: plan.target.sourceRef,
                               isNewBranch: isNew, planID: plan.id, failure: nil)
        } catch BridgeError.blocked(let issues) {
            throw BridgeError.blocked(issues)
        } catch {
            if Task.isCancelled { throw CancellationError() }
            let choices: [ReceiveBaseline]?
            if case BridgeError.ambiguousReceiveBaseline(let baselines) = error { choices = baselines } else { choices = nil }
            return ReceiveItem(id: UUID(), repositoryID: repository.id, targetID: targetID, remoteRef: remoteRef, localRef: localRef, isNewBranch: isNew,
                               planID: nil, failure: Redactor.clean(error.localizedDescription), baselineChoices: choices)
        }
    }

    /// Apply order inside a repository: new branches, other branches, the checked-out branch last,
    /// then rows without a plan. Earlier applies never touch what later plans recorded.
    func receiveOrder(_ items: [ReceiveItem]) async throws -> [ReceiveItem] {
        var ranked: [(rank: Int, index: Int, item: ReceiveItem)] = []
        for (index, item) in items.enumerated() {
            var rank = 3
            if let planID = item.planID {
                let plan = try await store.plan(SyncPlan.self, id: planID)
                rank = plan.sourceSnapshot.branch == plan.target.sourceRef ? 2 : (item.isNewBranch ? 0 : 1)
            }
            ranked.append((rank, index, item))
        }
        return ranked.sorted { ($0.rank, $0.index) < ($1.rank, $1.index) }.map(\.item)
    }
}

extension BridgeEngine {
    /// How many repositories a receive checks at the same time.
    static let receiveConcurrency = 4
}

/// Runs `work` for every element with at most `limit` in flight; results keep the input order. The first error
/// cancels the rest.
func boundedConcurrentMap<T: Sendable, R: Sendable>(_ items: [T], limit: Int, _ work: @escaping @Sendable (T) async throws -> R) async throws -> [R] {
    try await withThrowingTaskGroup(of: (Int, R).self) { group in
        var results = [R?](repeating: nil, count: items.count)
        var next = 0
        while next < min(max(limit, 1), items.count) {
            let index = next; next += 1
            group.addTask { (index, try await work(items[index])) }
        }
        while let (index, value) = try await group.next() {
            results[index] = value
            if next < items.count {
                let following = next; next += 1
                group.addTask { (following, try await work(items[following])) }
            }
        }
        return results.map { $0! }
    }
}
