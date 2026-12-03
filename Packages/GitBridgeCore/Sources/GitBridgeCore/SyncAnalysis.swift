import Foundation
import CryptoKit

public enum SyncOutcome: String, Codable, Sendable {
    case noChanges, localOnly, alreadyIntegrated, fastForward, mergeReady, conflicts, createBranch
    public var label: String {
        switch self {
        case .noChanges: "双方无新增"
        case .localOnly: "本机有待发布提交"
        case .alreadyIntegrated: "本机已包含远端恢复结果"
        case .fastForward: "可 fast-forward"
        case .mergeReady: "三方合并候选就绪"
        case .conflicts: "隔离副本存在冲突"
        case .createBranch: "可创建本机新分支"
        }
    }
}

public struct RemoteBranchDiscoveryItem: Codable, Hashable, Identifiable, Sendable {
    public var remoteRef: String
    public var remoteOID: String
    public var suggestedLocalRef: String
    public var matchedTargetID: UUID?
    public var localBranchExists: Bool
    public var hasCheckpoint: Bool
    public var remoteChangedFromCheckpoint: Bool
    public var id: String { remoteRef }
    public var remoteBranch: String { String(remoteRef.dropFirst("refs/heads/".count)) }
    public var suggestedLocalBranch: String { String(suggestedLocalRef.dropFirst("refs/heads/".count)) }
    public var isUntrackedBranch: Bool { !hasCheckpoint }
}

public struct RemoteBranchDiscovery: Codable, Sendable, Identifiable {
    public var id: UUID { groupID }
    public var groupID: UUID
    public var donorTargetID: UUID
    public var repositoryID: UUID
    public var url: String
    public var checkedAt: Date
    public var hasConfirmedBaseline: Bool
    public var items: [RemoteBranchDiscoveryItem]
    public var untrackedItems: [RemoteBranchDiscoveryItem] { items.filter(\.isUntrackedBranch) }
    public var updatedTrackedItems: [RemoteBranchDiscoveryItem] { items.filter { $0.hasCheckpoint && $0.remoteChangedFromCheckpoint } }
}

public struct SyncPlan: Codable, Sendable, Identifiable {
    public var id: UUID
    public var target: PublishTarget
    public var epochID: UUID
    public var snapshots: [SourceSnapshot]
    public var sourceSnapshot: SourceSnapshot
    public var checkpoint: SyncCheckpoint
    public var authentication: PreparedAuthentication
    public var remoteHead: String
    public var restoredHead: String
    public var candidateHead: String?
    public var outcome: SyncOutcome
    public var localNewCommits: Int
    public var localCommitsFromAnchor: Int
    public var remoteNewCommits: Int
    public var changedFiles: [String]
    public var diffStat: String
    public var conflicts: [String]
    public var restore: RewriteSummary
    public var mergeAuthor: Identity
    public var mergeCommitter: Identity
    public var created: Date
    public var remoteChanges: [FileChangePreview]? = nil
    public var localChanges: [FileChangePreview]? = nil
    public var applicationChanges: [FileChangePreview]? = nil
    public var importRules: IdentityRules? = nil
    public var canApply: Bool { (outcome == .fastForward || outcome == .mergeReady || outcome == .createBranch) && candidateHead != nil }
    public var usesCurrentImportIdentity: Bool {
        importRules?.hasSameImportIdentity(as: target.rules) == true
    }
    public static func latestPerTarget(_ plans: [SyncPlan]) -> [SyncPlan] {
        var seen: Set<UUID> = []
        return plans.sorted {
            $0.created == $1.created ? $0.id.uuidString < $1.id.uuidString : $0.created > $1.created
        }.filter { seen.insert($0.target.id).inserted }
    }
}

extension BridgeEngine {
    public func discoverRemoteBranches(targetID: UUID, progress: ProgressSink? = nil) async throws -> RemoteBranchDiscovery {
        let donor = try await store.target(targetID)
        let repository = try await store.repository(donor.repositoryID)
        let normalizedURL = try TargetURL.normalized(donor.url)
        return try await withLocks([repository.commonDirectory]) {
            progress?(ProgressEvent(stage: "扫描远端分支", message: "读取 \(donor.name) 的远端 refs/heads/*"))
            let auth = try await self.ssh.prepare(target: donor, source: repository, runner: self.runner)
            let diagPath = self.root.appendingPathComponent("diagnostics/\(donor.presentationID.uuidString)-heads.git")
            try await self.ensureBare(diagPath, format: "sha1")
            let git = await self.managedGit(diagPath, authentication: auth)
            let heads = try await self.remoteHeads(url: donor.url, git: git)
            let localGit = GitClient(path: repository.path, runner: self.runner)
            let localBranches = Set(try await localGit.text(["for-each-ref", "--format=%(refname)", "refs/heads/"]).split(separator: "\n").map(String.init))
            let sameURLTargets = try await self.store.targets(repositoryID: repository.id).filter {
                (try? TargetURL.normalized($0.url)) == normalizedURL
            }
            var checkpointsByTarget: [UUID: SyncCheckpoint] = [:]
            for candidate in sameURLTargets {
                if let cp = try await self.store.checkpoint(candidate.id) { checkpointsByTarget[candidate.id] = cp }
            }
            let items = heads.keys.sorted { $0.localizedStandardCompare($1) == .orderedAscending }.map { ref -> RemoteBranchDiscoveryItem in
                let tracked = sameURLTargets.first { $0.targetRef == ref && checkpointsByTarget[$0.id] != nil }
                    ?? sameURLTargets.first { $0.presentationID == donor.presentationID && $0.targetRef == ref }
                    ?? sameURLTargets.first { $0.targetRef == ref }
                let cp = tracked.flatMap { checkpointsByTarget[$0.id] }
                let localRef = tracked?.sourceRef ?? ref
                let remoteOID = heads[ref]!
                return RemoteBranchDiscoveryItem(
                    remoteRef: ref,
                    remoteOID: remoteOID,
                    suggestedLocalRef: localRef,
                    matchedTargetID: tracked?.id,
                    localBranchExists: localBranches.contains(localRef),
                    hasCheckpoint: cp != nil,
                    remoteChangedFromCheckpoint: cp.map { $0.remoteHead != remoteOID } ?? true
                )
            }
            let discovery = RemoteBranchDiscovery(
                groupID: donor.presentationID,
                donorTargetID: donor.id,
                repositoryID: repository.id,
                url: donor.url,
                checkedAt: Date(),
                hasConfirmedBaseline: !checkpointsByTarget.isEmpty,
                items: items
            )
            try await self.store.saveRemoteBranchDiscovery(discovery, id: Self.remoteBranchDiscoveryPlanID(donor.presentationID))
            return discovery
        }
    }

    /// Plan-row id of a group's discovery record, derived so it can never equal a target id
    /// (ssh-diagnostic rows are keyed by target id; an ungrouped target's group id is its own id).
    nonisolated static func remoteBranchDiscoveryPlanID(_ groupID: UUID) -> UUID {
        Codec.derivedUUID("remote-branch-discovery:\(groupID.uuidString)")
    }

