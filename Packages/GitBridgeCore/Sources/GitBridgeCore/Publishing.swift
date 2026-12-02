import Foundation

public enum PublishMode: String, Codable, Sendable { case initial, incremental, migration }
public struct PublishHistoryReplacement: Codable, Sendable {
    public var previousTarget: PublishTarget
    public var remoteCommitCount: Int
    public var removedCommitCount: Int
    public var addedCommitCount: Int
    public var fileChanges: [FileChangePreview]
}
public struct PublishPlan: Codable, Sendable, Identifiable {
    public var id: UUID
    public var target: PublishTarget
    public var snapshot: SourceSnapshot
    public var expectedRemote: String?
    public var expectedCheckpoint: SyncCheckpoint?
    public var authentication: PreparedAuthentication
    public var rewrite: RewriteSummary
    public var mode: PublishMode
    public var oldRemoteBackup: String?
    public var sourceRemotes: [RemoteInfo]? = nil
    public var historyReplacement: PublishHistoryReplacement? = nil
    public var oldRemoteBackupDigest: String? = nil
    public var expectedTarget: PublishTarget { historyReplacement?.previousTarget ?? target }
}
/// Why a branch could not be planned; drives the send sheet's per-branch actions.
public enum PlanningFailureKind: String, Codable, Sendable {
    case remoteAhead, localHistoryChanged, remoteHistoryChanged, baselineMissing, authentication, other
}
public struct PlanningFailure: Codable, Sendable, Identifiable {
    public var id: UUID
    public var targetID: UUID
    public var targetName: String
    public var reason: String
    public var canReplaceHistory: Bool? = nil
    /// nil in plans written before 1.5.0; omitted from JSON when nil.
    public var kind: PlanningFailureKind? = nil
}
public struct PublishBatch: Codable, Sendable, Identifiable {
    public var id: UUID
    public var snapshots: [SourceSnapshot]
    public var plans: [PublishPlan]
    public var failures: [PlanningFailure]
    public var created: Date
    public var replacementTargetIDs: [UUID]? = nil
}
extension BridgeEngine {
    public func preparePublish(repositoryIDs: [UUID], targetIDs: Set<UUID>? = nil, replacementTargetIDs: Set<UUID> = [], progress: ProgressSink? = nil) async throws -> PublishBatch {
        let repositories = try await repositoryIDs.asyncMap { try await self.store.repository($0) }
        var selected = targetIDs ?? []
        if targetIDs == nil { selected = Set(try await store.targets().filter { repositoryIDs.contains($0.repositoryID) }.map(\.id)) }
        return try await preparePublish(records: repositories, targetIDs: selected, replacementTargetIDs: replacementTargetIDs, progress: progress)
    }
    /// The caller chooses each repository's preflight record (`sourceRef`), so a stale record ref never blocks.
    func preparePublish(records repositories: [RepositoryRecord], targetIDs: Set<UUID>, replacementTargetIDs: Set<UUID>, progress: ProgressSink?) async throws -> PublishBatch {
        let repositoryIDs = Set(repositories.map(\.id))
        let targets = try await store.targets().filter { repositoryIDs.contains($0.repositoryID) && $0.enabled && targetIDs.contains($0.id) }
        guard !repositories.isEmpty, !targets.isEmpty else { throw BridgeError.invalid("请选择仓库并启用至少一个发布目标") }
        guard replacementTargetIDs.isSubset(of: Set(targets.map(\.id))) else { throw BridgeError.invalid("历史覆盖只能用于本次明确选中的启用分支") }
        return try await withLocks(repositories.map(\.commonDirectory)) {
            try await self.preparePublishLocked(repositories: repositories, targets: targets, replacementTargetIDs: replacementTargetIDs, progress: progress)
        }
    }
    private func preparePublishLocked(repositories: [RepositoryRecord], targets: [PublishTarget], replacementTargetIDs: Set<UUID>, progress: ProgressSink?) async throws -> PublishBatch {
        var scope = repositories
        for target in targets {
            if !scope.contains(where: { $0.id == target.repositoryID && $0.sourceRef == target.sourceRef }) {
                var record = try await store.repository(target.repositoryID); record.sourceRef = target.sourceRef; scope.append(record)
            }
        }
        let snapshots = try await inspector.preflight(scope, progress: progress)
        var destinations: Set<String> = []
        for target in targets {
            let destination = try TargetURL.normalized(target.url) + "#" + target.targetRef
            guard destinations.insert(destination).inserted else { throw BridgeError.invalid("两个选中目标指向同一规范化 URL/ref：\(Redactor.clean(target.url)) \(target.targetRef)") }
        }
        var batch = PublishBatch(id: UUID(), snapshots: snapshots, plans: [], failures: [], created: Date(),
                                 replacementTargetIDs: replacementTargetIDs.isEmpty ? nil : replacementTargetIDs.sorted { $0.uuidString < $1.uuidString })
        for configuredTarget in targets {
            let id = UUID(), replacing = replacementTargetIDs.contains(configuredTarget.id)
            var target = configuredTarget
            var canReplaceHistory = false
            var kind: PlanningFailureKind?
            try await store.saveTask(BridgeTask(id: id, repositoryID: target.repositoryID, targetID: target.id, kind: "push", state: .prepared,
                                               detail: replacing ? "预览用当前本机历史覆盖远端" : "生成隔离发布计划"))
            let log = TaskLog(root: root, taskID: id, sink: progress)
            do {
                var repository = try await store.repository(target.repositoryID); repository.sourceRef = target.sourceRef
                guard let snapshot = snapshots.first(where: { $0.repositoryID == repository.id && $0.selectedRef == target.sourceRef }), let head = snapshot.selectedOID else { throw BridgeError.invalid("计划缺少源快照") }
                log.emit(ProgressEvent(taskID: id, stage: "隔离源快照", message: "\(target.displayName)：复制源对象并核对同步基线"))
                let source = try await snapshotSource(repository, expected: snapshot)
                let checkpoint = try await store.checkpoint(target.id)
                var baseline: MappingEpoch?
                if let checkpoint {
                    let oldEpoch = try await store.epoch(checkpoint.epochID)
                    guard oldEpoch.targetID == target.id, oldEpoch.repositoryID == target.repositoryID else {
                        throw BridgeError.mapping("同步基线不属于此仓库与发布目标，停止生成计划")
                    }
                    if !replacing, try TargetURL.normalized(oldEpoch.url) == TargetURL.normalized(target.url), oldEpoch.targetRef == target.targetRef, oldEpoch.sourceRef == target.sourceRef {
                        do { try await validateCanonicalContinuity(checkpoint, localHead: head, source: source) }
                        catch BridgeError.stale(let reason) { canReplaceHistory = true; kind = .localHistoryChanged; throw BridgeError.stale(reason) }
                        catch BridgeError.mapping(let reason) { kind = .baselineMissing; throw BridgeError.mapping(reason) }
                        baseline = oldEpoch
                    }
                }
                // A replacement is a pending epoch. Previewing never activates it or changes the saved target/checkpoint.
                if replacing { target.epochID = UUID(); try await store.saveEpoch(MappingEpoch(target: target)) }
                let epoch = try await store.epoch(target.epochID)
                let format = try await source.text(["rev-parse", "--show-object-format"])
                let publish = publishURL(target); try await ensureBare(publish, format: format)
                log.emit(ProgressEvent(taskID: id, stage: "准备认证", message: "读取此目标的 SSH / credential profile"))
                let auth: PreparedAuthentication
                do { auth = try await ssh.prepare(target: target, source: repository, runner: runner) } catch { kind = .authentication; throw error }
                let git = managedGit(publish, authentication: auth)
                _ = try await git.checked(["fetch", "--no-tags", "--no-write-fetch-head", "--", sourceURL(repository.id).path, "+refs/heads/canonical:refs/heads/canonical"])
                if let checkpoint, let oldEpoch = baseline {
                    let confirmed = publishURL(target, epochID: oldEpoch.id)
                    guard FileManager.default.fileExists(atPath: confirmed.appendingPathComponent("HEAD").path),
                          try await managedGit(confirmed).oid(checkpoint.remoteHead) == checkpoint.remoteHead else {
                        kind = .baselineMissing
                        throw BridgeError.mapping("已确认发布提交的对象库丢失或不完整，请恢复完整同步备份")
                    }
                    if oldEpoch.id != epoch.id {
                        _ = try await git.checked(["fetch", "--no-tags", "--no-write-fetch-head", "--", confirmed.path, "\(checkpoint.remoteHead):refs/bridge/confirmed/\(oldEpoch.id.uuidString)"])
                    }
                }
                log.emit(ProgressEvent(taskID: id, stage: "读取远端", message: "查询 \(target.displayName) 的当前分支"))
                let observed: String?
                do { observed = try await remoteHead(target, git: git) } catch { kind = .authentication; throw error }
                var mode: PublishMode = replacing ? .migration : (observed == nil ? .initial : .migration)
                if let checkpoint, let oldEpoch = baseline {
                    guard observed == checkpoint.remoteHead else {
                        canReplaceHistory = true
                        if let observed {
                            try await fetchRemote(target, expected: observed, git: git, ref: "refs/bridge/observed")
                            if try await git.isAncestor(checkpoint.remoteHead, observed) { kind = .remoteAhead; throw BridgeError.stale("目标有其他电脑新增提交；请先拉回分析并应用，再发布。若已决定舍弃远端新增内容，可单独预览覆盖远端历史。") }
                        }
                        kind = .remoteHistoryChanged
                        throw BridgeError.stale("目标 ref 被删除或发生 rewrite；禁止自动覆盖。核对后可单独预览覆盖远端历史。")
                    }
                    if oldEpoch.rules.hasSameExportIdentity(as: target.rules) {
                        mode = .incremental
                        if oldEpoch.id != epoch.id {
                            try await HistoryRewriteEngine(store: store).inheritConfirmedMappings(from: checkpoint, into: epoch, localHead: head, git: git)
                        }
                    } else { mode = .migration }
                }
                log.emit(ProgressEvent(taskID: id, stage: "历史改写", message: "批量核验已有映射对象，改写新增提交"))
                let rewrite = try await HistoryRewriteEngine(store: store).export(head: head, epoch: epoch, git: git, taskID: id, progress: { log.emit($0) })
                if mode == .incremental, let observed {
                    guard try await git.isAncestor(observed, rewrite.head) else { throw BridgeError.mapping("发布结果不是已确认远端的后代") }
                }
                var backup: String?, backupDigest: String?
                if mode == .migration, let observed {
                    try await fetchRemote(target, expected: observed, git: git, ref: "refs/bridge/before-migration/\(id.uuidString)")
                    let relative = "checkpoints/\(id.uuidString)/before-remote.bundle"
                    let destination = root.appendingPathComponent(relative); try FileSystem.directory(destination.deletingLastPathComponent())
                    _ = try await git.checked(["bundle", "create", destination.path, "refs/bridge/before-migration/\(id.uuidString)"])
                    _ = try await git.checked(["bundle", "verify", destination.path])
                    backup = relative; backupDigest = try FileSystem.fileDigest(destination)
                }
                var replacement: PublishHistoryReplacement?
                if replacing {
                    let remoteCount: Int, removedCount: Int, addedCount: Int, files: [FileChangePreview]
                    if let observed {
                        remoteCount = Int(try await git.text(["rev-list", "--count", observed])) ?? 0
                        removedCount = Int(try await git.text(["rev-list", "--count", "\(rewrite.head)..\(observed)"])) ?? 0
                        addedCount = Int(try await git.text(["rev-list", "--count", "\(observed)..\(rewrite.head)"])) ?? 0
                        files = try await GitChangePreviews.files(from: observed, to: rewrite.head, in: git)
                    } else { remoteCount = 0; removedCount = 0; addedCount = rewrite.total; files = [] }
                    replacement = PublishHistoryReplacement(previousTarget: configuredTarget, remoteCommitCount: remoteCount,
                                                            removedCommitCount: removedCount, addedCommitCount: addedCount, fileChanges: files)
                }
                let sourceInspection = try await inspector.inspect(repository, includeHistory: false)
                let plan = PublishPlan(id: id, target: target, snapshot: snapshot, expectedRemote: observed, expectedCheckpoint: checkpoint,
                                       authentication: auth, rewrite: rewrite, mode: mode, oldRemoteBackup: backup, sourceRemotes: sourceInspection.remotes,
                                       historyReplacement: replacement, oldRemoteBackupDigest: backupDigest)
                try await store.savePlan(plan, id: id, kind: "publish"); batch.plans.append(plan)
                log.emit(ProgressEvent(taskID: id, stage: "计划就绪", message: "\(target.name) · \(replacing ? "用当前本机历史覆盖远端" : mode.rawValue) · \(target.targetRef) → \(rewrite.head.prefix(12))"))
            } catch {
                let detail = error.localizedDescription
                _ = try await updateTask(id, state: .failed, detail: detail)
                batch.failures.append(PlanningFailure(id: id, targetID: target.id, targetName: target.displayName, reason: Redactor.clean(detail),
                                                      canReplaceHistory: canReplaceHistory ? true : nil, kind: kind ?? .other))
                log.emit(ProgressEvent(taskID: id, stage: "计划失败", message: detail))
            }
        }
        try await inspector.revalidate(snapshots, repositories: scope, progress: progress)
        try await store.savePlan(batch, id: batch.id, kind: "publish-batch"); return batch
    }

