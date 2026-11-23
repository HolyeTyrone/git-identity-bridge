import Foundation

public struct StorageProtectedCommit: Codable, Equatable, Sendable {
    public var oid: String
    public var tree: String?
    public var parents: [String]?
}

public struct StorageObjectProtection: Codable, Equatable, Identifiable, Sendable {
    public var id: String { relativePath }
    public var relativePath: String
    public var label: String
    public var commits: [StorageProtectedCommit]
    public var bytes: Int64
}

public struct StorageCompactionPlan: Codable, Identifiable, Sendable {
    public var id: UUID
    public var created: Date
    public var stores: [StorageObjectProtection]
    public var totalBytes: Int64 { stores.reduce(0) { $0 + $1.bytes } }
    public var protectedCommits: Int { stores.reduce(0) { $0 + $1.commits.count } }
}

public struct StorageCompactionReceipt: Codable, Identifiable, Sendable {
    public var id: UUID
    public var planID: UUID
    public var created: Date
    public var state: String
    public var completedStores: [String]
    public var beforeBytes: Int64
    public var afterBytes: Int64
    public var detail: String
    public var freedBytes: Int64 { beforeBytes - afterBytes }
}

extension BridgeEngine {
    func storageProtectionsLocked() async throws -> [StorageObjectProtection] {
        let repositories = try await store.repositories(includeHidden: true)
        let targets = try await store.targets()
        let publishPlans = try await store.plans(PublishPlan.self, kind: "publish")
        let syncPlans = try await store.plans(SyncPlan.self, kind: "sync")
        let recoveries = try await store.plans(RecoveryRecord.self, kind: "recovery")
        var matrix: [String: [String: StorageProtectedCommit]] = [:]
        var labels: [String: String] = [:]
        func sourcePath(_ id: UUID) -> String { "repositories/\(id.uuidString)/source.git" }
        func publishPath(_ repository: UUID, _ target: UUID, _ epoch: UUID) -> String {
            "repositories/\(repository.uuidString)/targets/\(target.uuidString)/\(epoch.uuidString)/publish.git"
        }
        func add(_ oid: String?, to path: String, tree: String? = nil, parents: [String]? = nil) throws {
            guard let oid else { return }; try ObjectID.validate(oid)
            if let tree { try ObjectID.validate(tree) }
            for parent in parents ?? [] { try ObjectID.validate(parent) }
            let previous = matrix[path]?[oid]
            if let previous, let oldTree = previous.tree, let tree, oldTree != tree { throw BridgeError.mapping("压缩前发现同一提交的 tree 映射不一致") }
            if let previous, let oldParents = previous.parents, let parents, oldParents != parents { throw BridgeError.mapping("压缩前发现同一提交的 parents 映射不一致") }
            matrix[path, default: [:]][oid] = StorageProtectedCommit(oid: oid, tree: tree ?? previous?.tree, parents: parents ?? previous?.parents)
        }
        for repository in repositories {
            let path = sourcePath(repository.id); labels[path] = repository.name + " · 本机隔离历史"
            if FileManager.default.fileExists(atPath: root.appendingPathComponent(path).path) { matrix[path] = [:] }
            for target in targets where target.repositoryID == repository.id {
                for epoch in try await store.epochs(targetID: target.id) {
                    let published = publishPath(repository.id, target.id, epoch.id)
                    labels[published] = repository.name + " · " + target.name + " · " + target.targetBranch + " · 历史版本"
                    if FileManager.default.fileExists(atPath: root.appendingPathComponent(published).path) { matrix[published] = [:] }
                    for map in try await store.mappings(epochID: epoch.id) {
                        try add(map.canonical, to: path, tree: map.tree, parents: map.canonicalParents)
                        try add(map.published, to: published, tree: map.tree, parents: map.publishedParents)
                    }
                }
                if let checkpoint = try await store.checkpoint(target.id) {
                    try add(checkpoint.canonicalAnchor, to: path, tree: checkpoint.tree)
                    try add(checkpoint.localHeadAtSync, to: path)
                    try add(checkpoint.remoteHead, to: publishPath(repository.id, target.id, checkpoint.epochID), tree: checkpoint.tree)
                }
            }
        }
        for plan in publishPlans {
            let path = publishPath(plan.target.repositoryID, plan.target.id, plan.target.epochID)
            try add(plan.snapshot.selectedOID, to: sourcePath(plan.target.repositoryID))
            try add(plan.rewrite.head, to: path)
            try add(plan.expectedRemote, to: path)
        }
        for plan in syncPlans {
            let source = sourcePath(plan.target.repositoryID)
            try add(plan.sourceSnapshot.selectedOID, to: source)
            try add(plan.checkpoint.canonicalAnchor, to: source, tree: plan.checkpoint.tree)
            try add(plan.checkpoint.localHeadAtSync, to: source)
            try add(plan.restoredHead, to: source); try add(plan.candidateHead, to: source)
            let published = publishPath(plan.target.repositoryID, plan.target.id, plan.epochID)
            try add(plan.remoteHead, to: published)
            try add(plan.checkpoint.remoteHead, to: published, tree: plan.checkpoint.tree)
        }
        for recovery in recoveries {
            let path = sourcePath(recovery.repositoryID)
            try add(recovery.sourceSnapshot.selectedOID, to: path)
            try add(recovery.candidateHead, to: path, tree: recovery.candidateTree)
        }
        return try matrix.keys.sorted().map { path in
            let url = try ManagedStorageFiles.url(path, root: root)
            guard FileManager.default.fileExists(atPath: url.appendingPathComponent("HEAD").path) else {
                throw BridgeError.mapping("map/checkpoint 或历史计划引用的隔离对象库缺失。请从完整备份恢复，压缩未执行")
            }
            return StorageObjectProtection(relativePath: path, label: labels[path] ?? "隔离对象库",
                                           commits: matrix[path]!.values.sorted { $0.oid < $1.oid }, bytes: try ManagedStorageFiles.size(url))
        }
    }