    /// `snapshot`: part of a batch receive; the fetched remote state is the plan, without a second remote read at the end.
    /// `donorTargetID` locates the configuration group; `baseline` is an explicit choice for conflicting ancestry.
    public func analyzeRemoteBranch(donorTargetID: UUID, remoteRef: String, localRef: String? = nil, selectedRepositoryIDs: [UUID]? = nil,
                                    baseline: ReceiveBaseline? = nil, snapshot: Bool = false, progress: ProgressSink? = nil) async throws -> SyncPlan {
        let destinationLocalRef = localRef ?? remoteRef
        try await validateRef(remoteRef)
        try await validateRef(destinationLocalRef)
        let donor = try await store.target(donorTargetID)
        let normalizedURL = try TargetURL.normalized(donor.url)
        let existingTargets = try await store.targets(repositoryID: donor.repositoryID)
        if let tracked = existingTargets.first(where: {
            (try? TargetURL.normalized($0.url)) == normalizedURL && $0.targetRef == remoteRef && $0.sourceRef == destinationLocalRef
        }), try await store.checkpoint(tracked.id) != nil {
            return try await analyzeSync(targetID: tracked.id, selectedRepositoryIDs: selectedRepositoryIDs, progress: progress)
        }
        let repositories = try await (selectedRepositoryIDs ?? [donor.repositoryID]).asyncMap { try await self.store.repository($0) }
        guard repositories.contains(where: { $0.id == donor.repositoryID }) else {
            throw BridgeError.invalid("拉回目标所在仓库必须在选中工作区中")
        }
        let scope = repositories
        return try await withLocks(scope.map(\.commonDirectory) + ["configuration"]) {
            let currentDonor = try await self.store.target(donorTargetID)
            let repoTargets = try await self.store.targets(repositoryID: currentDonor.repositoryID)
            let groupID = currentDonor.presentationID
            if let conflict = repoTargets.first(where: {
                $0.presentationID == groupID && ($0.sourceRef == destinationLocalRef || $0.targetRef == remoteRef) &&
                !($0.sourceRef == destinationLocalRef && $0.targetRef == remoteRef)
            }) {
                throw BridgeError.invalid("此发布目标已有分支映射占用 \(conflict.sourceBranch) → \(conflict.targetBranch)，请调整分支名")
            }
            // The new or refreshed pending target is only persisted by the analysis once its
            // preflight, donor and remote-ref checks have passed.
            var branchTarget: PublishTarget
            var persist = false
            if var existing = repoTargets.first(where: {
                $0.presentationID == groupID && $0.sourceRef == destinationLocalRef && $0.targetRef == remoteRef
            }) {
                if existing.rules != currentDonor.rules || existing.url != currentDonor.url || existing.ssh != currentDonor.ssh || existing.name != currentDonor.name {
                    let needsNewEpoch = existing.rules != currentDonor.rules || existing.url != currentDonor.url
                    existing.name = currentDonor.name
                    existing.url = currentDonor.url
                    existing.ssh = currentDonor.ssh
                    if needsNewEpoch {
                        existing.rules = currentDonor.rules
                        existing.rules.version = max(existing.rules.version + 1, currentDonor.rules.version)
                        existing.epochID = UUID()
                    }
                    persist = true
                }
                branchTarget = existing
            } else {
                let allEnabled = try await self.store.targets().filter(\.enabled)
                let destinationKey = normalizedURL + "#" + remoteRef
                if allEnabled.contains(where: { (try? TargetURL.normalized($0.url) + "#" + $0.targetRef) == destinationKey }) {
                    throw BridgeError.invalid("此远端分支已由另一个启用目标管理")
                }
                branchTarget = PublishTarget(
                    repositoryID: currentDonor.repositoryID,
                    name: currentDonor.name,
                    url: currentDonor.url,
                    sourceRef: destinationLocalRef,
                    targetRef: remoteRef,
                    enabled: false,
                    rules: currentDonor.rules,
                    ssh: currentDonor.ssh,
                    groupID: groupID
                )
                persist = true
            }
            return try await self.analyzeUntrackedTargetLocked(target: branchTarget, persist: persist, repositories: scope, baseline: baseline, snapshot: snapshot, progress: progress)
        }
    }