    /// `only`: target ids of the plans to run (nil = all). The others stay prepared and can run later.
    public func executePublish(_ batch: PublishBatch, approvedMigrations: Set<UUID> = [], only: Set<UUID>? = nil, progress: ProgressSink? = nil) async throws -> [BridgeTask] {
        let saved: PublishBatch = try await store.plan(PublishBatch.self, id: batch.id)
        guard try Codec.fingerprint(saved) == Codec.fingerprint(batch) else { throw BridgeError.stale("发布计划与持久快照不一致") }
        let plans = batch.plans.filter { only?.contains($0.target.id) ?? true }
        if let only, only.isEmpty || plans.count != only.count { throw BridgeError.invalid("所选分支不在本次推送计划中") }
        let records = try await records(for: batch.snapshots)
        let result = try await withLocks(records.map(\.commonDirectory)) {
            try await self.executePublishLocked(batch, plans: plans, records: records, approvedMigrations: approvedMigrations, progress: progress)
        }
        if result.contains(where: { $0.state == .succeeded }) { await runAutomaticStorageCleanup(progress: progress) }
        return result
    }
    private func executePublishLocked(_ batch: PublishBatch, plans: [PublishPlan], records: [RepositoryRecord], approvedMigrations: Set<UUID>, progress: ProgressSink?) async throws -> [BridgeTask] {
        try await inspector.revalidate(batch.snapshots, repositories: records, progress: progress)
        for plan in plans {
            guard try await store.target(plan.target.id) == plan.expectedTarget else { throw BridgeError.stale("目标/规则/profile 已修改，请重新生成计划") }
            guard try await store.checkpoint(plan.target.id) == plan.expectedCheckpoint else { throw BridgeError.stale("同步基线已更新，请重新生成计划") }
            if plan.mode == .migration, !approvedMigrations.contains(plan.target.id) { throw BridgeError.invalid("历史替换需要在 UI 对此目标明确确认 lease 迁移计划") }
        }
        var results: [BridgeTask] = []
        for plan in plans {
            let log = TaskLog(root: root, taskID: plan.id, sink: progress)
            do {
                try Task.checkCancellation()
                try await inspector.revalidate(batch.snapshots, repositories: records, progress: { log.emit($0) })
                let state = try await store.task(plan.id).state
                guard state == .prepared || state == .failed || state == .cancelled else { throw BridgeError.stale("此计划已执行或待核验；请生成新计划") }
                let source = try await store.repository(plan.target.repositoryID)
                let auth = try await ssh.prepare(target: plan.target, source: source, runner: runner)
                guard auth.fingerprint == plan.authentication.fingerprint else { throw BridgeError.stale("SSH / credential profile 在计划后改变") }
                let git = managedGit(publishURL(plan.target), authentication: auth)
                guard try await remoteHead(plan.target, git: git) == plan.expectedRemote else { throw BridgeError.stale("远端 ref 在计划后改变；旧计划被拒绝") }
                if plan.mode == .migration, plan.expectedRemote != nil {
                    guard let relative = plan.oldRemoteBackup else { throw BridgeError.mapping("覆盖前缺少旧远端恢复 bundle，请重新预览") }
                    let backup = root.appendingPathComponent(relative)
                    guard FileManager.default.fileExists(atPath: backup.path) else { throw BridgeError.stale("旧远端恢复 bundle 已移除，请重新预览；覆盖未执行") }
                    if let digest = plan.oldRemoteBackupDigest, try FileSystem.fileDigest(backup) != digest {
                        throw BridgeError.stale("旧远端恢复 bundle 在预览后改变，请重新预览；覆盖未执行")
                    }
                    _ = try await git.checked(["bundle", "verify", backup.path])
                }
                _ = try await updateTask(plan.id, state: .running, detail: "push 进行中；尚未确认远端结果")
                var args = ["push", "--porcelain", "--progress", "--no-verify"]
                if plan.mode == .migration { args.append("--force-with-lease=\(plan.target.targetRef):\(plan.expectedRemote ?? "")") }
                else { args.append("--no-force") }
                args += ["--", plan.target.url, "\(plan.rewrite.head):\(plan.target.targetRef)"]
                let decoder = ProgressDecoder(taskID: plan.id, sink: { log.emit($0) })
                let process: ProcessResult?
                var launchError: String?
                do { process = try await git.run(args, timeout: 600, onOutput: { decoder.consume(stream: $0, data: $1) }) }
                catch { process = nil; launchError = error.localizedDescription }
                decoder.finish()
                _ = try await updateTask(plan.id, state: .verifying, detail: "重新读取远端 ref，核验实际结果")
                log.emit(ProgressEvent(taskID: plan.id, stage: "远端核验", message: "Git 已返回，正在独立读取 \(plan.target.targetRef)"))
                // Verification must survive cancellation of the push Task.
                let observed: String?
                do {
                    observed = try await Task.detached { try await self.remoteHead(plan.target, git: git) }.value
                } catch {
                    results.append(try await updateTask(plan.id, state: .unknown, detail: "无法核验远端：\(error.localizedDescription)；不能假定 push 未发生")); continue
                }
                if observed == plan.rewrite.head {
                    guard let confirmedMap = try await store.mappings(epochID: plan.target.epochID).first(where: { $0.canonical == plan.snapshot.selectedOID && $0.published == plan.rewrite.head }) else {
                        throw BridgeError.mapping("已核验 push 的 map 丢失")
                    }
                    let checkpoint = SyncCheckpoint(targetID: plan.target.id, epochID: plan.target.epochID, canonicalAnchor: plan.snapshot.selectedOID!, remoteHead: plan.rewrite.head,
                                                    localHeadAtSync: plan.snapshot.selectedOID!, tree: confirmedMap.tree, updated: Date(), operation: "push")
                    do { try await store.confirmPublication(plan, checkpoint: checkpoint) }
                    catch {
                        results.append(try await updateTask(plan.id, state: .unknown, detail: "远端 ref 已核验为发布结果，但保存同步基线未完成：\(error.localizedDescription)；请重新核验此任务")); continue
                    }
                    results.append(try await updateTask(plan.id, state: .succeeded, detail: "远端 ref 已核验：\(plan.rewrite.head)"))
                    if let process {
                        let accepted = ssh.acceptedFingerprints(String(decoding: process.stderr, as: UTF8.self))
                        if !accepted.isEmpty {
                            let diagnostic = SSHDiagnostic(id: plan.target.id, targetID: plan.target.id, configured: auth.display, boundFingerprint: plan.target.ssh.publicFingerprint, acceptedFingerprints: accepted, readAccess: true, detail: "实际 push 的 SSH 接受身份；远端 ref 已核验", checked: Date())
                            try await store.savePlan(diagnostic, id: plan.target.id, kind: "ssh-diagnostic")
                        }
                    }
                    log.emit(ProgressEvent(taskID: plan.id, stage: "发布成功", message: "\(plan.target.name) checkpoint 已保存"))
                } else {
                    let cancelled = process?.wasCancelled == true || process?.timedOut == true || Task.isCancelled
                    let detail = launchError ?? process.map { Redactor.clean(String(decoding: $0.stderr, as: UTF8.self)) } ?? "进程未产生退出结果"
                    let status: TaskState = observed == plan.expectedRemote ? (cancelled ? .cancelled : .failed) : .unknown
                    results.append(try await updateTask(plan.id, state: status, detail: "远端实际 ref：\(observed ?? "不存在")；checkpoint 未推进。\(detail)"))
                }
            } catch {
                let state: TaskState = Task.isCancelled ? .cancelled : .failed
                results.append(try await updateTask(plan.id, state: state, detail: error.localizedDescription))
            }
        }
        return results
    }

