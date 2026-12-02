import Foundation

public struct RecoveryRecord: Codable, Sendable, Identifiable {
    public var id: UUID
    public var syncPlanID: UUID
    public var repositoryID: UUID
    public var sourceSnapshot: SourceSnapshot
    public var candidateHead: String
    public var candidateTree: String
    public var temporaryRef: String
    public var bundle: String
    public var indexBackup: String
    public var configDisplay: [String]
    public var refs: [String]
    public var state: String
    public var detail: String
    public var created: Date
    public var backupCleanupStartedAt: Date? = nil
    public var backupRemovedAt: Date? = nil
}
public struct ApplyResult: Codable, Sendable {
    public var task: BridgeTask
    public var recovery: RecoveryRecord
    public var head: String?
}
public struct BackupManifest: Codable, Sendable {
    public var format: Int
    public var created: Date
    public var files: [String: String]
    public var repositories: Int
    public var targets: Int
    public var directories: [String]? = nil
}

extension BridgeEngine {
    public func applySync(planID: UUID, progress: ProgressSink? = nil) async throws -> ApplyResult {
        let plan: SyncPlan = try await store.plan(SyncPlan.self, id: planID)
        let records = try await records(for: plan.snapshots)
        let result = try await withLocks(records.map(\.commonDirectory)) { try await self.applySyncLocked(plan, records: records, progress: progress) }
        if result.task.state == .succeeded { await runAutomaticStorageCleanup(progress: progress) }
        return result
    }
    private func applySyncLocked(_ plan: SyncPlan, records: [RepositoryRecord], progress: ProgressSink?) async throws -> ApplyResult {
        guard plan.canApply, let candidate = plan.candidateHead else { throw BridgeError.invalid("此预演没有可应用候选") }
        try await inspector.revalidate(plan.snapshots, repositories: records, progress: progress)
        let repository = try await store.repository(plan.target.repositoryID)
        let isCreatingBranch = plan.outcome == .createBranch
        let updatesCheckedOutBranch = !isCreatingBranch && plan.sourceSnapshot.branch == plan.target.sourceRef
        // A branch that is not checked out moves by an old-value update-ref; HEAD, index and files stay.
        let updatesOtherBranch = !isCreatingBranch && !updatesCheckedOutBranch
        let plannedBranchOID = plan.sourceSnapshot.selectedOID
        if updatesCheckedOutBranch {
            guard plan.sourceSnapshot.head == plannedBranchOID else {
                throw BridgeError.invalid("应用需要源工作区当前 checkout 的分支与计划 source ref 一致")
            }
        }
        if updatesOtherBranch, plannedBranchOID == nil {
            throw BridgeError.invalid("计划缺少本机分支 \(plan.target.sourceBranch) 的提交，请重新分析")
        }
        try await validateSyncPlanConfiguration(plan)
        if try await store.checkpoint(plan.target.id) == nil {
            // This apply activates a pending branch target; refuse before touching the source repo
            // when another enabled target already manages the remote branch (re-checked on activation).
            try await store.requireUniqueEnabledDestination(plan.target)
        }
        let auth = try await ssh.prepare(target: plan.target, source: repository, runner: runner)
        guard auth.fingerprint == plan.authentication.fingerprint else { throw BridgeError.stale("认证配置在预演后改变") }
        let publish = managedGit(publishURL(plan.target, epochID: plan.epochID), authentication: auth)
        progress?(ProgressEvent(stage: "远端复核", message: "确认远端分支仍与已查看的应用计划一致"))
        guard try await remoteHead(plan.target, git: publish) == plan.remoteHead else { throw BridgeError.stale("远端在预演后发生变化，请重新分析") }
        let sourceCache = managedGit(sourceURL(repository.id))
        let ancestorBase = plan.sourceSnapshot.selectedOID ?? plan.checkpoint.canonicalAnchor
        guard try await sourceCache.isAncestor(ancestorBase, candidate), try await sourceCache.isAncestor(plan.restoredHead, candidate) else {
            throw BridgeError.mapping("候选不能 fast-forward 包含计划基线 / 恢复 tip")
        }
        let object = try await GitObjects.commit(candidate, in: sourceCache)
        if updatesOtherBranch {
            try await requireBranchNotCheckedOutElsewhere(plan.target.sourceRef, in: GitClient(path: repository.path, runner: runner), repositoryPath: repository.path)
        }
        let id = UUID(), relative = "checkpoints/\(id.uuidString)", directory = root.appendingPathComponent(relative)
        try FileSystem.directory(directory)
        let original = GitClient(path: repository.path, runner: runner, extraConfig: ["merge.autoStash=false", "commit.gpgSign=false"])
        if isCreatingBranch {
            let refExists = try await original.run(["show-ref", "--verify", "--quiet", plan.target.sourceRef]).exitCode == 0
            guard !refExists else { throw BridgeError.stale("源工作区已存在分支 \(plan.target.sourceBranch)，停止覆盖创建；请重新分析") }
            try await validateNewLocalBranch(plan.target.sourceRef, existing: Set(try await localBranchHeads(original).keys))
        }
        progress?(ProgressEvent(stage: "保存恢复信息", message: "创建源分支 bundle、index 与 ref 快照"))
        let bundle = relative + "/before-source.bundle"
        let bundleRef = isCreatingBranch ? (plan.sourceSnapshot.branch ?? "HEAD") : plan.target.sourceRef
        _ = try await original.checked(["bundle", "create", root.appendingPathComponent(bundle).path, bundleRef])
        let refs = try await original.text(["for-each-ref", "--format=%(refname) %(objectname)"]).split(separator: "\n").map(String.init)
        let config = Redactor.clean(try await original.run(["config", "--local", "--list", "--show-origin"]).text).split(separator: "\n").map(String.init)
        let indexPath = try await original.text(["rev-parse", "--path-format=absolute", "--git-path", "index"])
        let indexBackup = relative + "/before.index"
        try FileSystem.write((try? Data(contentsOf: URL(fileURLWithPath: indexPath))) ?? Data(), to: root.appendingPathComponent(indexBackup))
        var recovery = RecoveryRecord(id: id, syncPlanID: plan.id, repositoryID: repository.id, sourceSnapshot: plan.sourceSnapshot, candidateHead: candidate,
                                      candidateTree: object.tree, temporaryRef: "refs/git-identity-bridge/apply/\(id.uuidString)", bundle: bundle, indexBackup: indexBackup,
                                      configDisplay: config, refs: refs, state: "prepared", detail: "外部 bundle、index 与 ref 快照已保存；原 remote/identity 配置不改写", created: Date())
        try FileSystem.json(recovery, to: directory.appendingPathComponent("recovery.json"))
        try await store.savePlan(recovery, id: id, kind: "recovery")
        try await store.saveTask(BridgeTask(id: id, repositoryID: repository.id, targetID: plan.target.id, kind: "apply", state: .prepared, detail: isCreatingBranch ? "备份完成，准备受控创建本机新分支" : (updatesOtherBranch ? "备份完成，准备更新未检出分支 \(plan.target.sourceBranch)" : "备份完成，准备 ff-only 应用")))
        let log = TaskLog(root: root, taskID: id, sink: progress)
        var mutated = false
        do {
            // Final check happens after backup and immediately before importing objects.
            try await inspector.revalidate(plan.snapshots, repositories: records, progress: { log.emit($0) })
            _ = try await updateTask(id, state: .running, detail: isCreatingBranch ? "受控导入恢复对象并创建本机新分支" : "受控导入候选；源工作区只执行 ff-only")
            log.emit(ProgressEvent(taskID: id, stage: "导入隔离候选", message: "只导入候选对象与计划中的临时 ref"))
            if isCreatingBranch {
                // Last check before the first write to the source repository.
                try await validateNewLocalBranch(plan.target.sourceRef, existing: Set(try await localBranchHeads(original).keys))
            }
            if updatesOtherBranch {
                try await requireBranchNotCheckedOutElsewhere(plan.target.sourceRef, in: original, repositoryPath: repository.path)
            }
            mutated = true
            _ = try await original.checked(["-c", "protocol.file.allow=always", "fetch", "--no-tags", "--no-write-fetch-head", "--no-recurse-submodules", "--", sourceURL(repository.id).path, "\(candidate):\(recovery.temporaryRef)"])
            try await inspector.revalidate(plan.snapshots, repositories: records, progress: { log.emit($0) })
            let actualHead: String?
            if isCreatingBranch {
                log.emit(ProgressEvent(taskID: id, stage: "创建本机分支", message: "在源工作区创建 \(plan.target.sourceBranch)（当前检出分支与工作文件保持不变）"))
                _ = try await original.checked(["branch", "--no-track", "--", plan.target.sourceBranch, candidate])
                let createdOID = try await original.oid(plan.target.sourceRef)
                let inspection = try await inspector.inspect(repository, includeHistory: false, progress: { log.emit($0) })
                guard createdOID == candidate,
                      try await original.text(["rev-parse", "\(candidate)^{tree}"]) == object.tree,
                      inspection.issues.isEmpty,
                      inspection.snapshot.head == plan.sourceSnapshot.head,
                      inspection.snapshot.indexDigest == plan.sourceSnapshot.indexDigest,
                      inspection.snapshot.configDigest == plan.sourceSnapshot.configDigest else {
                    throw BridgeError.stale("创建新分支后分支 OID 或源工作区状态核验失败；请检查恢复记录")
                }
                let anchorObject = try await GitObjects.commit(plan.restoredHead, in: sourceCache)
                let confirmedCheckpoint = SyncCheckpoint(targetID: plan.target.id, epochID: plan.epochID, canonicalAnchor: plan.restoredHead, remoteHead: plan.remoteHead,
                                                         localHeadAtSync: candidate, tree: anchorObject.tree, updated: Date(), operation: "apply-new-branch")
                if try await store.checkpoint(plan.target.id) == nil {
                    try await store.activateImportedBranchTarget(plan.target, checkpoint: confirmedCheckpoint)
                } else {
                    try await store.saveCheckpoint(confirmedCheckpoint)
                }
                actualHead = createdOID
            } else if updatesOtherBranch, let plannedBranchOID {
                log.emit(ProgressEvent(taskID: id, stage: "更新未检出分支", message: "带旧值校验推进 \(plan.target.sourceBranch)（当前分支与工作文件不变）"))
                _ = try await original.checked(["update-ref", "-m", "git-identity-bridge apply \(plan.id.uuidString)", plan.target.sourceRef, candidate, plannedBranchOID])
                let updatedOID = try await original.oid(plan.target.sourceRef)
                let inspection = try await inspector.inspect(repository, includeHistory: false, progress: { log.emit($0) })
                guard updatedOID == candidate,
                      try await original.text(["rev-parse", "\(candidate)^{tree}"]) == object.tree,
                      inspection.issues.isEmpty,
                      inspection.snapshot.branch == plan.sourceSnapshot.branch,
                      inspection.snapshot.head == plan.sourceSnapshot.head,
                      inspection.snapshot.indexDigest == plan.sourceSnapshot.indexDigest,
                      inspection.snapshot.configDigest == plan.sourceSnapshot.configDigest else {
                    throw BridgeError.stale("更新分支后分支 OID 或源工作区状态核验失败；请检查恢复记录")
                }
                let anchorObject = try await GitObjects.commit(plan.restoredHead, in: sourceCache)
                let confirmedCheckpoint = SyncCheckpoint(targetID: plan.target.id, epochID: plan.epochID, canonicalAnchor: plan.restoredHead, remoteHead: plan.remoteHead,
                                                         localHeadAtSync: candidate, tree: anchorObject.tree, updated: Date(), operation: "apply")
                if try await store.checkpoint(plan.target.id) == nil {
                    try await store.activateImportedBranchTarget(plan.target, checkpoint: confirmedCheckpoint)
                } else {
                    try await store.saveCheckpoint(confirmedCheckpoint)
                }
                actualHead = updatedOID
            } else {
                log.emit(ProgressEvent(taskID: id, stage: "应用 fast-forward", message: "按已确认计划推进源分支"))
                let decoder = ProgressDecoder(taskID: id, sink: { log.emit($0) })
                _ = try await original.checked(["merge", "--ff-only", "--no-edit", "--no-stat", "--", candidate], timeout: 180, onOutput: { decoder.consume(stream: $0, data: $1) })
                decoder.finish()
                let actual = try await original.oid("HEAD")
                let inspection = try await inspector.inspect(repository, includeHistory: false, progress: { log.emit($0) })
                guard actual == candidate, inspection.issues.isEmpty, try await original.text(["rev-parse", "HEAD^{tree}"]) == object.tree,
                      inspection.snapshot.configDigest == plan.sourceSnapshot.configDigest else { throw BridgeError.stale("应用后 HEAD/tree/status/config 核验失败；请检查恢复记录") }
                let anchorObject = try await GitObjects.commit(plan.restoredHead, in: sourceCache)
                let confirmedCheckpoint = SyncCheckpoint(targetID: plan.target.id, epochID: plan.epochID, canonicalAnchor: plan.restoredHead, remoteHead: plan.remoteHead,
                                                         localHeadAtSync: candidate, tree: anchorObject.tree, updated: Date(), operation: "apply")
                if try await store.checkpoint(plan.target.id) == nil {
                    try await store.activateImportedBranchTarget(plan.target, checkpoint: confirmedCheckpoint)
                } else {
                    try await store.saveCheckpoint(confirmedCheckpoint)
                }
                actualHead = actual
            }
            _ = try await original.checked(["update-ref", "-d", recovery.temporaryRef, candidate])
            recovery.state = "applied"
            recovery.detail = isCreatingBranch
                ? "已创建本机分支 \(plan.target.sourceBranch) 并启用同步基线；原当前分支、工作文件、remote 与 identity 保留"
                : updatesOtherBranch
                ? "已更新未检出分支 \(plan.target.sourceBranch)；当前分支与工作文件未改动，原 remote / identity 保留"
                : "HEAD/tree/index/status 已核验，原 remote / identity 保留；后续 push 是独立操作"
            try await store.savePlan(recovery, id: id, kind: "recovery"); try FileSystem.json(recovery, to: directory.appendingPathComponent("recovery.json"))
            let task = try await updateTask(id, state: .succeeded, detail: recovery.detail)
            _ = try await updateTask(plan.id, state: .succeeded, detail: isCreatingBranch ? "远端新分支已受控创建到本机" : "隔离候选已经受控应用")
            log.emit(ProgressEvent(taskID: id, stage: "应用成功", message: "\(candidate.prefix(12)) · 恢复记录 \(id.uuidString)"))
            return ApplyResult(task: task, recovery: recovery, head: actualHead)
        } catch {
            recovery.state = mutated ? "needs-review" : "not-applied"
            recovery.detail = "\(error.localizedDescription)。保留 bundle / 临时 ref，不自动 reset 或覆盖文件"
            try await store.savePlan(recovery, id: id, kind: "recovery"); try FileSystem.json(recovery, to: directory.appendingPathComponent("recovery.json"))
            let task = try await updateTask(id, state: mutated ? .needsRecovery : .failed, detail: recovery.detail)
            return ApplyResult(task: task, recovery: recovery, head: try? await original.oid("HEAD"))
        }
    }

