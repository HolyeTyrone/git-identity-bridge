import Foundation

public enum SyncOutcome: String, Codable, Sendable {
    case noChanges, localOnly, alreadyIntegrated, fastForward, mergeReady, conflicts
    public var label: String {
        switch self {
        case .noChanges: "双方无新增"
        case .localOnly: "本机有待发布提交"
        case .alreadyIntegrated: "本机已包含远端恢复结果"
        case .fastForward: "可 fast-forward"
        case .mergeReady: "三方合并候选就绪"
        case .conflicts: "隔离副本存在冲突"
        }
    }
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
    public var canApply: Bool { (outcome == .fastForward || outcome == .mergeReady) && candidateHead != nil }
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
    public func analyzeSync(targetID: UUID, selectedRepositoryIDs: [UUID]? = nil, progress: ProgressSink? = nil) async throws -> SyncPlan {
        let target = try await store.target(targetID)
        var repositories = try await (selectedRepositoryIDs ?? [target.repositoryID]).asyncMap { try await self.store.repository($0) }
        guard repositories.contains(where: { $0.id == target.repositoryID }) else { throw BridgeError.invalid("拉回目标所在仓库必须在选中工作区中") }
        if !repositories.contains(where: { $0.id == target.repositoryID && $0.sourceRef == target.sourceRef }) {
            var record = try await store.repository(target.repositoryID); record.sourceRef = target.sourceRef; repositories.append(record)
        }
        let scope = repositories
        return try await withLocks(scope.map(\.commonDirectory)) { try await self.analyzeSyncLocked(target: target, repositories: scope, progress: progress) }
    }
    private func analyzeSyncLocked(target: PublishTarget, repositories: [RepositoryRecord], progress: ProgressSink?) async throws -> SyncPlan {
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
            log.emit(ProgressEvent(taskID: id, stage: "读取远端", message: "查询 \(target.displayName) 的当前分支"))
            guard let remote = try await remoteHead(target, git: publish) else { throw BridgeError.stale("已同步远端分支被删除；停止自动合并") }
            log.emit(ProgressEvent(taskID: id, stage: "拉取远端对象", message: "下载到隔离对象库并核对远端连续性"))
            try await fetchRemote(target, expected: remote, git: publish, ref: "refs/bridge/observed")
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
            let restored = try await HistoryRewriteEngine(store: store).restore(remoteHead: remote, checkpoint: checkpoint, epoch: epoch, git: source, taskID: id, progress: { log.emit($0) })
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
            log.emit(ProgressEvent(taskID: id, stage: "远端复核", message: "确认远端分支在预演期间未发生变化"))
            guard try await remoteHead(target, git: publish) == remote else { throw BridgeError.stale("远端在预演过程中变化，请重新分析") }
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
        guard try await store.target(plan.target.id) == plan.target, try await store.checkpoint(plan.target.id) == plan.checkpoint else {
            throw BridgeError.stale("目标/规则或基线已改变，请重新预演")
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
        var args = ["diff", "--no-ext-diff", "--no-textconv", plan.sourceSnapshot.selectedOID!, plan.candidateHead ?? plan.restoredHead, "--"]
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