    /// "Discard" in the task center: a push plan that never ran is closed for good.
    public func discardPreparedPublish(taskID: UUID) async throws {
        let task = try await store.task(taskID)
        let repository = try await store.repository(task.repositoryID)
        try await withLocks([repository.commonDirectory]) {
            let current = try await self.store.task(taskID)
            guard current.kind == "push", current.state == .prepared else { throw BridgeError.invalid("只能丢弃未执行的推送计划") }
            _ = try await self.updateTask(taskID, state: .cancelled, detail: "已丢弃未执行的推送计划")
        }
    }

    public func verifyUnknownPush(taskID: UUID, progress: ProgressSink? = nil) async throws -> BridgeTask {
        let plan: PublishPlan = try await store.plan(PublishPlan.self, id: taskID)
        let repository = try await store.repository(plan.target.repositoryID)
        return try await withLocks([repository.commonDirectory]) {
            let auth = try await self.ssh.prepare(target: plan.target, source: repository, runner: self.runner)
            let git = await self.managedGit(self.publishURL(plan.target), authentication: auth)
            let observed = try await self.remoteHead(plan.target, git: git)
            if observed == plan.rewrite.head {
                let commit = try await GitObjects.commit(plan.rewrite.head, in: git)
                let current = try await self.store.checkpoint(plan.target.id)
                if current?.remoteHead == observed && current?.epochID == plan.target.epochID {
                    return try await self.updateTask(taskID, state: .succeeded, detail: "远端为计划 OID，已存在经核验的 checkpoint；保留其较晚的本机观察基线")
                }
                if current == plan.expectedCheckpoint {
                    let confirmed = SyncCheckpoint(targetID: plan.target.id, epochID: plan.target.epochID, canonicalAnchor: plan.snapshot.selectedOID!, remoteHead: plan.rewrite.head, localHeadAtSync: plan.snapshot.selectedOID!, tree: commit.tree, updated: Date(), operation: "recovered-push")
                    do { try await self.store.confirmPublication(plan, checkpoint: confirmed) }
                    catch { return try await self.updateTask(taskID, state: .unknown, detail: "远端为计划 OID，但目标配置或基线无法安全更新：\(error.localizedDescription)") }
                    return try await self.updateTask(taskID, state: .succeeded, detail: "重启/取消后已核验远端为计划 OID，同步基线已恢复")
                }
                return try await self.updateTask(taskID, state: .unknown, detail: "远端包含此结果，但其他任务已推进基线；保留较新 checkpoint，请拉回分析")
            }
            if observed == plan.expectedRemote { return try await self.updateTask(taskID, state: .failed, detail: "核验远端仍为计划旧值，可以重新生成发布计划") }
            return try await self.updateTask(taskID, state: .unknown, detail: "远端已变为其他 OID：\(observed ?? "不存在")，请拉回分析")
        }
    }
}