    public func analyzeSync(targetID: UUID, selectedRepositoryIDs: [UUID]? = nil, progress: ProgressSink? = nil) async throws -> SyncPlan {
        let target = try await store.target(targetID)
        var repositories = try await (selectedRepositoryIDs ?? [target.repositoryID]).asyncMap { try await self.store.repository($0) }
        guard repositories.contains(where: { $0.id == target.repositoryID }) else { throw BridgeError.invalid("拉回目标所在仓库必须在选中工作区中") }
        let hasCheckpoint = try await store.checkpoint(target.id) != nil
        if hasCheckpoint && !repositories.contains(where: { $0.id == target.repositoryID && $0.sourceRef == target.sourceRef }) {
            var record = try await store.repository(target.repositoryID); record.sourceRef = target.sourceRef; repositories.append(record)
        }
        let scope = repositories
        return try await withLocks(scope.map(\.commonDirectory)) {
            if try await self.store.checkpoint(target.id) == nil {
                let normalizedURL = try TargetURL.normalized(target.url)
                let siblings = try await self.store.targets(repositoryID: target.repositoryID).filter {
                    $0.id != target.id && (try? TargetURL.normalized($0.url)) == normalizedURL
                }
                var hasSiblingCheckpoint = false
                for sibling in siblings where try await self.store.checkpoint(sibling.id) != nil {
                    hasSiblingCheckpoint = true; break
                }
                if hasSiblingCheckpoint {
                    return try await self.analyzeUntrackedTargetLocked(target: target, persist: false, repositories: scope, progress: progress)
                }
            }
            return try await self.analyzeSyncLocked(target: target, repositories: scope, progress: progress)
        }
    }
    /// Batch receive: the plan's snapshots cover only the target's own branch, so applying one
    /// branch of a repository never invalidates the plans of its other branches.
    /// `observedRemote`: the OID the status check fetched moments ago; when its objects are local the plan uses
    /// that snapshot instead of reading the remote again.
    func analyzeBranchForBatch(targetID: UUID, observedRemote: String? = nil, progress: ProgressSink?) async throws -> SyncPlan {
        let target = try await store.target(targetID)
        var record = try await store.repository(target.repositoryID)
        record.sourceRef = target.sourceRef
        let scope = [record]
        return try await withLocks([record.commonDirectory]) {
            try await self.analyzeSyncLocked(target: target, repositories: scope, observedRemote: observedRemote, progress: progress)
        }
    }
    private func analyzeSyncLocked(target: PublishTarget, repositories: [RepositoryRecord], observedRemote: String? = nil, progress: ProgressSink?) async throws -> SyncPlan {
        let snapshots = try await inspector.preflight(repositories, progress: progress)
        guard let snapshot = snapshots.first(where: { $0.repositoryID == target.repositoryID && $0.selectedRef == target.sourceRef }), let localHead = snapshot.selectedOID else { throw BridgeError.invalid("选中源 ref 缺少 HEAD") }
        var repository = try await store.repository(target.repositoryID); repository.sourceRef = target.sourceRef
        guard let checkpoint = try await store.checkpoint(target.id) else { throw BridgeError.mapping("没有此目标的同步基线；请先执行经核验的首次发布或从备份恢复 map") }
        let baseline = try await store.epoch(checkpoint.epochID)
        guard baseline.targetID == target.id, baseline.repositoryID == target.repositoryID,
              try TargetURL.normalized(baseline.url) == TargetURL.normalized(target.url), baseline.sourceRef == target.sourceRef, baseline.targetRef == target.targetRef else { throw BridgeError.stale("目标 URL / ref 已改变，不能沿用旧基线；请生成新 epoch 发布/迁移计划") }
        let author = repository.localAuthor
        let committer = repository.localCommitter
        guard let author, let committer else { throw BridgeError.invalid("请为此源仓库保存独立的本机 Author / Committer 默认身份") }
        try author.validate(); try committer.validate()
        let id = UUID(), log = TaskLog(root: root, taskID: id, sink: progress)
        try await store.saveTask(BridgeTask(id: id, repositoryID: repository.id, targetID: target.id, kind: "sync", state: .running, detail: "拉回到隔离对象库并检查连续性"))
        do {
            log.emit(ProgressEvent(taskID: id, stage: "隔离源快照", message: "复制选中分支的对象并核对本机同步基线"))
            let source = try await snapshotSource(repository, expected: snapshot)
            try await validateCanonicalContinuity(checkpoint, localHead: localHead, source: source)
            log.emit(ProgressEvent(taskID: id, stage: "准备认证", message: "读取此目标的 SSH / credential profile"))
            let auth = try await ssh.prepare(target: target, source: repository, runner: runner)
            let publishPath = publishURL(target, epochID: baseline.id)
            guard FileManager.default.fileExists(atPath: publishPath.appendingPathComponent("HEAD").path) else { throw BridgeError.mapping("持久发布对象库丢失，请恢复同步备份") }
            var publish = managedGit(publishPath, authentication: auth)
            guard try await publish.oid(checkpoint.remoteHead) == checkpoint.remoteHead else {
                throw BridgeError.mapping("已确认发布提交的对象库丢失或不完整，请恢复完整同步备份")
            }
            let remote: String, fromStatus: Bool
            if let observed = observedRemote {
                // The status check of this receive already fetched these objects: no second network round trip.
                guard try await publish.oid(observed) == observed else {
                    throw BridgeError.stale("交接检查的远端快照已不可用，请重新检查")
                }
                _ = try await publish.checked(["update-ref", "refs/bridge/observed", observed])
                remote = observed; fromStatus = true
            } else {
                log.emit(ProgressEvent(taskID: id, stage: "拉取远端对象", message: "下载 \(target.displayName) 到隔离对象库并核对远端连续性"))
                guard let fetched = try await fetchRemoteHead(target, git: publish, ref: "refs/bridge/observed") else { throw BridgeError.stale("已同步远端分支被删除；停止自动合并") }
                remote = fetched; fromStatus = false
            }
            guard try await publish.isAncestor(checkpoint.remoteHead, remote) else { throw BridgeError.stale("远端发生 force push / rebase；不是保存基线的后代") }
            _ = try await source.checked(["fetch", "--no-tags", "--no-write-fetch-head", "--", publishPath.path, "+refs/bridge/observed:refs/bridge/remote/\(target.id.uuidString)/\(baseline.id.uuidString)"])
            let epoch = try await importEpoch(target: target, baseline: baseline)
            if epoch.id != baseline.id {
                try await HistoryRewriteEngine(store: store).inheritConfirmedMappings(from: checkpoint, into: epoch, localHead: localHead, git: source)
                let destination = publishURL(target, epochID: epoch.id)
                let format = try await source.text(["rev-parse", "--show-object-format"])
                try await ensureBare(destination, format: format)
                let next = managedGit(destination, authentication: auth)
                _ = try await next.checked(["fetch", "--no-tags", "--no-write-fetch-head", "--", publishPath.path, "+refs/bridge/observed:refs/bridge/observed"])
                publish = next
            }
            log.emit(ProgressEvent(taskID: id, stage: "恢复远端身份", message: "核对精确 anchor，只恢复远端新增节点"))
            let siblings = try await confirmedSiblingMappings(target: target, epoch: epoch, checkpoint: checkpoint, remote: remote, repository: repository, source: source)
            if !siblings.isEmpty { log.emit(ProgressEvent(taskID: id, stage: "复用其他分支", message: "\(siblings.count) 个提交已由其他分支交接，直接复用本机原提交")) }
            let restored = try await HistoryRewriteEngine(store: store).restore(remoteHead: remote, checkpoint: checkpoint, epoch: epoch, git: source, siblings: siblings,
                                                                             taskID: id, progress: { log.emit($0) })
            let localNew = Int(try await source.text(["rev-list", "--count", "\(checkpoint.localHeadAtSync)..\(localHead)"])) ?? 0
            let fromAnchor = Int(try await source.text(["rev-list", "--count", "\(checkpoint.canonicalAnchor)..\(localHead)"])) ?? 0
            let remoteNew = Int(try await publish.text(["rev-list", "--count", "\(checkpoint.remoteHead)..\(remote)"])) ?? 0
            log.emit(ProgressEvent(taskID: id, stage: "合并预演", message: "判定 fast-forward，或在隔离工作区执行三方 merge"))
            var outcome: SyncOutcome, candidate: String?, conflicts: [String] = []
            if restored.head == localHead {
                outcome = remoteNew == 0 ? .noChanges : .alreadyIntegrated
            } else if try await source.isAncestor(restored.head, localHead) {
                outcome = remoteNew == 0 ? .localOnly : .alreadyIntegrated
            } else if try await source.isAncestor(localHead, restored.head) {
                outcome = .fastForward; candidate = restored.head
            } else {
                let stagePath = stagingURL(id); try FileSystem.directory(stagePath.deletingLastPathComponent())
                _ = try await managedGit(root).checked(["clone", "--no-local", "--no-hardlinks", "--no-checkout", "--", sourceURL(repository.id).path, stagePath.path])
                let checkoutConfig = try await checkoutConfiguration(repository)
                let stage = managedGit(stagePath, extraConfig: checkoutConfig)
                _ = try await stage.checked(["fetch", "--no-tags", "--no-write-fetch-head", "--", sourceURL(repository.id).path, "\(restored.head):refs/bridge/restored"])
                for value in checkoutConfig { let parts = value.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false); _ = try await stage.checked(["config", String(parts[0]), String(parts[1])]) }
                _ = try await stage.checked(["checkout", "-B", "preview", localHead])
                var merge = stage
                merge.environment = ["GIT_AUTHOR_NAME": author.name, "GIT_AUTHOR_EMAIL": author.email, "GIT_COMMITTER_NAME": committer.name, "GIT_COMMITTER_EMAIL": committer.email, "GIT_MERGE_AUTOEDIT": "no"]
                merge.extraConfig += ["commit.gpgSign=false", "merge.autoStash=false"]
                _ = try await stage.checked(["config", "user.name", committer.name]); _ = try await stage.checked(["config", "user.email", committer.email])
                let decoder = ProgressDecoder(taskID: id, sink: { log.emit($0) })
                let result = try await merge.run(["merge", "--no-ff", "--no-edit", "--no-stat", restored.head], timeout: 180, onOutput: { decoder.consume(stream: $0, data: $1) })
                decoder.finish()
                if result.exitCode == 0 {
                    candidate = try await stage.oid("HEAD"); outcome = .mergeReady
                    guard let candidate, try await stage.isAncestor(localHead, candidate), try await stage.isAncestor(restored.head, candidate) else { throw BridgeError.mapping("三方候选不包含计划的双方 tip") }
                    let mergeObject = try await GitObjects.commit(candidate, in: stage)
                    guard mergeObject.parents == [localHead, restored.head] else { throw BridgeError.mapping("隔离 merge parent 顺序异常") }
                    _ = try await source.checked(["fetch", "--no-tags", "--no-write-fetch-head", "--", stagePath.path, "HEAD:refs/bridge/candidates/\(id.uuidString)"])
                } else {
                    conflicts = try await stage.checked(["diff", "--name-only", "--diff-filter=U", "-z", "--no-ext-diff", "--"]).stdout.split(separator: 0).map { String(decoding: $0, as: UTF8.self) }
                    if conflicts.isEmpty { _ = try result.checked() }
                    outcome = .conflicts
                }
            }
            let displayHead = candidate ?? restored.head
            log.emit(ProgressEvent(taskID: id, stage: "生成差异预览", message: "读取双方新增提交与实际文件变化"))
            let files = try await source.checked(["diff", "--name-only", "-z", "--no-ext-diff", "--no-textconv", localHead, displayHead, "--"]).stdout.split(separator: 0).map { String(decoding: $0, as: UTF8.self) }
            let stat = try await source.text(["diff", "--stat", "--no-ext-diff", "--no-textconv", localHead, displayHead, "--"])
            let remoteChanges = try await GitChangePreviews.files(from: checkpoint.remoteHead, to: remote, in: publish)
            let localChanges = try await GitChangePreviews.files(from: checkpoint.localHeadAtSync, to: localHead, in: source)
            let applicationChanges = try await GitChangePreviews.files(from: localHead, to: displayHead, in: source)
            try await inspector.revalidate(snapshots, repositories: repositories, progress: { log.emit($0) })
            if !fromStatus {
                log.emit(ProgressEvent(taskID: id, stage: "远端复核", message: "确认远端分支在预演期间未发生变化"))
                guard try await remoteHead(target, git: publish) == remote else { throw BridgeError.stale("远端在预演过程中变化，请重新分析") }
            }
            let plan = SyncPlan(id: id, target: target, epochID: epoch.id, snapshots: snapshots, sourceSnapshot: snapshot, checkpoint: checkpoint, authentication: auth,
                                remoteHead: remote, restoredHead: restored.head, candidateHead: candidate, outcome: outcome, localNewCommits: localNew,
                                localCommitsFromAnchor: fromAnchor, remoteNewCommits: remoteNew, changedFiles: files, diffStat: Redactor.clean(stat), conflicts: conflicts,
                                restore: restored, mergeAuthor: author, mergeCommitter: committer, created: Date(),
                                remoteChanges: remoteChanges, localChanges: localChanges, applicationChanges: applicationChanges, importRules: epoch.rules)
            try await store.savePlan(plan, id: id, kind: "sync")
            if outcome == .noChanges || outcome == .alreadyIntegrated {
                let anchorObject = try await GitObjects.commit(restored.head, in: source)
                try await store.saveCheckpoint(SyncCheckpoint(targetID: target.id, epochID: epoch.id, canonicalAnchor: restored.head, remoteHead: remote, localHeadAtSync: localHead, tree: anchorObject.tree, updated: Date(), operation: "checked-integrated"))
            }
            _ = try await updateTask(id, state: plan.canApply || outcome == .conflicts ? .prepared : .succeeded, detail: outcome.label)
            log.emit(ProgressEvent(taskID: id, stage: "预演结束", message: "\(outcome.label) · 本机新提交 \(localNew) / 远端新提交 \(remoteNew)"))
            return plan
        } catch {
            _ = try await updateTask(id, state: Task.isCancelled ? .cancelled : .failed, detail: error.localizedDescription)
            log.emit(ProgressEvent(taskID: id, stage: "分析停止", message: error.localizedDescription)); throw error
        }
    }

    private func analyzeUntrackedTargetLocked(target proposed: PublishTarget, persist: Bool, repositories: [RepositoryRecord], baseline: ReceiveBaseline? = nil,
                                              snapshot: Bool = false, progress: ProgressSink?) async throws -> SyncPlan {
        // A new or updated pending target (persist == true) is saved only after the preflight,
        // donor and remote-ref checks pass; blocked or failed previews leave no target row behind.
        let target = proposed
        let normalizedURL = try TargetURL.normalized(target.url)
        try await store.requireUniqueEnabledDestination(target)
        let siblingTargets = try await store.targets(repositoryID: target.repositoryID).filter {
            $0.id != target.id && (try? TargetURL.normalized($0.url)) == normalizedURL
        }
        var confirmedCandidates: [(target: PublishTarget, checkpoint: SyncCheckpoint, baseline: MappingEpoch)] = []
        for sibling in siblingTargets {
            if let cp = try await store.checkpoint(sibling.id) {
                let baseline = try await store.epoch(cp.epochID)
                if baseline.targetID == sibling.id, baseline.repositoryID == target.repositoryID,
                   baseline.sourceRef == sibling.sourceRef, baseline.targetRef == sibling.targetRef,
                   (try? TargetURL.normalized(baseline.url)) == normalizedURL {
                    confirmedCandidates.append((sibling, cp, baseline))
                }
            }
        }
        var skipped: [String] = []
        func noConfirmedBaseline() -> BridgeError {
            .mapping("此发布目标尚无已同步的基准分支；请先完成至少一个本机分支的首次发布，建立映射后再拉回远端新分支"
                     + (skipped.isEmpty ? "" : "（已跳过：\(skipped.joined(separator: "；"))）"))
        }
        guard !confirmedCandidates.isEmpty else { throw noConfirmedBaseline() }
        let preferredGroup = confirmedCandidates.filter { $0.target.presentationID == target.presentationID }
        let basisPool = preferredGroup.isEmpty ? confirmedCandidates : preferredGroup

        let repository = try await store.repository(target.repositoryID)
        let rawRepoGit = GitClient(path: repository.path, runner: runner)
        // Read-only listing. Only donor branches and the target branch are copied below.
        let localHeads = try await localBranchHeads(rawRepoGit)
        var present: [(target: PublishTarget, checkpoint: SyncCheckpoint, baseline: MappingEpoch)] = []
        for entry in basisPool {
            if localHeads[entry.target.sourceRef] != nil { present.append(entry) }
            else { skipped.append("\(entry.target.sourceBranch)：本机分支已不存在") }
        }
        guard !present.isEmpty else { throw noConfirmedBaseline() }
        let existingLocalOID = localHeads[target.sourceRef]
        if existingLocalOID == nil {
            try await validateNewLocalBranch(target.sourceRef, existing: Set(localHeads.keys))
        }
        var preflightScope = repositories
        if let idx = preflightScope.firstIndex(where: { $0.id == target.repositoryID }), localHeads[preflightScope[idx].sourceRef] == nil {
            preflightScope[idx].sourceRef = present[0].target.sourceRef
        }
        for entry in present where !preflightScope.contains(where: { $0.id == target.repositoryID && $0.sourceRef == entry.target.sourceRef }) {
            var siblingRepo = repository
            siblingRepo.sourceRef = entry.target.sourceRef
            preflightScope.append(siblingRepo)
        }
        let snapshots = try await inspector.preflight(preflightScope, progress: progress)
        guard let baseRepoSnapshot = snapshots.first(where: { $0.repositoryID == repository.id }) else {
            throw BridgeError.invalid("缺少源工作区预检快照")
        }
        guard let author = repository.localAuthor, let committer = repository.localCommitter else {
            throw BridgeError.invalid("请为此源仓库保存独立的本机 Author / Committer 默认身份")
        }
        try author.validate(); try committer.validate()

        let id = UUID(), log = TaskLog(root: root, taskID: id, sink: progress)
        try await store.saveTask(BridgeTask(id: id, repositoryID: repository.id, targetID: persist ? nil : target.id, kind: "sync", state: .running, detail: "拉取远端新分支到隔离对象库并恢复身份"))
        let sourcePath = sourceURL(repository.id)
        let source = managedGit(sourcePath)
        // Analysis-scoped refs (copied donor/target heads, observed remote) are removed afterwards.
        let scratch = "refs/bridge/analysis/\(id.uuidString)"
        do {
            for reason in skipped { log.emit(ProgressEvent(taskID: id, stage: "跳过基准分支", message: reason)) }
            log.emit(ProgressEvent(taskID: id, stage: "隔离源快照", message: "只复制基准分支与目标分支的历史，并核对已确认映射基线"))
            let format = try await rawRepoGit.text(["rev-parse", "--show-object-format"])
            try await ensureBare(sourcePath, format: format)
            var copiedRefs = Set(present.map(\.target.sourceRef))
            if existingLocalOID != nil { copiedRefs.insert(target.sourceRef) }
            let copied = copiedRefs.sorted()
            func scratchHead(_ ref: String) -> String { scratch + "/heads/" + String(ref.dropFirst("refs/heads/".count)) }
            _ = try await source.checked(["fetch", "--no-tags", "--no-write-fetch-head", "--no-recurse-submodules", "--", repository.path] + copied.map { "+\($0):\(scratchHead($0))" })
            for ref in copied {
                guard try await source.oid(scratchHead(ref)) == localHeads[ref] else {
                    throw BridgeError.stale("复制源对象期间本机分支 \(ref.dropFirst("refs/heads/".count)) 发生变化，请重新分析")
                }
            }

            var donors: [(choice: ReceiveBaseline, checkpoint: SyncCheckpoint, baseline: MappingEpoch, git: GitClient)] = []
            for entry in present {
                let siblingLocalHead = localHeads[entry.target.sourceRef]!
                var skipReason: String?
                do {
                    try await validateCanonicalContinuity(entry.checkpoint, localHead: siblingLocalHead, source: source)
                } catch BridgeError.stale(_) {
                    skipReason = "\(entry.target.sourceBranch)：本机分支已不再包含上次同步的历史（reset/rebase）"
                } catch BridgeError.mapping(_) {
                    skipReason = "\(entry.target.sourceBranch)：上次同步的本机提交对象不可用"
                }
                if let skipReason {
                    skipped.append(skipReason)
                    log.emit(ProgressEvent(taskID: id, stage: "跳过基准分支", message: skipReason))
                    continue
                }
                let siblingPublishPath = publishURL(entry.target, epochID: entry.baseline.id)
                guard FileManager.default.fileExists(atPath: siblingPublishPath.appendingPathComponent("HEAD").path) else {
                    throw BridgeError.mapping("基准分支的持久发布对象库丢失，请恢复同步备份")
                }
                let siblingPublishGit = managedGit(siblingPublishPath)
                guard try await siblingPublishGit.oid(entry.checkpoint.remoteHead) == entry.checkpoint.remoteHead else {
                    throw BridgeError.mapping("基准分支已确认发布对象缺失，请恢复完整同步备份")
                }
                donors.append((ReceiveBaseline(target: entry.target, checkpoint: entry.checkpoint), entry.checkpoint, entry.baseline, siblingPublishGit))
            }
            guard !donors.isEmpty else { throw noConfirmedBaseline() }

            log.emit(ProgressEvent(taskID: id, stage: "准备认证", message: "读取此目标的 SSH / credential profile"))
            let auth = try await ssh.prepare(target: target, source: repository, runner: runner)
            log.emit(ProgressEvent(taskID: id, stage: "拉取远端对象", message: "下载 \(target.name) · \(target.targetBranch) 到隔离对象库"))
            let remoteGit = managedGit(sourcePath, authentication: auth)
            guard let remote = try await fetchRemoteHead(target, git: remoteGit, ref: scratch + "/observed") else {
                throw BridgeError.stale("远端分支 \(target.targetBranch) 已不存在")
            }
            var sources: [(checkpoint: SyncCheckpoint, baseline: MappingEpoch, git: GitClient, sharedHeads: [String])] = []
            var choices: [ReceiveBaseline] = []
            donors.sort { lhs, rhs in
                let left = lhs.choice, right = rhs.choice
                if (left == baseline) != (right == baseline) { return left == baseline }
                return (left.sourceRef, left.remoteRef, left.id.uuidString) < (right.sourceRef, right.remoteRef, right.id.uuidString)
            }
            for entry in donors {
                _ = try await source.checked(["fetch", "--no-tags", "--no-write-fetch-head", "--", entry.git.path, "\(entry.checkpoint.remoteHead):\(scratch)/donor/\(entry.baseline.id.uuidString)"])
                let bases = try await source.run(["merge-base", "--all", entry.checkpoint.remoteHead, remote])
                if bases.exitCode == 1 { continue }
                let shared = try bases.checked().text.split(separator: "\n").map(String.init)
                for head in shared { try ObjectID.validate(head) }
                sources.append((entry.checkpoint, entry.baseline, entry.git, shared))
                choices.append(entry.choice)
            }
            if let baseline, choices.first != baseline {
                throw BridgeError.stale("所选本机基线已变化或不再属于该远端分支的已确认历史，请重新检查并选择基线")
            }
            guard let referenceBaseline = sources.first?.baseline else {
                throw BridgeError.mapping("远端分支与本机已发布历史没有共同映射基线，停止自动接入")
            }
            let compatible = sources.indices.filter { sources[$0].baseline.rules.hasSameExportIdentity(as: referenceBaseline.rules) }
            if compatible.count != sources.count {
                // A new branch must inherit one confirmed export identity, even during a partial migration.
                guard baseline != nil else { throw BridgeError.ambiguousReceiveBaseline(choices) }
                sources = compatible.map { sources[$0] }
                choices = compatible.map { choices[$0] }
            }
            var desired = target
            if !referenceBaseline.rules.hasSameExportIdentity(as: target.rules) {
                // Export migration is still pending: import under the confirmed export history.
                desired.url = referenceBaseline.url
                desired.rules.author = referenceBaseline.rules.author
                desired.rules.committer = referenceBaseline.rules.committer
                desired.rules.coAuthors = referenceBaseline.rules.coAuthors
            }
            let rewriter = HistoryRewriteEngine(store: store)
            let collected = try await rewriter.collectCrossBranchConfirmedMappings(
                from: sources, repositoryID: target.repositoryID, url: desired.url, rules: desired.rules,
                localBranchHeads: choices.map { localHeads[$0.sourceRef]! }, sourceGit: source, preferFirst: baseline != nil)
            if !collected.ambiguous.isEmpty {
                throw BridgeError.ambiguousReceiveBaseline(collected.ambiguous.sorted().map { choices[$0] })
            }
            let inherited = collected.mappings
            if let baseline {
                let kept = Set(collected.kept)
                for (index, choice) in choices.enumerated() where !kept.contains(index) {
                    let reason = "\(choice.sourceRef)：同步记录冲突，本次按所选本机基线 \(baseline.sourceRef) 恢复"
                    log.emit(ProgressEvent(taskID: id, stage: "跳过基准分支", message: reason))
                }
            }
            let excludingRemoteHeads = Array(Set(collected.kept.flatMap { sources[$0].sharedHeads })).sorted()
            if persist {
                try await store.saveTarget(target)
                var task = try await store.task(id); task.targetID = target.id; try await store.saveTask(task)
            }
            let walk = Set(try await GitObjects.commits(remote, excludingMany: excludingRemoteHeads, in: source))
            let epoch = try await untrackedMappingEpoch(target: target, desired: desired, inherited: inherited, walk: walk)
            let destinationPublishPath = publishURL(target, epochID: epoch.id)
            try await ensureBare(destinationPublishPath, format: format)
            let publish = managedGit(destinationPublishPath, authentication: auth)
            // Store the published objects before saving the maps that reference them.
            _ = try await publish.checked(["fetch", "--no-tags", "--no-write-fetch-head", "--", sourcePath.path, "+\(scratch)/observed:refs/bridge/observed"])
            guard try await publish.oid("refs/bridge/observed") == remote else { throw BridgeError.stale("远端在查询后发生变化，请重新生成计划") }
            _ = try await source.checked(["update-ref", "refs/bridge/remote/\(target.id.uuidString)/\(epoch.id.uuidString)", remote])
            try await store.saveMappings(inherited.map { var map = $0; map.epochID = epoch.id; return map })

            log.emit(ProgressEvent(taskID: id, stage: "恢复远端分支身份", message: "复用已映射共同祖先，恢复新分支独有提交"))
            let restored = try await rewriter.restoreFromConfirmedAncestry(
                remoteHead: remote,
                excludingRemoteHeads: excludingRemoteHeads,
                epoch: epoch,
                git: source,
                taskID: id,
                progress: { log.emit($0) }
            )

            let allMappings = try await store.mappings(epochID: epoch.id)
            let reverseMap = Dictionary(uniqueKeysWithValues: allMappings.map { ($0.published, $0) })
            var bestForkRemoteOID: String?
            var bestDistance = Int.max
            let comparisonForks = baseline == nil ? excludingRemoteHeads : sources[0].sharedHeads.sorted()
            for fork in comparisonForks {
                let distance = Int(try await publish.text(["rev-list", "--count", "\(fork)..\(remote)"])) ?? Int.max
                if distance < bestDistance {
                    bestDistance = distance
                    bestForkRemoteOID = fork
                }
            }
            guard let forkRemoteOID = bestForkRemoteOID, let forkMapping = reverseMap[forkRemoteOID] else {
                throw BridgeError.mapping("远端分支与本机已发布历史没有共同映射基线，停止自动接入")
            }

            var targetSourceSnapshot = baseRepoSnapshot
            targetSourceSnapshot.selectedRef = target.sourceRef
            targetSourceSnapshot.selectedOID = existingLocalOID

            let forkCheckpoint = SyncCheckpoint(
                targetID: target.id,
                epochID: epoch.id,
                canonicalAnchor: forkMapping.canonical,
                remoteHead: forkMapping.published,
                localHeadAtSync: existingLocalOID ?? forkMapping.canonical,
                tree: forkMapping.tree,
                updated: Date(),
                operation: "branch-fork-anchor"
            )

            let remoteNew = Int(try await publish.text(["rev-list", "--count", "\(forkMapping.published)..\(remote)"])) ?? restored.total
            var outcome: SyncOutcome
            var candidate: String?
            var conflicts: [String] = []
            var localNew = 0
            var fromAnchor = 0
            let comparisonBaseOID: String

            if let localHead = existingLocalOID {
                comparisonBaseOID = localHead
                localNew = Int(try await source.text(["rev-list", "--count", "\(forkMapping.canonical)..\(localHead)"])) ?? 0
                fromAnchor = localNew
                if restored.head == localHead {
                    outcome = remoteNew == 0 ? .noChanges : .alreadyIntegrated
                } else if try await source.isAncestor(restored.head, localHead) {
                    outcome = remoteNew == 0 ? .localOnly : .alreadyIntegrated
                } else if try await source.isAncestor(localHead, restored.head) {
                    outcome = .fastForward; candidate = restored.head
                } else {
                    let stagePath = stagingURL(id); try FileSystem.directory(stagePath.deletingLastPathComponent())
                    _ = try await managedGit(root).checked(["clone", "--no-local", "--no-hardlinks", "--no-checkout", "--", sourcePath.path, stagePath.path])
                    let checkoutConfig = try await checkoutConfiguration(repository)
                    let stage = managedGit(stagePath, extraConfig: checkoutConfig)
                    // The clone only carries refs/heads/*; both merge sides are fetched explicitly.
                    _ = try await stage.checked(["fetch", "--no-tags", "--no-write-fetch-head", "--", sourcePath.path, "\(restored.head):refs/bridge/restored", "\(localHead):refs/bridge/local"])
                    for value in checkoutConfig { let parts = value.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false); _ = try await stage.checked(["config", String(parts[0]), String(parts[1])]) }
                    _ = try await stage.checked(["checkout", "-B", "preview", localHead])
                    var merge = stage
                    merge.environment = ["GIT_AUTHOR_NAME": author.name, "GIT_AUTHOR_EMAIL": author.email, "GIT_COMMITTER_NAME": committer.name, "GIT_COMMITTER_EMAIL": committer.email, "GIT_MERGE_AUTOEDIT": "no"]
                    merge.extraConfig += ["commit.gpgSign=false", "merge.autoStash=false"]
                    _ = try await stage.checked(["config", "user.name", committer.name]); _ = try await stage.checked(["config", "user.email", committer.email])
                    let decoder = ProgressDecoder(taskID: id, sink: { log.emit($0) })
                    let result = try await merge.run(["merge", "--no-ff", "--no-edit", "--no-stat", restored.head], timeout: 180, onOutput: { decoder.consume(stream: $0, data: $1) })
                    decoder.finish()
                    if result.exitCode == 0 {
                        candidate = try await stage.oid("HEAD"); outcome = .mergeReady
                        guard let candidate, try await stage.isAncestor(localHead, candidate), try await stage.isAncestor(restored.head, candidate) else { throw BridgeError.mapping("三方候选不包含计划的双方 tip") }
                        let mergeObject = try await GitObjects.commit(candidate, in: stage)
                        guard mergeObject.parents == [localHead, restored.head] else { throw BridgeError.mapping("隔离 merge parent 顺序异常") }
                        _ = try await source.checked(["fetch", "--no-tags", "--no-write-fetch-head", "--", stagePath.path, "HEAD:refs/bridge/candidates/\(id.uuidString)"])
                    } else {
                        conflicts = try await stage.checked(["diff", "--name-only", "--diff-filter=U", "-z", "--no-ext-diff", "--"]).stdout.split(separator: 0).map { String(decoding: $0, as: UTF8.self) }
                        if conflicts.isEmpty { _ = try result.checked() }
                        outcome = .conflicts
                    }
                }
            } else {
                comparisonBaseOID = forkMapping.canonical
                outcome = .createBranch
                candidate = restored.head
            }

            let displayHead = candidate ?? restored.head
            log.emit(ProgressEvent(taskID: id, stage: "生成差异预览", message: "统计新分支文件变化与身份恢复摘要"))
            let files = try await source.checked(["diff", "--name-only", "-z", "--no-ext-diff", "--no-textconv", comparisonBaseOID, displayHead, "--"]).stdout.split(separator: 0).map { String(decoding: $0, as: UTF8.self) }
            let stat = try await source.text(["diff", "--stat", "--no-ext-diff", "--no-textconv", comparisonBaseOID, displayHead, "--"])
            let remoteChanges = try await GitChangePreviews.files(from: forkMapping.published, to: remote, in: publish)
            let localChanges = existingLocalOID != nil ? try await GitChangePreviews.files(from: forkMapping.canonical, to: comparisonBaseOID, in: source) : []
            let applicationChanges = try await GitChangePreviews.files(from: comparisonBaseOID, to: displayHead, in: source)
            try await inspector.revalidate(snapshots, repositories: preflightScope, progress: { log.emit($0) })
            if !snapshot {
                guard try await remoteHead(target, git: publish) == remote else { throw BridgeError.stale("远端新分支在预演过程中发生变化，请重新分析") }
            }
            guard (try await rawRepoGit.oid(target.sourceRef)) == existingLocalOID else {
                throw BridgeError.stale("预演期间本机同名分支状态发生变化，请重新分析")
            }

            let plan = SyncPlan(
                id: id,
                target: target,
                epochID: epoch.id,
                snapshots: snapshots,
                sourceSnapshot: targetSourceSnapshot,
                checkpoint: forkCheckpoint,
                authentication: auth,
                remoteHead: remote,
                restoredHead: restored.head,
                candidateHead: candidate,
                outcome: outcome,
                localNewCommits: localNew,
                localCommitsFromAnchor: fromAnchor,
                remoteNewCommits: remoteNew,
                changedFiles: files,
                diffStat: Redactor.clean(stat),
                conflicts: conflicts,
                restore: restored,
                mergeAuthor: author,
                mergeCommitter: committer,
                created: Date(),
                remoteChanges: remoteChanges,
                localChanges: localChanges,
                applicationChanges: applicationChanges,
                importRules: epoch.rules
            )
            try await store.savePlan(plan, id: id, kind: "sync")
            // The local branch already contains the restored remote tip (or the remote tip is a
            // mapped donor commit the local branch descends from): record the baseline and activate.
            if [.noChanges, .alreadyIntegrated, .localOnly].contains(outcome), let localHead = existingLocalOID {
                let anchorObject = try await GitObjects.commit(restored.head, in: source)
                let confirmed = SyncCheckpoint(targetID: target.id, epochID: epoch.id, canonicalAnchor: restored.head, remoteHead: remote, localHeadAtSync: localHead, tree: anchorObject.tree, updated: Date(), operation: "checked-integrated")
                try await store.activateImportedBranchTarget(target, checkpoint: confirmed)
            }
            _ = try await updateTask(id, state: plan.canApply || outcome == .conflicts ? .prepared : .succeeded, detail: outcome.label)
            log.emit(ProgressEvent(taskID: id, stage: "预演结束", message: "\(outcome.label) · 远端新分支提交 \(remoteNew)"))
            await removeAnalysisRefs(scratch, in: source, log: log)
            return plan
        } catch {
            await removeAnalysisRefs(scratch, in: source, log: log)
            _ = try await updateTask(id, state: Task.isCancelled ? .cancelled : .failed, detail: error.localizedDescription)
            log.emit(ProgressEvent(taskID: id, stage: "分析停止", message: error.localizedDescription))
            throw error
        }
    }

    /// Chooses the mapping epoch of an untracked-branch analysis. An earlier epoch with the same
    /// rules is reused only if every map it already holds is either an identical confirmed donor
    /// map or the restore of a commit that is still on the remote branch. Otherwise a fresh epoch
    /// is created, so unapplied preview maps never block or alter confirmed inheritance and the
    /// result equals a restore into an empty epoch. Existing epochs are never modified.
    private func untrackedMappingEpoch(target: PublishTarget, desired: PublishTarget, inherited: [CommitMapping], walk: Set<String>) async throws -> MappingEpoch {
        let byPublished = Dictionary(inherited.map { ($0.published, $0) }, uniquingKeysWith: { first, _ in first })
        let byCanonical = Dictionary(inherited.map { ($0.canonical, $0) }, uniquingKeysWith: { first, _ in first })
        let candidates = try await store.epochs(targetID: target.id).filter {
            $0.repositoryID == target.repositoryID && $0.url == desired.url && $0.sourceRef == target.sourceRef &&
                $0.targetRef == target.targetRef && $0.rules == desired.rules
        }.sorted {
            if ($0.id == target.epochID) != ($1.id == target.epochID) { return $0.id == target.epochID }
            return $0.created == $1.created ? $0.id.uuidString < $1.id.uuidString : $0.created > $1.created
        }
        search: for candidate in candidates {
            for map in try await store.mappings(epochID: candidate.id) {
                if let confirmed = byPublished[map.published] ?? byCanonical[map.canonical] {
                    guard confirmed.canonical == map.canonical, confirmed.published == map.published, confirmed.tree == map.tree,
                          confirmed.canonicalParents == map.canonicalParents, confirmed.publishedParents == map.publishedParents else { continue search }
                } else if !walk.contains(map.published) {
                    continue search
                }
            }
            return candidate
        }
        var fresh = desired
        fresh.epochID = UUID()
        let epoch = MappingEpoch(target: fresh)
        try await store.saveEpoch(epoch)
        return epoch
    }

    private func importEpoch(target: PublishTarget, baseline: MappingEpoch) async throws -> MappingEpoch {
        guard !baseline.rules.hasSameImportIdentity(as: target.rules) else { return baseline }
        if baseline.rules.hasSameExportIdentity(as: target.rules) {
            let epoch = try await store.epoch(target.epochID)
            guard epoch.targetID == target.id, epoch.repositoryID == target.repositoryID, epoch.rules == target.rules else {
                throw BridgeError.mapping("当前导入版本与目标配置不一致，请检查映射备份")
            }
            return epoch
        }
        // Export migration is still pending. Import under the confirmed export
        // history while using the current local identity, without pushing refs.
        var importTarget = target
        importTarget.epochID = UUID()
        importTarget.url = baseline.url
        importTarget.rules.author = baseline.rules.author
        importTarget.rules.committer = baseline.rules.committer
        importTarget.rules.coAuthors = baseline.rules.coAuthors
        if let existing = try await store.epochs(targetID: target.id).first(where: {
            $0.repositoryID == target.repositoryID && $0.url == importTarget.url &&
            $0.sourceRef == target.sourceRef && $0.targetRef == target.targetRef && $0.rules == importTarget.rules
        }) { return existing }
        let epoch = MappingEpoch(target: importTarget)
        try await store.saveEpoch(epoch)
        return epoch
    }

    func validateSyncPlanConfiguration(_ plan: SyncPlan) async throws {
        guard try await store.target(plan.target.id) == plan.target else {
            throw BridgeError.stale("目标/规则或基线已改变，请重新预演")
        }
        let storedCheckpoint = try await store.checkpoint(plan.target.id)
        if storedCheckpoint != plan.checkpoint {
            guard storedCheckpoint == nil && plan.checkpoint.operation == "branch-fork-anchor" else {
                throw BridgeError.stale("目标/规则或基线已改变，请重新预演")
            }
        }
        let epoch = try await store.epoch(plan.epochID)
        guard epoch.targetID == plan.target.id, epoch.repositoryID == plan.target.repositoryID,
              epoch.sourceRef == plan.target.sourceRef, epoch.targetRef == plan.target.targetRef,
              try TargetURL.normalized(epoch.url) == TargetURL.normalized(plan.target.url),
              epoch.rules.hasSameImportIdentity(as: plan.target.rules),
              plan.importRules == nil || plan.importRules == epoch.rules else {
            throw BridgeError.stale("此预演使用的导入身份已过期，请按当前姓名和邮箱重新分析；源文件夹未修改")
        }
    }

    func checkoutConfiguration(_ repository: RepositoryRecord) async throws -> [String] {
        let git = GitClient(path: repository.path, runner: runner)
        var result: [String] = []
        for key in ["core.autocrlf", "core.eol", "core.symlinks", "core.filemode", "core.ignorecase"] {
            let value = try await git.run(["config", "--get", key]).text
            if !value.isEmpty {
                guard ["true", "false", "input", "lf", "crlf", "native"].contains(value.lowercased()) else { throw BridgeError.unsupported("\(key) checkout 配置无法等价预演") }
                result.append(key + "=" + value)
            }
        }
        return result
    }
    public func readSyncDiff(planID: UUID, file: String? = nil) async throws -> String {
        let plan: SyncPlan = try await store.plan(SyncPlan.self, id: planID)
        let baseOID = plan.sourceSnapshot.selectedOID ?? plan.checkpoint.canonicalAnchor
        var args = ["diff", "--no-ext-diff", "--no-textconv", baseOID, plan.candidateHead ?? plan.restoredHead, "--"]
        if let file { args.append(file) }
        return Redactor.clean(try await managedGit(sourceURL(plan.target.repositoryID)).text(args))
    }
    public func readResolvedConflict(planID: UUID) async throws -> SyncPlan {
        let plan: SyncPlan = try await store.plan(SyncPlan.self, id: planID)
        let records = try await records(for: plan.snapshots)
        return try await withLocks(records.map(\.commonDirectory)) {
            try await self.readResolvedConflictLocked(plan, records: records)
        }
    }
    private func readResolvedConflictLocked(_ original: SyncPlan, records: [RepositoryRecord]) async throws -> SyncPlan {
        var plan = original
        guard plan.outcome == .conflicts else { throw BridgeError.invalid("此计划没有待处理的隔离冲突") }
        try await validateSyncPlanConfiguration(plan)
        try await inspector.revalidate(plan.snapshots, repositories: records)
        var stage = managedGit(stagingURL(plan.id))
        let unresolved = try await stage.checked(["diff", "--name-only", "--diff-filter=U", "-z", "--"]).stdout
        guard unresolved.isEmpty else { throw BridgeError.invalid("隔离副本仍有未解决冲突，请处理并 git add 后再检查") }
        stage.environment = ["GIT_AUTHOR_NAME": plan.mergeAuthor.name, "GIT_AUTHOR_EMAIL": plan.mergeAuthor.email, "GIT_COMMITTER_NAME": plan.mergeCommitter.name, "GIT_COMMITTER_EMAIL": plan.mergeCommitter.email]
        stage.extraConfig += ["commit.gpgSign=false"]
        let mergeHead = try await stage.text(["rev-parse", "--path-format=absolute", "--git-path", "MERGE_HEAD"])
        if FileManager.default.fileExists(atPath: mergeHead) { _ = try await stage.checked(["commit", "--no-edit", "--no-verify"]) }
        let clean = try await stage.checked(["status", "--porcelain=v2", "-z", "--untracked-files=all"]).stdout
        guard clean.isEmpty, let candidate = try await stage.oid("HEAD"), try await stage.isAncestor(plan.sourceSnapshot.selectedOID!, candidate), try await stage.isAncestor(plan.restoredHead, candidate) else {
            throw BridgeError.stale("隔离副本不干净或候选缺少双方 tip")
        }
        _ = try await managedGit(sourceURL(plan.target.repositoryID)).checked(["fetch", "--no-tags", "--no-write-fetch-head", "--", stagingURL(plan.id).path, "HEAD:refs/bridge/candidates/\(plan.id.uuidString)"])
        plan.candidateHead = candidate; plan.conflicts = []; plan.outcome = .mergeReady
        let source = managedGit(sourceURL(plan.target.repositoryID))
        plan.changedFiles = try await source.checked(["diff", "--name-only", "-z", "--no-ext-diff", "--no-textconv", plan.sourceSnapshot.selectedOID!, candidate, "--"]).stdout.split(separator: 0).map { String(decoding: $0, as: UTF8.self) }
        plan.diffStat = Redactor.clean(try await source.text(["diff", "--stat", "--no-ext-diff", "--no-textconv", plan.sourceSnapshot.selectedOID!, candidate, "--"]))
        plan.applicationChanges = try await GitChangePreviews.files(from: plan.sourceSnapshot.selectedOID!, to: candidate, in: source)
        try await store.savePlan(plan, id: plan.id, kind: "sync"); _ = try await updateTask(plan.id, state: .prepared, detail: "人工解决后的隔离候选已验证，待明确应用")
        return plan
    }
    public nonisolated func isolatedMergeDirectory(planID: UUID) -> URL { root.appendingPathComponent("staging/\(planID.uuidString)/merge") }
}