    func verifyStorageProtection(_ protection: StorageObjectProtection) async throws {
        let path = try ManagedStorageFiles.url(protection.relativePath, root: root)
        let git = managedGit(path)
        guard try await git.text(["rev-parse", "--is-bare-repository"]) == "true",
              !FileManager.default.fileExists(atPath: path.appendingPathComponent("objects/info/alternates").path),
              !FileManager.default.fileExists(atPath: path.appendingPathComponent("shallow").path) else {
            throw BridgeError.invalid("压缩只支持应用的独立完整 bare 对象库，保留现有文件")
        }
        for offset in stride(from: 0, to: protection.commits.count, by: 400) {
            let expected = Array(protection.commits[offset..<min(offset + 400, protection.commits.count)])
            let objects: [BinaryObject]
            do { objects = try await GitObjects.batch(expected.map(\.oid), in: git) }
            catch { throw BridgeError.mapping("映射或恢复记录引用的精确提交缺失，停止压缩并保留文件。请恢复完整同步备份") }
            for (object, commit) in zip(objects, expected) {
                guard object.type == "commit" else { throw BridgeError.mapping("压缩保护对象不是 commit") }
                let parsed = try CommitObject(data: object.data)
                if let tree = commit.tree, parsed.tree != tree { throw BridgeError.mapping("压缩核验 tree 与 map/checkpoint 不一致") }
                if let parents = commit.parents, parsed.parents != parents { throw BridgeError.mapping("压缩核验 parents 与 map 不一致") }
            }
        }
    }

    public func prepareStorageCompaction() async throws -> StorageCompactionPlan {
        try await withStorageLocks {
            let stores = try await self.storageProtectionsLocked()
            for protection in stores { try await self.verifyStorageProtection(protection) }
            let plan = StorageCompactionPlan(id: UUID(), created: Date(), stores: stores)
            try await self.store.savePlan(plan, id: plan.id, kind: "storage-compaction-plan")
            return plan
        }
    }

    public func executeStorageCompaction(_ plan: StorageCompactionPlan, progress: ProgressSink? = nil) async throws -> StorageCompactionReceipt {
        try await withStorageLocks {
            let saved = try await self.store.plan(StorageCompactionPlan.self, id: plan.id)
            guard try Codec.fingerprint(saved) == Codec.fingerprint(plan),
                  try await self.storageProtectionsLocked() == plan.stores else { throw BridgeError.stale("对象库或映射在预览后变化，请重新检查压缩计划") }
            // Verify every store before touching any refs or packfiles.
            for protection in plan.stores { try await self.verifyStorageProtection(protection) }
            let free = try FileManager.default.attributesOfFileSystem(forPath: self.root.path)[.systemFreeSize] as? NSNumber
            let required = (plan.stores.map(\.bytes).max() ?? 0) + 16 * 1024 * 1024
            guard (free?.int64Value ?? 0) >= required else { throw BridgeError.invalid("压缩需要临时写入新 pack，当前空闲空间不足；现有对象保留") }
            var receipt = StorageCompactionReceipt(id: UUID(), planID: plan.id, created: Date(), state: "running", completedStores: [],
                                                   beforeBytes: plan.totalBytes, afterBytes: plan.totalBytes, detail: "先建立精确保护 ref，再打包并核验；不执行 prune")
            try await self.store.savePlan(receipt, id: receipt.id, kind: "storage-compaction-receipt")
            do {
                for protection in plan.stores {
                    try Task.checkCancellation()
                    let path = try ManagedStorageFiles.url(protection.relativePath, root: self.root)
                    let git = await self.managedGit(path, extraConfig: ["pack.threads=2", "pack.windowMemory=64m"])
                    if !protection.commits.isEmpty {
                        var commands = ["start"]
                        commands += protection.commits.map { "update refs/bridge/storage-protection/\($0.oid) \($0.oid)" }
                        commands += ["prepare", "commit"]
                        _ = try await git.checked(["update-ref", "--stdin"], input: Data((commands.joined(separator: "\n") + "\n").utf8))
                    }
                    progress?(ProgressEvent(stage: "对象库压缩", message: protection.label))
                    // --keep-unreachable also keeps objects which are not in any current map.
                    // Protection refs remain permanently; a later Git GC cannot lose mapped history.
                    _ = try await git.checked(["repack", "-a", "-d", "--keep-unreachable"], timeout: 600)
                    _ = try await git.checked(["pack-refs", "--all"], timeout: 180)
                    try await self.verifyStorageProtection(protection)
                    _ = try await git.checked(["fsck", "--full", "--no-reflogs", "--no-progress"], timeout: 600)
                    receipt.completedStores.append(protection.relativePath)
                    receipt.afterBytes += try ManagedStorageFiles.size(path) - protection.bytes
                    try await self.store.savePlan(receipt, id: receipt.id, kind: "storage-compaction-receipt")
                }
                receipt.state = "succeeded"; receipt.detail = "对象、tree 和 parents 已核验；所有映射版本和不可达对象保留"
            } catch {
                receipt.state = Task.isCancelled ? "cancelled" : "failed"
                receipt.detail = Redactor.clean(error.localizedDescription) + "；已完成对象库保留，未删除 map/checkpoint，请查看压缩记录"
            }
            receipt.afterBytes = try plan.stores.reduce(Int64(0)) { try $0 + ManagedStorageFiles.size(ManagedStorageFiles.url($1.relativePath, root: self.root)) }
            try await self.store.savePlan(receipt, id: receipt.id, kind: "storage-compaction-receipt")
            return receipt
        }
    }
}