    /// A branch checked out in a linked worktree must not move underneath that worktree.
    func requireBranchNotCheckedOutElsewhere(_ ref: String, in git: GitClient, repositoryPath: String) async throws {
        var worktree = ""
        for field in try await git.checked(["worktree", "list", "--porcelain", "-z"]).stdout.split(separator: 0).map({ String(decoding: $0, as: UTF8.self) }) {
            if field.hasPrefix("worktree ") { worktree = String(field.dropFirst("worktree ".count)) }
            else if field == "branch " + ref {
                throw BridgeError.blocked([PreflightIssue(path: repositoryPath, reason: "分支 \(ref.dropFirst("refs/heads/".count)) 已在另一个工作树检出：\(worktree)")])
            }
        }
    }
    public func inspectRecovery(_ id: UUID) async throws -> String {
        let recovery: RecoveryRecord = try await store.plan(RecoveryRecord.self, id: id)
        let repository = try await store.repository(recovery.repositoryID)
        let inspection = try await inspector.inspect(repository, includeHistory: false)
        let backup: String
        if let removed = recovery.backupRemovedAt {
            backup = "应用前 bundle / index 已于 \(removed.formatted()) 按保留策略释放；此记录不能再用于恢复应用前文件。map/checkpoint 与隔离历史仍保留。"
        } else if recovery.backupCleanupStartedAt != nil {
            backup = "这份备份的清理曾中断，部分文件可能已释放；请在空间与备份管理中核对实际文件。"
        } else {
            backup = "Bundle：\(root.appendingPathComponent(recovery.bundle).path)"
        }
        return "恢复记录：\(id.uuidString)\n应用前：\(recovery.sourceSnapshot.head ?? "无")\n候选：\(recovery.candidateHead)\n实际 HEAD：\(inspection.snapshot.head ?? "无")\n状态：\(inspection.issues.map(\.reason).joined(separator: "、"))\n\(backup)\n\(recovery.detail)"
    }
    public func verifyInterruptedApply(_ id: UUID) async throws -> BridgeTask {
        let recovery: RecoveryRecord = try await store.plan(RecoveryRecord.self, id: id)
        let plan: SyncPlan = try await store.plan(SyncPlan.self, id: recovery.syncPlanID)
        let repository = try await store.repository(recovery.repositoryID)
        let originalRecovery = recovery
        return try await withLocks([repository.commonDirectory]) {
            let inspection = try await self.inspector.inspect(repository, includeHistory: false)
            let git = GitClient(path: repository.path, runner: self.runner)
            guard inspection.issues.isEmpty, let branchHead = try await git.oid(plan.target.sourceRef),
                  try await git.isAncestor(originalRecovery.candidateHead, branchHead),
                  inspection.snapshot.configDigest == originalRecovery.sourceSnapshot.configDigest else {
                return try await self.updateTask(id, state: .needsRecovery, detail: "源未包含完整候选、工作区有外部改动或配置变化；保留 bundle，不自动回滚。请查看恢复记录并重新分析")
            }
            if branchHead == originalRecovery.candidateHead {
                guard try await git.text(["rev-parse", "\(branchHead)^{tree}"]) == originalRecovery.candidateTree else { throw BridgeError.mapping("恢复候选 tree 不一致") }
            }
            let current = try await self.store.checkpoint(plan.target.id)
            if current == plan.checkpoint {
                let source = await self.managedGit(self.sourceURL(repository.id))
                let anchor = try await GitObjects.commit(plan.restoredHead, in: source)
                try await self.store.saveCheckpoint(SyncCheckpoint(targetID: plan.target.id, epochID: plan.epochID, canonicalAnchor: plan.restoredHead, remoteHead: plan.remoteHead, localHeadAtSync: originalRecovery.candidateHead, tree: anchor.tree, updated: Date(), operation: "recovered-apply"))
            } else if current == nil, plan.checkpoint.operation == "branch-fork-anchor" {
                let source = await self.managedGit(self.sourceURL(repository.id))
                let anchor = try await GitObjects.commit(plan.restoredHead, in: source)
                let confirmedCheckpoint = SyncCheckpoint(targetID: plan.target.id, epochID: plan.epochID, canonicalAnchor: plan.restoredHead, remoteHead: plan.remoteHead, localHeadAtSync: originalRecovery.candidateHead, tree: anchor.tree, updated: Date(), operation: "recovered-apply-new-branch")
                try await self.store.activateImportedBranchTarget(plan.target, checkpoint: confirmedCheckpoint)
            }
            var confirmed = originalRecovery; confirmed.state = "applied-confirmed"
            confirmed.detail = "已只读核验源分支包含预演候选、工作区干净；保留更晚的 checkpoint 与恢复 bundle。残留临时 ref 可在核对后单独清理"
            try await self.store.savePlan(confirmed, id: id, kind: "recovery")
            try FileSystem.json(confirmed, to: self.root.appendingPathComponent("checkpoints/\(id.uuidString)/recovery.json"))
            _ = try await self.updateTask(plan.id, state: .succeeded, detail: "恢复核验确认隔离候选已应用")
            return try await self.updateTask(id, state: .succeeded, detail: confirmed.detail)
        }
    }
    public func backup(to destination: URL) async throws -> BackupManifest {
        let repositories = try await store.repositories(includeHidden: true)
        return try await withLocks(repositories.map(\.commonDirectory) + ["configuration"]) { try await self.backupLocked(to: destination) }
    }
    private func backupLocked(to destination: URL) async throws -> BackupManifest {
        let directory = FileSystem.canonicalURL(destination)
        guard !directory.path.hasPrefix(root.path + "/"), !root.path.hasPrefix(directory.path + "/"), directory.path != root.path,
              !FileManager.default.fileExists(atPath: directory.path) else { throw BridgeError.invalid("备份目的地必须是应用目录外的新目录") }
        try FileSystem.directory(directory)
        do {
            try await store.integrityCheck(); try await store.backup(to: directory.appendingPathComponent("state.sqlite").path)
            for name in ["repositories", "staging", "checkpoints", "ssh-profiles", "logs", "known_hosts"] {
                let source = root.appendingPathComponent(name)
                if FileManager.default.fileExists(atPath: source.path) { try FileManager.default.copyItem(at: source, to: directory.appendingPathComponent(name)) }
            }
            var hashes: [String: String] = [:], directories: [String] = []
            for file in FileSystem.files(in: directory) {
                let values = try file.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .isDirectoryKey])
                guard values.isSymbolicLink != true else { throw BridgeError.invalid("备份发现符号链接，避免外部对象依赖") }
                let relative = String(file.path.dropFirst(directory.path.count + 1))
                if values.isRegularFile == true { hashes[relative] = try FileSystem.fileDigest(file) }
                if values.isDirectory == true { directories.append(relative) }
            }
            let manifest = BackupManifest(format: 2, created: Date(), files: hashes, repositories: try await store.repositories(includeHidden: true).count, targets: try await store.targets().count, directories: directories.sorted())
            try FileSystem.json(manifest, to: directory.appendingPathComponent("manifest.json")); return manifest
        } catch { try? FileManager.default.removeItem(at: directory); throw error }
    }

    public nonisolated static func validateBackup(_ directory: URL) throws -> BackupManifest {
        let manifest = try FileSystem.read(BackupManifest.self, from: directory.appendingPathComponent("manifest.json"))
        guard [1, 2].contains(manifest.format), !manifest.files.isEmpty, manifest.format == 1 || manifest.directories != nil else { throw BridgeError.invalid("备份格式无效") }
        let canonical = FileSystem.canonicalURL(directory)
        var actual: Set<String> = [], actualDirectories: Set<String> = []
        for file in FileSystem.files(in: canonical) {
            let values = try file.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .isDirectoryKey])
            guard values.isSymbolicLink != true else { throw BridgeError.invalid("备份含符号链接，拒绝外部文件依赖") }
            let relative = String(file.path.dropFirst(canonical.path.count + 1))
            if values.isRegularFile == true, file.lastPathComponent != ".DS_Store", relative != "manifest.json" { actual.insert(relative) }
            if values.isDirectory == true { actualDirectories.insert(relative) }
        }
        guard actual == Set(manifest.files.keys) else { throw BridgeError.invalid("备份文件清单不一致（缺失或新增了未校验的文件）") }
        if manifest.format == 2 {
            guard actualDirectories == Set(manifest.directories ?? []), Set(manifest.directories ?? []).count == manifest.directories?.count else { throw BridgeError.invalid("备份目录清单不一致，包含缺失或新增目录") }
        }
        for relative in manifest.directories ?? [] { _ = try ManagedStorageFiles.url(relative, root: canonical) }
        for (relative, hash) in manifest.files {
            let url = try ManagedStorageFiles.url(relative, root: canonical)
            let values = try url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])
            guard values.isRegularFile == true, values.isSymbolicLink != true, try FileSystem.fileDigest(url) == hash else { throw BridgeError.invalid("备份校验失败：\(relative)") }
        }
        return manifest
    }

    public nonisolated static func restoreBackup(from directory: URL, to newRoot: URL) throws -> BackupManifest {
        let manifest = try validateBackup(directory)
        let source = FileSystem.canonicalURL(directory), destinationRoot = FileSystem.canonicalURL(newRoot)
        guard !FileManager.default.fileExists(atPath: destinationRoot.path), destinationRoot.path != source.path, !destinationRoot.path.hasPrefix(source.path + "/") else { throw BridgeError.invalid("恢复需要新建、空的应用状态目录；保留原状态供核对") }
        try FileSystem.directory(destinationRoot)
        do {
            for relative in (manifest.directories ?? []).sorted(by: { $0.count < $1.count }) {
                try FileSystem.directory(ManagedStorageFiles.url(relative, root: destinationRoot))
            }
            for relative in manifest.files.keys {
                let destination = try ManagedStorageFiles.url(relative, root: destinationRoot)
                try FileSystem.directory(destination.deletingLastPathComponent())
                try FileManager.default.copyItem(at: source.appendingPathComponent(relative), to: destination)
            }
            // Legacy backups did not record empty directories. Git still requires refs/objects.
            if manifest.format == 1 {
                for relative in manifest.files.keys where relative.hasSuffix("/HEAD") {
                    let git = destinationRoot.appendingPathComponent(relative).deletingLastPathComponent()
                    if ["source.git", "publish.git", ".git"].contains(git.lastPathComponent) {
                        try FileSystem.directory(git.appendingPathComponent("refs"))
                        try FileSystem.directory(git.appendingPathComponent("objects"))
                    }
                }
            }
            try FileSystem.json(manifest, to: destinationRoot.appendingPathComponent("manifest.json"))
        } catch { try? FileManager.default.removeItem(at: destinationRoot); throw error }
        return manifest
    }

    public func safeCleanupCandidates() async throws -> [String] {
        try await withStorageLocks {
            try await self.storageCleanupBasisLocked(includeBackups: false).items.map { $0.relativePaths[0] }
        }
    }
    public func cleanupStaging(_ relativePaths: [String]) async throws {
        let plan = try await prepareStorageCleanup(includeBackups: false)
        let allowed = Set(plan.items.map { $0.relativePaths[0] })
        guard Set(relativePaths).isSubset(of: allowed) else { throw BridgeError.invalid("清理范围包含待处理冲突或非安全缓存") }
        let result = try await executeStorageCleanup(plan, selectedIDs: Set(relativePaths))
        guard result.state == "succeeded" else { throw BridgeError.invalid(result.detail) }
    }
}
