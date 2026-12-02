import Foundation

public struct SendBranchFailure: Codable, Hashable, Sendable {
    public var repositoryID: UUID
    public var sourceRef: String
    public var reason: String
    public var kind: PlanningFailureKind
}

/// One "send to the peer" summary. Not persisted itself; its plans are the saved `publish-batch`.
public struct SendBatch: Codable, Sendable, Identifiable {
    /// Equals the publish batch id when there is one.
    public var id: UUID
    public var scope: HandoffScope
    public var peerID: UUID
    public var created: Date
    public var blocked: [PreflightIssue]
    public var publish: PublishBatch?
    /// Targets added for new local branches of `.all` repositories.
    public var createdTargetIDs: [UUID]
    public var branchFailures: [SendBranchFailure]
    public var localDeletedTargetIDs: [UUID]
    /// Branches deleted on the peer; pushed again only when passed as replacements.
    public var remoteDeletedTargetIDs: [UUID]
    public var unchangedRepositoryIDs: [UUID]
}

extension BridgeEngine {
    /// Plans a send for every repository with local changes or never published, minus `excluding`.
    /// Execution stays `executePublish`, with per-branch approval for every history replacement.
    public func prepareSend(scope: HandoffScope, peerID: UUID, excluding: Set<UUID> = [], replacementTargetIDs: Set<UUID> = [],
                            progress: ProgressSink? = nil) async throws -> SendBatch {
        let peer = try await peer(peerID)
        let repositories = try await repositories(in: scope)
        var statuses: [RepositoryHandoffStatus] = []
        for (index, repository) in repositories.enumerated() {
            try Task.checkCancellation()
            statuses.append(await repositoryStatus(repository, peer: peer))
            progress?(ProgressEvent(stage: "交接检查", message: repository.name, fraction: Double(index + 1) / Double(repositories.count)))
        }
        try await store.savePlan(HandoffStatus(scope: scope, peerID: peerID, checkedAt: Date(), repositories: statuses),
                                 id: HandoffStatus.planID(scope: scope, peerID: peerID), kind: Self.handoffStatusKind)
        var batch = SendBatch(id: UUID(), scope: scope, peerID: peerID, created: Date(), blocked: [], publish: nil, createdTargetIDs: [], branchFailures: [],
                              localDeletedTargetIDs: [], remoteDeletedTargetIDs: [], unchangedRepositoryIDs: [])
        var targetIDs: Set<UUID> = [], records: [RepositoryRecord] = []
        for status in statuses where status.groupID != nil && !excluding.contains(status.repositoryID) {
            guard let repository = repositories.first(where: { $0.id == status.repositoryID }), let binding = peer.binding(for: repository.id) else { continue }
            var ids: [UUID] = []
            for branch in status.branches {
                switch branch.state {
                case .localAhead, .notPublished, .diverged, .localRewritten, .remoteRewritten:
                    ids.append(branch.targetID)
                case .localDeleted:
                    batch.localDeletedTargetIDs.append(branch.targetID)
                case .remoteDeleted:
                    if replacementTargetIDs.contains(branch.targetID) { ids.append(branch.targetID) } else { batch.remoteDeletedTargetIDs.append(branch.targetID) }
                case .synced, .remoteAhead:
                    if replacementTargetIDs.contains(branch.targetID) { ids.append(branch.targetID) }
                case .error:
                    break
                }
            }
            if binding.branchMode == .all {
                for ref in status.newLocalBranches {
                    do {
                        let created = try await createHandoffTarget(repository: repository, groupID: binding.groupID, sourceRef: ref)
                        ids.append(created.id); batch.createdTargetIDs.append(created.id)
                    } catch {
                        if Task.isCancelled { throw CancellationError() }
                        batch.branchFailures.append(SendBranchFailure(repositoryID: repository.id, sourceRef: ref, reason: Redactor.clean(error.localizedDescription), kind: .other))
                    }
                }
            }
            guard !ids.isEmpty else { batch.unchangedRepositoryIDs.append(repository.id); continue }
            targetIDs.formUnion(ids)
            // Preflight through a planned branch, never a stale record ref.
            let planned = try await store.targets(repositoryID: repository.id).filter { ids.contains($0.id) }.map(\.sourceRef).sorted()
            var record = repository
            record.sourceRef = planned.first ?? status.currentBranch ?? repository.sourceRef
            records.append(record)
        }
        guard !targetIDs.isEmpty else { return batch }
        do {
            let publish = try await preparePublish(records: records, targetIDs: targetIDs, replacementTargetIDs: replacementTargetIDs.intersection(targetIDs), progress: progress)
            batch.publish = publish
            batch.id = publish.id
        } catch BridgeError.blocked(let issues) {
            batch.blocked = issues
        }
        return batch
    }

    /// "Stop handoff": disables the branch target; maps and checkpoint stay for a later restart.
    public func stopHandoff(targetID: UUID) async throws {
        var target = try await store.target(targetID)
        guard target.enabled else { return }
        target.enabled = false
        _ = try await saveTargets([target])
    }

    /// A target for a new local branch of an `.all` repository: same group values, same branch name.
    func createHandoffTarget(repository: RepositoryRecord, groupID: UUID, sourceRef: String) async throws -> PublishTarget {
        let members = try await store.targets(repositoryID: repository.id).filter { $0.presentationID == groupID }
        guard let primary = members.first(where: \.enabled) ?? members.first else { throw BridgeError.invalid("\(repository.name) 的交接配置缺少发布目标") }
        let target = PublishTarget(repositoryID: repository.id, name: primary.name, url: primary.url, sourceRef: sourceRef, targetRef: sourceRef,
                                   rules: primary.rules, ssh: primary.ssh, groupID: groupID)
        try await validateTargetDrafts([target])
        return try await withLocks([repository.commonDirectory, "configuration"]) {
            try await self.store.requireUniqueEnabledDestination(target)
            let resolved = try await self.resolveTargets([target])
            try await self.store.saveTargets(resolved)
            return resolved[0]
        }
    }
}
